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

The only external-model exception is the read-only `plan` (Perry) agent, pinned to
`opencode-go/kimi-k3.1-pro`; every other agent and the top-level default remain
`basalt/qwen4-local` (see "Agents").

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
| `qwen4-local` | `Qwen4 35B-A3B IQ3_XXS` | `Qwen4-35B-A3B-IQ3_XXS-MTP.basalt` | **Oscar's production inference model** - top-level default `model` + agent pins, restored 2026-12-16 (owner directive); verified IQ3_XXS quantization; MTP drafting, spec 8 |
| `qwen4-q5-legacy` | `Qwen4 35B-A3B UD-Q5_K_XL` | `Qwen4-35B-A3B-UD-Q5_K_XL.basalt` | Selectable legacy/rollback profile; verified UD-Q5_K_XL quantization; MTP + DFlash2 drafting, spec 8 |
| `qwen3.5-4b` (OPTIONAL) | `ggml-org/Qwen3.5-4B-GGUF` (Q4_K_XL blob) — **not** a Basalt pack; served by llama.cpp via llama-swap (`config/local/llama-swap/swap.yaml`) | Bounded worker capability — agent definitions removed 2026-12-16 (issue #105); capability dormant, router entry preserved; delegation **disabled by default**, owner-controlled (D-012) |
| `qwen3.5-9b` (OPTIONAL) | `unsloth/Qwen3.5-9B-GGUF` UD-Q4_K_XL (imatrix) — **not** a Basalt pack; served by llama.cpp via llama-swap (`config/local/llama-swap/swap.yaml`) | Bounded worker capability — agent definitions removed 2026-12-16 (issue #105); capability dormant, router entry preserved; delegation **disabled by default**, owner-controlled (D-012) |

Basalt-Ada install: `%USERPROFILE%\Basalt-Ada` (source checkout; start with
`start-basalt.ps1`; config `basalt_config.json` v2; docs in `docs\`,
notably `docs\configuration\models.md` for the multi-profile router).

**Perry exception (2026-12-17):** the read-only `plan` agent is pinned to the
external managed model `opencode-go/kimi-k3.1-pro` (paid) and does not use a Basalt
profile. If OpenCode Go is unreachable/unavailable, revert `agents.plan.model` to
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

**Model baseline (2026-12-16, owner directive; Perry exception 2026-12-17):
every agent runs on `basalt/qwen4-local` (Qwen4-35B-A3B IQ3_XXS) except the
read-only `plan` (Perry) agent, which is pinned to the external
`opencode-go/kimi-k3.1-pro`.** The 2026-12-16 restoration reverted the 2026-12-13
Q4 swap-in that had standardised every agent on `basalt/swift-qwen4`
(pre-swap configs in `backups\q4-swap-20261213\`; the pre-restoration live
config is archived in `backups\model-restoration-20261216\`). `basalt/qwen4-q5-legacy`
(UD-Q5_K_XL pack, display `Qwen4 35B-A3B UD-Q5_K_XL`) is the selectable
legacy/rollback profile, never the default.

- **Build** (implementation, testing, commands), **general** and **explore** pin
  `model: basalt/qwen4-local` explicitly in `opencode.json` (same as the top-level
  default). Do not add further per-agent `model` overrides; Perry is the only
  approved exception.
- **Plan / Perry** (`agents.plan.model` in `opencode.json`): pinned
  `opencode-go/kimi-k3.1-pro` (external managed provider, paid; owner-approved
  2026-12-17 because Perry is rarely called). **Fallback:** if OpenCode Go is
  unreachable or unavailable, set `agents.plan.model` back to
  `basalt/qwen4-local` — a one-line edit; OpenCode hot-reloads config. OpenCode v2
  has no per-agent automatic model fallback field (the config schema defines agent
  `model` as single-valued), so the fallback is applied by the watcher script
  `tools\perry-fallback.ps1` (T058, D-019) — probe OpenCode Go, rewrite only
  `agents.plan.model`; the manual one-line revert remains the last-resort
  override.
- **Orchestrator** (`agents\orchestrator.md`): pinned `basalt/qwen4-local`,
  mode all; does not delegate to Build/Plan.
- Sub-agents (explore, general, orchestrator-as-subagent) carry no model of their
  own: they inherit the parent session's model — parallel sub-agents never cause
  model swaps.
- `qwen4-local` (Qwen4-35B-A3B IQ3_XXS) remains the default for every agent
  except Perry (2026-12-16, amended 2026-12-17). `qwen4-q5-legacy`
  (Qwen4-35B-A3B UD-Q5_K_XL) is the selectable legacy/rollback profile.
  Pack-specific rollback procedures live with the Basalt-Ada documentation.

Only Perry selects a different model; because it is external, ordinary agent usage
still causes no Basalt router model swaps (and Perry does not consume Basalt VRAM).
An existing session may still keep its stored model (reselect the model if a
session was started on another profile).

**Perry (`plan`) external-model exception + automatic Basalt fallback (D-018,
T058 / issue #115, design record D-019):** the read-only `plan` agent is the one
owner-approved exception — pinned to `opencode-go/kimi-k3.1-pro` (external
managed provider; Perry is rarely called). OpenCode v2 has no per-agent fallback
field (agent `model` is single-valued; an unavailable model fails with `Model
unavailable`), so `tools\perry-fallback.ps1` probes OpenCode Go reachability
(free models-listing GET at `https://opencode.ai/inference/go/v1/models` — no
inference, no keys) and rewrites exactly one field, `agents.plan.model`:
unreachable → `basalt/qwen4-local`; reachable again → `opencode-go/kimi-k3.1-pro`
(auto-recovery; `-HoldFallback` suppresses it). OpenCode hot-reloads the config —
no restart, no Basalt-Ada interaction, no effect on any other agent or the
top-level default; the fallback points Perry at the existing global default, so
single-resident rules are unaffected. Deploy/operate: `-ProbeOnly` diagnoses
(read-only); scheduled-task registration and any live-config deployment are
orchestrator/owner steps documented in the script header — never applied by the
script itself beyond the single field at runtime.

- The retired `specialist-light` / `specialist-coder` agents (Ollama-exclusive)
  are in `orchestration\retired\agents\` — do not use or re-point them;
  Ollama no longer exists.
- Other Basalt profiles become selectable in OpenCode via `opencode.json`
  (`providers.basalt.models`); add entries only for profiles that exist in
  `basalt_config.json` and are served (check `GET /v1/models`).

> **Superseding note (bounded delegation, D-012, 2026-12-14/15):** the record
> above ("every agent runs on `basalt/qwen4-local`") stands for all **standard
> agents** except the documented Perry exception — unchanged. The optional bounded workers (Qwen3.5-4B/9B served by
> llama.cpp via llama-swap, `config/local/llama-swap/`) were later registered
> but their agent definitions were **removed 2026-12-16** (owner directive,
> issue #105) — capability dormant; the llama-swap router entries are
> preserved. Delegation was **disabled by default** and owner-controlled;
> exclusive model residency is preserved (llama-swap exclusive group).
> Canonical doc: `docs/workflow/bounded-delegation.md`; decision:
> `docs/DECISIONS.md` D-012.

## Execution harness (2026-12-13)

A reusable project execution harness now lives at
`orchestration\harness\` (README there = full protocol):

- **Engine**: `harness.ps1` — per-project task board in `<project>\.harness\`
  (tasks.json + journal.jsonl + evidence\): dependency graph, file-claim
  conflict control, 9-status task lifecycle, verification gating
  (`complete` refused unless every declared verification stage 1–6 is
  resolved with evidence), attempt-limited retry escalation, rendered
  TASKS/PROJECT_STATE/DELIVERABLES. Self-tests: `harness-tests.ps1`
  (as of engine 2.2.2 (2026-12-16): 299 passed; run after any engine change -
  the live count is machine-checked by `tools\doctor.ps1 -SelfTest` against the
  README pin; this file's claim is as-of-scoped so it does not re-stale on
  every engine bump).
- **Agents** (`agents\`): `orchestrator` (coordinator, primary), plus
  subagents `implementer` (build/fix/debug), `verifier` (independent
  stages 1–6, never fixes code), `documenter` (evidence-only docs). All
  pinned `basalt/qwen4-local` (Perry/`plan` is the documented external exception).
  Planning role = orchestrator + `explore` (+ Perry).
  (The optional bounded workers were removed 2026-12-16 — owner directive,
  issue #105; historical protocol: `docs/workflow/bounded-delegation.md`.)
- **Worktree isolation (2026-12-14):** the global `opencode-worktrees` plugin
  (pinned v0.2.2 in `opencode.json` `plugins`, `isolatedAgents: implementer,
  general, build`) gives coding subagents their own branch + worktree per
  dispatch; read-only/analysis agents (`plan`, `explore`, `verifier`,
  `documenter`) are not isolated. The orchestrator reviews, tests, merges and
  cleans up kept branches; never merges unreviewed work. Full details:
  `orchestration\harness\README.md` ("Worktree isolation" section) and the
  plugin's bundled `worktree-isolation` skill.
- **Loop**: orchestrator dispatches one self-contained brief per ready task
  (`experimental.subagent_depth` = 1 → subagents cannot spawn children),
  routes completed work through an independent verifier, records verdicts,
  integrates in dependency order, and resumes from persisted state after any
  interruption. Per-project docs: `.harness\{PROJECT,DECISIONS,TEST_RESULTS,CHANGELOG}.md`.
- **Issue titles (global rule, 2026-12-15)**: every GitHub issue for a board
  task carries the task ID as its title prefix (`Tnnn: Category — Description`),
  allocated on the board first and validated with `harness.ps1 issue-map`
  before dispatch. Full spec: harness README "GitHub issue tracking".
- **Owner decisions (2026-12-17, T062/#128)**: decisions that require the owner
  use OpenCode's native `question` tool - a structured prompt (header,
  self-contained question, options with concise descriptions, recommended
  option first, free-form answer always available) raised by the orchestrator;
  never a plain-text question or a silent end-of-turn stall. Subagents return a
  `DECISION-REQUIRED` block that the orchestrator converts into a question
  prompt; answers are recorded in the harness journal / DECISIONS. Full policy:
  `docs/workflow/owner-decisions.md`.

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
