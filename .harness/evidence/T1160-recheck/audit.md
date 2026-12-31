# T1160 (#1035) post-merge audit — GAP: PR #1156 not merged on main

Base: `origin/main` @ `f000fe31` (worktree-implementer-mve7xf)
Verdict: **GAP** — PR #1156 (T1137/#1035) is still **OPEN**; none of its four changes exist on
main. The audit targets (`tools/readme-drift-check.ps1`, `tools/readme-drift-check-tests.ps1`,
the `ci.yml` preflight step, the refreshed README) are absent from main, so "README passes 0
findings, 19/19 tests green, CI preflight step intact" cannot be asserted.

## Exact gap — PR #1156 (T1137/#1035) not on main

- `gh pr view 1156`: `state=OPEN`, `base=main`, `head=worktree-implementer-3a7d3b @ 797f5a45`,
  `mergeable=MERGEABLE`, `mergeStateStatus=BEHIND`, `isDraft=false`, `mergedAt=null`,
  `mergeCommit=null`. All 8 reported checks SUCCESS (Detect changed paths, Fast preflight,
  Self-tests PS7, Factory modules verify, Dispatch suites, Targeted tool suites, selftest,
  GitGuardian).
- `git merge-base --is-ancestor b4424e9 HEAD` → exit 1 (T1137 commit not an ancestor of main).
- `Test-Path tools/readme-drift-check.ps1` → `False`; `git log -- tools/readme-drift-check.ps1`
  on main → empty; `git grep "readme-drift" -- .github/workflows/ci.yml` → no match.
- PR branch does contain the work: `797f5a45` is 17 commits ahead of `origin/main`
  (last sync merge `abe22ef`, i.e. behind current main `f000fe31`); its tree has
  `tools/readme-drift-check.ps1`, `tools/readme-drift-check-tests.ps1`, and the preflight step
  `& (Join-Path $env:GITHUB_WORKSPACE 'tools/readme-drift-check.ps1')` (fail-closed
  `if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }`).
- Required follow-up: bring PR #1156 up to date with main (branch is BEHIND), merge it, then
  re-run the T1160 audit (drift check 0 findings + 19/19 tests + preflight step intact).

## Checks runnable on main (f000fe31)

| Check | Command | Outcome |
|---|---|---|
| README drift check | `tools/readme-drift-check.ps1` | NOT RUNNABLE — file absent on main (gap) |
| README drift tests (19/19) | `tools/readme-drift-check-tests.ps1` | NOT RUNNABLE — file absent on main (gap) |
| CI preflight step | grep `readme-drift` in `.github/workflows/ci.yml` | ABSENT on main (gap) |
| Syntax guard | `pwsh -NoProfile -File tools/syntax-guard.ps1 -Root . -Recurse` | exit 0 — `syntax-guard: OK (658 file(s) checked)` |
| Docs linter | `pwsh -NoProfile -File tools/docs-linter.ps1 -Root .` | exit 1 — 141 passed, 2 failed: `docs/investigation/861-capability-matrix.md` (38950B > 24576B) and `docs/workflow/worker-model-allocation.md` (27349B > 24576B) — pre-existing on main, unrelated to T1137 |
| Context budget lint | `pwsh -NoProfile -File tools/context-budget-lint.ps1 -Root .` | exit 0 — PASS (global AGENTS.md 1/1; docs 136/136; 0 duplicate decision ids) |

## Notes

- No code change made on this branch (gap is outside scope: the fix lives on PR #1156's branch).
- Advisory for triage: the two pre-existing docs-linter size failures above are unrelated to
  T1137/T1160 and already visible on `origin/main @ f000fe31`.
