# Decision policy enforcement map

- **Task:** T1097 angle B (issue #1073) - deterministic policy control investigation
- **Worktree / branch:** `F:\Opencode Projects\oc-factory-whip.worktrees\general-uxf3wp` / `worktree-general-uxf3wp`
- **Base:** `d4b7750c919375e3a6a3293a9271f91e8e01fd3d` (`origin/main`)
- **Date:** 2026-12-30
- **Scope:** D-220 and D-230..D-249, with D-083..D-085 as routing context. Investigation only; no runtime, config, or tooling changes are proposed as applied in this change.

## 1. Evidence base and method

The authoritative recent decisions are in the live decision log copies staged for T1097:

- `C:\Users\Blu\AppData\Local\Temp\opencode\T1097\DECISIONS-live.md` (lines 154-230 contain D-229..D-249 and the 2026-12-27 supersession/amendment)
- `C:\Users\Blu\AppData\Local\Temp\opencode\T1097\DECISIONS-2026.md`
- `C:\Users\Blu\AppData\Local\Temp\opencode\T1097\DECISIONS-undated.md`

The in-repo `docs/DECISIONS.md` does not contain the recent D-241/D-247/D-249 entries and was not used as the authority. Repository evidence was read in this isolated worktree at the base commit. Many `tools/*.ps1` files are compatibility shims; where enforcement lives in a module-split source, the module path is cited.

**Classification legend**

- **Mechanical** - executable code or a tested artifact enforces the decision in the normal runtime path.
- **Partial / unwired** - an artifact or guard exists but is not called by the relevant runtime consumer, covers only part of the decision, or relies on a manual invocation.
- **Drifted** - an artifact/code path exists but contradicts the decision text, or carries a superseded policy label/scope.
- **Prompt-only** - only AGENTS/skill/docs instructions exist; no executable gate, test, or consumer was found.
- **Expired / historical** - one-off or completed directive with no standing enforcement requirement.

## 2. Per-decision classification

| Decision | Topic | Classification | Enforcement evidence (repo-relative `file:line`) | Gap / finding |
|---|---|---|---|---|
| D-220 | G7 paths and owner decisions require explicit human review | **Prompt-only / process gate** | `modules/factory-tools/tools/merge-readiness.ps1:8-10,17-18,235` states G1/G2/G7/G8 are process gates while admission/GitHub checks are mechanical; `modules/factory-tools/tools/merge-proof.ps1:190-206,265-333` enforces strict merge API proof; `modules/factory-skills/skills/human-auth/human-auth.ps1:70,280-304` provides the ledger/card | No path-whitelist calculator for G7, no scripted G7 waiver/approval check, and no wiring from `merge-readiness.ps1` to a G7 list. Human-auth ledger is independent and does not classify paths. |
| D-230 | Raise global worker slots to 20; D-230 FINAL keeps cap 20 with host-load backpressure | **Mechanical default + state drift** | `modules/factory-tools/tools/agent-budget.ps1:18,44` (`MaxTotal = 20`); `modules/factory-core/engine/harness.ps1:63` (`MaxParallel = 20`); `tools/auto-dispatch.ps1:361` default `maxParallel=20`; `tools/idle-work-scheduler.ps1:39` default 20; live main state previously read as `orchestration/state/agent-budget.json` `maxTotal=50` and `.harness/tasks.json` `maxParallel=20` | Code defaults match 20, but live `maxTotal=50` drifted. D-230 is now qualified by D-249 for local dispatch (at most 2 concurrent local workers). The 20-slot value must remain scoped to global/remote allowance, not local concurrency. |
| D-231 | Shift-left default swarm; auto-promotion via `harness.ps1 sync`; dispatch ready conflict-free tasks | **Mechanical (queue) / partial** | `modules/factory-core/engine/harness.ps1:1123-1130,1302-1321` promotes Pending->Ready when dependencies are Completed and journals the promotion at `1321`; `tools/auto-dispatch.ps1:361,424-428` uses ready-task planning and gate verdicts | Auto-promotion is mechanical and journalled. Dispatch concurrency enforcement is partial: callers use defaults of 20 and there is no D-249 local cap consumer. |
| D-232 | Run host-load-aware dispatch gate before every subagent dispatch; GO/HOLD + stagger | **Mechanical / partial** | `tools/auto-dispatch.ps1:225-275` computes `Invoke-AdDispatchGateFast` GO/HOLD and invokes per ticket at `424-428`; `tools/dispatch-gate.ps1:573-581` owner-lease/NO-OWNER guard, `:1110-1122` lightweight validation; `tools/dispatch-gate-fast.ps1` presets and `tools/dispatch-queue.ps1` FIFO queue | Core gate exists and is called by auto-dispatch/agent-budget. Label drift and superseded scope remain: D-236 fast preset is labelled D-234 in its header/usage, and gate/throttle exemption text still attributes remote exemption to D-236 instead of the 2026-12-27 policy. |
| D-233 | Global context 15:1 input:output allocation across model declarations | **Drifted** | `config/profiles/legacy-basalt.json:334-337,353-356,372-375` still declares legacy `qwen4-local`/`qwen4-iq3`/`qwen4-q5` limits `context=262144,input=262144,output=65536`; `config/opencode.json.template` has no model/limit declarations; `tools/model-drift-guard.ps1:49-50,237-261` validates only managed model IDs/top-level and orchestrator model, not limits | D-233 specified `qwen4-local` at `245760/16384` (and cloud ratio caps subsequently superseded by D-237). The retained profile is stale against D-233, and no drift guard checks limit arithmetic or absence of obsolete caps. |
| D-234 | `llama-local` stays excluded from dispatch while `opencode-go` is available; no auto-start watchdog | **Drifted / partial** | `docs/registries/worker-models/model-category-buckets.json:211-265` local bucket says `"approved": "owner-approved now (re-enabled per #756): qwen4 via basalt + qwen3.5 via llama.cpp / llama-swap"` and includes `llama-local/qwen3.5-4b`/`llama-local/qwen3.5-9b` with `gpu_local: true`; `modules/factory-tools/tools/worker-model-select.ps1:153-164,197` makes GPU-local candidates opt-in via `-AllowLocalGpu` + resident probe/proof; `docs/workflow/agent-orchestration-policy.md:51,59` says `llama-local` is excluded and `llama-local/qwen3.5-4b` is no longer in any dispatch chain | The selector does have a residency-safe opt-in barrier, but the registry/bucket content still advertises re-enabled llama models and there is no direct conflict resolution with D-234. Docs and registry disagree; no test asserts categorical llama-local exclusion while `opencode-go` is available. |
| D-235 | Temporary 3-hour all-subagent `opencode-go/hy4-flash` override | **Expired / historical** | Live decision log line 169 (temporary 19:25Z-22:25Z, revert unless renewed); selector override/fallback mechanisms exist independently (`modules/factory-tools/tools/worker-model-select.ps1:194-197`) | No standing enforcement expected; absence of a dedicated D-235 gate is not a drift. |
| D-236 | Fast gate preset; lightweight verifier exemption; deterministic FIFO queue; syntax guard; remote inference not limited by residency | **Mechanical code path, drifted label/scope** | `tools/dispatch-gate-fast.ps1` implements `MaxLoadPercent 95`, `MaxWaveProcs 12`, `StaggerSec 2`, `HoldDelaySec 8`, ramp deltas; `tools/dispatch-queue.ps1` implements FIFO; `tools/syntax-guard.ps1` AST parse guard is wired at `.github/workflows/ci.yml:112-117`; `tools/dispatch-gate.ps1` lightweight wiring `:1110-1122` | `dispatch-gate-fast.ps1` header/usage attributes the preset to D-234 instead of D-236. The 2026-12-27 entry supersedes/qualifies D-236: light/remote work dispatches freely, local heavy work is queued by resource headroom, and weight prediction/class-aware gate wiring is #865/T946-T948 follow-up (policy only at that entry). Exemption labels at `dispatch-gate.ps1:695` and `dispatch-throttle.ps1:1182` still say `dispatch-exempt: D-236 remote inference`. |
| D-237 | Remove explicit context caps from cloud remote models; local limits unchanged | **Partial** | `config/opencode.json.template` has no cloud model limit declarations; live OpenCode config inspected under `C:\Users\Blu\.config\opencode\opencode.json` had no explicit provider/model `limit` blocks; `tools/model-drift-guard.ps1:49-50,237-261` does not inspect limits | Template/current config align with the intent, but stale profile entries and absence of limit/cap drift assertions mean D-233/D-237 can regress silently. No test asserts cloud model declarations lack explicit caps. |
| D-238 | Deterministic `-DispatchExempt`/policy file always-GO exception, task-agnostic, cap still via `agent-budget.ps1` | **Mechanical, drifted label/scope** | `tools/dispatch-gate-exempt.ps1` forwards `-DispatchExempt`; `tools/dispatch-exempt.json` is `{"dispatch_exempt": false}`; `tools/dispatch-gate.ps1:573-581` owner-lease/NO-OWNER guard precedes exempt; `:680-695` exempt short-circuit and emitted reason; `tools/dispatch-exempt-tests.ps1:4-5,19-30` hermetic tests; `modules/factory-tools/tools/agent-budget.ps1:44,409-413` global slot cap | Mechanism is implemented and task-agnostic, but emitted reason says `D-236 remote inference` at `dispatch-gate.ps1:695` and `dispatch-throttle.ps1:1182`, while 2026-12-27 says D-238 deterministic always-GO remains scoped to deterministic-test dispatches, task-agnostic, cap 20 via agent-budget, and remote/light dispatch is free under the general policy. Policy file is currently false. |
| D-239 | Never stop/disable/force-restart Windows Defender services/processes; allowed Defender ops listed | **Prompt-only** | Live `C:\Users\Blu\.config\opencode\AGENTS.md` hard rule 9; `config/AGENTS.md:10` condensed prohibition; `docs/workflow/windows-defender-guidance.md:12-21,166`; `modules/factory-skills/skills/harness-rules/events/new-project-defender.md`; live decision log line 178 | No executable guard or test was found that rejects scripts/commands containing forbidden Defender service stop/disable patterns. The rule depends on model compliance and reviewer attention. |
| D-240 | Gate-family live deploy; repo-side drift check remaining #633/T505 | **Partial / unwired** | `modules/factory-tools/tools/deployed-tools-drift-check.ps1` exists as read-only AGENTS-referenced tool vs deployed/source trees with `-VerifyHashes` FAIL on drift; `modules/factory-tools/tools/doctor.ps1:516-534,564-570` implements a separate generic hash-compare `Compare-Tree`/`Compare-File`; `tools/deployed-tools-drift-check-tests.ps1` is only a compatibility shim | No direct invocation of the gate-family drift checker in `.github/workflows/ci.yml` or `tools/check.ps1`; `doctor.ps1` does not call that specific checker. So deployment drift protection is manual and disconnected from CI. |
| D-241 | Human-auth requests lead with a plain-language 5-part preamble before verbatim ledger card | **Prompt-only** | `modules/factory-skills/skills/human-auth/human-auth.ps1:70` supported verbs, `:287-304` request card presentation; `docs/workflow/human-auth.md`; `modules/factory-skills/skills/human-auth/references/workflow.md`; live decision log line 182 | Ledger enforces explicit decision, scope, TTL, consumption; no code enforces or lints the preamble fields or ordering. Human presentation convention remains prompt/docs-only. |
| D-242 | Add `basalt/qwen4-local` as backup on depth-1/depth-2 chains; registry/profile content, never hardcoded defaults | **Mechanical (registry/profile-driven) / partial** | `docs/registries/worker-models/model-category-buckets.json:11-13,211-265` (`lead` is `basalt/qwen4-local`, local entries); `modules/factory-tools/tools/worker-model-select.ps1:536-574,667,734,747,800-809,1228-1250,1385-1414` reads category buckets/host profile and builds chains; tests `modules/factory-tools/tools/worker-model-allocation-tests.ps1:113-145,207-215,646-690,728` cover qwen4-local depth1/depth2; live host profiles `C:\Users\Blu\.config\opencode\adapters\worker-model-host-profile.json` and main `orchestration/state/host-profile.json` contain provider lists only (no chains) | Chain membership is genuinely registry-driven and tested, not hardcoded. Caveat: registry local bucket also contains llama-local entries and obsolete `qwen4-workers`, so D-242 is mechanically wired but polluted by D-234/D-247 drift. |
| D-243 | Add active session model (`hy4.1-flash`, free via opencode API) to free worker rotation | **Partial / unfulfilled** | Live decision log lines 188-189,192; `docs/registries/worker-models/model-category-buckets.json:40-127` free bucket models are beam-contributor, iceman-contributor-free, hy4-flash, and commandcode free entries; `docs/registries/role-model-pool.json` free_rotation; `tools/role-model-pool.ps1`; `tools/role-model-pool-tests.ps1:190-197` | No `hy4.1-flash` entry in the free bucket/role pool. D-245 records that the provider model catalog rejected it as unavailable; the available registered free entries are used instead. This is an operational/catalog gap rather than background enforcement. |
| D-244 | Verifier/explorer models restricted to free rotation + qwen4-local; remove hy4-flash pins | **Mechanical guard, unwired** | `docs/registries/role-model-pool.json` restricts verifier/explorer to free_rotation entries + `basalt/qwen4-local#low`, source decisions include D-243/D-247; `tools/role-model-pool.ps1:269-270` exits 5 for out-of-pool config pin and 3 for exhausted pool, exit 2 for forbidden model hygiene; `tools/role-model-pool-tests.ps1:120-129,190,197` validates `config/profiles/legacy-basalt.json` and forbidden pins; policy docs `docs/workflow/agent-orchestration-policy.md:62-67` and `docs/workflow/worker-model-allocation.md:32-38` | Guard exists with tests, but no runtime consumer was found calling `role-model-pool.ps1` from `worker-model-select.ps1`, `auto-dispatch.ps1`, `harness.ps1`, or CI `check.ps1`. It is standalone/manual. Live config pins (verifier/explore/general/documenter = `opencode-go/iceman-contributor-free`, implementer/build/orchestrator = `commandcode/deepseek/deepseek-v4.1-flash`, plan = `vercel/...-1214`) were not gated by this script at runtime. |
| D-245 | Operational note: hy4.1-flash unavailable in subagent catalog; use registered free entries or qwen4-local; no hy4-flash pins | **Partial / operational** | Live decision log line 192; `tools/role-model-pool-tests.ps1` rejects deprecated hy4-dot-1 pins and validates profile verifier membership; free bucket/role pool contain registered free entries and qwen4-local fallback | No new hy4.1 availability check/consumer is wired. The role-pool artifact models the fallback membership, but the runtime catalog failure is not deterministically detected or reported by a guard. |
| D-246 | GitHub Issues authoritative for claims/status; local tasks mirror; fail-closed claim propagation; sync-from-github | **Mechanical** | `modules/factory-core/engine/harness.ps1:159-161,197` (`-SyncFromGitHub`/`HARNESS_GH_AUTHORITATIVE`; `-LocalOnlyClaim` explicit offline bypass); `:2379-2395` claim refusal when issue-backed task lacks linked issue/repo; `:2491-2492` and `:4496-4497` bypass warnings; `:2618-2727` `Sync-FromGitHub` reconciliation/journal; `:7670-7676` command dispatch auto-sync for list/next/claim; tests `modules/factory-core/engine/harness-tests.ps1:5506+` T538 claim/status tests | Implemented fail-closed with explicit offline bypass and warnings. Remaining risk is caller discipline: bypass warnings are not a hard refusal when operating offline, and propagation depends on configured tracker/repo resolution. |
| D-247 | High-privacy/PII work dispatches only local or verified-ZDR models; `qwen4-workers` obsolete; 2026-12-30 amendment admits verified-ZDR remote models | **Prompt-only / no consumer** | Live decision log lines 217-221,226-230: compliant local `basalt/qwen4-local`; verified-ZDR `opencode-go/hy4-flash`, `opencode-go/deepseek-v4.1-flash` valid through 2026-12-31; NOT ZDR `iceman-contributor-free`, `beam-contributor`, `commandcode/*:free`; factory defaults (general/explore/verifier/documenter) are iceman and require explicit ZDR override. Repository grep found no ZDR/privacy routing gate; `docs/registries/worker-models/model-category-buckets.json:211-265` still lists obsolete `basalt/qwen4-workers`; `docs/registries/role-model-pool.json` allows non-ZDR iceman/beam | No mechanical classifier for high-privacy task/project, no ZDR allowlist/expiry check, no `qwen4-workers` prohibition, no consumer blocking non-ZDR defaults for high-privacy dispatch. This is the highest-severity prompt-only gap. |
| D-249 | At most 2 concurrent workers/subagents per host for local dispatch (matches server max-running/slots=2); further dispatches wait | **Prompt-only / no consumer** | Live decision log lines 223-224; code defaults remain 20 (`modules/factory-tools/tools/agent-budget.ps1:18,44`; `modules/factory-core/engine/harness.ps1:63`; `tools/auto-dispatch.ps1:361`; `tools/idle-work-scheduler.ps1:39`); live main state read as `maxTotal=50` and `maxParallel=20`; no cap-2 consumer found | No cap-2 default, state field, queue backpressure, or test exists. Existing agent-budget enforces only global `maxTotal` (and per-parent child cap 2), not the host-local concurrent-worker limit. This is a direct prompt-only/resource-control gap and interacts with D-230/D-238 (remote/light policy still allows parallel dispatch; local must cap at 2). |

### D-083..D-085 routing context

D-083 (off-peak `commandcode/deepseek/deepseek-v4.1-flash` paid fallback and Perry Vercel pin), D-084 (routing audit gaps: stale docs, repo->live sync, unscheduled fallback watcher, top-level pin not schedule-managed, dispatcher bypass), and D-085 (top-level model joins schedule; branch/PR holding decisions) are context for T1097. The selector has deterministic DeepSeek peak-gate wiring at `modules/factory-tools/tools/worker-model-select.ps1:75-81,459-501` (it shells out to `modules/factory-tools/tools/model-schedule/deepseek-peak-gate.ps1`, fails closed by blocking DeepSeek when the gate is unavailable, and exposes `deepseek_gate` output), and `tools/model-schedule/set-time-routed-model.ps1:6` is a compatibility shim to the module implementation. D-084's automation/sync gaps are routing-ops concerns, not D-23x/D-24x policy enforcement points, and were not re-verified live.

## 3. Minimal machine-readable policy artifact

The goal is one canonical JSON record per decision policy that can be consumed by gates/tests without restating policy in prose. The artifact is deliberately small: identity, testable statement, scope, one enforcement contract, one drift guard, and evidence.

### 3.1 Schema (v1)

Required fields:

| Field | Type | Meaning |
|---|---|---|
| `schema_version` | integer | `1` for this shape. |
| `policy_id` | string | Stable ID, e.g. `D-249` or `dispatch.local_concurrency`. |
| `decision_refs` | string[] | Canonical decision IDs covered, including amendments/supersessions. |
| `status` | string | `active`, `amended`, `superseded`, or `expired`; superseded/expired records stay for history. |
| `statement` | string | One-sentence invariant that can be asserted mechanically. |
| `scope` | object | `applies_to`/`excluded` string arrays plus optional `conditions` (host, model locality, task metadata, date window). |
| `enforcement` | object | `point` (`pre-dispatch`, `claim`, `merge`, `config-load`, `human-auth`, `ci`), `mode` (`block`, `warn`, `record`), `consumers` (repo-relative script paths), and `check` object with optional `script`, `args`, `fail_closed` boolean, `state_paths` array. |
| `drift_guard` | object | `test` (repo-relative test path), `assertion` (what the test must prove), and optional `wired_in` (`tools/check.ps1`/CI job). |
| `evidence` | object[] | `{path, lines, note}` references to decision text or code. |
| `owner_approved_at` | string | ISO date of owner approval/amendment. |

Optional fields: `supersedes` (string[]), `expires_at` (ISO date for time-limited approvals such as D-247's DeepSeek ZDR validity through 2026-12-31), `priority`, `notes`. Unknown fields should be rejected or warned by the validator so the artifact does not become a second unstructured decision log.

### 3.2 Example (target shape for D-249)

```json
{
  "schema_version": 1,
  "policy_id": "D-249",
  "decision_refs": ["D-249", "D-230", "D-238"],
  "status": "active",
  "statement": "At most 2 concurrent local workers/subagents may run per host; further local dispatches wait for a free slot.",
  "scope": {
    "applies_to": ["local-dispatch", "subagent"],
    "excluded": ["verified-remote-model-dispatch"],
    "conditions": ["model-provider-is-local", "remote-or-light-dispatch-follows-2026-12-27-policy"]
  },
  "enforcement": {
    "point": "pre-dispatch",
    "mode": "block",
    "consumers": [
      "modules/factory-tools/tools/agent-budget.ps1",
      "tools/auto-dispatch.ps1",
      "modules/factory-core/engine/harness.ps1"
    ],
    "check": {
      "script": "modules/factory-tools/tools/agent-budget.ps1",
      "args": ["-Acquire", "-LocalDispatch"],
      "fail_closed": true,
      "state_paths": [".harness/agent-budget.json"]
    }
  },
  "drift_guard": {
    "test": "tools/agent-budget-tests.ps1",
    "assertion": "A third concurrent local acquire is refused/queued while two are active; remote/light dispatch is not blocked by this cap.",
    "wired_in": "tools/check.ps1"
  },
  "evidence": [
    {"path": "C:/Users/Blu/AppData/Local/Temp/opencode/T1097/DECISIONS-live.md", "lines": "223-224", "note": "D-249 owner decision"}
  ],
  "owner_approved_at": "2026-12-30"
}
```

### 3.3 Consumers

| Consumer | Current role | Policy artifact action |
|---|---|---|
| `tools/dispatch-gate.ps1` | Host-load gate, owner-lease/NO-OWNER guard, resident-model handling, `-DispatchExempt` short-circuit | Read D-232/D-236/D-238 admission artifact; emit canonical policy ID/reason instead of hardcoded `D-236 remote inference`; keep D-238 scope explicit. |
| `tools/dispatch-gate-fast.ps1` | Fast preset constants/ramp | Correct D-236 attribution in header/usage and tests; consume preset parameters from artifact if configurable. |
| `tools/dispatch-throttle.ps1` | FIFO queue, stagger, telemetry, exemption labeling | Consume same admission/exemption artifact; align labels at `:1177-1182`; queue local-heavy while not holding light/remote. |
| `tools/dispatch-gate-exempt.ps1` + `tools/dispatch-exempt.json` | Deterministic D-238 switch | Stay task-agnostic; policy file/ledger records only D-238 deterministic-test scope; no task/child-kind allowlists. |
| `modules/factory-tools/tools/agent-budget.ps1` | Global cap (`maxTotal` default 20), per-parent child cap default 2, invokes dispatch gate | Add local-concurrency cap/scope (D-249) separate from global cap; consume D-238 cap rule; fail-closed on artifact/state errors. |
| `tools/auto-dispatch.ps1` | Ready-task planner + per-ticket gate calls, default `maxParallel=20` | Bound local dispatch by D-249; preserve remote/light parallel allowance; surface policy reason in plans. |
| `modules/factory-core/engine/harness.ps1` | Auto-promotion, claims/status, GitHub sync, maxParallel default 20 | D-231/D-246 already mechanical; read local-concurrency policy for worker planning; keep explicit offline bypass warnings. |
| `modules/factory-tools/tools/worker-model-select.ps1` | Registry/bucket/host-profile chain builder, DeepSeek peak gate, GPU-local opt-in | Consume D-247/D-243/D-244/D-245 allowlists and expiry; reject obsolete `qwen4-workers`; call role-pool validation before returning dispatch choice; respect D-234 llama-local exclusion. |
| `tools/role-model-pool.ps1` | Standalone role-pool validator with exit codes 2/3/5 | Wire into selector, dispatch gate, and CI config validation; extend with ZDR/high-privacy policy inputs. |
| `tools/model-drift-guard.ps1` | Validates managed model IDs/top-level/orchestrator pin | Extend or pair with artifact-driven assertions for D-233/D-237 limits and model allowlists. |
| `tools/merge-readiness.ps1` / `tools/merge-proof.ps1` | Mechanical admission/context/docs/GitHub checks and strict merge proof | Add deterministic G7 path classification/owner-review requirement if owner approves scripted G7; otherwise record G7 as an explicit process gate in artifact. |
| `modules/factory-skills/skills/human-auth/human-auth.ps1` | Ledger/card/decision/consume/verify verbs | Keep ledger security behavior; add optional presentation linter/check for D-241 preamble fields without weakening explicit-decision parsing. |
| `modules/factory-tools/tools/deployed-tools-drift-check.ps1`, `doctor.ps1` | Source/live tree hash drift checker and separate doctor tree compare | Wire gate-family drift checker into CI/`check.ps1` and post-deploy verification; avoid duplicate divergent comparison logic. |
| `tools/check.ps1`, `.github/workflows/ci.yml`, `tools/syntax-guard.ps1` | Auto-discovery test runner, CI workflows, AST parse guard | Run policy artifact schema/drift tests and AST forbidden-operation guard on changed scripts. |

## 4. Ranked deterministic shift-left candidates

Ranked by deterministic leverage (0-token gates before prompt text), severity of the uncovered risk, and implementation effort.

| Rank | Candidate | Decisions | Deterministic mechanism | Effort | Risk if skipped / implementation risk |
|---|---|---|---|---|---|
| 1 | Enforce host-local worker cap of 2 in dispatch admission | D-249 (+ D-230, D-238 interaction) | Add local-slot accounting to `agent-budget.ps1`/admission state and bound local workers in `auto-dispatch.ps1` and `harness.ps1`; state-driven test proving third local acquire waits/refuses while remote/light remains allowed. Keep global 20 cap separate. | S-M | **High if skipped:** live 20/50 defaults violate newest owner directive and can overload host. **Implementation risk:** a global cap-2 would wrongly throttle remote/light dispatch; artifact scope + tests prevent this. |
| 2 | Wire ZDR/high-privacy and role-pool enforcement into dispatch selection | D-247 (+ D-243, D-244, D-245), D-242 | Add deterministic high-privacy/task flag + model allowlist checker (local `basalt/qwen4-local`; verified-ZDR `opencode-go/hy4-flash`, `opencode-go/deepseek-v4.1-flash` with 2026-12-31 expiry; deny iceman/beam/commandcode free and obsolete `qwen4-workers`); invoke `role-model-pool.ps1` from `worker-model-select.ps1`/gate/CI; test config pins and dispatch choices. | M | **High if skipped:** PII/high-privacy content could route to non-ZDR defaults without any runtime gate. **Implementation risk:** time-limited ZDR approval must be represented by `expires_at`; explicit override path must be audited. |
| 3 | Correct and encode D-236/D-238 supersession in gate/throttle admission | D-236, D-238, D-232 (+ 2026-12-27 supersession) | Replace drifted `D-236 remote inference` exemption reason and D-234 fast-preset label with artifact-backed reasons; implement/verify policy: light/remote free in parallel, local heavy queued by headroom, D-238 deterministic-test task-agnostic exemption with cap via agent-budget. Add table-driven tests for light/remote/local-heavy/exempt cases. | M | **Medium-high if skipped:** either heavy local work bypasses admission or allowed light/remote work is held; misleading labels corrupt audit. **Implementation risk:** scope mistake on exemption could bypass owner-lease/residency guards, so keep owner-lease/NO-OWNER and resident BLOCK first. |
| 4 | Extend policy/config drift guard for model limits and obsolete/excluded models | D-233, D-237, D-234, D-242 (+ D-247 obsolete entry) | Extend `model-drift-guard.ps1`/add artifact-driven test asserting: no cloud explicit context caps (D-237); `qwen4-local` limit matches D-233 (`245760/16384`); obsolete `qwen4-workers` absent/quarantined (D-247); llama-local excluded while opencode-go available (D-234); registry/docs agree. Fix stale `legacy-basalt.json` and bucket entries in same change once owner confirms exact local limit values. | S-M | **Medium if skipped:** config/profile drift silently misallocates context and re-enables excluded/obsolete models; only static data risk, no immediate PII exposure. **Implementation risk:** D-233 vs D-237 local-limit interaction should be confirmed against live config before locking assertions. |
| 5 | Add AST/CI forbidden-operation guard for Defender hard rule | D-239 | Extend `tools/syntax-guard.ps1`/CI changed-script check to reject forbidden Defender service stop/disable command patterns while allowing documented `Get-Mp*`, scan, exclusion, and scheduled-task operations; hermetic positive/negative fixtures; keep AGENTS hard rule as defense-in-depth. | S | **Medium-high if skipped:** a recurrence can be quarantined/blocked at runtime (as happened before) and hard rule remains solely prompt-dependent. **Implementation risk:** false positives on docs/tests; scope guard to executable script AST/command invocation and keep allowlist explicit. |

**Lower-ranked / follow-on candidates (not in top 5):**

- **D-240:** wire existing `deployed-tools-drift-check.ps1` into `tools/check.ps1`/CI and post-deploy validation; `doctor.ps1` integration needs G7 owner review per D-240. Low effort, low runtime risk.
- **D-220:** if owner wants G7 mechanical, add path-whitelist + human-auth grant assertion to `merge-readiness.ps1`; otherwise keep G7 explicitly process-only and ensure PR templates/merge proof record owner review. Medium effort, policy-governance risk.
- **D-241:** add a presentation lint/helper for the five preamble fields before the verbatim card; do not change ledger decision parsing. Low effort, low security risk.
- **D-246:** already mechanical; add default-on-sync smoke test and surface `-LocalOnlyClaim` bypass count in report telemetry rather than changing fail-closed semantics.
- **D-243/D-245:** refresh provider catalog/registry entry for `hy4.1-flash` when available; until then keep D-247 verified-ZDR allowlist explicit and expire-checked.

## 5. Disagreements with angle A

These are points where angle B's repository evidence differs from or narrows the characterization reported by angle A:

1. **D-242 is not absent/prompt-only.** Chain membership is registry/host-profile-driven and covered by selector tests (`worker-model-allocation-tests.ps1:113-145,207-215,646-690,728`), and live host profiles intentionally contain provider lists rather than chains. The real issue is that the registry is polluted by D-234 llama-local and D-247 obsolete `qwen4-workers` entries, not that D-242 lacks enforcement wiring.
2. **The D-249 cap gap is broader than gate wave parameters.** It is not just `MaxWaveProcs` or a throttle constant: defaults are 20 in `agent-budget.ps1:44`, `auto-dispatch.ps1:361`, `idle-work-scheduler.ps1:39`, and `harness.ps1:63`, and live main state read as `maxTotal=50` / `maxParallel=20`, with no cap-2 consumer anywhere. A fix limited to `dispatch-gate-fast.ps1` would not close D-249.
3. **D-238 is mechanically implemented but not policy-clean.** The task-agnostic wrapper, policy file, tests, owner-lease precedence, and agent-budget cap exist. The disagreement is with treating D-238 as either fully compliant or merely prompt-only: it is implemented, but its reason label drifts to D-236/remote inference and the 2026-12-27 supersession narrows its scope to deterministic-test dispatches. It needs scope/label correction, not a new mechanism from scratch.
4. **D-244 is a real standalone guard, not prompt-only; D-247 is the prompt-only gap.** `role-model-pool.ps1` and its tests enforce free-rotation + qwen4-local membership and forbidden pins with distinct exit codes, but they are not called from runtime dispatch/config paths. Separately, D-247 ZDR/local-only privacy routing has no executable consumer at all and the pool still allows non-ZDR iceman/beam models.
5. **D-240 is partial/unwired rather than missing or fully integrated.** `deployed-tools-drift-check.ps1` exists with hash drift verification, but no CI/`check.ps1` invocation was found, and `doctor.ps1` contains a separate generic compare-tree implementation rather than calling the gate-family checker.
