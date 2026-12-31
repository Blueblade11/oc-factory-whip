# T1162 post-merge audit — GAP: PR #1186 (T1112/D-241) NOT MERGED

Base: origin/main @ f000fe31 (worktree-implementer-k4wlrg)
Verdict: **GAP** — PR #1186 is still **OPEN** (not merged) on main; the T1112
deliverables (D-241 `lint-preamble` verb + 20 L1–L20 tests, D-246 `-LocalOnlyClaim`
bypass telemetry) are **absent from current main**. No merge done by this audit
(read-only audit; no push/PR/comment).

## PR state (gh pr view 1186)

- number: 1186
- state: OPEN, mergedAt: null
- head: `worktree-implementer-cklojp` → base: `main`
- title: `T1112(#1088): D-241 human-auth preamble lint + D-246 local-only bypass telemetry`

## Gap evidence on origin/main @ f000fe31

| Expected (T1112) | Observed on main | Status |
|---|---|---|
| `human-auth.ps1` verb `lint-preamble` | `$script:SupportedVerbs` = `new, decide, check, consume, verify-result, complete, discard, expire, redact, status` — no `lint-preamble` | MISSING |
| 215/215 human-auth tests (195 + L1–L20) | `modules/factory-skills/skills/human-auth/human-auth-tests.ps1` → **195 passed, 0 failed** (exit 0); no `L*` lint tests present | MISSING (20 lint tests) |
| T1112a/b harness tests in `harness-tests.ps1` | no `T1112` / `local-only-bypass` / `Get-LocalOnlyBypassCount` hits | MISSING |
| D-246 `local-only-bypass` journal event + stats/report telemetry | `harness.ps1` has `-LocalOnlyClaim` (warning only, 14 hits) but no `Write-LocalOnlyBypassEvent` / `Get-LocalOnlyBypassCount` / `'local-only-bypass'` event type | MISSING (not active) |

Unmerged commits carrying the work (not ancestors of f000fe31):
- `0ddd846` (PR #1186 head branch `worktree-implementer-cklojp`): 9 files, +488/-11; adds `lint-preamble` verb, L1–L20 tests (20 asserts), T1112 harness tests (+89), `local-only-bypass` telemetry (+41 in harness.ps1).
- `da001ac` (branch `worktree-implementer-56jvf7`): earlier/smaller variant of the same T1112 work (not the PR branch).

## Baseline checks still green on main

| Check | Command | Outcome |
|---|---|---|
| Human-auth tests | `pwsh -NoProfile -File modules/factory-skills/skills/human-auth/human-auth-tests.ps1` | exit 0 — 195 passed, 0 failed |
| Factory modules verify | `pwsh -NoProfile -File tools/factory-modules.ps1 verify` | exit 0 — PASS: 9 module(s) verified |
| Root-module drift guard | `pwsh -NoProfile -File tools/root-module-drift-guard.ps1` | exit 0 — OK (0 errors) |

## Required action

Merge PR #1186 (after its normal verification/merge-gate flow); then re-run this
audit expecting 215/215 human-auth tests (195 + L1–L20), T1112a/b harness tests
green, and `local-only-bypass` telemetry visible in `stats`/`report`.
