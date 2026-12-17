# A4 — Coupling checklist (design deliverable)

File-and-line "de-couple here" work list for phases 1–3. Derived from the
read-only audit ([`01-architecture-audit.md`](01-architecture-audit.md)); line
numbers were captured against the repo state at audit time (engine 2.2.3) and may
shift as edits land.

**Rule of thumb:** no file under `factory-core` or `factory-agents` may name a
provider, model, endpoint, or key path after phase 2. All provider/model identity
moves to a **profile** ([`A1-profile-schema.md`](A1-profile-schema.md)) and
adapter modules.

Legend — Phase: **1** = profile renderer, **2** = de-pin agents, **3** = module
split, **Doc** = documentation-only sweep.

---

## 1. `config/opencode.json.template` (→ `factory-config`)

| Lines | Current coupling | Action | Phase |
|---|---|---|---|
| 4 | `"model": "basalt/qwen4-local"` | rendered from `profile.model` (base has `"{{MODEL}}"` or key emitted by renderer) | 1 |
| 5–54 | `providers.basalt` block (name/package/settings + `qwen4-local`, `qwen4-q5-legacy` models; `{{INFERENCE_BASE_URL}}`, `{{API_KEY_FILE}}`) | emitted from `profile.providers` (arbitrary provider keys) | 1 |
| 55–84 | `agents` block with 8 explicit `model` pins (58, 62, 66, 70, 73, 76, 79, 82); `plan` → `opencode-go/kimi-k3.1-pro` (62) | emitted only for agents the profile declares (`profile.agents`); legacy profile declares all 8 for byte-equivalence (A2) | 1 |
| 137–145 | `plugins`: `-opencode.provider.0llama` exclusion + `opencode-worktrees#v0.2.2` | split: worktrees plugin is portable base; provider-estate exclusions go to `optional.plugins`/adapter | 1/3 |
| 146–193 | `mcp.servers.godot-ai` with `{{PYTHONW_PATH}}`/`{{UVX_PATH}}` | `optional.mcp` in profile; `{{VAR}}` substitution | 1 |
| 85–92, 93–133, 134–136 | compaction, 39 permissions, `experimental.subagent_depth` | **portable base — no change** | — |
| 1–3 | `$schema`, `default_agent` | portable base | — |

Portable base after split: `$schema`, `default_agent`, permissions, compaction,
`experimental` (and default plugins list) → `factory-config/template/opencode.json.base.json`.

---

## 2. `config/AGENTS.md` (→ split portable vs adapter/global)

| Lines / section | Current coupling | Action | Phase |
|---|---|---|---|
| 1–18 | title + intro: "Basalt-Ada only", `http://127.0.0.1:8080`, key path, Qwen4 primary, Perry pin | rewrite to provider-agnostic intro; move Basalt specifics to a profile/adapter doc | 1 (text), Doc |
| 20–30 | `## Agent nicknames (personas)` | **portable — keep** in `factory-config` AGENTS.md | — |
| 32–49 | `## Basalt-Ada profiles` table (`qwen4-local`, `qwen4-q5-legacy`, optional `qwen3.5-4b/9b`) + `Basalt-Ada install:` path row | move to **adapter/device-profile documentation** (not the global portable instructions) | 3 |
| 51–66 | `## Hard rules` (never terminate Basalt-Ada; one resident; coordinated restart; stay on requested model; task state outside server) | split: generic orchestration rules (task state, no silent discard, stay on session model) stay; Basalt process/residency rules → Basalt adapter profile notes | 1/3 |
| 71–145 | `## Agents` model baseline: every agent `basalt/qwen4-local`, Perry `opencode-go/kimi-k3.1-pro`, fallback script, pack/display names | replace with the **model-resolution statement** ("models resolve from the active profile"); keep role/step rules generic | 1/2 |
| 147–205 | `## Execution harness` protocol summary, owner decisions, GitHub identity/repo workflow | **portable — keep** in global `factory-config` AGENTS.md | — |
| 202–208 | `## Credential-safe diagnostics` | portable — keep (verify no machine path) | Doc |
| 209–214 | `## Quick checks` Basalt `Invoke-RestMethod http://127.0.0.1:8080…` + `LOCALAPPDATA\Basalt-Ada\api-key.txt` | replace with profile-driven/generic diagnostic; adapter-specific quick check lives with the adapter | 1/3 |

**Split outcome:** portable instructions (personas, harness protocol, owner
decisions, GitHub identity, credential-safe diagnostics) become the
provider-agnostic `AGENTS.md`; Basalt-specific hard rules/profile table/quick
checks become an adapter/profile-local supplement.

---

## 3. `agents/*.md` (→ `factory-agents`)

| File | Line | Current coupling | Action | Phase |
|---|---|---|---|---|
| `agents/orchestrator.md` | 4 | `model: basalt/qwen4-local` | **remove** the `model:` frontmatter key — inherit from OpenCode config/profile | 2 |
| `agents/orchestrator.md` | 2 | description: "Qwen4 orchestrator … on Basalt-Ada (single-server environment)" | neutral description | 2 |
| `agents/orchestrator.md` | 9 | "running on Qwen4 (primary reasoning model, Basalt-Ada)" | neutral wording | 2 |
| `agents/orchestrator.md` | 11–14 | "Basalt-Ada hosts the Qwen4 profiles… one resident model" intro | neutral / reference profile | 2 |
| `agents/orchestrator.md` | 23–29 | rules 1–2: "Never terminate or restart the Basalt-Ada server…" + "swapping the ~43 GB Qwen4 pack…" | move to adapter/profile note; keep generic "stay on session model" rule | 2 |
| `agents/implementer.md` | 4 | `model: basalt/qwen4-local` | remove | 2 |
| `agents/implementer.md` | 10 | "(qwen4-local on Basalt-Ada; see …README.md)" | neutral reference | 2 |
| `agents/implementer.md` | 36 | "Do not touch the Basalt-Ada server or its config" | neutral ("do not touch inference infrastructure") or adapter-scoped | 2 |
| `agents/verifier.md` | 4 | `model: basalt/qwen4-local` | remove | 2 |
| `agents/verifier.md` | 10 | "(qwen4-local on Basalt-Ada; …)" | neutral | 2 |
| `agents/verifier.md` | 56 | "Do not touch the Basalt-Ada server…" | neutral | 2 |
| `agents/documenter.md` | 4 | `model: basalt/qwen4-local` | remove | 2 |
| `agents/documenter.md` | 10 | "(qwen4-local on Basalt-Ada; …)" | neutral | 2 |
| `agents/documenter.md` | 36 | "Do not touch the Basalt-Ada server…" | neutral | 2 |

Add the mechanical boundary check (file 02 §4): **no `model:` key, no
provider/model identifier (`basalt`, `qwen4`, `kimi-k3`, `8080`) in
`factory-agents` / `factory-core` files.**

---

## 4. Tools (`tools/*.ps1`) — neutralize defaults or move to adapter

| File | Lines | Current coupling | Action | Phase |
|---|---|---|---|---|
| `tools/bootstrap.ps1` | 13–14 | header placeholders `{{INFERENCE_BASE_URL}}` default `127.0.0.1:8080/v1`, `{{API_KEY_FILE}}` | render from profile (legacy placeholder aliases retained, A1 §3.1) | 1 |
| `tools/bootstrap.ps1` | 33–34 | `-InferenceBaseUrl` default `'http://127.0.0.1:8080/v1'` | default from profile / `-Profile`; no hardcoded endpoint | 1 |
| `tools/bootstrap.ps1` | 38, 108, 117 | `-ApiKeyFile` / `LOCALAPPDATA\Basalt-Ada\api-key.txt` path; "Basalt-Ada". | key path from profile `vars`; neutral message | 1 |
| `tools/bootstrap.ps1` | 193–201 | `$cfg.providers.basalt.settings.*` mutation | renderer merges `profile.providers` generically; preserve unknown keys (A2 merge rule) | 1 |
| `tools/doctor.ps1` | 36, 74, 271, 289–295, 311, 314, 324, 326, 355 | "Basalt-Ada", `providers.basalt.settings.baseURL`, `Resolve-BasaltKey`, `^basalt/(.+)$`, key path, swift-qwen4 comment | make provider-agnostic: resolve the *profile's* provider/model; generic key resolution; neutral hints | 1/3 |
| `tools/global-pause.ps1` | 11, 89, 93 | `$BasaltUrl = 'http://127.0.0.1:8080'`; `POST $BasaltUrl/v1/unload` | generic `adapter.unload()` (profile-configured; no-op when no adapter) | 3 |
| `tools/global-play.ps1` | 8, 54, 58 | `$BasaltUrl = …`; `POST …/v1/load` | generic `adapter.load()` | 3 |
| `tools/perry-fallback.ps1` | 3, 11–12, 25, 27, 55, 58, 114–115 | "Automatic Basalt-Ada fallback…", defaults `opencode-go/kimi-k3.1-pro` / `basalt/qwen4-local`, probe `opencode.ai/...` | make external/fallback model profile-driven; keep probe optional; or move to an adapter/optional tool | 1/3 |
| `tools/perry-fallback-tests.ps1` | fixture strings | hardcoded model IDs in fixtures | update to profile-driven fixtures when source changes | 1/3 |
| `tools/idle-work-scheduler.ps1` | 11 (and header) | optional Basalt status/models URL probe | profile/adapter probe URL, optional | 3 |
| `tools/idle-work-measure.ps1` | — | no Basalt match found (optional probe only) | verify at implementation; no expected change | — |
| `tools/demo-central-engine.ps1` | — | central-engine demo (engine-agnostic) | portable; keep in `factory-tools` | — |
| `tools/merge-readiness.ps1`, `grant-new-repo-access.ps1`, `backup.ps1`, `restore.ps1` | — | **no inference coupling** (per audit) | leave in `factory-tools` | — |

---

## 5. Adapter moves (optional modules)

| Source | Target adapter | Notes |
|---|---|---|
| `config/local/llama-swap/*` | `factory-adapter-llama-swap` | swap.yaml + basalt-hold/stop scripts + samplers; exclusive residency; opt-in |
| `tools/deepseek-gate/*` | `factory-adapter-deepseek-gate` | gate-config.json + proxy; opt-in |
| `tools/reasoning-language/*` | `factory-adapter-reasoning-language` | benchmark results/scripts; opt-in |
| `tools/deepseek-usage-audit.py` | `factory-adapter-deepseek-gate` (usage audit) | billable-model cost audit; opt-in |

All adapter files contain their own provider-specific paths/URLs **inside the
adapter only** — never imported into `factory-core`/`factory-tools` defaults.

---

## 6. Live-config drift (finding F-13 — reconcile before phase 1 golden test)

- Live `~/.config/opencode/opencode.json` (389 lines) ⊃ repo template (195
  lines): extra providers `llama-local`, `deepseek`; extra MCP `game-dictionary`.
- Action: freeze the live config as the **redacted golden baseline** (A2), and
  make the renderer **merge** (never drop unknown keys). Owner reconciliation
  choice: template = portable minimum, live superset = golden baseline
  (recommended), OR bring the template forward to include the extras.
- Sequence: **before** phase 1 golden test can pass.

## 7. Documentation sweep (non-code)

These carry model/Basalt claims and need a consistency pass after code phases,
not blocking: root `README.md`, `ARCHITECTURE.md`, `INSTALLATION.md`,
`MIGRATION.md`, `DEPENDENCIES.md`, `docs/DECISIONS.md` (append-only — historical
entries preserved; forward entries note supersession by this refactor),
`docs/features/central-engine-design.md`, `docs/workflow/*`, `orchestration/harness/README.md`
(portable protocol text currently mentions `basalt/qwen4-local`), `orchestration/harness/SKILLS.md`.
Also `orchestration/retired/` and `orchestration/state/`: **immutable history, never
rewritten** (exclude from sweep).

## 8. Hygiene noted during audit (non-blocking)

- Engine assertion-count appears as "357/357" in some docs and "371 assertions"
  in the harness README — reconcile to the engine-verified count when next
  touching those docs.
- `tools/idle-work-measure.ps1` had no Basalt grep match; confirm its probe
  configuration at implementation time.

---

## 9. Definition of done for decoupling

- [ ] `grep -riE 'basalt|qwen4|qwen4-local|kimi-k3|127\.0\.0\.1:8080'` over
      `modules/factory-core/**` and `modules/factory-agents/**` returns **zero**
      hits (exceptions: none).
- [ ] `modules/factory-agents/**/*.md` contain no `model:` frontmatter key.
- [ ] All provider/model selection flows through `profile.schema.json`
      (`factory-config`).
- [ ] Adapter directories are the only places naming provider-specific
      endpoints/paths; adapters are optional (install/remove with no core effect).
- [ ] Renderer merge-preservation test passes against a live config that has
      extra providers/MCP (A2 §3).
