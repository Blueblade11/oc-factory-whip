# Zero-token deterministic policy audit — landed report (T1140 / #1152)

- **Task:** T1140 (#1152) — land the PRIOR zero-token deterministic policy audit into code (reuse prior artifacts; no rule re-mapping)
- **Base:** `origin/main` @ `6a4acc54`
- **Worktree / branch:** `F:\Opencode Projects\oc-factory-whip.worktrees\implementer-6nyf49` / `worktree-implementer-6nyf49`
- **Prior artifacts reused:**
  - `bc73324` → `docs/investigation/decision-policy-enforcement-map.md` (T1097 / #1073)
  - `df385fa` → `tools/agents-invariant-lint.ps1` + `tools/agents-invariant-lint-tests.ps1` + `docs/workflow/agents-invariant-enforcement.md` (T1014 / #985)
- **Date:** 2026-12-31

## 1. Rule → enforcement point → exit code / CI consumer

Legend: **landed** = mechanically present + tested on this branch; **queued** = prior map records it as a gap, no gate yet; **prose-only** = instruction text only, no mechanical consumer.

| Policy / rule | Enforcement point | Mode | Exit code / CI consumer | Status |
|---|---|---|---|---|
| AGENTS hard invariants (C1, I1-I7, L1, C3-C7) | `config-load` | block | `tools/agents-invariant-lint.ps1 -FailOnFindings` → exit 1 on findings; CI `preflight` step "AGENTS invariant lint (T1014/#985, blocking)" | **landed** (T1014 artifact recovered + `-FailOnFindings` added; `-Advisory` burn-in switch for the former advisory CI step) |
| D-255 deterministic 0-inference | `ci` | block | `tools/policy-registry-validator.ps1 -Registry tools/policy-registry.json -FailOnFindings` → exit 1; CI `preflight` step "Policy registry validator (T1140/#1152)" | **landed** (validator + ratchet + tests) |
| D-246 GitHub Issues authoritative | `claim` | block | `harness.ps1 sync-from-github` fail-closed; `policy-registry.json` entry `D-246` (ratchet-locked) | **landed** in registry (code pre-existing) |
| D-238 deterministic-test exemption (cap 20) | `pre-dispatch` | block | `tools/dispatch-gate-exempt.ps1` + `tools/dispatch-exempt.json`; `policy-registry.json` `D-238` | **landed** in registry (code pre-existing) |
| D-236 fast preset / FIFO queue / syntax guard | `pre-dispatch` | block | `tools/dispatch-gate-fast.ps1`, `tools/dispatch-queue.ps1`, `tools/syntax-guard.ps1`; CI `preflight` runs syntax-guard on changed `.ps1`; `policy-registry.json` `D-236` | **landed** in registry (label drift recorded in notes) |
| D-232 host-load + owner-lease gate | `pre-dispatch` | block | `tools/dispatch-gate.ps1`; `policy-registry.json` `D-232` | **landed** in registry (code pre-existing) |
| D-231 ready-task auto-promotion | `pre-dispatch` | block | `harness.ps1 sync`; `tools/auto-dispatch.ps1`; `policy-registry.json` `D-231` | **landed** in registry |
| D-230 global worker slots default 20 | `pre-dispatch` | record | `modules/factory-tools/tools/agent-budget.ps1`; `policy-registry.json` `D-230` | **landed** in registry (live state `maxTotal=50` drift noted) |
| D-220 G7 paths / owner human review | `merge` | record | `tools/merge-readiness.ps1`, `tools/merge-proof.ps1`, `human-auth.ps1`; `policy-registry.json` `D-220` | **landed** in registry; **queued** = scripted G7 path-whitelist calculator (owner decision) |
| Always-loaded budget gates | `ci` | block | `tools/context-budget-lint.ps1` → exit 1; CI `preflight` "Context budget lint" | **landed** (wired) |
| Rules token budget | `ci` | block | `tools/rules-token-audit.ps1 -DryRun` → exit 1 on flags; CI `preflight` "Rules token audit (dry-run)" | **landed** (wired; `-DryRun` writes no report) |
| README docs drift | `ci` | record | `tools/docs-drift-check.ps1`; CI `preflight` "README docs drift check" — exit 2 fails closed, exit 1 (baseline drift on main) recorded | **landed** (wired advisory-record; 4 medium README findings pre-exist on `main`) |
| Advisory→actionable bridge (#1095) | `cron`/orchestrator | block | `tools/advisory-ledger.ps1` (record/resolve/list) + `tools/advisory-action-guard.ps1` (flag open past TTL) → exit 1; CI `preflight` "Advisory ledger guard (check-only, side-effect-free)" | **landed** (new; CI is check-only, consumer files issues/tasks on cron/orchestrator) |
| D-247 high-privacy / verified-ZDR routing | `pre-dispatch` | — | no consumer found in T1097 map | **queued** (prior map: highest-severity prompt-only gap) |
| D-249 at most 2 concurrent local workers | `pre-dispatch` | — | no cap-2 consumer found in T1097 map | **queued** (prior map: prompt-only gap) |
| D-233/D-237 context 15:1 / cloud caps | `config-load` | — | `model-drift-guard.ps1` does not inspect limits | **queued** (prior map: drifted/partial) |
| D-234 llama-local exclusion | `pre-dispatch` | — | registry/bucket content still advertises re-enabled llama; selector has opt-in barrier | **queued** (prior map: drifted/partial) |
| D-084 routing sync / fallback watcher | process | — | routing-ops concern, not a D-23x/D-24x enforcement point | **prose-only** (prior map) |
| D-235 3-hour opencode-go override | — | — | expired / historical | **prose-only** (expired; no standing gate) |

## 2. What landed on this branch

1. **Prior artifacts recovered** into `worktree-implementer-6nyf49` (no rule re-mapping):
   - `docs/investigation/decision-policy-enforcement-map.md` (T1097)
   - `tools/agents-invariant-lint.ps1`, `tools/agents-invariant-lint-tests.ps1`,
     `docs/workflow/agents-invariant-enforcement.md` (T1014)
   - `tools/agents-invariant-lint.ps1` gained `-FailOnFindings` (explicit fail-closed switch)
     and `-Advisory` (CI burn-in; findings exit 0 with the ADVISORY line on stdout, JSON on stderr).
2. **Machine-readable policy registry** (T1097 schema v1):
   - `tools/policy-registry.json` — 9 policies (`AGENTS.hard_invariants`, `D-220`, `D-230`, `D-231`,
     `D-232`, `D-236`, `D-238`, `D-246`, `D-255`) with `policy_id`, `decision_refs`, `status`,
     `statement`, `scope`, `enforcement{point,mode,consumers,check{fail_closed}}`, `drift_guard`,
     `evidence`, `owner_approved_at`.
   - `tools/policy-registry-validator.ps1` — R1-R5 schema/shape checks + R6 ratchet (removed
     entry, mode downgrade, `fail_closed` cleared, dropped consumer, dropped decision_ref,
     unapproved statement/status change). Advisory by default, `-FailOnFindings` fails closed.
   - `tools/policy-registry-validator-tests.ps1` — 18 hermetic assertions.
3. **Deterministic gates wired into `.github/workflows/ci.yml` fast `preflight`** (fail-closed):
   policy-registry validator, agents-invariant lint (`-FailOnFindings`), context-budget-lint,
   rules-token-audit (`-DryRun`), README docs-drift-check (advisory-record for baseline drift),
   advisory-action-guard (check-only).
4. **Advisory→actionable bridge (#1095):**
   - `tools/advisory-ledger.ps1` — `record`/`resolve`/`list`; entry shape `(id, tool, payload_hash,
     ts, ttl_hours, status, resolved_at, action_ref, no_action_reason)`; idempotent on
     `(tool, payload_hash)`; resolve requires `-ActionRef` or `-NoActionReason`; ledger is
     machine-local `.harness/state/advisory-ledger.json` (gitignored).
   - `tools/advisory-action-guard.ps1` — flags open entries past TTL lacking action/reason; exit 1;
     read-only (never files issues itself — the orchestrator/cron consumer does, once per unique
     `(tool, payload_hash)` then resolves the entry).
   - `tools/advisory-action-guard-tests.ps1` — 20 hermetic assertions.
5. **Report** — this file.
6. **docs-linter exclusion** — `docs/investigation/decision-policy-enforcement-map.md` added to the
   canonical investigation exclusions (evidence-class, not trimmed) + `factory-tools` manifest
   digest refreshed surgically (1 line).

## 3. Known flags for owner decision

- `docs-drift-check` exits 1 on `origin/main` baseline (4 medium README drift: roster `time-routed`,
  model pins `basalt/qwen4-local`, `opencode-go/deepseek-v4.1-flash`, `opencode-go/hy4-flash`,
  engine version `v2.2.9`). The CI step is wired advisory-record until the documenter clears
  the baseline.
- `policy-registry.json` `D-230` records live state `maxTotal=50` drift from the code default 20;
  `D-236` records exemption-label drift (`dispatch-exempt: D-236 remote inference`); `D-220` has no
  scripted G7 path calculator (owner decision).
- `docs-linter` still reports 2 pre-existing failures on `main`
  (`docs/investigation/861-capability-matrix.md`, `docs/workflow/worker-model-allocation.md`),
  unchanged by this branch.

## 4. Verification (evidence)

| Check | Result |
|---|---|
| `tools/agents-invariant-lint-tests.ps1` | 20 passed, 0 failed |
| `tools/policy-registry-validator-tests.ps1` | 18 passed, 0 failed |
| `tools/advisory-action-guard-tests.ps1` | 20 passed, 0 failed |
| `tools/policy-registry-validator.ps1 -Root . -FailOnFindings` | PASS (9 policies) |
| `tools/agents-invariant-lint.ps1 -Root . -FailOnFindings` | PASS (14 checks) |
| `tools/check.ps1 -List` | new suites auto-discovered |
| `tools/root-module-drift-guard.ps1` | OK (0 errors) |
| `tools/factory-modules.ps1 verify` | PASS (9 modules) |
| `tools/syntax-guard.ps1` (all new/changed .ps1) | PASS (UTF-8 BOM) |
| `tools/docs-linter.ps1 -Root .` | 138 passed, 2 failed (both pre-existing on `main`) |
| `tools/context-budget-lint.ps1 -Root .` | PASS |
| `modules/factory-tools/tools/docs-linter-tests.ps1` | 17 passed, 0 failed |
