#!/usr/bin/env python3
"""Auto-clean finished (child/subagent) agent sessions older than X hours."""
import argparse
import json
import os
import sqlite3
import subprocess
import sys
import time
from datetime import datetime, timezone


DEFAULT_DB = os.path.join(os.path.expanduser("~"), ".local", "share", "opencode", "opencode.db")
DEFAULT_OPENCODE = r"C:\Users\Blu\.opencode\bin\opencode.exe"

REQUIRED_TABLES = {"session_v2", "project", "job"}
REQUIRED_COLUMNS = {
    "session_v2": {"id", "parent_id", "project_id", "time_updated"},
    "project": {"id", "worktree"},
    "job": {"status", "session_id", "child_session_id"},
}


def norm_path(p):
    if p is None:
        return ""
    s = os.path.expanduser(str(p)).replace("\\", "/")
    while "//" in s:
        s = s.replace("//", "/")
    s = s.rstrip("/")
    return s.lower()


def parse_now(raw):
    if raw is None:
        return int(time.time() * 1000)
    s = str(raw).strip()
    if s.isdigit():
        v = int(s)
        if v < 10**12:
            v = v * 1000
        return v
    txt = s.replace("Z", "+00:00")
    dt = datetime.fromisoformat(txt)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.timestamp() * 1000)


def fail(msg, **extra):
    out = {"apply": False, "error": msg, "errors": [msg]}
    out.update(extra)
    print(json.dumps(out, indent=2))
    return 2


def open_db(db_path):
    if not os.path.isfile(db_path):
        raise RuntimeError("database not found: %s" % db_path)
    uri = "file:" + db_path.replace("\\", "/") + "?mode=ro"
    con = sqlite3.connect(uri, uri=True, timeout=5.0)
    try:
        chk = con.execute("PRAGMA quick_check").fetchone()
        if not chk or str(chk[0]).lower() != "ok":
            raise RuntimeError("database integrity check failed: %s" % (chk,))
    except sqlite3.Error as e:
        con.close()
        raise RuntimeError("database unreadable/corrupt: %s" % e)
    tabs = {r[0] for r in con.execute(
        "SELECT name FROM sqlite_master WHERE type='table'").fetchall()}
    missing_tables = REQUIRED_TABLES - tabs
    if missing_tables:
        con.close()
        raise RuntimeError("missing expected tables: %s" % sorted(missing_tables))
    for t, req in REQUIRED_COLUMNS.items():
        cols = {r[1] for r in con.execute("PRAGMA table_info(%s)" % t).fetchall()}
        missing = req - cols
        if missing:
            con.close()
            raise RuntimeError("table %s missing columns: %s" % (t, sorted(missing)))
    return con


def build_delete_cmd(opencode_path, sid):
    low = opencode_path.lower()
    if low.endswith(".py"):
        return [sys.executable, opencode_path, "session", "delete", sid]
    if low.endswith((".bat", ".cmd")):
        return ["cmd", "/c", opencode_path, "session", "delete", sid]
    return [opencode_path, "session", "delete", sid]


def main():
    ap = argparse.ArgumentParser(description="Auto-clean finished agent (child) sessions older than X hours.")
    ap.add_argument("--db", default=DEFAULT_DB, help="path to opencode.db")
    ap.add_argument("--max-age-hours", type=float, default=24.0, dest="max_age_hours",
                    help="age threshold in hours (default 24)")
    ap.add_argument("--now", default=None, help="ISO8601 UTC or epoch ms (default now)")
    ap.add_argument("--apply", action="store_true", help="actually delete (default dry-run)")
    ap.add_argument("--project", default=None, help="only sessions whose project.worktree matches DIR")
    ap.add_argument("--opencode", default=DEFAULT_OPENCODE, help="path to opencode executable")
    ap.add_argument("--json", action="store_true", help="print JSON summary (always)")
    a = ap.parse_args()

    apply_flag = bool(a.apply)
    max_age_ms = a.max_age_hours * 3600.0 * 1000.0
    try:
        now_ms = parse_now(a.now)
    except Exception as e:
        return fail("invalid --now: %s" % e, apply=apply_flag, max_age_hours=a.max_age_hours)

    db_path = os.path.expandvars(a.db)
    db_path = os.path.expanduser(db_path)

    try:
        con = open_db(db_path)
    except Exception as e:
        msg = str(e)
        return fail(msg, apply=apply_flag, max_age_hours=a.max_age_hours, now_ms=now_ms)

    project_filter = norm_path(a.project) if a.project else None

    proj_map = {}
    try:
        for pid, wt in con.execute("SELECT id, worktree FROM project").fetchall():
            proj_map[pid] = norm_path(wt)
    except sqlite3.Error as e:
        con.close()
        return fail("failed to read project table: %s" % e, apply=apply_flag,
                    max_age_hours=a.max_age_hours, now_ms=now_ms)

    cutoff_ms = now_ms - max_age_ms

    skipped_top_level = 0
    skipped_project = 0
    skipped_young = 0
    skipped_running = 0
    eligible_ids = []
    considered = 0

    running_ids = set()
    try:
        for sid, cid in con.execute(
                "SELECT session_id, child_session_id FROM job WHERE status='running'").fetchall():
            if sid:
                running_ids.add(sid)
            if cid:
                running_ids.add(cid)
    except sqlite3.Error as e:
        con.close()
        return fail("failed to read job table: %s" % e, apply=apply_flag,
                    max_age_hours=a.max_age_hours, now_ms=now_ms)

    try:
        rows = con.execute(
            "SELECT id, parent_id, project_id, time_updated FROM session_v2").fetchall()
    except sqlite3.Error as e:
        con.close()
        return fail("failed to read session_v2: %s" % e, apply=apply_flag,
                    max_age_hours=a.max_age_hours, now_ms=now_ms)

    considered = len(rows)

    rows_sorted = sorted(rows, key=lambda r: str(r[0]))

    for sid, parent_id, project_id, time_updated in rows_sorted:
        if parent_id is None or str(parent_id).strip() == "":
            skipped_top_level += 1
            continue
        wt = proj_map.get(project_id, "")
        if project_filter is not None and wt != project_filter:
            skipped_project += 1
            continue
        tu = time_updated if time_updated is not None else 0
        try:
            tu = int(tu)
        except (TypeError, ValueError):
            tu = 0
        if tu >= cutoff_ms:
            skipped_young += 1
            continue
        if sid in running_ids:
            skipped_running += 1
            continue
        eligible_ids.append(sid)

    eligible_ids = sorted(set(eligible_ids))

    con.close()

    deleted = 0
    errors = []
    if apply_flag:
        for sid in eligible_ids:
            cmd = build_delete_cmd(a.opencode, sid)
            try:
                proc = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
            except Exception as e:
                errors.append("%s: exception %s" % (sid, e))
                continue
            if proc.returncode == 0:
                deleted += 1
            else:
                err = (proc.stderr or proc.stdout or "").strip()
                errors.append("%s: rc=%d %s" % (sid, proc.returncode, err))

    summary = {
        "apply": apply_flag,
        "max_age_hours": a.max_age_hours,
        "now_ms": now_ms,
        "considered": considered,
        "eligible": len(eligible_ids),
        "deleted": deleted,
        "skipped_running": skipped_running,
        "skipped_young": skipped_young,
        "skipped_top_level": skipped_top_level,
        "skipped_project": skipped_project,
        "errors": errors,
        "eligible_ids": eligible_ids,
    }
    print(json.dumps(summary, indent=2))

    if errors:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())