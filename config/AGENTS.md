# OpenCode — local model environment (Basalt-Ada only)

This machine runs OpenCode against **one local inference server: Basalt-Ada**
(`http://127.0.0.1:8080`, API key in `%USERPROFILE%\AppData\Local\Basalt-Ada\api-key.txt`).
Ollama and the sequential delegation stack were removed on 2026-12-12 (historical);
retired artefacts live in `orchestration\retired\` (scripts, templates, registry;
the retired specialist agents under `orchestration\retired\agents\`); the
validation campaign's audit records are in `orchestration\state\` (see
`orchestration\README.md`, the retirement record). Current architecture (D-012):
Qwen4 is the primary execution model via Basalt-Ada; optional Qwen3.5-4B/9B
worker models are served by llama.cpp through the llama-swap controlled handoff
layer (`config/local/llama-swap/`, router `:8090`, Basalt `:8080` direct
recovery) with exclusive residency; multi-model dispatch is **disabled by
default** and delegation is owner-controlled (`docs/workflow/bounded-delegation.md`).

**Current dispatch model policy (owner routing policy 2026-12-26, T903/#812; base policy 2026-12-19, T140/#261):** subagent
models are selected **at dispatch time** — never a fixed per-agent pin — with
`D:\oc-factory-whip\tools\worker-model-select.ps1 -Depth <1|2>`:
- **Depth 1** (subagent dispatched by the orchestrator / top level): free
  `opencode-go` models in rotation (`opencode-go/beam-contributor`,
  `opencode-go/subq-savant-1.4-free`, `opencode-go/iceman-contributor-free`) →
  **paid fallback, chosen by the DeepSeek gate schedule** (`tools\deepseek-gate\gate-config.json`):
  `commandcode/deepseek/deepseek-v4.1-flash` when OFF-PEAK or holiday-exempt,
  `commandcode/z-ai/glm-5.3-flash` during a peak window; gate unreadable fails
  open to `glm-5.3-flash`.
- **Depth 2** (child spawned by a level-1 worker): same shape — free `opencode-go`
  rotation → the same peak/off-peak paid model.
- **Escalation (`-Escalation`, hard engineering only):** the same single paid
  model (off-peak `commandcode/deepseek/deepseek-v4.1-flash`, peak
  `commandcode/z-ai/glm-5.3-flash`); never automatic, never the default.
  `opencode-go/deepseek-v4.1-flash` was removed from every chain (owner directive
  2026-12-26). Local llama.cpp workers (`llama-local/qwen3.5-4b`) are not in any
  primary dispatch chain (owner directive 2026-12-20); when the desktop-local /
  tunnel health probe succeeds, local candidates (`basalt/qwen4-local`, etc.) are
  appended at the **tail** of the fallback chain only (T006/#649 interpretation).
On a rate limit (429/quota) or model/provider failure, swap to the next entry in
`fallback_chain` and retry the same brief; record the swap; escalate when the
chain is exhausted. Objective: cheapest, least capable model that reliably
completes the task; keep briefs narrow / context limited; no worker is sole
verifier of risky changes. Full policy: `docs/workflow/worker-model-allocation.md`.

While Basalt-Ada maintenance is active, the live config's global `policies`
entry denies the `basalt` provider for every session (`provider.use` deny);
remove the policy and restore Basalt pins only after maintenance as a separate
owner-directed step. Live agent model assignments (live config
`%USERPROFILE%\.config\opencode\opencode.json`, verified 2026-12-26):
- top-level `model` = `commandcode/z-ai/glm-5.3-flash`; `agents.orchestrator.model`,
  `agents.build.model`, `agents.implementer.model` follow the same schedule-managed
  pair (OFF-PEAK `commandcode/deepseek/deepseek-v4.1-flash`, peak `commandcode/z-ai/glm-5.3-flash`);
- `agents.plan.model` = `vercel/deepseek/deepseek-v4.1-flash-1214` (Perry
  external-model exception, owner directive 2026-12-26);
- `agents.time-routed.model`, `agents.orchestrator.model`, `agents.build.model`,
  `agents.implementer.model` = managed by the scheduled switcher
  (`tools\model-schedule\set-time-routed-model.ps1 -AgentIds 'time-routed,orchestrator,build,implementer'`,
  T908/#826): OFF-PEAK / holiday-exempt `commandcode/deepseek/deepseek-v4.1-flash`,
  peak `commandcode/z-ai/glm-5.3-flash`;
- live top-level `model` stays `commandcode/z-ai/glm-5.3-flash` (not schedule-managed);
- `agents.general.model`, `agents.explore.model`, `agents.verifier.model`,
  `agents.documenter.model` = `opencode-go/iceman-contributor-free` (default pin
  for unselected dispatches only);
- `agents.title.model` = `commandcode/recursive/flint-v1.1:free`.
- `experimental.subagent_depth` = 2; agent `steps` = 500 (plan/build/general/explore).

The read-only `plan` (Perry) agent remains the documented external-model exception,
now pinned to `vercel/deepseek/deepseek-v4.1-flash-1214` (Vercel AI Gateway;
owner directive 2026-12-26, superseding `commandcode/z-ai/glm-5.3-flash` and
earlier `opencode-go/deepseek-v4.1-flash` (2026-12-18) /
`opencode-go/kimi-k3.1-pro` (2026-12-17) pins).

## Agent nicknames (personas)

When running as one of these agents, identify yourself by its nickname:

- `orchestrator` → **Oscar**
- `plan` (planner) → **Perry**
- `build` → **Bob**

Persona only — agent IDs, modes, models, permissions, and configuration stay
unchanged. Other agents (general, explore, implementer, verifier, documenter)
have no nickname.

## Basalt-Ada profiles (selected per request via the `model` field)

| Alias (stable API/routing ID) | OpenCode display name | Pack (`%USERPROFILE%\Basalt-Ada\models\`) | Role |
|---|---|---|---|
| `qwen4-local` | `Qwen4 IQ3_XXS (bartowski)` | `Qwen4-35B-A3B-IQ3_XXS-MTP-DFlash2.basalt` | **Oscar's production inference model** - top-level default `model` + agent pins; IQ3_XXS experts + DFlash 2 drafter, spec 8, kv int8, 262144 context. (Earlier `Qwen4-35B-A3B-IQ3_XXS-MTP.basalt` pack retired 2026-12-20, T156/#268.) |
| `qwen3.5-4b` (OPTIONAL) | `ggml-org/Qwen3.5-4B-GGUF` (Q4_K_XL blob) — **not** a Basalt pack; served by llama.cpp via llama-swap (`config/local/llama-swap/swap.yaml`) | Bounded worker capability — agent definitions removed 2026-12-16 (issue #105); capability dormant, router entry preserved; delegation **disabled by default**, owner-controlled (D-012) |
| `qwen3.5-9b` (OPTIONAL) | `unsloth/Qwen3.5-9B-GGUF` UD-Q4_K_XL (imatrix) — **not** a Basalt pack; served by llama.cpp via llama-swap (`config/local/llama-swap/swap.yaml`) | Bounded worker capability — agent definitions removed 2026-12-16 (issue #105); capability dormant, router entry preserved; delegation **disabled by default**, owner-controlled (D-012) |

Basalt-Ada install: `%USERPROFILE%\Basalt-Ada` (source checkout; start with
`start-basalt.ps1`; config `basalt_config.json` v2; docs in `docs\`,
notably `docs\configuration\models.md` for the multi-profile router).

**Perry exception (updated 2026-12-26):** the read-only
`plan` agent is pinned to `vercel/deepseek/deepseek-v4.1-flash-1214` via the
Vercel AI Gateway (owner directive 2026-12-26, T903/#812; previously
`commandcode/z-ai/glm-5.3-flash`, earlier `opencode-go/deepseek-v4.1-flash` and
`opencode-go/kimi-k3.1-pro`) and does not use a Basalt profile. If the Vercel
gateway is unreachable/unavailable, revert `agents.plan.model` to
`basalt/qwen4-local` - a one-line config edit; OpenCode hot-reloads. OpenCode v2 has
no per-agent automatic fallback field; see "Agents".

## Hard rules

1. **Never terminate the Basalt-Ada server processes.** Model switching happens
   only through the API: request another profile and the router swaps automatically
   (the old engine unloads before the new one loads; clients wait through swaps).
   `POST /v1/load` / `POST /v1/unload` exist for pre-swap control.
2. **One model resident at a time** — the router enforces this; never try to run
   two models concurrently, and never reload a pack while another model holds VRAM.
3. **Config changes (profiles) require a controlled server restart** (the config is
   read at start; there is no hot reload). Always coordinate a restart with the
   user; back up `basalt_config.json` first.
4. **Stay on the requested model.** Swapping the ~43 GB Qwen4 pack costs tens of
   seconds; do not switch models mid-task for convenience. Sub-agent parallelism
   uses OpenCode's built-in agents (explore/general) on the session model.
   Bounded worker batches are the controlled exception: llama-swap handoff only,
   under explicit owner authorisation, with yield/dispatch/drain/resume discipline
   (`docs/workflow/bounded-delegation.md`, D-012).
5. Task state and results live outside the server (files, not inference history).
   Failed work is recorded and reported, never silently dropped.

## Agents

**Model policy (owner routing policy 2026-12-26, T903/#812; base policy 2026-12-19, T140/#261): every subagent model is
chosen at dispatch time from the depth chain** (see "Dispatch model policy"
above; depth 1 & 2: free opencode-go rotation → paid model = off-peak
`commandcode/deepseek/deepseek-v4.1-flash` / peak `commandcode/z-ai/glm-5.3-flash`
[gate-decided]; `-Escalation`: the same single paid model; local candidates only
at the chain tail when the tunnel probe succeeds), except the read-only `plan`
(Perry) agent, pinned to `vercel/deepseek/deepseek-v4.1-flash-1214`. Historical: the 2026-12-16 baseline
ran every agent on `basalt/qwen4-local` (Qwen4-35B-A3B GSQ-RCO IQ3_XXS) and
superseded the 2026-12-13 / 2026-12-18 Basalt profile swaps
(`backups\q4-swap-20261213\`, `backups\model-restoration-20261216\`).
`basalt/qwen4-iq3-legacy` is the remaining selectable legacy/rollback profile,
never the default. (The `qwen4-q5-legacy` profile was retired and its
UD-Q5_K_XL pack archived to D: on 2026-12-19.)

- **Build** (implementation, testing, commands), **general** and **explore**
  models come from the dispatch-time chain for the dispatch depth (the
  orchestrator/worker passes `selected_model` explicitly as the subagent
  `model`). Config `agents.*.model` pins are defaults only for unselected
  dispatches — do not treat them as the policy and do not add further fixed
  per-agent model overrides; Perry is the only approved pinned exception.
- **Plan / Perry** (`agents.plan.model` in `opencode.json`): pinned
  `vercel/deepseek/deepseek-v4.1-flash-1214` (Vercel AI Gateway; owner
  directive 2026-12-26, T903/#812, superseding `commandcode/z-ai/glm-5.3-flash`
  and earlier pins). **Fallback:** if the Vercel gateway is
  unreachable or unavailable, set `agents.plan.model` back to
  `basalt/qwen4-local` — a one-line edit; OpenCode hot-reloads config. OpenCode v2
  has no per-agent automatic model fallback field (the config schema defines agent
  `model` as single-valued), so the fallback is applied by the watcher script
  `tools\perry-fallback.ps1` (T058, D-019; probes
  `https://ai-gateway.vercel.sh/v1/models`, rewrites only `agents.plan.model`); the
  manual one-line revert remains the last-resort override.
- **Orchestrator** (`agents\orchestrator.md`): mode all; does not delegate to
  Build/Plan directly. It selects the model for every subagent it dispatches
  from the depth-1 chain and swaps to the next entry on rate limit/failure.
- Sub-agents (explore, general, implementer, verifier, documenter,
  orchestrator-as-subagent): model chosen at dispatch from the depth chain and
  passed explicitly by the caller as the subagent `model`. With no explicit
  model they fall back to the configured agent default pin (a free model).
- `basalt/qwen4-local` remains the historical production baseline and is blocked
  during maintenance; `qwen4-iq3-legacy` is the
  selectable legacy/rollback profile. Pack-specific rollback procedures live
  with the Basalt-Ada documentation.


Only Perry selects a different model; because it is external, ordinary agent usage
still causes no Basalt router model swaps (and Perry does not consume Basalt VRAM).
An existing session may still keep its stored model (reselect the model if a
session was started on another profile).

**Perry (`plan`) external-model exception + automatic Basalt fallback:** trigger `tools\perry-fallback.ps1` when the Vercel AI Gateway is unreachable (rewrites only `agents.plan.model` to `basalt/qwen4-local`; recovers when the gateway returns); see script header for deploy/operate. Manual revert: set `agents.plan.model` to `basalt/qwen4-local`.

- The retired `specialist-light` / `specialist-coder` agents (Ollama-exclusive)
  are in `orchestration\retired\agents\` — do not use or re-point them;
  Ollama no longer exists.
- Other Basalt profiles become selectable in OpenCode via `opencode.json`
  (`providers.basalt.models`); add entries only for profiles that exist in
  `basalt_config.json` and are served (check `GET /v1/models`).

> Bounded delegation: capability dormant/disabled by default; canonical doc docs/workflow/bounded-delegation.md (D-012).

## Execution harness (2026-12-13)

A reusable project execution harness now lives at
`orchestration\harness\` (README there = full protocol):

- **Engine**: `harness.ps1` — per-project task board in `<project>\.harness\`
  (tasks.json + journal.jsonl + evidence\): dependency graph, file-claim
  conflict control, 9-status task lifecycle, verification gating
  (`complete` refused unless every declared verification stage 1–6 is
  resolved with evidence), attempt-limited retry escalation, rendered
  TASKS/PROJECT_STATE/DELIVERABLES. Self-tests: `harness-tests.ps1`
  (run after any engine change; live count machine-checked by `tools\doctor.ps1 -SelfTest` against the README pin).
- **Agents** (`agents\`): `orchestrator` (coordinator, primary), plus
  subagents `implementer` (build/fix/debug), `verifier` (independent
  stages 1-6, never fixes code), `documenter` (evidence-only docs). Subagent
  models are chosen at dispatch time from the depth chain (see "Dispatch model
  policy"; Perry/`plan` is the documented pinned exception).
  Planning role = orchestrator + `explore` (+ Perry).
- **Worktree isolation (2026-12-14):** the global `opencode-worktrees` plugin
  (pinned v0.2.2 in `opencode.json` `plugins`, `isolatedAgents: implementer,
  general, build`) gives coding subagents their own branch + worktree per
  dispatch; read-only/analysis agents (`plan`, `explore`, `verifier`,
  `documenter`) are not isolated. The orchestrator reviews, tests, merges and
  cleans up kept branches; never merges unreviewed work. Full details:
  `orchestration\harness\README.md` ("Worktree isolation" section) and the
  plugin's bundled `worktree-isolation` skill.
- **Loop**: orchestrator dispatches one self-contained brief per ready task
  (subagent depth is read from `experimental.subagent_depth` in the active
  OpenCode config at runtime; default 1 when unset; live config is 2 — a
  top-level worker may sponsor one child level, children cannot spawn),
  routes completed work through an independent verifier, records verdicts,
  integrates in dependency order, and resumes from persisted state after any
  interruption. Model selection: `D:\oc-factory-whip\tools\worker-model-select.ps1 -Depth <1|2>`;
  swap to the next chain model on rate limit/failure. Per-project docs:
  `.harness\{PROJECT,DECISIONS,TEST_RESULTS,CHANGELOG}.md`.
- **Issue titles (global rule, 2026-12-15)**: every GitHub issue for a board
  task carries the task ID as its title prefix (`Tnnn: Category — Description`),
  allocated on the board first and validated with `harness.ps1 issue-map`
  before dispatch. Full spec: harness README "GitHub issue tracking".
- **Owner decisions**: native question tool; full policy docs/workflow/owner-decisions.md.

## GitHub identity and repo workflow (2026-12-14)

- Human owner: **Blueblade11** — repo ownership, settings, product direction, final approval of G7 human-review paths. AI developer/orchestrator: **OscarOcHarness** (git identity `Oscar <oscar.oc.harness@protonmail.com>`).
- New repos are always created under `Blueblade11`, never under `OscarOcHarness`. Oscar's collaborator access to new repos is granted/verified by `tools/grant-new-repo-access.ps1` (baseline-tracked, idempotent; details: `docs/workflow/github-identity.md`).
- Development Git operations (branch, commit, push, PR, issues) run as `OscarOcHarness`. Oscar pushes branches and opens PRs; **merge authority is policy-controlled** (2026-12-14, authorized by Blueblade11): Oscar merges autonomously only when every gate of `docs/workflow/autonomous-merge-policy.md` (G1–G8) passes, via the PR merge API only — never direct push, never bypass flags. G7 human-approval-required paths (`.github/**`, bootstrap/backup/restore/doctor, `config/opencode.json.template`, `agents/**`) need explicit human review/merge. PRs #30–#32 and the policy PR (#34) were explicitly released and merged on 2026-12-14 (follow-up corrections #35/#37); merge authority remains policy-controlled. Any unverifiable gate fails closed (no merge, escalate).
- Both accounts are authenticated locally (gh keyring); Oscar is the active account. Never log tokens/credentials.

## Credential-safe diagnostics

- Never emit credential values (API keys, passwords, tokens, cookies, private keys, connection strings) in responses, terminal output, logs, issues, commits, or evidence.
- No unrestricted dumps of credential-bearing files/configs, raw env dumps, or raw process command lines with inline secrets.
- Use `tools/secret-redaction.ps1` (`Redact-SecretText`, `Redact-SecretObject`, `Redact-ProcessCommandLine`, `Redact-EnvironmentDump`) and policy `docs/workflow/credential-safe-diagnostics.md`.
- Verify credentials via authenticated request success/failure; never print them. Redaction failure = verification failure.

## Quick checks

```powershell
# residency / profile status (never kill anything)
Invoke-RestMethod http://127.0.0.1:8080/v1/models -Headers @{Authorization="Bearer $((Get-Content "$env:LOCALAPPDATA\Basalt-Ada\api-key.txt" -Raw).Trim())"}
# inference smoke (>=64 max_tokens: the reasoning channel can consume tiny budgets)
```
