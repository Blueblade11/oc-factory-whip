#!/usr/bin/env python3
"""Hermetic tests for agent-session-gc.py."""
import json
import os
import sqlite3
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "agent-session-gc.py")
PY = sys.executable

passed = 0
failed = 0


def check(cond, msg):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("FAIL:", msg)


def run(args):
    return subprocess.run([PY, TOOL] + args, capture_output=True, text=True)


def make_db(path, project_filter_worktree=None):
    con = sqlite3.connect(path)
    con.execute("""CREATE TABLE session_v2 (
        id TEXT PRIMARY KEY, project_id TEXT NOT NULL, parent_id TEXT,
        time_updated INTEGER NOT NULL)""")
    con.execute("""CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT NOT NULL)""")
    con.execute("""CREATE TABLE job (id TEXT PRIMARY KEY, session_id TEXT NOT NULL,
        child_session_id TEXT, status TEXT NOT NULL)""")
    # projects
    con.execute("INSERT INTO project VALUES ('p1','D:/oc-factory-whip')")
    con.execute("INSERT INTO project VALUES ('p2','D:/other')")
    now = 10**12  # epoch ms baseline for tests? We'll pass --now
    # We'll use now_ms provided by caller via relative; use fixed base 1000000000000
    base = 1000000000000
    old = base - 48 * 3600 * 1000
    young = base - 1 * 3600 * 1000
    # top-level old
    con.execute("INSERT INTO session_v2 VALUES ('top1','p1',NULL,?)", (old,))
    # eligible children (old, finished) in p1
    con.execute("INSERT INTO session_v2 VALUES ('elig1','p1','topX',?)", (old,))
    con.execute("INSERT INTO session_v2 VALUES ('elig2','p1','topX',?)", (old,))
    # old child with running job via session_id
    con.execute("INSERT INTO session_v2 VALUES ('runsess','p1','topX',?)", (old,))
    con.execute("INSERT INTO job VALUES ('j1','runsess',NULL,'running')")
    # old child with running job via child_session_id
    con.execute("INSERT INTO session_v2 VALUES ('runchild','p1','topX',?)", (old,))
    con.execute("INSERT INTO job VALUES ('j2','something','runchild','running')")
    # young child
    con.execute("INSERT INTO session_v2 VALUES ('young1','p1','topX',?)", (young,))
    # old child in other project
    con.execute("INSERT INTO session_v2 VALUES ('otherproj','p2','topX',?)", (old,))
    con.commit()
    con.close()
    return base


def make_shim(path, fail_ids=None, log_path=None):
    fail_ids = fail_ids or set()
    # python shim
    code = (
        "import sys, os\n"
        "sid = sys.argv[-1]\n"
        "log = os.environ.get('SHIM_LOG')\n"
        "if log:\n"
        "    with open(log,'a') as f: f.write(sid+'\\n')\n"
        "if sid in %r:\n" % (list(fail_ids),) +
        "    sys.exit(1)\n"
        "sys.exit(0)\n"
    )
    with open(path, "w") as f:
        f.write(code)
    return path


def main():
    global passed, failed
    tmp = tempfile.mkdtemp()
    db = os.path.join(tmp, "t.db")
    base = make_db(db)
    now_arg = str(base)

    # shim
    shim = os.path.join(tmp, "shim.py")
    log = os.path.join(tmp, "calls.log")
    os.environ["SHIM_LOG"] = log
    make_shim(shim)

    # Test 1: dry-run default no calls
    if os.path.exists(log):
        os.remove(log)
    r = run(["--db", db, "--now", now_arg, "--opencode", shim])
    check(r.returncode == 0, "dry-run exit 0: %s" % r.stderr)
    out = json.loads(r.stdout)
    check(out["apply"] is False, "dry-run apply false")
    check(out["deleted"] == 0, "deleted 0")
    check(not os.path.exists(log) or open(log).read().strip() == "", "no delete calls in dry-run")
    check(out["skipped_top_level"] == 1, "skipped_top_level 1 (got %d)" % out["skipped_top_level"])
    check(out["skipped_running"] == 2, "skipped_running 2 (got %d)" % out["skipped_running"])
    check(out["skipped_young"] == 1, "skipped_young 1 (got %d)" % out["skipped_young"])
    # other project not filtered (no --project): otherproj eligible too? Wait otherproj in p2, no filter => eligible. 
    # We expected eligible 2 (elig1,elig2) but otherproj also eligible => 3. Adjust expectation.
    # Recompute: eligible should be elig1,elig2,otherproj = 3
    check(out["eligible"] == 3, "eligible count 3 (got %d)" % out["eligible"])

    # Test 2: apply calls delete for eligible
    if os.path.exists(log):
        os.remove(log)
    r = run(["--db", db, "--now", now_arg, "--apply", "--opencode", shim])
    check(r.returncode == 0, "apply exit 0: %s" % r.stderr)
    out = json.loads(r.stdout)
    check(out["deleted"] == 3, "deleted 3 (got %d)" % out["deleted"])
    calls = [l for l in open(log).read().split() if l]
    check(sorted(calls) == sorted(out["eligible_ids"]), "calls match eligible ids")
    check("top1" not in calls and "runsess" not in calls and "runchild" not in calls, "no excluded ids called")

    # Test 3: custom max-age-hours + now
    # use --max-age-hours 100 (all old still old) and now base; eligible same 3
    if os.path.exists(log):
        os.remove(log)
    r = run(["--db", db, "--now", now_arg, "--max-age-hours", "100", "--opencode", shim])
    check(r.returncode == 0, "custom age exit 0")
    out = json.loads(r.stdout)
    check(out["max_age_hours"] == 100.0, "max_age_hours recorded")

    # Test 4: --project filter
    if os.path.exists(log):
        os.remove(log)
    r = run(["--db", db, "--now", now_arg, "--project", "D:\\oc-factory-whip", "--opencode", shim])
    check(r.returncode == 0, "project filter exit 0")
    out = json.loads(r.stdout)
    check(out["skipped_project"] == 1, "skipped_project 1 (got %d)" % out["skipped_project"])
    check(out["eligible"] == 2, "eligible 2 under project filter (got %d)" % out["eligible"])

    # Test 5: missing DB
    if os.path.exists(log):
        os.remove(log)
    r = run(["--db", os.path.join(tmp, "nope.db"), "--opencode", shim])
    check(r.returncode != 0, "missing db non-zero")
    # no calls
    calls = open(log).read().split() if os.path.exists(log) else []
    check(len(calls) == 0, "no calls on missing db")

    # Test 6: corrupt DB
    cdb = os.path.join(tmp, "corrupt.db")
    with open(cdb, "wb") as f:
        f.write(b"garbage not sqlite")
    if os.path.exists(log):
        os.remove(log)
    r = run(["--db", cdb, "--opencode", shim])
    check(r.returncode != 0, "corrupt db non-zero")

    # Test 7: schema mismatch (empty sqlite)
    edb = os.path.join(tmp, "empty.db")
    sqlite3.connect(edb).close()
    if os.path.exists(log):
        os.remove(log)
    r = run(["--db", edb, "--opencode", shim])
    check(r.returncode != 0, "empty db schema mismatch non-zero")

    # Test 8: error shim
    failshim = os.path.join(tmp, "failshim.py")
    make_shim(failshim, fail_ids={"elig1"})
    if os.path.exists(log):
        os.remove(log)
    r = run(["--db", db, "--now", now_arg, "--apply", "--opencode", failshim])
    check(r.returncode != 0, "error shim non-zero exit")
    out = json.loads(r.stdout)
    check(len(out["errors"]) >= 1, "errors counted")
    check(out["deleted"] >= 1, "some deleted")

    print("PASS=%d FAIL=%d" % (passed, failed))
    if failed:
        sys.exit(1)
    sys.exit(0)


if __name__ == "__main__":
    main()