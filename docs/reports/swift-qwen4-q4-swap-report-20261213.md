# Swift-Qwen4-35B-A3B Q4_K_XL swap-in — completion report
**Date:** 2026-12-13 · **Executed by:** OpenCode build agent (basalt/qwen4-local) · **Task:** download → convert → DFlash2 → reconfigure → verify → cleanup

Status: **COMPLETE ✅** — Q4_K_XL pack built, doubly hash-verified, DFlash2-grafted, served and inference-verified after the approved controlled restart; Q4_K_XL is now the default for every OpenCode agent and subagent; obsolete Swift Q5 artifacts removed after validation. All pre-change files backed up.

---

## 1. Download (hf CLI, authenticated)

Source: `ukisai/Swift-Qwen4-35B-A3B-GGUF` @ revision `660ec6cb76afef682697c24d03c331ee2d9c0d05`
Destination: `C:\Users\Blu\Basalt-Ada\models\swift-qwen4-gguf\` · Log: `logs\q4-download-20261213.log`

| File | Bytes | SHA-256 (vs HF LFS record) |
|---|---:|---|
| `Q4_K_XL/Swift-Qwen4-35B-A3B-Q4_K_XL-00001-of-00002.gguf` | 24,719,106,016 | `c0b1a157…df712` ✅ |
| `Q4_K_XL/Swift-Qwen4-35B-A3B-Q4_K_XL-00002-of-00002.gguf` (IQ4_NL engram table) | 11,520,258,240 | `419b9385…8dc4b4` ✅ |
| `mmproj-BF16.gguf` | 902,822,016 | `1cc9c43b…e010e013c` ✅ (identical to the Q5-migration copy) |

## 2. Conversion (official Basalt-Ada converter)

Recipe mirrors the verified Q5 build (migration report §3), including the required `--compat-bf16` shim (382 `hc_*`/projection tensors stored Q8_0 in the Swift GGUF, converted to BF16 round-to-nearest-even, recorded in `meta.conversions`):

```
.venv\Scripts\python.exe tools\convert\convert.py ^
  --gguf models\swift-qwen4-gguf\Q4_K_XL\Swift-Qwen4-35B-A3B-Q4_K_XL-00001-of-00002.gguf ^
  --mmproj models\swift-qwen4-gguf\mmproj-BF16.gguf ^
  --out models\Swift-Qwen4-35B-A3B-Q4_K_XL.basalt --compat-bf16
```

- Dry run first (plan accepted: IQ4_NL engram table, vision section, `blk.40` MTP layer excluded by design).
- **Result:** 14 sections, 37,761,137,403 B (35.17 GiB), 315.5 s → post-graft final pack **38,321,085,873 B (35.7 GiB), 15 sections**.
- Logs: `logs\q4-convert-dryrun-20261213.log`, `logs\q4-convert-20261213.log`.

## 3. Verification (conversion)

`convert.py --verify` against both source GGUFs — run **twice**:

| Run | Sections | Tensors | Differ | Result |
|---|---|---|---|---|
| Pre-graft (`q4-verify-20261213.log`) | 14, all sha256 ok | 1022/1022 located | **0** | OK in 206 s |
| Post-graft (`q4-verify-postgraft-20261213.log`) | 15, all sha256 ok | 1022/1022 located | **0** | OK in 233 s |

Layout: dense pool 0.491 GiB (649) · experts 19.922 GiB (120) · gguf 13.27 GiB incl. **IQ4_NL engram 10.995 GiB** (2) + Q8_0 1.733 GiB (552) · hc8 0.34 GiB · vision/mmproj 0.84 GiB · tokenizer (5 sections). `mtp = None` (the GGUF's blk.40 next-n layer is left out by design; DFlash2 is the drafter).

## 4. DFlash2 integration

```
.venv\Scripts\python.exe tools\convert\convert.py --drafter models\hf\Qwen4-35B-A3B-Dflash2 ^
  --into models\Swift-Qwen4-35B-A3B-Q4_K_XL.basalt --undo-dir models\undo_dflash2_swift_q4
```

- Drafter: `models\hf\Qwen4-35B-A3B-Dflash2` (DFlash2DraftModel, BF16, SGLang-format artifact) — the same component grafted onto the Q5 Swift pack on 2026-12-13. Compatibility validated by the tool against the target's own meta: hidden 2048 = embedding_length, vocab 248320, target layers [19, 23, 27, 31, 35] < 39 (40-layer model), GQA/SiLU/sliding-window/2-tap-conv geometry all accepted.
- `meta.dflash2`: format `tensors`, 5 layers, **block 8**, mask token 248077, window 2048, 16 heads / 2 kv / head_dim 128, rope_theta 1e7, selector rank 256 / top_k 16, **81 tensors (36× Q8_0 projections + 45× BF16)** per the NInfer Qwen4 recipe, 549,472,768 B section. New sections read back verified by the tool.
- Rollback record: `models\undo_dflash2_swift_q4\` (header.bin + meta.bin). Rollback command if ever needed:
  `tools/convert/convert.py --roll-back --into models/Swift-Qwen4-35B-A3B-Q4_K_XL.basalt --undo-dir models/undo_dflash2_swift_q4`
- Log: `logs\q4-dflash2-graft-20261213.log`.

## 5. Configuration changes (all backed up first)

Backup folder: `C:\Users\Blu\.config\opencode\backups\q4-swap-20261213\` (basalt_config.json, opencode.json, AGENTS.md, agents\orchestrator.md, Q5 undo record, manifest.json with repo revision + expected hashes).

| File | Change |
|---|---|
| `C:\Users\Blu\Basalt-Ada\basalt_config.json` | swift-qwen4 entry: model → `models/Swift-Qwen4-35B-A3B-Q4_K_XL.basalt` (alias, gpu 0, vision dynamic, **spec 8**, max-running 1, max-context 262144, kv int8 unchanged). qwen4-local entry byte-identical. Parses clean. |
| `C:\Users\Blu\.config\opencode\opencode.json` | Top-level `"model"` → **`basalt/swift-qwen4`** (Q4_K_XL) — the default every agent/subagent inherits (no per-agent overrides exist). Provider entry name → "Swift-Qwen4-35B-A3B Q4_K_XL". qwen4-local stays registered/selectable. Parses clean; service hot-reload confirmed (`config.updated` + `agent.updated` events, no errors after). |
| `C:\Users\Blu\.config\opencode\agents\orchestrator.md` | Pinned model → `basalt/swift-qwen4`. |
| `C:\Users\Blu\.config\opencode\AGENTS.md` | Profile table + agent-default record updated to the Q4 swap-in (dated, with backup pointers and the new rollback command). |

**Interpretation notes:** "the existing Q5 package" = the Swift-Qwen4 Q5_K_XL pack (same model line as the download); `qwen4-local` (Qwen4-35B-A3B **UD** Q5_K_XL) is a different model and stays registered as a selectable profile — it also kept this running session alive across the restart. Subagents inherit the session model, so "default across all profiles/agents/subagents" = the top-level default + the orchestrator pin.

## 6. Controlled restart (user-approved)

Approval obtained before the restart (hard rule 3). Script: `C:\Users\Blu\Basalt-Ada\restart-q4swap-20261213.ps1` (syntax-checked; log `logs\restart-q4swap-20261213.log`).

- 08:02:13 pre-checks (config parsed, both packs present) → 08:02:23 stopped router + 2× serve.server + engine worker → port 8080 free, VRAM released to 799 MiB → 08:02:26 `start-basalt.ps1` → **08:02:36 startup ready, 2/2 checked, 0 failed**. Downtime ≈ 25 s. Exit 0.
- qwen4-local (first in config) preloaded at start; the live OpenCode session resumed on it transparently.

## 7. Post-restart runtime verification

| Check | Result |
|---|---|
| swift-qwen4 inference (Q4 pack, incl. swap-load) | ✅ `SWIFT-Q4-OK`, `finish=stop`, prompt 36 / completion 28 tokens, reasoning channel active, 21.3 s total |
| **DFlash2 activation** | ✅ `draft_n = 25`, `draft_n_accepted = 24` → **96% acceptance**; decode **159.6 tok/s** (Q5-swift was 56.8 tok/s without a drafter; qwen4-local ~96 tok/s — the ~2× DFlash2 gain holds on Q4) |
| Vision | ✅ enabled / available |
| Switch back to qwen4-local | ✅ `QWEN4-OK`, 20.7 s incl. swap; single residency preserved |
| Final state | ✅ `startup ready 2/2 failed=[]`; qwen4-local loaded, swift-qwen4 unloaded (register → load-on-demand) |

## 8. Cleanup (after validation) + disk ledger

**Deleted** (pre-approved; the Q5 undo record was backed up first):
- `models\Swift-Qwen4-35B-A3B-Q5_K_XL.basalt` — 45,166,190,101 B (42.1 GiB; it had grown from the 41.5 GiB build via the 12-13 DFlash2 graft)
- `models\undo_dflash2_swift\` — 8,272,735 B (Q5 graft rollback record; copy in the backup folder)

**Kept:** Q4 GGUF sources + `.cache`/README/SHA256SUMS provenance (re-verify/rebuild without re-download), `models\hf\Qwen4-35B-A3B-Dflash2` (drafter source), `undo_dflash2_swift_q4` (Q4 rollback record), `undo_dflash2` (qwen4-local's), qwen4-local pack, all backups, all task logs.

**Disk:** C: free 192.7 GB (start) → 165.0 GB (end): +34.6 GiB Q4 sources + 35.7 GiB Q4 pack − 42.1 GiB Q5 pack ≈ net −28 GB (the Q4 pack replaces a 42 GiB pack with a 36 GiB one; sources account for the rest — delete `models\swift-qwen4-gguf\Q4_K_XL\` any time to reclaim another ~34.6 GiB if the pack stays healthy).

## 9. Follow-ups (optional, not required)

1. **Existing sessions keep their stored model** — this session runs on qwen4-local; reselect `basalt/swift-qwen4` in a session's model picker to run it on Q4. New sessions default to Q4 automatically.
2. Converter's standing warning: self-converted packs are slower per token than official `.basalt` files (no calibrated experts); DFlash2 more than compensates on decode (159.6 tok/s measured).
3. `restart-q4swap-20261213.ps1` kept as the audit record / proven restart pattern (deletable after review, per precedent).
4. If the Q4 pack ever misbehaves: config revert from `backups\q4-swap-20261213\basalt_config.json` + controlled restart; DFlash2-only issues: the `--roll-back` command in §4; full Q5 rollback is **not** available (pack deleted per task; sources re-downloadable, hashes in §1).
