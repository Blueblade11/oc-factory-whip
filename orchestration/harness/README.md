# Harness (module source)

The canonical harness implementation lives in `modules/factory-core/engine/` (this path contains the shimmed entrypoints).

## Owner lease (T500 / #645)

See `docs/workflow/harness-owner-lease.md` for the full preflight/stand-down workflow.

- Lease file: `.harness/owner.json` `{sessionID, host, pid, acquiredAt, heartbeatAt}`
- Command: `harness.ps1 owner -Project <p> -Action status|acquire|heartbeat|release|takeover -SessionID <id> [-OwnerHost <host>] [-OwnerTtlMinutes 15] [-WorkerPid <pid>] [-Reason <why>]`
- Mutating commands (`add|claim|start|impl-done|verify|verify-batch|complete`) refuse with `OWNER-CONFLICT` when a different live session owns the board (fail closed). Stale/dead owners expire safely; takeover requires `-Reason`.
- `claim` records `sessionID`/`host` on the task and in the journal (backward-compatible with legacy records) and refuses in-flight tasks owned by a different live session.
- `tools/dispatch-gate.ps1` returns verdict `OWNER-CONFLICT` (exit 2) for a different live owner; `tools/dispatch-gate-exempt.ps1` honours it (never bypassed). Use `-OwnerStatePath` / `-SessionID` for hermetic checks.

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
