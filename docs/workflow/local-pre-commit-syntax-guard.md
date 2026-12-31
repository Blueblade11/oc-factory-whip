# Optional local pre-commit hook with syntax-guard (T372 / #459)

SG-5 of T365 (#451). This documents an **optional, local-only** git hook that
runs the full-tree PowerShell syntax guard before a commit is created. Nothing
in this change installs a hook, modifies `.git`, or adds files under `.github`
(G7 owner-controlled paths).

## Why

Basic PowerShell syntax errors (missing braces, bad `param` blocks, stray tokens
such as the `[switch],` interpolation defect) previously reached `impl-done`,
CI, or runtime. `tools/syntax-guard.ps1` (T368/SG-1, #455) provides a fast,
deterministic AST parse gate. A local hook is a convenience backstop that catches
those errors before the commit object exists; it is not a replacement for the
engine/CI gates below.

## What the guard checks

`tools/syntax-guard.ps1` is PS 5.1 and PS 7 compatible and never executes the
target script (`[System.Management.Automation.Language.Parser]::ParseFile` only
reads it):

- Parses `.ps1`, `.psm1`, `.psd1`; scans `.ps1`, `.psm1`, `.psd1`, `.md` in
  `-Root <dir> -Recurse` mode, ordinal-sorted for deterministic output.
- Content rules: S10 (UTF-8 BOM required on shipped `.ps1`), S11 (ASCII-only in
  PS5.1-run scripts), S12 (mojibake regression guard on `.md`/`.ps1`; T517/#678,
  T512/#673, T902/#804).
- Default exclusions: `.git`, `.harness`, `node_modules`, `worktrees`; override
  with `-Exclude <pattern[]>`. Exact root-level G7 compat copies
  (`tools/{doctor,bootstrap,backup,restore}.ps1` and their
  `modules/factory-tools/tools/` mirrors) are exempt from content rules.
- Exit codes: `0` = all clean, `1` = one or more parse/content errors printed as
  `file:line:col: message` plus a `syntax-guard: FAIL (...)` summary, `2` =
  usage/input error.

Full-tree command (verified clean on this tree: `syntax-guard: OK`, exit `0`):

```powershell
pwsh -NoProfile -File tools/syntax-guard.ps1 -Root . -Recurse
```

## Installing the optional hook

Place a `pre-commit` file in the git hooks directory. Git runs hooks with the
worktree root as the working directory, so the relative `tools/syntax-guard.ps1`
path resolves without extra path logic.

In a linked worktree `.git` is a file, not a directory; hooks live in the common
git dir reported by `git rev-parse --git-common-dir` (for this project's
worktrees, `<main checkout>/.git/hooks`). Alternatively set `core.hooksPath` to
a local directory outside version control.

Git for Windows executes hooks through `sh`, so use an extensionless `sh` hook
at `.git/hooks/pre-commit` that invokes the guard with PowerShell 7:

```sh
#!/bin/sh
exec pwsh -NoProfile -File tools/syntax-guard.ps1 -Root . -Recurse
```

If `pwsh` is not on `PATH`, use the Windows PowerShell 5.1 edition instead:

```sh
#!/bin/sh
exec powershell.exe -NoProfile -ExecutionPolicy Bypass -File tools/syntax-guard.ps1 -Root . -Recurse
```

The hook's exit status is the guard's exit status (`0` = commit proceeds,
`1` = commit blocked, `2` = usage/input error).

A failing parse or content rule returns exit code `1`, which aborts the commit
and prints the offending `file:line:col: message` lines. Fix the file, stage the
fix, and commit again. A one-off bypass is `git commit --no-verify`; bypassing
does not exempt the change from `impl-done` or CI.

## Verification

```powershell
# Guard itself (hermetic S1-S7 fixtures, both editions):
pwsh -NoProfile -File tools/syntax-guard-tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tools/syntax-guard-tests.ps1

# Smoke-test the exact hook command from the repo root:
pwsh -NoProfile -File tools/syntax-guard.ps1 -Root . -Recurse
```

## Relation to harness gates

| Layer | Scope | Source |
|---|---|---|
| Per-write read-back | `Test-PsParse` / `Assert-PsParseAfterWrite` immediately after every programmatic PowerShell write | `modules/factory-core/engine/README.md` (T371/#458, SG-4) |
| Local hook (optional) | Full-tree `-Root . -Recurse` on `git commit` | this doc (T372/#459, SG-5) |
| `harness.ps1 impl-done` | Changed `.ps1` files, or full tree when an engine/tool path changed | `modules/factory-core/engine/harness.ps1` (`Get-PsParseErrors`, T370/#457, SG-3) |
| CI preflight | Changed `.ps1` files in the PR/push, plus BOM/native-stderr check | `.github/workflows/ci.yml` (`preflight`, T527/#686) |

The local hook is opt-in and clone-local; none of these gates is a substitute for
another.
