# DEPENDENCIES — every piece the harness stack needs

Complete inventory of what the OpenCode harness stack depends on, what it is for,
whether it is required, and where it is restored from. Restore channels follow
D-006: source from git, operational state from `tools/backup.ps1` archives,
secrets and runtime **out-of-band**.

> Note: `config/AGENTS.md` contains example machine paths (`C:\Users\Blu\...`).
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
| PowerShell | 5.1 (Windows default) | Runs the harness scripts (`bootstrap.ps1`, `doctor.ps1`, `backup.ps1`, `restore.ps1`, `harness.ps1`) | **Required** | Ships with Windows |
| PowerShell 7 (`pwsh`) | any recent | Engine self-tests are documented via `pwsh harness-tests.ps1` | Optional | Upstream PowerShell installer |
| opencode-worktrees plugin | **v0.2.2 (pinned)** | Worktree isolation for coding subagents (`implementer`, `general`, `build`); bundled `worktree-isolation` skill | **Required** for isolation | GitHub `github:KelpHect/opencode-worktrees#v0.2.2`, declared in the rendered config's `plugins` array; hot-reloads on config change |
| Basalt-Ada | local inference server | Primary inference path for the standard agents; one resident model enforced by its router (and by the llama-swap exclusive group when the router is live) | **Required only for the local inference role** (same-machine deployment; not needed when the endpoint is remote) | **Out-of-band** — NOT in this repo, NOT on GitHub (`C:\Users\<you>\Basalt-Ada`, `start-basalt.ps1`, `basalt_config.json` v2) |
| — profile `swift-qwen4` | `Swift-Qwen4-35B-A3B-Q4_K_XL.basalt` (~43 GB) | Primary model for all standard agents (global default); DFlash2 drafter grafted, spec 8 | Required only for the local inference role | Out-of-band pack copy into `Basalt-Ada\models\` |
| — profile `qwen4-local` | `Qwen4-35B-A3B-UD-Q5_K_XL.basalt` (~43 GB) | Selectable profile; not any agent's default since the 2026-12-13 Q4 swap-in | Optional (selectable) | Out-of-band pack copy |
| llama-swap | v282 | Client-facing model router (`:8090`; Basalt `:8080` direct = recovery) for controlled Qwen4 ↔ worker handoffs; exclusive residency (stop-siblings-first, FIFO). Config: repo `config/local/llama-swap/`; machine-local runtime `C:\Users\<you>\llama-swap\` | Optional (bounded delegation only; **disabled by default**, D-012) | Repo `config/local/llama-swap/` + external binary (never downloaded by the start script) |
| llama.cpp | current | Worker backend: serves the Qwen3.5-4B/9B GGUF worker models (`llama-server.exe`) | Optional (bounded delegation only; disabled by default) | Out-of-band install (`C:\Users\<you>\llama.cpp\`) |
| Qwen3.5-4B / Qwen3.5-9B worker models | `ggml-org/Qwen3.5-4B-GGUF` (Q4_K_XL blob), `unsloth/Qwen3.5-9B-GGUF` UD-Q4_K_XL (imatrix) | Bounded worker capabilities (`agents/worker-4b.md`, `agents/worker-9b.md`; router entries `qwen3.5-4b`/`qwen3.5-9b`) | Optional (bounded delegation only; disabled by default) | Out-of-band GGUF copies under the llama.cpp hub cache |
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
Category A recovery channel. The repo is public (D-011; renamed `oc-factory-whip`,
D-013); GitHub availability is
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

### llama-swap + llama.cpp + Qwen3.5 worker models (optional)
Only needed where the owner enables **bounded delegation** (D-012; disabled by
default). Repo-side artefacts live in `config/local/llama-swap/` (machine-local
by convention); the runtime dir (`C:\Users\<you>\llama-swap\`) and the external
`llama-swap.exe` binary are out-of-band. Worker GGUF models are out-of-band
copies under the llama.cpp hub cache. Exclusive residency holds across both
backends; see `docs/workflow/bounded-delegation.md` and
`config/local/llama-swap/README.md`.

### gh CLI (optional)
Backlog target is the public `oc-factory-whip` repo (renamed 2026-12-15, D-013;
formerly `oc-harness-whip`, D-001/D-011). Current auth has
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

### PowerShell 5.1 / 7
All harness scripts run on Windows PowerShell 5.1. PowerShell 7 (`pwsh`) is
needed only to run the engine self-tests exactly as documented in
`orchestration/harness/README.md` (`pwsh harness-tests.ps1`).

## 3. What is deliberately NOT a dependency

- **Ollama** — removed 2026-12-12; the retired stack and its specialist agents
  live in `orchestration/retired/` as immutable history. The built-in ollama
  provider is disabled in config (`"-opencode.provider.ollama"`).
- **Mandatory model-swap orchestration** — none exists; all standard agents run
  `basalt/swift-qwen4` on Basalt-Ada. An OPTIONAL llama-swap routing layer
  (`config/local/llama-swap/`) exists solely for bounded Qwen3.5 workers
  (disabled by default; D-012) — see the optional rows above.
- **bun** — not installed; only affects running the plugin's own test suite
  upstream (irrelevant here; the plugin is consumed pinned).
- **GitHub** — for local orchestration runtime; see gh CLI row above.
