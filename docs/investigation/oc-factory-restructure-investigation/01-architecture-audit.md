# 01 — Current architecture audit & coupling map

Read-only audit of `D:\oc-factory-whip` (GitHub `Blueblade11/oc-factory-whip`).
All claims are cited to source files. Nothing here is implemented.

---

## 1. What Factory is today

Factory is a **project-execution harness for OpenCode v2**:

- **Orchestration engine** — `orchestration/harness/harness.ps1` (version 2.2.3):
  a deterministic PowerShell task-board state machine (25 commands:
  `init, add, list, next, claim, start, impl-done, verify, complete, fail,
  reopen, block, unblock, pause, resume, checkpoint, event, receipt,
  merge-admission, restore, stats, update, reap, report, sync`), with
  verification gating, file-claim conflict control, journal-derived rebuild,
  single-writer lock, and self-tests (`harness-tests.ps1`). Runs on Windows
  PowerShell 5.1 and PowerShell 7.
- **Agent roles** — `agents/{orchestrator,implementer,verifier,documenter}.md`
  (YAML frontmatter + role prompt), plus built-in `build`/`general`/`explore`/`plan`.
- **Skills** — `skills/human-auth/` (ledger-backed authorization gate).
- **Commands** — `commands/pause.md`, `commands/play.md`.
- **Lifecycle tooling** — `tools/` (`bootstrap`, `doctor`, `backup`, `restore`,
  `update` via engine, `merge-readiness`, `grant-new-repo-access`,
  `perry-fallback`, `global-pause`, `global-play`, `idle-work-measure`,
  `idle-work-scheduler`, `demo-central-engine`, plus `deepseek-gate/`,
  `reasoning-language/` auxiliary model-specific tools).
- **Global config** — `config/opencode.json.template` + `config/AGENTS.md`,
  rendered and deployed to `~/.config/opencode/` by `tools/bootstrap.ps1`.

**Deployment model (D-006):** the repo is the canonical *source*; the live
directory `~/.config/opencode/` is the *deployed copy*. `bootstrap.ps1` copies
`agents/*.md`, `config/AGENTS.md`, and the whole `orchestration/` tree, and
renders `config/opencode.json.template` into the live `opencode.json`.

**Central engine (design C001–C005, implemented):** one shared engine instance
serves multiple registered projects. `orchestration/state/projects.json` registry,
`.harness/engine-pin` pins, and `update -Project -Source` perform a safe-boundary,
SHA-256-verified, atomic swap with `*.prev` rollback over a **narrow** file set
(engine files + templates only; never `agents/` or project state).

**Verified vs. accepted:** engine self-tests, config hot-reload, and worktree
isolation are verified. Numerous items are configured/accepted but not verified
(documented in the repo's audit/READMEs). This investigation does not re-verify.

---

## 2. Coupling map — where inference identity is welded into orchestration

This is the central audit finding: **three layers hardcode a concrete
inference backend/model**, contradicting the "provider- and model-agnostic"
requirement.

### 2.1 Config template — `config/opencode.json.template`

| Line(s) | Coupling |
|---|---|
| `"model": "basalt/qwen4-local"` | top-level default model pinned to a Basalt profile |
| `providers.basalt` block | Basalt-named provider; `baseURL: {{INFERENCE_BASE_URL}}`, `apiKey: {file:{{API_KEY_FILE}}}`; two Basalt model definitions (`qwen4-local`, `qwen4-q5-legacy`) with 262144-context / 65536-output limits |
| `agents.*.model` | **every** agent pins `basalt/qwen4-local` (`build`, `general`, `explore`, `implementer`, `verifier`, `documenter`, `orchestrator`); `plan` pins `opencode-go/kimi-k3.1-pro` |
| `mcp.servers.godot-ai` | optional MCP launched via `{{PYTHONW_PATH}}` / `{{UVX_PATH}}` (Godot editor bridge) |
| `plugins` | `-opencode.provider.ollama`, plus `github:KelpHect/opencode-worktrees#v0.2.2` with `isolatedAgents: [implementer, general, build]` |
| `permissions` | 39 `ask` rules (secret reads, destructive shell) — **provider-agnostic, portable** |
| `compaction` | `auto`, `background`, `buffer 30%`, `keep.tokens 15000` — **provider-agnostic** |
| `experimental.subagent_depth` | `1` — **portable** |

Template placeholders rendered by `bootstrap.ps1` (4 total):
`{{INFERENCE_BASE_URL}}`, `{{API_KEY_FILE}}`, `{{PYTHONW_PATH}}`, `{{UVX_PATH}}`.

### 2.2 Global instructions — `config/AGENTS.md`

Contains Basalt-Ada hard rules (never terminate the server; one model resident;
coordinated restart for config changes), a Basalt profile table
(`qwen4-local`, `qwen4-q5-legacy`, optional `qwen3.5-4b/9b`), the key-file path
`%USERPROFILE%\AppData\Local\Basalt-Ada\api-key.txt`, and the model baseline
("every agent runs `basalt/qwen4-local` except `plan`"). Also carries the
portable harness protocol summary, personas (Oscar/Perry/Bob), owner-decision
policy, and GitHub identity rules — these parts **are portable** and should move
into a provider-agnostic global instructions module; the Basalt-specific hard
rules belong in an adapter/profile.

### 2.3 Agent definitions — `agents/*.md`

| Agent | Frontmatter | Prose coupling |
|---|---|---|
| `orchestrator.md` | `model: basalt/qwen4-local` | "running on Qwen4 (primary reasoning model, Basalt-Ada)", Basalt hard rules, cost discipline for external (DeepSeek) model |
| `implementer.md` | `model: basalt/qwen4-local` | "(qwen4-local on Basalt-Ada; …)", "do not touch the Basalt-Ada server" |
| `verifier.md` | `model: basalt/qwen4-local` | same |
| `documenter.md` | `model: basalt/qwen4-local` | same |

The *role prompts themselves* (verification stages, handoff format, evidence
rules, owner-decision escalation) are portable. The coupling is the `model:`
pin and the Basalt prose.

### 2.4 Lifecycle tooling defaults

| Tool | Coupling |
|---|---|
| `tools/bootstrap.ps1` | default `-InferenceBaseUrl 'http://127.0.0.1:8080/v1'`; key-file default `$env:LOCALAPPDATA\Basalt-Ada\api-key.txt`; renders `providers.basalt.settings.*`; scaffolds `agents/`, `AGENTS.md`, whole `orchestration/` tree verbatim |
| `tools/doctor.ps1` | `-CheckService` reads `providers.basalt.settings.baseURL`, `Resolve-BasaltKey`, key-file path, parses configured model prefix `^basalt/(.+)$`; `-CheckCompaction` correlates default model output limit |
| `tools/global-pause.ps1` / `global-play.ps1` | `$BasaltUrl = 'http://127.0.0.1:8080'`; `POST /v1/unload` / `POST /v1/load`; "unloads the production model" / "restore inference via Basalt lifecycle" |
| `tools/idle-work-measure.ps1` / `idle-work-scheduler.ps1` | Basalt status/models URL probe (optional) |
| `tools/perry-fallback.ps1` (+ tests) | hardcoded `-ExternalModel 'opencode-go/kimi-k3.1-pro'`, `-FallbackModel 'basalt/qwen4-local'`; probes `https://opencode.ai/inference/go/v1/models` |

### 2.5 Backend adapters (already optional/isolated)

- `config/local/llama-swap/` — llama-swap router + Basalt hold adapter, llama.cpp
  worker backends, exclusive-residency scripts (bounded delegation, **disabled by
  default**, D-012, worker defs removed 2026-12-16).
- `tools/deepseek-gate/` — DeepSeek proxy/gate (`gate-config.json`, listen host).
- `tools/reasoning-language/` — benchmark results for Qwen4/swift-qwen4 packs.

These are already provider-specific and are kept separate — they become
opt-in adapter modules under the design.

---

## 3. What is already inference-agnostic (the anchor of the refactor)

1. **`harness.ps1` engine** — a pure file/state machine; depends only on
   PowerShell and git (worktrees). Its `init -HealthUrl` is a generic HTTP probe
   (any HTTP answer = "up"). No Basalt/model coupling.
2. **Central-engine lifecycle** — version, `engine-pin`, registry, atomic
   `update`, rollback, journal rebuild. A proven pattern to generalize.
3. **Backup/restore** (`tools/backup.ps1` / `restore.ps1`) — operate on
   operational state; no Basalt coupling found.
4. **D-006 category model** — A source / B machine config / C state / D runtime.
5. **No mandatory third-party dependencies** — only OpenCode + git +
   PowerShell 5.1. Basalt/GPU is already scoped as the optional "local inference
   role"; remote inference is already a first-class option (`-InferenceBaseUrl`).

---

## 4. Requirement-by-requirement gap analysis

| Requirement | Current state | Gap |
|---|---|---|
| Works on any OpenCode device, no specific backend/model | config + agents pin `basalt/qwen4-local` / `opencode-go/kimi-k3.1-pro` | provider/model identity hardcoded in 3 layers |
| Separate orchestration from inference infrastructure | partially — engine is clean, but tools/config/agents mix concerns | no module boundary; lifecycle tools carry Basalt defaults |
| Inference-provider and model agnostic | not achieved | needs a profile abstraction |
| No mandatory dependencies | already largely true | keep adapters opt-in; make tooling defaults neutral |
| Clearly separate global and project configs | global only (`~/.config/opencode`); project gets `.harness/` only | no project-level Factory install/config |
| Project installations self-contained | does not exist | needs project install (vendored/pinned engine + local profile) |
| Modular components with independent install/update/uninstall | only the engine has an update path; everything else deploys as one blob via bootstrap | needs per-module manifests + lifecycle |
| Preserve existing OpenCode configs and project files | bootstrap already refuses to clobber without `-Force` + backup | generalize preservation guarantee to every module op |
| Support different configurations across multiple devices | profile placeholders exist but are Basalt-shaped | needs portable, device-specific profiles |

---

## 5. Notable audit observations (documentation-level)

- The repo docs contain minor internal inconsistencies (e.g. engine
  assertion count appears as "357/357" and "371 assertions" in different
  documents). Flagged as a hygiene item for the refactor; not a functional defect.
- The engine's `update` file set is deliberately *narrow* (engine files +
  templates only) — the refactor generalizes this, it does not widen it.
- `orchestration/retired/` and `orchestration/state/` are immutable history
  (retired stack / campaign records) and must not be re-pointed or altered.

## Canonical records
- [`DECISIONS.md`](DECISIONS.md), [`HANDOVER.md`](HANDOVER.md),
  [`07-findings-index.md`](07-findings-index.md), [`README.md`](README.md)
- Repo decisions: `.harness/DECISIONS.md`, [`../../DECISIONS.md`](../../DECISIONS.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues
