# T061 / issue #126 — Idle-work scheduling investigation

Date: 2026-12-17. Branch: worktree-implementer-u4tfrd (base 49c1ce01).

## 1. Scope and method

Audited the factory orchestration, agent lifecycle, task queue, shell execution and
inference-provider integration. Sources: `orchestration/harness/harness.ps1`,
`orchestration/harness/README.md`, `orchestration/harness/SKILLS.md`,
`agents/*.md`, `tools/*.ps1`, `ARCHITECTURE.md`, `docs/workflow/*`. No code changes
to engine behaviour were made for this task; the implementation is policy + docs +
a dedicated test script (see `docs/workflow/idle-work-scheduling.md`).

## 2. Where agents block

| Block site | Evidence | Kind |
|---|---|---|
| Shell/build/test/git commands issued by implementer/verifier | `tools/*.ps1` invocation patterns; README "Engine reference" commands | External process wait |
| Subagent dispatch/return | README "Dispatch rules" / "The loop" steps 4-5 (`next`, `claim`, `impl-done`) | Agent wait |
| Inference generation | Single Basalt-Ada server, one resident model (`AGENTS.md` hard rules 1-2) | Primary inference |
| Health probe | `next -HealthUrl` (README reliability section) | External network |
| Merge admission / restore | `merge-admission`, `restore` (README I85C/I85E) | Git + state |

Primary inference is the single resident model on Basalt-Ada (`basalt/qwen4-local`);
all agents share it. There is no second model and no concurrent inference path.

## 3. Existing async/background/subagent capabilities

- Harness engine exposes `next` (dependency-ready, conflict-free, `maxParallel`
  budget, default 3) and `claim`/`start`/`impl-done` — already a bounded task
  queue with dependency resolution and file-claim conflict control (README
  "Task model", "Dispatch rules").
- `pause`/`resume`/`reap` provide deliberate holds and stale-claim recovery
  (README "Hardening", "Reliability features").
- Health-aware admission `init -HealthUrl` probes the inference service before
  dispatch; absent URL behaviour unchanged.
- Worktree isolation plugin gives coding subagents own branches; verifier/
  documenter stay in place (README "Worktree isolation").
- Subagent depth is 1 (`experimental.subagent_depth`): subagents cannot spawn
  children, so briefs must carry everything.

Conclusion: a separate scheduling framework is NOT needed. The existing board
already is the queue; "idle work" is a dispatch-policy decision layered on top of
`next`/`pause`/`reap` and the orchestrator loop, not new engine machinery.

## 4. Smallest viable implementation (implemented)

- `tools/idle-work-scheduler.ps1`: read-only candidate computation + resource verdict.
- Policy: `docs/workflow/idle-work-scheduling.md`.
- Tests: `orchestration/harness/idle-work-scheduling-tests.ps1` (19 assertions).

Maps to requirements 1-6: investigation (this report), detection (policy + helper
candidate computation), queue (eligible candidates from board), resource-aware
verdict (fail-closed), execution/recovery (pause/reap reuse), measurement (qualitative).

1. Documentation: `docs/workflow/idle-work-scheduling.md` (policy + detection +
   resource rules + cancellation/recovery + measurement + orchestrator
   instructions).
2. Investigation report (this file).
3. Dedicated test script validating policy-doc invariants and guardrail presence.
4. Evidence handoff `.harness/evidence/T061/IMPLEMENTATION.md`.

No engine verb added (would require journal/replay/lock changes and raise the
assertion count); no agents/config/bootstrap/doctor changes (G7 paths).

## 5. Idle-work detection

Genuine idle = primary agent is awaiting an external operation (shell command,
build/test, git op, subagent return, health probe) rather than generating
inference. Short pauses (< a few seconds of tool round-trip) are NOT idle.
Detection is orchestrator-side, heuristic, based on "a tool call has been issued
and its result is not yet returned" — there is no engine telemetry for inference
idle time. This limitation is documented (section 8).

Dependencies and shared-resource contention: only dispatch tasks whose deps are
satisfied and whose file claims do not overlap in-flight claims (engine already
enforces via `Test-FileConflict`/`Get-InFlightTasks`).

## 6. Background work queue (eligible kinds)

docs review/generation, static analysis, research, issue triage, test planning,
independent review, analysis of results, architecture investigation. These are
non-inference or read-only-ish; never duplicate assigned/completed work; respect
deps; bounded by `maxParallel`; preserve ownership/state; no unnecessary spawning.

## 7. Resource-aware scheduling

- Primary inference always wins. Basalt-Ada serves one model at a time; do not
  attempt concurrent inference (not supported safely; would compromise primary).
- Before permitting secondary inference, probe Basalt-Ada status endpoint
  (`GET /v1/models`) and `nvidia-smi` where available; record utilisation.
- When GPU constrained, favour non-inference tasks (docs/analysis/review).
- Do not load another large model for short idle periods.
- Background tasks must yield to primary inference (pause/cancel on primary
  resumption).

## 8. Measurement and limitations

True inference-idle time cannot be measured from this repo: no per-request
timing/telemetry is exposed by the harness or Basalt-Ada in the audited code.
Baseline vs implementation comparison is therefore qualitative/structural:
- Time waiting for external ops: unchanged (we do not shorten external ops).
- Background completion rate: policy enables eligible tasks to progress during
  waits; measurable via board `stats`/journal over time.
- Primary latency before/after: expected unchanged or improved (idle work runs
  only when primary is blocked); must be verified in a live run.
- GPU/RAM overhead: no second model loaded; non-inference tasks add CPU/RAM only.
- Useful work per hour: expected increase for docs/analysis/review tasks.

Limitations: heuristic idle detection; no machine-verifiable inference-idle
metric; no automated concurrency; policy relies on orchestrator discipline.

## 8. Measured comparison (simulated, 2026-12-17)

Script: `tools/idle-work-measure.ps1` (3 trials, 2.0s controlled wait, 3 independent
non-inference tasks per trial).

| Metric | Baseline | Implementation |
|---|---|---|
| Tasks completed during waits (total) | 0 | 9 |
| Avg wait (s) | 2.001 | 2.012 |
| Avg overhead (ms) | n/a | 11.67 |

Limitations: structural/simulated (no inference-idle telemetry; single-resident model
precludes concurrent inference; background work is non-inference only).

## 9. Files

See `docs/workflow/idle-work-scheduling.md` and `.harness/evidence/T061/IMPLEMENTATION.md`.
