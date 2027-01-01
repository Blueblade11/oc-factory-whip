# Swarm idle-capacity drain protocol

On-demand operating doc for the deterministic, zero-inference guard that makes
idle-slot starvation impossible (owner shift-left, 2026-12-31). No model or
LLM is ever invoked by this guard or by the cron commands below (D-255).

## Problem

An orchestrator paused dispatch to wait on CI while `MaxParallel=20` dispatch
slots sat empty and Ready tasks were available. CI and dispatch are independent
lanes: waiting for a check must never stop a dispatch pass.

## Orchestrator rule

**Never pause dispatch to wait on CI - CI is parallel lane.**

- Dispatch Ready, conflict-free tasks whenever free slots exist.
- Let CI run in parallel; the merge queue handles base updates and clean PR
  merges on its own cadence.
- A check still pending is not a reason to leave dispatch slots idle.

## Capacity scope (owner-approved)

- Owner-approved `MaxParallel=40` is the dispatch slot ceiling used by the
  board and agent budget (`effective_slots` from `swarm-queue.ps1`); the
  owner-raised live value is read from the host/board config (`maxParallel`),
  never a hardcoded constant.
- D-249's cap of 2 is scoped to **host-local model/worker slots** (the local
  resident server's max-running/slots=2), not to the swarm board's
  `MaxParallel` or the guard's `effective_slots`. Do not re-apply a cap-2
  limit to swarm dispatch; that stale confusion caused empty slots.

## Guard: `tools/swarm-idle-guard.ps1`

Deterministic, read-only, PS 5.1 + PS 7 compatible. It reads the canonical
queue snapshot from `tools/swarm-queue.ps1 -Once -Json` (or an injected
`-QueueJson` path/inline JSON or `-QueueScript` path for tests), compares
`effective_slots > 0` with `items.Count > 0`, and emits compact canonical JSON.

| Verdict | Condition | Exit |
| --- | --- | --- |
| `IDLE_CAPACITY` | free slots > 0 and dispatch-ready items > 0 | 1 |
| `SATURATED` | items exist but effective slots <= 0 | 0 |
| `EMPTY` | zero dispatch-ready items | 0 |
| `HELD` | queue returned HOLD / NO-OWNER / OWNER-CONFLICT / BLOCK | 0 |
| `ERROR` | parse/IO/queue error (fail closed) | 2 |

`IDLE_CAPACITY` output includes exact `task_ids` and `dispatch_plan` entries
with `task_id`, `agent`, `priority`, `issue`, `files`, a short
`brief_template`, and an `isolation_reminder` (work only inside the worker's
own worktree; never run `git -C` on any path outside it). Non-actionable
outputs carry no dispatch plan; exit 1 is the actionable signal.

Bounded watcher mode for foreground/zero-token waits:
`-Loop -IntervalSec 45 -MaxMinutes N` polls until `IDLE_CAPACITY` (exit 1) or
the deadline (emit last verdict, exit 0). Parse/IO errors still exit 2 at once.

Example:
```powershell
pwsh -NoProfile -File tools/swarm-idle-guard.ps1 -Project . -Once -Json
pwsh -NoProfile -File tools/swarm-idle-guard.ps1 -Project . -Loop -IntervalSec 45 -MaxMinutes 30 -Json
```

## Recommended zero-token cron wiring

Cron entries are shell actions (no model inference, no resident-model calls).
Register through the OpenCode cron mechanism (see `docs/workflow/cron-registry.md`)
with these exact command lines from the repository root:

- (a) Idle-capacity guard, every 5 minutes (`*/5 * * * *`):
  ```
  pwsh -NoProfile -File tools/swarm-idle-guard.ps1 -Project . -Once -Json
  ```
  Exit 1 means dispatch-ready tasks exist with free slots: consume
  `task_ids`/`dispatch_plan` and dispatch immediately (up to `idle_slots`).
- (b) Merge queue pass, every 5 minutes (`*/5 * * * *`):
  ```
  pwsh -NoProfile -File tools/merge-queue.ps1 -RepoPath . -Once
  ```
  Updates BEHIND bases and merges CLEAN PRs through the PR merge API; never
  blocks dispatch and never waits for CI in the same pass.

Both commands are bounded single passes (`-Once`); a failure surfaces as a
nonzero exit code instead of stalling dispatch.

## Tests and CI

- `tools/swarm-idle-guard-tests.ps1`: hermetic temp-fixture suite (both PS 5.1
  and PS 7); covers verdicts/exit codes, exact task IDs and dispatch plan
  fields, `-QueueJson`/`-QueueScript` seams, fail-closed parse/IO errors, and
  bounded `-Loop`.
- `.github/workflows/ci.yml` preflight runs the suite fail-closed on every PR.
