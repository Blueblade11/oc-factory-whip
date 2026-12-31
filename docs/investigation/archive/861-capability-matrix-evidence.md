# 861 - Capability Matrix: Evidence Appendix (archive)

On-demand archive for [`../861-capability-matrix.md`](../861-capability-matrix.md):
sections 5a (concrete evidence notes / spot checks), 6 (coverage map),
8 (source inventory snapshot) and 9 (inspection scope), preserved verbatim.
Issue #861 (T933).

## 5a. Concrete evidence notes (spot checks)

| Claim | Evidence note (path / line / observed) |
|---|---|
| OpenCode baseline version | `opencode --version` observed: `opencode v2.6.7` (2026-12-27). |
| Engine is deterministic task state machine | `modules/factory-core/engine/harness.ps1` header states statuses/transitions, dependency/claim/verification gating, journal-derived rebuild; command dispatch includes `claim/impl-done/verify/complete/reopen/reassign/sync-from-github` (observed around lines 722-944 and 7320-7337). |
| File-claim conflict control exists | `modules/factory-core/engine/harness.ps1:5921` defines `Invoke-ClaimsCheck`. |
| Merge admission is fail-closed | `modules/factory-tools/tools/merge-readiness.ps1` checks admission record first; missing/unreadable/non-ACCEPT => FAIL (`Gate` sets fail; exits 1). Record path: `.harness/evidence/admission/<task>-<ref>/record.json`. |
| Dispatch gate has explicit GO/HOLD/BLOCK semantics | `tools/dispatch-gate.ps1` header: HOLD exit 2, GO exit 0; residency conflict is hard BLOCK exit 3 (T588/#785); baseline/cooldown/ramp/throttle described; no process kill, no harness-state mutation. |
| Worktree isolation is plugin-backed | `config/opencode.json.template` includes `github:KelpHect/opencode-worktrees#v0.2.2` with `isolatedAgents=["implementer","general","build"]`. |
| Permission guardrails exist in config template | `config/opencode.json.template` sets `permissions` to `ask` for secret reads (`*api-key*`, `*.pem`, `.ssh/*`, etc.) and destructive/sensitive shell (`git push`, `git reset --hard`, `Remove-Item`, service stop/restart, `ssh/scp`, etc.). |
| Module/shim architecture | `tools/merge-readiness.ps1` and `tools/worker-model-select.ps1` are compatibility shims forwarding to `modules/factory-tools/tools/*` with same args/exit contract (T068). |
| Board authority policy | `C:\Users\Blu\.config\opencode\AGENTS.md` (runtime) states GitHub Issues authoritative (D-246/T538), `.harness/tasks.json` local mirror, reconcile via `modules/factory-core/engine/harness.ps1 sync-from-github`; claims/status propagate fail-closed. |
| Central engine mirror used operationally | `C:\Users\Blu\.config\opencode\AGENTS.md` (runtime) directs harness engine use from `D:\oc-factory-whip.worktrees\origin-main\orchestration\harness\harness.ps1` (engine v2.2.8) rather than stale main checkout; this is an operational policy/evidence pointer, not re-validated by running both here. |

## 6. Coverage map (required areas)

| Required coverage area | Inspected sources (representative) | Classification outcome summary | Confidence / caveat |
|---|---|---|---|
| Task management | `modules/factory-core/engine/harness.ps1`, `modules/factory-core/engine/README.md`, `.harness/WORKFLOW.md`, AGENTS.md board rules | FW deterministic enforcement + policy around native agent/session primitives | High for code/policy presence; no live mutation test in this task. |
| Verification | `modules/factory-core/engine/harness.ps1` verify/complete paths, `modules/factory-agents/agents/verifier.md`, `tools/merge-readiness.ps1` | FW deterministic enforcement (state gate + admission/readiness) + process role separation | High for gating design; semantic verification quality unmeasured. |
| Durability/recovery | `modules/factory-core/engine/README.md` (disk/journal/mirror), `modules/factory-core/engine/state_index.py`, checkpoint notes in harness header, backup/doctor scripts | FW deterministic enforcement for state; scripts/policy for ops recovery | Medium-high; no induced-failure recovery drill here. |
| Parallel execution | `config/opencode.json.template` worktrees plugin, `tools/dispatch-gate.ps1`, `tools/dispatch-throttle.ps1`, budget/queue tools | Native subagents/worktrees + FW enforcement/policy for safe concurrency | Medium; real throughput/conflict rates deferred to Workstream 4. |
| Model/resource orchestration | `tools/worker-model-select.ps1` shim, `tools/dispatch-gate.ps1` residency block, `tools/agent-fallback-swap.ps1`, compaction config | Mix of native model selection/config + FW policy/enforcement | Medium; no runtime model-fallback exercise. |
| Project inheritance/portability | `tools/bootstrap.ps1`, `tools/factory-modules.ps1`, `tools/demo-central-engine.ps1`, `modules/*` layout, module shims, template/config | Mostly FW integration/policy; portability partly gap | Low-medium for portability claim; Windows/PS bias evident; no verified single install/sync entrypoint script found. |
| Governance | `config/opencode.json.template` permissions, AGENTS G7/human review, `tools/decision-gate.ps1`, merge-readiness | Native permission prompts + FW policy/deterministic gates | Medium-high; operator dependence remains by design. |
| Observability | `tools/dispatch-telemetry.ps1`, `tools/dashboard/` (launch.ps1/app.js/index.html), usage audit/export scripts (`tools/deepseek-usage-audit.py`, `tools/console-usage-export.py`, `tools/worker-model-audit.ps1`), gate reason codes/state files | FW integration/policy tooling; some machine-local state | Medium; no dashboard/runtime telemetry capture in this task. |


## 8. Source inventory snapshot (evidence of inspection)

| Source | What it showed | Why it matters to #861 |
|---|---|---|
| `opencode --version` | `opencode v2.6.7` | Pins the vanilla baseline version. |
| `modules/factory-core/engine/harness.ps1` (432,975 B) | Task engine: statuses, claims, verify/complete/reassign/sync command paths, checkpoints/evidence semantics | Core FW deterministic enforcement surface. |
| `modules/factory-core/engine/harness-tests.ps1` (457,907 B) | Large engine self-test suite present | Regression guard exists (not executed this task). |
| `modules/factory-core/engine/README.md` | Declares task model, disk state, mirror, edit-safety rules | Primary operator/developer contract for harness behavior. |
| `modules/factory-agents/agents/*.md` | orchestrator/implementer/verifier/documenter/time-routed role definitions | Role separation/integration layer. |
| `tools/` (165 files: 55 compatibility shims + 110 non-shim scripts/tests/docs; measured) + `modules/factory-tools/tools/*` | Broad script surface (dispatch, budget, context, doctor, backup, merge, watchdog, usage) | Shows FW is an operational system, not only prompts. |
| `tools/dispatch-gate.ps1` | GO/HOLD/BLOCK semantics, residency conflict block (T588/#785), baseline/cooldown/ramp | Concrete safety enforcement for parallel dispatch + local-model invariant. |
| `modules/factory-tools/tools/merge-readiness.ps1` | Admission-record fail-closed gate before GitHub PR checks; context/docs lint gates | Concrete merge-safety enforcement. |
| `config/opencode.json.template` | default agent, compaction/tool output limits, ask-permissions, worktrees plugin | Native OpenCode config used as FW control surface. |
| `.github/workflows/ci.yml` | Single CI workflow present | External check exists; governance depth limited/needs audit. |
| `C:\Users\Blu\.config\opencode\AGENTS.md` (runtime instruction; loaded into this session) + repo `config/AGENTS.md` (repo copy, different content/size) | Stop-all, board authority, dispatch gate, model routing, G1-G8, no-self-verify, delegation rules | Policy layer that binds primitives into operating protocol. (Doc references to "AGENTS.md" mean the runtime copy unless stated; repo copy is `config/AGENTS.md`.) |

## 9. Inspection scope

Inspected (real): modules/factory-core/engine/harness.ps1, modules/factory-core/engine/README.md, modules/factory-core/engine/harness-tests.ps1, modules/factory-core/engine/state_index.py; modules/factory-agents/agents/*.md; modules/factory-tools/tools/* (selected); 	ools/* (inventory + selected headers: 	ools/dispatch-gate.ps1, 	ools/worker-model-select.ps1, 	ools/merge-readiness.ps1 shim); config/opencode.json.template; .github/workflows/ci.yml; skills/*; docs/investigation/* listing; .harness/WORKFLOW.md; main-checkout D:\oc-factory-whip\.harness\tasks.json (T933 read-only).

Path audit (qualitative): repo-relative file/dir paths cited as existing worktree artifacts checked with Test-Path. Not file-existence claims: command strings, globs, plugin/repo/commit slugs, parameter names, conceptual .harness/* state-model names. Conceptual .harness/* state files may exist in initialized/main checkout but this worktree has only .harness/WORKFLOW.md and .harness/evidence/. 	ools/dispatch-gate-state.json is machine-local/may be absent. Host-absolute paths checked: C:\Users\Blu\.config\opencode\AGENTS.md, D:\oc-factory-whip\.harness\tasks.json, D:\oc-factory-whip.worktrees\origin-main\orchestration\harness\harness.ps1 (all exist). File+line refs spot-checked (e.g. modules/factory-core/engine/harness.ps1:5921).

Not run: harness-tests execution, live GitHub sync, live merge-readiness, fresh-project bootstrap, upstream docs fetch, provider fallback runtime test.
