# Global pause / play

Owner-invoked global execution control across all registered projects (T030, issue #82). Distinct from per-task `pause`/`resume` in `harness.ps1`.

## Usage

- `/pause` (or `tools/global-pause.ps1`) - suspend factory execution globally.
- `/play` (or `tools/global-play.ps1`) - resume.

Both are idempotent. Use `-DryRun` to avoid touching Basalt.

## State location

- `orchestration/state/global-pause.json` (relative to repo/engine). Fields: `paused`, `pausedAt`/`clearedAt`, `reason`.
- Shared across all registered projects and sessions; survives OpenCode restarts.
- Fail-safe: if unreadable, dispatch is refused with recovery instructions.

## Guarantees

- Global pause prevents dispatch and new worker launches from every registered project (engine-enforced in `next`/`claim`/`start`).
- In-flight agents reach safe stopping points; no process killing by default; task state/branches/worktrees preserved.
- Production model unloaded only after workers safely idle; llama-swap and Basalt remain running.
- `/play` only resumes a deliberate pause; clears state via same mechanism; restores inference via `/v1/load`; resumes eligible work without bypassing gates.

## Limitations

- Does not forcibly terminate agents; in-flight work must finish or be manually reconciled.
- Model unload/load depends on Basalt API availability.
- Concurrency serialized via `orchestration/state/global-pause.lock`.

## Recovery

- Corrupt state file: inspect/repair/remove only if no pause intended, then re-run.
- Unavailable inference: state remains paused; retry `/pause` or unload manually; `/play` reports errors.
- Interrupted command: re-run; idempotent.
## Lock and atomic writes
State writes use orchestration/state/global-pause.lock and atomic temp+rename; already-paused calls do not re-attempt unload.

