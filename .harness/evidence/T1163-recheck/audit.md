# T1163 post-merge audit — GAP (PRs #1168 and #1200 not merged on main)

Base: origin/main @ f000fe31 (remote `main` verified at the same SHA)
Verdict: **GAP / BLOCKED** — neither PR #1168 nor PR #1200 is merged into `main`, so the T986 (#953) pre-push PII/secret scrub scanner, allowlist, hook, CI mirror and regression tests are absent from the shipped tree. The post-merge audit commands could not be run against `main`.

## PR state (read-only `gh pr view`, live)

| PR | State | mergedAt | mergeStateStatus | Head SHA | Head branch | Checks |
|---|---|---|---|---|---|---|
| #1168 | OPEN (not draft) | null | BEHIND | 82c7edc | worktree-implementer-fcyrpt | all 8 SUCCESS |
| #1200 | OPEN (not draft) | null | BEHIND | aee72b8 | worktree-implementer-0a2mx1 | all 8 SUCCESS |

No merge commit for #1168 or #1200 exists in `git log --all --merges --grep='1168\|1200'`; `git branch -a --contains 6a2437b` shows the T986 commits only on the two PR head branches (`worktree-implementer-0a2mx1`, `worktree-implementer-fcyrpt`), not on `origin/main`.

## Missing files on main (all present on PR heads, absent from HEAD f000fe31)

- `.githooks/pre-push`
- `docs/workflow/push-pii-scrub-scan.md`
- `modules/factory-tools/tools/push-pii-scrub-scan.ps1`
- `modules/factory-tools/tools/push-pii-scrub-scan-tests.ps1`
- `tools/push-pii-scrub-allowlist.json`
- `tools/push-pii-scrub-scan.ps1`
- `tools/push-pii-scrub-scan-tests.ps1`

`Test-Path` for `tools/push-pii-scrub-scan.ps1`, `modules/factory-tools/tools/push-pii-scrub-scan.ps1` and `tools/push-pii-scrub-allowlist.json` is false on HEAD; `git ls-tree -r --name-only HEAD | Select-String 'push-pii'` returns nothing.

## Branch split (merge order matters)

- #1200 (`aee72b8`) carries the extra commits `7a7d758` (regression tests for real allowlist emails + static detector UNC path) and `aee72b8` (historical noreply identity allowance); it does not carry `e9dc3c9`.
- #1168 (`82c7edc`) carries `e9dc3c9` (synthetic email fixture allowance in BOM guard tests); it does not carry `7a7d758` or `aee72b8`.
- Both PRs are `BEHIND` current `main`, so both need updating before merge. Only after both are merged can the post-merge audit target the combined allowlist (historical email + UNC allowances) and the regression tests.

## Commands not run (conditional path requires merged PRs)

- `tools/push-pii-scrub-scan-tests.ps1` — file absent on main.
- `tools/push-pii-scrub-scan.ps1 -RepoRoot . -Staged` — file absent on main.
- drift guard / `tools/factory-modules.ps1 verify` — deferred to the post-merge re-audit; nothing T986-related is shipped on main to certify.

## Required next step

Merge #1168 and #1200 (after rebasing/updating behind main; union allowlist entries from both branches) into `main`, then re-run this task T1163 audit against the merged `origin/main`: execute the scan test suite, the staged scan, the drift guard and factory-modules verify, and confirm real historical email/UNC allowances hold while unallowlisted real PII still fails closed.

No code change made; only this audit note is committed. No push/PR/comment performed.
