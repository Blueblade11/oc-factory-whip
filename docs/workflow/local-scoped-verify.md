# Local scoped verification (T1011 / #982)

`tools/local-scoped-verify.ps1` runs locally the exact suites `.github/workflows/ci.yml` would select for a set of changed files. It does **not** re-implement scope classification: it computes changed paths (git ref range or explicit file list), writes them to a temp path file, and invokes `tools/select-ci-scope.ps1 -PathFile <temp> -Json` as the single source of truth.

## Usage

```powershell
pwsh -NoProfile -File tools/local-scoped-verify.ps1
pwsh -NoProfile -File tools/local-scoped-verify.ps1 -RefRange 'origin/main...HEAD'
pwsh -NoProfile -File tools/local-scoped-verify.ps1 -Paths tools/check.ps1,docs/workflow/token-efficiency.md
pwsh -NoProfile -File tools/local-scoped-verify.ps1 -PathFile changed-paths.txt -Json
pwsh -NoProfile -File tools/local-scoped-verify.ps1 -List
```

Parameters: `-RefRange` (default `origin/main..HEAD`, only when no `-Paths`/`-PathFile`), `-Paths` (array, comma-separated, or `.txt`/`.list`), `-PathFile`, `-Root`, `-SelectorPath`, `-List` (print selected suites without running), `-Json` (single JSON result object), `-KeepLogs`.

## Scope-to-suite mapping (mirrors `ci.yml`)

| Scope flag (from selector) | Suites run |
| --- | --- |
| always (preflight + manifest) | `tools/root-module-drift-guard.ps1`, `tools/syntax-guard.ps1 -File <each changed .ps1 that exists>`, `tools/factory-modules.ps1 verify` |
| `harness` or `full_fallback` | `orchestration/harness/harness-tests.ps1` |
| `module_layout` or `full_fallback` | `tools/module-layout-tests.ps1` |
| `dispatch`, `targeted_tools`, or `full_fallback` | `tools/dispatch-queue-tests.ps1`, `tools/dispatch-gate-tests.ps1`, `tools/dispatch-turbo-tests.ps1`, `tools/dispatch-gate-owner-tests.ps1` |
| `targeted_tools` or `full_fallback` | `tools/check.ps1 -ChangedFiles <paths> -Quiet` |
| `docs_only` | preflight + manifest only |

Suite stdout/stderr go to temp files under `$env:TEMP`; only a compact `PASS`/`FAIL` line per suite plus the final count is printed. Failures print the last 8 log lines and keep the log directory; successes delete it. `-Json` returns `ok`, `mode`, `ref_range`, `changed_paths`, `scope`, `suites` (name/status/exit_code/duration_ms/detail/tail/log), `passed`, `failed`, `total`, `error`.

## Exit codes and fail-closed

- `0`: all selected suites passed (or `-List` selected valid suites).
- `1`: one or more selected suites failed; other suites still run so the summary is deterministic.
- `2`: fail-closed — missing/failing/invalid scope selector, empty change set, all-false scope, missing step script, bad git range, or no PowerShell host. No suite is executed on fail-closed.

Hermetic tests: `pwsh -NoProfile -File tools/local-scoped-verify-tests.ps1` (temp fixture repo + stub selector; no network or real-repo mutation).
