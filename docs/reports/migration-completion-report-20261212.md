# Basalt-Ada migration — completion report (2026-12-12)

Self-contained multi-profile Basalt-Ada deployment: Ollama + Continue removed,
Swift-Qwen4-35B-A3B Q5_K_XL added as a selectable profile, Qwen3.5-4B investigated,
verified, and (per user decision) skipped for now, OpenCode rewired.

**Status**: COMPLETE — all file work, offline validation, the controlled restart and
the post-restart runtime validation passed (§9). Qwen3.5-4B is blocked/skipped (§4).

## 1. Removed components and storage reclaimed

| Component | Action | Reclaimed |
|---|---|---|
| Ollama 0.40.22 (per-user) | Inno uninstaller `/VERYSILENT /NORESTART` (exit 0); install dir, HKCU uninstall entry, Start Menu shortcuts gone | app dir |
| `C:\Users\Blu\.ollama` (qwen3.5:9b, qwen2.5-coder:1.5b, nomic-embed-text) | deleted after backing up manifests/metadata | **7.3 GB** |
| `%LOCALAPPDATA%\Ollama`, `%APPDATA%\ollama app.exe` | deleted / already absent | — |
| User PATH entry `…\Programs\Ollama` | removed from HKCU\Environment (ExpandString preserved; via .NET API after the PSDrive provider rejected the write) | — |
| Continue extension `continue.continue-2.0.0-win32-x64` | `code --uninstall-extension` + directory removed | **229.8 MB** |
| `C:\Users\Blu\.continue` (its config.yaml was the only Continue↔Ollama link) | deleted after backup | 0.3 MB |
| Continue globalStorage + cached VSIX | deleted | — |

Post-removal sweep: 0 Ollama processes/services/tasks, `ollama` not on PATH, no
Continue dirs or extensions.json entries; **VS Code itself intact**. Backups:
`C:\Users\Blu\.config\opencode\backups\migration-20261212\` (32 files: both configs,
AGENTS.md, agents\, orchestration registry, Continue config, Ollama manifests).

## 2. Downloads (sizes, locations, integrity)

| Source | Destination | Size (B) | sha256 vs repo LFS |
|---|---|---|---|
| `ukisai/Swift-Qwen4-35B-A3B-GGUF` Q5_K_XL shard 1/2 | `C:\Users\Blu\Basalt-Ada\models\swift-qwen4-gguf\Q5_K_XL\` | 27,838,636,512 / 15,360,344,256 | `11ca43e5…01bd1f4` ✅ / `93667399…bb9c2f25e` ✅ |
| same, `mmproj-BF16.gguf` | `…\swift-qwen4-gguf\` | 902,822,016 | `1cc9c43b…010e013c` ✅ |
| `QUASAR-QAT/Qwen3.5-4B-QUASAR-NVFP4` (+ tokenizer files) | `…\models\hf\Qwen3.5-4B-QUASAR-NVFP4\` | 4,194,968,256 (model) | `5f1dae26…5d11e9` ✅ |

Total ≈ 45.2 GB. Notes: the repo's `SHA256SUMS` covers only the IQ tiers, so the
Q5_K_XL files were verified against the API's `lfs.sha256`. Swift shard 2 is
**byte-identical** to the existing UD-Q5_K_XL shard 2 (shared engram/PLE table,
confirmed by hash). Swift's mmproj is 128 B smaller than the existing pack's mmproj
(genuinely different files; Swift's own is correct for its pack). HF auth configured
during the migration: user-level `HF_TOKEN`, `hf auth login` verified (`whoami` →
Blueblade11).

## 3. Swift-Qwen4 pack — built and verified ✅

- **Pack**: `C:\Users\Blu\Basalt-Ada\models\Swift-Qwen4-35B-A3B-Q5_K_XL.basalt` —
  44,606,241,631 B (41.54 GiB), 14 sections, built in 318 s.
- **Command**: `convert.py --gguf <shard1> --mmproj <mmproj-BF16> --out <pack>
  --compat-bf16`. The flag was required: ~300 `hc_*` hyper-connection tensors are
  Q8_0 in the Swift GGUF where the engine requires BF16 (the converter's documented
  compat shim — a format conversion, not a quantisation change).
- **Verification**: `convert.py --verify` → 1022/1022 tensors checked against the
  source GGUFs, **0 differ** (280 s); independently, all 14 sections pass the
  header sha256 via `ModelFile.verify`.
- **Sections**: tokenizer (5) · dense 0.75 GiB · experts 22.48 GiB · gguf 17.08 GiB ·
  hc8 0.34 GiB · vision/mmproj 0.84 GiB · vision/text_vocab · meta.
- **Meta**: architecture `qwen4exp` (same as qwen4-local), context ceiling 1,048,576,
  256 experts / 8 active, **`mtp = None`** — the GGUF's blk.40 next-n draft layer is
  left out by design, so this profile runs **without speculative decoding** (trade-off
  vs qwen4-local's `spec: 8`; also lacks the official pack's calibrated experts /
  int8 dense copy → slower per token than official `.basalt` files, per the
  converter's own warning).
- Cosmetic: the pack's internal display name is the converter's family default
  (`Qwen3.8-Flash-Next`); the API alias `swift-qwen4` is the canonical identifier.
  Renaming would break the header sha, so it was left as is.

## 4. Qwen3.5-4B — blocked, skipped for now ⛔

A compatible NVFP4 checkpoint **exists and was downloaded + hash-verified**
(`QUASAR-QAT/Qwen3.5-4B-QUASAR-NVFP4`, compressed-tensors QAT, Apache-2.0, dense
32-layer, vision + MTP tensors retained). The documented converter path refuses it:
`tools\convert\checkpoint_qwen35.py:134-136` hardcodes the **27B** GDN geometry
(`model_sections.py:926`: head_dim 128, V-heads **48**, K-heads 16) while the 4B has
**V-heads 32** → "the GDN head geometry differs from the GGUF head order this
converter knows". The engine itself is parameterised per pack (`model.hpp`), but
patching vendor constants would yield a pack whose head-order mapping has no test
coverage and cannot be quality-verified offline — out of scope per the migration
rules (no vendor-code surgery, no unapproved alternatives).

Secondary finding: the qwen35 route also lacks the single-file `model.safetensors`
handling that `checkpoint_gemma4.py:721` has (`single=True`); the local copy was
renamed to the canonical `model-00001-of-00001.safetensors` (byte-identical,
reversible) before the geometry check proved decisive.

**User decision (2026-12-12): skip for now.** The verified checkpoint was kept for a
future Basalt build with 4B GDN support, then removed in the post-migration cleanup
(§10); a future unblock re-downloads `QUASAR-QAT/Qwen3.5-4B-QUASAR-NVFP4` (model
sha256 `5f1dae26…5d11e9`, §2). Full detail in `backups\migration-20261212\STATUS.md`.
No `qwen35-4b` profile exists in any config.

## 5. Final profile configuration

`C:\Users\Blu\Basalt-Ada\basalt_config.json` (v2) — `qwen4-local` entry **byte-identical**
(key order and values verified), `engine` and `server` untouched, one entry added:

```json
{ "model": "models/Swift-Qwen4-35B-A3B-Q5_K_XL.basalt",
  "alias": "swift-qwen4", "gpu": "0", "vision": "dynamic",
  "max-running": 1, "max-context": 262144, "kv": "int8" }
```

No `spec` (the pack has no drafter). `max-context` 262144 mirrors qwen4-local and is
within the pack's 1,048,576 ceiling; `kv int8` is the value qwen4exp packs accept.
`lazy` and `model-cache-mib` (parking) deliberately **off**: parking is refused on
Windows, and the default start behaviour preloads the first model so the running
session resumes immediately. Startup checks run per model in the background; a failed
check marks only that model `failed` — the server keeps serving the others.

## 6. OpenCode changes

`C:\Users\Blu\.config\opencode\opencode.json` (parses clean):

- **ollama provider removed** (both specialist model entries went with it).
- **`swift-qwen4` added** to `providers.basalt.models` (name, `modelID`, limits
  262144/8192, text+image capabilities — mirroring qwen4-local).
- Default model stays **`basalt/qwen4-local`**; agents section untouched.

Docs/agents rewritten for the single-server reality:

- `AGENTS.md` — Basalt-only protocol: profiles table, hard rules (never terminate the
  server; one model resident; config changes need a controlled restart; stay on the
  requested model), retired-agent notes, quick checks.
- `agents\orchestrator.md` — delegation protocol removed; single-server rules.
- `orchestration\README.md` — now the retirement record of the validated
  sequential-delegation architecture (campaign record dele-0001..0009, T1–T10, F1–F6,
  seven script fixes; specialists ran on qwen3.5:9b until removal).

## 7. File ledger

**Created**: `models\Swift-Qwen4-35B-A3B-Q5_K_XL.basalt` (41.54 GiB) ·
`models\swift-qwen4-gguf\` (~41 GB source) · `models\hf\Qwen3.5-4B-QUASAR-NVFP4\`
(~4.2 GB, blocked-path evidence, kept) · `restart-controlled-20261212.ps1` (+ `.log`
after it runs) · `backups\migration-20261212\` (incl. `STATUS.md` and the staged
config) · this report.

**Modified**: `C:\Users\Blu\Basalt-Ada\basalt_config.json` (§5) ·
`opencode.json` (§6) · `AGENTS.md`, `agents\orchestrator.md`,
`orchestration\README.md` (§6) · HKCU user `Path` (Ollama entry) · HKCU `Environment`
(`HF_TOKEN` added) · `models\hf\Qwen3.5-4B-QUASAR-NVFP4\model.safetensors` →
`model-00001-of-00001.safetensors` (rename, byte-identical).

**Moved (retired, not deleted)**: `orchestration\{scripts,templates,registry.json}` →
`orchestration\retired\` (13 files) · `agents\specialist-{light,coder}.md` →
`agents\retired\`. **Preserved untouched**: `orchestration\state\` (immutable campaign
records), the qwen4-local pack + its `.backup.basalt`, `models\gguf\`, `models\mtp\`.

**Deleted**: everything in §1 (Ollama install/store/PATH/menu entries; Continue
extension/config/globalStorage/VSIX). Nothing outside Ollama/Continue ownership and
the migration's own downloads was deleted.

## 8. Validation summary

| Phase | Result |
|---|---|
| 1 Audit (read-only) | ✅ inventory complete; both removal targets verified before touching |
| 2 Removals | ✅ sweep clean (§1); VS Code intact; Basalt server untouched throughout |
| 3 Downloads + integrity | ✅ all 4 LFS files hash-verified; shard-2 shared-table identity proven |
| 4 Pack build | ✅ 44,606,241,631 B; `--verify` 1022/1022 tensors, 0 differ; section sha256s all OK |
| 5 Config | ✅ applied + parsed; qwen4-local byte-identical; staged backup kept |
| 6 OpenCode + docs | ✅ parsed; ollama provider gone; both profiles listed; docs rewritten |
| 7 Restart | ✅ 12:04 — router + worker restarted onto the updated config (`start-basalt.ps1`; provenance: cmdline signature + timing match the armed 45 s launch) |
| 8 Post-restart validation | ✅ every check passed (§9) |

Server invariants honoured at every step: no Basalt process was ever terminated
before the armed restart; no second server started; the qwen4-local deployment is
untouched; all state lives in files.

## 9. Post-restart validation results

| Check | Result |
|---|---|
| `/v1/models` after restart | ✅ both aliases listed, startup checks passed — `qwen4-local: loaded` (first model preloaded at start, as designed; ctx 262144), `swift-qwen4: unloaded` (checked, ready) |
| swift-qwen4 inference | ✅ `SWIFT-OK` — 22.1 s total incl. the swap-load; reasoning channel active; `finish=stop` (prompt 32 / completion 18 tokens) |
| Router swap / single residency | ✅ after the swift request: qwen4-local=unloaded, swift-qwen4=loaded; after switching back: qwen4-local=loaded, swift-qwen4=unloaded — exactly one resident at a time |
| qwen4-local after switch-back | ✅ `QWEN4-OK` — 21.5 s; reasoning + usage normal; the live session continued seamlessly |
| Existing pack integrity | ✅ independent validation (user-run, `verify-qwen4-20261212.log`): 18 sections incl. `mtp/dense`, `mtp/experts`, `dflash2` (the drafters behind `spec: 8`), all sha256 OK, 1022/1022 tensors, 0 differ, verify OK 305 s, exit 0 |
| New pack integrity (independent) | ✅ `verify-swift-20261212.log` (user-run): 14 sections, 1022/1022 tensors, 0 differ, verify OK 270 s, exit 0 — matching my own `--verify` (280 s) |

**Restart-log note**: the armed restart script's log file
(`restart-controlled-20261212.log`) was never created. Process forensics confirm the
controlled restart executed via the intended path (serve cmdline identical to
`start-basalt.ps1`'s argument list; fresh PIDs at 12:04:19–21 inside the 45 s delay
window; no stray script processes). The script is kept for the record; no action
needed.

**Manual steps**: none — the migration is complete.

Optional follow-ups (not required):

- ~~Delete `models\hf\Qwen3.5-4B-QUASAR-NVFP4\` (~4.2 GB)~~ — already absent at
  review time (removed outside this migration's tooling; see §10).
- The Swift pack's internal display name remains the converter's family default
  (cosmetic; renaming would require a pack rebuild — not recommended).
- ~~`restart-controlled-20261212.ps1`~~ — **deleted 2026-12-12** after review
  (restart complete and validated; its log was never created — see the note above).

## 10. Post-migration cleanup (2026-12-12, after report finalisation)

The user asked for a review-then-delete of the flagged cleanup candidates. The
review found that more had already been removed outside the migration's tooling:

- **Gone at review time** (~134 GiB freed; C: 93.8 → 227.7 GiB free): the QUASAR
  checkpoint folder, the Swift GGUF sources (`models\swift-qwen4-gguf\Q5_K_XL\`,
  ~41 GiB), the UD GGUF sources (`models\gguf\UD-Q5_K_XL\`, ~41 GiB), the UD
  backup pack (`Qwen4-35B-A3B-UD-Q5_K_XL.backup.basalt`, ~42 GiB) and the MTP
  source tensors (`models\mtp\`). Small metadata remnants remain in those
  folders; `models\hf\Qwen4-35B-A3B-Dflash2` (0.74 GiB, pre-existing drafter
  source) was left untouched.
- **Deleted per instruction**: `restart-controlled-20261212.ps1`.
- **Intact**: both active packs (42.86 + 41.54 GiB), all configs, all backups
  (`backups\migration-20261212\`), this report; server re-verified healthy after
  the review (`qwen4-local: loaded`, `swift-qwen4: unloaded`, checks passed).
- **Impact**: none at runtime — `.basalt` packs are self-contained. Both packs had
  been hash-verified against their sources before the deletion (§3, §9). The only
  consequence is for future rebuilds, which would re-download the sources (repos
  and sha256s recorded in §2).