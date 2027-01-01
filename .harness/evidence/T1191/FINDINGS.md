# T1191 - `gh run rerun` / `cancel-in-progress` safety on PR heads (findings + recommendation)

Date: 2026-12-31. Read-only investigation; no workflow, PR, branch-protection or
issue mutation. Evidence snapshot from the GitHub API (workflow `harness-ci`,
id 454149969).

## Sources

- `.github/workflows/ci.yml` lines 28-30:
  `group: ci-${{ github.workflow }}-${{ github.event.pull_request.number || github.run_id }}`
  and `cancel-in-progress: ${{ github.event_name == 'pull_request' }}`.
  All jobs: `changes`/`preflight`/`factory_modules_verify`/`selftest`
  10 min, `selftest_ps7`/`dispatch_ps7`/`targeted_tool_tests` 45 min. No
  `merge_group` trigger. `selftest` aggregator runs `if: always()`, `needs`
  the 6 jobs, and fails unless each is `success` or `skipped` (a cancelled
  dependency is a failure).
- Branch protection (`repos/Blueblade11/oc-factory-whip/branches/main/protection`):
  `required_status_checks.strict = true`, `checks = [{app_id:15368, context:"selftest"}]`,
  `enforce_admins = true`, `required_conversation_resolution = true`.
- 405 diagnosis: no `.harness/evidence/` file named for 405 exists in this
  worktree. The incident record is issue #625 / T456-PR #610: the merge PUT
  returned HTTP 405 `Required status check "selftest" is expected` because
  main advanced (#577 merged) and PR #610 went BEHIND under strict
  up-to-date protection; merge-proof regression Cases 17-18
  (`modules/factory-tools/tools/merge-proof-tests.ps1`) pin the shape.

## Evidence snapshot (last 500 `harness-ci` runs, 2026-12-26 11:51 -> 2026-12-31 13:54 UTC)

- 438 success / 48 failure / 14 cancelled; 432 `pull_request`, 68 `push`.
- `push` runs: 0 cancelled (group falls back to unique `run_id`; main never
  cancelled). All 14 cancelled runs are `pull_request`.
- 0 runs with `run_attempt > 1`: no `gh run rerun` was used in this window.
- 0 of the last 60 merged PRs intersect a cancelled run's `head_sha` (no
  passing `selftest` on a merged head was invalidated by a cancellation).
- Breakdown of the 14 cancelled runs:
  - 6 superseded by a later run for the same PR on a **newer** head SHA
    (normal push churn; e.g. #1157 `b137cc84` cancelled -> `faf94276`
    success; #1200 `7a7d7581` cancelled -> `aee72b83` success).
  - 1 integration-branch run (12/30, `pull_request`, no PR association).
  - 7 on the PR's **current** head SHA, with **no** later run in the PR
    group and no later commit on the PR (#1150 `d5c52829`, #1158 `637f4cda`,
    #1166 `17661ea3`, #1169 `6ceee992`, #1170 `7fe3154f`, #1171 `2ba47ccc`,
    #1184 `8eac1028`). All 7 cancelled `Self-tests (PowerShell 7)` at
    **10.1 min** after start despite `timeout-minutes: 45`, and the
    `if: always()` aggregator then emitted `selftest` = **failure** on the
    head (e.g. #1150 selftest failure 10:34:04Z; #1184 11:04:16Z). The API
    records no canceller; because no superseding run exists in the same
    concurrency group, these are external/manual cancellations (or a deleted
    run), not `cancel-in-progress`.

## Q1 - Did `cancel-in-progress: true` cause head-SHA churn?

**No.** `cancel-in-progress` never moves `refs/pull/<n>/head`; head churn
comes from pushes/force-pushes to the PR branch (and, in the 405 incident,
from main advancing under strict up-to-date protection). What concurrency
does is cancel the in-progress run in the PR-keyed group when a newer run
starts - which on a new push is the desired supersession (6 observed, all
leaving the newer head with its own run).

Residual risk, not yet observed (no reruns in the window): because the group
is keyed on PR number, not head SHA, a `gh run rerun` of an **older** run on
the same PR re-enters the same group and, with `cancel-in-progress: true`,
can cancel the in-progress run for the **current** head. And an already
cancelled current-head run leaves `selftest` = failure (aggregator runs
`if: always()` and rejects `cancelled`), blocking merge until a fresh run.

## Q2 - Should `gh run rerun` be forbidden on merged/stale heads?

**Yes - forbid deterministically.** A rerun is allowed only when ALL hold
(re-read immediately before the call; fail closed on any mismatch or API
error):

1. PR state is `OPEN` (not merged/closed) for `pull_request` runs; for
   `push` runs, `run.head_sha` is still the tip of the ref (`main`).
2. `run.head_sha == PR.headRefOid` (current head).
3. The run did not already conclude `success`, and no run for the same
   workflow+PR group is currently `queued`/`in_progress` (wait for settle
   first; rerun of a success is never needed).
4. Run attempt cap (e.g. `run_attempt < 2`).

Never rerun: merged/closed PR runs, stale-head runs (`head_sha` != current
PR head), cancelled old-head runs, or non-tip `push` runs. Rationale:
check-runs bind to a commit SHA, so an old-head rerun can never satisfy the
required `selftest` on the current head (strict protection); it can only
burn CI, and under the PR-keyed group it can cancel the current-head run.
Recovery for a cancelled current-head run is a rerun of the **current-head**
run (or a fresh push), never an older run.

Hardening recommendation (separate change, not applied here): add the head
SHA to the PR concurrency group
(`ci-${{ github.workflow }}-${{ github.event.pull_request.number }}-${{ github.event.pull_request.head.sha || github.run_id }}`)
so a rerun on a stale SHA cancels only same-SHA duplicates and can never
cancel the current head's in-progress run.

## Q3 - Deterministic merge-queue rule: wait for CI settle before updating base

Definitions (per candidate head `H` of PR `N`, base `B` = `main`, workflow
`W`, required check `selftest`):

- **Settled(H)** = (a) no run of `W` with `head_sha == H` is
  `queued`/`in_progress`/`waiting`/`pending`; and (b) the check-run named
  `selftest` on `H` (GitHub Actions app 15368) is `status=completed` and
  `conclusion=success`. Missing / `cancelled` / `failure` / `neutral` /
  `skipped` = NOT settled.
- **Base stable(B0)** = base tip re-read equals `B0`, `mergeable == MERGEABLE`,
  `mergeStateStatus == CLEAN`, and PR head still equals `H`.

Rule (fail closed; never merge on doubt):

1. Snapshot `B0` (base tip) and `H0` (PR head) at start. If PR is BEHIND or
   not CLEAN because base moved, do not merge: update the PR head onto `B0`
   -> new head `H1`, then go to 2.
2. After ANY head update (or fresh push), wait for **Settled(H1)** with a
   bound above the longest job timeout (45 min -> 60 min ceiling), polling
   no faster than ~30-60 s. Never issue a merge/update while any run for
   `H1` is in flight. Do not `gh run rerun` stale/merged heads (Q2).
3. On settle, re-check base stability: if base tip != `B0` (main advanced
   while CI ran), discard the settle result for merging, update base/head
   again and return to 2. Merge PUT only when `Settled(H)` AND
   `Base stable(B_ref)` hold in the same read; `B_ref` must be the exact
   base commit the head was validated against.
4. After the merge PUT, assert exit 0 and JSON `merged == true` with a
   non-empty `sha`; on HTTP 405/409 (`Required status check ... / Head branch
   was modified / Base branch was modified`) treat as NOT merged and restart
   from 1. Never stamp `event -Type merge`, `complete`, or issue-close on a
   failed/unconfirmed PUT (existing T494/#625 merge-proof rule).
5. Queue serialization: advance `main` for only one PR/batch at a time, and
   only after that candidate's required checks are settled; freeze/ignore
   stale settle results if `main` moves during CI.

## Secondary observations (advisory, for follow-up tasks)

- `selftest` aggregator maps a cancelled dependency to `failure` on the
  head; that is fail-closed (good) but means cancel-on-current-head blocks
  merge until re-run - never cancel a current-head run as cleanup.
- `merge-readiness.ps1` G6 only checks `statusCheckRollup.state` and WARNs
  (does not fail) when no checks exist; it does not bind a specific
  `selftest` check-run to `headRefOid` or assert `completed+success`. A
  deterministic settle guard should be added there/merge queue.
- There is no `on: merge_group` trigger in `ci.yml`; a native GitHub merge
  queue would need one, and its concurrency group must stay SHA/run-scoped
  (not PR-number-scoped).
