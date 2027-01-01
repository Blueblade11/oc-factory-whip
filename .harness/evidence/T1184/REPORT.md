# T1184 - deterministic open-PR triage queue

- **Task:** T1184 - triage of all open PRs in `Blueblade11/oc-factory-whip`
  into an actionable queue (exact-head `selftest` verdict, `mergeStateStatus`,
  conflict status, single next action).
- **Base:** `origin/main` @ `d6bbd2db` (isolated worktree `implementer-mlan5g`).
- **Date:** 2026-12-31.
- **Snapshot:** captured `2026-12-31T14:17:48Z`; `main` @ `20a28d3d`
  (`20a28d3d78e25eecc7d60d234a7cef4893069686`); 38 open PRs.
- **Mutation:** none. Read-only `gh pr list`, `gh api .../commits/<head>/check-runs`,
  `gh api .../git/ref/heads/main`, `gh api .../branches/main/protection`.

## Files

| File | Purpose |
|---|---|
| `queue.md` | **The triage table** (summary + per-PR queue, sorted by PR number) |
| `queue.json` | Same rows machine-readable (head SHA, verdict, state, action, detail) |
| `triage.ps1` | Deterministic offline generator: snapshot JSON -> `queue.md` + `queue.json` |
| `refresh.ps1` | Read-only re-capture of the snapshot, then runs `triage.ps1` |
| `pr-list-raw.json` | Raw `gh pr list --json` snapshot (38 PRs) |
| `check-runs/<pr>-<head8>.json` | Per-PR exact-head check-run snapshot (name, head_sha, status, conclusion, started_at, completed_at, html_url) |
| `snapshot-meta.json` | `captured_at`, `main_sha`, branch-protection facts |

## Method

- `selftest` verdict is read from the check run named `selftest` whose `head_sha`
  equals the PR `headRefOid` in the exact-head `check-runs` payload (not copied
  from the rollup). Final consistency check: all 38 rollup verdicts agree with
  the exact-head API snapshot.
- Branch protection on `main` at capture: required status check `selftest`,
  `strict = true` (branches must be up to date before merging).
- Conflict status: conflict = `mergeable == CONFLICTING` or
  `mergeStateStatus == DIRTY`; otherwise `no` (`MERGEABLE`) / `unknown`.
- Decision table (first match wins, single action):
  1. conflict -> `resolve conflict`
  2. selftest missing or not `completed` -> `wait CI`
  3. selftest conclusion != `success` -> `fix red suite`
  4. selftest success + `CLEAN` -> `merge`
  5. selftest success + `BEHIND` -> `update branch -> wait CI`
  6. selftest success + `BLOCKED` (pending checks / nothing pending) -> `wait CI` / owner review

## Result (snapshot `2026-12-31T14:15:12Z`, 38 open PRs)

| Next action | PRs |
|---|---|
| `merge` | 0 |
| `update branch -> wait CI` | 28 |
| `fix red suite` | 10 |
| `wait CI` | 0 |
| `resolve conflict` | 0 |

- **Conflicts:** 0 of 38 (`mergeable = MERGEABLE` for all 38).
- **mergeStateStatus:** `BEHIND` for all 38.
- **Why no `merge` rows:** `main` is at `20a28d3d` and every open PR head is
  behind it. With strict required checks (`selftest` on up-to-date branch) the
  merge API cannot accept any of these as-is: even the 28 green PRs need the
  branch brought up to date (then CI re-runs on the new head). `update branch ->
  wait CI` is the BEHIND variant of the CI path, reported as distinct from a
  direct `merge` because merging BEHIND heads is blocked by branch protection.
- **10 red PRs (selftest failure at head):**
  - 7x Self-tests (PowerShell 7) cancelled at ~605s (10-minute job timeout):
    #1150, #1158, #1166, #1169, #1170, #1171, #1184.
  - #1178: Dispatch suites + Targeted tool suites failed.
  - #1181, #1183: Targeted tool suites failed.
  Durations are in the queue detail column (`@Ns`, from check-run
  `started_at`/`completed_at`).

## Notes / limitations

- The queue is a point-in-time snapshot: PRs merge and `main` moves while the
  capture runs (observed during this triage: #1210 left the open list, #1218 and
  #1219 appeared, and a `main` advance put previously `CLEAN` heads `BEHIND`).
  Re-run `refresh.ps1` for a fresh snapshot; verdicts are valid for the exact
  head SHAs recorded in the table.
- `update branch` assumes the PR branch may be updated from `main`; if a
  branch update produces conflicts, the next triage pass flips that row to
  `resolve conflict`.
- The queue is read-only input for the orchestrator; this task mutated no PRs,
  branches, comments or checks.
