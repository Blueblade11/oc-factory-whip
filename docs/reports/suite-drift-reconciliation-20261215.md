# Suite-drift reconciliation: 161 (repo) vs 138 (deployed) — root cause, mapping, resolution

**Date:** 2026-12-15 · **Issue:** #61 · **Status:** RESOLVED (deployed engine synced; both engines 161/161)

This record closes the ambiguity between the two test counts reported during the
P0 rollout: the repository harness suite ("161") and the deployed-engine suite
("138"). The counts were measuring **the same suite at two different engine
revisions** — not two different suites.

## 1. Root cause (traced, not assumed)

1. The deployed engine (`~/.config/opencode/orchestration/harness/`) was a
   **byte-exact snapshot of commit `b4fc432`** (C004 per-project engine pins,
   closes #25, 2026-12-14): both `harness.ps1` (blob `f48cafff`) and
   `harness-tests.ps1` (blob `9d5b8211`) hash-match that commit exactly
   (`git hash-object` on the live files, compared against every candidate
   commit's blobs).
2. The repository engine then advanced through **six engine commits**
   (`b4fc432..c9236a3` touching `orchestration/harness/`): `158e467` (C005
   demo), `da50993` (T-23k 8.3 short-path fix), `418b830` (P007), `ca88b87`
   (P008), `c4ca445` (C6 D2+D3), `1587989` (Y001/IMP-005) — adding 23 tests.
3. The planned **"live engine resync"** step (old OSCAR_STATUS.md "next
   sequence") was never executed.
4. **Why it went undetected:** `EngineVersion` stayed `2.1.0` across all six
   commits (the string tracks the hardening era, not per-commit changes), so
   version-based checks reported "current". The hash comparison in
   `doctor.ps1 -EngineUpdate` **does** detect the drift — but only when run.
   Process note tracked in issue #63 (version-bump discipline).

## 2. The exact 23-test delta (PASS-line diff of the two suites)

`repo-suite-ps51.log` (161 PASS lines) vs `live-suite-ps51.log` (138 PASS
lines); evidence `.harness/evidence/T61/` (test-delta.txt). Every delta test
exists in the repo suite only — **zero live-only tests** (nothing was removed
or weakened in the repo):

| Delta tests | Count | Origin commit(s) / workstream |
|---|---|---|
| T-23k | 1 | `da50993` — 8.3 short-path `-Source` regression (CI failure on PR #34) |
| T-25a–T-25d | 4 | C6/D2 unblock-refusal workstream (`418b830` P007 → `c4ca445`) |
| T-26a, T-26b, T-26b2, T-26c | 4 | C6/D3 journal-write-order workstream (`ca88b87` P008 → `c4ca445`) |
| T-27a, T-27a2–T-27a6, T-27b–T-27h, T-27d2 | 14 | `1587989` — Y001/IMP-005 journal-derived rebuild |
| **Total** | **23** | 161 − 138 = 23 ✓ |

The deployed engine is therefore **missing tests, not extra ones**: it simply
predates six commits of engine development (features + their regression tests).

## 3. Resolution (technically resolved, not merely reconciled)

Per the P0 directive (factory issue #62, board P0A) and INSTALLATION.md §3:

- `tools/bootstrap.ps1 -Force` synced the live engine files to repo HEAD
  (`c9236a3`); machine-local `opencode.json` preserved (restored
  byte-identical after re-render — template divergence tracked in #63).
- Post-sync verification (2026-12-15), all re-run and re-checked by the
  independent verifier:
  - `tools/doctor.ps1 -SelfTest -CompareLive -EngineUpdate` → **all green**:
    self-tests 161/161; agents 6/6 identical, harness 13/13 identical (0
    drift); "engine current: v2.1.0 (repo == live, hash-identical)";
    engine-pin scan clean.
  - Live engine suite (deployed copy), PS 5.1: **161 passed, 0 failed**
    (`.harness/evidence/T61/live-suite-postsync-ps51.log`).
  - Live engine suite, pwsh 7: **161 passed, 0 failed**
    (`.harness/evidence/T61/live-suite-postsync-pwsh7.log`).
  - Repo suite, PS 5.1: **161 passed, 0 failed** (`repo-suite-ps51.log`).
  - Repo suite, pwsh 7: **161 passed, 0 failed** (`repo-suite-pwsh7.log`).

## 4. Reproducible commands

```powershell
# pre-sync baseline (drift detection)
tools/doctor.ps1 -EngineUpdate            # "version current but files differ"
# post-sync (both engines current)
tools/doctor.ps1 -SelfTest -CompareLive -EngineUpdate
powershell.exe -NoProfile -File <engine>\harness-tests.ps1   # PS 5.1 edition
pwsh -NoProfile -File <engine>\harness-tests.ps1             # pwsh 7 edition
```

## 5. Mapping rule going forward

There is **one suite** (`orchestration/harness/harness-tests.ps1`), one
version of it per engine revision. "Repo count" and "deployed count" differ
only while the deploy lags the repo; `doctor.ps1 -CompareLive` /
`-EngineUpdate` is the sanctioned detector, and the documented remedy is
INSTALLATION.md §3 (`bootstrap.ps1 -Force`) or the engine `update` verb
(C003; refuses at unsafe boundaries — e.g. while registered projects hold
unpaused Assigned/InProgress work).