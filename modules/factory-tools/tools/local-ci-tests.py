#!/usr/bin/env python3
"""Hermetic tests for local-ci.py (generic host-local CI runner, T1149/#1276).

Every fixture repo is a fresh temp directory outside the factory tree; the
engine is invoked as a child process (sys.executable). Nothing touches the
network, GitHub, or any real repo. Cross-platform command strings use small
written .py probes instead of shell-quoted one-liners.

Run:  python modules/factory-tools/tools/local-ci-tests.py
      (or the root mirror: python tools/local-ci-tests.py)
Exit: 0 = all pass, 1 = any failure.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ENGINE = os.path.join(HERE, "local-ci.py")


def _find_repo_root(start):
    """Resolve the repo root independent of this file's copy location.

    The root installed mirror (tools/local-ci-tests.py) must behave identically
    to the module source (modules/factory-tools/tools/local-ci-tests.py), so a
    fixed directory depth cannot be assumed (root-mirror drift guard, T1123:
    root copies are byte-identical mirrors, not forwarders).
    """
    path = start
    for _ in range(8):
        if os.path.exists(os.path.join(path, ".git")):
            return path
        parent = os.path.dirname(path)
        if parent == path:
            break
        path = parent
    # Fallback: module-source depth (modules/<module>/tools -> repo root).
    return os.path.dirname(os.path.dirname(os.path.dirname(start)))


REPO_ROOT = _find_repo_root(HERE)
ROOT_SHIM = os.path.join(REPO_ROOT, "tools", "local-ci.py")
PY = sys.executable

passed = 0
failed = 0


def check(name, cond, detail=""):
    global passed, failed
    if cond:
        passed += 1
        print("  ok   %s" % name)
    else:
        failed += 1
        print("  FAIL %s%s" % (name, (" - " + detail) if detail else ""))


def run_engine(args, repo=None, cwd=None):
    cmd = [PY, ENGINE] + args
    return subprocess.run(cmd, cwd=cwd or REPO_ROOT, capture_output=True,
                          text=True, encoding="utf-8", errors="replace", timeout=120)


def make_repo(files=None, config=None):
    """Fresh non-factory fixture repo (temp dir). Optionally a config dict."""
    root = tempfile.mkdtemp(prefix="local-ci-fixture-")
    for rel, content in (files or {}).items():
        path = os.path.join(root, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(content)
    if config is not None:
        harness = os.path.join(root, ".harness")
        os.makedirs(harness, exist_ok=True)
        with open(os.path.join(harness, "local-ci.json"), "w", encoding="utf-8",
                  newline="\n") as f:
            json.dump(config, f, indent=2)
    return root


def write_probe(root, name, source):
    path = os.path.join(root, name)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(source)
    return name


def write_config(root, cfg):
    harness = os.path.join(root, ".harness")
    os.makedirs(harness, exist_ok=True)
    path = os.path.join(harness, "local-ci.json")
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        json.dump(cfg, f, indent=2)
    return path


def main():
    if not os.path.isfile(ENGINE):
        print("FAIL: engine not found: %s" % ENGINE)
        return 1

    # ---- 1. basic step execution + PASS ------------------------------------
    root = make_repo()
    write_probe(root, "hello.py", "print('hello-from-step')\n")
    cfg = {"schema": 1,
           "steps": [{"name": "hello", "run": "{python} hello.py"}],
           "profiles": {"fast": ["hello"], "full": ["hello"]}}
    write_config(root, cfg)
    r = run_engine(["run", "--repo", root, "--profile", "fast", "--verbose"])
    check("basic step execution exits 0", r.returncode == 0, r.stderr)
    check("basic step execution prints PASS", "PASS" in r.stdout, r.stdout)
    check("basic step runs the command", "hello-from-step" in r.stdout, r.stdout)

    # ---- 2. ordered multi-step plan ----------------------------------------
    write_probe(root, "order.py",
                "import sys\nprint('step-two' if sys.argv[1]=='two' else 'step-one')\n")
    cfg["steps"].append({"name": "second", "run": ["{python}", "order.py", "two"]})
    cfg["profiles"]["fast"] = ["hello", "second"]
    cfg["profiles"]["full"] = ["hello", "second"]
    write_config(root, cfg)
    r = run_engine(["run", "--repo", root, "--profile", "fast", "--verbose"])
    check("multi-step plan exits 0", r.returncode == 0, r.stderr)
    check("steps run in profile order",
          r.stdout.index("hello-from-step") < r.stdout.index("step-two"), r.stdout)

    # ---- 3. non-zero exit propagation --------------------------------------
    root2 = make_repo()
    write_probe(root2, "boom.py", "raise SystemExit(3)\n")
    cfg2 = {"schema": 1,
            "steps": [{"name": "boom", "run": "{python} boom.py"}],
            "profiles": {"fast": ["boom"], "full": ["boom"]}}
    write_config(root2, cfg2)
    r = run_engine(["run", "--repo", root2, "--profile", "fast"])
    check("non-zero step propagates exit 1", r.returncode == 1, str(r.returncode))
    check("non-zero step prints FAIL", "FAIL" in r.stderr, r.stdout + r.stderr)

    # ---- 4. expectExit match passes ----------------------------------------
    write_probe(root2, "seven.py", "raise SystemExit(7)\n")
    cfg3 = {"schema": 1,
            "steps": [{"name": "seven", "run": "{python} seven.py", "expectExit": 7}],
            "profiles": {"fast": ["seven"], "full": ["seven"]}}
    write_config(root2, cfg3)
    r = run_engine(["run", "--repo", root2, "--profile", "fast"])
    check("expectExit match passes", r.returncode == 0, r.stderr)

    # ---- 5. timeout ---------------------------------------------------------
    write_probe(root2, "sleep.py", "import time\ntime.sleep(60)\n")
    cfg4 = {"schema": 1,
            "steps": [{"name": "slow", "run": "{python} sleep.py", "timeoutSec": 2}],
            "profiles": {"fast": ["slow"], "full": ["slow"]}}
    write_config(root2, cfg4)
    r = run_engine(["run", "--repo", root2, "--profile", "fast"])
    check("timeout fails the run", r.returncode == 1, str(r.returncode))
    check("timeout is reported", "timeout" in r.stderr.lower(), r.stderr)

    # ---- 6. fail-closed on bad configs (each exit 2) -----------------------
    def expect_config_fail(label, config_text, extra=None):
        root = make_repo()
        os.makedirs(os.path.join(root, ".harness"), exist_ok=True)
        with open(os.path.join(root, ".harness", "local-ci.json"), "w", encoding="utf-8") as f:
            f.write(config_text)
        r = run_engine(["run", "--repo", root] + (extra or []))
        check("fail-closed: %s" % label, r.returncode == 2,
              "exit %d: %s" % (r.returncode, r.stderr))

    expect_config_fail("malformed JSON", "{not json,,")
    expect_config_fail("missing steps", json.dumps({"profiles": {"fast": []}}))
    expect_config_fail("unknown step field (old toolchain type)",
                       json.dumps({"steps": [{"name": "x", "run": "true",
                                              "type": "pwsh"}],
                                   "profiles": {"fast": ["x"]}}))
    expect_config_fail("step missing run",
                       json.dumps({"steps": [{"name": "x"}],
                                   "profiles": {"fast": ["x"]}}))
    expect_config_fail("profile references unknown step",
                       json.dumps({"steps": [{"name": "x", "run": "true"}],
                                   "profiles": {"fast": ["nope"]}}))
    expect_config_fail("duplicate step names",
                       json.dumps({"steps": [{"name": "x", "run": "true"},
                                             {"name": "x", "run": "true"}],
                                   "profiles": {"fast": ["x"]}}))
    expect_config_fail("steps without profiles",
                       json.dumps({"steps": [{"name": "x", "run": "true"}]}))
    expect_config_fail("run is neither string nor argv array",
                       json.dumps({"steps": [{"name": "x", "run": 42}],
                                   "profiles": {"fast": ["x"]}}))

    # ---- 7. unknown profile name fails closed ------------------------------
    root3 = make_repo(config={"schema": 1,
                               "steps": [{"name": "x", "run": "true"}],
                               "profiles": {"full": ["x"]}})
    r = run_engine(["run", "--repo", root3, "--profile", "nope"])
    check("unknown profile fails closed", r.returncode == 2, str(r.returncode))

    # ---- 8. cwd + env honoured ---------------------------------------------
    root4 = make_repo()
    os.makedirs(os.path.join(root4, "sub"), exist_ok=True)
    write_probe(os.path.join(root4, "sub"), "where.py",
               "import os\nprint(os.getcwd())\nprint(os.environ.get('LCI_MARKER', ''))\n")
    cfg5 = {"schema": 1,
            "steps": [{"name": "where", "run": "{python} where.py", "cwd": "sub",
                       "env": {"LCI_MARKER": "marker-ok"}}],
            "profiles": {"fast": ["where"], "full": ["where"]}}
    write_config(root4, cfg5)
    r = run_engine(["run", "--repo", root4, "--profile", "fast", "--verbose"])
    sub_real = os.path.realpath(os.path.join(root4, "sub"))
    check("cwd honoured", r.returncode == 0 and sub_real in r.stdout, r.stdout)
    check("env honoured", "marker-ok" in r.stdout, r.stdout)

    # ---- 9. argv array run --------------------------------------------------
    root5 = make_repo()
    write_probe(root5, "argv.py", "print('argv-ok')\n")
    cfg6 = {"schema": 1,
            "steps": [{"name": "argv", "run": ["{python}", "argv.py"]}],
            "profiles": {"fast": ["argv"], "full": ["argv"]}}
    write_config(root5, cfg6)
    r = run_engine(["run", "--repo", root5, "--profile", "fast", "--verbose"])
    check("argv array run works", r.returncode == 0 and "argv-ok" in r.stdout,
          r.stdout + r.stderr)

    # ---- 10. non-factory fixture repo (genericity) --------------------------
    # root4 above is a plain temp dir with zero factory files; prove the shim
    # too: run the module engine and the root shim against the same fixture.
    r = run_engine(["run", "--repo", root4, "--profile", "fast"])
    check("non-factory fixture repo runs via engine", r.returncode == 0, r.stderr)
    if os.path.isfile(ROOT_SHIM):
        r = subprocess.run([PY, ROOT_SHIM, "run", "--repo", root4, "--profile", "fast"],
                           capture_output=True, text=True, encoding="utf-8",
                           errors="replace", timeout=120)
        check("non-factory fixture repo runs via root shim", r.returncode == 0, r.stderr)
    else:
        check("root shim exists", False, ROOT_SHIM)

    # ---- 11. detection: unknown ecosystem fails closed ----------------------
    root6 = make_repo()
    r = run_engine(["run", "--repo", root6])
    check("unknown ecosystem fails closed", r.returncode == 2, str(r.returncode))
    check("unknown ecosystem message mentions config",
          "local-ci.json" in r.stderr or "config" in r.stderr.lower(), r.stderr)

    # ---- 12. detection table -------------------------------------------------
    root7 = make_repo(files={"Cargo.toml": "[package]\nname='x'\n"})
    r = run_engine(["detect", "--repo", root7])
    check("cargo detected", r.returncode == 0 and "fmt-check" in r.stdout
          and "clippy" in r.stdout and "cargo test" in r.stdout, r.stdout + r.stderr)

    root8 = make_repo(files={"package.json": json.dumps(
        {"name": "x", "scripts": {"test": "vitest", "lint": "eslint ."}})})
    r = run_engine(["detect", "--repo", root8])
    check("node detected (npm default)", r.returncode == 0 and "npm test" in r.stdout
          and "npm run lint" in r.stdout, r.stdout + r.stderr)

    root9 = make_repo(files={"package.json": json.dumps(
        {"name": "x", "scripts": {"test": "vitest"}}),
        "pnpm-lock.yaml": "lockfileVersion: 9"})
    r = run_engine(["detect", "--repo", root9])
    check("pnpm lockfile switches package manager",
          r.returncode == 0 and "pnpm test" in r.stdout, r.stdout + r.stderr)

    root10 = make_repo(files={"project.godot": "[application]\n",
                               "tests/verify_demo.gd": "extends SceneTree\n"})
    # Sanitize the environment so a host-installed Godot cannot leak in.
    godot_env = {"PATH": "", "GODOT_BIN": "",
                 "SystemRoot": os.environ.get("SystemRoot", ""),
                 "TEMP": tempfile.gettempdir(), "TMP": tempfile.gettempdir()}
    r = subprocess.run([PY, ENGINE, "detect", "--repo", root10],
                       capture_output=True, text=True, encoding="utf-8",
                       errors="replace", timeout=120, env=godot_env)
    check("godot without binary fails closed", r.returncode == 2
          and "godot" in r.stderr.lower(), r.stderr)
    r = run_engine(["detect", "--repo", root10, "--godot", "C:/fake/godot_console.exe"])
    check("godot with --godot detects probes", r.returncode == 0
          and "probe-verify_demo" in r.stdout, r.stdout + r.stderr)

    root11 = make_repo(files={"Makefile": "lint:\n\techo lint\n\ntest:\n\techo test\n"})
    r = run_engine(["detect", "--repo", root11])
    check("make fallback detected", r.returncode == 0 and "make test" in r.stdout
          and "make lint" in r.stdout, r.stdout + r.stderr)

    root12 = make_repo(files={"pyproject.toml": "[project]\nname='x'\n"})
    import importlib.util as _ilu
    host_has_py_tools = _ilu.find_spec("pytest") is not None or shutil.which("ruff")
    r = run_engine(["detect", "--repo", root12])
    if host_has_py_tools:
        check("python detected (host tools available)", r.returncode == 0,
              r.stdout + r.stderr)
    else:
        check("python without tools fails closed", r.returncode == 2,
              str(r.returncode))

    # ---- 13. detect --write bootstrap ---------------------------------------
    root13 = make_repo(files={"Cargo.toml": "[package]\n"})
    r = run_engine(["detect", "--repo", root13, "--write"])
    cfg_path = os.path.join(root13, ".harness", "local-ci.json")
    check("detect --write creates config", r.returncode == 0 and os.path.isfile(cfg_path),
          r.stderr)
    r = run_engine(["detect", "--repo", root13, "--write"])
    check("detect --write refuses overwrite without --force", r.returncode == 2,
          str(r.returncode))
    r = run_engine(["detect", "--repo", root13, "--write", "--force"])
    check("detect --write --force overwrites", r.returncode == 0, r.stderr)
    with open(cfg_path, encoding="utf-8") as f:
        written = json.load(f)
    check("written config is valid + runnable",
          written.get("schema") == 1 and written.get("profiles", {}).get("fast"),
          json.dumps(written)[:200])
    r = run_engine(["run", "--repo", root13, "--profile", "fast", "--verbose"])
    # cargo may not be installed here; either outcome proves the written config
    # is structurally valid (not a config error).
    check("written config is not a config error", r.returncode != 2, r.stderr)

    # ---- 14. list verb -------------------------------------------------------
    r = run_engine(["list", "--repo", root7, "--profile", "fast"])
    check("list shows fast steps", r.returncode == 0 and "fmt-check" in r.stdout
          and "cargo test" not in r.stdout, r.stdout)

    # ---- 15. output bounding --------------------------------------------------
    root14 = make_repo()
    write_probe(root14, "spam.py",
                "import sys\nsys.stdout.write('x' * 300000)\n")
    cfg7 = {"schema": 1,
            "steps": [{"name": "spam", "run": "{python} spam.py"}],
            "profiles": {"fast": ["spam"], "full": ["spam"]}}
    write_config(root14, cfg7)
    r = run_engine(["run", "--repo", root14, "--profile", "fast", "--verbose",
                    "--max-output-chars", "1000"])
    check("bounded output does not hang or crash", r.returncode == 0, r.stderr)
    check("bounded output truncates", "truncated" in r.stdout, r.stdout[:200])

    # ---- 16. vendor verb -------------------------------------------------------
    dest = os.path.join(tempfile.mkdtemp(prefix="local-ci-vendor-"), "local-ci.py")
    r = run_engine(["vendor", "--out", dest])
    check("vendor copies the engine", r.returncode == 0 and os.path.isfile(dest), r.stderr)
    if os.path.isfile(dest):
        with open(ENGINE, "rb") as a, open(dest, "rb") as b:
            check("vendored copy is identical", a.read() == b.read())

    # ---- 17. detection-mode run (no config at all) ---------------------------
    import importlib.util as _ilu2
    if _ilu2.find_spec("pytest") is not None:
        root15 = make_repo(files={"pyproject.toml": "[project]\nname='x'\n",
                                  "tests/test_ok.py":
                                      "def test_ok():\n    assert True\n"})
        r = run_engine(["run", "--repo", root15, "--profile", "full"])
        check("detection-mode run executes (pytest fixture)", r.returncode == 0,
              (r.stdout + r.stderr)[-500:])
    else:
        print("  skip detection-mode run test (pytest not available on host)")

    # ---- summary ---------------------------------------------------------------
    print("\nlocal-ci-tests: %d passed, %d failed" % (passed, failed))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())