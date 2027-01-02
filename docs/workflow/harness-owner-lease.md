# Harness Owner Presence (T500 / #645, T1376 / #1376)

## Why
Two orchestrator sessions on the same `<project>\.harness` board must not race the same task or file. The original single-owner lease serialised the whole board; T1376/#1376 relaxes that to **task-scoped concurrency**: sessions work concurrently on non-conflicting tasks, and conflicts are enforced per task and per board-global verb. `owner.json` is now a multi-session **presence registry** (who is live), not a whole-board exclusion gate.

## Presence file
- Path: `<project>\.harness/owner.json`
- Schema (v2): `{ "version": 2, "sessionID": "<mirror>", "host": "<h>", "pid": <int>, "acquiredAt": "<ISO8601>", "heartbeatAt": "<ISO8601>", "sessions": { "<sid>": { "sessionID": "<sid>", "host": "<h>", "pid": <int>, "acquiredAt": "<ISO8601>", "heartbeatAt": "<ISO8601>" } } }`
- The top-level fields mirror the most-recently-heartbeated session so single-owner readers keep working.
- **Legacy single-owner schema** (`{ "sessionID", "host", "pid", "acquiredAt", "heartbeatAt" }`, no `sessions` map) stays readable and is normalized to a one-entry map.
- Atomic write; corrupt/unreadable presence file is treated as no live presence (fail closed per task conflict check).
- Presence entries are **liveness only**: each entry expires `OwnerTtlMinutes` (default 3) after that session's last guarded write (T1208/#1208). Idle/dead entries are pruned on the next registration. A live entry is never removed or stolen (D-248).

## Concurrency model (what is exclusive and what is not)
- **Task-scoped verbs are NOT whole-board exclusive:** `claim, start, impl-done, doc-fix, verify, verify-batch, complete, fail, reopen, reassign, block, unblock, pause, resume, retitle, link-issue` register/heartbeat the caller's presence entry and run under the short engine state lock. Real conflicts stay refused:
  - in-flight task ownership: claiming a task `Assigned|InProgress|AwaitingVerification` under a different live `sessionID` throws (`Stand down or coordinate takeover`);
  - file overlap: `Test-PathOverlap` against in-flight tasks (`Assigned|InProgress`) refuses overlapping file claims.
- **Board-global verbs are mutually exclusive** via a short cooperative cross-session lock (`<project>\.harness/board-global.lock`, held open `FileShare.None`): `merge-admission`, `merge-readiness`, `sync-from-github`. A second session while a live holder runs fails closed `BOARD-GLOBAL-BUSY`; a crashed holder's OS handle is released automatically. `add`/`reap` need no whole-board lease (atomic under `state.lock`).
- **Session identity** is still mandatory for why a per-session entry can be recorded: resolved from `-SessionID` then `$env:OPENCODE_SESSION_ID`; missing identity fails closed `OWNER-LEASE REQUIRED` with an actionable message.

## Commands
`pwsh -NoProfile -File orchestration/harness/harness.ps1 owner -Project <p> -Action <status|acquire|heartbeat|release|takeover> -SessionID <id> [-OwnerHost <host>] [-OwnerTtlMinutes 3] [-WorkerPid <pid>] [-Reason <why>]`

The idle-TTL window defaults to 3 minutes (T1208/#1208); sub-1 values are clamped to 1 with a warning.

- `status` — show presence liveness (mirror entry, `sessionCount`, `liveSessionCount`, per-session lines).
- `acquire` — register/heartbeat the caller's own entry (idempotent when already present, `acquiredAt` preserved).
- `heartbeat` — refresh the caller's own entry; refuses when no entry exists for the caller.
- `release` — remove the caller's own entry (idempotent; deletes `owner.json` when no entries remain).
- `takeover` — requires `-Reason`; refused while any OTHER live session entry exists (D-248). Otherwise prunes stale/dead entries and registers the caller.

## Preflight / collision handling (DECISION-REQUIRED)
1. `harness.ps1 owner -Project <p> -Action status` — presence is informational; do not stand down merely because another session is present.
2. Claim/work different Ready tasks with non-overlapping file claims — concurrent work is the default.
3. On a genuine conflict (a task claim or file overlap held by another live session, or `BOARD-GLOBAL-BUSY` from a live board-global lock): **stand down** / wait. Do not dispatch or mutate the conflicting task. Escalate as DECISION-REQUIRED if coordination is needed.
4. On a stale/dead entry: it expires via idle TTL / dead pid; takeover only with `-Reason` and coordination when no other live session entry remains.

## Enforcement
- **Presence registration (T1376/#1376):** every guarded mutation (`add|claim|start|impl-done|doc-fix|verify|verify-batch|complete|fail|reopen|reassign|block|unblock|pause|resume|retitle|link-issue`, plus `sync` and the board-global verbs `sync-from-github|merge-admission|merge-readiness`) runs the identity gate and registers/heartbeats the caller's entry (pruning idle-stale/dead entries; `owner-acquire` journalled with `source=auto` only when the entry is new). No `OWNER-CONFLICT` is raised merely because another session is present.
- **Idle TTL (T1208/#1208):** per-session presence expires 3 minutes after that session's LAST guarded write. Journal/internal writes (`event`, `receipt`, `checkpoint`, `report`) and read-only paths (`list`, `next`, `claims-check`, `auto-dispatch`) do NOT renew. After idle expiry the next mutation registers the caller again — no explicit release/handoff needed. A LIVE entry is never force-handed off (D-248).
- An unresolved identity (no `-SessionID` and no `OPENCODE_SESSION_ID`) fails closed with `OWNER-LEASE REQUIRED` and an actionable message.
- `claim` records `sessionID`/`host` on task record + journal; refuses in-flight tasks (`Assigned|InProgress|AwaitingVerification`) owned by a different live `sessionID`.

## Dispatch gate
`tools/dispatch-gate.ps1` no longer returns `OWNER-CONFLICT` / `NO-OWNER` merely because another session is present or `owner.json` is missing. It HOLDs (exit 2, verdict `HOLD`) only on a **genuine overlap**: the dispatch's file claims (`-Files` / `-TaskJson.files`) overlap (same path or one inside the other's directory) the `files` of an in-flight board task (`Assigned|InProgress`) in `.harness/tasks.json` next to `-OwnerStatePath`. Host-load / stagger / queue checks run unchanged after this block. `tools/dispatch-gate-exempt.ps1` forwards to the gate; the D-238 exempt short-circuit stays task-agnostic and unchanged. Use `-OwnerStatePath` for hermetic tests.

**Board scope (T1393 / #1387):** the dispatch-gate / merge-admission / board-global gate the *board being mutated* only. Work dispatched into a different repo/workspace is NOT gated by another board's lease. Pass `-Project <board-root>` (or `-OwnerStatePath` / `HARNESS_OWNER_STATE_PATH`) so the gate resolves the target board; precedence is explicit `-Project` → `-OwnerStatePath` → env → cwd `.harness/owner.json`. Cwd fallback emits an explicit scope warning (never silently gates the script's own board).

## Zero-token idle on genuine collision (T1028 / #991, T1376 / #1376)
While a genuine collision blocks this session (in-flight task/file claim held by another live session, or a live board-global lock), the waiting session goes **zero-token idle**: no in-turn re-polling of the board or dispatch gate, no dispatches, no turns. The wake-up signals are the holder's explicit release announcement OR idle expiry (presence entry expires after the TTL window, so the next mutation registers again; a board-global lock frees when the holder finishes).

- **Stand down, do not re-poll in-turn.** On a refused task claim / overlap HOLD / `BOARD-GLOBAL-BUSY`, the session spends nothing until wake-up. Re-polling in-turn is the anti-pattern.
- **Waiting is mechanical, never in-session.** Use `tools/dispatch-gate-watch.ps1 -Once` (exit 0=GO / 2=HOLD) or a `type: shell` automation / the dispatch-gate monitor; the LLM session stays idle (zero tokens) while waiting.
- **Never re-acquire a live claim/lease the holder has not released** (D-248). `owner -Action takeover` is only for stale/dead entries, requires `-Reason`, and explicit coordination.
- **Wake-up:** on the holder's explicit release announcement OR idle expiry, check `owner -Action status` once, then resume for non-conflicting work (or let the first mutation register the session). Re-acquire the previously conflicting claim only after release/expiry.
- `tools/agents-invariant-lint.ps1` check I8 pins the "idle only on genuine collision" rule in `config/AGENTS.md` invariant 8.

## Orchestrator preflight (config/AGENTS.md hard rule)
Before any board mutation or dispatch: resolve your session identity (`OPENCODE_SESSION_ID` / `-SessionID`) and check `owner -Action status`; another live session present is fine — proceed concurrently on non-conflicting work. Stand down (DECISION-REQUIRED) and go zero-token idle ONLY on a genuine collision (in-flight task/file claim held by another live session, or a live board-global lock) until wake-up (release announcement or idle expiry). Never bypass a refused conflict.
