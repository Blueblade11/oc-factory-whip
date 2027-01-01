# Harness (module source)

The canonical harness implementation lives in `modules/factory-core/engine/` (this path contains the shimmed entrypoints).

## Owner lease (T500 / #645, default-on T569 / #748)

See `docs/workflow/harness-owner-lease.md` for the full preflight/stand-down workflow.

- Lease file: `.harness/owner.json` `{sessionID, host, pid, acquiredAt, heartbeatAt}`
- Command: `harness.ps1 owner -Project <p> -Action status|acquire|heartbeat|release|takeover -SessionID <id> [-OwnerHost <host>] [-OwnerTtlMinutes 3] [-WorkerPid <pid>] [-Reason <why>]`
- Default-on (T569): identity resolves from `-SessionID` or `$env:OPENCODE_SESSION_ID`; guarded board mutations (`add|claim|start|impl-done|doc-fix|verify|verify-batch|complete|fail|reopen|reassign|block|unblock|pause|resume|retitle|link-issue`, `sync|sync-from-github`, `merge-admission|restore|reap` — T1192/D4) auto-acquire the lease when absent/stale and heartbeat it on later guarded mutations. The lease is an idle TTL (T1208/#1208): it expires 3 minutes after the holder's last guarded write; journal/internal writes and read-only paths do not renew. A different live session is refused with `OWNER-CONFLICT` before any state change; an unresolvable identity fails closed with `OWNER-LEASE REQUIRED`. Stale/dead owners expire safely; takeover requires `-Reason`; a live lease is never force-handed off (D-248).
- `claim` records `sessionID`/`host` on the task and in the journal (backward-compatible with legacy records) and refuses in-flight tasks owned by a different live session.
- `tools/dispatch-gate.ps1` returns verdict `OWNER-CONFLICT` (exit 2) for a different live owner and `NO-OWNER` (exit 2, HOLD by design) when the lease is missing/stale; `-SessionID` defaults to `$env:OPENCODE_SESSION_ID`. `tools/dispatch-gate-exempt.ps1` honours both (never bypassed). Use `-OwnerStatePath` / `-SessionID` for hermetic checks.

## GitHub source-of-truth (T538 / #705)

GitHub Issues are the source of truth for claim/assignment and task status; local `.harness/tasks.json` is a mirror/cache.

- `claim` propagates to GitHub before local mutation (assignee + `harness:claimed`/`agent:*` labels + structured claim comment). Fail closed when GH is unavailable/fails or issue linkage is missing for an issue-backed task. Explicit offline bypass: `-LocalOnlyClaim` (warning, never default).
- `start|verify|complete|fail|reopen|block|reap` propagate status/labels/comments to GitHub (idempotent). `complete` closes the linked issue fail-soft AFTER the local mutation succeeds (evidence comment; any gh failure warns only - completion never blocked; skipped with a warning under `-LocalOnlyClaim`; already-closed is a no-op); `tools/issue-close-sweep.ps1` is the batch/backfill safety net for misses. `reap` clears claim labels/comment.
- `sync-from-github` reconciles local mirror from GH labels/comments (conflict-safe; never regresses local Verified/Completed on stale GH state; reports divergences).
- Auto-sync before `claim|next|list` when `-SyncFromGitHub` or `HARNESS_GH_AUTHORITATIVE=1`.
- See `docs/workflow/github-source-of-truth.md`.

## Bounded rendering & context tools (T511 / #667)

This shim forwards to `modules/factory-core/engine/harness.ps1` with the exact
invocation contract (help output and exit codes are identical), and adds bounded
default views for `report`:

- `report -Project <p> [-KeepCompleted 20] [-KeepMilestones 20]`: `TASKS.md` and
  `DELIVERABLES.md` keep active items + last N completed; `PROJECT_STATE.md`
  caps Completed milestones to last K with an omission count; every carrier
  carries `> Full history: harness.ps1 list/next/report`. T313 byte caps and
  verbatim archive rotation remain active underneath.
- `tools/context-compiler.ps1`, `tools/tool-output-artifact.ps1`,
  `tools/decisions-index-archive.ps1`, `tools/context-never-compress.json`,
  `tools/context-budget-lint.ps1`, `tools/context-budget-compact.ps1`:
  deterministic reduction tools documented in
  `docs/workflow/deterministic-context-reduction.md` and
  `docs/context-compiler-design.md`.
- Hermetic suite: `tools/phase1-context-reduction-tests.ps1` (PowerShell 7 / `pwsh`).
