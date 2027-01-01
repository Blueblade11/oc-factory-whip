#!/usr/bin/env python3
"""T390 (#480) deterministic, zero-inference verification sampler.

Post-change verification of the owner-applied reasoning setting
(`opencode-go/hy4-flash` model-level `settings.reasoningEffort = "none"`, T389/#479).

Read-only inputs (snapshots / read-only parses, nothing is written to them):
  - OpenCode v2 SQLite DB  (%USERPROFILE%/.local/share/opencode/opencode.db)
  - OpenCode server log     (%USERPROFILE%/.local/share/opencode/log/opencode.log)
  - live OpenCode config    (%USERPROFILE%/.config/opencode/opencode.json)

Bounded sample: a PRE window ending at the server restart that first loaded the
setting, and a POST window from that restart to the snapshot/reference time.
Measured over the orchestrator's sessions (agent='orchestrator', main project):
  1. output-budget consumption (output+reasoning tokens per request, reasoning
     share, empty-output rate, max request output),
  2. compaction frequency (compaction message rows + background-compaction log
     failures for those sessions),
  3. brief quality (orchestrator-authored task portions of subagent briefs:
     length vs the 1500-char guideline, structural markers, median/p90),
plus the model-level view of all opencode-go/hy4-flash requests by variant.

Stdlib only. Deterministic for a given snapshot + --now. Exit codes:
  0 = post-change sample present and no regression thresholds tripped
  1 = post-change sample present and a rollback threshold tripped
  3 = INCONCLUSIVE: no post-change sample of the affected model yet (no rollback
      recommendation; re-run once post-change traffic accrues)
  2 = input error

T1143(#1190): rollback thresholds are evaluated on RATES (compactions per 100
orchestrator requests; brief over-guideline percent), normalized from each
window's own duration/request counts, so a regression is detectable even when
the POST window is short. The bounded-sample floor counts only bare
(default-variant) opencode-go/hy4-flash post-change requests; explicit `#none`
calls cannot exercise the setting and do not count toward the floor.
"""
import argparse
import collections
import datetime
import hashlib
import json
import os
import re
import shutil
import sqlite3
import sys
import tempfile

DEFAULT_PROJECT = "F:/Opencode Projects/oc-factory-whip"
DEFAULT_ORCH_SESSION = "ses_d52d99921ffeRTRyl9rpQ5SziN"  # Oscar ("oc factory whip")
APPLIED_AT = "2026-12-30T15:48:07Z"  # T389/#479 completion comment
BRIEF_GUIDELINE_CHARS = 1500         # AGENTS.md token-efficiency dispatch guidance
# T1143(#1190): the floor counts only bare/default-variant opencode-go/hy4-flash
# post-change requests; explicit `#none` calls already spent 0 reasoning before the
# change and cannot demonstrate the `settings.reasoningEffort = "none"` effect.
MIN_POST_HY4_DEFAULT_REQUESTS = 10
MIN_POST_HY4_REQUESTS = MIN_POST_HY4_DEFAULT_REQUESTS  # legacy alias
# T1143(#1190): rollback thresholds compare RATES, not raw counts, so a genuine
# quality regression is detectable inside a short POST window.
ROLLBACK_COMPACTION_RATE_MULT = 1.5      # compaction rate multiplier vs PRE
ROLLBACK_COMPACTION_RATE_MARGIN = 1.0    # + allowable compactions per 100 requests
MIN_POST_COMPACTIONS_FOR_TRIP = 3        # absolute post compactions before a trip
ROLLBACK_BRIEF_RATE_MARGIN_PCT = 15.0    # minimum +percentage points over PRE
ROLLBACK_BRIEF_RATE_CAP_PCT = 95.0       # never demand >100% over-guideline rate
MIN_POST_BRIEFS_FOR_RATE_CHECK = 5       # minimum post briefs for a rate comparison
TS_RE = re.compile(r"^timestamp=([0-9T:\-\.Z]+) level=(\w+) run=(\w+) message=\"([^\"]+)\"")
TASK_RE = re.compile(r"\bT\d{3,4}\b")
ISSUE_RE = re.compile(r"#\d{3,4}\b")


def parse_ts(s):
    s = s.strip()
    if "." in s:
        return datetime.datetime.strptime(s, "%Y-%m-%dT%H:%M:%S.%fZ").replace(tzinfo=datetime.UTC)
    return datetime.datetime.strptime(s, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.UTC)


def fmt(dt):
    return dt.strftime("%Y-%m-%dT%H:%M:%SZ")


def utc(ms):
    if not ms:
        return None
    return datetime.datetime.fromtimestamp(ms / 1000, datetime.UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def ms(dt):
    return int(dt.timestamp() * 1000)


def pct(a, b):
    return round(100.0 * a / b, 1) if b else 0.0


def percentile(sorted_vals, q):
    if not sorted_vals:
        return None
    k = (len(sorted_vals) - 1) * q
    lo = int(k)
    hi = min(lo + 1, len(sorted_vals) - 1)
    return sorted_vals[lo] if lo == hi else sorted_vals[lo] + (sorted_vals[hi] - sorted_vals[lo]) * (k - lo)


def open_snapshot(path):
    work = tempfile.mkdtemp(prefix="t390-sample-")
    for suffix in ("", "-wal", "-shm"):
        p = path + suffix
        if os.path.exists(p):
            shutil.copy2(p, os.path.join(work, "opencode.db" + suffix))
    dst = os.path.join(work, "opencode.db")
    con = sqlite3.connect("file:" + dst.replace("\\", "/") + "?mode=ro", uri=True)
    return con, work


def _read_log_lines(log_path):
    with open(log_path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            yield line


def detect_restart(log_path, applied_dt):
    """Return (effective_restart_utc, previous_run_last_utc, run_ids) from server log runs."""
    if not os.path.exists(log_path):
        return None
    runs = {}
    order = []
    with open(log_path, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            if "role=server" not in line:
                continue
            m = TS_RE.match(line)
            if not m:
                continue
            ts, _lvl, run, _msg = m.groups()
            if run not in runs:
                runs[run] = [ts, ts]
                order.append(run)
            runs[run][1] = ts
    # runs that started at or after the config application time, in order
    starts = [(runs[r][0], r, runs[r][1]) for r in order if parse_ts(runs[r][0]) >= applied_dt]
    if not starts:
        return None
    eff, eff_run, _ = sorted(starts, key=lambda x: x[0])[0]
    prev = [r for r in order if runs[r][1] <= eff]
    prev_last = max((runs[r][1] for r in prev), default=None)
    return {"effective_restart_utc": eff, "run_id": eff_run, "previous_run_last_utc": prev_last,
            "server_runs_since_application": [{"run": r, "first": runs[r][0], "last": runs[r][1]} for r in order if parse_ts(runs[r][1]) >= applied_dt]}


def config_check(cfg_path):
    with open(cfg_path, "rb") as _f: raw = _f.read()
    doc = json.loads(raw.decode("utf-8-sig"))
    prov = doc.get("providers") or doc.get("provider") or {}
    hy = ((prov.get("opencode-go") or {}).get("models") or {}).get("hy4-flash") or {}
    return {
        "path_sha256": hashlib.sha256(raw).hexdigest(),
        "mtime_utc": datetime.datetime.fromtimestamp(os.path.getmtime(cfg_path), datetime.UTC).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "opencode_go_hy4_flash_settings": hy.get("settings"),
        "backup_file_exists": os.path.exists(cfg_path + ".bak-20261231-hy4-reasoning-none"),
    }


def brief_body(text):
    """Extract the orchestrator-authored brief body, dropping the harness prologue."""
    t = text.strip()
    idx = t.find("\nTask:\n")
    if idx >= 0:
        return t[idx + len("\nTask:\n"):].strip()
    pre = "You are a subagent spawned by another session.\n"
    if t.startswith(pre):
        t = t[len(pre):].lstrip()
    if t.startswith("[Worktree isolation]"):
        parts = t.split("\n\n")
        while parts and (parts[0].startswith("[Worktree isolation]") or parts[0].startswith("- ") or not parts[0].strip()):
            parts.pop(0)
        t = "\n\n".join(parts).strip()
    return t


def brief_metrics(text):
    body = brief_body(text)
    return {
        "chars": len(body),
        "total_chars": len(text),
        "over_guideline": len(body) > BRIEF_GUIDELINE_CHARS,
        "has_task_id": bool(TASK_RE.search(body)),
        "has_issue_ref": bool(ISSUE_RE.search(body)),
        "has_scope_or_acceptance": any(k in body for k in ("ISOLATION", "acceptance", "Acceptance", "scope", "Prove:", "Prove ")),
        "has_report_or_evidence": any(k in body.lower() for k in ("evidence", "report", "commit")),
    }


def window_metrics(con, log_path, sess_ids, lo_dt, hi_dt, project=DEFAULT_PROJECT):
    """Measure one bounded window. Pure/importable: no module-global state."""
    lo, hi = ms(lo_dt), ms(hi_dt)
    duration_s = max(0, int((hi_dt - lo_dt).total_seconds()))
    out = {
        "window": {
            "from_utc": lo_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "to_utc": hi_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "duration_s": duration_s,
            "duration_hours": round(duration_s / 3600.0, 6),
        },
        "orchestrator": {}, "hy4_flash_model": {}, "briefs": {}, "compaction_log_lines": [],
    }
    # ---- orchestrator request metrics ----
    reqs = []
    by_model = collections.defaultdict(lambda: {"n": 0, "output": 0, "reasoning": 0})
    orch_comp = collections.Counter()
    orch_comp_status = collections.Counter()
    orch_comp_reason = collections.Counter()
    all_sids = [r[0] for r in con.execute("select id from session_v2 where agent='orchestrator' and project_id=(select id from project where worktree=?)", (project,))]
    orch_set = set(all_sids) | set(sess_ids)
    for sid, data in con.execute("select session_id, data from session_message where type='assistant'"):
        if sid not in orch_set:
            continue
        try:
            d = json.loads(data)
        except Exception:
            continue
        tc = (d.get("time") or {}).get("created") or 0
        if tc < lo or tc >= hi:
            continue
        tok = d.get("tokens") or {}
        o, r_ = int(tok.get("output") or 0), int(tok.get("reasoning") or 0)
        reqs.append((o, r_))
        m = d.get("model") or {}
        k = "%s/%s#%s" % (m.get("providerID"), m.get("id"), m.get("variant"))
        by_model[k]["n"] += 1; by_model[k]["output"] += o; by_model[k]["reasoning"] += r_
    for sid, tc, data in con.execute("select session_id, time_created, data from session_message where type='compaction'"):
        if sid in orch_set and lo <= tc < hi:
            try:
                d = json.loads(data)
            except Exception:
                d = {}
            m = d.get("model") or {}
            orch_comp["%s/%s#%s" % (m.get("providerID"), m.get("id"), m.get("variant"))] += 1
            orch_comp_status[str(d.get("status"))] += 1
            orch_comp_reason[str(d.get("reason"))] += 1
    tot_o = sum(x[0] for x in reqs); tot_r = sum(x[1] for x in reqs)
    outs = sorted(x[0] + x[1] for x in reqs)
    out["orchestrator"] = {
        "requests": len(reqs),
        "output_tokens": tot_o,
        "reasoning_tokens": tot_r,
        "reasoning_share_pct": pct(tot_r, tot_o + tot_r),
        "output_plus_reasoning_tokens": tot_o + tot_r,
        "budget_per_request_p50": round(percentile(outs, 0.5) or 0, 1),
        "budget_per_request_p90": round(percentile(outs, 0.9) or 0, 1),
        "budget_per_request_max": outs[-1] if outs else None,
        "empty_output_requests": sum(1 for o, _ in reqs if o == 0),
        "zero_reasoning_requests": sum(1 for _, r_ in reqs if r_ == 0),
        "by_model": {k: by_model[k] for k in sorted(by_model)},
        "affected_model_orchestrator_requests": sum(v["n"] for k, v in by_model.items() if k.startswith("opencode-go/hy4-flash#default")),
        "compaction_events": sum(orch_comp.values()),
        "compaction_by_model": {k: orch_comp[k] for k in sorted(orch_comp)},
        "compaction_by_status": {k: orch_comp_status[k] for k in sorted(orch_comp_status)},
        "compaction_by_reason": {k: orch_comp_reason[k] for k in sorted(orch_comp_reason)},
        "orchestrator_sessions_in_project": len(all_sids),
    }
    # ---- model-level hy4-flash view ----
    hy = collections.defaultdict(lambda: {"n": 0, "output": 0, "reasoning": 0, "zero_reasoning": 0, "max_output": 0, "empty_output": 0})
    for sid, data in con.execute("select session_id, data from session_message where type='assistant'"):
        try:
            d = json.loads(data)
        except Exception:
            continue
        m = d.get("model") or {}
        if m.get("providerID") != "opencode-go" or m.get("id") != "hy4-flash":
            continue
        tc = (d.get("time") or {}).get("created") or 0
        if tc < lo or tc >= hi:
            continue
        tok = d.get("tokens") or {}
        o, r_ = int(tok.get("output") or 0), int(tok.get("reasoning") or 0)
        a = hy[str(m.get("variant"))]
        a["n"] += 1; a["output"] += o; a["reasoning"] += r_
        a["zero_reasoning"] += 1 if r_ == 0 else 0
        a["empty_output"] += 1 if o == 0 else 0
        a["max_output"] = max(a["max_output"], o)
    for k, a in hy.items():
        a["reasoning_share_pct"] = pct(a["reasoning"], a["output"] + a["reasoning"])
    out["hy4_flash_model"] = {"by_variant": {k: hy[k] for k in sorted(hy)},
                              "total": sum(a["n"] for a in hy.values()),
                              "default_variant_requests": hy.get("default", {}).get("n", 0)}
    # ---- briefs: first user message of child sessions of orchestrator sessions ----
    briefs = []
    for sid, parent, tc in con.execute("select id, parent_id, time_created from session_v2 where parent_id is not null"):
        if parent not in orch_set or tc < lo or tc >= hi:
            continue
        row = con.execute("select data from session_message where session_id=? and type='user' order by seq limit 1", (sid,)).fetchone()
        if not row:
            continue
        try:
            text = (json.loads(row[0]) or {}).get("text") or ""
        except Exception:
            text = ""
        if text:
            b = brief_metrics(text); b["child_session"] = sid
            # brief is valid only when it carries the harness/dispatch provenance or task id
            briefs.append(b)
    bchars = sorted(b["chars"] for b in briefs)
    out["briefs"] = {
        "count": len(briefs),
        "chars_p50": round(percentile(bchars, 0.5) or 0, 1),
        "chars_p90": round(percentile(bchars, 0.9) or 0, 1),
        "chars_max": bchars[-1] if bchars else None,
        "over_guideline_count": sum(1 for b in briefs if b["over_guideline"]),
        "with_task_id": sum(1 for b in briefs if b["has_task_id"]),
        "with_issue_ref": sum(1 for b in briefs if b["has_issue_ref"]),
        "with_scope_or_acceptance": sum(1 for b in briefs if b["has_scope_or_acceptance"]),
        "with_report_or_evidence": sum(1 for b in briefs if b["has_report_or_evidence"]),
        "samples": [{"child": b["child_session"], "chars": b["chars"], "over_guideline": b["over_guideline"]} for b in briefs[:5]],
    }
    # ---- background compaction failures in log touching orchestrator sessions ----
    if os.path.exists(log_path):
        fail = []
        for line in _read_log_lines(log_path):
            if "compaction" not in line or "role=server" not in line:
                continue
            m = TS_RE.match(line)
            if not m:
                continue
            ts = parse_ts(m.group(1))
            if not (lo_dt <= ts < hi_dt):
                continue
            sm = re.search(r"sessionID=(\w+)", line)
            if sm and sm.group(1) in orch_set:
                fail.append({"utc": m.group(1), "message": m.group(4), "sessionID": sm.group(1)})
        out["compaction_log_lines"] = fail
    return out


def compute_rates(window):
    """Normalize one window's raw counts into comparable rates (pure)."""
    win = window.get("window") or {}
    dur_h = win.get("duration_hours")
    if dur_h is None:
        if win.get("from_utc") and win.get("to_utc"):
            dur_h = max(0.0, (parse_ts(win["to_utc"]) - parse_ts(win["from_utc"])).total_seconds() / 3600.0)
        else:
            dur_h = 0.0
    dur_h = float(dur_h)
    orch = window.get("orchestrator") or {}
    briefs = window.get("briefs") or {}
    n = int(orch.get("requests") or 0)
    c = int(orch.get("compaction_events") or 0)
    b = int(briefs.get("count") or 0)
    o = int(briefs.get("over_guideline_count") or 0)
    return {
        "duration_hours": round(dur_h, 4),
        "orchestrator_requests": n,
        "orchestrator_requests_per_hour": round(n / dur_h, 2) if dur_h > 0 else None,
        "compactions_per_100_requests": round(100.0 * c / n, 3) if n > 0 else None,
        "compactions_per_hour": round(c / dur_h, 3) if dur_h > 0 else None,
        "briefs": b,
        "briefs_per_hour": round(b / dur_h, 2) if dur_h > 0 else None,
        "brief_over_guideline_rate_pct": pct(o, b),
    }


def evaluate_verdict(pre, post, min_post_default=MIN_POST_HY4_DEFAULT_REQUESTS):
    """Deterministic verdict from window metrics using rate-normalized thresholds.

    Returns a dict: verdict, reasons, rollback_recommended, pre_rates, post_rates,
    thresholds, default_variant_post_requests, post_hy4_total.
    """
    pre_rates = compute_rates(pre)
    post_rates = compute_rates(post)
    post_default = int(post["hy4_flash_model"].get("default_variant_requests") or 0)
    post_total = int(post["hy4_flash_model"].get("total") or 0)
    post_orch_affected = int(post["orchestrator"].get("affected_model_orchestrator_requests") or 0)
    reasons = []
    thresholds = {
        "compaction_rate_per_100_requests": None,
        "brief_over_guideline_rate_pct": None,
    }
    if post_default < min_post_default:
        verdict = "INCONCLUSIVE_NO_POST_CHANGE_SAMPLE"
        reasons.append(
            "post-change window has %d opencode-go/hy4-flash default-variant request(s) "
            "(< %d bounded-sample floor; %d total incl. explicit #none) and %d orchestrator request(s) on the affected model"
            % (post_default, min_post_default, post_total, post_orch_affected))
    else:
        verdict = "PASS_NO_REGRESSION"
        # (1) compaction frequency: rate per 100 orchestrator requests
        pre_rate = pre_rates["compactions_per_100_requests"]
        post_rate = post_rates["compactions_per_100_requests"]
        post_comp = int(post["orchestrator"].get("compaction_events") or 0)
        if pre_rate is not None and post_rate is not None:
            thr = round(pre_rate * ROLLBACK_COMPACTION_RATE_MULT + ROLLBACK_COMPACTION_RATE_MARGIN, 3)
            thresholds["compaction_rate_per_100_requests"] = thr
            if post_comp >= MIN_POST_COMPACTIONS_FOR_TRIP and post_rate > thr:
                verdict = "FAIL_ROLLBACK_RECOMMENDED"
                reasons.append(
                    "compaction rate increased: %s/100 req POST (%d compactions) > %s/100 req threshold; PRE was %s/100 req (%s/h)"
                    % (post_rate, post_comp, thr, pre_rate, pre_rates["compactions_per_hour"]))
        # (2) brief quality: over-guideline rate in percent
        if post_rates["briefs"] >= MIN_POST_BRIEFS_FOR_RATE_CHECK:
            pre_pct = pre_rates["brief_over_guideline_rate_pct"]
            post_pct = post_rates["brief_over_guideline_rate_pct"]
            thr_pct = round(min(ROLLBACK_BRIEF_RATE_CAP_PCT,
                                pre_pct + max(ROLLBACK_BRIEF_RATE_MARGIN_PCT, pre_pct * 0.25)), 1)
            thresholds["brief_over_guideline_rate_pct"] = thr_pct
            if post_pct > thr_pct:
                verdict = "FAIL_ROLLBACK_RECOMMENDED"
                reasons.append(
                    "brief over-guideline rate increased: %s%% POST (%d briefs) > %s%% threshold; PRE was %s%%"
                    % (post_pct, post_rates["briefs"], thr_pct, pre_pct))
    return {
        "verdict": verdict,
        "reasons": reasons,
        "rollback_recommended": verdict == "FAIL_ROLLBACK_RECOMMENDED",
        "pre_rates": pre_rates,
        "post_rates": post_rates,
        "thresholds": thresholds,
        "default_variant_post_requests": post_default,
        "post_hy4_total": post_total,
        "post_change_sample_present": post_default >= min_post_default,
    }


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description="T390 deterministic reasoning-setting impact sampler")
    ap.add_argument("--db", default=os.path.join(os.environ.get("USERPROFILE", os.path.expanduser("~")), ".local", "share", "opencode", "opencode.db"))
    ap.add_argument("--log", default=os.path.join(os.environ.get("USERPROFILE", os.path.expanduser("~")), ".local", "share", "opencode", "log", "opencode.log"))
    ap.add_argument("--config", default=os.path.join(os.environ.get("USERPROFILE", os.path.expanduser("~")), ".config", "opencode", "opencode.json"))
    ap.add_argument("--project", default=DEFAULT_PROJECT)
    ap.add_argument("--orchestrator-session", default=DEFAULT_ORCH_SESSION)
    ap.add_argument("--applied", default=APPLIED_AT)
    ap.add_argument("--pre-days", type=int, default=7)
    ap.add_argument("--now", help="reference UTC time (default: system UTC now)")
    ap.add_argument("--out", default=here)
    # T1143(#1190): no module-global args - window_metrics/evaluate_verdict stay pure
    # and importable; every input is a local/argument.
    a = ap.parse_args()

    if not os.path.exists(a.db):
        print("T390: ERROR: database not found:", a.db); return 2
    now_dt = parse_ts(a.now) if a.now else datetime.datetime.now(datetime.UTC).replace(microsecond=0)
    applied_dt = parse_ts(a.applied)

    restart = detect_restart(a.log, applied_dt)
    if not restart:
        print("T390: ERROR: no server restart found after application time in log"); return 2
    eff_dt = parse_ts(restart["effective_restart_utc"])
    pre_lo = eff_dt - datetime.timedelta(days=a.pre_days)

    con, work = open_snapshot(a.db)
    try:
        snap_last = con.execute("select max(time_updated) from session_message").fetchone()[0]
        cfg = config_check(a.config)
        pre = window_metrics(con, a.log, {a.orchestrator_session}, pre_lo, eff_dt, project=a.project)
        post = window_metrics(con, a.log, {a.orchestrator_session}, eff_dt, now_dt, project=a.project)
    finally:
        con.close(); shutil.rmtree(work, ignore_errors=True)

    # ---- verdict (deterministic, rate-normalized rules) ----
    ev = evaluate_verdict(pre, post)
    verdict = ev["verdict"]
    reasons = ev["reasons"]
    post_hy4_default = ev["default_variant_post_requests"]
    post_hy4_total = ev["post_hy4_total"]
    sample = {
        "task": "T390", "issue": 480, "generated_by": "T390 deterministic sampler (no inference)",
        "now_utc": now_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "db_last_write_utc": utc(snap_last),
        "applied_utc": applied_dt.strftime("%Y-%m-%dT%H:%M:%SZ"),
        "effective_restart": restart,
        "config": cfg,
        "pre_window": pre,
        "post_window": post,
        "pre_rates": ev["pre_rates"],
        "post_rates": ev["post_rates"],
        "rollback_thresholds": ev["thresholds"],
        "verdict": verdict,
        "verdict_reasons": reasons,
        "rollback_recommended": ev["rollback_recommended"],
        "post_change_sample_present": ev["post_change_sample_present"],
        "min_post_hy4_default_requests_floor": MIN_POST_HY4_DEFAULT_REQUESTS,
        "min_post_hy4_requests_floor": MIN_POST_HY4_REQUESTS,
    }
    os.makedirs(a.out, exist_ok=True)
    rep = os.path.join(a.out, "sample-report.json")
    with open(rep, "w", encoding="utf-8", newline="\n") as f:
        json.dump(sample, f, indent=2, sort_keys=True); f.write("\n")

    # ---- text summary ----
    def line(k, v): return "%-34s %s" % (k + ":", v)
    p, q = pre, post
    L = []
    L.append("T390 (#480) reasoning-setting impact sample - %s" % sample["now_utc"])
    L.append("applied_utc=%s  effective_restart=%s (run %s; previous run last %s)" % (sample["applied_utc"], restart["effective_restart_utc"], restart["run_id"], restart["previous_run_last_utc"]))
    L.append("config: opencode-go.models.hy4-flash.settings=%s sha256=%s" % (json.dumps(cfg["opencode_go_hy4_flash_settings"]), cfg["path_sha256"]))
    L.append("")
    L.append("window PRE  %s .. %s" % (p["window"]["from_utc"], p["window"]["to_utc"]))
    L.append("  orchestrator: requests=%d (affected-model=%d) output=%d reasoning=%d share=%.1f%% budget_p50=%s p90=%s max=%s empty_out=%d zero_reason=%d compactions=%d %s" % (
        p["orchestrator"]["requests"], p["orchestrator"]["affected_model_orchestrator_requests"], p["orchestrator"]["output_tokens"], p["orchestrator"]["reasoning_tokens"], p["orchestrator"]["reasoning_share_pct"],
        p["orchestrator"]["budget_per_request_p50"], p["orchestrator"]["budget_per_request_p90"], p["orchestrator"]["budget_per_request_max"],
        p["orchestrator"]["empty_output_requests"], p["orchestrator"]["zero_reasoning_requests"], p["orchestrator"]["compaction_events"],
        json.dumps(p["orchestrator"]["compaction_by_status"], sort_keys=True)))
    L.append("  briefs: n=%d chars_p50=%s p90=%s max=%s over_1500=%d task_id=%d issue=%d scope=%d report=%d" % (
        p["briefs"]["count"], p["briefs"]["chars_p50"], p["briefs"]["chars_p90"], p["briefs"]["chars_max"], p["briefs"]["over_guideline_count"],
        p["briefs"]["with_task_id"], p["briefs"]["with_issue_ref"], p["briefs"]["with_scope_or_acceptance"], p["briefs"]["with_report_or_evidence"]))
    L.append("  hy4-flash (opencode-go) by variant: %s" % json.dumps(p["hy4_flash_model"]["by_variant"], sort_keys=True))
    L.append("window POST %s .. %s" % (q["window"]["from_utc"], q["window"]["to_utc"]))
    L.append("  orchestrator: requests=%d (affected-model=%d) output=%d reasoning=%d compactions=%d" % (
        q["orchestrator"]["requests"], q["orchestrator"]["affected_model_orchestrator_requests"], q["orchestrator"]["output_tokens"], q["orchestrator"]["reasoning_tokens"], q["orchestrator"]["compaction_events"]))
    L.append("  briefs: n=%d" % q["briefs"]["count"])
    L.append("  hy4-flash (opencode-go) by variant: %s (total=%d, default-variant=%d)" % (json.dumps(q["hy4_flash_model"]["by_variant"], sort_keys=True), post_hy4_total, post_hy4_default))
    L.append("")
    L.append("rate normalization (per request / per hour):")
    L.append("  PRE : duration_h=%.2f compactions/100req=%s compactions/h=%s brief_over_rate=%s%%" % (
        ev["pre_rates"]["duration_hours"], ev["pre_rates"]["compactions_per_100_requests"], ev["pre_rates"]["compactions_per_hour"], ev["pre_rates"]["brief_over_guideline_rate_pct"]))
    L.append("  POST: duration_h=%.2f compactions/100req=%s compactions/h=%s brief_over_rate=%s%%" % (
        ev["post_rates"]["duration_hours"], ev["post_rates"]["compactions_per_100_requests"], ev["post_rates"]["compactions_per_hour"], ev["post_rates"]["brief_over_guideline_rate_pct"]))
    L.append("  thresholds: compaction/100req=%s  brief_over_rate=%s%%  floor=%d default-variant hy4-flash post requests" % (
        ev["thresholds"]["compaction_rate_per_100_requests"], ev["thresholds"]["brief_over_guideline_rate_pct"], MIN_POST_HY4_DEFAULT_REQUESTS))
    L.append("")
    L.append("VERDICT: %s  rollback_recommended=%s  (%s)" % (verdict, sample["rollback_recommended"], "; ".join(reasons) or "post-change sample evaluated"))
    txt = "\n".join(L) + "\n"
    with open(os.path.join(a.out, "sample-summary.txt"), "w", encoding="utf-8", newline="\n") as f:
        f.write(txt)
    print(txt, end="")
    return 0 if verdict == "PASS_NO_REGRESSION" else (1 if verdict == "FAIL_ROLLBACK_RECOMMENDED" else 3)


if __name__ == "__main__":
    sys.exit(main())
