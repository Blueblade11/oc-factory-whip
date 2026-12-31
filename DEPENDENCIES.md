# DEPENDENCIES — every piece the harness stack needs

Complete inventory of what the OpenCode harness stack depends on, what it is for,
whether it is required, and where it is restored from. Restore channels follow
D-006: source from git, operational state from `tools/backup.ps1` archives,
secrets and runtime **out-of-band**.

> Note: `config/AGENTS.md` contains example machine paths (`%USERPROFILE%\...`).
> Those are **documentation only** — they illustrate the original machine's
> layout and are not authoritative configuration. Machine-specific values are
> the four template placeholders rendered by `tools/bootstrap.ps1`
> (`{{INFERENCE_BASE_URL}}`, `{{API_KEY_FILE}}`, `{{PYTHONW_PATH}}`,
> `{{UVX_PATH}}`).

---

## 1. Dependency table

| Name | Version | Purpose | Required? | Restore source |
|---|---|---|---|---|
| OpenCode | 2.5.1 (standalone binary) | Agent runtime; hosts config, agents, plugins, MCP; service on `127.0.0.1:28894` by default | **Required** | Upstream OpenCode install (standalone binary) |
| git | 2.56.x | Repo clone/pull/commit; the worktree-isolation plugin shells out to git | **Required** | Package manager / upstream git installer |
| PowerShell 7 (`pwsh`) | 7.0+ (any recent) | Runs the harness scripts (`bootstrap.ps1`, `doctor.ps1`, `backup.ps1`, `restore.ps1`, `harness.ps1`) and the engine self-tests (`pwsh harness-tests.ps1`) | **Required** | Upstream PowerShell installer |
| Docker Desktop + WSL2 backend | current (Docker Desktop 4.x) | Container-isolation tier (Phase 4) and factory updates on the laptop; `bootstrap.ps1`/`doctor.ps1` FAIL when absent | **Required** | Docker Desktop installer with the WSL2 backend (https://docs.docker.com/desktop/install/windows-install/) |
| WSL2 | distro installed (`wsl --install`) | Backend for Docker Desktop and container isolation; `bootstrap.ps1`/`doctor.ps1` FAIL when absent | **Required** | `wsl --install` (https://learn.microsoft.com/windows/wsl/install) |
| Node.js | 20+ (any recent LTS) | Dashboard builder / JS smoke tests only | Optional | Upstream Node.js installer (https://nodejs.org/) |
| opencode-worktrees plugin | **v0.2.2 (pinned)** | Worktree isolation for coding subagents (`implementer`, `general`, `build`); bundled `worktree-isolation` skill | **Required** for isolation | GitHub `github:KelpHect/opencode-worktrees#v0.2.2`, declared in the rendered config's `plugins` array; hot-reloads on config change |
| Basalt-Ada | local inference server | Single inference path for **all** agents; one resident model enforced by its router | **Required only for the local inference role** (same-machine deployment; not needed when the endpoint is remote) | **Out-of-band** — NOT in this repo, NOT on GitHub (`C:\Users\<you>\Basalt-Ada`, `start-basalt.ps1`, `basalt_config.json` v2) |
| — profile `qwen4-local` | `Qwen4-35B-A3B-IQ3_XXS-MTP-DFlash2.basalt` (~28 GiB) | Production default for every OpenCode agent except Perry (global default); IQ3_XXS experts + DFlash 2 drafter, spec 8, kv int8, 262144 context. OpenCode display name: `Qwen4 IQ3_XXS (bartowski)`. (Retired pack `Qwen4-35B-A3B-IQ3_XXS-MTP.basalt`, T156/#268.) | Required only for the local inference role | Out-of-band pack copy into `Basalt-Ada\models\` |
| — profile `qwen4-q5-legacy` | `Qwen4-35B-A3B-UD-Q5_K_XL.basalt` (~43 GiB) | Selectable legacy/rollback profile; verified UD-Q5_K_XL quantization; MTP + DFlash2 drafting, spec 8. OpenCode display name: `Qwen4 35B-A3B UD-Q5_K_XL`. | Optional (selectable legacy/fallback) | Out-of-band pack copy into `Basalt-Ada\models\` |
| GPU drivers | current NVIDIA stack | VRAM for the resident model pack | Required only for the local inference role | Vendor installer / package manager |
| gh CLI | 2.106.x | GitHub Issues backlog (D-001); needs `repo` scope, plus `read:project` for Projects v2 | Optional | Upstream gh installer + `gh auth login` (keyring) |
| Python | 3.12 | godot-ai MCP host (via `pythonw` launcher wrapper in config) | Optional | Upstream Python installer; path is machine-specific (`{{PYTHONW_PATH}}`) |
| uvx | any recent | Isolated runtime for godot-ai MCP (`uvx --isolated ... godot-ai==4.5.3`) | Optional | Upstream uv install; path is machine-specific (`{{UVX_PATH}}`) |
| godot-ai | 4.5.3 (pinned via `--exclude-newer 2026-12-07`) | Godot editor bridge MCP (ports 8000/9500; 47 tools observed) | Optional | PyPI, fetched by uvx at MCP startup |

> Remote-inference note (issue #33): when the inference endpoint is hosted on
> another machine, the harness control plane needs no GPU and no Basalt-Ada — the
> Basalt-Ada, model-pack and GPU-driver rows above are required only for the
> local/same-machine inference role. The A–D category model (`MIGRATION.md` §1)
> already supports this split.

## 2. Notes per dependency

### OpenCode 2.5.1 (standalone)
The runtime everything else plugs into. Config is a single global
`opencode.json` at `~/.config/opencode` (rendered from the repo template); agent
definitions live in `agents/*.md`. Config **hot-reload** applies to plugins —
no service restart needed for config/plugin changes (verified behaviour of this
stack; see `docs/reports/20261214-worktree-isolation-verification.md`).

### git 2.56.x
Category A recovery channel. The repo is private (D-001); GitHub availability is
never a hard dependency for *local orchestration*, but it is required for cloning
on a new machine and for pulling updates.

### opencode-worktrees v0.2.2 (pinned)
Pinned deliberately: the version is declared with `#v0.2.2` in the config
template's `plugins` array, so deploys always resolve that exact tag. Isolation
behaviour and its limitations (fixed branch naming, pattern-based enforcement,
Windows leftover directories) are documented in `orchestration/harness/README.md`
and the verification record. A reference clone of the plugin source may exist
under `orchestration/vendor/` — audit-only, never loaded.

### Basalt-Ada (inference server + packs)
The single point of inference failure for the whole stack. Hard rules
(`config/AGENTS.md`): never terminate the server processes; one model resident
at a time; config (profile) changes require a coordinated, backed-up restart.
Model packs are ~43 GB each — never committed, never in backup archives; they
move out-of-band only (`MIGRATION.md` §3).

### gh CLI (optional)
Backlog target is the public `oc-factory-whip` repo (D-001; renamed+published 2026-12-14, D-011). Current auth has
`repo` scope; Projects v2 additionally needs `read:project`
(`gh auth refresh -s read:project` — user action). Until then Issues are the
backlog and Projects is deferred.

### Python 3.12 + uvx + godot-ai 4.5.3 (optional)
Only needed for the godot-ai MCP server (Godot editor work). The config launches
it through `{{PYTHONW_PATH}}` → `{{UVX_PATH}}` with strict isolation flags
(`--isolated --no-config --no-env-file ...`, pinned via `--exclude-newer`).
Both paths are machine-specific; re-render them via `tools/bootstrap.ps1` on a
new machine. If you do not use Godot, the MCP entry can be omitted — nothing in
the harness core depends on it.

### PowerShell 7
All harness scripts and the engine self-tests require PowerShell 7 (`pwsh`),
as documented in `orchestration/harness/README.md` (`pwsh harness-tests.ps1`).
Windows PowerShell 5.1 is no longer supported or tested.

### Docker Desktop + WSL2 backend (required)
Owner directive 2026-12-29: Docker must be installed on a machine when updating
the Factory there. WSL2 is the Docker Desktop backend on Windows. Both are
checked by `bootstrap.ps1` and `doctor.ps1`; a missing `docker` or `wsl` on PATH
is a FAIL with an install link. Consumers: the container-isolation tier
(`docs/workflow/container-isolation.md`, Phase 4; admin-gated, owner-approved)
and the Factory update path (`INSTALLATION.md` §3). Install Docker Desktop with
the WSL2 backend and a WSL2 distro (`wsl --install`).

### Node.js (optional)
Only the dashboard builder and JS smoke tests shell out to `node`; the harness
control plane never needs it. `bootstrap.ps1`/`doctor.ps1` WARN (not FAIL) when
`node` is absent.

## 3. What is deliberately NOT a dependency

- **Ollama** — removed 2026-12-12; the retired stack and its specialist agents
  live in `orchestration/retired/` as immutable history. The built-in ollama
  provider is disabled in config (`"-opencode.provider.ollama"`).
- **Model-swap orchestration** — none exists; every agent except `plan` (Perry)
  runs `basalt/qwen4-local` on the single local server (Perry uses the external
  `opencode-go/kimi-k3.1-pro`, fallback `basalt/qwen4-local`).
- **bun** — not installed; only affects running the plugin's own test suite
  upstream (irrelevant here; the plugin is consumed pinned).
- **GitHub** — for local orchestration runtime; see gh CLI row above.
