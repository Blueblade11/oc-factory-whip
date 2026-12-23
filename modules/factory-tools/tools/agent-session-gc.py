#!/usr/bin/env python3
"""Two-tier agent session retention for OpenCode V2.

Tier 1: delete finished child (subagent) sessions idle >= --max-age-hours
        (default 24 h).
Tier 2: archive top-level sessions idle >= --root-archive-days
        (default 7 days; 0 disables). Archiving is reversible.
Tier 3: optionally delete archived sessions archived >= --purge-archived-days
        (default 0 = disabled).

All access goes through the OpenCode CLI API (`opencode api ...`); the SQLite
store is never read. Active sessions (the server's active set, or busy > idle)
and sessions waiting on user input (inbox/form/permission) are never touched.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import time
from datetime import datetime, timezone

PAGE_LIMIT = 200
CLI_TIMEOUT = 120


def resolve_opencode_executable(path=None):
    """Resolve the opencode executable in a host-portable way.

    Resolution order:
      1. an explicit path passed by the caller (``--opencode``);
      2. the OPENCODE_BIN environment variable;
      3. ``opencode`` (and its common Windows variants) discovered on PATH;
      4. the conventional per-user install location
         ``~/.opencode/bin/opencode[.exe|.cmd]`` when it exists.

    Returns the resolved path string. Raises RuntimeError when nothing is found
    so callers fail closed instead of silently using a host-specific path.
    """
    if path is not None and str(path).strip() != "":
        return str(path).strip()

    env_bin = os.environ.get("OPENCODE_BIN")
    if env_bin and str(env_bin).strip():
        return str(env_bin).strip()

    for name in ("opencode", "opencode.exe", "opencode.cmd", "opencode.bat",
                 "opencode.py"):
        found = shutil.which(name)
        if found:
            return found

    bin_dir = os.path.join(os.path.expanduser("~"), ".opencode", "bin")
    for name in ("opencode.exe", "opencode.cmd", "opencode.bat", "opencode",
                 "opencode.py"):
        candidate = os.path.join(bin_dir, name)
        if os.path.isfile(candidate):
            return candidate

    raise RuntimeError(
        "opencode executable not found: pass --opencode, set OPENCODE_BIN, "
        "or install opencode on PATH")


def norm_path(p):
    if p is None:
        return ""
    s = os.path.expandvars(os.path.expanduser(str(p))).replace("\\", "/")
    while "//" in s:
        s = s.replace("//", "/")
    return s.rstrip("/").lower()


def parse_now(raw):
    if raw is None:
        return int(time.time() * 1000)
    s = str(raw).strip()
    if s.isdigit():
        v = int(s)
        if v < 10 ** 12:
            v = v * 1000
        return v
    txt = s.replace("Z", "+00:00")
    dt = datetime.fromisoformat(txt)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return int(dt.timestamp() * 1000)


def build_cmd(opencode_path, args):
    low = opencode_path.lower()
    if low.endswith(".py"):
        return [sys.executable, opencode_path] + args
    if low.endswith((".bat", ".cmd")):
        return ["cmd", "/c", opencode_path] + args
    return [opencode_path] + args


def run_cli(opencode_path, args):
    return subprocess.run(build_cmd(opencode_path, args), capture_output=True,
                          text=True, encoding="utf-8", errors="replace",
                          timeout=CLI_TIMEOUT)


def api_mutate(opencode_path, method, path, body=None):
    """PATCH/DELETE: success is exit code 0; the body is not needed."""
    args = ["api", method, path]
    if body is not None:
        args.extend(["-d", json.dumps(body, separators=(",", ":"))])
    proc = run_cli(opencode_path, args)
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        raise RuntimeError("%s %s failed (rc=%d): %s"
                           % (method.upper(), path, proc.returncode, err))


def api_call(opencode_path, method, path, params=None):
    """GET: returns the parsed JSON response (raises on failure)."""
    args = ["api", method, path]
    for p in params or []:
        args.extend(["--param", p])
    proc = run_cli(opencode_path, args)
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or "").strip()
        raise RuntimeError("%s %s failed (rc=%d): %s"
                           % (method.upper(), path, proc.returncode, err))
    try:
        return json.loads(proc.stdout)
    except ValueError as e:
        raise RuntimeError("%s %s returned unparseable JSON: %s"
                           % (method.upper(), path, e))


def list_sessions(opencode_path):
    sessions = []
    seen_cursors = set()
    cursor = None
    while True:
        params = ["limit=%d" % PAGE_LIMIT, "order=asc"]
        if cursor is not None:
            params.append("cursor=%s" % cursor)
        obj = api_call(opencode_path, "get", "/api/session", params)
        if not isinstance(obj, dict) or not isinstance(obj.get("data"), list):
            raise RuntimeError("GET /api/session returned unexpected shape")
        sessions.extend(obj["data"])
        cur = obj.get("cursor") or {}
        nxt = cur.get("next")
        if not nxt or nxt in seen_cursors:
            break
        seen_cursors.add(nxt)
        cursor = nxt
    return sessions


def active_ids(opencode_path):
    obj = api_call(opencode_path, "get", "/api/session/active")
    if not isinstance(obj, dict) or not isinstance(obj.get("data"), dict):
        raise RuntimeError("GET /api/session/active returned unexpected shape")
    return set(obj["data"].keys())


def pending_input(opencode_path, sid):
    """True when the session waits on user input; raises on API failure."""
    for kind in ("inbox", "form", "permission"):
        obj = api_call(opencode_path, "get", "/api/session/%s/%s" % (sid, kind))
        if not isinstance(obj, dict) or "data" not in obj:
            raise RuntimeError("GET /api/session/%s/%s returned unexpected shape"
                               % (sid, kind))
        if obj["data"]:
            return True
    return False


def resolve_projects(opencode_path, project_dir):
    obj = api_call(opencode_path, "get", "/api/project")
    if not isinstance(obj, list):
        raise RuntimeError("GET /api/project returned unexpected shape")
    target = norm_path(project_dir)
    ids = set()
    for p in obj:
        if isinstance(p, dict) and norm_path(p.get("canonical")) == target:
            if p.get("id"):
                ids.add(p["id"])
    return ids


def emit(obj):
    print(json.dumps(obj, indent=2))


def fail_summary(msg, **extra):
    out = {"apply": False, "error": msg, "errors": [msg]}
    out.update(extra)
    emit(out)
    return 2


def main():
    ap = argparse.ArgumentParser(
        description="Two-tier agent session retention (delete idle children, "
                    "archive idle roots, optional archived purge).")
    ap.add_argument("--opencode", default=None, metavar="PATH",
                    help="path to the opencode executable (default: resolved from "
                         "OPENCODE_BIN, PATH, or ~/.opencode/bin)")
    ap.add_argument("--apply", action="store_true",
                    help="perform mutations (default: dry-run plan only)")
    ap.add_argument("--now", default=None, help="ISO8601 UTC or epoch ms (default now)")
    ap.add_argument("--max-age-hours", type=float, default=24.0, dest="max_age_hours",
                    help="tier 1: delete child sessions idle at least this long (default 24)")
    ap.add_argument("--root-archive-days", type=float, default=7.0, dest="root_archive_days",
                    help="tier 2: archive top-level sessions idle at least this long "
                         "(default 7; 0 disables)")
    ap.add_argument("--purge-archived-days", type=float, default=0.0,
                    dest="purge_archived_days",
                    help="tier 3: delete archived sessions archived at least this long "
                         "(default 0 = disabled)")
    ap.add_argument("--project", default=None,
                    help="only sessions whose project canonical path matches DIR")
    ap.add_argument("--json", action="store_true",
                    help="accepted for compatibility; output is always JSON")
    a = ap.parse_args()

    apply_flag = bool(a.apply)
    max_age_hours = float(a.max_age_hours)
    root_archive_days = float(a.root_archive_days)
    purge_days = float(a.purge_archived_days)

    base = {
        "apply": apply_flag,
        "max_age_hours": max_age_hours,
        "root_archive_days": root_archive_days,
        "purge_archived_days": purge_days,
    }

    try:
        now_ms = parse_now(a.now)
    except Exception as e:
        return fail_summary("invalid --now: %s" % e, **base)
    base["now_ms"] = now_ms

    try:
        opencode_path = resolve_opencode_executable(a.opencode)
    except Exception as e:
        return fail_summary("failed to resolve opencode executable: %s" % e, **base)

    project_ids = None
    if a.project:
        try:
            project_ids = resolve_projects(opencode_path, a.project)
        except Exception as e:
            return fail_summary("failed to resolve --project: %s" % e, **base)
        if not project_ids:
            return fail_summary("no project matches --project %r" % a.project, **base)

    try:
        sessions = list_sessions(opencode_path)
    except Exception as e:
        return fail_summary("failed to list sessions: %s" % e, **base)
    try:
        running = active_ids(opencode_path)
    except Exception as e:
        return fail_summary("failed to read active sessions: %s" % e, **base)

    max_age_ms = max_age_hours * 3600.0 * 1000.0
    root_archive_ms = root_archive_days * 86400.0 * 1000.0
    purge_ms = purge_days * 86400.0 * 1000.0

    counters = {
        "considered": len(sessions),
        "skipped_running": 0,
        "skipped_young": 0,
        "skipped_pending": 0,
        "skipped_project": 0,
        "skipped_already_archived": 0,
    }
    eligible_children = []
    eligible_roots = []
    eligible_purge = []
    errors = []

    def is_old(ts, threshold_ms):
        if ts is None:
            return False
        try:
            return now_ms - int(ts) >= threshold_ms
        except (TypeError, ValueError):
            return False

    def pending_or_error(sid):
        try:
            return pending_input(opencode_path, sid)
        except Exception as e:
            errors.append("%s: pending check failed: %s" % (sid, e))
            return None

    for s in sorted(sessions, key=lambda x: str(x.get("id"))):
        sid = s.get("id")
        if not sid:
            continue
        t = s.get("time") or {}
        idle = t.get("idle")
        busy = t.get("busy")
        archived_at = t.get("archived")

        # Active for every tier: server active set, or busy > idle.
        if sid in running or (busy is not None and busy > (idle or 0)):
            counters["skipped_running"] += 1
            continue

        if project_ids is not None and s.get("projectID") not in project_ids:
            counters["skipped_project"] += 1
            continue

        parent = s.get("parentID")
        is_child = parent is not None and str(parent).strip() != ""

        if is_child:
            # Tier 1: finished child sessions.
            idle_since = idle if idle is not None else t.get("updated")
            if not is_old(idle_since, max_age_ms):
                counters["skipped_young"] += 1
                continue
            pend = pending_or_error(sid)
            if pend is None:
                continue
            if pend:
                counters["skipped_pending"] += 1
                continue
            eligible_children.append(sid)
        elif archived_at is not None:
            # Tier 3: archived sessions (never auto-deleted by tiers 1/2).
            if purge_ms <= 0:
                counters["skipped_already_archived"] += 1
                continue
            if not is_old(archived_at, purge_ms):
                counters["skipped_young"] += 1
                continue
            pend = pending_or_error(sid)
            if pend is None:
                continue
            if pend:
                counters["skipped_pending"] += 1
                continue
            eligible_purge.append(sid)
        else:
            # Tier 2: top-level sessions -> reversible archive.
            if root_archive_ms <= 0:
                continue
            idle_since = idle if idle is not None else t.get("updated")
            if not is_old(idle_since, root_archive_ms):
                counters["skipped_young"] += 1
                continue
            pend = pending_or_error(sid)
            if pend is None:
                continue
            if pend:
                counters["skipped_pending"] += 1
                continue
            eligible_roots.append(sid)

    eligible_children.sort()
    eligible_roots.sort()
    eligible_purge.sort()

    deleted = archived = purged = 0
    if apply_flag:
        # Refresh the active set once right before mutating; skip anything
        # that became active in the meantime.
        try:
            running_now = active_ids(opencode_path)
        except Exception as e:
            return fail_summary("failed to refresh active sessions: %s" % e, **base)

        def keep(sid):
            if sid in running_now:
                counters["skipped_running"] += 1
                return False
            return True

        eligible_children = [sid for sid in eligible_children if keep(sid)]
        eligible_roots = [sid for sid in eligible_roots if keep(sid)]
        eligible_purge = [sid for sid in eligible_purge if keep(sid)]

        for sid in eligible_children:
            try:
                api_mutate(opencode_path, "delete", "/api/session/%s" % sid)
                deleted += 1
            except Exception as e:
                errors.append("%s: delete failed: %s" % (sid, e))
        for sid in eligible_purge:
            try:
                api_mutate(opencode_path, "delete", "/api/session/%s" % sid)
                purged += 1
            except Exception as e:
                errors.append("%s: purge delete failed: %s" % (sid, e))
        for sid in eligible_roots:
            try:
                api_mutate(opencode_path, "patch", "/api/session/%s" % sid,
                           body={"archived": True})
                archived += 1
            except Exception as e:
                errors.append("%s: archive failed: %s" % (sid, e))

    summary = dict(base)
    summary.update({
        "considered": counters["considered"],
        "eligible_children": eligible_children,
        "eligible_roots": eligible_roots,
        "eligible_purge": eligible_purge,
        "deleted": deleted,
        "archived": archived,
        "purged": purged,
        "skipped_running": counters["skipped_running"],
        "skipped_young": counters["skipped_young"],
        "skipped_pending": counters["skipped_pending"],
        "skipped_project": counters["skipped_project"],
        "skipped_already_archived": counters["skipped_already_archived"],
        "errors": errors,
    })
    emit(summary)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
