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
- `complete` -> `Completed` label/comment **only** (NEVER auto-closes the GitHub issue; closure remains with orchestrator strict merge proof)
- `fail` -> `Failed`
- `reopen` -> `Ready` (or `Blocked` on escalation)
- `block` -> `Blocked`
- `reap` -> clears claim labels (`harness:claimed`, `agent:*`) + updates claim marker comment + sets `harness:ready`

Propagation is idempotent (label add/remove checks; structured comment markers `<!-- harness-claim:Txxx -->` / `<!-- harness-status:Txxx -->` avoid spam by skipping identical bodies).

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
