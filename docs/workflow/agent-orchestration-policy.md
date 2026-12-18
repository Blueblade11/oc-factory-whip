# Agent Orchestration Policy (T076 / issue #168)

## Target configuration
- OpenCode `experimental.subagent_depth`: **2** (`config/opencode.json.template`).
- Factory `maxParallel`: **3** (unchanged).
- Max child agents per top-level worker: **2**.
- Child agents cannot spawn further agents.
- Single global active-agent budget governs all sessions (default cap **6**).

## Depth configuration
OpenCode v2.5.1 installed. `experimental.subagent_depth` controls nested subagent spawning depth.
Depth 2 permits a top-level worker to sponsor children; children at depth 1 cannot spawn further (no grandchildren).
OpenCode per-agent permission controls: deny `task` tool for subagent-mode agents where supported; config alone does not enforce concurrency.
OpenCode does not expose sufficient lifecycle hooks/plugins to intercept direct subagent tool calls for concurrency; enforcement is via the central budget tool + protocol.

## Per-worker child budget
Each top-level worker may sponsor at most 2 children; a third request is rejected by `tools/agent-budget.ps1` with "capacity exhausted".

## Global active-agent budget (path: `orchestration/state/agent-budget.json`, override via `AGENT_BUDGET_STATE_PATH`)

Centralized atomic resource manager: `tools/agent-budget.ps1` with state file `orchestration/state/agent-budget.json` (parameterizable `-StatePath`).
Operations: `-Acquire`, `-Release`, `-Renew`, `-Status`, `-Reap`, `-ReleaseAll -Force`.
Slot records: slot_id, kind (top-level|child), parent_slot, depth, owner, task_id, acquired_at, lease_expires_at.
Exclusive file lock, atomic temp+rename writes, unique slot ids, lease/TTL + stale reap, idempotent release.
Global cap default 6 (owner-tunable via -MaxTotal). Per-parent child cap 2. Child cannot act as parent (depth rule).
Capacity exhaustion => explicit refusal (non-zero exit + clear message), never block.

## Harness integration
Budget acquired on `claim` (top-level slot), released on `impl-done`, `fail`, `block`, `complete`, `reap`.
`next` reflects exhaustion by reducing dispatchable slots.
Independent verification consumes the same budget via the budget tool before dispatch.

## Coordination
Oscar retains authority over decomposition, GitHub state, integration, verification scheduling.
Workers retain autonomy within assigned scope. Children receive narrow self-contained briefs.
Independent verification mandatory and consumes the same global budget.

## Lease TTL and renewal
Default lease 3600s. Renew via `tools/agent-budget.ps1 -Renew -Slot <id> [-LeaseSeconds N]` before expiry; engine operations should renew on long-running work. Expired leases reaped by `-Reap` or engine `reap`. Anti-deadlock: parents must not block on child capacity; non-blocking refusal.

## Verification budget
Independent verification consumes the same global budget: orchestrator acquires a slot for the verifier session via the budget tool before dispatch and releases after. Must not block the mandatory verification gate.

## Failure handling
Capacity exhausted: explicit refusal/defer. Anti-deadlock: parents must not block on child capacity; release/defer/escalate.
Recursive spawning prevented by depth/child-can't-parent. Infinite retries bounded by attempt limits.
Stale reservations reaped by lease TTL + `reap`. Orphaned sessions recovered via lease expiry + reap.
Capacity accounting survives interrupted/recovered sessions via durable on-disk state.

## Enforcement boundary
Mechanically enforced: central budget tool, harness claim/transition integration, schema validation.
Prompt/protocol-only: direct OpenCode subagent tool calls cannot be intercepted (no lifecycle hook evidence). Documented limitation; strongest enforceable boundary is the central budget tool + protocol + workflow steps.
"""