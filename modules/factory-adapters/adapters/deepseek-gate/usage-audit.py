#!/usr/bin/env python3
"""DeepSeek API usage audit for the OpenCode session database (read-only).

Reads a *snapshot copy* of the OpenCode v2 SQLite database (opencode.db + WAL +
SHM copied together to a temp directory) and reports request-level token usage,
cache hit/miss behaviour, billable-vs-local provider split, and DeepSeek
list-price cost. Nothing is written to the source database, the live config or
the live state.

Background: docs/reports/20261217-deepseek-usage-audit.md (T054, issue #110).

Data model (OpenCode v2 schema):
  session_v2                          per-session roll-up and model/agent
  session_message (type='assistant')  one row per model request; data JSON has
      model {providerID,id,variant}, tokens {input, output, reasoning,
      cache{read,write}}, cost (provider-reported USD), time.created (ms epoch)
  session_part (type='tool')          tool call name/args/result payload

Cost model (DeepSeek list price for `deepseek-flash`, fetched 2026-12-17 from
https://api-docs.deepseek.com/quick_start/pricing):
    cache-hit input : off-peak $0.003 | peak $0.006   per 1M
    cache-miss input: off-peak $0.15  | peak $0.30    per 1M
    output          : off-peak $0.60  | peak $1.20    per 1M
Peak hours are 01:00-04:00 and 06:00-10:00 UTC, Monday-Friday, excluding
Chinese public holidays (the holiday calendar is not bundled here, so a CN
holiday falling on a weekday would be counted as peak). Reasoning tokens are
billed at the output rate. OpenCode's own `cost` field uses the flat OFF-PEAK
rates only (verified by exact fit on 2026-12-16 data); this script reports both.

Usage:
  python tools/deepseek-usage-audit.py
  python tools/deepseek-usage-audit.py --out .harness/evidence/T054/out
  python tools/deepseek-usage-audit.py --db <path-to-opencode.db> --day 2026-12-16

Stdlib only (Python 3.12). Exit 0 on success, 2 when the database cannot be
read.
"""
import argparse
import collections
import csv
import datetime
import json
import os
import shutil
import sqlite3
import statistics
import sys
import tempfile

# USD per 1M tokens: DeepSeek list price for deepseek-flash (see module docstring)
PRICE = {
    "hit": {"peak": 0.006, "off": 0.003},
    "miss": {"peak": 0.30, "off": 0.15},
    "out": {"peak": 1.20, "off": 0.60},
}
PEAK_WINDOWS_UTC = ((1, 4), (6, 10))  # start-inclusive, end-exclusive
LOCAL_PROVIDERS = ("basalt", "llama-local", "ollama", "filetest")
EXTERNAL_PROVIDERS = ("deepseek", "opencode-go", "opencode", "google", "huggingface")
METERED_PROVIDER = "deepseek"  # the only provider whose per-token spend appears in `cost`
BREAK_HIT_RATIO = 30.0         # a cache break is a request below this hit ratio ...
BREAK_MIN_MISS = 10000        # ... with at least this many cache-miss input tokens


def is_peak(ts_ms):
    dt = datetime.datetime.fromtimestamp(ts_ms / 1000, datetime.UTC)
    if dt.weekday() >= 5:  # Sat/Sun
        return False
    return any(start <= dt.hour < end for start, end in PEAK_WINDOWS_UTC)


def utc(ts_ms):
    return datetime.datetime.fromtimestamp(ts_ms / 1000, datetime.UTC)


def priced_cost(miss, hit, out, reason, peak):
    band = "peak" if peak else "off"
    return (miss * PRICE["miss"][band]
            + hit * PRICE["hit"][band]
            + (out + reason) * PRICE["out"][band]) / 1_000_000.0


def pct(values, p):
    if not values:
        return 0
    values = sorted(values)
    k = max(0, min(len(values) - 1, int(round(p / 100.0 * (len(values) - 1)))))
    return values[k]


def snapshot_database(src, workdir):
    """Copy db + -wal + -shm together so the WAL is folded into the copy."""
    dst = os.path.join(workdir, "opencode.db")
    shutil.copy2(src, dst)
    for suffix in ("-wal", "-shm"):
        if os.path.exists(src + suffix):
            shutil.copy2(src + suffix, dst + suffix)
    return dst


def model_key(d):
    m = d.get("model") or {}
    return "%s/%s%s" % (m.get("providerID"), m.get("id"),
                       ":" + str(m.get("variant")) if m.get("variant") else "")


def load(con):
    sessions = {}
    for row in con.execute(
            "select id, parent_id, title, agent, model, cost, time_created, time_updated from session_v2"):
        sessions[row[0]] = {
            "id": row[0], "parent_id": row[1], "title": row[2] or "", "agent": row[3] or "",
            "model": row[4], "cost": row[5] or 0.0, "created": row[6] or 0, "updated": row[7] or 0,
        }
    requests = []
    for sid, data in con.execute("select session_id, data from session_message where type='assistant'"):
        d = json.loads(data)
        ts = (d.get("time") or {}).get("created")
        if not ts:
            continue
        m = d.get("model") or {}
        t = d.get("tokens") or {}
        cache = t.get("cache") or {}
        requests.append({
            "session_id": sid, "ts": ts,
            "utc": utc(ts).strftime("%Y-%m-%d %H:%M:%S"), "day": utc(ts).strftime("%Y-%m-%d"),
            "agent": d.get("agent") or "",
            "model": model_key(d),
            "provider": m.get("providerID") or "",
            "variant": m.get("variant") or "",
            "miss": int(t.get("input") or 0), "hit": int(cache.get("read") or 0),
            "cache_write": int(cache.get("write") or 0),
            "out": int(t.get("output") or 0), "reason": int(t.get("reasoning") or 0),
            "prompt": int(t.get("input") or 0) + int(cache.get("read") or 0),
            "reported_cost": float(d.get("cost") or 0.0),
            "peak": is_peak(ts), "finish": d.get("finish") or "",
        })
    requests.sort(key=lambda r: r["ts"])
    return sessions, requests


def root_of(sessions, sid):
    seen = set()
    cur = sid
    while cur and cur in sessions and cur not in seen:
        seen.add(cur)
        parent = sessions[cur].get("parent_id")
        if not parent:
            return cur
        cur = parent
    return sid


def cache_breaks(sessions, requests):
    """Requests whose prompt prefix was largely not reused, with context.

    The cause column is descriptive, not causal: it records what arrived since
    the previous request in the same session and how the previous request
    behaved. A full miss after a 99% hit is a provider-side cache
    eviction/expiry, not something the conversation log explains.
    """
    first, last = {}, {}
    for r in requests:
        first.setdefault(r["session_id"], r["ts"])
        last[r["session_id"]] = r["ts"]
    children = collections.defaultdict(list)
    for s in sessions.values():
        if s["parent_id"]:
            children[s["parent_id"]].append(s["id"])

    events = []
    prev_by_session = {}
    for r in requests:
        p = r["prompt"]
        ratio = 100.0 * r["hit"] / p if p else 0.0
        prev = prev_by_session.get(r["session_id"])
        gap_s = (r["ts"] - prev["ts"]) / 1000.0 if prev else None
        prev_ratio = (100.0 * prev["hit"] / prev["prompt"]) if prev and prev["prompt"] else None
        active_children = sum(1 for cid in children.get(r["session_id"], [])
                              if cid in first and first[cid] <= r["ts"] <= last.get(cid, 0) + 120_000)
        if p and ratio < BREAK_HIT_RATIO and r["miss"] >= BREAK_MIN_MISS:
            if prev is None:
                cause = "session_first_request"
            elif prev["model"] != r["model"]:
                cause = "model_or_variant_switch"
            elif gap_s is not None and gap_s > 1800:
                cause = "cache_expiry_after_idle"
            else:
                cause = "unexplained_full_miss"
            events.append(dict(
                utc=r["utc"], session_id=r["session_id"],
                title=sessions.get(r["session_id"], {}).get("title", "")[:60],
                model=r["model"], cache_miss_in=r["miss"], cache_hit_in=r["hit"],
                hit_ratio_pct=round(ratio, 1), output=r["out"], reasoning=r["reason"],
                peak="peak" if r["peak"] else "off", cause=cause,
                gap_s=round(gap_s, 1) if gap_s is not None else "",
                prev_hit_ratio_pct=round(prev_ratio, 1) if prev_ratio is not None else "",
                active_child_sessions=active_children,
                list_cost_usd=round(priced_cost(r["miss"], r["hit"], r["out"], r["reason"], r["peak"]), 6),
            ))
        prev_by_session[r["session_id"]] = r
    events.sort(key=lambda e: e["utc"])
    return events


def tool_stats(con, ds_session_ids):
    """Tool payloads in DeepSeek sessions + carried-token upper bound."""
    msg_sess = {}
    per_session_seq = collections.defaultdict(list)
    for mid, sid, seq, data in con.execute(
            "select id, session_id, seq, data from session_message where type='assistant'"):
        d = json.loads(data)
        if (d.get("model") or {}).get("providerID") == METERED_PROVIDER:
            msg_sess[mid] = sid
            per_session_seq[sid].append((seq, mid))
    rows = []
    for mid, data in con.execute("select message_id, data from session_part where type='tool'"):
        sid = msg_sess.get(mid)
        if not sid:
            continue
        d = json.loads(data)
        state = d.get("state") or {}
        text = "".join(c.get("text") or "" for c in (state.get("content") or []) if isinstance(c, dict))
        args = state.get("input") or {}
        rows.append({
            "session_id": sid, "tool": d.get("name") or "", "chars": len(text),
            "status": state.get("status") or "",
            "cmd": (args.get("command") or args.get("filePath") or args.get("pattern")
                    or args.get("url") or args.get("description") or "")[:120],
            "args": json.dumps(args, sort_keys=True),
        })
    # Carried tokens: a tool result stays in the context of every later request
    # in its session, so its token count is re-billed as cache-hit input each time.
    tokens_by_msg = collections.Counter()
    for mid, data in con.execute("select message_id, data from session_part where type='tool'"):
        if mid not in msg_sess:
            continue
        d = json.loads(data)
        state = d.get("state") or {}
        text = "".join(c.get("text") or "" for c in (state.get("content") or []) if isinstance(c, dict))
        tokens_by_msg[mid] += len(text) / 4.0
    carried = collections.Counter()
    for sid, seqs in per_session_seq.items():
        cum = 0.0
        total = 0.0
        for seq, mid in sorted(seqs):
            total += cum
            cum += tokens_by_msg.get(mid, 0.0)
        carried[sid] = total
    return rows, carried


def write_csv(path, header, rows):
    with open(path, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(header)
        w.writerows(rows)


def main():
    ap = argparse.ArgumentParser(description="Read-only DeepSeek usage audit of the OpenCode DB.")
    ap.add_argument("--db", default=os.path.expanduser("~/.local/share/opencode/opencode.db"),
                    help="path to opencode.db (source; copied before reading)")
    ap.add_argument("--out", default=None, help="directory for CSV/JSON evidence outputs")
    ap.add_argument("--day", default=None, help="UTC day (YYYY-MM-DD) for a detailed cost breakdown")
    ap.add_argument("--quiet", action="store_true", help="write outputs without printing tables")
    a = ap.parse_args()

    if not os.path.exists(a.db):
        print("database not found: %s" % a.db, file=sys.stderr)
        return 2
    workdir = tempfile.mkdtemp(prefix="deepseek-usage-audit-")
    try:
        snap = snapshot_database(a.db, workdir)
        con = sqlite3.connect("file:%s?mode=ro" % snap.replace("\\", "/"), uri=True)
        sessions, requests = load(con)

        ds = [r for r in requests if r["provider"] == METERED_PROVIDER]
        local = [r for r in requests if r["provider"] in LOCAL_PROVIDERS]
        ext = [r for r in requests if r["provider"] in EXTERNAL_PROVIDERS]
        other = [r for r in requests if r not in local and r not in ext]

        def say(*args):
            if not a.quiet:
                print(*args)

        say("OpenCode DB snapshot: %s" % a.db)
        say("Requests: %d total | %d local (not billed) | %d external | %d metered DeepSeek | %d unclassified"
            % (len(requests), len(local), len(ext), len(ds), len(other)))

        # ---------------- provider/model table ----------------
        by_model = collections.defaultdict(lambda: collections.Counter())
        for r in requests:
            c = by_model[r["model"]]
            c["n"] += 1
            c["miss"] += r["miss"]; c["hit"] += r["hit"]
            c["out"] += r["out"]; c["reason"] += r["reason"]
            c["reported"] += r["reported_cost"]
            if r["provider"] == METERED_PROVIDER:
                c["list"] += priced_cost(r["miss"], r["hit"], r["out"], r["reason"], r["peak"])
        say("\nRequests by model (all providers; only `deepseek` reports per-token cost):")
        say("%-50s %6s %11s %12s %8s %9s %8s %11s" % (
            "model", "reqs", "miss_in", "hit_in", "output", "reasoning", "hit%", "reported$"))
        for k in sorted(by_model, key=lambda k: -by_model[k]["n"]):
            c = by_model[k]
            tot = c["hit"] + c["miss"]
            say("%-50s %6d %11d %12d %8d %9d %7.1f%% %11.6f" % (
                k, c["n"], c["miss"], c["hit"], c["out"], c["reason"],
                100.0 * c["hit"] / tot if tot else 0.0, c["reported"]))

        # ---------------- by day/provider ----------------
        by_day = collections.defaultdict(lambda: collections.Counter())
        for r in requests:
            c = by_day[(r["day"], r["provider"])]
            c["n"] += 1; c["miss"] += r["miss"]; c["hit"] += r["hit"]
            c["out"] += r["out"]; c["reason"] += r["reason"]; c["reported"] += r["reported_cost"]
            c["peak"] += 1 if r["peak"] else 0
            if r["provider"] == METERED_PROVIDER:
                c["list"] += priced_cost(r["miss"], r["hit"], r["out"], r["reason"], r["peak"])

        # ---------------- DeepSeek cost decomposition ----------------
        def decompose(rs):
            miss = sum(r["miss"] for r in rs); hit = sum(r["hit"] for r in rs)
            out = sum(r["out"] for r in rs); reason = sum(r["reason"] for r in rs)
            parts = {"cache_miss_input": 0.0, "cache_hit_input": 0.0,
                     "output": 0.0, "reasoning": 0.0}
            for r in rs:
                band = "peak" if r["peak"] else "off"
                parts["cache_miss_input"] += r["miss"] * PRICE["miss"][band] / 1e6
                parts["cache_hit_input"] += r["hit"] * PRICE["hit"][band] / 1e6
                parts["output"] += r["out"] * PRICE["out"][band] / 1e6
                parts["reasoning"] += r["reason"] * PRICE["out"][band] / 1e6
            return dict(requests=len(rs), miss=miss, hit=hit, out=out, reason=reason,
                        parts=parts, total=sum(parts.values()),
                        reported=sum(r["reported_cost"] for r in rs))

        if ds:
            dec = decompose(ds)
            say("\nDeepSeek direct (metered): %d requests, %s .. %s UTC"
                % (len(ds), ds[0]["utc"], ds[-1]["utc"]))
            say("  tokens: miss_in=%d hit_in=%d output=%d reasoning=%d | input cache-hit ratio %.1f%%"
                % (dec["miss"], dec["hit"], dec["out"], dec["reason"],
                   100.0 * dec["hit"] / (dec["hit"] + dec["miss"]) if dec["hit"] + dec["miss"] else 0))
            say("  reported cost $%.6f | DeepSeek list cost (peak-aware) $%.6f"
                % (dec["reported"], dec["total"]))
            for k, v in dec["parts"].items():
                say("    %-17s $%.6f (%4.1f%%)" % (k, v, 100.0 * v / dec["total"] if dec["total"] else 0))
            say("  prompt tokens/request: p50=%d p90=%d max=%d"
                % (pct([r["prompt"] for r in ds], 50), pct([r["prompt"] for r in ds], 90),
                   max(r["prompt"] for r in ds)))
            for label, flag in (("off-peak", False), ("peak", True)):
                sub = [r for r in ds if r["peak"] == flag]
                if not sub:
                    continue
                c = sum(priced_cost(r["miss"], r["hit"], r["out"], r["reason"], r["peak"]) for r in sub)
                say("  %-8s %3d requests (%.0f%%), list cost $%.6f (%.0f%%)"
                    % (label, len(sub), 100.0 * len(sub) / len(ds), c,
                       100.0 * c / dec["total"] if dec["total"] else 0))

        # ---------------- cache breaks ----------------
        breaks = cache_breaks(sessions, requests)
        ds_breaks = [e for e in breaks if e["model"].startswith(METERED_PROVIDER + "/")]
        if ds:
            bmiss = sum(e["cache_miss_in"] for e in ds_breaks)
            say("\nCache-break requests (hit ratio < %.0f%%, miss >= %d): %d of %d DeepSeek requests; "
                "%d miss tokens (%.1f%% of DeepSeek miss); list cost $%.4f"
                % (BREAK_HIT_RATIO, BREAK_MIN_MISS, len(ds_breaks), len(ds), bmiss,
                   100.0 * bmiss / sum(r["miss"] for r in ds) if ds else 0,
                   sum(e["list_cost_usd"] for e in ds_breaks)))
            for e in ds_breaks:
                say("    %s %-10s miss=%7d hit=%6d %5.1f%% %-5s %-26s gap=%8ss active_children=%d"
                    % (e["utc"], e["session_id"][-10:], e["cache_miss_in"], e["cache_hit_in"],
                       e["hit_ratio_pct"], e["peak"], e["cause"], e["gap_s"],
                       e["active_child_sessions"]))

        # ---------------- distributions ----------------
        prompts = [r["prompt"] for r in ds]
        misses = [r["miss"] for r in ds]
        outs = [r["out"] for r in ds]
        hit_ratios = [100.0 * r["hit"] / r["prompt"] if r["prompt"] else 0 for r in ds]
        top_miss = sorted(misses, reverse=True)[:max(1, len(misses) // 10)]
        dist = {
            "deepseek_requests": len(ds),
            "prompt_tokens": {"p50": pct(prompts, 50), "p90": pct(prompts, 90),
                              "max": max(prompts) if prompts else 0,
                              "mean": round(statistics.fmean(prompts), 0) if prompts else 0},
            "cache_miss_per_request": {"p50": pct(misses, 50), "p90": pct(misses, 90),
                                       "max": max(misses) if misses else 0},
            "output_per_request": {"p50": pct(outs, 50), "p90": pct(outs, 90),
                                   "max": max(outs) if outs else 0},
            "hit_ratio_pct": {"p10": pct(hit_ratios, 10), "p50": pct(hit_ratios, 50),
                              "p90": pct(hit_ratios, 90)},
            "miss_tokens_total": sum(misses),
            "miss_tokens_top10pct_requests": sum(top_miss),
            "miss_concentration_top10pct_pct": round(100.0 * sum(top_miss) / sum(misses), 1) if sum(misses) else 0,
            "requests_over_100k_prompt": sum(1 for p in prompts if p > 100000),
            "requests_over_200k_prompt": sum(1 for p in prompts if p > 200000),
            "requests_under_10k_prompt": sum(1 for p in prompts if p < 10000),
        }

        # ---------------- tool payloads ----------------
        ds_sessions = {r["session_id"] for r in ds}
        tool_rows, carried = tool_stats(con, ds_sessions)
        tool_agg = collections.defaultdict(lambda: collections.Counter())
        for t in tool_rows:
            c = tool_agg[t["tool"]]
            c["n"] += 1; c["chars"] += t["chars"]
            c["max"] = max(c["max"], t["chars"])
            c["bad"] += 1 if t["status"] not in ("completed", "") else 0
            c["big"] += 1 if t["chars"] >= 20000 else 0
        carried_total = sum(carried.values())
        dist["deepseek_tool_calls"] = len(tool_rows)
        dist["deepseek_tool_result_chars"] = sum(t["chars"] for t in tool_rows)
        dist["deepseek_carried_tool_token_requests"] = int(carried_total)
        dist["deepseek_carried_tool_hit_cost_usd"] = round(carried_total * 0.003 / 1e6, 6)

        if ds:
            say("\nTool output in DeepSeek sessions: %d calls, %d chars (~%d tokens)"
                % (len(tool_rows), dist["deepseek_tool_result_chars"],
                   dist["deepseek_tool_result_chars"] // 4))
            for k in sorted(tool_agg, key=lambda k: -tool_agg[k]["chars"]):
                c = tool_agg[k]
                say("  %-10s calls=%4d chars=%8d avg=%6d max=%6d >=20k=%d non_completed=%d"
                    % (k, c["n"], c["chars"], c["chars"] // max(1, c["n"]), c["max"], c["big"], c["bad"]))
            say("  carried tool tokens (re-billed on every later request): %d "
                "-> $%.4f of cache-hit cost at off-peak" % (carried_total, carried_total * 0.003 / 1e6))

        # ---------------- per-day detail ----------------
        if a.day and ds:
            day = [r for r in ds if r["day"] == a.day]
            if day:
                d = decompose(day)
                say("\nDay %s: %d requests, miss=%d hit=%d output=%d reasoning=%d, hit ratio %.1f%%"
                    % (a.day, d["requests"], d["miss"], d["hit"], d["out"], d["reason"],
                       100.0 * d["hit"] / (d["hit"] + d["miss"]) if d["hit"] + d["miss"] else 0))
                for k, v in d["parts"].items():
                    say("  %-17s $%.6f (%4.1f%%)" % (k, v, 100.0 * v / d["total"] if d["total"] else 0))
                say("  total $%.9f | reported $%.9f" % (d["total"], d["reported"]))
            else:
                say("\nDay %s: no DeepSeek requests" % a.day)

        # ---------------- outputs ----------------
        if a.out:
            os.makedirs(a.out, exist_ok=True)
            write_csv(os.path.join(a.out, "by_model.csv"),
                      ["model", "requests", "cache_miss_in", "cache_hit_in", "output", "reasoning",
                       "hit_ratio_pct", "reported_cost_usd", "deepseek_list_cost_usd"],
                      [[k, c["n"], c["miss"], c["hit"], c["out"], c["reason"],
                        round(100.0 * c["hit"] / (c["hit"] + c["miss"]), 1) if c["hit"] + c["miss"] else 0,
                        round(c["reported"], 6), round(c["list"], 6)]
                       for k, c in sorted(by_model.items(), key=lambda kv: -kv[1]["n"])])
            write_csv(os.path.join(a.out, "by_day.csv"),
                      ["day_utc", "provider", "requests", "peak_requests", "cache_miss_in",
                       "cache_hit_in", "output", "reasoning", "hit_ratio_pct",
                       "reported_cost_usd", "deepseek_list_cost_usd"],
                      [[k[0], k[1], c["n"], c["peak"], c["miss"], c["hit"], c["out"], c["reason"],
                        round(100.0 * c["hit"] / (c["hit"] + c["miss"]), 1) if c["hit"] + c["miss"] else 0,
                        round(c["reported"], 6), round(c["list"], 6)]
                       for k, c in sorted(by_day.items())])
            by_sess = collections.defaultdict(lambda: collections.Counter())
            for r in ds:
                c = by_sess[r["session_id"]]
                c["n"] += 1; c["miss"] += r["miss"]; c["hit"] += r["hit"]
                c["out"] += r["out"]; c["reason"] += r["reason"]; c["reported"] += r["reported_cost"]
                c["max_prompt"] = max(c["max_prompt"], r["prompt"])
            write_csv(os.path.join(a.out, "by_session.csv"),
                      ["session_id", "parent_id", "title", "agent", "requests", "cache_miss_in",
                       "cache_hit_in", "output", "reasoning", "hit_ratio_pct",
                       "avg_prompt_tokens", "max_prompt_tokens", "reported_cost_usd"],
                      [[sid, sessions.get(sid, {}).get("parent_id") or "",
                        (sessions.get(sid, {}).get("title") or "")[:80],
                        sessions.get(sid, {}).get("agent") or "", c["n"], c["miss"], c["hit"],
                        c["out"], c["reason"],
                        round(100.0 * c["hit"] / (c["hit"] + c["miss"]), 1) if c["hit"] + c["miss"] else 0,
                        round((c["miss"] + c["hit"]) / max(1, c["n"])), c["max_prompt"],
                        round(c["reported"], 6)]
                       for sid, c in sorted(by_sess.items(), key=lambda kv: -kv[1]["miss"])])
            write_csv(os.path.join(a.out, "requests_external.csv"),
                      ["utc", "session_id", "agent", "model", "variant", "peak", "cache_miss_in",
                       "cache_hit_in", "prompt_tokens", "output", "reasoning", "hit_ratio_pct",
                       "reported_cost_usd", "deepseek_list_cost_usd", "finish"],
                      [[r["utc"], r["session_id"], r["agent"], r["model"], r["variant"],
                        "peak" if r["peak"] else "off", r["miss"], r["hit"], r["prompt"],
                        r["out"], r["reason"],
                        round(100.0 * r["hit"] / r["prompt"], 1) if r["prompt"] else 0,
                        round(r["reported_cost"], 6),
                        round(priced_cost(r["miss"], r["hit"], r["out"], r["reason"], r["peak"]), 6)
                        if r["provider"] == METERED_PROVIDER else "",
                        r["finish"]] for r in ext])
            write_csv(os.path.join(a.out, "cache_breaks.csv"),
                      ["utc", "session_id", "title", "model", "cache_miss_in", "cache_hit_in",
                       "hit_ratio_pct", "output", "reasoning", "peak", "cause", "gap_s",
                       "prev_hit_ratio_pct", "active_child_sessions", "list_cost_usd"],
                      [[e[k] for k in ("utc", "session_id", "title", "model", "cache_miss_in",
                                       "cache_hit_in", "hit_ratio_pct", "output", "reasoning",
                                       "peak", "cause", "gap_s", "prev_hit_ratio_pct",
                                       "active_child_sessions", "list_cost_usd")] for e in ds_breaks])
            write_csv(os.path.join(a.out, "tool_usage.csv"),
                      ["tool", "calls", "result_chars_total", "avg_result_chars", "max_result_chars",
                       "calls_result_ge_20k", "non_completed"],
                      [[k, c["n"], c["chars"], c["chars"] // max(1, c["n"]), c["max"], c["big"], c["bad"]]
                       for k, c in sorted(tool_agg.items(), key=lambda kv: -kv[1]["chars"])])
            write_csv(os.path.join(a.out, "cost_decomposition.csv"),
                      ["day_utc", "band", "requests", "cache_miss_in", "cache_hit_in", "output",
                       "reasoning", "cache_miss_usd", "cache_hit_usd", "output_usd", "reasoning_usd",
                       "total_usd", "reported_usd"],
                      [[day, "mixed" if len({r["peak"] for r in rs}) > 1 else ("peak" if rs[0]["peak"] else "off"),
                        d["requests"], d["miss"],
                        d["hit"], d["out"], d["reason"], round(d["parts"]["cache_miss_input"], 6),
                        round(d["parts"]["cache_hit_input"], 6), round(d["parts"]["output"], 6),
                        round(d["parts"]["reasoning"], 6), round(d["total"], 6), round(d["reported"], 6)]
                       for day, rs in sorted(
                           ((day, [r for r in ds if r["day"] == day]) for day in {r["day"] for r in ds}),
                           key=lambda kv: kv[0])
                       for d in [decompose(rs)]])
            dist["reported_cost_total_usd"] = round(sum(r["reported_cost"] for r in requests), 6)
            dist["deepseek_list_cost_total_usd"] = round(
                sum(priced_cost(r["miss"], r["hit"], r["out"], r["reason"], r["peak"]) for r in ds), 6)
            dist["all_requests"] = len(requests)
            dist["local_requests"] = len(local)
            dist["external_requests"] = len(ext)
            dist["unclassified_requests"] = len(other)
            with open(os.path.join(a.out, "summary.json"), "w", encoding="utf-8") as f:
                json.dump(dist, f, indent=2, sort_keys=True)
            say("\nEvidence outputs written to %s" % a.out)
    finally:
        shutil.rmtree(workdir, ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
