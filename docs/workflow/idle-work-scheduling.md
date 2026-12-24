# Idle-work scheduling policy (T061 / issue #126)

Applies to the orchestrator coordinating the harness board. Reuses existing
infrastructure only: `next`, `claim`, `start`, `impl-done`, `pause`, `resume`,
`reap`, health admission. No new framework, no new engine verb, no model changes.

## 1. Principles

1. Primary inference always wins. Basalt-Ada runs one resident model; never
   attempt concurrent inference.
2. Idle work is a dispatch decision, not a new system.
3. Never duplicate assigned/completed work; never overwrite primary changes.
4. Bounded: respect `maxParallel` (default 5) and file-claim conflicts.
5. Independently verifiable: every background task still passes stages 1-6.

## 2. Idle detection

- An agent is "idle-awaiting-external" when it has issued a tool/shell/subagent
  call and is waiting for its result, and is NOT generating inference.
- Short pauses (< a few seconds of tool round-trip) are not idle: do not spawn
  background work for them.
- Genuine idle requires an expected wait of at least one external operation's
  typical duration (build/test/git/subagent).
- Detection is orchestrator-side and heuristic; no engine telemetry exists.

## 3. Eligibility (background work queue)

Eligible kinds (non-inference / read-only-friendly):
- docs review/generation
- static analysis
- research
- issue triage
- test planning
- independent review
- analysis of results
- architecture investigation

Ineligible: tasks that modify files claimed by in-flight primary tasks; tasks
requiring a second model load; tasks with unmet dependencies.

## 4. Resource-aware scheduling

Before permitting secondary inference (almost never during idle):
- Probe `GET /v1/models` on Basalt-Ada (health admission) and `nvidia-smi` if
  available.
- Record GPU util/VRAM, RAM, CPU.
- If GPU constrained: favour non-inference tasks only.
- Do not load another large model for short idle periods.
- Background tasks yield to primary inference: on primary resumption, pause/cancel
  background work via `pause`/reap.

## 5. Execution and recovery

- Use `next` to pick eligible, dependency-ready, conflict-free tasks.
- `claim` with file claims; engine refuses overlaps.
- On primary resumption: leave background tasks paused or let them finish if
  quick; never let them clobber primary files.
- Cancellation/timeout: use `pause`/`reap` (stale-claim recovery); no orphaned
  agents (depth-1 subagents).
- Record status/results in board state (impl-done/verify/complete) and journal.
- GitHub Issues remain source of truth for tracking (README intake layer).

## 6. Measurement

Track (where verifiable):
- time waiting for external ops (unchanged by policy)
- inference-idle time (not machine-measurable today — documented limitation)
- background completion rate (board stats/journal)
- primary latency before/after (expect unchanged/improved)
- GPU/RAM overhead (no second model; CPU/RAM only)
- useful work per hour

Do not optimise GPU utilisation as an isolated metric.

## 0. Helper tool

`tools/idle-work-scheduler.ps1` (read-only) computes eligible candidates and a
resource verdict without mutating the board.

Invocation:
```
pwsh tools/idle-work-scheduler.ps1 -Project <path> [-MaxParallel N] [-BasaltStatusUrl <url>] [-HealthUrl <url>] [-ResourceOverride ok|constrained|unprobeable|'{json}'] [-Json]
```
- `-Project`: project root or path to tasks.json.
- Exit codes: 0 = candidates found; 1 = no eligible candidates; 2 = usage/error.
- JSON output includes candidates, resource {state,inferencePermitted,gpuProbe,detail},
  priorityOrder, counts.

## 7. Orchestrator operating instructions

1. Inspect state (`list`/`next`/`report`) and identify idle-awaiting-external.
2. If genuine idle, run `next` to find eligible background tasks (deps satisfied,
   no file-claim overlap with in-flight primary work).
3. Dispatch at most the remaining `maxParallel` budget; prefer non-inference kinds.
4. Keep briefs self-contained (depth 1); no unnecessary spawning.
5. On primary resumption, ensure background work does not block: pause if needed.
6. Record all outcomes via impl-done/verify/complete; journal stays authoritative.
7. Never touch Basalt-Ada server or configs.

## 6.5 Yield / cancel / recovery

On primary resumption: stop launching new background work; leave in-flight
micro-tasks to finish only if they are short; otherwise `pause` the task and let
`reap` recover stale claims. Paused tasks are excluded immediately by the helper.

## 8. Limitations

- Idle detection is heuristic (no engine telemetry for inference-idle).
- True inference-idle measurement not available; comparison is qualitative.
- Policy depends on orchestrator discipline; engine does not auto-schedule.
- No automated concurrency of inference.
