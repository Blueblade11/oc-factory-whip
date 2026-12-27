# 861 — Vanilla OpenCode vs Factory Whip Capability Matrix (Deliverable 1)

- **Date:** 2026-12-27 | **Issue:** Blueblade11/oc-factory-whip#861 (P1/D1) | **Board:** T933 (main `.harness/tasks.json`, InProgress, verify [1,2,6]) | **Role:** implementer (evidence inventory; no runtime benchmark claims)

## 1. Versioned baseline (observed)

| Baseline item | Evidence | Notes |
|---|---|---|
| OpenCode CLI version | `opencode --version` => `opencode v2.6.7` (2026-12-27) | Exact tested version. |
| Repo under inspection | `git log --oneline -1` => `be46bb0` | This worktree commit. |
| Harness engine | `modules/factory-core/engine/harness.ps1` (432,975 B), `modules/factory-core/engine/harness-tests.ps1` (457,907 B), `modules/factory-core/engine/README.md` (81,239 B), `modules/factory-core/engine/state_index.py` (64,013 B) | Deterministic PS + optional Python mirror; self-tests present. |
| Tooling surface | `tools/` = 165 files (55 `Compatibility shim` wrappers -> `modules/factory-tools/tools/`; 110 non-shim scripts/tests/docs). Measured via `Get-ChildItem` + Select-String. | Example: `tools/merge-readiness.ps1` -> `modules/factory-tools/tools/merge-readiness.ps1`. |
| Agent defs | `modules/factory-agents/agents/{orchestrator,implementer,verifier,documenter,time-routed}.md`; retired: `orchestration/retired/agents/{specialist-coder,specialist-light}.md` | 5 active roles. |
| Repo skills / CI | `skills/{game-design,godot,harness-rules,human-auth,local-remote-toggle,xqc-swarm}`; `.github/workflows/ci.yml` (1 workflow) | Policy/scripts-heavy governance. |
| OpenCode config template | `config/opencode.json.template` (`default_agent=orchestrator`, compaction/tool_output limits, ask-permissions, `opencode-worktrees` plugin) | FW policy/config on native OpenCode surface. |

**Assumption:** "Vanilla OpenCode" = stock OpenCode v2.6.7 primitives (agents/subagents, sessions, permissions, plugins, MCP, skills/commands, worktrees, model config). Not fully re-benchmarked here; native claims marked as product primitives. Upstream ref: https://opencode.ai/docs (not fetched).

**AGENTS path note:** runtime policy = `C:\Users\Blu\.config\opencode\AGENTS.md` (6579 B, loaded). Repo copy = `config/AGENTS.md` (2324 B, different). Doc uses explicit runtime path or explicit `config/AGENTS.md`; no bare unqualified AGENTS.md path token.

## 2. Classification scheme (5-way)

| Class | Meaning |
|---|---|
| **Native OpenCode** | Available in vanilla OpenCode without FW code/policy. |
| **FW integration/policy** | Uses native primitives + FW workflow/conventions/operator policy. |
| **FW deterministic enforcement** | Code/state/evidence gates that fail closed or mechanically constrain behavior. |
| **External dependency** | Depends on GitHub, OS/runtime tools, providers, or local infra. |
| **Gap / roadmap** | Incomplete, manual, experimental, unverified, or not yet portable. |

**Distinction (required):** "Not native/integrated in vanilla OpenCode" != "cannot be built with plugins, MCP, or scripts." FW is mainly an integration+enforcement layer on extensible primitives.

## 2a. Vanilla OpenCode baseline surface (v2.6.7, not re-benchmarked)

| Vanilla capability | FW relevance | Note |
|---|---|---|
| Agents (primary/subagents) | FW role defs on top | Native; FW contracts are policy. |
| Subagent delegation/parallel sessions | Parallel work | Native; FW adds gate/budget/worktree discipline. |
| Permissions/ask rules | Secrets/destructive guardrails | Native mechanism; FW config policy. |
| Plugins/MCP/skills/commands | Worktree plugin + skills | Native extensibility; plugin may be external dep. |
| Worktrees (plugin ecosystem) | `opencode-worktrees` used | Extension point; external plugin dep. |
| Session/model config/compaction | Budget/context tuning | Native; FW tunes. |
| Built-in file/shell/web tools | Execution substrate | Native. |

*Boundary:* consistent with v2.6.7 product surface + this runtime; no separate vanilla-only benchmark. Docs: https://opencode.ai/docs.

## 3. Capability matrix (evidence-backed)

### 3.1 Task management / board authority

| Capability | Class | User problem | Implementation | Enforcement | Evidence | Notes |
|---|---|---|---|---|---|---|
| Specialized agent roles (orchestrator/implementer/verifier/documenter) | Native OpenCode + FW integration/policy | Separate planning, coding, verification, docs roles | OpenCode agent primitive; FW role defs: `modules/factory-agents/agents/orchestrator.md`, `modules/factory-agents/agents/implementer.md`, `modules/factory-agents/agents/verifier.md`, `modules/factory-agents/agents/documenter.md`, `modules/factory-agents/agents/time-routed.md` | FW policy assigns roles/briefs; OpenCode loads agent configs | `modules/factory-agents/agents/orchestrator.md`, `modules/factory-agents/agents/implementer.md`, `modules/factory-agents/agents/verifier.md`, `modules/factory-agents/agents/documenter.md`, `modules/factory-agents/agents/time-routed.md` | Role primitive is native; FW role contracts/prompts are FW policy. |
| Persistent task graph with statuses/deps/attempts | FW deterministic enforcement | Prevent lost/ambiguous work state across sessions/compaction | `modules/factory-core/engine/harness.ps1`; state `.harness/tasks.json`, `journal.jsonl`, `.harness/TASKS.md` | Engine-enforced status transitions, dep checks, append-only journal, rendered board | `modules/factory-core/engine/harness.ps1` header (task model) + command switch cases (`claim` ~722, `impl-done` ~742, `verify` ~776, `complete` ~842, `reopen` ~887, `reassign` ~944; dispatch ~7320-7337); `modules/factory-core/engine/README.md` "Task model" / "Per-project state" | Not a vanilla OpenCode board. |
| File-claim conflict control | FW deterministic enforcement | Avoid two workers editing same scope | `modules/factory-core/engine/harness.ps1` (`Invoke-ClaimsCheck`) | Claim/transition logic refuses conflicting active claims | `modules/factory-core/engine/harness.ps1:5921` (`function Invoke-ClaimsCheck`) | Depends on harness use. |
| Board authority = GitHub Issues; local mirror reconciled | FW integration/policy + deterministic enforcement + external dependency | Single source of truth for claim/status across humans/agents | `modules/factory-core/engine/harness.ps1` `sync-from-github` (dispatch ~7320); policy in `C:\Users\Blu\.config\opencode\AGENTS.md` (runtime) / `.harness/PROJECT.md` (main checkout) | `claim`/status paths sync before acting when GH-authoritative; fail-closed propagation (no silent local-only drift except explicit offline flag) | `modules/factory-core/engine/harness.ps1` switch: `sync-from-github`/`claim` (~7320-7328); `C:\Users\Blu\.config\opencode\AGENTS.md` (runtime) "Board authority (D-246 / T538...)"; main `.harness/PROJECT.md` tracker=`Blueblade11/oc-factory-whip` | Needs GitHub/auth; local JSON is mirror. |
| Deterministic reassignment / recovery transitions | FW deterministic enforcement | Recover wrong-identity claims without out-of-band JSON edits | `modules/factory-core/engine/harness.ps1` `reassign` command | Updates `assignedAgent` only; preserves verification records/attempts; journaled | `modules/factory-core/engine/harness.ps1` case `reassign` ~944/~7337; README "reassign (T456 / #574)" | Narrow mutation; no verify bypass. |
| Human-readable rendered state | FW deterministic enforcement | Operators can inspect state without model memory | `modules/factory-core/engine/harness.ps1 report` -> `.harness/TASKS.md`, `.harness/PROJECT_STATE.md`, `.harness/DELIVERABLES.md` | Generated from engine state | `modules/factory-core/engine/README.md` "Per-project state" lists rendered outputs | Freshness depends on running report. |

### 3.2 Verification / merge gates

| Capability | Class | User problem | Implementation | Enforcement | Evidence | Notes |
|---|---|---|---|---|---|---|
| Declared verification stages (1-6) + verify records | FW deterministic enforcement | Make "done" depend on evidence, not agent claim | `modules/factory-core/engine/harness.ps1` (`verify` command, stage records), `.harness/evidence/<task>/` | `complete` refused unless task Verified; verify records persisted | `modules/factory-core/engine/harness.ps1` header ("no completion without evidence"), command cases `verify`/`complete` (~776/~842/~7330/~7333), README "Verification stages" | State-machine enforced; evidence quality still needs judgment. |
| Independent verifier role (no self-verify) | FW integration/policy (+ process gate) | Reduce self-approval bias | `modules/factory-agents/agents/verifier.md`; AGENTS.md rule "Independent `verifier`... no self-verify" | Policy/role separation; harness records verifier identity (`-By`) | `modules/factory-agents/agents/verifier.md`; `C:\Users\Blu\.config\opencode\AGENTS.md` (runtime) Loop rule | Same-agent verify blocked by harness checks (reassign/T074 note) + role policy. |
| Merge admission record (I85C) required before readiness | FW deterministic enforcement | Block merges without persisted admission decision | `tools/merge-readiness.ps1` (shim) -> `modules/factory-tools/tools/merge-readiness.ps1`; evidence `.harness/evidence/admission/<task>-<ref>/record.json` | Readiness fails closed if admission record missing/unreadable/non-ACCEPT; runs before GitHub query | `modules/factory-tools/tools/merge-readiness.ps1` lines 1-120 (admission gate, `Get-AdmissionDirName`, fail-closed) | Local gate only; does not merge. |
| PR merge readiness gates G1-G8 / review/CI checks | FW deterministic enforcement + external dependency | Prevent unsafe/unaudited merges | `modules/factory-tools/tools/merge-readiness.ps1`; policy `docs/workflow/autonomous-merge-policy.md` (referenced) | GraphQL/`gh` checks for base/mergeable/review/status; context-budget/docs-lint gates; exits 0/1 | `tools/merge-readiness.ps1` header + Gate() + context/docs lint hooks; AGENTS.md "Merges: G1–G8..." | Needs GitHub PR/CI/auth; some gates are process/operator-confirmed. |
| G7 human-review path guard | FW deterministic enforcement (path policy) + integration/policy | Force owner review for sensitive paths | `merge-readiness` / policy docs; AGENTS.md lists G7 paths | Sensitive paths require explicit human review; merge via PR API only | `C:\Users\Blu\.config\opencode\AGENTS.md` (runtime) "G7 paths..." and "Merges..." | Policy-critical; not fully re-executed here. |

### 3.3 Durability / recovery

| Capability | Class | User problem | Implementation | Enforcement | Evidence | Notes |
|---|---|---|---|---|---|---|
| Disk-backed state survives restart/compaction | FW deterministic enforcement | Resume after interruption without model-memory reliance | `.harness/tasks.json`, `journal.jsonl`, evidence dirs; harness report/list/next | File state is source of truth; journal append-only; AGENTS.md instructs re-read after interruption | `modules/factory-core/engine/README.md` "State lives on disk..."; `C:\Users\Blu\.config\opencode\AGENTS.md` (runtime) "Task state lives in files..." | Depends on harness use. |
| Journal + migration/verify-mirror for SQLite optional mirror | FW deterministic enforcement | Detect/recover mirror divergence; keep legacy authoritative | `modules/factory-core/engine/harness.ps1` migrate/verify-mirror; `modules/factory-core/engine/state_index.py` | Hash-guarded dual-write; fail closed on divergence; rebuild via `migrate -Force` | `modules/factory-core/engine/README.md` "Optional SQLite mirror (T325/#389)"; `modules/factory-core/engine/state_index.py` present | Optional; needs Python; no read cutover. |
| Checkpoint / receipt evidence for impl/complete | FW deterministic enforcement | Prevent fabricated completion claims | `modules/factory-core/engine/harness.ps1` checkpoint manifests (`.harness/evidence/checkpoints/<id>/manifest.json`), impl-done/complete acceptance rules | Success accepted only when declared operations derive COMPLETED from records; forensic scan for fabricated claims | `modules/factory-core/engine/harness.ps1` header (checkpoint/receipt semantics observed near file top) + README evidence/checkpoint references | Code/docs signal; no falsified-receipt test run. |
| Engine self-tests for state-machine rules | FW deterministic enforcement (regression guard) | Catch engine regressions before use | `modules/factory-core/engine/harness-tests.ps1` | Deterministic Pester/PowerShell-style test suite (large: 457k) run after engine changes | `modules/factory-core/engine/harness-tests.ps1` present (457,907 bytes); README "Run harness-tests.ps1..." | Not executed in this task. |
| Watchdog/supervision for resident/local runtime | FW integration/policy + external dependency | Keep local inference/runtime available without manual babysitting | `tools/basalt-resident-watchdog.ps1`, `tools/basalt-residency-guard.ps1` (and tests) | Scheduled/operational guard scripts (Windows/PowerShell) | `tools/basalt-resident-watchdog.ps1` exists; AGENTS.md invariant (no terminate server; API load/unload only) | Windows/PowerShell/local-infra specific. |
| Backup/bootstrap/doctor/restore scripts | FW integration/policy + external dependency | Reproducible setup/recovery operations | `tools/backup.ps1`, `tools/bootstrap.ps1`, `modules/factory-tools/tools/doctor.ps1`, `tools/restore.ps1`, `tools/factory.ps1` | Scripted procedures (some checks deterministic) | files present under `tools/` and `modules/factory-tools/tools/` | Needs operator/env prerequisites. |

### 3.4 Parallel execution

| Capability | Class | User problem | Implementation | Enforcement | Evidence | Notes |
|---|---|---|---|---|---|---|
| Subagent/background delegation | Native OpenCode | Parallelize work across agents | OpenCode runtime (subagent tool) | Runtime-managed sessions | System tool description in this session (`subagent` tool available); AGENTS.md delegates by default | Native; FW adds usage policy. |
| Git worktree isolation for editing subagents | Native OpenCode plugin + FW integration/policy | Isolate parallel code edits/conflicts | `config/opencode.json.template` plugin `github:KelpHect/opencode-worktrees#v0.2.2` (`isolatedAgents`: implementer/general/build); skill `worktree-isolation` | Plugin creates worktrees; FW brief requires commits in worktree | `config/opencode.json.template` plugins block; this session's worktree instructions (`worktree-implementer-if64og`) | Needs plugin + git worktrees. |
| Dispatch gate (load/cooldown/ramp) | FW deterministic enforcement | Prevent CPU/thread spike waves from concurrent heavy children | `tools/dispatch-gate.ps1` (shim) + `modules/factory-tools/tools/*` implementation; `tools/dispatch-throttle.ps1`; state files `tools/dispatch-gate-state.json` / baseline | Exit codes (0 GO / 2 HOLD / 3 BLOCK for residency conflict); baseline PID exclusion; cooldown/ramp/burst detection; watcher for zero-token waiting | `tools/dispatch-gate.ps1` header (D-232/#386, T541/#695, T588/#785), lines showing residency target/block logic | Advisory/operational gate; Windows process-model assumptions. |
| Dispatch throttle/cooldown state | FW deterministic enforcement | Stagger consecutive heavy dispatches even when host looks idle | `tools/dispatch-throttle.ps1` (shim), state `tools/dispatch-gate-state.json` (machine-local) | Persisted cooldown/wave classification (`-ChildKind/-EstimateChildCost`) consumed by gate | `tools/dispatch-gate.ps1` header references throttle + hold delay/ramp params; `tools/dispatch-throttle.ps1` present | Machine-local; depends on gate being consulted. |
| Parallel cap / budget guard | FW integration/policy + deterministic enforcement | Bound concurrency to safe host limits | `tools/agent-budget.ps1`, `tools/dispatch-exempt.json` (D-238), AGENTS.md cap guidance | Budget check scripts; deterministic-task exemption recorded; cap guidance (20) | `tools/agent-budget.ps1`, `tools/dispatch-exempt.json` exist; AGENTS.md "cap 20..." / D-238 exemption rule | Cap 20 is policy/config bound; safe parallelism workload-dependent (W4). |
| Zero-token dispatch watcher | FW integration/policy | Avoid LLM polling cost while waiting for GO | `tools/dispatch-gate-watch.ps1` | Background shell watch loop; exits on GO/HOLD state; no in-turn LLM re-poll | `tools/dispatch-gate-watch.ps1` exists; AGENTS.md "never re-poll in-turn" | Operational optimization; needs compliance. |
| Queue/duplicate-dispatch guard | FW integration/policy | Avoid duplicate or uncontrolled queued dispatches | `tools/dispatch-queue.ps1`, `tools/duplicate-dispatch-guard.ps1`, `tools/dispatch-watcher.md` (ref) | Queue/drain-waiter pattern documented; guard scripts/tests exist | `tools/dispatch-queue.ps1`, `tools/duplicate-dispatch-guard-tests.ps1` present; gate header references drain-waiter pattern | Needs process discipline. |

### 3.5 Model / resource orchestration

| Capability | Class | User problem | Implementation | Enforcement | Evidence | Notes |
|---|---|---|---|---|---|---|
| Model/provider selection at dispatch | Native OpenCode (model selection) + FW integration/policy | Route work to suitable/available model | OpenCode model parameter; FW policy `tools/worker-model-select.ps1` (shim -> module) | Policy: resolve via `worker-model-select.ps1 -Depth 1`; no hardcoded paid model | `tools/worker-model-select.ps1` exists (shim to `modules/factory-tools/tools/worker-model-select.ps1`); AGENTS.md "Dispatch model..." | Policy-level unless wrapped; selection script exists. |
| Resident-model conflict guard (Basalt/local) | FW deterministic enforcement + external dependency | Prevent violating one-model-resident invariant / wrong GPU-local load | `tools/dispatch-gate.ps1` residency target check (T588/#785) | Exit 3 BLOCK when requested model conflicts with loaded resident / server unreachable (fail closed) | `tools/dispatch-gate.ps1` header + `Get-DispatchResidencyTarget` / residency block logic (observed) | Basalt/local-specific; not portable as-is. |
| Fallback on rate limit (429) inside same session | FW integration/policy | Preserve progress when model rate-limited | AGENTS.md dispatch rule; `tools/agent-fallback-swap.ps1` | Policy instructs swap inside same subagent session along fallback chain | `tools/agent-fallback-swap.ps1` exists; AGENTS.md "429 -> swap model INSIDE same subagent session" | Policy/tooling aid; runtime depends on compliance/provider behavior. |
| Time-routed / off-peak model routing | FW integration/policy + external dependency | Use cheaper/free models when appropriate; reserve peak models | `modules/factory-agents/agents/time-routed.md`; `tools/deepseek-usage-audit.py`; AGENTS model-routing rules | Policy routes by window/provider; time-routed agent pinned externally by config/switcher | `modules/factory-agents/agents/time-routed.md` exists; `tools/deepseek-usage-audit.py` exists; AGENTS "time-routed" / dispatch model notes | Depends on provider windows/external switcher; not harness-enforced. |
| Compaction/context budgeting | Native OpenCode config + FW integration/policy | Reduce context bloat/cost | `config/opencode.json.template` (`compaction`, `tool_output`); `tools/context-budget-*.ps1` | Config sets compaction/buffer/keep; linters/compactors enforce budgets in repo workflows | `config/opencode.json.template` (compaction.auto/background/buffer/keep, tool_output max_lines/max_bytes); `tools/context-budget-lint.ps1`, `tools/context-budget-compact.ps1` present | OpenCode compaction native; budget lint is FW enforcement when run. |

### 3.6 Project inheritance / portability

| Capability | Class | User problem | Implementation | Enforcement | Evidence | Notes |
|---|---|---|---|---|---|---|
| Project init/bootstrap templates | FW integration/policy | Start new project with harness structure | `tools/bootstrap.ps1`, `tools/factory.ps1`, `modules/factory-tools/tools/project-*.ps1` (present in module tree), harness templates | Scripted init creates `.harness` structure/docs | `tools/bootstrap.ps1` exists; `modules/factory-core/engine/templates/` dir exists; README "init" | Windows/PowerShell-first; cross-platform path not fully evidenced here. |
| Central module install/sync model | FW integration/policy | Reuse engine/tools/agents across projects | `modules/factory-core/`, `modules/factory-tools/`, `modules/factory-agents/` + `tools/factory-modules.ps1`; shim wrappers in `tools/` forward to module implementations (T068) | Module layout + shim-forwarding contract; demo/maintenance scripts (`tools/demo-central-engine.ps1`) | `modules/` dirs exist; `tools/factory-modules.ps1` exists; 55 `tools/*.ps1` shims contain `Compatibility shim` marker forwarding to `modules/factory-tools/tools/*` | Actual central install/sync script names were not evidenced in this worktree; observed mechanism is module layout + shim forwarding (gap: no single verified install/sync entrypoint cited). |
| Project registry / move session to project | Native OpenCode session/worktree APIs + FW policy | Keep work attached to right project | `C:\Users\Blu\.config\opencode\AGENTS.md` (runtime) rule 5; OpenCode `session.move` / worktree tools available | Policy requires register + move | `C:\Users\Blu\.config\opencode\AGENTS.md` (runtime) "New project..." | Not validated here. |
| Portability across unrelated projects/OSes | Gap / roadmap (partially unverified) | Reproduce factory outside this repo/Windows | Some scripts/templates exist; many tools are PowerShell (`.ps1`) | No complete cross-platform proof in this inventory | 165 files in `tools/` (mostly `.ps1` scripts/tests; 55 compatibility shims); only 1 workflow (`.github/workflows/ci.yml`); no Linux/macOS execution evidence gathered | Portable only with adaptation until W5 validation. |

### 3.7 Governance / audit

| Capability | Class | User problem | Implementation | Enforcement | Evidence | Notes |
|---|---|---|---|---|---|---|
| Permission prompts for destructive/sensitive actions | Native OpenCode config + FW policy | Reduce accidental destructive/secret-leaking actions | `config/opencode.json.template` permissions | OpenCode permission system asks/blocks per configured patterns | `config/opencode.json.template` (`read`/`shell` ask rules) | Configurable; not foolproof. |
| Human-review gate for sensitive paths/decisions | FW integration/policy (+ process gate) | Owner control over high-risk changes | AGENTS.md G7/human review; `question` tool; system-installed `human-auth` skill (not a repo path) | Policy requires explicit review; merge-readiness/policy enforces G7 classification | `C:\Users\Blu\.config\opencode\AGENTS.md` (runtime) "G7..." / "Merges..."; system skill `human-auth` present in session | Operator-dependent by design. |
| Decision gate / append-only decision record | FW integration/policy + deterministic enforcement | Prevent undocumented/unsafe irreversible decisions | `tools/decision-gate.ps1`; `.harness/DECISIONS.md` (project state) | Decision-gate script + policy requires decision records | `tools/decision-gate.ps1` exists; README/templates include `.harness/DECISIONS.md` | Depends on consistent invocation. |
| Audit trail (journal, evidence, issue/PR links) | FW deterministic enforcement + external dependency | Reconstruct what happened and why | `.harness/journal.jsonl`, `.harness/evidence/*`, GH issues/PRs | Append-only journal; evidence files; merge/readiness records; PR/issue references | README state model; `merge-readiness` admission record path; AGENTS.md "Issue FIRST, cross-link..." | Depends on GitHub + harness use. |
| CI gate (tests/lint/check) | FW integration/policy + external dependency | Catch regressions before merge | `.github/workflows/ci.yml`; `tools/check.ps1` / test scripts | GitHub Actions runs configured checks (contents not deeply audited here) | `.github/workflows/ci.yml` exists | 1 workflow only; depth not measured. |

### 3.8 Observability

| Capability | Class | User problem | Implementation | Enforcement | Evidence | Notes |
|---|---|---|---|---|---|---|
| Dispatch telemetry / local dashboard surfaces | FW integration/policy | Understand dispatch behavior and bottlenecks | `tools/dispatch-telemetry.ps1`, `tools/dashboard/` (dir; contains `tools/dashboard/launch.ps1`, `index.html`, `app.js`, `style.css`, `modules/factory-core/engine/README.md`) | Scripted logging/aggregation/rendering | tool files/dir present in worktree (`Test-Path` verified) | Corrected to verified paths; completeness unproven. |
| Gate/queue/watcher state visibility | FW deterministic enforcement (state files) + policy | Diagnose HOLD/BLOCK reasons | `tools/dispatch-gate.ps1`, `tools/dispatch-gate-watch.ps1`, `tools/dispatch-queue.ps1`, `tools/dispatch-watcher.md` | Gate prints reason codes/states; queue/gate state JSON files (machine-local) | `tools/dispatch-gate.ps1` header (exit codes/reasons); tool files present; `tools/dispatch-gate-state.json` is machine-local (may be absent in worktree) | Machine-local; some git-ignored. |
| Usage/budget observability | FW integration/policy | Track token/cost/usage risk | `tools/deepseek-usage-audit.py`, `tools/console-usage-export.py`, `tools/worker-model-audit.ps1`, `tools/token-budget-drift-check.ps1`, `tools/token-spend-alert.py`, `tools/rules-token-audit.ps1` | Scripts parse/export usage | files present in `tools/` (`Test-Path` verified) | Prior draft named a non-existent usage-audit script; corrected to verified paths only. Depends on provider logs/exports; not real-time native metric. |

## 4. Claimed differentiators (consolidated)

| Differentiator | User problem | Implementation (primary) | Enforcement | Evidence | Class |
|---|---|---|---|---|---|
| File-backed task lifecycle with no-complete-without-verify | Prevent "done" claims with no durable evidence | `modules/factory-core/engine/harness.ps1`, `.harness/*` | Status machine + verify gating + journal/evidence files | `modules/factory-core/engine/harness.ps1` header/command switch; README task model | FW deterministic enforcement |
| Admission+merge readiness fail-closed gates | Prevent unsafe merges and missing admission evidence | `modules/factory-tools/tools/merge-readiness.ps1`, `.harness/evidence/admission/*` | Exit-code gates; missing/non-ACCEPT record fails; PR checks evaluated | `tools/merge-readiness.ps1` admission gate section; AGENTS G1-G8 rule | FW deterministic enforcement + external dependency |
| Dispatch gate with residency conflict BLOCK | Avoid host thrash and one-model-resident violations | `tools/dispatch-gate.ps1` (+ throttle/state) | Exit 0/2/3 semantics; baseline/cooldown/ramp; residency pre-check | `tools/dispatch-gate.ps1` header and residency logic | FW deterministic enforcement |
| GitHub-authoritative board mirror discipline | Avoid local/remote board drift | `modules/factory-core/engine/harness.ps1` sync-from-github + AGENTS/PROJECT policy | Sync-before-claim/status; fail-closed propagation | `modules/factory-core/engine/harness.ps1` dispatch lines ~7320-7337; AGENTS "Board authority" | FW integration/policy + deterministic enforcement + external dependency |
| Worktree-isolated parallel implementation | Parallelize safely without cross-worker checkout collisions | `config/opencode.json.template` (opencode-worktrees plugin), worktree skills/instructions | Separate worktree/branch per worker; commit only scoped files | config plugin block; this task worktree path/branch instruction | Native OpenCode plugin + FW integration/policy |

## 5. What is *not* a Factory Whip invention (native/constructible)

- **Native OpenCode primitives (not FW inventions):** agent definitions, subagent delegation/parallel sessions, tool permissions, plugins, MCP, skills/commands, model configuration, worktrees (plugin/ecosystem surface), session execution model. FW uses these primitives.
- **Constructible with plugins/MCP/scripts (not "impossible" in vanilla):** task boards, merge gates, telemetry, dispatch throttling, watchdogs, evidence capture, and workflow automation can be assembled by a team using OpenCode extensibility + shell/scripts + GitHub APIs. FW's claim is an **integrated, opinionated, partially deterministic system** with repo-local evidence contracts—not exclusivity over the primitives.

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

## 7. Gaps / risks / unverified (honest)

| Item | Class | Why it matters | Evidence / note |
|---|---|---|---|
| End-to-end reproducibility on a fresh unrelated project | Gap / roadmap | Epic #861 central test not yet proven by this doc | No fresh-project trial in T933. |
| Cross-platform portability (non-Windows/PowerShell) | Gap / roadmap | Most enforcement/tools are `.ps1`; local infra assumptions exist | PowerShell-heavy; local watchdogs Windows-specific. |
| Enforcement depends on callers using harness/policy | Gap / roadmap | Bypassing scripts can bypass deterministic gates | Deterministic when used; some flows still need compliance. |
| GitHub dependency for board authority / PR gates | External dependency / risk | Outage/auth loss degrades workflow | `sync-from-github` + `gh` GraphQL. |
| Evidence quality vs evidence existence | Gap / roadmap | Deterministic records do not guarantee semantic correctness | Verifier role exists; escaped-defect rate unmeasured. |
| No runtime execution of merge/admission/gate commands in this task | Limitation | This is an evidence-backed inventory, not an operational proof run | Inspection only; no `modules/factory-core/engine/harness.ps1 verify/complete`, no merge-readiness run. |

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
## 10. Bottom line

Factory Whip's defensible delta (at this baseline) is **not** the existence of agents/plugins/worktrees themselves; it is the **file-backed, fail-closed production protocol** layered on OpenCode primitives: deterministic task state + verification gating, admission/merge readiness checks, dispatch/resource guards, and board-audit discipline. The main unproven claim remains the epic's central test: repeatable, low-operator, cross-project reproduction under real end-to-end load and failure injection (Workstreams 2-6).