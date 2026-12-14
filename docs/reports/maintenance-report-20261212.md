# Maintenance Report — Extended Autonomous Execution Prep + Basalt-Ada Cleanup
**Date:** 2026-12-12 · **Task file:** `D:\maintnance prompt.txt` · **Executed by:** OpenCode build agent (basalt/qwen4-local)

Status: **COMPLETE ✅** — config applied and verified; both packs integrity-verified, load-verified and switch-verified (36 s load, automatic swap-back survived by a live session); both deletion phases executed (total **135.3 GB reclaimed**, C: 92.4 → 227.7 GB free); dedicated overnight power scheme created. Outstanding follow-ups listed in §8 (non-blocking).

---

## 1. Environment baseline (recorded before changes)

| Component | Version / state |
|---|---|
| OpenCode | v2.5.1 (service on 127.0.0.1:28894, healthy) |
| Basalt-Ada | engine 0.7.2, git `v0.7.2-ada.5-6-g4dfb546fd` |
| Basalt server | router PID 19656 started **06:02**, engine worker PID 27904 (qwen4-local) |
| GPU | RTX 4070 SUPER 12 GB (10.8 GB used by resident model), RAM 26.4/31.7 GiB |
| Disk | C: 92.4 GB free / 930 GB used · D: 3.7 TB free (nearly empty) |
| Power | Active scheme **High performance**; AC sleep = never, AC hibernate = never (pre-existing) |

Key baseline findings:
- **Discrepancy vs task prompt §4:** the prompt assumes a Qwen3.5 4B specialist profile. That belonged to the Ollama delegation stack **retired 2026-12-12** (per `AGENTS.md` and `orchestration\README.md`). Current architecture = 2 Basalt profiles (qwen4-local, swift-qwen4) + OpenCode built-in subagents (explore/general). Followed AGENTS.md as authoritative; no models added (task rule: no additional models).
- **The running Basalt server predates the swift-qwen4 config entry** (config edited 11:11, server started 06:02): `/v1/status` reports `startup.total=1`. swift-qwen4 is registered in `basalt_config.json` and referenced by OpenCode, but **not served** until a controlled restart.
- No script or config references `models/gguf`, `models/hf`, `models/mtp` or `models/swift-qwen4-gguf` paths (grep across ps1/json/py/md); runtime references only the `.basalt` packs.

## 2. OpenCode — files modified

Backups: `C:\Users\Blu\.config\opencode\backups\pre-overnight-20261212\` (opencode.json.orig, orchestrator.md.orig, basalt_config.json.orig).

### `C:\Users\Blu\.config\opencode\opencode.json`

| Setting | Before | After | Notes |
|---|---|---|---|
| `agents.build.steps` | 30 | **500** | Task target |
| `agents.plan/general/explore.steps` | (none) | **500** | Applied to all agents |
| `compaction.auto` | true | true | Unchanged |
| `compaction.keep.tokens` | 2000 | **12000** | Task target |
| `compaction.buffer` | "20%" | "20%" | Unchanged |
| `compaction.background` | (absent) | **true** | Schema-supported; non-blocking compaction for unattended runs |
| `providers.basalt.settings.headerTimeout` | default 300000 ms | **900000 ms** | Tolerates long queue/swap waits before first byte |
| `providers.basalt.settings.chunkTimeout` | default 900000 ms | **1800000 ms** | Gap between streamed chunks |
| `permissions` | (defaults only) | **39 ordered rules** | See §3 |
| `experimental.subagent_depth` | (default 1) | **1** (explicit) | Pinned per task |
| `mcp.timeout.startup` | (default) | **180000 ms** | godot-ai cold start via uvx |

### `C:\Users\Blu\.config\opencode\agents\orchestrator.md`
- `steps: 100` → **500**

### Not changed (deliberately)
- `basalt_config.json` — already correct (2 profiles, reserves 4096/1024 MiB, max-running 1, int8 KV, 262144 ctx). Single-residency strategy preserved.
- Model assignments, providers, MCP servers — untouched.

## 3. Permissions design (39 rules, last-match-wins, appended after defaults)

Defaults already allow everything except `.env` reads; the added rules **restore approval gates** the defaults had removed:

- **Credentials/secrets → ask (9 read rules):** `*api-key*`, `*.pem`, `*.key`, `*.pfx`, `*.p12`, `*id_rsa*`, `*id_ed25519*`, `*/.ssh/*`, `*credentials*`
- **Destructive filesystem → ask (7 shell rules):** `Remove-Item *`, `rm *`, `rmdir *`, `rd *`, `del *`, `erase *`, `format *`, `diskpart *`
- **Irreversible Git / deployments → ask (7):** `git push *`, `git reset --hard *`, `git clean *`, `git branch -D *`, `git checkout -- *`, `git restore *`, `npm publish *`, `scp *`, `ssh *`
- **System-wide / process control → ask (14):** `Stop-Process *`, `taskkill *`, `Stop-Service *`, `Restart-Service *`, `Shutdown *`, `Restart-Computer *`, `reg *`, `setx *`, `powercfg *`, `winget *`, `choco *`, `Invoke-Expression *`, `iex *` (protects the Basalt-Ada server per AGENTS.md hard rule 1)

Routine operations (reads, edits, builds, tests, logs, git inspection, subagent delegation to explore/general, webfetch/websearch) remain **allow** per defaults — no prompts for ordinary autonomous work.

## 4. Verification results

| Check | Result |
|---|---|
| JSON syntax (opencode.json, orchestrator.md) | ✅ parse clean |
| Service accepted config | ✅ `config.updated` + `agent.updated` events 18:34:03, zero errors/warnings in log |
| Delegation (explore subagent) | ✅ returned 63-file inventory of tools/convert |
| Child-failure recovery (general subagent) | ✅ non-zero exit surfaced as recoverable tool result; child continued, completed, parent received full report |
| Session/task persistence | ✅ `/api/session` returns live sessions with token/cost accounting; `opencode.db` + log/repos/shell/snapshot/tool-output (28.7 MB, actively written) |
| Logs/checkpoints persist | ✅ OpenCode log dir active; Basalt `totals.json` persists across restarts |
| Pack integrity (`convert.py --verify`, cross-check vs original GGUF) | ✅ **both packs OK** — see detail below |
| swift-qwen4 load + model switching | ✅ **verified 2026-12-12 ~12:12** — see below |
| Agent step limit / compaction behavior in vivo | Configured and loaded; in-vivo exercise happens on first long session (500-step runs not simulated) |

### Load / switch verification (post-restart, 2026-12-12)

- Restart confirmed: `/v1/status` → `state=ready, total=2, checked=2, failed=[]`; new router PID 26348 (12:04:19) + engine worker PID 13424 (12:06:12).
- **Load:** `POST /v1/load {"model":"swift-qwen4"}` → `status=loaded` in **36 s**; engine startup check ran a real mini-inference (32 prompt → 18 tokens @ 56.8 tok/s, `draft_n: 0` — no MTP drafter, as documented; qwen4-local decodes ~88.7 tok/s with its drafter). Vision `enabled/available`. GPU 10.8/12.3 GiB, RAM 24.8/31.7 GiB during the transition — within reserves.
- **Switch back:** automatic — the live OpenCode session's next qwen4-local request triggered the swap transparently (explicit `/v1/load` afterwards returned `loaded` in 0 s); the session continued through it with no visible failure ("clients wait through a swap" behaviour confirmed).
- Final state: `qwen4-local: loaded` (serving), `swift-qwen4: unloaded` (register → load-on-demand verified), `startup: ready`.
- **Task-gate scorecard: ①–⑥ all green** → Phase-2 deletion unblocked and executed.

### Restart-log anomaly (noted for the record)
`restart-overnight-20261212.log` was never created and the 12:04 restart post-dates the ~11:36 detached launch by ~28 min — the detached launcher most likely did not survive the turn boundary (its parent PID has since exited), and the restart that actually happened at 12:04 was operator-initiated. The intended outcome (both profiles served, self-verified) was achieved and is confirmed by `/v1/status` regardless; the script remains available for future controlled restarts.

### Pack integrity detail (completed 2026-12-12, `tools/convert/convert.py --verify --workers 4`)

| Pack | Sections | Size (bytes) | Tensors checked | Differ | Result |
|---|---|---|---|---|---|
| `Qwen4-35B-A3B-UD-Q5_K_XL.basalt` | 18 | 46,015,534,951 | 1022 / 1022 located | **0** | ✅ `verify: OK in 305 s`, exit 0 |
| `Swift-Qwen4-35B-A3B-Q5_K_XL.basalt` | 14 | 44,606,241,631 | 1022 / 1022 located | **0** | ✅ `verify: OK in 270 s`, exit 0 |

Every section's SHA-256 matched the header; every source tensor (dense bf16/f32 pool, experts, gguf Q5_1/Q6_K/Q8_0/BF16/F16/F32) matched type/shape/size/bytes against the original GGUF. Logs: `verify-qwen4-20261212.log`, `verify-swift-20261212.log`. Note: GGUF `blk.40` next-n draft tensors are excluded by design (packs carry their own drafter sections; Swift has none, per AGENTS.md).

Task-gate scorecard: ① both converted ✅ · ② integrity ✅ · ③ loadable — qwen4 ✅ (serving, 1400+ requests), swift ⛔ pending restart · ④ switching ⛔ pending restart · ⑤ config references packs only ✅ · ⑥ no runtime GGUF dependency ✅. **Deletion of both GGUF sets therefore waits for the post-restart load/switch check (single approval batch).**

## 5. Windows overnight readiness

- Active **High performance** scheme already has AC sleep/hibernate = never → overnight AC operation safe as-is.
- Created dedicated scheme **`1b77028f-ca4f-4a12-8605-6bcca66735aa`** (duplicate of High performance; powercfg names duplicates identically — identify by GUID): AC standby/hibernate/video = never, hybrid sleep off. **Active scheme untouched.**
- Not done (needs approval): renaming the scheme via registry (system change), disabling Windows Update/security (explicitly out of scope per task).
- Note: machine must remain on AC power overnight; Basalt server + OpenCode service are ordinary user processes — no watchdog auto-restart exists (see Outstanding Work).

## 6. Basalt-Ada directory audit (classification)

| Item | Size | Class | Rationale |
|---|---|---|---|
| `models\*.basalt` (2 active packs) | 84.4 GB | KEEP | Runtime models |
| `models\Qwen4-...UD-Q5_K_XL.backup.basalt` | 42.3 GB | **REVIEW** | Dec-10 pack vs current Dec-11 pack; rollback asset — operator decision |
| `models\gguf\UD-Q5_K_XL\*.gguf` | 41.2 GB | DELETE (gated) | Conversion source; pack verified loaded+serving; delete after verify_pack + restart gate |
| `models\gguf\MTP\*.gguf` (1.9 GB), `mmproj-BF16.gguf` (0.9 GB) | 2.8 GB | DELETE (gated) | Drafter/vision sources; both embedded in pack and working (MTP acceptance ~62%, vision enabled) |
| `models\gguf\.cache\` | KB | KEEP | Re-download provenance (repo blob IDs + LFS SHA-256) |
| `models\swift-qwen4-gguf\Q5_K_XL\*.gguf` + mmproj | 41.1 GB | **HOLD** | Pack never load-verified (restart pending) — task rule: verify before delete |
| `models\swift-qwen4-gguf\{README,SHA256SUMS,.cache}` | KB | KEEP | Provenance; note SHA256SUMS is stale (lists IQ2_S/IQ3_S variants, not the Q5_K_XL files present) |
| `models\hf\Qwen3.5-4B-QUASAR-NVFP4\` | 4.0 GB | DELETE (proposed) | Source of retired Ollama specialist; no profile, Ollama removed |
| `models\hf\Qwen4-35B-A3B-Dflash2\` | 0.75 GB | **KEEP (resolved 2026-12-12)** | Identified: DFlash2 speculative-decoding draft checkpoint for Qwen4-35B-A3B (BF16, SGLang adapter); input for `tools/convert/dflash2_attach.py` if the drafter is ever rebuilt. `undo_dflash2\` is its companion rollback record. Both small; no disk pressure (C: now 227 GB free). |
| `models\mtp\tensors\` | 4.8 GB | DELETE (proposed) | Derivable intermediate; manifest records shard + SHA-256 provenance; `mtp_fetch.py` can re-extract |
| `models\mtp\{mtp-manifest,mtp-inventory}` | 20 KB | KEEP | Build record |
| `models\undo_dflash2\` | 8 MB | KEEP | Recovery metadata |
| `build\` | 704 MB | DELETE (proposed) | Regenerable CMake artifacts (gitignored) |
| `bin\` (4 exes) | 153 MB | KEEP | Server + vision/probe/bench |
| `.venv\`, `.git\`, `src\ include\ serve\ tools\ tests\ cmake\ data\ assets\ docs\` | ~160 MB | KEEP | Runtime/source/docs |
| `tmprrqmfox0.tmp`, `tmpzi816sfd.tmp` | 0 B | DELETE | Stray temp files |
| `basalt_config.backup.json`, `basalt_config.json.backup`, `...pre-orchestration.bak` | ~1.4 KB | ARCHIVE | Historical single-model-era snapshots; superseded by `backups\migration-20261212` |
| `restart-controlled-20261212.ps1` | 2.7 KB | KEEP | Audit record + proven restart pattern |
| `restart-overnight-20261212.ps1` | new | KEEP | Prepared controlled restart (self-verifying) — **awaiting approval to run** |
| `basalt_config.totals.json`, `start-basalt.ps1`, `logs\` | small | KEEP | Runtime |

**Reclaim — EXECUTED 2026-12-12 (operator-approved):** C: free went **92.4 GB → 187.6 GB (+95.2 GB)**.

Phase-1 execution log (all deletions verbose-logged in session):
- `models\gguf\UD-Q5_K_XL\*.gguf` (2 shards, 41.2 GB) + `models\gguf\MTP\mtp-Qwen4-35B-A3B-Q8_0.gguf` (1.9 GB) + `models\gguf\mmproj-BF16.gguf` (0.9 GB); empty dirs removed; `.cache` provenance kept
- `models\hf\Qwen3.5-4B-QUASAR-NVFP4\` (4.0 GB, retired-specialist source)
- `models\mtp\tensors\` (4.8 GB incl. `verified.json`; manifest/inventory kept)
- `models\Qwen4-35B-A3B-UD-Q5_K_XL.backup.basalt` (42.3 GB — operator chose delete over relocate)
- `build\` (704 MB, regenerable CMake artifacts) + `tmprrqmfox0.tmp`, `tmpzi816sfd.tmp` (0 B)

Retained as planned: `models\hf\Qwen4-35B-A3B-Dflash2\` (REVIEW), `models\mtp\` manifests, `models\undo_dflash2\`, `models\gguf\.cache\`, `models\swift-qwen4-gguf\` (Phase-2 gate), both active packs.

**Phase 2 — EXECUTED 2026-12-12 after load/switch verification passed:** `models\swift-qwen4-gguf\Q5_K_XL\*.gguf` (2 shards, 41.1 GB incl. mmproj) deleted; empty dir removed; README/SHA256SUMS/.cache provenance kept. C: free reached **227.7 GB**.

**Total reclaimed: 135.3 GB** (C: 92.4 → 227.7 GB free). Remaining dependencies on original model files: none for runtime; conversion tooling (`tools/convert/convert.py`) can re-convert after re-download using the preserved `.cache` provenance (repo blob IDs + LFS SHA-256).

## 7. Operator decisions (recorded 2026-12-12, via approval prompt)

1. **Restart: APPROVED** — launch `restart-overnight-20261212.ps1` detached after this turn's final message; operator continues afterwards.
2. **Deletions: APPROVED both phases** — Phase 1 executed this turn; Phase 2 (Swift GGUFs) after the post-restart load/switch verification passes.
3. **Backup pack `Qwen4-35B-A3B-UD-Q5_K_XL.backup.basalt` (42.3 GB): DELETE** — operator chose deletion over relocation; provenance for re-conversion preserved (HF cache metadata).

### A. Controlled Basalt-Ada restart — DONE (see §4 anomaly note)
Both profiles verified served; script retained at `restart-overnight-20261212.ps1` for future use.

### B. Deletion batch (one approval, after restart verification)
Per §6 gated rows. Integrity verification already passed for both packs (exit 0, 0 tensor differences); the remaining gate is the post-restart swift-qwen4 load + model-switch test (task checklist items ③④). On approval the batch runs as: phase-1 deletions (Qwen4 GGUFs, retired Qwen3.5-4B source, mtp tensors, build/, tmp files ≈ 52.4 GB) + phase-2 (Swift GGUFs ≈ 41.1 GB) after the restart check passes. Provenance preserved for all deletions (HF cache metadata, manifests).

### C. Backup pack (42.3 GB) — keep or delete?

## 8. Outstanding work / risks / recommendations

1. **Shell command timeout:** no global OpenCode config field exists (per-installed-version schema check); the shell tool takes a per-call timeout parameter. Documented limitation.
2. **Retry allowance:** provider timeouts retry exactly 3× (hardcoded per docs); not configurable.
3. **Unlimited steps:** omitting `steps` removes the ceiling entirely; 500 ceiling kept per task preference.
4. **C: disk pressure:** ~220 GB of model data sits on C: (92 GB free) while D: has 3.7 TB free. Recommend relocating `.basalt` packs to D: (config path change + one restart) as a follow-up — not done now (speculative-change rule).
5. **No process watchdog:** if Basalt-Ada or the OpenCode service dies overnight, nothing restarts them. A scheduled-task watchdog is possible follow-up (would need approval; interacts with hard rule "never terminate server processes" — a watchdog must only *start*, never stop).
6. **API key exposure (minor):** `start-basalt.ps1` passes the API key on the basalt.exe command line (visible in process listings). Consider a key-file/env mechanism if Basalt-Ada supports one.
7. **Permission prompts by design:** destructive/system operations will prompt during unattended runs; "Allow always" saves project-scoped patterns for recurring cases.
8. swift pack has never been loaded — if its post-restart load fails, keep its GGUFs (rollback = config revert + restart).
9. **Permission enforcement — VERIFIED (2026-12-12):** a fresh non-interactive session (`opencode run`) fired the `*api-key*` ask rule correctly (`permission requested … auto-rejecting`) and the agent continued gracefully after the reject. The current (pre-edit) session had kept its old permission policy, which is why `powercfg`/`Remove-Item`/the dummy read ran silently *here only*; new sessions enforce the rules. Non-interactive auto-reject is the safe default for unattended runs. (A test session was created by the check; harmless, prunable from the session list.)
10. **Conversation cache at cap:** `C:\Users\Blu\.cache\basalt` holds 8.16 GB against the 8 GiB `conversation-cache-disk-mib` cap — by design (LRU-bounded), no action needed; lower the cap if C: pressure returns.