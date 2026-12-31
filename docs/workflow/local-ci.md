# Host-local CI for any repo (T1149, issue #1276)

One generic, deterministic, zero-token gate that any repository on this
machine can run before it claims done: pure command steps, declarative
per-repo config, no inference, no GitHub API, no pwsh dependency for the
engine. Owner design update 2026-12-31: Python 3 (stdlib only, single
file), cross-platform, auto-adapting when no config exists.

Source of truth: `modules/factory-tools/tools/local-ci.py` (root shim
`tools/local-ci.py`, hermetic tests `modules/factory-tools/tools/local-ci-tests.py`,
root shim `tools/local-ci-tests.py`). Recovers the lost T1007/T1011 local-gate
work (commits `4e587c8`, `e73fa80`); those pwsh gates remain as
factory-whip-specific tools (see `prepush-gate.md`, `local-scoped-verify.md`)
while `local-ci.py` is the generic engine for every repo.

## Usage

```powershell
# Run a profile for a repo (default profile: fast)
python tools/local-ci.py --repo <repo> [--profile fast|full|<name>] [--verbose]

# Bootstrap: print the detected ecosystem + a proposed config; --write saves it
python tools/local-ci.py detect --repo <repo> [--write [--force]]

# Inspect the resolved plan without running it
python tools/local-ci.py list --repo <repo> --profile fast

# Vendor the single-file engine into a repo that cannot reference this one
python tools/local-ci.py vendor --out <repo>/tools/local-ci.py
```

Exit codes: `0` = all steps passed; `1` = a step failed (non-zero
propagation, timeout, or `expectExit` mismatch); `2` = config/detection/usage
error (fail closed - success is never claimed on a broken gate).

## Enable for a new repo (< 10 lines)

1. Reference or vendor the engine: `python <factory>\tools\local-ci.py vendor --out <repo>\tools\local-ci.py`.
2. Create `<repo>\.harness\local-ci.json` - hand-write it, or run
   `python tools/local-ci.py detect --repo <repo> --write` to generate one
   from the detection table.
3. Run `python tools\local-ci.py --repo <repo> --profile fast`.
4. Optional: commit the config to opt the repo into the pre-push hook
   (`.githooks/pre-push` runs the `fast` profile whenever
   `.harness/local-ci.json` exists, additive to the secret scan).

## Config schema (`.harness/local-ci.json`)

```json
{
  "schema": 1,
  "steps": [
    {"name": "lint", "run": "ruff check .", "cwd": ".",
     "timeoutSec": 300, "expectExit": 0, "env": {"NO_COLOR": "1"}}
  ],
  "profiles": {"fast": ["lint"], "full": ["lint", "test"]}
}
```

- `steps[].name` (required, unique): step identifier.
- `steps[].run` (required): command string (run by the OS shell) or argv
  array (run directly, no shell). Placeholders: `{python}` = the interpreter
  running the engine, `{repo}` = repo root, `{godot}` = Godot binary
  (`--godot` > `$GODOT_BIN` > PATH).
- `steps[].cwd` (default `.`), `timeoutSec` (default 600), `expectExit`
  (default 0), `env` (extra environment merged over the inherited env).
- `profiles`: profile name -> ordered step names. `fast` and `full` are the
  built-in names (`full` should be everything); any other name in the config
  is also selectable with `--profile`.

Fail closed (exit 2) on: unreadable/invalid JSON, missing `steps`/`profiles`,
missing or unknown step fields, `run` of a wrong shape, duplicate step
names, profiles referencing unknown steps, unknown `--profile`. Steps not in
the selected profile produce a warning, not a failure.

## Detection (no config committed)

With no `.harness/local-ci.json`, the engine adapts deterministically from
repo contents (zero token, no network):

| Marker | Ecosystem | fast steps | full steps |
| --- | --- | --- | --- |
| `Cargo.toml` | cargo | `cargo fmt --check`, `cargo clippy` | + `cargo test` |
| `package.json` | node | `lint` script (pm from lockfile: pnpm/yarn/npm) | + `test`, `build` scripts |
| `pyproject.toml` / `requirements.txt` | python | `ruff check .` (if on PATH) | + `pytest -q` (if importable) |
| `project.godot` | godot | dev-harness `parse` (if `tools/dev-harness/run.ps1` + pwsh) | + dev-harness `all`, each `tests/verify_*.gd` probe |
| `*.blood` | blood | `blood check` (needs `blood` on PATH) | + `blood test` |
| `Makefile` (fallback) | make | `lint`, `check` targets | + `test` target |

Unknown ecosystem, unresolvable toolchain (e.g. Godot repo with no binary:
pass `--godot <path>` or set `GODOT_BIN`), or a marker with no runnable
target fails closed with a message telling you to write a config. `detect`
prints the detected steps and a ready-to-commit config; `detect --write`
saves it (refuses to overwrite unless `--force`).

## Triggers

1. **CLI one-shot** (agents and humans): run the `fast` profile before
   claiming a task done; `full` before handoff/merge. One command, no token:
   `python tools\local-ci.py --repo <repo> --profile fast`.
2. **Opt-in pre-push hook**: `.githooks/pre-push` (installed via
   `git config core.hooksPath .githooks`) runs the secret/PII scan first,
   then - only when `.harness/local-ci.json` exists - the `fast` profile
   (`tools/local-ci.py --profile fast`). Committing a config is the opt-in;
   deleting it opts back out.
3. **Scheduled full run**: any scheduler (cron task, harness job) may run
   `python <factory>\tools\local-ci.py --repo <repo> --profile full`
   periodically; it is deterministic and offline, so it never needs GitHub.

Output is bounded per step (`--max-output-chars`, default 200000; tail is
shown on failure). A step timeout kills the step's process tree on POSIX
(process group) and the direct child on Windows.

## factory-whip

This repo opts in with `.harness/local-ci.json`: `fast` = drift guard +
module verify; `full` adds the local-ci self-test suite and `tools/check.ps1`
(all discovered suites). The factory-specific scoped gate remains available
ad hoc: `pwsh -NoProfile -File tools/prepush.ps1` (see `prepush-gate.md`)
and `pwsh -NoProfile -File tools/local-scoped-verify.ps1` (see
`local-scoped-verify.md`).

## vibecode-jrpg-project adoption

The repo keeps its verification in `tools/dev-harness/run.ps1` (headless
Godot). Commit `.harness/local-ci.json` there with dev-harness steps
(`parse` in `fast`; `import`/`probes`/`boot`/`docs` in `full`), then run:

```powershell
python "F:\Opencode Projects\oc-factory-whip\tools\local-ci.py" --repo "F:\Opencode Projects\new-game-project" --profile fast
```

or vendor the engine into that repo (`vendor --out <repo>\tools\local-ci.py`)
and run `python tools\local-ci.py --repo . --profile fast` from inside it.
Godot binary resolution stays inside dev-harness (`-Godot` param,
`$env:GODOT_BIN`, documented default paths), so the engine needs only
`python` and `pwsh` on PATH.

## Hermetic tests

`python modules/factory-tools/tools/local-ci-tests.py` (or the root shim
`tools/local-ci-tests.py`): step execution and ordering, non-zero exit
propagation, `expectExit` matching, timeout kill, fail-closed on every bad
config shape (including unknown step fields and unknown profiles), cwd/env/argv
handling, output bounding, vendor, detection table (cargo/node/pnpm/godot/
make/python), detection-mode run on a non-factory fixture repo, and the root
shim. Every fixture is a fresh temp directory outside this repo.