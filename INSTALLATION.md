# INSTALLATION — fresh Windows machine

How to bring up the OpenCode harness stack on a new Windows PC from nothing.
The repository (`oc-factory-whip`) is the canonical **source** (D-006); the
deployed copy lives at `~/.config/opencode` (i.e. `C:\Users\<you>\.config\opencode`).
`tools/bootstrap.ps1` is the bridge: it deploys repo → live directory and renders
the config template with machine-specific values.

**Two deployment choices:**

1. **Local inference** — Basalt-Ada runs on the same machine (the original, fully
   supported layout; needs a GPU and the model packs).
2. **Remote inference** — agents point at an inference endpoint hosted on another
   machine; the harness machine then needs no GPU, no Basalt-Ada install and no
   model packs.

The harness control plane is identical in both; only where the inference endpoint
lives differs. Same-machine remains a first-class option — the remote variant only
changes the bootstrap endpoint and which prerequisites you install.

Companion docs: `DEPENDENCIES.md` (what each piece is), `MIGRATION.md` (moving an
existing install), `BACKUP_AND_RECOVERY.md` (operational state),
`docs/workflow/windows-defender-guidance.md` (optional, opt-in Defender tuning
for high-churn build paths).

---

## 1. Prerequisites

### 1.1 Harness (control plane) — required on every machine

| Piece | Version | Required? | Notes |
|---|---|---|---|
| OpenCode | 2.5.1, standalone binary | **Required** | Single inference provider configured below; service listens on `127.0.0.1:28894` by default |
| git | 2.56.x | **Required** | Clone the repo; the worktree-isolation plugin shells out to git |
| PowerShell 7 (`pwsh`) | 7.0+ (any recent) | **Required** | Runs the harness scripts and the engine self-tests (`pwsh harness-tests.ps1`); Windows PowerShell 5.1 is no longer supported or tested |
| Docker Desktop + WSL2 backend | current (Docker Desktop 4.x, WSL2) | **Required** | Container-isolation tier (Phase 4) and factory updates on the laptop; `bootstrap.ps1`/`doctor.ps1` FAIL when absent. Install: https://docs.docker.com/desktop/install/windows-install/ |
| WSL2 | distro installed (`wsl --install`) | **Required** | Backend for Docker Desktop and container isolation; `bootstrap.ps1`/`doctor.ps1` FAIL when absent. Install: https://learn.microsoft.com/windows/wsl/install |
| gh CLI | 2.106.x | Optional | Issues backlog only (D-001); needs `repo` scope, plus `read:project` for Projects v2 |
| Node.js | 20+ (any recent LTS) | Optional | Only for the dashboard builder / JS smoke tests; not required for the harness control plane. Install: https://nodejs.org/ |
| Python 3.12 + uvx + godot-ai 4.5.3 | — | Optional | Only for the godot-ai MCP server (Godot editor bridge) |

### 1.2 Inference runtime — required only for the local/same-machine deployment

| Piece | Version | Required? | Notes |
|---|---|---|---|
| Basalt-Ada | local inference server + model packs | **Required only for the local deployment** | **Not** part of this repo — installed out-of-band (`C:\Users\<you>\Basalt-Ada`, started with `start-basalt.ps1`). See `MIGRATION.md` §3. For remote inference, skip this row and point `bootstrap.ps1 -InferenceBaseUrl` at the remote endpoint (§2.2) |

> **Optional — bounded-delegation worker stack** (llama-swap + llama.cpp +
> Qwen3.5-4B/9B worker models): only for machines where the owner enables
> bounded delegation; **disabled by default** (D-012). Not a required row —
> see `config/local/llama-swap/README.md` and
> `docs/workflow/bounded-delegation.md`.

Git identity must be configured (`git config user.name` / `user.email`) before any
committing agent runs.

## 2. Fresh install — step by step

### 2.1 Clone the repository

```powershell
git clone <repo-url> <repo-root>   # or any path you prefer
```

### 2.2 Deploy + render config

```powershell
pwsh tools/bootstrap.ps1          # preview with -DryRun first
pwsh tools/bootstrap.ps1          # deploy for real
```

`bootstrap.ps1` deploys the Factory modules into `~/.config/opencode`
(`modules/<name>/manifest.json` is the source of truth for the file set and
destinations): `factory-core` → `orchestration/harness/`, `factory-agents` →
`agents/`, `factory-tools` → `tools/`, `factory-config` → `AGENTS.md` +
`orchestration/factory/`, `factory-skills` → `skills/`, `factory-commands` →
`commands/`, `factory-themes` → `themes/` (the optional adapter module under
`factory/` is installed with `-IncludeOptional`). `AGENTS.md` is copied verbatim (no placeholder
substitution; a fresh machine's global instructions file comes from this copy).
It then renders `modules/factory-config/template/opencode.json.template` (the
repo-root `config/opencode.json.template` is a compatibility copy) into the live
`opencode.json`. The template has
four placeholders — you must supply the machine-specific values (category B, see
`MIGRATION.md`):

| Placeholder | Meaning | Typical value |
|---|---|---|
| `{{INFERENCE_BASE_URL}}` | Basalt-Ada provider base URL | `http://127.0.0.1:8080/v1` |
| `{{API_KEY_FILE}}` | Path to the Basalt API key file (referenced as `{file:...}`, never inline) | `C:\Users\<you>\AppData\Local\Basalt-Ada\api-key.txt` |
| `{{PYTHONW_PATH}}` | `pythonw.exe` of the Python 3.12 install (godot-ai MCP launcher) | e.g. `C:\...\Python312\pythonw.exe` |
| `{{UVX_PATH}}` | `uvx.exe` (godot-ai MCP runtime) | e.g. `C:\Users\<you>\.local\bin\uvx.exe` |

After the run, open the rendered `~/.config/opencode/opencode.json` and confirm no
`{{...}}` placeholders remain. Secrets (API key, `service.json`) are **not** in the
repo and never deployed by git — place them out-of-band (see §2.5 and
`BACKUP_AND_RECOVERY.md`).

**Remote inference variant** — if inference is hosted on another machine, pass the
real endpoint URL:

```powershell
pwsh tools/bootstrap.ps1 -InferenceBaseUrl http://<host>:8080/v1
```

`-InferenceBaseUrl` renders `{{INFERENCE_BASE_URL}}` (default
`http://127.0.0.1:8080/v1`). The API key still lives in a file, placed
**out-of-band** at the referenced path — pass `-ApiKeyFile <path>` (or set
`$env:OPENCODE_API_KEY_FILE`) so the rendered config references it as `{file:...}`;
never inline the key, never through the repo. The bootstrap inference probe is
warning-only, so the deploy succeeds even while the remote endpoint is unreachable;
confirm reachability later with `doctor.ps1 -CheckService` (§2.5).

### 2.3 Verify the install

```powershell
pwsh tools/doctor.ps1 -SelfTest
```

`doctor.ps1 -SelfTest` validates the installation (deployed files, rendered config,
placeholders, required paths). On an existing machine, `doctor.ps1 -CompareLive`
additionally compares live files against the repo copies to surface drift.

### 2.4 Plugin loads via config (no restart)

The `opencode-worktrees` plugin (v0.2.2, pinned) is declared in the rendered config's
`plugins` array. Config **hot-reload** is OpenCode core behaviour and was verified in
this stack: the plugin loads on config change without restarting the OpenCode service
(see `docs/reports/20261214-worktree-isolation-verification.md`, check 8). The bundled
`worktree-isolation` skill registers automatically.

Check: after OpenCode starts, dispatch any `implementer`/`general`/`build` subagent —
it must land in its own worktree (`<repo>.worktrees/<agent>-<id>`) on branch
`worktree-<agent>-<id>`, with the main checkout untouched.

### 2.5 First-run checks

**Local checks** — runnable on a clean harness machine even with inference
unavailable (no GPU, no Basalt-Ada needed):

1. **Bootstrap deploy** (§2.2): dependency checks pass and files deploy; the
   inference probe is warning-only, so an unreachable endpoint does not block it.
2. **Doctor self-test**:

   ```powershell
   pwsh tools/doctor.ps1 -SelfTest
   ```

3. **Engine self-tests** (after any engine change, and on fresh install):

   ```powershell
   pwsh <repo>\modules\factory-core\engine\harness-tests.ps1
   ```

   Expect all passed / 0 failed; exits non-zero on failure. The count is
   engine-version-dependent: as of engine 2.2.5 (current `main`, 2026-12-20)
   the suite reports 396 passed / 0 failed. `doctor.ps1 -SelfTest` (§2.3)
   runs the same suite and should agree.

**Inference checks** — require a reachable inference endpoint (local or remote):

1. **Endpoint residency**: `tools\doctor.ps1 -CheckService` probes the endpoint
   configured in the live `opencode.json` (read-only `GET /v1/models`; distinguishes
   service unavailability from model unavailability; never loads/unloads/swaps
   models). On a same-machine install, the direct check is:

   ```powershell
   Invoke-RestMethod http://127.0.0.1:8080/v1/models -Headers @{Authorization="Bearer $((Get-Content "$env:LOCALAPPDATA\Basalt-Ada\api-key.txt" -Raw).Trim())"}
   ```

   Expect `qwen4-local` (the global default) to be listed/resident. **Never** kill or
   restart the server process from this check — it is read-only (hard rule, see
   `config/AGENTS.md`).
2. **Inference smoke**: send a prompt with `max_tokens >= 64` (the reasoning channel
   can consume tiny budgets) against `basalt/qwen4-local`.

### 2.6 Optional: Windows Defender performance

Defender scanning of high-churn build outputs can slow builds. Any exclusion is
opt-in and owner-approved; setup never changes Defender policy automatically.
Measure, inspect, apply and verify with
`docs/workflow/windows-defender-guidance.md` (keep real-time protection on,
never exclude drives, project roots or dependency directories).

## 3. Safe update of an existing install

The repo is source; the live directory is the deployed copy. Updates always flow
repo → live, never the reverse.

1. `git pull` in the repo checkout.
2. **Prerequisite check (install anything missing before updating):** verify the
   machine prerequisites from §1.1 are present, in particular Docker Desktop +
   WSL2 (and Node.js if you run the dashboard builder / JS smoke tests). Install
   any missing piece first; `bootstrap.ps1`/`doctor.ps1` FAIL on a missing
   required prerequisite (Docker/WSL2) and WARN on missing optional ones.
3. `tools/bootstrap.ps1 -Force` — re-deploys and re-renders; backups of existing
   live files are taken automatically.
4. `tools/doctor.ps1 -SelfTest` (add `-CompareLive` to check drift) — must pass
   before you trust the update.
5. Engine self-tests: `pwsh modules\factory-core\engine\harness-tests.ps1` — required
   whenever the engine (`harness.ps1` / `harness-tests.ps1`) changed.

Rules: never edit files under `~/.config/opencode` that came from the repo without
back-porting to the repo first (drift, per D-006); config/plugin changes hot-reload,
so no service restart is needed; Basalt-Ada config changes are a separate,
coordinated, out-of-band matter (see `config/AGENTS.md` hard rules).

## 4. Troubleshooting

| Symptom | First check |
|---|---|
| Agents fail to start | Basalt residency (`/v1/models`, §2.5) and rendered `baseURL`/API key path in live config |
| Subagent not isolated | `opencode-worktrees` entry present in live config `plugins`; plugin is pinned `#v0.2.2` |
| Doctor fails | Re-run `bootstrap.ps1 -Force`; placeholders left unrendered are the usual cause |
| Engine state looks wrong | `harness.ps1 list` / `report` — state is on disk per project; never restore from memory |

## Factory Monitor
Run pwsh modules/factory-monitor/dashboard/launch.ps1. Default board D:\oc-factory-whip\.harness\tasks.json.
