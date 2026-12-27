# Dispatch & model routing (full chain)

Select the subagent model at dispatch time with `tools/worker-model-select.ps1 -Depth <1|2>` (or `-Escalation`, hard engineering only; never automatic). Authoritative chains, 429/timeout handling, cooldowns, provider health probes and provider rules: `docs/workflow/worker-model-allocation.md`. Current dispatch model policy (owner routing policy 2026-12-19, T140/#261), live agent model assignments (`agents.orchestrator.model`, `agents.plan.model` Perry exception, worker defaults, maintenance-time `basalt` provider deny, llama-swap bounded delegation D-012) are offloaded to `docs/workflow/worker-model-allocation.md` and `docs/workflow/bounded-delegation.md`; never replicate those chains in always-loaded config.

On 429/quota/provider failure, **swap the model inside the same subagent session** - resume via the `subagent` tool using its recorded `sessionID` and the next `fallback_chain` entry as `model`, same brief (D-224). Spawn a fresh worker only when the session cannot be resumed (different parent, child gone/compacted), then carry the same brief. Record the swap; escalate when the chain is exhausted. Pick the cheapest reliable model; keep briefs narrow; no worker is the sole verifier of risky changes.

- **Oscar (`orchestrator`)**: `commandcode/deepseek/deepseek-v4.1-flash`; mode all; never delegates directly to Build/Plan; selects each subagent's model from the depth-1 chain and swaps on failure.
- **Workers** (`build` / `general` / `explore` / `implementer` / `verifier` / `documenter`): model passed explicitly by caller; configured default pin `llama-local/qwen3.5-4b`.
- **Perry (`plan`)**: the one fixed exception, pinned to `opencode-go/deepseek-v4.1-flash`; fallback to `basalt/qwen4-local` (one-line edit; OpenCode hot-reloads) via `tools\perry-fallback.ps1`, not automatic.
- While Basalt-Ada maintenance is active, live config denies `basalt` for every session. **Never add a model identifier to `agents/**` or `modules/factory-core/**`** (T067/Q-2 boundary invariant).

Issue titles (global rule, 2026-12-15): every GitHub issue for a board task carries the task ID as its title prefix (`Tnnn: Category - Description`), allocated on the board first and validated with `harness.ps1 issue-map` before dispatch (harness README "GitHub issue tracking").

Resident invariant: `AGENTS.md` invariant 1 (server/model safety).
