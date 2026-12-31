# Global pause / play

Owner-invoked global execution control across all registered projects (T030, issue #82). Distinct from per-task `pause`/`resume` in `harness.ps1`.

## Usage

- `/pause` (or `tools/global-pause.ps1`) - suspend factory execution globally.
- `/play` (or `tools/global-play.ps1`) - resume.
- `harness.ps1 stop-all -Project <path> -Reason '<why>'` - set the stop-all sentinel, journal reason/time, enumerate active child sessions and cooperatively interrupt each through the OpenCode session API (T1081, issue #1057).
- `harness.ps1 clear-stop-all -Project <path>` - clear the sentinel only after reconciliation.
- `tools/global-pause.ps1 -StopAll -Reason '<why>'`, `-ClearStopAll`, `-ReadStopAll` - standalone sentinel read/write with the same `stop-all.json` contract (T1085).

Both pause/play are idempotent. Use `-DryRun` to see the intended inference lifecycle call (or stop-all interrupt plan) without sending it.

## Stop-all sentinel (T1081/T1085)

Stop-all is a separate, durable sentinel at `orchestration/state/stop-all.json` (shared across projects/sessions; `-StateRoot` isolates it in tests):

- Set: `active=true`, `reason`, `setAt` (UTC ISO-8601). Repeated set is idempotent (no state change); `-Force` rewrites reason/time.
- Clear: `active=false`, `clearedAt`, `clearedReason`. Clearing when already clear is idempotent.
- Read: absent or `active=false` = clear; `active=true` = blocked; any unreadable/empty/corrupt/missing-`active`/non-boolean marker = FAIL CLOSED (blocked).
- Engine enforcement: `next`, `claim` and `start` refuse while stop-all is ACTIVE or corrupt (fail closed). `next -Json` reports `paused=true`, `stop_all_active=true`, `stop_all_reason`, `stop_all_set_at`, no tasks. `global-status` reports both pause and stop-all state.
- Journal (in the project's `.harness/journal.jsonl`): `stop-all` records reason + setAt when set; `stop-all-block` records each refused `next`/`claim`/`start` with reason/setAt; `stop-all-interrupt` records each interrupted session; `stop-all-interrupt-fail-closed` records unreachable/failed interrupts; `stop-all-clear` records clearedReason/clearedAt.
- Dry-run: `stop-all -DryRun` writes nothing (no sentinel, no journal event, no CLI call). If the board cannot be read (for example a corrupt `tasks.json`), the dry run still fails closed with a non-zero exit but does not write the `stop-all-interrupt-fail-closed` journal event (T1126, issue #1125).
- Concurrency: `orchestration/state/stop-all.lock`, atomic temp+rename write. Clear refuses to overwrite a corrupt marker; set refuses unless `-Force`.

### Scripted child-session interrupt procedure

1. Set the sentinel first: `harness.ps1 stop-all -Project <path> -Reason '<why>'`. Every new dispatch is refused from this point (`next`/`claim`/`start`, and the stop-all-aware `auto-dispatch.ps1` from T1085).
2. Enumerate active child session IDs from the board (tasks in `Assigned`/`InProgress`/`AwaitingVerification` with a recorded `sessionID`) and call the OpenCode session API for each: `opencode api post /api/session/<id>/interrupt` - the CLI counterpart of `tools.opencode.session.interrupt`. `stop-all` performs this scripted step deterministically.
3. If the OpenCode CLI/API is unreachable or any interrupt fails, **fail closed**: the sentinel stays ACTIVE, dispatch nothing, journal `stop-all-interrupt-fail-closed`, report the remaining session IDs for manual `tools.opencode.session.interrupt` reconciliation, and exit non-zero. Never kill the inference backend (Basalt-Ada / inference server processes) or disable services; interrupts are cooperative.
4. Stop background loops and report which sessions were stopped.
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
- Shared across all registered projects and sessions; survives OpenCode restarts.
- Fail-safe: if unreadable/corrupt, dispatch/claim/start are refused with recovery instructions (fail closed for both files).

## Guarantees

- Global pause and stop-all prevent dispatch and new worker launches from every registered project (engine-enforced in `next`/`claim`/`start`).
- Stop-all records reason/time in shared state and the journal, and enumerates/interrupts active child sessions via the OpenCode session API where available; fail closed otherwise.
- In-flight agents reach safe stopping points; no process killing by default; task state/branches/worktrees preserved; the inference backend is never killed.
- Inference model unloaded only after workers safely idle, and only when a lifecycle endpoint is configured.
- `/play` only resumes a deliberate pause; clears pause state via the same mechanism; if stop-all is ACTIVE it notes that dispatch remains blocked until stop-all is cleared; restores inference through the configured lifecycle endpoint when one is provided; resumes eligible work without bypassing gates.

## Limitations

- Interrupts are cooperative; no process is forcibly terminated and in-flight work must finish or be manually reconciled.
- Scripted child-session interruption covers sessions recorded on the given project board; unrecorded/live sessions must be interrupted manually via `tools.opencode.session.interrupt`. If the OpenCode session API cannot be reached from the script, the fail-closed note leaves stop-all ACTIVE and reports remaining sessions.
- Model unload/load depends on the inference service's lifecycle API availability.
- Concurrency serialized via `orchestration/state/global-pause.lock` (pause) or `orchestration/state/stop-all.lock` (stop-all).

## Recovery

- Corrupt state file: inspect/repair/remove only if no pause/stop-all intended, then re-run; clear/read refuse corrupt markers (fail closed).
- Unavailable inference: state remains paused; retry `/pause` or release memory through the inference server; `/play` reports errors.
- Stop-all interrupt unavailable/failed: sentinel stays ACTIVE with remaining session IDs reported; reconcile manually via `tools.opencode.session.interrupt`, then clear.
- Interrupted command: re-run; idempotent.

## Lock and atomic writes

State writes use `orchestration/state/global-pause.lock` (pause) or `orchestration/state/stop-all.lock` (stop-all) and atomic temp+rename; already-paused calls do not re-attempt unload.
