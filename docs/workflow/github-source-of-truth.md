# GitHub Source-of-Truth for Harness Claims/Status (T538 / #705)

## Authority model

- **GitHub Issues are the source of truth** for claim/assignment and task status.
- **Local `.harness/tasks.json` is a mirror/cache** reconciled from GitHub.
- Local journal/state remain the durable local audit trail, but claim/status authority is GitHub-first.

## Claim propagation (`harness.ps1 claim`)

When a task is issue-backed (has a linked GitHub issue number / tracker-backed issue linkage):

1. Harness resolves issue number (`task.issue` or `Issue: ...#N` in description) and repo (`task.issueRepo`, tracker config in `.harness/PROJECT.md`, or explicit `-IssueRepo`).
2. **Before any local mutation** (and before budget-slot acquisition), harness propagates the claim to GitHub:
   - ensures labels exist (`harness:claimed`, `agent:<sanitized-agent>`)
   - adds assignee to the repo owner (`Blueblade11`) when the issue is unassigned (real GitHub login)
   - adds `harness:claimed` + `agent:<sanitized-agent>` labels (idempotent)
   - posts/updates a structured claim comment marker `<!-- harness-claim:Txxx -->` recording task ID, agent, timestamp, expected state, sessionID
3. Only after GH propagation succeeds does harness mutate local state (`Assigned`, journal, state write).

### Fail-closed policy

If the task is issue-backed and `gh` is unavailable, fails, or the issue linkage/repo cannot be resolved, the claim **fails closed**:
- no local claim mutation
- no claim journal entry
- no budget slot acquisition
- clear error telling the operator to fix linkage/credentials

### Explicit offline bypass

`-LocalOnlyClaim` is an explicit maintenance/offline opt-out. It logs a warning and skips GH propagation. It is **never the default**.

## Status propagation

For issue-backed tasks (unless `-LocalOnlyClaim`), harness propagates status before local mutation for:
- `start` -> `InProgress` (`harness:in-progress`)
- `verify` (stage verdicts) -> `AwaitingVerification` / `Verified` / `Failed`
- `complete` -> `Completed` label/comment, then closes the linked issue fail-soft (see "Issue close on completion" below)
- `fail` -> `Failed`
- `reopen` -> `Ready` (or `Blocked` on escalation)
- `block` -> `Blocked`
- `reap` -> clears claim labels (`harness:claimed`, `agent:*`) + updates claim marker comment + sets `harness:ready`

Propagation is idempotent (label add/remove checks; structured comment markers `<!-- harness-claim:Txxx -->` / `<!-- harness-status:Txxx -->` avoid spam by skipping identical bodies).

## Completion requires merge proof (T925 / #847)

`harness.ps1 complete` refuses to mark an issue-backed task `Completed` unless at
least one of the following holds:

- an `ACCEPT` admission record exists under `.harness/evidence/admission/<task>-<ref>/record.json`
  (written by `harness.ps1 merge-admission`; a `REJECT` record never counts), or
- a `merge` (`event -Type merge`) or `merge-admission` ACCEPT journal event exists for the task, or
- an explicit no-PR escape reason is supplied via `-NoPrReason` (aliases:
  `-NoMergeProofReason`, `-NoPr`, `-NoMergeProof`, `-NoPREscape`, `-NoPrEscapeReason`)
  for doc/audit tasks that have no PR.

Refusals and accepted escapes are journalled as `merge-proof-gate` events. An
accepted escape is persisted as `noPrReason` on the task record (restored on
journal rebuild) so the completion carries explicit no-PR provenance.

This prevents "Completed with open PR" drift (drift class #586/#858): `Completed`
no longer implies "on main". Tasks without a linked issue/PR are unaffected.

## Issue close on completion (T1193 / #1349)

After a successful `complete` of an issue-backed task, harness closes the linked
GitHub issue fail-soft: a close comment citing task id/status/verification
evidence is posted, then `gh issue close --reason completed`. The close runs
AFTER the local mutation, so any gh failure (missing gh, auth, API error) only
warns - local completion stands and is never blocked. `-LocalOnlyClaim` skips
the close with a warning; already-closed issues are a no-op, not an error.

`tools/issue-close-sweep.ps1` is the batch/backfill safety net: it closes open
tracker issues whose EVERY linked board task is Completed/Verified (`-DryRun`,
`-Json`; paced + rate-limit retried; idempotent; exit 0 clean / 1 unexpected
problem). Issue listing is capped at 1000 open issues per run (`gh issue list
--limit 1000`); with a larger backlog the sweep warns and the remainder is
picked up by subsequent runs - rerun until clean.

## Stale open-PR watchdog (T925 / #847)

`tools/stale-open-pr-watchdog.ps1` is a read-only, 0-token daily audit:

- Completed board tasks that still have an open PR (title/branch task-id match
  or linked issue number in the PR title/body)
- Open PRs older than `-Days` days (default 7)
- Open PRs whose `mergeStateStatus` is `BEHIND` or `DIRTY`

```
pwsh -NoProfile -File tools/stale-open-pr-watchdog.ps1                 # human report
pwsh -NoProfile -File tools/stale-open-pr-watchdog.ps1 -Days 14 -Json  # JSON for automation
```

It never mutates the board or GitHub; if `gh` is unavailable or fails, the PR
sections are skipped with a warning and the script still exits 0. Cron entry:
`config/cron-registry.json` (`stale-open-pr-watchdog`, `0 7 * * *`, pending
orchestrator registration). Tests: `tools/stale-open-pr-watchdog-tests.ps1`.

## Reconciliation (`sync-from-github`)

`harness.ps1 sync-from-github -Project <path> [-GhExe <gh>]`

- Reads GitHub issue state/labels/assignees/comments for mapped tasks.
- Refreshes local mirror fields (status, assigned agent) conservatively.
- **Conflict-safe**: never overwrites a locally `Verified`/`Completed` task with a stale GH label; reports divergences explicitly.
- Never auto-completes local work from a closed GH issue (merge proof owns completion).
- Journals mirror updates as `sync-from-github` events.

## Automatic reconciliation

When `-SyncFromGitHub` or `HARNESS_GH_AUTHORITATIVE=1` is set, harness runs `sync-from-github` automatically at the start of `claim`, `next`, and `list`.

## Operating loop (GitHub-first)

1. Read GitHub (or run `harness.ps1 sync-from-github`) before dispatch.
2. Claim via `harness.ps1 claim ...` (propagates to GitHub; fail closed).
3. Use normal harness transitions; they propagate status to GitHub.
4. Treat local `.harness/tasks.json` as a mirror/cache; reconcile on divergence.

## Migration notes

- Ensure `.harness/PROJECT.md` has `## Issue Tracker` repo configured.
- Ensure every issue-backed task has a linked issue (`harness.ps1 sync -SyncIssues` / `link-issue`).
- Use `-LocalOnlyClaim` only for explicit offline maintenance; rerun reconciliation after connectivity returns.
- Tests use the `-GhExe` mock seam; no live `gh` writes in tests.
