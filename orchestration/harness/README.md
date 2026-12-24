# Harness (module source)

The canonical harness implementation lives in `modules/factory-core/engine/` (this path contains the shimmed entrypoints).

## Owner lease (T500 / #645)

See `docs/workflow/harness-owner-lease.md` for the full preflight/stand-down workflow.

- Lease file: `.harness/owner.json` `{sessionID, host, pid, acquiredAt, heartbeatAt}`
- Command: `harness.ps1 owner -Project <p> -Action status|acquire|heartbeat|release|takeover -SessionID <id> [-OwnerHost <host>] [-OwnerTtlMinutes 15] [-WorkerPid <pid>] [-Reason <why>]`
- Mutating commands (`add|claim|start|impl-done|verify|verify-batch|complete`) refuse with `OWNER-CONFLICT` when a different live session owns the board (fail closed). Stale/dead owners expire safely; takeover requires `-Reason`.
- `claim` records `sessionID`/`host` on the task and in the journal (backward-compatible with legacy records) and refuses in-flight tasks owned by a different live session.
- `tools/dispatch-gate.ps1` returns verdict `OWNER-CONFLICT` (exit 2) for a different live owner; `tools/dispatch-gate-exempt.ps1` honours it (never bypassed). Use `-OwnerStatePath` / `-SessionID` for hermetic checks.
