# MIGRATION — moving the harness to a new Windows PC

This document describes how to move the whole OpenCode harness stack from one
Windows machine to another. The governing model is D-006 (repository
boundaries): the repo is the canonical **source**; the live install is a
**deployed copy**; persistent operational state travels through backups; runtime
dependencies are restored **out-of-band**.

---

## 1. The four categories (D-006)

| Category | What it is | Where it lives | How it moves |
|---|---|---|---|
| **A — Version-controlled source** | Agent definitions, harness engine + templates + self-tests, orchestration docs, audit/verification reports, config **templates** | This repo (`oc-factory-whip`) | `git clone` / `git pull` from GitHub |
| **B — Machine-specific config** | Rendered template values, environment, hardware paths | Rendered `opencode.json` at `~/.config/opencode`, env vars | Re-render via `tools/bootstrap.ps1` with the new machine's values |
| **C — Persistent operational state** | `.harness/` task boards (per project), `orchestration/state/` campaign records | Project directories + `orchestration/state/` | `tools/backup.ps1` → archive → `tools/restore.ps1` (never via git — `.gitignore` excludes these) |
| **D — Runtime dependencies** | Basalt-Ada inference server + model packs (~43 GB per profile), GPU drivers, Python/uvx for godot-ai MCP | `C:\Users\<you>\Basalt-Ada`, system installs | **Out-of-band only** — never via GitHub |

## 2. What never moves through the repo

- Secrets and credentials (API keys, `service.json`, `*.pem`, `*.key`, ssh keys) —
  excluded by `.gitignore` and by `backup.ps1` by default.
- `.harness/` task state and `orchestration/state/` — category C, backup-only.
- Model packs and runtime artefacts (category D) — ~43 GB per profile; restored
  out-of-band, never committed, never zipped into the ops backup.

## 3. Restore the runtime OUT-OF-BAND (category D) — same-machine path

This is the combined **same-machine** migration path: inference is restored on the
target machine itself. If inference will instead be hosted on another machine,
skip the GPU/Basalt-Ada/pack steps below and point the harness at the remote
endpoint instead (`INSTALLATION.md` §2.2, remote variant); categories A–C move
unchanged either way.

Do this **before** touching the repo, so inference is available the moment the
harness comes up.

1. **GPU drivers**: install the current NVIDIA driver stack on the new machine.
2. **Basalt-Ada install**: copy/restore the Basalt-Ada installation
   (`C:\Users\<you>\Basalt-Ada`: source checkout, `start-basalt.ps1`,
   `basalt_config.json` v2, its `docs\`) by your usual file-transfer method.
   This is **not** part of `oc-factory-whip` and is not on GitHub.
3. **Model packs**: restore the profile packs into
   `C:\Users\<you>\Basalt-Ada\models\`:
   - `Qwen4-35B-A3B-IQ3_XXS-MTP-DFlash2.basalt` (alias `qwen4-local`, the global default;
     OpenCode display name `Qwen4 IQ3_XXS (bartowski)`; DFlash 2 drafting, spec 8)
   - `Qwen4-35B-A3B-UD-Q5_K_XL.basalt` (alias `qwen4-q5-legacy`, selectable
     legacy/rollback profile; OpenCode display name `Qwen4 35B-A3B UD-Q5_K_XL`;
     MTP + DFlash2 drafting, spec 8)

   These packs are tens of GB - copy them directly; do not attempt to ship them through git.

   **Optional — bounded-delegation worker stack** (only if the owner enables
   delegation; **disabled by default**, D-012): install llama.cpp, restore the
   Qwen3.5-4B/9B worker GGUF models, and use the repo's
   `config/local/llama-swap/` (swap.yaml + scripts) to set up the llama-swap
   runtime dir. See `docs/workflow/bounded-delegation.md` and
   `config/local/llama-swap/README.md`.
4. **Start the server** with `start-basalt.ps1` and confirm residency:

   ```powershell
   Invoke-RestMethod http://127.0.0.1:8080/v1/models -Headers @{Authorization="Bearer $((Get-Content "$env:LOCALAPPDATA\Basalt-Ada\api-key.txt" -Raw).Trim())"}
   ```

   Hard rules (see `config/AGENTS.md`): never terminate the server process; one
   model resident at a time; config changes need a coordinated restart.

## 4. Step-by-step move to a new Windows PC (combined same-machine path)

Steps 4.1–4.2 below assume inference is restored on the new machine (§3). With a
remote inference endpoint, replace §3's runtime restore with the remote endpoint
configuration; the category A–C steps are unchanged.

### 4.1 On the OLD machine (collect)

1. Run a fresh backup of operational state (category C):

   ```powershell
   <repo>\tools\backup.ps1 -Destination <dir>
   ```

   Secrets are excluded by default; move them **out-of-band** (secure transfer of
   the Basalt API key file and `service.json`, by your own secure channel —
   never through the repo, never through the backup archive).
2. Note the machine-specific config values you will re-supply: inference base
   URL, API key file path, `pythonw`/`uvx` paths (if godot-ai MCP is used).
3. Copy the backup archive to the new machine (or your transfer medium).

### 4.2 On the NEW machine (build)

1. **Prerequisites**: OpenCode 2.5.1 (standalone), git 2.56.x, PowerShell 7
   (`pwsh`; Windows PowerShell 5.1 is no longer supported). See `DEPENDENCIES.md`.

   > **PowerShell 7 required (#489):** Windows PowerShell 5.1 is no longer
   > supported or tested. Install PowerShell 7 (`pwsh`) before running
   > `bootstrap.ps1` or the harness on the new machine.
2. **Restore the runtime out-of-band** — follow §3 first.
3. **Clone the repo** (category A):

   ```powershell
   git clone <repo-url> <path>\oc-factory-whip
   ```

4. **Deploy + render config** (category B):

   ```powershell
   <path>\oc-factory-whip\tools\bootstrap.ps1          # -DryRun to preview
   ```

   Supply the new machine's values for the four template placeholders
   (`{{INFERENCE_BASE_URL}}`, `{{API_KEY_FILE}}`, `{{PYTHONW_PATH}}`,
   `{{UVX_PATH}}`). Confirm no placeholders remain in the rendered
   `~/.config/opencode/opencode.json`.
5. **Place secrets out-of-band** at the paths the rendered config references.
6. **Restore operational state** (category C) — for each project that had a
   `.harness/` board, and for `orchestration/state/`:

   ```powershell
   <path>\oc-factory-whip\tools\restore.ps1 -Archive <zip> -Target <dir>
   ```

   `restore.ps1` takes a pre-backup of the target before restoring. Layout note
   (audit D8): `-ExtraPaths` captures restore under `<Target>\extras\<leaf>\...`
   — move `extras\` content into place (e.g. `extras\.harness` → `<project>\.harness`)
   and verify with the engine before continuing.
7. **Verify**:

   ```powershell
   <path>\oc-factory-whip\tools\doctor.ps1 -SelfTest
   pwsh <path>\oc-factory-whip\orchestration\harness\harness-tests.ps1
   ```

   Engine self-tests must report 161 passed / 0 failed.
8. **Smoke**: model residency check (§3.4) and an inference smoke with
   `max_tokens >= 64`.
9. **Optional**: gh CLI re-authentication (`repo` scope; `read:project` for
   Projects v2 — D-001). GitHub availability is never a hard dependency for
   local orchestration.

## 5. Rollback plan

If the new machine misbehaves and you must return to the old one:

1. **Do not destroy the old machine's state** until the new install is proven
   (doctor passes, self-tests pass, residency confirmed, a harness run completes).
2. Rollback = resume work on the old machine exactly as before: its live install
   and `.harness/` state are untouched by the migration.
3. If state diverged on the new machine (tasks progressed there), re-run
   `tools/backup.ps1` on the new machine and restore that archive on the old one
   with `tools/restore.ps1 -Archive <zip> -Target <dir>`; the pre-backup makes the
   restore itself reversible.
4. Source (category A) is symmetric: both machines see the same commits via
   GitHub; nothing to roll back there.
5. Runtime (category D) does not need rollback — the old machine's Basalt-Ada
   install is intact and was never touched by this procedure.

## 6. What is explicitly NOT migrated by this procedure

- Basalt-Ada config/profile edits (those need a coordinated server restart; see
  `config/AGENTS.md` hard rules).
- Retired-stack artefacts (`orchestration/retired/`, historic `orchestration/state/`
  records) travel only if you choose to copy `orchestration/state/` via backup;
  retired artefacts in the repo are immutable history and need no migration.
- Application repositories (e.g. Artist-Alley-Inventory) — separate repos, each
  with its own project config and `.harness/` state; back them up per-project.
