# Local pre-push fast gate (T1007, issue #978)

Fast local mirror of the CI change-scoped checks, runnable before `git push`.
It reuses `tools/select-ci-scope.ps1` (the same classifier as the CI `changes`
job) so a clean push does not need to wait minutes for GitHub Actions.

Source of truth: `modules/factory-tools/tools/prepush.ps1` (root shim
`tools/prepush.ps1`, tests `tools/prepush-tests.ps1`). Deterministic, read-only,
Windows PowerShell 5.1 and PowerShell 7 compatible.

## Usage

```powershell
# Scope from unpushed commits (upstream @{u}, else origin/main), run gate
pwsh -NoProfile -File tools/prepush.ps1

# Explicit base ref or explicit path list
pwsh -NoProfile -File tools/prepush.ps1 -BaseRef origin/main
pwsh -NoProfile -File tools/prepush.ps1 -Paths tools/foo.ps1,docs/x.md -Plan
pwsh -NoProfile -File tools/prepush.ps1 -PathFile changed.txt -Plan -Json
```

Exit codes: `0` = all selected checks passed; `1` = a check failed;
`2` = usage/IO error (bad root, missing selector or required script).

`-Plan` prints the selected steps without running them; `-Json` emits the
machine-readable result (scope, full_fallback reason, per-step status).

## Steps selected by scope

| Step | Tool | Selected when |
| --- | --- | --- |
| `drift` | `tools/root-module-drift-guard.ps1` | always (manifest digests + root/module drift) |
| `syntax` | `tools/syntax-guard.ps1` | any changed `.ps1` (whole-tree `-Root -Recurse` in full fallback) |
| `docs_lint` | `tools/docs-linter.ps1` | any changed `.md` |
| `harness_tests` | `orchestration/harness/harness-tests.ps1` | `scope.harness` |
| `module_layout_tests` | `tools/module-layout-tests.ps1` | `scope.module_layout` |
| `targeted_tools` | `tools/check.ps1 -ChangedFiles <paths>` | `scope.targeted_tools` |
| companions | sibling lints (below) | always; skipped when the tool is not present |

## Fail-closed rules

- Unknown `.ps1` path -> `select-ci-scope` sets `full_fallback` -> every step
  runs (drift, syntax, docs_lint, harness, module_layout, targeted, companions).
- Git base cannot be resolved (no upstream, no `origin/main`, not a repo):
  forced full fallback; `targeted_tools` then runs `check.ps1 -Quiet` (all
  suites) and `syntax` scans the whole tree.
- Selector cannot be loaded: forced full fallback.
- A selected step whose script is missing: error (exit 2).
- A present companion that exits non-zero: gate fails (exit 1).
- Fail-fast: the gate stops at the first failed/error step; later steps are
  reported `skipped` with `not run: earlier step failed`.
- `-BaseRef` / upstream is not fetched; a stale `origin/main` over-scopes
  (runs more checks) but never under-scopes.

## Composition with sibling lints

Companion tools run with no arguments when the file exists, and are reported
`skipped` (`companion not present`) otherwise. They land from other tasks:

- `tools/anti-cheat-lint.ps1` (issue #979, diff row 2)
- `tools/min-tests-floor.ps1` (issue #980, diff row 4)
- `tools/push-pii-scrub-scan.ps1` (issue #953, PII/secret diff scan)

## Git hook contract (not wired here)

`.githooks/pre-push` is owned by issue #953 and is intentionally not created or
modified by T1007. When it lands, it should invoke the gate and propagate its
exit code:

```sh
#!/bin/sh
pwsh -NoProfile -File tools/prepush.ps1
```

The gate reads no stdin; the hook does not need to forward pre-push ref lines
(push range is derived from `-BaseRef`, `@{u}`, or `origin/main`). Exit `0`
allows the push; non-zero blocks it. `git config core.hooksPath .githooks`
installation remains with the hook owner.

## Limits

- Local gate only: CI (`selftest`) stays the required status check.
- No network, no `git fetch`, no writes outside TEMP in tests.
- Tests are hermetic: TEMP fixture tree with stub checks, a TEMP git repo for
  the base-diff path, and CLI smoke tests through the root shim.
