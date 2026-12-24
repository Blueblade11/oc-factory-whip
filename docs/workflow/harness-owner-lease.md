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
- Mutating commands `add|claim|start|impl-done|verify|verify-batch|complete` refuse with `OWNER-CONFLICT` naming the owning session/host when a different live owner holds the lease.
- `claim` records `sessionID`/`host` on task record + journal; refuses in-flight tasks (`Assigned|InProgress|AwaitingVerification`) owned by a different live `sessionID`.
- No owner / stale owner does not block normal single-session use.

## Dispatch gate
`tools/dispatch-gate.ps1` returns verdict `OWNER-CONFLICT` (exit 2) when `.harness/owner.json` indicates a different live owner. `tools/dispatch-gate-exempt.ps1` forwards to the gate and therefore also honours OWNER-CONFLICT (owner check runs before the D-238 exempt short-circuit). Use `-OwnerStatePath` for hermetic tests and `-SessionID` for caller identity.
