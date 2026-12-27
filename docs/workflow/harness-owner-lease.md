# Harness Owner Lease (T500 / #645)

## Why
Two orchestrator sessions on the same `<project>\.harness` board can race `claim`/`start`/`verify`/`complete` and open conflicting PRs. The owner lease makes the board single-owner by default (fail closed).

## Lease file
- Path: `<project>\.harness/owner.json`
- Schema: `{ "sessionID": "<id>", "host": "<machine>", "pid": <int>, "acquiredAt": "<ISO8601>", "heartbeatAt": "<ISO8601>" }`
- Atomic write; corrupt/unreadable lease => fail closed.

## Commands
`pwsh -NoProfile -File orchestration/harness/harness.ps1 owner -Project <p> -Action <status|acquire|heartbeat|release|takeover> -SessionID <id> [-OwnerHost <host>] [-OwnerTtlMinutes 15] [-WorkerPid <pid>] [-Reason <why>]`

- `status` — show owner/liveness/TTL.
- `acquire` — acquire if none/stale; idempotent for same live session (refreshes heartbeat).
- `heartbeat` — refresh heartbeat for same live owner.
- `release` — release same owner (idempotent when none).
- `takeover` — stale/dead owner only; requires `-Reason` (destructive/bypass). Live different owner => refused.

## Preflight / stand-down (DECISION-REQUIRED)
1. `harness.ps1 owner -Project <p> -Action status`
2. If live owner is a different session/host: **stand down**. Do not dispatch, do not mutate the board. Escalate as DECISION-REQUIRED.
3. If stale/dead: takeover only with explicit `-Reason` and coordination.
4. If free/stale: `owner -Action acquire -SessionID <your-session> [-OwnerHost <host>] [-WorkerPid <orchestrator-pid>]` then heartbeat periodically.

## Enforcement
- **T569 (#748) default-on:** caller session identity resolves from `-SessionID`, falling back to `$env:OPENCODE_SESSION_ID`. On a board-mutating verb (`add|claim|start|impl-done|doc-fix|verify|verify-batch|complete|fail|reopen|reassign|block|unblock|pause|resume|retitle|link-issue`) the engine auto-acquires the lease when `owner.json` is absent/stale (atomic write + journalled `owner-acquire`, `source=auto`) and heartbeats the caller's live lease on every later mutation (silent, `acquiredAt` preserved).
- A LIVE different owner is refused with `OWNER-CONFLICT` naming the owning session/host before any state change. An unresolved identity (no `-SessionID` and no `OPENCODE_SESSION_ID`) fails closed with `OWNER-LEASE REQUIRED` and an actionable message.
- `claim` records `sessionID`/`host` on task record + journal; refuses in-flight tasks (`Assigned|InProgress|AwaitingVerification`) owned by a different live `sessionID`.

## Dispatch gate
`tools/dispatch-gate.ps1` returns verdict `OWNER-CONFLICT` (exit 2) when `.harness/owner.json` indicates a different live owner, and verdict `NO-OWNER` (exit 2, HOLD by design) when the lease is missing or stale/not live. `-SessionID` defaults to `$env:OPENCODE_SESSION_ID`. `tools/dispatch-gate-exempt.ps1` forwards to the gate and honours both OWNER-CONFLICT and NO-OWNER (owner check runs before the D-238 exempt short-circuit). Use `-OwnerStatePath` for hermetic tests.

## Orchestrator preflight (config/AGENTS.md hard rule)
Before any board mutation or dispatch: resolve your session identity (`OPENCODE_SESSION_ID` / `-SessionID`), check `owner -Action status`; if a different live session owns the board, **stand down** (DECISION-REQUIRED). With no/stale lease, acquire (or let the first mutation auto-acquire) and heartbeat; never bypass `OWNER-CONFLICT` or `NO-OWNER`.
