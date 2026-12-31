# T1161 - post-merge audit of `compact` verb port (T458/#586, PR #1170) - GAP

Base: origin/main @ f000fe31 (worktree-implementer-p9dhpe)
Verdict: **GAP - PR #1170 is NOT merged on origin/main.** The T458 `compact` port is
absent from main; the audit target (11 T458 assertions + `-KeepTemp` migration
compatibility + journal-only replay) cannot pass on main because the code is not there.
No code change made; audit note committed only.

## Gap evidence (all run from the worktree root, PowerShell 7)

| Check | Command | Outcome |
|---|---|---|
| T458 commit on main? | `git merge-base --is-ancestor 578c6ea HEAD` | exit 1 - NOT an ancestor |
| Legacy T458 commit on main? | `git merge-base --is-ancestor 7b04a68 HEAD` | exit 1 - NOT an ancestor |
| PR #1170 merge commit on main? | `git log --merges --oneline -400 \| Select-String '#1170'` | no match |
| Where the T458 work lives | `git branch -a --contains 578c6ea` | only `worktree-implementer-ia5nj0` (unmerged local branch) |
| `compact` verb in main engine | `Select-String modules/factory-core/engine/harness.ps1 'compact'` | 0 verb hits (only unrelated comments: digest/continuation/report) |
| `-KeepTemp` on main | repo-wide `Select-String -Pattern KeepTemp` | 0 matches |
| `-Keep` shape on main | `modules/factory-core/engine/harness.ps1:75` | still `[switch]$Keep  # migrate -Check: keep the temp db`; no `[int]$Keep` for compact |
| T458 assertions on main | `Select-String modules/factory-core/engine/harness-tests.ps1 'T458\|compact -Keep'` | 0 matches (11 expected after merge) |
| Runtime probe on main | `harness.ps1 compact -Project <tmp> -Keep 1` | exit 1 - `A positional parameter cannot be found that accepts argument '1'` (`-Keep` is the migrate switch) |

## What the unmerged branch contains (for the merge-time recheck)

Branch `worktree-implementer-ia5nj0` @ `578c6ea` ("T458(#586): port compact verb to
canonical factory-core engine"); `git diff --stat HEAD...worktree-implementer-ia5nj0`:
4 files, +174/-20 (engine README, harness-tests.ps1, harness.ps1, manifest.json).

- `[switch]$KeepTemp` (migrate/state-index temp-db keep) renamed from `-Keep`; `[int]$Keep = 20` now belongs to `compact`.
- `-Keep` outside `compact` throws a migration error ("-Keep is only valid for 'compact' ... migrate/state-index use -KeepTemp").
- `migrate -Check -KeepTemp` / `state-index ... -KeepTemp` call sites updated; help text at 8033-8034 updated.
- Branch has 11 `Assert-True 'T458a..k` assertions in `modules/factory-core/engine/harness-tests.ps1`, covering negative `-Keep`, stubbing, full-record archive, dependency resolution via stubbed `Completed` records, journal event, idempotent re-run, `-Keep 0` merge-by-id, and journal rebuild restoring FULL records.
- Remaining main callers of the old `-Keep` switch (will break by design on merge, all inside the two files the branch edits): `harness.ps1:7742` (`state-index` pass-through), `harness.ps1:7951-7952` (help text), `harness-tests.ps1:4890-4891` (`T-328c migrate -Check -Keep`). No `.md`/`.json` caller found.

## Baseline guards on main (all clean, so the gap is merge state only, not main health)

| Check | Command | Outcome |
|---|---|---|
| Manifest/root-module drift guard | `pwsh -NoProfile -File tools/root-module-drift-guard.ps1` | exit 0 - OK (0 errors) |
| Factory modules verify | `pwsh -NoProfile -File tools/factory-modules.ps1 verify` | exit 0 - PASS: 9 module(s) verified |
| Syntax guard (recursive) | `pwsh -NoProfile -File tools/syntax-guard.ps1 -Root . -Recurse` | exit 0 - OK (658 file(s) checked) |
| Engine tests | not run | target feature absent; recheck after PR #1170 merges |

## Required follow-up

1. Merge PR #1170 (T458/#586) into main.
2. Re-run this audit on the merged main: `modules/factory-core/engine/harness-tests.ps1`
   (expect 11 T458 assertions passing; T-328c migrated to `-KeepTemp`), drift guard,
   factory-modules verify, syntax-guard.
3. Confirm no out-of-repo caller still passes `migrate -Check -Keep` (now fails closed by design).
