#!/usr/bin/env python3
"""local-ci.py - generic host-local CI runner (T1149 / #1276).

One deterministic, zero-token gate that ANY repository on this machine can
run before it claims "done": pure command steps, declarative per-repo config,
no inference, no GitHub API, no pwsh dependency for the engine itself.

Config lives in the target repo at `.harness/local-ci.json`:

    {
      "schema": 1,
      "steps": [
        {"name": "lint", "run": "ruff check .", "cwd": ".",
         "timeoutSec": 300, "expectExit": 0, "env": {"NO_COLOR": "1"}}
      ],
      "profiles": {"fast": ["lint"], "full": ["lint", "test"]}
    }

Each step is a pure command: `run` is a command string (executed by the OS
shell) or an argv array (executed directly). Optional per step: `cwd`
(default: repo root), `timeoutSec` (default 600), `expectExit` (default 0),
`env` (extra environment, merged over the inherited env). Unknown step
fields, unknown profile references, duplicate step names and missing fields
all fail closed (exit 2).

With NO config, the runner auto-adapts: it detects the repo ecosystem from
its contents (deterministic table, zero token) and runs a generated fast/full
profile. See `detect` below. Unknown ecosystem fails closed with a message
telling the user to write a config.

Placeholders in `run` (string or argv elements):
  {python}  -> sys.executable (the interpreter running this engine)
  {repo}    -> absolute path of the repo root
  {godot}   -> Godot binary resolved from --godot > $GODOT_BIN > PATH

Verbs:
  run (default)  run the steps of the selected profile
  detect         print detected ecosystem + a proposed .harness/local-ci.json
                 (--write saves it; refuses to overwrite unless --force)
  list           print the resolved steps of the selected profile
  vendor         copy this single file to --out (a repo can vendor the engine)

Profiles: `fast` (pre-push: seconds) and `full` (everything) are the built-in
names; `--profile <name>` also accepts any profile defined in the config.
Default: `fast`.

Exit codes: 0 = all steps passed; 1 = a step failed (non-zero propagation,
timeout, or expectExit mismatch); 2 = config/detection/usage error (fail
closed - success is never claimed on a broken gate).

Hermetic tests: modules/factory-tools/tools/local-ci-tests.py.
Docs: docs/workflow/local-ci.md.
"""
import argparse
import importlib.util
import json
import os
import shutil
import signal
import subprocess
import sys
import time

SCHEMA_VERSION = 1
DEFAULT_TIMEOUT_SEC = 600
DEFAULT_MAX_OUTPUT_CHARS = 200000
FAILURE_TAIL_CHARS = 4000
STEP_FIELDS = {"name", "run", "cwd", "timeoutSec", "expectExit", "env"}
BLOOD_SCAN_LIMIT = 1000

EXIT_OK = 0
EXIT_STEP_FAIL = 1
EXIT_CONFIG_FAIL = 2


class ConfigError(Exception):
    """Fail-closed config/detection error. Exit code 2."""


def _die_config(msg):
    sys.stderr.write("local-ci: ERROR: %s\n" % msg)
    sys.exit(EXIT_CONFIG_FAIL)


def _fail_step(name, detail):
    sys.stderr.write("local-ci: FAIL: step '%s': %s\n" % (name, detail))


# --------------------------------------------------------------------------
# Config loading / validation (fail closed)
# --------------------------------------------------------------------------

def load_config(repo):
    """Return the parsed config dict for the repo, or None when absent."""
    path = os.path.join(repo, ".harness", "local-ci.json")
    if not os.path.isfile(path):
        return None
    try:
        with open(path, "r", encoding="utf-8") as f:
            cfg = json.load(f)
    except (OSError, ValueError) as exc:
        _die_config("config %s unreadable: %s" % (path, exc))
    if not isinstance(cfg, dict):
        _die_config("config %s must be a JSON object" % path)
    return cfg


def _validate_step(step, index, path):
    if not isinstance(step, dict):
        _die_config("%s: steps[%d] must be an object" % (path, index))
    unknown = sorted(set(step) - STEP_FIELDS)
    if unknown:
        _die_config("%s: steps[%d] ('%s') has unknown field(s): %s "
                    "(known: %s)" % (path, index, step.get("name", "?"),
                                     ", ".join(unknown),
                                     ", ".join(sorted(STEP_FIELDS))))
    name = step.get("name")
    if not isinstance(name, str) or not name.strip():
        _die_config("%s: steps[%d] missing required field 'name'" % (path, index))
    run = step.get("run")
    if run is None:
        _die_config("%s: step '%s' missing required field 'run'" % (path, name))
    if not isinstance(run, (str, list)) or (isinstance(run, list) and
                                           not all(isinstance(a, str) for a in run)):
        _die_config("%s: step '%s': 'run' must be a command string or an "
                    "array of strings (unknown step shape)" % (path, name))
    if isinstance(run, str) and not run.strip():
        _die_config("%s: step '%s': 'run' must not be empty" % (path, name))
    cwd = step.get("cwd", ".")
    if not isinstance(cwd, str):
        _die_config("%s: step '%s': 'cwd' must be a string" % (path, name))
    timeout = step.get("timeoutSec", DEFAULT_TIMEOUT_SEC)
    if not isinstance(timeout, int) or isinstance(timeout, bool) or timeout <= 0:
        _die_config("%s: step '%s': 'timeoutSec' must be a positive integer" % (path, name))
    expect = step.get("expectExit", 0)
    if not isinstance(expect, int) or isinstance(expect, bool) or expect < 0:
        _die_config("%s: step '%s': 'expectExit' must be a non-negative integer" % (path, name))
    env = step.get("env", {})
    if not isinstance(env, dict) or not all(isinstance(k, str) and isinstance(v, str)
                                            for k, v in env.items()):
        _die_config("%s: step '%s': 'env' must be an object of string->string" % (path, name))
    return {"name": name, "run": run, "cwd": cwd, "timeoutSec": timeout,
            "expectExit": expect, "env": env}


def validate_config(cfg, path):
    """Validate the config shape. Returns (steps, profiles); fail closed."""
    schema = cfg.get("schema")
    if schema is not None and schema != SCHEMA_VERSION:
        _die_config("%s: unsupported schema %r (expected %d)" % (path, schema, SCHEMA_VERSION))
    raw_steps = cfg.get("steps")
    if raw_steps is None:
        _die_config("%s: missing required field 'steps'" % path)
    if not isinstance(raw_steps, list) or not raw_steps:
        _die_config("%s: 'steps' must be a non-empty array" % path)
    steps = []
    seen = set()
    for i, raw in enumerate(raw_steps):
        step = _validate_step(raw, i, path)
        if step["name"] in seen:
            _die_config("%s: duplicate step name '%s'" % (path, step["name"]))
        seen.add(step["name"])
        steps.append(step)
    profiles = cfg.get("profiles")
    if profiles is None:
        _die_config("%s: config defines %d step(s) but no 'profiles'; add a "
                    "'profiles' object, e.g. {\"fast\": [...], \"full\": [...]}"
                    % (path, len(steps)))
    if not isinstance(profiles, dict) or not profiles:
        _die_config("%s: 'profiles' must be a non-empty object" % path)
    for pname, members in profiles.items():
        if not isinstance(pname, str) or not pname.strip():
            _die_config("%s: profile names must be non-empty strings" % path)
        if not isinstance(members, list) or not all(isinstance(m, str) for m in members):
            _die_config("%s: profile '%s' must be an array of step names" % (path, pname))
        for m in members:
            if m not in seen:
                _die_config("%s: profile '%s' references unknown step '%s' "
                            "(fail closed)" % (path, pname, m))
    return steps, profiles


# --------------------------------------------------------------------------
# Ecosystem detection (deterministic table, zero token)
# --------------------------------------------------------------------------

def _which(name):
    return shutil.which(name)


def _resolve_godot(godot_arg):
    candidate = godot_arg or os.environ.get("GODOT_BIN", "").strip()
    if candidate:
        return candidate
    for name in ("godot", "godot_console", "godot_console.exe"):
        found = _which(name)
        if found:
            return found
    return None


def _detect_cargo(steps):
    steps.append({"name": "fmt-check", "run": "cargo fmt --check",
                  "timeoutSec": 120, "profile": "fast"})
    steps.append({"name": "clippy", "run": "cargo clippy --all-targets -- --deny warnings",
                  "timeoutSec": 600, "profile": "fast"})
    steps.append({"name": "test", "run": "cargo test",
                  "timeoutSec": 1800, "profile": "full"})


def _detect_node(repo, steps):
    pkg_path = os.path.join(repo, "package.json")
    try:
        with open(pkg_path, "r", encoding="utf-8") as f:
            pkg = json.load(f)
    except (OSError, ValueError) as exc:
        raise ConfigError("package.json unreadable: %s" % exc)
    scripts = pkg.get("scripts", {}) if isinstance(pkg, dict) else {}
    if not isinstance(scripts, dict):
        scripts = {}
    if os.path.isfile(os.path.join(repo, "pnpm-lock.yaml")):
        pm = "pnpm"
    elif os.path.isfile(os.path.join(repo, "yarn.lock")):
        pm = "yarn"
    else:
        pm = "npm"
    if "lint" in scripts:
        steps.append({"name": "lint", "run": "%s run lint" % pm,
                      "timeoutSec": 300, "profile": "fast"})
    if "test" in scripts:
        steps.append({"name": "test", "run": "%s test" % pm,
                      "timeoutSec": 900, "profile": "full"})
    if "build" in scripts:
        steps.append({"name": "build", "run": "%s run build" % pm,
                      "timeoutSec": 900, "profile": "full"})
    if not any(s["name"] in ("lint", "test", "build") for s in steps):
        raise ConfigError("package.json has no test/lint/build scripts; "
                          "write .harness/local-ci.json instead")


def _detect_python(steps):
    ruff = _which("ruff")
    pytest_ok = importlib.util.find_spec("pytest") is not None
    if ruff:
        steps.append({"name": "ruff", "run": "ruff check .",
                      "timeoutSec": 300, "profile": "fast"})
    if pytest_ok:
        steps.append({"name": "pytest", "run": "{python} -m pytest -q",
                      "timeoutSec": 1800, "profile": "full"})
    if not ruff and not pytest_ok:
        raise ConfigError("python project detected but neither ruff (PATH) "
                          "nor pytest (this interpreter) is available; "
                          "install them or write .harness/local-ci.json")


def _detect_godot(repo, steps, notes, godot_arg):
    godot = _resolve_godot(godot_arg)
    if not godot:
        raise ConfigError("project.godot detected but no Godot binary could "
                          "be resolved; pass --godot <path-to-console-exe> or "
                          "set GODOT_BIN, or write .harness/local-ci.json")
    harness = os.path.join(repo, "tools", "dev-harness", "run.ps1")
    pwsh = _which("pwsh")
    if os.path.isfile(harness):
        if pwsh:
            steps.append({"name": "harness-parse", "profile": "fast", "timeoutSec": 600,
                          "run": ["pwsh", "-NoProfile", "-ExecutionPolicy", "Bypass",
                                  "-File", "tools/dev-harness/run.ps1", "-Phase", "parse",
                                  "-NoRecord"]})
            steps.append({"name": "harness-all", "profile": "full", "timeoutSec": 3600,
                          "run": ["pwsh", "-NoProfile", "-ExecutionPolicy", "Bypass",
                                  "-File", "tools/dev-harness/run.ps1", "-Phase", "all",
                                  "-NoRecord"]})
        else:
            notes.append("pwsh not on PATH: dev-harness steps skipped "
                         "(write a config if you need them)")
    probes_dir = os.path.join(repo, "tests")
    probes = []
    if os.path.isdir(probes_dir):
        probes = sorted(n for n in os.listdir(probes_dir)
                        if n.startswith("verify_") and n.endswith(".gd"))
    for probe in probes:
        rel = "tests/%s" % probe
        steps.append({"name": "probe-" + probe[:-3], "profile": "full", "timeoutSec": 300,
                      "run": ["{godot}", "--headless", "--path", "{repo}",
                              "--script", rel]})
    if not steps and not probes:
        raise ConfigError("project.godot detected but no tests/verify_*.gd probes "
                          "and no tools/dev-harness/run.ps1; write "
                          ".harness/local-ci.json")



def _detect_blood(steps):
    if not _which("blood"):
        raise ConfigError("*.blood files found but no 'blood' tool on PATH; "
                          "install it or write .harness/local-ci.json")
    steps.append({"name": "blood-check", "run": "blood check",
                  "timeoutSec": 300, "profile": "fast"})
    steps.append({"name": "blood-test", "run": "blood test",
                  "timeoutSec": 600, "profile": "full"})


def _detect_make(repo, steps):
    import re
    targets = set()
    makefile = os.path.join(repo, "Makefile")
    try:
        with open(makefile, "r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if line.startswith("\t") or line.startswith(" "):
                    continue
                m = re.match(r"^([A-Za-z0-9][A-Za-z0-9_-]*):(?!=)", line)
                if m:
                    targets.add(m.group(1))
    except OSError as exc:
        raise ConfigError("Makefile unreadable: %s" % exc)
    if "lint" in targets:
        steps.append({"name": "lint", "run": "make lint",
                      "timeoutSec": 300, "profile": "fast"})
    if "check" in targets:
        steps.append({"name": "check", "run": "make check",
                      "timeoutSec": 300, "profile": "fast"})
    if "test" in targets:
        steps.append({"name": "test", "run": "make test",
                      "timeoutSec": 1800, "profile": "full"})
    if not steps:
        raise ConfigError("Makefile has no test/lint/check targets; write "
                          ".harness/local-ci.json instead")


def detect(repo, godot_arg=None):
    """Detect the repo ecosystem. Returns (steps, notes). Fail closed."""
    steps = []
    notes = []
    ecosystems = []
    if os.path.isfile(os.path.join(repo, "Cargo.toml")):
        ecosystems.append("cargo")
    if os.path.isfile(os.path.join(repo, "package.json")):
        ecosystems.append("node")
    if (os.path.isfile(os.path.join(repo, "pyproject.toml")) or
            os.path.isfile(os.path.join(repo, "requirements.txt"))):
        ecosystems.append("python")
    if os.path.isfile(os.path.join(repo, "project.godot")):
        ecosystems.append("godot")
    blood_files = []
    try:
        for root, _dirs, files in os.walk(repo):
            # Never descend into heavy caches; keep the scan bounded.
            _dirs[:] = [d for d in _dirs if d not in (".git", "node_modules", ".godot")]
            for fn in files:
                if fn.endswith(".blood"):
                    blood_files.append(fn)
                    break
            if len(blood_files) >= BLOOD_SCAN_LIMIT:
                break
    except OSError:
        blood_files = []
    if blood_files:
        ecosystems.append("blood")

    if not ecosystems and os.path.isfile(os.path.join(repo, "Makefile")):
        ecosystems.append("make")

    if not ecosystems:
        raise ConfigError("no recognized ecosystem (Cargo.toml, package.json, "
                          "pyproject.toml/requirements.txt, project.godot, "
                          "*.blood, Makefile) and no .harness/local-ci.json; "
                          "write a config - see docs/workflow/local-ci.md, or "
                          "bootstrap one with: local-ci.py detect --write")

    for eco in ecosystems:
        if eco == "cargo":
            _detect_cargo(steps)
        elif eco == "node":
            _detect_node(repo, steps)
        elif eco == "python":
            _detect_python(steps)
        elif eco == "godot":
            _detect_godot(repo, steps, notes, godot_arg)
        elif eco == "blood":
            _detect_blood(steps)
        elif eco == "make":
            _detect_make(repo, steps)
    return steps, notes


def detected_profiles(steps):
    """Build the built-in profiles object from detected steps (full = everything)."""
    fast = [s["name"] for s in steps if s["profile"] == "fast"]
    full = fast + [s["name"] for s in steps if s["profile"] == "full"]
    return {"fast": fast, "full": full}


def steps_from_detection(repo, godot_arg=None):
    """Detection-mode (steps, profiles). Raises ConfigError when fail-closed."""
    steps, notes = detect(repo, godot_arg)
    for s in steps:
        s.setdefault("cwd", ".")
        s.setdefault("expectExit", 0)
        s.setdefault("env", {})
    return steps, detected_profiles(steps), notes


# --------------------------------------------------------------------------
# Step resolution + execution
# --------------------------------------------------------------------------

def resolve_plan(steps, profiles, profile_name):
    """Return the ordered list of steps to run for profile_name."""
    if profile_name not in profiles:
        known = ", ".join(sorted(profiles))
        _die_config("profile '%s' not defined in config (known: %s)"
                    % (profile_name, known))
    by_name = {s["name"]: s for s in steps}
    plan = []
    for name in profiles[profile_name]:
        plan.append(by_name[name])
    used = {s["name"] for s in plan}
    unused = [s["name"] for s in steps if s["name"] not in used]
    if unused:
        sys.stderr.write("local-ci: WARNING: step(s) not in profile '%s': %s\n"
                         % (profile_name, ", ".join(unused)))
    return plan


def _expand(text, repo, godot):
    text = text.replace("{python}", sys.executable)
    text = text.replace("{repo}", repo)
    if "{godot}" in text:
        if not godot:
            raise ConfigError("placeholder {godot} could not be resolved: "
                              "pass --godot <path> or set GODOT_BIN")
        text = text.replace("{godot}", godot)
    return text


def _terminate(proc):
    """Best-effort kill of the step process (and its group on POSIX)."""
    try:
        if os.name == "posix":
            try:
                os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
                return
            except (OSError, ProcessLookupError):
                pass
        proc.kill()
    except (OSError, ProcessLookupError):
        pass


def _cap_output(text, limit):
    if len(text) <= limit:
        return text
    head = limit // 4
    tail = limit - head
    marker = "\n...[local-ci: output truncated, %d chars hidden]...\n" % (len(text) - limit)
    return text[:head] + marker + text[-tail:]


def run_step(step, repo, godot, max_output, verbose):
    """Execute one step. Returns (ok, detail)."""
    name = step["name"]
    try:
        if isinstance(step["run"], str):
            cmd = _expand(step["run"], repo, godot)
            shell = True
        else:
            cmd = [_expand(a, repo, godot) for a in step["run"]]
            shell = False
    except ConfigError as exc:
        _fail_step(name, str(exc))
        return False, str(exc)

    cwd = os.path.join(repo, step["cwd"]) if not os.path.isabs(step["cwd"]) else step["cwd"]
    if not os.path.isdir(cwd):
        detail = "cwd not found: %s" % cwd
        _fail_step(name, detail)
        return False, detail

    env = dict(os.environ)
    env.update(step["env"])
    kwargs = dict(cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                  shell=shell, encoding="utf-8", errors="replace")
    if os.name == "posix":
        kwargs["start_new_session"] = True
    sys.stdout.write("local-ci: RUN  %s\n" % name)
    sys.stdout.flush()
    start = time.monotonic()
    try:
        proc = subprocess.Popen(cmd, **kwargs)
    except OSError as exc:
        detail = "could not start step: %s" % exc
        _fail_step(name, detail)
        return False, detail
    timed_out = False
    try:
        out = proc.communicate(timeout=step["timeoutSec"])[0] or ""
    except subprocess.TimeoutExpired:
        timed_out = True
        _terminate(proc)
        try:
            out = proc.communicate(timeout=10)[0] or ""
        except subprocess.TimeoutExpired:
            out = ""
    code = proc.returncode
    elapsed = time.monotonic() - start
    out = _cap_output(out, max_output)

    if timed_out:
        detail = "timeout after %ds (timeoutSec=%d)" % (round(elapsed), step["timeoutSec"])
        _fail_step(name, detail)
        if out.strip():
            sys.stderr.write("--- output (tail) ---\n%s\n---------------------\n" % out[-FAILURE_TAIL_CHARS:])
        return False, detail
    if code != step["expectExit"]:
        detail = "exit %d (expected %d)" % (code, step["expectExit"])
        _fail_step(name, detail)
        if out.strip():
            sys.stderr.write("--- output (tail) ---\n%s\n---------------------\n" % out[-FAILURE_TAIL_CHARS:])
        return False, detail
    if verbose and out.strip():
        sys.stdout.write(out if out.endswith("\n") else out + "\n")
    sys.stdout.write("local-ci: OK   %s (exit %d, %.1fs)\n" % (name, code, elapsed))
    return True, "exit %d" % code


# --------------------------------------------------------------------------
# Verbs
# --------------------------------------------------------------------------

def _build_plan(repo, args):
    """Load config or detection; return (steps, profiles, godot, source_label)."""
    godot = args.godot
    cfg = load_config(repo)
    cfg_path = os.path.join(repo, ".harness", "local-ci.json")
    if cfg is not None:
        steps, profiles = validate_config(cfg, cfg_path)
        return steps, profiles, godot, cfg_path
    try:
        steps, profiles, notes = steps_from_detection(repo, godot)
    except ConfigError as exc:
        _die_config(str(exc))
    for note in notes:
        sys.stderr.write("local-ci: note: %s\n" % note)
    return steps, profiles, godot, "(detected - no .harness/local-ci.json)"


def cmd_run(repo, args):
    steps, profiles, godot, source = _build_plan(repo, args)
    plan = resolve_plan(steps, profiles, args.profile)
    sys.stdout.write("local-ci: repo=%s profile=%s steps=%d source=%s\n"
                     % (repo, args.profile, len(plan), source))
    failures = 0
    start = time.monotonic()
    for step in plan:
        ok, _detail = run_step(step, repo, godot, args.max_output_chars, args.verbose)
        if not ok:
            failures += 1
    total = time.monotonic() - start
    if failures:
        sys.stderr.write("local-ci: FAIL: %d step(s) failed (profile '%s', %.1fs)\n"
                         % (failures, args.profile, total))
        return EXIT_STEP_FAIL
    sys.stdout.write("local-ci: PASS: %d step(s), profile '%s', %.1fs\n"
                     % (len(plan), args.profile, total))
    return EXIT_OK


def cmd_detect(repo, args):
    try:
        steps, notes = detect(repo, args.godot)
    except ConfigError as exc:
        _die_config(str(exc))
    profiles = detected_profiles(steps)
    sys.stdout.write("local-ci: detected ecosystem steps for %s\n" % repo)
    for note in notes:
        sys.stdout.write("local-ci: note: %s\n" % note)
    for step in steps:
        sys.stdout.write("  [%s] %s: %s\n" % (step["profile"], step["name"],
                           step["run"] if isinstance(step["run"], str) else " ".join(step["run"])))
    cfg = {"schema": SCHEMA_VERSION,
           "steps": [{k: v for k, v in s.items() if k != "profile"} for s in steps],
           "profiles": profiles}
    json_text = json.dumps(cfg, indent=2) + "\n"
    sys.stdout.write("\n--- proposed .harness/local-ci.json ---\n")
    sys.stdout.write(json_text)
    if args.write:
        out_path = os.path.join(repo, ".harness", "local-ci.json")
        if os.path.exists(out_path) and not args.force:
            _die_config("config already exists: %s (pass --force to overwrite)" % out_path)
        os.makedirs(os.path.dirname(out_path), exist_ok=True)
        with open(out_path, "w", encoding="utf-8", newline="\n") as f:
            f.write(json_text)
        sys.stdout.write("\nlocal-ci: wrote %s\n" % out_path)
    return EXIT_OK


def cmd_list(repo, args):
    steps, profiles, _godot, _source = _build_plan(repo, args)
    plan = resolve_plan(steps, profiles, args.profile)
    for step in plan:
        run = step["run"] if isinstance(step["run"], str) else " ".join(step["run"])
        sys.stdout.write("%s\t%s\t(timeout %ds, expect exit %d)\n"
                         % (step["name"], run, step["timeoutSec"], step["expectExit"]))
    return EXIT_OK


def cmd_vendor(repo, args):
    if not args.out:
        _die_config("vendor requires --out <path>")
    here = os.path.abspath(__file__)
    out = os.path.abspath(args.out)
    if out == here:
        sys.stdout.write("local-ci: vendor: source is already at %s\n" % out)
        return EXIT_OK
    os.makedirs(os.path.dirname(out) or ".", exist_ok=True)
    shutil.copyfile(here, out)
    sys.stdout.write("local-ci: vendored %s -> %s\n" % (here, out))
    return EXIT_OK


def build_parser():
    p = argparse.ArgumentParser(
        prog="local-ci.py",
        description="Generic host-local CI runner (zero token, no GitHub API). "
                    "See docs/workflow/local-ci.md.")
    p.add_argument("verb", nargs="?", default="run",
                   choices=("run", "detect", "list", "vendor"),
                   help="run (default), detect, list, or vendor")
    p.add_argument("--repo", default=".", help="repo root (default: current directory)")
    p.add_argument("--profile", default="fast",
                   help="profile name: 'fast', 'full', or any config-defined profile")
    p.add_argument("--godot", default="", help="path to the Godot console binary "
                   "(overrides $GODOT_BIN and PATH lookup)")
    p.add_argument("--max-output-chars", type=int, default=DEFAULT_MAX_OUTPUT_CHARS,
                   help="per-step output capture cap (default %d)" % DEFAULT_MAX_OUTPUT_CHARS)
    p.add_argument("--verbose", action="store_true",
                   help="print step output on success too")
    p.add_argument("--write", action="store_true",
                   help="with detect: write the proposed config to .harness/local-ci.json")
    p.add_argument("--force", action="store_true",
                   help="with detect --write: overwrite an existing config")
    p.add_argument("--out", default="", help="with vendor: destination path")
    return p


def main(argv=None):
    args = build_parser().parse_args(argv)
    repo = os.path.abspath(args.repo)
    if not os.path.isdir(repo):
        sys.stderr.write("local-ci: ERROR: repo not found: %s\n" % repo)
        return EXIT_CONFIG_FAIL
    if args.verb == "detect":
        return cmd_detect(repo, args)
    if args.verb == "list":
        return cmd_list(repo, args)
    if args.verb == "vendor":
        return cmd_vendor(repo, args)
    return cmd_run(repo, args)


if __name__ == "__main__":
    sys.exit(main())