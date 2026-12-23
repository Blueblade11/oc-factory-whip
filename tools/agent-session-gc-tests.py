#!/usr/bin/env python3
"""Hermetic tests for agent-session-gc.py (two-tier retention).

A fake `opencode` shim (shim.py) is driven through --opencode; it serves a
JSON fixture (sessions, active set, pending input, projects) and logs every
mutating call. No real OpenCode service or database is touched.
"""
import json
import os
import runpy
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "agent-session-gc.py")
PY = sys.executable

BASE = 1000000000000  # fixed "now" in epoch ms
HOUR = 3600 * 1000
DAY = 24 * HOUR

passed = 0
failed = 0

TMP = tempfile.mkdtemp(prefix="gc-tests-")
SHIM = os.path.join(TMP, "shim.py")
FIXTURE = os.path.join(TMP, "fixture.json")
LOG = os.path.join(TMP, "calls.log")
STATE = os.path.join(TMP, "state")
os.makedirs(STATE, exist_ok=True)

SHIM_SRC = r'''
import json
import os
import sys

ARGS = sys.argv[1:]
with open(os.environ["SHIM_FIXTURE"], encoding="utf-8") as f:
    FIXTURE = json.load(f)
LOG = os.environ.get("SHIM_LOG")
STATE = os.environ.get("SHIM_STATE")


def log(line):
    if LOG:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")


def fail(msg="shim failure"):
    sys.stderr.write(msg + "\n")
    sys.exit(1)


def emit(obj):
    sys.stdout.write(json.dumps(obj))
    sys.exit(0)


def bump(name):
    if not STATE:
        return 1
    path = os.path.join(STATE, name)
    n = 0
    if os.path.exists(path):
        with open(path, encoding="utf-8") as f:
            n = int(f.read() or 0)
    n += 1
    with open(path, "w", encoding="utf-8") as f:
        f.write(str(n))
    return n


if not ARGS or ARGS[0] != "api":
    fail("unsupported command: %r" % (ARGS,))

METHOD = ARGS[1]

if METHOD == "get":
    PATH = ARGS[2]
    PARAMS = {}
    REST = ARGS[3:]
    i = 0
    while i < len(REST):
        if REST[i] == "--param":
            k, _, v = REST[i + 1].partition("=")
            PARAMS[k] = v
            i += 2
        else:
            i += 1

    if PATH == "/api/session":
        if FIXTURE.get("fail_list"):
            fail("list failure")
        PAGES = FIXTURE.get("pages")
        if PAGES is None:
            PAGES = [FIXTURE.get("sessions", [])]
        IDX = int(PARAMS.get("cursor") or 0)
        PAGE = PAGES[IDX] if 0 <= IDX < len(PAGES) else []
        NEXT = str(IDX + 1) if IDX + 1 < len(PAGES) else None
        PREV = str(IDX - 1) if IDX > 0 else None
        emit({"data": PAGE, "cursor": {"previous": PREV, "next": NEXT}})

    if PATH == "/api/session/active":
        N = bump("active_calls")
        if N >= 2 and FIXTURE.get("fail_active_on_refresh"):
            fail("active refresh failure")
        ACTIVE = list(FIXTURE.get("active", []))
        if N >= 2:
            ACTIVE += FIXTURE.get("active_on_refresh", [])
        emit({"data": {sid: {"type": "running"} for sid in ACTIVE}})

    if PATH == "/api/project":
        if FIXTURE.get("fail_project"):
            fail("project failure")
        emit(FIXTURE.get("projects", []))

    PARTS = [p for p in PATH.split("/") if p]
    if (len(PARTS) == 4 and PARTS[0] == "api" and PARTS[1] == "session"
            and PARTS[3] in ("inbox", "form", "permission")):
        SID, KIND = PARTS[2], PARTS[3]
        if SID in FIXTURE.get("fail_pending", []):
            fail("pending failure for " + SID)
        N = FIXTURE.get("pending", {}).get(SID, {}).get(KIND, 0)
        emit({"data": [{"id": "%s-%s-%d" % (SID, KIND, k)} for k in range(N)]})

    fail("unsupported get path: " + PATH)

if METHOD in ("patch", "delete"):
    SID = ARGS[2].rstrip("/").rsplit("/", 1)[-1]
    log("%s %s" % (METHOD, SID))
    if SID in FIXTURE.get("fail_mutation", []):
        fail("mutation failure for " + SID)
    if METHOD == "patch":
        if "-d" not in ARGS:
            fail("missing -d")
        BODY = json.loads(ARGS[ARGS.index("-d") + 1])
        if BODY.get("archived") is not True:
            fail("unexpected patch body: %r" % (BODY,))
    sys.exit(0)

fail("unsupported method: " + METHOD)
'''


def check(cond, msg):
    global passed, failed
    if cond:
        passed += 1
    else:
        failed += 1
        print("FAIL:", msg)


def sess(sid, parent=None, project="p1", idle=None, updated=None, busy=None,
         archived=None):
    t = {"created": BASE - 60 * DAY}
    if updated is not None:
        t["updated"] = updated
    if idle is not None:
        t["idle"] = idle
        if updated is None:
            t["updated"] = idle
    if busy is not None:
        t["busy"] = busy
    if archived is not None:
        t["archived"] = archived
    s = {
        "id": sid,
        "projectID": project,
        "time": t,
        "title": sid,
        "location": {"directory": "D:/oc-factory-whip"},
    }
    if parent is not None:
        s["parentID"] = parent
    return s


def base_fixture():
    sessions = [
        sess("ses_root_old", idle=BASE - 8 * DAY),
        sess("ses_root_young", idle=BASE - 1 * DAY),
        sess("ses_root_arch_old", idle=BASE - 200 * DAY, archived=BASE - 100 * DAY),
        sess("ses_root_arch_young", idle=BASE - 2 * DAY, archived=BASE - 1 * DAY),
        sess("ses_child_old", parent="ses_root_old", idle=BASE - 48 * HOUR),
        sess("ses_child_young", parent="ses_root_old", idle=BASE - 1 * HOUR),
        sess("ses_child_active", parent="ses_root_old", idle=BASE - 48 * HOUR),
        sess("ses_child_busy", parent="ses_root_old", idle=BASE - 48 * HOUR, busy=BASE),
        sess("ses_child_inbox", parent="ses_root_old", idle=BASE - 48 * HOUR),
        sess("ses_child_form", parent="ses_root_old", idle=BASE - 48 * HOUR),
        sess("ses_child_perm", parent="ses_root_old", idle=BASE - 48 * HOUR),
        sess("ses_root_pending", idle=BASE - 8 * DAY),
        sess("ses_other_child", parent="ses_other_root", project="p2",
             idle=BASE - 48 * HOUR),
        sess("ses_other_root", project="p2", idle=BASE - 8 * DAY),
    ]
    return {
        "pages": [sessions[:5], sessions[5:]],
        "active": ["ses_child_active"],
        "pending": {
            "ses_child_inbox": {"inbox": 1},
            "ses_child_form": {"form": 2},
            "ses_child_perm": {"permission": 1},
            "ses_root_pending": {"form": 1},
        },
        "projects": [
            {"id": "p1", "canonical": "D:/oc-factory-whip"},
            {"id": "p2", "canonical": "D:/other"},
        ],
    }


def fixture(**overrides):
    fx = base_fixture()
    fx.update(overrides)
    return fx


class EnvPatched(object):
    """Temporarily set/unset environment variables (None removes a variable)."""

    def __init__(self, mapping):
        self.mapping = mapping
        self.saved = {}

    def __enter__(self):
        for key, value in self.mapping.items():
            self.saved[key] = os.environ.get(key)
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        return self

    def __exit__(self, *exc):
        for key, value in self.saved.items():
            if value is None:
                os.environ.pop(key, None)
            else:
                os.environ[key] = value
        return False


def touch(path):
    parent = os.path.dirname(path)
    if parent and not os.path.isdir(parent):
        os.makedirs(parent)
    with open(path, "w", encoding="utf-8") as f:
        f.write("")


def run_tool(fx, args, opencode=None):
    with open(FIXTURE, "w", encoding="utf-8") as f:
        json.dump(fx, f)
    if os.path.exists(LOG):
        os.remove(LOG)
    for name in os.listdir(STATE):
        os.remove(os.path.join(STATE, name))
    env = os.environ.copy()
    env["SHIM_FIXTURE"] = FIXTURE
    env["SHIM_LOG"] = LOG
    env["SHIM_STATE"] = STATE
    r = subprocess.run([PY, TOOL] + args + ["--opencode", opencode or SHIM],
                       capture_output=True, text=True, env=env)
    calls = []
    if os.path.exists(LOG):
        with open(LOG, encoding="utf-8") as f:
            calls = [line.strip() for line in f if line.strip()]
    return r, calls


def run_now(fx, args, opencode=None):
    return run_tool(fx, ["--now", str(BASE)] + args, opencode=opencode)


def out(r):
    return json.loads(r.stdout)


def main():
    with open(SHIM, "w", encoding="utf-8") as f:
        f.write(SHIM_SRC)

    # 1. dry-run default: plan only, zero mutations.
    r, calls = run_now(fixture(), [])
    check(r.returncode == 0, "dry-run exit 0: %s %s" % (r.stdout, r.stderr))
    o = out(r)
    check(o["apply"] is False, "dry-run apply false")
    check(calls == [], "dry-run performs no mutation calls (got %r)" % (calls,))
    check(o["deleted"] == 0 and o["archived"] == 0 and o["purged"] == 0,
          "dry-run mutation counters zero")
    check(o["eligible_children"] == ["ses_child_old", "ses_other_child"],
          "dry-run eligible children (got %r)" % (o["eligible_children"],))
    check(o["eligible_roots"] == ["ses_other_root", "ses_root_old"],
          "dry-run eligible roots (got %r)" % (o["eligible_roots"],))
    check(o["eligible_purge"] == [], "dry-run purge disabled by default")
    check(o["skipped_running"] == 2, "dry-run skipped_running 2 (got %d)"
          % o["skipped_running"])
    check(o["skipped_young"] == 2, "dry-run skipped_young 2 (got %d)"
          % o["skipped_young"])
    check(o["skipped_pending"] == 4, "dry-run skipped_pending 4 (got %d)"
          % o["skipped_pending"])
    check(o["skipped_already_archived"] == 2, "dry-run skipped_already_archived 2 (got %d)"
          % o["skipped_already_archived"])
    check(o["skipped_project"] == 0, "dry-run skipped_project 0")
    check(o["max_age_hours"] == 24.0 and o["root_archive_days"] == 7.0
          and o["purge_archived_days"] == 0.0, "default thresholds reported")
    check(o["now_ms"] == BASE, "now_ms reported")

    # 2. --apply: delete eligible children only, archive eligible roots only.
    r, calls = run_now(fixture(), ["--apply"])
    check(r.returncode == 0, "apply exit 0: %s %s" % (r.stdout, r.stderr))
    o = out(r)
    check(o["deleted"] == 2, "apply deleted 2 (got %d)" % o["deleted"])
    check(o["archived"] == 2, "apply archived 2 (got %d)" % o["archived"])
    check(o["purged"] == 0, "apply purged 0")
    expected_calls = sorted(
        ["delete ses_child_old", "delete ses_other_child",
         "patch ses_root_old", "patch ses_other_root"])
    check(sorted(calls) == expected_calls, "apply calls match plan (got %r)" % (calls,))
    check(sorted("delete " + s for s in o["eligible_children"]
                 + o["eligible_purge"]) == sorted(c for c in calls if c.startswith("delete")),
          "delete calls match eligible children")
    check(sorted("patch " + s for s in o["eligible_roots"])
          == sorted(c for c in calls if c.startswith("patch")),
          "patch calls match eligible roots")
    root_ids = {"ses_root_old", "ses_other_root"}
    check(all(not (c.startswith("delete") and c.split()[1] in root_ids) for c in calls),
          "root ids never deleted")

    # 3. active skip: server active set and busy > idle are never mutated.
    check("ses_child_active" not in o["eligible_children"],
          "active session not eligible")
    check("ses_child_busy" not in o["eligible_children"],
          "busy session not eligible")
    check(not any(c.endswith("ses_child_active") or c.endswith("ses_child_busy")
                  for c in calls), "active/busy never mutated")

    # 4. pending-input skip: inbox / form / permission each block mutation.
    for sid in ("ses_child_inbox", "ses_child_form", "ses_child_perm"):
        check(sid not in o["eligible_children"], "%s not eligible" % sid)
        check(not any(c.endswith(sid) for c in calls), "%s never mutated" % sid)
    check("ses_root_pending" not in o["eligible_roots"],
          "root with pending form not eligible")

    # 5. young skip.
    check("ses_child_young" not in o["eligible_children"], "young child not eligible")
    check("ses_root_young" not in o["eligible_roots"], "young root not eligible")

    # 6. --root-archive-days 0 disables tier 2.
    r, calls = run_now(fixture(), ["--root-archive-days", "0", "--apply"])
    check(r.returncode == 0, "root archive disabled exit 0")
    o = out(r)
    check(o["eligible_roots"] == [], "root archive disabled: no eligible roots")
    check(o["archived"] == 0, "root archive disabled: archived 0")
    check(not any(c.startswith("patch") for c in calls),
          "root archive disabled: no patch calls")

    # 7. purge: disabled by default, then enabled.
    check(o["eligible_purge"] == [], "archived roots untouched by default")
    r, calls = run_now(fixture(), ["--purge-archived-days", "90"])
    o = out(r)
    check(o["eligible_purge"] == ["ses_root_arch_old"],
          "purge eligible old archived root (got %r)" % (o["eligible_purge"],))
    check("ses_root_arch_young" not in o["eligible_purge"],
          "purge skips young archived root")
    check(o["skipped_young"] == 3, "purge run skipped_young 3 (got %d)"
          % o["skipped_young"])
    r, calls = run_now(fixture(), ["--purge-archived-days", "90", "--apply"])
    o = out(r)
    check(r.returncode == 0, "purge apply exit 0")
    check(o["purged"] == 1, "purge apply purged 1 (got %d)" % o["purged"])
    check("delete ses_root_arch_old" in calls, "old archived root deleted")
    check("delete ses_root_arch_young" not in calls, "young archived root kept")

    # 8. --project filter.
    r, calls = run_now(fixture(), ["--project", "D:\\oc-factory-whip"])
    o = out(r)
    check(r.returncode == 0, "project filter exit 0")
    check(o["skipped_project"] == 2, "project filter skips 2 (got %d)"
          % o["skipped_project"])
    check(o["eligible_children"] == ["ses_child_old"],
          "project filter children (got %r)" % (o["eligible_children"],))
    check(o["eligible_roots"] == ["ses_root_old"],
          "project filter roots (got %r)" % (o["eligible_roots"],))
    r, calls = run_now(fixture(), ["--project", "D:\\does-not-exist", "--apply"])
    check(r.returncode != 0, "unknown project non-zero exit")
    check(calls == [], "unknown project performs no mutations")
    check("error" in out(r), "unknown project JSON error")

    # 9. pagination: all sessions across two pages are considered.
    fx = fixture()
    check(len(fx["pages"]) == 2, "fixture has two pages")
    r, _ = run_now(fx, [])
    check(out(r)["considered"] == sum(len(p) for p in fx["pages"]),
          "pagination considered all sessions (got %d)" % out(r)["considered"])

    # 10a. mutation failure: exit 1, error recorded, others still processed.
    r, calls = run_now(fixture(fail_mutation=["ses_child_old"]), ["--apply"])
    o = out(r)
    check(r.returncode == 1, "mutation failure exit 1 (got %d)" % r.returncode)
    check(len(o["errors"]) >= 1, "mutation failure recorded in errors")
    check(o["deleted"] == 1, "other child still deleted (got %d)" % o["deleted"])
    check(o["archived"] == 2, "roots still archived after child failure")
    check("delete ses_other_child" in calls, "other mutation still attempted")

    # 10b. listing failure: exit 2, zero mutations.
    r, calls = run_now(fixture(fail_list=True), ["--apply"])
    check(r.returncode == 2, "listing failure exit 2 (got %d)" % r.returncode)
    check(calls == [], "listing failure performs no mutations")
    check("error" in out(r), "listing failure JSON error")

    # 10c. invalid --now: non-zero + JSON error.
    r, calls = run_tool(fixture(), ["--now", "not-a-timestamp"])
    check(r.returncode != 0, "invalid --now non-zero exit")
    check("error" in out(r), "invalid --now JSON error")
    check(calls == [], "invalid --now performs no mutations")

    # 11 (extra). active-set refresh right before mutations.
    r, calls = run_now(fixture(active_on_refresh=["ses_child_old"]), ["--apply"])
    o = out(r)
    check(r.returncode == 0, "refresh run exit 0")
    check(o["deleted"] == 1, "session active at refresh not deleted (got %d)"
          % o["deleted"])
    check("delete ses_child_old" not in calls, "refreshed-active session never mutated")
    check(o["skipped_running"] == 3, "refresh skip counted (got %d)"
          % o["skipped_running"])

    # 12. project resolution failure: exit 2, zero mutations.
    r, calls = run_now(fixture(fail_project=True),
                       ["--project", "D:\\oc-factory-whip", "--apply"])
    check(r.returncode == 2, "project failure exit 2 (got %d)" % r.returncode)
    check(calls == [], "project failure performs no mutations")
    check("error" in out(r), "project failure JSON error")

    # 13. pending-check failure: error recorded, session not mutated, others
    # still processed, exit 1.
    r, calls = run_now(fixture(fail_pending=["ses_child_old"]), ["--apply"])
    o = out(r)
    check(r.returncode == 1, "pending failure exit 1 (got %d)" % r.returncode)
    check(any("ses_child_old" in e for e in o["errors"]),
          "pending failure recorded for ses_child_old (got %r)" % (o["errors"],))
    check("delete ses_child_old" not in calls,
          "pending-failed session not mutated")
    check("delete ses_other_child" in calls,
          "other sessions still processed after pending failure")
    check(o["deleted"] == 1, "pending failure deleted 1 (got %d)" % o["deleted"])

    # 14. pre-mutation active refresh failure: exit 2, zero mutations.
    r, calls = run_now(fixture(fail_active_on_refresh=True), ["--apply"])
    check(r.returncode == 2, "refresh failure exit 2 (got %d)" % r.returncode)
    check(calls == [], "refresh failure performs no mutations")
    check("error" in out(r), "refresh failure JSON error")

    # 15. .cmd --opencode invocation path (cmd /c wrapper around the shim).
    cmd_shim = os.path.join(TMP, "shim.cmd")
    with open(cmd_shim, "w", encoding="utf-8") as f:
        f.write('@echo off\r\n"%s" "%s" %%*\r\n' % (PY, SHIM))
    r, calls = run_now(fixture(), [], opencode=cmd_shim)
    check(r.returncode == 0, ".cmd shim exit 0: %s %s" % (r.stdout, r.stderr))
    o = out(r)
    check(o["eligible_children"] == ["ses_child_old", "ses_other_child"],
          ".cmd shim sees same plan (got %r)" % (o["eligible_children"],))
    check(calls == [], ".cmd shim dry-run performs no mutations")

    # 16. portable opencode executable resolution (no hardcoded host path).
    with open(TOOL, encoding="utf-8") as f:
        tool_src = f.read()
    check("C:\\Users\\" not in tool_src and "C:/Users/" not in tool_src,
          "tool source carries no hardcoded user profile path")
    resolve = runpy.run_path(TOOL)["resolve_opencode_executable"]

    home = os.path.join(TMP, "home")
    home_exe = os.path.join(home, ".opencode", "bin", "opencode.exe")
    touch(home_exe)
    path_dir = os.path.join(TMP, "path-bin")
    path_exe = os.path.join(path_dir, "opencode.exe")
    touch(path_exe)
    empty_path = os.path.join(TMP, "empty-path")
    os.makedirs(empty_path, exist_ok=True)
    no_home = os.path.join(TMP, "no-home")
    os.makedirs(no_home, exist_ok=True)
    clean = {"OPENCODE_BIN": None, "HOME": home, "USERPROFILE": home}

    with EnvPatched(dict(clean, PATH=path_dir)):
        check(resolve("C:/explicit/opencode.exe") == "C:/explicit/opencode.exe",
              "explicit --opencode path wins")
        check(os.path.normcase(resolve()) == os.path.normcase(path_exe),
              "PATH discovery when no explicit path/env (got %r)" % resolve())
    with EnvPatched(dict(clean, OPENCODE_BIN="C:/env/opencode.exe", PATH=path_dir)):
        check(resolve() == "C:/env/opencode.exe", "OPENCODE_BIN wins over PATH")
        check(resolve("C:/explicit/opencode.exe") == "C:/explicit/opencode.exe",
              "explicit path wins over OPENCODE_BIN")
        check(resolve("   ") == "C:/env/opencode.exe",
              "blank explicit path falls through to OPENCODE_BIN")
    with EnvPatched(dict(clean, PATH=empty_path)):
        check(resolve() == home_exe,
              "~/.opencode/bin fallback when not on PATH (got %r)" % resolve())
    with EnvPatched({"OPENCODE_BIN": None, "HOME": no_home,
                     "USERPROFILE": no_home, "PATH": empty_path}):
        try:
            resolve()
            raised = False
        except RuntimeError:
            raised = True
        check(raised, "unresolvable executable fails closed (RuntimeError)")

    # 16b. full CLI run without --opencode: OPENCODE_BIN selects the shim.
    with open(FIXTURE, "w", encoding="utf-8") as f:
        json.dump(fixture(), f)
    env = os.environ.copy()
    env["SHIM_FIXTURE"] = FIXTURE
    env["SHIM_LOG"] = LOG
    env["SHIM_STATE"] = STATE
    env["OPENCODE_BIN"] = SHIM
    r = subprocess.run([PY, TOOL, "--now", str(BASE)],
                       capture_output=True, text=True, env=env)
    check(r.returncode == 0,
          "no --opencode: OPENCODE_BIN shim resolves and runs (%s %s)"
          % (r.stdout, r.stderr))
    o = out(r)
    check(o["eligible_children"] == ["ses_child_old", "ses_other_child"],
          "no --opencode: same plan (got %r)" % (o["eligible_children"],))

    print("PASS=%d FAIL=%d" % (passed, failed))
    if failed:
        sys.exit(1)
    sys.exit(0)


if __name__ == "__main__":
    main()
