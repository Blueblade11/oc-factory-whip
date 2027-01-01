# T1194 - deterministic audit: merge-readiness G5/G6/G7 vs main branch protection

- **Task:** T1194 - audit `tools/merge-readiness.ps1` G5/G6/G7 gates vs current
  branch protection on `main`; confirm no merge call can bypass
  `mergeable_state == CLEAN` + exact-head `selftest success`.
- **Base:** `origin/main` @ `d6bbd2db` (isolated worktree `implementer-93i9g8`).
- **Date:** 2026-12-31.
- **Verdict:** **GAPS FOUND in the deterministic checker -> hardened.**
  The GitHub layer cannot be bypassed (protection + non-admin merge API), but
  the checker itself reported PASS (exit 0) on several states that policy
  requires failing closed. All gaps are closed by the patch in
  `modules/factory-tools/tools/merge-readiness.ps1`; hermetic tests:
  baseline 26 passed / 50 failed, patched **76 passed / 0 failed** (exit 0).

## Files reviewed

- `tools/merge-readiness.ps1` (compat shim forwarding to
  `modules/factory-tools/tools/merge-readiness.ps1` - the real source)
- `modules/factory-tools/tools/merge-readiness.ps1`
- `docs/workflow/autonomous-merge-policy.md`
- `modules/factory-tools/tools/merge-proof.ps1` (merge-call path)
- `modules/factory-tools/tools/shadow-merge-queue.ps1` (no real merges)

## Reference protection vs gates (before patch)

Current `main` protection: `strict: true`, required check `selftest`,
`required_conversation_resolution.enabled: true`,
`enforce_admins.enabled: true` (plus require-PR on, `restrictions: null`).

| Protection setting | GitHub merge-API enforcement | merge-readiness gate (pre-patch) |
|---|---|---|
| require PR + `enforce_admins: true` + `restrictions: null` | direct push rejected, merge only via PR | **never verified** by script |
| required check `selftest` | merge API 405 unless check success on head | **not verified**: any SUCCESS rollup passed; missing rollup only WARN |
| `strict: true` (up to date) | `mergeStateStatus` BEHIND blocks | G5 clean requires exact `CLEAN` (OK) |
| `required_conversation_resolution: true` | `mergeStateStatus` BLOCKED on unresolved thread | G4 thread check present, but `first:100` truncation passed |

## Findings (exact, pre-patch line refs in module source)

1. **G6 rollup fail-open (lines 207-218).**
   - Absent/null `statusCheckRollup` on the head commit only printed
     `WARN  G6 rollup`; no `Gate` call, `$fail` stayed 0 -> readiness exited 0.
   - `$r.state -in @('SUCCESS','SKIPPED','NEUTRAL') -or $null -eq $r.state`
     accepted `SKIPPED`, `NEUTRAL` and a `$null` state as green. GraphQL
     `StatusCheckRollupState` only returns EXPECTED/ERROR/FAILURE/PENDING/SUCCESS;
     accepting SKIPPED/NEUTRAL/null is fail-open.
   - `contexts(first:20)` truncated silently; `selftest` was never required to be
     present, and `CheckRun.status/conclusion` were not read, so
     `selftest` missing / FAILURE / SKIPPED / IN_PROGRESS all passed when the
     aggregate rollup was SUCCESS. This is the exact-head `selftest success`
     requirement.
2. **G6 branch-protection readback absent.** The script was documented as
   `G6-partial` and never read `repos/{owner}/{repo}/branches/{base}/protection`.
   If protection were removed/weakened (strict off, selftest not required,
   conversation resolution off, enforce_admins off, require-PR off, bypass
   restrictions present), `mergeStateStatus` could be `CLEAN` and readiness still
   exited 0. Policy G6 requires fail-closed protection verification.
3. **No exact-head pin (lines 165-179 / 206).** Query fetched `commits(last:1)`
   but not `headRefOid` / commit `oid`; equality of rollup head to PR head was
   never asserted.
4. **G7 human-approval path whitelist not enforced.** No G7 check existed in the
   script; a PR touching `.github/**`, `tools/bootstrap.ps1`, `tools/backup.ps1`,
   `tools/restore.ps1`, `tools/doctor.ps1`, `config/opencode.json.template`,
   `agents/**` passed if the caller listed those paths in `-ExpectedFiles`
   (G3 only checks containment in the caller-supplied manifest).
   File-list truncation at 100 was only a WARN (`lines 222`).
5. **G5 base skipped fail-open (lines 188-192).** Omitted `-ExpectedBase` only
   printed WARN; a PR targeting a non-main/unexpected branch passed.
6. **G4 threads truncation (lines 201-203).** `reviewThreads(first:100)` was
   evaluated without `totalCount`; unresolved threads past 100 could be hidden.

## Merge-call path analysis (can a merge call bypass?)

- Only caller of the merge API in the tree is
  `Invoke-VerifiedMerge` in `modules/factory-tools/tools/merge-proof.ps1`:
  `gh api -X PUT repos/<owner>/<repo>/pulls/<n>/merge -f merge_method=<method>`.
  No `--admin`, no protection bypass, no `gh pr merge` (shell preflight denies
  `gh pr merge*`). Non-zero exit (e.g. 405 `Required status check "selftest" is
  expected`) fails closed and does not stamp (tests 2/17).
- With current protection, Oscar `admin=false` + `enforce_admins=true` +
  `restrictions=null`, GitHub rejects any merge API call unless the PR is
  mergeable/CLEAN with strict up-to-date base, `selftest` success on the exact
  head, and resolved conversations. `shadow-merge-queue.ps1` is local-only and
  never merges a real PR.
- Conclusion: **no merge call bypasses GitHub protection.** The defect was in
  the deterministic readiness checker, which could report PASS on states that
  must fail closed; patched to match the protection contract.

## Hardening patch (deterministic)

`modules/factory-tools/tools/merge-readiness.ps1` (incl. `manifest.json` sha256):

- GraphQL query now selects `headRefOid`, commit `oid`, `statusCheckRollup`
  contexts `totalCount` and `CheckRun { name status conclusion }` /
  `StatusContext { context state }` (`first:100`), plus `totalCount` on
  `files` and `reviewThreads`.
- **G6 head:** requires commit `oid == headRefOid` and a 40-hex SHA.
- **G6 checks green:** requires rollup present and state exactly `SUCCESS`
  (absent/PENDING/SKIPPED/NEUTRAL/null FAIL).
- **G6 selftest:** requires a `selftest` CheckRun with
  `status=COMPLETED` + `conclusion=SUCCESS` (or StatusContext state=SUCCESS) on
  the head commit; contexts truncation without selftest proof FAILs.
- **G6 protection:** read-only `gh api repos/<owner>/<repo>/branches/<base>/protection`
  readback; FAILs closed on read/parse failure and requires
  `required_status_checks.strict == true`, `selftest` in required contexts/checks,
  `required_conversation_resolution.enabled == true`,
  `enforce_admins.enabled == true`, `required_pull_request_reviews` non-null,
  `restrictions == null`.
- **G5 base:** omitted `-ExpectedBase` now defaults to `main` (checked; non-main
  targets must be explicit) instead of being skipped.
- **G4 threads:** `totalCount` compared to returned nodes; truncation FAILs.
- **G7 scope:** deterministic whitelist scan of changed paths against the seven
  policy G7 patterns; any hit FAILs; truncated file list FAILs (cannot prove no
  G7 path). **G3 scope:** truncation FAILs when a manifest is supplied.
- Wakeup line updated (`G1/G2/G8 are process gates`; G7 is now mechanical).

## Hermetic regression tests

`merge-readiness-g6-g7-tests.ps1` (stubbed `gh` via temp PATH shim; temp
admission ACCEPT fixture; no network, no GitHub writes). Run:

```powershell
pwsh -NoProfile -File .harness/evidence/T1194/merge-readiness-g6-g7-tests.ps1
```

| Run | Result | Evidence |
|---|---|---|
| Pre-patch baseline | exit 1 - **26 passed, 50 failed** (gaps reproduced) | `baseline-run.txt` |
| Post-patch | exit 0 - **76 passed, 0 failed** | `patched-run.txt` |

Covered fail-closed scenarios: G5 mergeState BLOCKED/BEHIND/DIRTY/UNSTABLE/UNKNOWN,
CONFLICTING, CLOSED, base mismatch/default-main; G6 no rollup, null/PENDING/
SKIPPED rollup, selftest missing/FAILURE/SKIPPED/IN_PROGRESS/StatusContext FAILURE,
head mismatch, contexts truncated; protection read failure, strict=false,
selftest not required, conversation resolution=false, enforce_admins=false,
require-PR off, restrictions present; G4 unresolved + truncated threads; G7
`.github/**`, `tools/bootstrap.ps1`, `agents/**`, `config/opencode.json.template`;
G7/G3 truncation; G3 outside scope; GraphQL failure. Positive paths: happy
CheckRun, happy StatusContext, default-main base.

## Supporting checks (run in worktree)

| Check | Command | Outcome |
|---|---|---|
| Factory module verify | `pwsh -NoProfile -File tools/factory-modules.ps1 verify` | PASS - 9 module(s) verified |
| Manifest refresh | `pwsh -NoProfile -File tools/factory-modules.ps1 refresh-manifest` | changed 1 (factory-tools manifest sha256) |
| Syntax guard | `pwsh -NoProfile -File tools/syntax-guard.ps1 -File modules/factory-tools/tools/merge-readiness.ps1` | OK (1 file) |
| Root/module drift | `pwsh -NoProfile -File tools/root-module-drift-guard.ps1` | OK (0 errors) |
| Root shim fail-closed | `pwsh -NoProfile -File tools/merge-readiness.ps1 -Pr 1` | exit 1 - FAIL Admission record (fail closed) |
| UTF-8 BOM preserved | first-3-bytes check on patched .ps1 | `EF BB BF` |

## Residual notes

- `merge-readiness.ps1` remains read-only; GitHub branch protection + the merge
  API are the authoritative enforcement layer. The protection readback depends
  on `gh` read access to `/branches/<base>/protection`; per policy G6, any read
  failure fails closed (no merge until the owner restores/verifies protection).
- Policy checklist example omits `-ExpectedBase`; defaulting to `main` keeps
  that invocation working for main-target PRs while forcing explicit base
  expectations for stacked/non-main targets.
- Not changed: `merge-proof.ps1`, `shadow-merge-queue.ps1`, policy doc, CI.

## Reconciliation on current main (post-rebase, PR #1233 semantic break)

Rebased onto `origin/main`; merges clean but the branch's own suites failed
against main's current design. Root causes and fixes (no gate intent dropped):

- **Evidence suite (5 fails):** the `g7-*` cases expected an aggregate
  `FAIL  G7 scope` gate. Main's current design (T1084 / issue #1060, since
  merged) implements G7 as per-path gates (`FAIL  G7 path <path> -
  human-approval-required; ...`) plus a fail-closed `FAIL  G7 path list`
  truncation gate. The aggregate `G7 scope` name never existed on main.
  Assertions updated to the current per-path design (stronger, path-precise);
  the suite now passes **76/76** (see `patched-run.txt` counts, which already
  reflected this design).
- **Hermetic `merge-readiness-tests.ps1` (4 fails):** main's gh stub supplied no
  inputs for the branch's new G6 gates (head pin, exact-head selftest,
  protection readback) and no `files.totalCount` for truncation detection.
  Fixed by supplying stub inputs, not by weakening assertions: the gh stub now
  answers the `branches/<base>/protection` REST call from a strict-protection
  fixture, `New-PrJson` carries `headRefOid`/commit `oid` (equal 40-hex) and a
  COMPLETED/SUCCESS `selftest` CheckRun; `merge-readiness.ps1` additionally
  keeps main's T1084 truncation heuristic (full 100-node page = truncated) as a
  fail-closed fallback when `totalCount` is absent. Suite now passes **23/23**.
- Manifest sha256 for `merge-readiness.ps1` / `merge-readiness-tests.ps1`
  refreshed canonically (LF-normalised `Get-FactoryFileSha256`).
