# Harness Owner Lease (T500 / #645)

## Why
Two orchestrator sessions on the same `<project>\.harness` board can race `claim`/`start`/`verify`/`complete` and open conflicting PRs. The owner lease makes the board single-owner by default (fail closed).

## Lease file
- Path: `<project>\.harness/owner.json`
- Schema: `{ "sessionID": "<id>", "host": "<machine>", "pid": <int>, "acquiredAt": "<ISO8601>", "heartbeatAt": "<ISO8601>" }`
- Atomic write; corrupt/unreadable lease => fail closed.

## Commands
`pwsh -NoProfile -File orchestration/harness/harness.ps1 owner -Project <p> -Action <status|acquire|heartbeat|release|takeover> -SessionID <id> [-OwnerHost <host>] [-OwnerTtlMinutes 3] [-WorkerPid <pid>] [-Reason <why>]`

The idle-TTL window defaults to 3 minutes (T1208/#1208); sub-1 values are clamped to 1 with a warning.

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
- **T569 (#748) default-on:** caller session identity resolves from `-SessionID`, falling back to `$env:OPENCODE_SESSION_ID`. On a board-mutating verb (`add|claim|start|impl-done|doc-fix|verify|verify-batch|complete|fail|reopen|reassign|block|unblock|pause|resume|retitle|link-issue`, plus `sync|sync-from-github` guarded at the dispatcher and `merge-admission|restore|reap` guarded in-function per T1192/D4) the engine auto-acquires the lease when `owner.json` is absent/stale (atomic write + journalled `owner-acquire`, `source=auto`) and heartbeats the caller's live lease on every later guarded mutation (silent, `acquiredAt` preserved).
- **Idle TTL (T1208/#1208):** the lease is a time slice, not a token — it expires 3 minutes after the holder's LAST harness write. Journal/internal writes (`event`, `receipt`, `checkpoint`, `report`) and read-only paths (`list`, `next`, `claims-check`, `auto-dispatch`) deliberately do NOT renew; only guarded board-state mutations do. After idle expiry the next mutation auto-acquires — no explicit release/handoff needed. A LIVE lease is never force-handed off (D-248).
- A LIVE different owner is refused with `OWNER-CONFLICT` naming the owning session/host before any state change. An unresolved identity (no `-SessionID` and no `OPENCODE_SESSION_ID`) fails closed with `OWNER-LEASE REQUIRED` and an actionable message.
- `claim` records `sessionID`/`host` on task record + journal; refuses in-flight tasks (`Assigned|InProgress|AwaitingVerification`) owned by a different live `sessionID`.

## Dispatch gate
`tools/dispatch-gate.ps1` returns verdict `OWNER-CONFLICT` (exit 2) when `.harness/owner.json` indicates a different live owner, and verdict `NO-OWNER` (exit 2, HOLD by design) when the lease is missing or stale/not live. `-SessionID` defaults to `$env:OPENCODE_SESSION_ID`. `tools/dispatch-gate-exempt.ps1` forwards to the gate and honours both OWNER-CONFLICT and NO-OWNER (owner check runs before the D-238 exempt short-circuit). Use `-OwnerStatePath` for hermetic tests.

## Zero-token idle on OWNER-CONFLICT (T1028 / #991, owner directive 2026-12-30)

While another session holds the board lease, the waiting session goes **zero-token idle**: no in-turn re-polling of the lease or dispatch gate, no dispatches, no turns. The wake-up signals are the lease holder's explicit release announcement OR the lease's idle expiry: an idle holder's lease auto-expires after the TTL window and the next mutation auto-acquires, so no release announcement is required. A LIVE lease is never force-handed off and never re-acquired before idle expiry (D-248).

- **Stand down, do not re-poll in-turn.** On `OWNER-CONFLICT` (gate verdict, exit 2) or a board mutation refused by the engine, the session spends nothing until wake-up (release announcement or idle expiry). The 2026-12-30 incident (peer `ses_d52d...` held the lease; the other session kept running in-turn lease/gate checks and asked for lease windows) is the anti-pattern.
- **Waiting is mechanical, never in-session.** Use `tools/dispatch-gate-watch.ps1 -Once` (exit 0=GO / 2=HOLD) or a `type: shell` automation / the dispatch-gate monitor; the LLM session stays idle (zero tokens) while waiting.
- **Never re-acquire a lease the holder has not released while it is live** (D-248: never take over a live lease). `owner -Action takeover` is only for a stale/dead owner, requires `-Reason`, and explicit coordination.
- **Wake-up:** on the holder's explicit release announcement OR idle expiry, check `owner -Action status` once, then `owner -Action acquire` (or let the first mutation auto-acquire) if the lease is free; resume the loop.
- The gate's `OWNER-CONFLICT` message carries this rule (stand down - zero-token idle, idle-TTL auto-expiry, D-248), and `tools/agents-invariant-lint.ps1` check I8 pins it in `config/AGENTS.md` invariant 8.

## Orchestrator preflight (config/AGENTS.md hard rule)
Before any board mutation or dispatch: resolve your session identity (`OPENCODE_SESSION_ID` / `-SessionID`), check `owner -Action status`; if a different live session owns the board, **stand down** (DECISION-REQUIRED) and go zero-token idle until wake-up (release announcement or idle expiry — see above). With no/stale lease, acquire (or let the first mutation auto-acquire) and heartbeat; never bypass `OWNER-CONFLICT` or `NO-OWNER`.
