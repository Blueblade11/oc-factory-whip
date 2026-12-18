# Agent Orchestration Policy (T076 / issue #168)

## OpenCode compatibility findings (verified 2026-12-18)
- Installed OpenCode: `opencode v2.5.1` at `C:\Users\Blu\.opencode\bin\opencode.exe` (verified via `opencode --version`).
- `experimental.subagent_depth` semantics (source: https://opencode.ai/docs/config?format=md, Experimental -> "Subagent depth"; source code `packages/core/src/session/subagent-depth.ts` in anomalyco/opencode: `reached()` walks the parent chain; default `experimental.subagent_depth ?? 1`): sets how deeply subagents can start their own subagents. Default 1. Set to 2 to allow one additional level of nested subagents. With depth 2: primary/top-level (Oscar) -> worker = level-1 subagent -> child = level-2 subagent; a level-2 child cannot spawn further (fails "Subagent depth limit reached (2)"). So a top-level worker can sponsor children; children cannot spawn — mechanically by the OpenCode depth limit.
- No concurrency limit in OpenCode: config schema https://opencode.ai/config.json has no key for a maximum number of concurrent active subagents (`subagent_depth` is the only depth key). Therefore the per-worker cap (2) and global active-agent cap (default 6) are enforced only by the central budget tool + protocol.
- Per-agent permission: OpenCode agent config supports `permissions` (deny a tool for an agent); the subagent tool requires the `subagent` permission. Denying `subagent` for child agents is a possible extra hardening but is NOT applied here (agent files beyond orchestrator.md are out of scope) — follow-up. Depth-2 children are already mechanically unable to spawn.
- Lifecycle hooks: OpenCode v2 plugin API exposes server hooks / tool transforms / permission evaluate hooks (https://opencode.ai/docs/build/plugins/server). A plugin-based hard interceptor of direct `subagent` tool calls is theoretically possible but is NOT implemented here (would require installing/deploying a plugin into live config — out of scope). Current strongest enforced boundary = central budget tool + harness claim/transition integration + orchestrator protocol; direct OpenCode subagent tool calls remain protocol-only (documented limitation).
- Template inheritance: `tools/bootstrap.ps1` renders `config/opencode.json.template` -> live `~/.config/opencode/opencode.json` (bootstrap.ps1 lines ~11, 188-191; INSTALLATION.md ~line 73). The canonical template is the right place for `subagent_depth: 2`; rendered project/live configs inherit it when re-rendered.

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

## Budget operations
Path: `orchestration/state/agent-budget.json` (override via `AGENT_BUDGET_STATE_PATH`). Default cap 6. Tune: pass `-MaxTotal N` on an invocation (persisted in state `maxTotal`). Reset: `-ReleaseAll -Force -Reason '...'`. Lease TTL 3600 s + `-Renew`. Reap/expiry via `-Reap`. Corrupt state fails closed. Recovery: rebuild restores `agentSlot` from claim journal `slot=`.

## Verification budget
Orchestrator acquires a top-level/verifier slot before dispatching the verifier session and releases after; must not block the mandatory verification gate. Anti-deadlock: parents must not block on child capacity; non-blocking refusal.

## Failure handling
Capacity exhausted: explicit refusal/defer. Anti-deadlock: parents must not block on child capacity; release/defer/escalate.
Recursive spawning prevented by depth/child-can't-parent. Infinite retries bounded by attempt limits.
Stale reservations reaped by lease TTL + `reap`. Orphaned sessions recovered via lease expiry + reap.
Capacity accounting survives interrupted/recovered sessions via durable on-disk state.

## Enforcement boundary
Mechanically enforced: central budget tool, harness claim/transition integration, schema validation.
Prompt/protocol-only: direct OpenCode subagent tool calls cannot be intercepted (no lifecycle hook evidence). Documented limitation; strongest enforceable boundary is the central budget tool + protocol + workflow steps.