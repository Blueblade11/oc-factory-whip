# Global pause / play

Owner-invoked global execution control across all registered projects (T030, issue #82). Distinct from per-task `pause`/`resume` in `harness.ps1`.

Stop-all is the durable hard-stop next to pause: it blocks new dispatch everywhere and cooperatively interrupts active child sessions. Engine enforcement is T1081 (#1057); the standalone sentinel tool, `auto-dispatch` fail-closed and tests are T1085 (#1061). Both halves share the `stop-all.json` contract below.

## Usage

- `/pause` (or `tools/global-pause.ps1`) - suspend factory execution globally.
- `/play` (or `tools/global-play.ps1`) - resume. Clears pause state only; when stop-all is still ACTIVE it prints a NOTE and dispatch stays blocked.
- `harness.ps1 stop-all -Project <path> -Reason '<why>' [-Force] [-DryRun] [-OpenCodeBin <path>]` - set the stop-all sentinel, journal reason/time, enumerate active child sessions and cooperatively interrupt each through the OpenCode session API (T1081).
- `harness.ps1 clear-stop-all -Project <path>` - clear the sentinel only after reconciliation (T1081).
- `tools/global-pause.ps1 -StopAll -Reason '<why>' [-Force]`, `-ClearStopAll`, `-ReadStopAll` - standalone sentinel read/write with the same `stop-all.json` contract (T1085). This tool never enumerates or interrupts sessions.
- `harness.ps1 global-status` - reports pause state plus stop-all state (`stop_all`, `stop_all_fail_closed`, reason, setAt, path).

All of these are idempotent. `-DryRun` on pause/play shows the intended inference lifecycle call without sending it; `-DryRun` on `stop-all` prints the interrupt plan (would-be POST per session) without writing state or requiring the CLI.

## Stop-all sentinel (T1081/T1085)

Stop-all is a separate, durable sentinel at `orchestration/state/stop-all.json` (shared across projects/sessions; `-StateRoot <dir>` on the engine or `-StopAllPath <file>` on `global-pause.ps1` isolates it in tests):

- Set: `active=true`, `reason`, `setAt` (UTC ISO-8601). Repeated set is idempotent (no state change, `setAt` preserved); `-Force` rewrites reason/time. `-Force` also lets a set overwrite a corrupt marker after inspection.
- Clear: `active=false`, `clearedAt`, `clearedReason` (retains the set reason). Clearing when already clear is idempotent. Clear always refuses a corrupt marker (fail closed, no override).
- Read: absent or `active=false` = clear; `active=true` = blocked; any unreadable/empty/corrupt/missing-`active`/non-boolean marker = FAIL CLOSED (blocked). `tools/global-pause.ps1 -ReadStopAll` exits 0 (clear), 4 (active) or 2 (unreadable/corrupt).
- Engine enforcement: `next`, `claim` and `start` refuse while stop-all is ACTIVE or the marker is corrupt (fail closed). `next -Json` emits `paused=true`, `stop_all_active=true`, `stop_all_reason`, `stop_all_set_at`, `note='STOP-ALL ACTIVE'` and no tasks; a corrupt marker errors fail closed.
- `auto-dispatch.ps1` enforcement: an active or corrupt stop-all marker holds the plan (`gate_verdict` HOLD, no tasks, global hold reason `stop-all`, `paused=true`); plan JSON carries `stop_all_active`, `stop_all_reason`, `stop_all_set_at`, `stop_all_fail_closed`. Hold precedence: `stop-all` > `paused` > `pin-violation` > `health-refuse`. `auto-dispatch` also fails closed (treated as paused) when `global-pause.json` is unreadable, empty, corrupt or missing a boolean `paused`.
- The optional pre-dispatch consult helper (T1082, `tools/dispatch-gate-consult.ps1`) refuses with exit 4 on the same markers when present.
- Journal (the project's `.harness/journal.jsonl`): `stop-all` records reason + setAt when set (or `already_active=true`); `stop-all-block` records each refused `next`/`claim`/`start` with reason/setAt/fail_closed; `stop-all-interrupt` records each interrupted session; `stop-all-interrupt-fail-closed` records an unreachable CLI, failed enumeration or failed interrupt; `stop-all-clear` records clearedReason/clearedAt/setAt.
- Dry-run: `stop-all -DryRun` writes nothing (no sentinel, no journal event, no CLI call). If the board cannot be read (for example a corrupt `tasks.json`), the dry run still fails closed with a non-zero exit but does not write the `stop-all-interrupt-fail-closed` journal event (T1126, issue #1125).
- Concurrency: `orchestration/state/stop-all.lock`, atomic temp+rename write. Clear refuses to overwrite a corrupt marker; set refuses unless `-Force`.

### Scripted child-session interrupt procedure

1. Set the sentinel first: `harness.ps1 stop-all -Project <path> -Reason '<why>'`. Every new dispatch is refused from this point (`next`/`claim`/`start`, `auto-dispatch.ps1`).
2. Enumerate active child session IDs from the given project board (tasks in `Assigned`/`InProgress`/`AwaitingVerification` with a recorded `sessionID`, de-duplicated). `harness.ps1 stop-all` performs this deterministically and interrupts each session by calling the OpenCode session API: `opencode api post /api/session/<id>/interrupt` (CLI counterpart of `tools.opencode.session.interrupt`, resolved from PATH or `-OpenCodeBin`). This IS scriptable; no manual-only step is required while the CLI/API is reachable.
3. Fail closed otherwise: if the `opencode` CLI cannot be found, the API is unreachable, session enumeration fails, or any interrupt exits non-zero, the sentinel stays ACTIVE, dispatch stays blocked, the command errors and journals `stop-all-interrupt-fail-closed`, and the remaining session IDs are reported for manual `tools.opencode.session.interrupt` reconciliation. No active child sessions recorded on the board means the sentinel is set and journaled, nothing is interrupted and the CLI is not needed. Never kill the inference backend (Basalt-Ada / inference server processes) or disable services; interrupts are cooperative.
4. Stop background loops and report which sessions were interrupted.
5. Only after reconciliation, clear with `harness.ps1 clear-stop-all -Project <path>` (or `tools/global-pause.ps1 -ClearStopAll`) and re-read `.harness/tasks.json` (never assume cancelled work was integrated).

The full orchestrator stop-all chain (triggers, non-triggers, session interrupt loop) remains `skills/harness-rules/events/stop-all.md`.

## Inference lifecycle endpoint (optional, host-supplied)

The pause/play state is the factory contract; releasing or restoring inference memory is an optional lifecycle call. No endpoint, port or provider is assumed or configured by default:

- `-ServiceUrl <base>` plus `-UnloadPath` (pause, default `/v1/unload`) or `-LoadPath` (play, default `/v1/load`);
- or a full `-UnloadUri` / `-LoadUri`, which wins over the base URL form.

With no endpoint configured, the state file is still written/cleared and no HTTP request is made. The inference server process is never stopped or restarted.

## State location

- `orchestration/state/global-pause.json` (relative to repo/engine). Fields: `paused`, `pausedAt`/`clearedAt`, `reason`.
- `orchestration/state/stop-all.json`: `active`, `reason`, `setAt` / `clearedAt`, `clearedReason`.
- Shared across all registered projects and sessions; survives OpenCode restarts. ISO-8601 timestamps are preserved verbatim (no DateTime coercion on PS 5.1/PS 7).
- Fail-safe: if either file is unreadable/corrupt, dispatch/claim/start are refused with recovery instructions (fail closed for both files). `harness.ps1 -StateRoot <dir>` places `stop-all.json` under the state root; `tools/global-pause.ps1 -StopAllPath <file>` overrides the marker path and `-Now <iso>` fixes timestamps for deterministic tests.

## Guarantees

- Global pause and stop-all prevent dispatch and new worker launches from every registered project (engine-enforced in `next`/`claim`/`start`, plus `auto-dispatch.ps1`).
- Stop-all records reason/time in shared state and the journal, and enumerates/interrupts active child sessions recorded on the board through the OpenCode session API; fails closed (sentinel stays ACTIVE, remaining sessions reported) when the CLI/API is unreachable or an interrupt fails.
- In-flight agents reach safe stopping points; no process killing by default; task state/branches/worktrees preserved; the inference backend is never killed.
- Inference model unloaded only after workers safely idle, and only when a lifecycle endpoint is configured.
- `/play` only resumes a deliberate pause; clears pause state via the same mechanism; if stop-all is ACTIVE it notes that dispatch remains blocked until stop-all is cleared; restores inference through the configured lifecycle endpoint when one is provided; resumes eligible work without bypassing gates.

## Limitations

- Interrupts are cooperative; no process is forcibly terminated and in-flight work must finish or be manually reconciled.
- Scripted child-session interruption covers sessions recorded on the given project board (Assigned/InProgress/AwaitingVerification with a `sessionID`); unrecorded or live sessions must be interrupted manually via `tools.opencode.session.interrupt`. If the OpenCode CLI/API cannot be reached from the script, the fail-closed note leaves stop-all ACTIVE and reports remaining sessions.
- `tools/global-pause.ps1 -StopAll` sets/reads/clears the sentinel only; it does not interrupt sessions. Use `harness.ps1 stop-all` for the interrupt step.
- Model unload/load depends on the inference service's lifecycle API availability.
- Concurrency serialized via `orchestration/state/global-pause.lock` (pause/play) or `orchestration/state/stop-all.lock` (stop-all).

## Recovery

- Corrupt state file: inspect/repair/remove only if no pause/stop-all was intended, then re-run. Clear/read refuse corrupt markers (fail closed); `-StopAll -Force` (or `harness.ps1 stop-all -Force`) rewrites a corrupt stop-all marker only after that inspection.
- Stop-all interrupt unavailable/failed: sentinel stays ACTIVE with remaining session IDs reported and journaled; reconcile manually via `tools.opencode.session.interrupt`, then clear.
- Unavailable inference: state remains paused; retry `/pause` or release memory through the inference server; `/play` reports errors.
- Interrupted command: re-run; idempotent.

## Lock and atomic writes

State writes use `orchestration/state/global-pause.lock` (pause/play) or `orchestration/state/stop-all.lock` (stop-all, 10s wait) and atomic temp+rename; already-paused calls do not re-attempt unload.
