# BACKUP_AND_RECOVERY — operational state protection

What to back up, what never to back up, and how to recover from each failure mode.
Governing rule (D-006): **backups of operational state are the job of
`tools/backup.ps1`, never git.** The repo carries only version-controlled source
(category A); `.harness/` task state, `orchestration/state/`, and all secrets are
excluded from git by `.gitignore`.

---

## 1. What `backup.ps1` covers / excludes

Invocation (contract):

```powershell
<repo>\tools\backup.ps1 -Destination <dir>
```

Creates a zip of the **persistent operational state (category C)** at `<dir>`:

**Covered (by default):**
- `orchestration/state/` - validation-campaign records and recovery artefacts.

**Not covered by default (explicit opt-in required):**
- Per-project `.harness/` directories (`tasks.json`, `journal.jsonl`, `evidence\`,
  rendered docs) enter the archive **only** via `-ExtraPaths` pointing at each
  project dir — audit D7; include them explicitly for any project you care about.

**Excluded (by default) — never in the archive:**
- Credentials and secrets: Basalt API key file, `service.json`, `*.pem`, `*.key`,
  ssh keys, `.env` files. These travel **out-of-band only** (secure copy by your
  own channel); see §5.
- Category A (source) — it lives in git; cloning restores it.
- Category D (runtime): model packs (~43 GB each), Basalt-Ada install, drivers,
  Python/uvx — restored out-of-band, never zipped.
- `*.bak` history and `backups/` directories (kept on-machine by convention).

**Opt-in secrets:** `-IncludeSecrets` exists for deliberate single-machine moves;
it emits a **warning** and puts secrets in the archive. Do not use it for archives
that will leave the machine or sit on shared storage.

## 2. Suggested cadence

| Trigger | Action |
|---|---|
| Before any risky operation (engine change, config change, big campaign) | `backup.ps1 -Destination <dir>` |
| End of each work session with task-board mutations | lightweight backup |
| Weekly, as long as projects are active | backup |
| Before OS reinstall / machine swap | backup + out-of-band secret copy (full migration, see `MIGRATION.md`) |

Keep more than one archive (dated `<dir>`s); do not overwrite the only copy.
Store archives off the machine if the machine is the risk.

## 3. Restore procedures per failure mode

Invocation (contract):

```powershell
<repo>\tools\restore.ps1 -Archive <zip> -Target <dir>
```

`restore.ps1` takes a **pre-backup** of the target before restoring, so a restore
is itself reversible.

### 3.1 Lost config (live `~/.config/opencode` damaged)

Config is machine-rendered, not archived — rebuild it:

1. `git pull` in the repo (source may have moved on).
2. `tools/bootstrap.ps1 -Force` — re-deploys and re-renders; existing live files
   are backed up automatically.
3. Re-place secrets out-of-band (they are not in the repo or the archive).
4. `tools/doctor.ps1 -SelfTest` (add `-CompareLive`) to validate.

### 3.2 Lost task state (a project's `.harness/` damaged/deleted)

1. `tools/restore.ps1 -Archive <zip> -Target <project-dir>` - restores archive
   content for that project. **Layout note (audit D8):** items captured via
   `-ExtraPaths` restore under `<Target>\extras\<leaf>\...`, NOT directly as
   `.harness\` — move the `extras\` content into place (e.g. `extras\.harness`
   → `<project>\.harness`) and verify with the engine before continuing.
2. Verify with the engine: `harness.ps1 list` and `harness.ps1 report` inside the
   project — state on disk is the source of truth; continue from it, never from
   memory or chat history.
3. If no archive covers the loss, the board is gone: re-init and re-add tasks;
   check `orchestration/state/` records for partial evidence.

### 3.3 Lost machine

Full migration procedure — see `MIGRATION.md` §4. Short version: runtime +
secrets out-of-band → clone repo → `bootstrap.ps1` → `restore.ps1` per project →
`doctor.ps1 -SelfTest` + engine self-tests → residency smoke.

### 3.4 Lost `orchestration/state/` (campaign records)

Same as §3.2 but `-Target` the orchestration root:
`tools/restore.ps1 -Archive <zip> -Target <dir>` where `<dir>` contains the
restored `orchestration/state/`.

## 4. Verification after restore

Always, after any restore or rebuild:

```powershell
<repo>\tools\doctor.ps1 -SelfTest
```

plus, when engine files changed:

```powershell
pwsh <repo>\orchestration\harness\harness-tests.ps1   # expect 139 passed / 0 failed
```

plus the inference smoke (model residency via Basalt `GET /v1/models` with the
API key header; see `config/AGENTS.md` quick checks).

## 5. Secrets travel out-of-band

The archive deliberately contains **no** credentials. When moving machines or
rebuilding:

- Basalt API key file → copy securely to the new location the rendered config's
  `{{API_KEY_FILE}}` points at (e.g.
  `C:\Users\<you>\AppData\Local\Basalt-Ada\api-key.txt`).
- `service.json` (background-service password) → re-create or copy securely.
- Never commit, never paste into issues/docs, never put in the backup archive
  unless you explicitly accept `-IncludeSecrets`'s warning on a local move.

## 6. Operational state vs source — who recovers what

| Lost | Recover via |
|---|---|
| Repo working tree / commits | `git pull` (GitHub is the canonical source; local ops never hard-depend on it, but recovery does) |
| Deployed live files | `tools/bootstrap.ps1 -Force` from the repo |
| `.harness/` / `orchestration/state/` | `tools/restore.ps1` from a `tools/backup.ps1` archive |
| Secrets | Out-of-band copy (§5) |
| Runtime (Basalt-Ada, packs, drivers, Python/uvx) | Out-of-band restore (`MIGRATION.md` §3) |

Never mix the channels: git for source, backup archives for operational state,
out-of-band for secrets and runtime.
