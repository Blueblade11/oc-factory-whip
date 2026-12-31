#!/usr/bin/env python3
"""T1101 read-only inventory of non-archived OpenCode child (subagent) sessions.

Opens the OpenCode v2 SQLite database strictly read-only (`mode=ro` URI plus
`PRAGMA query_only=ON`), never issues a mutating statement, and emits a
deterministic JSON inventory for a given database snapshot + `--now` clock.

The report focuses on residual child sessions whose stored `session_v2.model`
records a given provider (default: `vercel`), the subject of T1101 (#1077), and
classifies them live vs stale by last activity. Full per-session rows are
included so a separate zero-mutation dry-run GC script can consume the JSON
without opening the database.
"""
import argparse
import json
import os
import sqlite3
import sys
from datetime import datetime, timezone


def parse_now(raw):
    if raw is None:
        return int(datetime.now(timezone.utc).timestamp() * 1000)
    s = str(raw).strip()
    if s.isdigit():
        v = int(s)
        return v * 1000 if v < 10 ** 12 else v
    txt = s.replace("Z", "+00:00")
    dt = datetime.fromisoformat(txt)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.timestamp() * 1000)


def iso_utc(ms):
    if ms is None:
        return None
    return datetime.fromtimestamp(ms / 1000.0, tz=timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ")


def parse_model(raw):
    if not raw:
        return {}, None, None, None
    try:
        obj = json.loads(raw)
    except (TypeError, ValueError):
        return {}, None, None, None
    if not isinstance(obj, dict):
        return {}, None, None, None
    return obj, obj.get("providerID"), obj.get("id"), obj.get("variant")


def bucket_for(active_now, age_ms):
    if active_now:
        return "active_now"
    hours = age_ms / 3600000.0
    if hours < 1:
        return "under_1h"
    if hours < 6:
        return "1h_to_6h"
    if hours < 24:
        return "6h_to_24h"
    if hours < 72:
        return "24h_to_72h"
    if hours < 168:
        return "3d_to_7d"
    return "over_7d"


def main():
    ap = argparse.ArgumentParser(
        description="Read-only inventory of non-archived OpenCode child sessions "
                    "(stale vs live by last activity).")
    ap.add_argument(
        "--db", default=os.path.join(
            os.path.expanduser("~"), ".local", "share", "opencode", "opencode.db"),
        help="path to opencode.db (default: ~/.local/share/opencode/opencode.db)")
    ap.add_argument(
        "--now", default=None,
        help="reference time (ISO8601 UTC or epoch ms); default: current UTC")
    ap.add_argument(
        "--stale-hours", type=float, default=24.0,
        help="child sessions idle at least this long are classified stale "
             "(default: 24)")
    ap.add_argument(
        "--provider", default="vercel",
        help="residual provider recorded in session_v2.model (default: vercel)")
    ap.add_argument(
        "--out", default=None,
        help="optional path to write the JSON document (stdout otherwise)")
    a = ap.parse_args()

    try:
        now_ms = parse_now(a.now)
    except Exception as e:
        print("invalid --now: %s" % e, file=sys.stderr)
        return 2
    if a.stale_hours <= 0:
        print("--stale-hours must be > 0", file=sys.stderr)
        return 2

    db_path = os.path.abspath(os.path.expanduser(a.db))
    if not os.path.isfile(db_path):
        print("database not found: %s" % db_path, file=sys.stderr)
        return 2

    uri = "file:%s?mode=ro" % db_path.replace("\\", "/")
    try:
        con = sqlite3.connect(uri, uri=True)
        con.execute("PRAGMA query_only = ON")
        con.row_factory = sqlite3.Row
        con.execute("BEGIN")
        tables = {r[0] for r in con.execute(
            "SELECT name FROM sqlite_master WHERE type='table'")}
        if "session_v2" not in tables:
            raise RuntimeError("session_v2 table not found")

        counts = {
            "total_sessions": con.execute(
                "SELECT COUNT(*) FROM session_v2").fetchone()[0],
            "child_sessions": con.execute(
                "SELECT COUNT(*) FROM session_v2 "
                "WHERE parent_id IS NOT NULL AND TRIM(parent_id) <> ''").fetchone()[0],
            "non_archived_child_sessions": con.execute(
                "SELECT COUNT(*) FROM session_v2 "
                "WHERE parent_id IS NOT NULL AND TRIM(parent_id) <> '' "
                "AND time_archived IS NULL").fetchone()[0],
            "archived_child_sessions": con.execute(
                "SELECT COUNT(*) FROM session_v2 "
                "WHERE parent_id IS NOT NULL AND TRIM(parent_id) <> '' "
                "AND time_archived IS NOT NULL").fetchone()[0],
            "non_archived_root_sessions": con.execute(
                "SELECT COUNT(*) FROM session_v2 "
                "WHERE (parent_id IS NULL OR TRIM(parent_id) = '') "
                "AND time_archived IS NULL").fetchone()[0],
            "archived_root_sessions": con.execute(
                "SELECT COUNT(*) FROM session_v2 "
                "WHERE (parent_id IS NULL OR TRIM(parent_id) = '') "
                "AND time_archived IS NOT NULL").fetchone()[0],
        }

        rows = con.execute(
            "SELECT s.id, s.parent_id, s.project_id, s.directory, s.title, "
            "       s.agent, s.model, s.cost, s.tokens_output, "
            "       s.time_created, s.time_updated, s.time_busy, s.time_idle, "
            "       s.time_suspended, s.time_archived, s.idle_outcome, "
            "       p.worktree AS project_worktree, "
            "       (SELECT pp.time_archived FROM session_v2 pp "
            "         WHERE pp.id = s.parent_id) AS parent_session_archived "
            "FROM session_v2 s "
            "LEFT JOIN project p ON p.id = s.project_id "
            "WHERE s.parent_id IS NOT NULL AND TRIM(s.parent_id) <> '' "
            "  AND s.time_archived IS NULL "
            "ORDER BY s.time_updated DESC, s.id ASC").fetchall()
        con.execute("COMMIT")
        con.close()
    except Exception as e:
        print("failed to read database (read-only): %s" % e, file=sys.stderr)
        return 2

    stale_ms = int(a.stale_hours * 3600.0 * 1000.0)
    provider_counts = {}
    provider_stale_counts = {}
    child_all = {"live": 0, "stale": 0, "active_now": 0}
    residual = []
    for r in rows:
        _, provider, model_id, variant = parse_model(r["model"])
        key = provider if provider is not None else "(none)"
        provider_counts[key] = provider_counts.get(key, 0) + 1
        created = r["time_created"]
        updated = r["time_updated"]
        busy = r["time_busy"]
        idle = r["time_idle"]
        timestamps = [v for v in (created, updated, busy, idle) if v is not None]
        last_activity = max(timestamps) if timestamps else None
        age_ms = max(0, now_ms - last_activity) if last_activity is not None else None
        active_now = (idle is None) or (busy is not None and busy > (idle or 0))
        if active_now:
            classification = "live"
            stale = False
        elif age_ms is not None and age_ms >= stale_ms:
            classification = "stale"
            stale = True
        else:
            classification = "live"
            stale = False
        live = not stale
        child_all["live" if live else "stale"] += 1
        if active_now:
            child_all["active_now"] += 1
        if stale:
            provider_stale_counts[key] = provider_stale_counts.get(key, 0) + 1
        if provider != a.provider:
            continue
        residual.append({
            "id": r["id"],
            "parent_id": r["parent_id"],
            "project_id": r["project_id"],
            "project_worktree": r["project_worktree"],
            "directory": r["directory"],
            "title": r["title"],
            "agent": r["agent"],
            "model_provider": provider,
            "model_id": model_id,
            "model_variant": variant,
            "cost": r["cost"],
            "tokens_output": r["tokens_output"],
            "idle_outcome": r["idle_outcome"],
            "time_created_ms": created,
            "time_created_utc": iso_utc(created),
            "time_updated_ms": updated,
            "time_updated_utc": iso_utc(updated),
            "time_busy_ms": busy,
            "time_idle_ms": idle,
            "time_idle_utc": iso_utc(idle),
            "time_suspended_ms": r["time_suspended"],
            "parent_session_archived_ms": r["parent_session_archived"],
            "last_activity_ms": last_activity,
            "last_activity_utc": iso_utc(last_activity),
            "age_hours": round(age_ms / 3600000.0, 3) if age_ms is not None else None,
            "active_now": active_now,
            "classification": classification,
            "live": live,
            "stale": stale,
            "freshness_bucket": bucket_for(active_now, age_ms or 0),
        })

    by_agent = {}
    by_project = {}
    by_outcome = {}
    by_bucket = {}
    for s in residual:
        by_agent[s["agent"] or "(none)"] = by_agent.get(s["agent"] or "(none)", 0) + 1
        pkey = s["project_worktree"] or s["project_id"] or "(none)"
        by_project[pkey] = by_project.get(pkey, 0) + 1
        okey = s["idle_outcome"] or "(none)"
        by_outcome[okey] = by_outcome.get(okey, 0) + 1
        bkey = s["freshness_bucket"]
        by_bucket[bkey] = by_bucket.get(bkey, 0) + 1

    def within(hours):
        limit = hours * 3600.0 * 1000.0
        return sum(1 for s in residual
                   if s["last_activity_ms"] is not None
                   and now_ms - s["last_activity_ms"] < limit)

    live_count = sum(1 for s in residual if s["live"])
    stale_count = sum(1 for s in residual if s["stale"])
    active_count = sum(1 for s in residual if s["active_now"])

    doc = {
        "task": "T1101",
        "description": "Read-only inventory of non-archived OpenCode child "
                       "(subagent) sessions and residual provider recordings",
        "mutation": False,
        "db": {
            "path": db_path,
            "open_mode": "ro",
            "query_only": True,
            "table": "session_v2",
        },
        "snapshot": {
            "queried_at_utc": iso_utc(now_ms),
            "now_ms": now_ms,
            "stale_threshold_hours": a.stale_hours,
            "residual_provider": a.provider,
            "note": "Inventory reflects the live opencode.db at queried_at_utc; "
                    "counts drift as new sessions are created or GC runs.",
        },
        "counts": counts,
        "child_classification": {
            "live": child_all["live"],
            "stale": child_all["stale"],
            "active_now": child_all["active_now"],
            "stale_by_provider": dict(sorted(
                provider_stale_counts.items(), key=lambda kv: (-kv[1], kv[0]))),
        },
        "non_archived_child_provider_counts": dict(
            sorted(provider_counts.items(), key=lambda kv: (-kv[1], kv[0]))),
        "residual": {
            "provider": a.provider,
            "count": len(residual),
            "live": live_count,
            "stale": stale_count,
            "active_now": active_count,
            "touched_within": {
                "1h": within(1),
                "6h": within(6),
                "12h": within(12),
                "24h": within(24),
                "48h": within(48),
                "72h": within(72),
                "168h": within(168),
            },
            "by_agent": dict(sorted(by_agent.items(), key=lambda kv: (-kv[1], kv[0]))),
            "by_outcome": dict(sorted(by_outcome.items(), key=lambda kv: (-kv[1], kv[0]))),
            "by_freshness_bucket": dict(sorted(by_bucket.items())),
            "by_project": dict(sorted(by_project.items(), key=lambda kv: (-kv[1], kv[0]))),
            "classification_rule": {
                "active_now": "time_idle IS NULL OR time_busy > COALESCE(time_idle, 0)",
                "last_activity": "max(time_created, time_updated, time_busy, time_idle)",
                "stale": "NOT active_now AND now - last_activity >= stale_threshold_hours",
                "live": "active_now OR NOT stale",
            },
        },
        "sessions": residual,
    }

    text = json.dumps(doc, indent=2, sort_keys=False) + "\n"
    if a.out:
        out_path = os.path.abspath(os.path.expanduser(a.out))
        with open(out_path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
        print("wrote %s" % out_path)
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
