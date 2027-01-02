# Agent Orchestration Policy (T076 / issue #168)

Controlled worker delegation with explicit global active-agent resource enforcement.

## OpenCode compatibility findings (verified 2026-12-18)

- **Installed version:** `opencode v2.5.1` (`C:\Users\<user>\.opencode\bin\opencode.exe`; verified with `opencode --version`).
- **`experimental.subagent_depth` semantics** (docs `https://opencode.ai/docs/config?format=md` → Experimental → "Subagent depth"; source `packages/core/src/session/subagent-depth.ts` in anomalyco/opencode — `reached()` walks the parent chain, default `experimental.subagent_depth ?? 1`): "sets how deeply subagents can start their own subagents. Defaults to 1 ... Set to 2 to allow one additional level of nested subagents, or 0 to prevent all subagent launches."
  - With **depth 2**: primary/top-level session (Oscar) → **worker = level-1 subagent** → **child = level-2 subagent**. A level-2 child cannot spawn further (fails `Subagent depth limit reached (2)`). So a top-level worker can sponsor children, and children cannot spawn agents — mechanically by the OpenCode depth limit.
- **No concurrency limit in OpenCode:** the config schema (`https://opencode.ai/config.json`) has no key for a maximum number of concurrent active subagents (`subagent_depth` is the only depth key). Therefore the per-worker child cap (2) and the global active-agent cap (default 20) are enforced by the central budget tool + protocol, not by OpenCode.
- **Per-agent permissions:** OpenCode agent config supports `permissions` (e.g. deny a tool for an agent); the subagent tool requires the `subagent` permission. Denying `subagent` for child agents is a possible extra hardening but is NOT applied in this task (agent definitions other than `agents/orchestrator.md` are out of scope) — follow-up. Depth-2 children are already mechanically unable to spawn.
- **Lifecycle hooks:** OpenCode v2 plugin API exposes server hooks / tool transforms / permission evaluate hooks (`https://opencode.ai/docs/build/plugins/server`). A plugin-based hard interceptor for direct `subagent` tool calls is therefore theoretically possible, but is NOT implemented here (would require installing/deploying a plugin into live config — out of scope). Current strongest enforced boundary = central budget tool + harness claim/transition integration + orchestrator protocol; direct OpenCode subagent tool calls remain protocol-only (**documented limitation**).
- **Template inheritance:** `tools/bootstrap.ps1` renders `config/opencode.json.template` → live `~/.config/opencode/opencode.json` (bootstrap.ps1 reads the template and applies machine-specific values; see also `INSTALLATION.md`). The canonical template is the right place for `subagent_depth: 2`; rendered project/live configs inherit it when re-rendered.

## Target configuration

- OpenCode `experimental.subagent_depth`: **2** (`config/opencode.json.template`).
- Factory `maxParallel`: **5** (engine default, raised from 3 per D-065/T109; the factory live board was already set to 5 by D-064).
- Maximum child agents per top-level worker: **2** (budget tool).
- Child agents cannot spawn further agents (OpenCode depth 2 + budget tool depth rule).
- Single global active-agent budget governing all sessions (default cap **20**).

## Model selection per depth (owner 2026-12-20, current harness; #279)

Subagent models are chosen **at dispatch time** with `tools/worker-model-select.ps1 -Depth <N>`
(or `-Escalation` for hard-engineering only); never a static per-agent pin.
Full policy: `docs/workflow/worker-model-allocation.md`.

- **Reasoning-effort default (T915 / #832, owner directive 2026-12-26):** every
  model class (paid / cheap / free / local) and every dispatch chain defaults to
  `low` or `none` reasoning where the provider exposes the variant; emitted
  model strings carry `#low` / `#none` (models that expose no thinking variants
  stay bare). Raise to `high` / `xhigh` only when the owner explicitly directs
  it. Applies to the selector chains, the constrained role pool (`verifier`,
  `explorer`) and live agent model pins (`agents.<id>.variant`: `low`/`none`, or
  the `#low`/`#none` model suffix — host-applied, documented in the T915 PR).
- **Depth 1** (subagent dispatched by the orchestrator / top-level session):
  free `opencode-go` models in rotation (`beam-contributor`,
  `iceman-contributor-free`) -> `basalt/qwen4-local`
  -> `commandcode/deepseek/deepseek-v4.1-flash`.
- **Depth 2** (child spawned by a level-1 worker): `basalt/qwen4-local` ->
  `commandcode/deepseek/deepseek-v4.1-flash`.
- **Escalation** (hard engineering only): `opencode-go/deepseek-v4.1-flash` ->
  `commandcode/deepseek/deepseek-v4.1-flash` -> `basalt/qwen4-local`. During DeepSeek peak windows
  the DeepSeek entry is hard-blocked by the dispatch gate (#304), so the chain
  is `commandcode/deepseek/deepseek-v4.1-flash` -> `basalt/qwen4-local`.
- **Rate limit / timeout / failure:** swap to the next `fallback_chain` entry
  and retry the same brief; never retry the same model; record the swap (model,
  reason, timestamp); escalate when the chain is exhausted.
- **Local maintenance:** pass `-ExcludeLocalModels` to the selector to drop all
  local-provider models (`basalt/*`, `llama-local/*`) from the chain. It is
  read-only: no load/unload, no service restart, no process stop; the local
  health probe is skipped while it is ON. Default OFF = chain unchanged. With
  it ON, depth 1 is free rotation -> `commandcode/deepseek/deepseek-v4.1-flash`, depth 2 is
  `commandcode/deepseek/deepseek-v4.1-flash`.
- Depth is read from the active `experimental.subagent_depth` at runtime; with
  depth 2 the orchestrator dispatches level-1 workers and those workers use the
  depth-2 chain for their children (they remain bound by the same budget +
  child-cap rules). `llama-local/qwen3.5-4b` is no longer in any dispatch chain.
- **Constrained role pool (`verifier`, `explorer`; #683 / #669 / D-243):** both
  roles use free rotation (`iceman-contributor-free`, `beam-contributor#low`,
  `hy4-flash#none`) plus `basalt/qwen4-local#low` only — never the legacy paid
  Hy4-Flash pin. Membership, cooldown fallback and forbidden entries live in
  `docs/registries/role-model-pool.json` (content), enforced by the
  provider-agnostic `tools/role-model-pool.ps1` and
  `tools/role-model-pool-tests.ps1` (PS5.1 + PS7); variant-suffixed entries keep
  base-model-id cooldown/exclusion/config matching.

## Clarify vs decide (T1152 / #1285)

Two resident rules live in `agents/orchestrator.md` (concise there; rationale and
worked example here):

- **Ambiguous owner directive → ask before acting.** A short owner directive with
  two plausible readings that map to different actions is clarified with the
  `question` tool (one question, 2–3 options) — never by enacting the biggest
  reading on a guess. The owner boundary "ask only on irreversible/spend/
  permissions/vision" (2026-12-25) governs *decisions*; this rule governs
  *misreading an instruction*, and both apply.
- **Owner-named model → `subagent` `model` param.** When the owner says a specific
  agent/task should run on a named model, the orchestrator sets the `model`
  parameter of that `subagent` dispatch (e.g.
  `vercel/deepseek/deepseek-v4.1-flash-1214`). The default worker pin (selector
  chain — `docs/workflow/worker-model-allocation.md`) is unchanged; `model` is
  only ever set when the owner asks, never via config re-pin, session rename or
  re-briefing unrelated sessions.

**Worked example (2026-12-31, T1151).** Owner directive: "@T1151 Nathan
supervisor role fast track this session specifically onto vercel deepseek".
Correct reading: run the T1151 subagent on `vercel/deepseek/deepseek-v4.1-flash-1214`
via the dispatch `model` param. Instead the orchestrator enacted a bigger guess —
renamed the live supervisor session, re-briefed it into a new role and split the
task — costing a correction round-trip and briefly telling a live session to change
identity. Correct behaviour: one `question` (run T1151's subagent on vercel
deepseek via the model param / re-role the supervisor session / something else),
then act on the answer.

## Per-worker child budget

Each top-level worker may sponsor at most 2 children; a third acquire is rejected by `tools/agent-budget.ps1` (`capacity exhausted: parent <slot> already has 2 child(ren) (max 2)`). A child slot cannot act as a parent (depth rule → no grandchildren).

## Global active-agent budget

Path: `orchestration/state/agent-budget.json` (beside the engine; override `AGENT_BUDGET_STATE_PATH`, e.g. test isolation). Centralized single-writer manager `tools/agent-budget.ps1` (exclusive lock file, atomic temp+rename writes, unique slot ids, lease/TTL, idempotent acquire/release).
- **Dispatch-gate enforcement (T446 / #540):** `-Acquire` and `-Renew` invoke `tools/dispatch-gate.ps1 -Json -NoRecord` as a fail-closed precondition and refuse on HOLD (exit 2) with the gate reason surfaced. Exemptions: explicit `-DispatchExempt` passthrough and the gate's own `tools/dispatch-exempt.json` policy (D-238 deterministic-test exception; still task-agnostic for the exemption itself). Owner decision 2026-12-27 (T949/#876, superseding/qualifying D-234 Lightweight, D-236 remote-inference and the D-238 amendment; #865): the gate is a resource-saturation queue for locally CPU/RAM/GPU-heavy work only - predicted-light/remote-model tasks dispatch freely in parallel, bounded by agent-budget caps, and task metadata + model locality are the required weight signal (`#865` follow-ups). Policy/state path drift (#633): main checkout `tools/dispatch-turbo.json` absent vs origin-main/live `turbo_enabled:true`. Hermetic test hooks (T503 / #650): `-GateVerdictFixture <path>` (JSON `{"verdict":"GO"|"HOLD","reason":"..."}`) or `-GateScriptPath <path>`; env fallbacks `AGENT_BUDGET_GATE_VERDICT_FIXTURE` / `AGENT_BUDGET_GATE_SCRIPT_PATH` (params win). Production behavior unchanged when unset. T588/T900 (#785): `-RequestedModel` / `-RequestedProvider` are forwarded verbatim to the gate so its resident-model BLOCK (gate exit 3; refused here as exit 2 with the reason surfaced) applies; with `-DispatchExempt` plus a requested model/provider the gate still runs because residency BLOCK is not exempt. Omitting both keeps the legacy behavior.
- Operations: `-Acquire -Kind top-level|child [-ParentSlot <id>] -Owner <id> -TaskId <t> [-LeaseSeconds N]`, `-Release -Slot <id>`, `-Renew -Slot <id> [-LeaseSeconds N]`, `-Status`, `-Reap`, `-ReleaseAll -Force [-Reason ...]`.
- Slot record: `slot_id`, `kind` (top-level|child), `parent_slot`, `depth`, `owner`, `task_id`, `acquired_at`, `lease_expires_at`.
- Capacity exhausted (global cap or per-parent child cap) ⇒ explicit refusal: non-zero exit + clear `capacity exhausted` message; never blocks/waits.
- **Tuning:** pass `-MaxTotal N` on an invocation; the value persists in state `maxTotal` (subsequent calls without `-MaxTotal` keep the persisted value). Reset: `-ReleaseAll -Force -Reason '...'`. Corrupt state fails closed (throws).
- **Lease TTL and renewal:** default 3600 s; renew via `-Renew -Slot <id>` before expiry (protocol for long sessions); expired leases are reaped by `-Reap` or engine `reap`.

## Harness integration

- `claim` acquires a top-level slot (after all validations — a refused claim leaves no slot and no state change); task records `agentSlot`; journal `claim` carries `slot=<id>`.
- Slot released on `impl-done`, `fail`, `block`, `complete`, and `reap` (abandoned/stale sessions); `reap` also invokes budget `-Reap` (lease expiry).
- `next` reflects exhaustion by reducing/zeroing dispatchable slots (reads the persisted `maxTotal`; falls back to the engine constant 20 when state is missing).
- Accounting survives journal rebuild: the rebuilt task's `agentSlot` is restored from the claim journal `slot=` field, so release still works after recovery.
- **Independent verification** consumes the same global budget: the orchestrator acquires a slot for the verifier session via the budget tool before dispatch and releases after; this must not block the mandatory verification gate (if capacity is exhausted, defer/queue the verification dispatch — never skip verification).

## Coordination

- `supervisor` (persona Nathan): night-shift control-plane deputy at orchestrator level **except merges** - zero-token watchdog monitoring (`tools/factory-watchdog.ps1`), stuck-session/automation repair, owner-only items to `.harness/NEEDS-OWNER.md`, never G7 without the owner, never terminates the inference server; shift launcher `tools/night-supervisor.ps1` (`docs/workflow/night-supervisor.md`).
- Oscar retains authority over task decomposition, GitHub issue state, integration, and verification scheduling.
- Workers retain autonomy over implementation details within their assigned scope.
- Child agents receive narrow, self-contained briefs.
- Independent verification remains mandatory and consumes the same global budget.

## Failure handling

- Capacity exhausted: explicit refusal/defer (non-zero + message); no blocking wait.
- Anti-deadlock: parents must not hold/wait blocking on child capacity; on refusal release/defer/escalate.
- Recursive spawning prevented: OpenCode depth 2 + budget depth rule (child cannot parent).
- Infinite retries bounded by attempt limits (harness).
- Stale reservations reaped via lease TTL + `reap`; orphaned sessions recovered via lease expiry + reap.
- Report-only detection of suspected hung workers: [`hung-worker-scanner.md`](hung-worker-scanner.md) (T406; no kill/interrupt; `reap` remains a separate audited decision).
- Capacity accounting survives interrupted/recovered orchestration sessions via durable on-disk state + rebuild-restored `agentSlot`.

## Enforcement boundary

- **Mechanically enforced:** central atomic budget tool (slot caps, depth rule, leases, reap), harness `claim` acquire / transition releases / `next` slot reduction / rebuild restoration, OpenCode `experimental.subagent_depth: 2` depth limit (no grandchildren).
- **Protocol/prompt-only (documented limitation):** direct OpenCode subagent tool calls cannot be intercepted today (plugin hooks exist but no plugin interceptor is installed; installing one is a follow-up). Agents must acquire/release through `tools/agent-budget.ps1` and the orchestrator protocol; strongest enforceable boundary is the central tool + harness integration + workflow steps. Do not claim full enforcement of direct subagent calls.

## Test coverage

- `tools/agent-budget-tests.ps1` (20 assertions, PowerShell 7): acquire/release, capacity exhaustion, child cap 2, grandchild refused, idempotency, reap/expiry, corrupt fail-closed, concurrency (4 parallel acquires with maxTotal 2 → ≤2 succeed), renew survival, idempotent release, child of expired parent refused, verification-session acquire/release, ReleaseAll without -Force refused, default state path matches the engine resolution.
- `orchestration/harness/harness-tests.ps1` (T076 block B1–B7 + full suite, PowerShell 7): claim acquires slot + task `agentSlot`; release on impl-done; failed claim leaves no slot; capacity exhaustion refused (activeCount unchanged); release on fail/block; `next` respects exhausted budget; rebuild restores `agentSlot` and release after recovery; stale `reap` releases slot; parity of full suite (384+ assertions, README pin).
