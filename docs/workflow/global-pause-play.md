# Global pause / play

Owner-invoked global execution control across all registered projects (T030, issue #82). Distinct from per-task `pause`/`resume` in `harness.ps1`.

## Usage

- `/pause` (or `tools/global-pause.ps1`) - suspend factory execution globally.
- `/play` (or `tools/global-play.ps1`) - resume.

Both are idempotent. Use `-DryRun` to see the intended inference lifecycle call without sending it.

## Inference lifecycle endpoint (optional, host-supplied)

The pause/play state is the factory contract; releasing or restoring inference memory is an optional lifecycle call. No endpoint, port or provider is assumed or configured by default:

- `-ServiceUrl <base>` plus `-UnloadPath` (pause, default `/v1/unload`) or `-LoadPath` (play, default `/v1/load`);
- or a full `-UnloadUri` / `-LoadUri`, which wins over the base URL form.

With no endpoint configured, the state file is still written/cleared and no HTTP request is made. The inference server process is never stopped or restarted.

## State location

- `orchestration/state/global-pause.json` (relative to repo/engine). Fields: `paused`, `pausedAt`/`clearedAt`, `reason`.
- Shared across all registered projects and sessions; survives OpenCode restarts.
- Fail-safe: if unreadable, dispatch is refused with recovery instructions.

## Guarantees

- Global pause prevents dispatch and new worker launches from every registered project (engine-enforced in `next`/`claim`/`start`).
- In-flight agents reach safe stopping points; no process killing by default; task state/branches/worktrees preserved.
- Inference model unloaded only after workers safely idle, and only when a lifecycle endpoint is configured.
- `/play` only resumes a deliberate pause; clears state via the same mechanism; restores inference through the configured lifecycle endpoint when one is provided; resumes eligible work without bypassing gates.

## Limitations

- Does not forcibly terminate agents; in-flight work must finish or be manually reconciled.
- Model unload/load depends on the inference service's lifecycle API availability.
- Concurrency serialized via `orchestration/state/global-pause.lock`.

## Recovery

- Corrupt state file: inspect/repair/remove only if no pause intended, then re-run.
- Unavailable inference: state remains paused; retry `/pause` or release memory through the inference server; `/play` reports errors.
- Interrupted command: re-run; idempotent.

## Lock and atomic writes

State writes use `orchestration/state/global-pause.lock` and atomic temp+rename; already-paused calls do not re-attempt unload.
