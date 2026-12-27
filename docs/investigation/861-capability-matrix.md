# 861 — Vanilla OpenCode vs Factory Whip Capability Matrix (Deliverable 1)

- **Date:** 2026-12-27
- **Issue:** Blueblade11/oc-factory-whip#861 (P1, Deliverable 1 / Workstream 1)
- **Board task:** T933 (`.harness/tasks.json` on main checkout; `status=InProgress`, `verify=[1,2,6]`)
- **Author role:** implementer (evidence-backed inventory; no runtime benchmark claims)

## 1. Versioned baseline (tested/observed)

| Baseline item | Evidence | Notes |
|---|---|---|
| Installed OpenCode CLI version | `opencode --version` => `opencode v2.6.7` (observed 2026-12-27 in this worktree shell) | Exact tested version for this inventory. |
| Factory Whip repo under inspection | `git log --oneline -1` => `be46bb0 T577: instruction-bench scorer/capture defects + fixtures (#776)` | Inventory is against this commit/worktree. |
| Harness engine (local) | `modules/factory-core/engine/harness.ps1` (432,975 bytes), `harness-tests.ps1` (457,907 bytes), `README.md` (81,239 bytes), `state_index.py` (64,013 bytes) | Engine is deterministic PowerShell + optional Python mirror; self-tests exist. |
| Tooling surface (local) | `tools/` contains 165 files total; 55 are compatibility-shim wrappers (marked `Compatibility shim`, T068) forwarding to `modules/factory-tools/tools/`; remaining 110 are non-shim scripts/tests/docs in `tools/` | Example shim: `tools/merge-readiness.ps1` -> `modules/factory-tools/tools/merge-readiness.ps1`. (Counts measured by `Get-ChildItem tools -File` and Select-String for `Compatibility shim` in this worktree.) |
| Agent definitions (repo) | `modules/factory-agents/agents/{orchestrator,implementer,verifier,documenter,time-routed}.md`; retired: `orchestration/retired/agents/{specialist-coder,specialist-light}.md` | Active role set is 5 agents. |
| Repo skills (local) | `skills/{game-design,godot,harness-rules,human-auth,local-remote-toggle,xqc-swarm}` (+ system-installed skills also present in runtime) | Matrix counts repo-enforced/policy skills separately from globally installed skills. |
| CI/workflows | `.github/workflows/ci.yml` only (1 workflow) | Governance is mostly policy + scripts, not broad GH workflow suite. |
| OpenCode project config template | `config/opencode.json.template` (default_agent=`orchestrator`, compaction/budget knobs, permission prompts for destructive/sensitive ops, `opencode-worktrees` plugin) | Evidence of FW integration/policy layered on OpenCode config. |

**Baseline assumption (explicit):** "Vanilla OpenCode" below means stock OpenCode v2.6.7 product primitives (agents/subagents, sessions, permissions, plugins, MCP, skills/commands, worktrees, model config) as a capability surface. This task did **not** re-test every vanilla primitive end-to-end; where a vanilla capability is named, it is classified as "native OpenCode (product primitive)" and marked *not re-benchmarked here* unless directly observed. Upstream reference for feature semantics: https://opencode.ai/docs (not fetched in this run; version pin above is the local ground truth).

**AGENTS path note (precision):** this session's runtime policy file is `C:\Users\Blu\.config\opencode\AGENTS.md` (6579 bytes, loaded in-session). The repo contains a different `config/AGENTS.md` (2324 bytes). When this doc cites "AGENTS.md" for policy evidence, it means the runtime copy unless explicitly labeled `config/AGENTS.md`.

## 2. Classification scheme (5-way, per issue)

| Class | Meaning used in this matrix |
|---|---|
| **Native OpenCode** | Available in vanilla OpenCode without Factory Whip code/policy. |
| **FW integration/policy** | Uses native primitives but adds Factory Whip workflow, conventions, or operator policy. |
| **FW deterministic enforcement** | Code/state/evidence gates that fail closed or mechanically constrain behavior. |
| **External dependency** | Capability materially depends on GitHub, OS/runtime tools, inference providers, or local infra. |
| **Gap / roadmap** | Incomplete, manual, experimental, unverified, or not yet portable. |

**Important distinction (issue constraint):** "Not native/integrated in vanilla OpenCode" is **not** the same as "cannot be built with plugins, MCP, or scripts." Factory Whip is largely an integration+enforcement layer built on extensible primitives; the matrix calls out where FW adds deterministic gates versus where a motivated team could assemble similar behavior.

## 2a. Vanilla OpenCode baseline surface (v2.6.7, not re-benchmarked)

| Vanilla capability (native) | Relevance to FW | Classification note |
|---|---|---|
| Agent definitions / primary + subagents | FW builds orchestrator/implementer/verifier/documenter roles on this | Native primitive; FW role contracts are policy. |
| Subagent delegation / parallel sessions | FW uses for parallel work | Native; FW adds dispatch gate/budget/worktree discipline. |
| Permissions / ask rules in config | FW template uses for secrets/destructive commands | Native mechanism; FW supplies policy config. |
| Plugins / MCP / skills / commands | FW uses worktree plugin and skill packs | Native extensibility; FW modules are integration artifacts. |
| Worktree-capable workflow (plugin ecosystem) | FW uses `opencode-worktrees` plugin | Native extension point; plugin is external dependency. |
| Session persistence / model config / compaction | FW config sets compaction/tool-output limits | Native; FW tunes for cost/context. |
| Built-in file/shell/web tools | All FW automation ultimately runs through tools/commands | Native execution substrate. |

*Evidence boundary:* presence of these primitives is consistent with OpenCode v2.6.7 product surface and this runtime session; no separate vanilla-only benchmark was executed in T933. Upstream docs: https://opencode.ai/docs.

## 3. Capability matrix (evidence-backed)

### 3.1 Task management / board authority

| Capability | Class | User problem solved | Implementation location | Enforcement mechanism | Evidence pointer | Notes / limitation |
|---|---|---|---|---|---|---|
| Specialized agent roles (orchestrator/implementer/verifier/documenter) | Native OpenCode + FW integration/policy | Separate planning, coding, verification, docs roles | OpenCode agent primitive; FW role defs: `modules/factory-agents/agents/*.md` | FW policy assigns roles/briefs; OpenCode loads agent configs | `modules/factory-agents/agents/orchestrator.md`, `implementer.md`, `verifier.md`, `documenter.md`, `time-routed.md` | Role primitive is native; FW role contracts/prompts are FW policy. |
| Persistent task graph with statuses/deps/attempts | FW deterministic enforcement | Prevent lost/ambiguous work state across sessions/compaction | `modules/factory-core/engine/harness.ps1`; state `.harness/tasks.json`, `journal.jsonl`, `TASKS.md` | Engine-enforced status transitions, dep checks, append-only journal, rendered board | `harness.ps1` header (task model) + command switch cases (`claim` ~722, `impl-done` ~742, `verify` ~776, `complete` ~842, `reopen` ~887, `reassign` ~944; dispatch ~7320-7337); `README.md` "Task model" / "Per-project state" | Deterministic local state; not a vanilla OpenCode built-in board. |
| File-claim conflict control | FW deterministic enforcement | Avoid two workers editing same scope | `harness.ps1` (`Invoke-ClaimsCheck`) | Claim/transition logic refuses conflicting active claims | `modules/factory-core/engine/harness.ps1:5921` (`function Invoke-ClaimsCheck`) | Enforced by engine command path; correctness depends on callers using harness. |
| Board authority = GitHub Issues; local mirror reconciled | FW integration/policy + deterministic enforcement + external dependency | Single source of truth for claim/status across humans/agents | `harness.ps1` `sync-from-github` (dispatch ~7320); policy in `AGENTS.md` / `.harness/PROJECT.md` (main checkout) | `claim`/status paths sync before acting when GH-authoritative; fail-closed propagation (no silent local-only drift except explicit offline flag) | `harness.ps1` switch: `sync-from-github`/`claim` (~7320-7328); `AGENTS.md` "Board authority (D-246 / T538...)"; main `.harness/PROJECT.md` tracker=`Blueblade11/oc-factory-whip` | Depends on GitHub availability/auth (`gh`/API). Local JSON remains mirror; offline mode is constrained. |
| Deterministic reassignment / recovery transitions | FW deterministic enforcement | Recover wrong-identity claims without out-of-band JSON edits | `harness.ps1` `reassign` command | Updates `assignedAgent` only; preserves verification records/attempts; journaled | `harness.ps1` case `reassign` ~944/~7337; README "reassign (T456 / #574)" | Narrowly scoped mutation; does not bypass verification rules. |
| Human-readable rendered state | FW deterministic enforcement | Operators can inspect state without model memory | `harness.ps1 report` -> `TASKS.md`, `PROJECT_STATE.md`, `DELIVERABLES.md` | Generated from engine state | `README.md` "Per-project state" lists rendered outputs | Rendering is deterministic; freshness depends on running report. |

### 3.2 Verification / merge gates

| Capability | Class | User problem solved | Implementation location | Enforcement mechanism | Evidence pointer | Notes / limitation |
|---|---|---|---|---|---|---|
| Declared verification stages (1-6) + verify records | FW deterministic enforcement | Make "done" depend on evidence, not agent claim | `harness.ps1` (`verify` command, stage records), `.harness/evidence/<task>/` | `complete` refused unless task Verified; verify records persisted | `harness.ps1` header ("no completion without evidence"), command cases `verify`/`complete` (~776/~842/~7330/~7333), README "Verification stages" | Engine enforces state machine; quality of evidence content still needs independent verifier judgment. |
| Independent verifier role (no self-verify) | FW integration/policy (+ process gate) | Reduce self-approval bias | `modules/factory-agents/agents/verifier.md`; AGENTS.md rule "Independent `verifier`... no self-verify" | Policy/role separation; harness records verifier identity (`-By`) | `modules/factory-agents/agents/verifier.md`; runtime `AGENTS.md` Loop rule | Deterministic prevention of same-agent verify depends on harness checks (e.g. reassign/T074 note in README) + operator compliance for workflow. |
| Merge admission record (I85C) required before readiness | FW deterministic enforcement | Block merges without persisted admission decision | `tools/merge-readiness.ps1` (shim) -> `modules/factory-tools/tools/merge-readiness.ps1`; evidence `.harness/evidence/admission/<task>-<ref>/record.json` | Readiness fails closed if admission record missing/unreadable/non-ACCEPT; runs before GitHub query | `modules/factory-tools/tools/merge-readiness.ps1` lines 1-120 (admission gate, `Get-AdmissionDirName`, fail-closed) | Local evidence gate; does not itself merge. |
| PR merge readiness gates G1-G8 / review/CI checks | FW deterministic enforcement + external dependency | Prevent unsafe/unaudited merges | `modules/factory-tools/tools/merge-readiness.ps1`; policy `docs/workflow/autonomous-merge-policy.md` (referenced) | GraphQL/`gh` checks for base/mergeable/review/status; context-budget/docs-lint gates; exits 0/1 | `merge-readiness.ps1` header + Gate() + context/docs lint hooks; AGENTS.md "Merges: G1–G8..." | Depends on GitHub PR state, CI, auth. G1/G2/G7/G8 include process/operator-confirmed components (per script header). |
| G7 human-review path guard | FW deterministic enforcement (path policy) + integration/policy | Force owner review for sensitive paths | `merge-readiness` / policy docs; AGENTS.md lists G7 paths | Sensitive paths require explicit human review; merge via PR API only | `AGENTS.md` "G7 paths..." and "Merges..." | Policy-critical; exact mechanical coverage is in merge-readiness/policy scripts/docs (not fully re-executed here). |

### 3.3 Durability / recovery

| Capability | Class | User problem solved | Implementation location | Enforcement mechanism | Evidence pointer | Notes / limitation |
|---|---|---|---|---|---|---|
| Disk-backed state survives restart/compaction | FW deterministic enforcement | Resume after interruption without model-memory reliance | `.harness/tasks.json`, `journal.jsonl`, evidence dirs; harness report/list/next | File state is source of truth; journal append-only; AGENTS.md instructs re-read after interruption | `README.md` "State lives on disk..."; `AGENTS.md` "Task state lives in files..." | Depends on disciplined use of harness commands. |
| Journal + migration/verify-mirror for SQLite optional mirror | FW deterministic enforcement | Detect/recover mirror divergence; keep legacy authoritative | `harness.ps1` migrate/verify-mirror; `state_index.py` | Hash-guarded dual-write; fail closed on divergence; rebuild via `migrate -Force` | `README.md` "Optional SQLite mirror (T325/#389)"; `modules/factory-core/engine/state_index.py` present | SQLite mirror optional; requires Python; not the read path (no cutover). |
| Checkpoint / receipt evidence for impl/complete | FW deterministic enforcement | Prevent fabricated completion claims | `harness.ps1` checkpoint manifests (`.harness/evidence/checkpoints/<id>/manifest.json`), impl-done/complete acceptance rules | Success accepted only when declared operations derive COMPLETED from records; forensic scan for fabricated claims | `harness.ps1` header (checkpoint/receipt semantics observed near file top) + README evidence/checkpoint references | Strong design signal in code/docs; this inventory did not execute a falsified-receipt test. |
| Engine self-tests for state-machine rules | FW deterministic enforcement (regression guard) | Catch engine regressions before use | `modules/factory-core/engine/harness-tests.ps1` | Deterministic Pester/PowerShell-style test suite (large: 457k) run after engine changes | `harness-tests.ps1` present (457,907 bytes); README "Run harness-tests.ps1..." | Not executed during this doc task; execution evidence would be separate verification stage. |
| Watchdog/supervision for resident/local runtime | FW integration/policy + external dependency | Keep local inference/runtime available without manual babysitting | `tools/basalt-resident-watchdog.ps1`, `tools/basalt-residency-guard.ps1` (and tests) | Scheduled/operational guard scripts (Windows/PowerShell) | `tools/basalt-resident-watchdog.ps1` exists; AGENTS.md invariant (no terminate server; API load/unload only) | Windows/PowerShell/local-infra specific; not vanilla OpenCode. |
| Backup/bootstrap/doctor/restore scripts | FW integration/policy + external dependency | Reproducible setup/recovery operations | `tools/backup.ps1`, `tools/bootstrap.ps1`, `modules/factory-tools/tools/doctor.ps1`, `restore.ps1`, `factory.ps1` | Scripted procedures (some checks deterministic) | files present under `tools/` and `modules/factory-tools/tools/` | Operator/environment prerequisites remain (GitHub auth, PowerShell, paths). |

### 3.4 Parallel execution

| Capability | Class | User problem solved | Implementation location | Enforcement mechanism | Evidence pointer | Notes / limitation |
|---|---|---|---|---|---|---|
| Subagent/background delegation | Native OpenCode | Parallelize work across agents | OpenCode runtime (subagent tool) | Runtime-managed sessions | System tool description in this session (`subagent` tool available); AGENTS.md delegates by default | Native capability; FW adds policy on when/how to use. |
| Git worktree isolation for editing subagents | Native OpenCode plugin + FW integration/policy | Isolate parallel code edits/conflicts | `config/opencode.json.template` plugin `github:KelpHect/opencode-worktrees#v0.2.2` (`isolatedAgents`: implementer/general/build); skill `worktree-isolation` | Plugin creates worktrees; FW brief requires commits in worktree | `config/opencode.json.template` plugins block; this session's worktree instructions (`worktree-implementer-if64og`) | Depends on external plugin + git worktree support. |
| Dispatch gate (load/cooldown/ramp) | FW deterministic enforcement | Prevent CPU/thread spike waves from concurrent heavy children | `tools/dispatch-gate.ps1` (shim) + `modules/factory-tools/tools/*` implementation; `tools/dispatch-throttle.ps1`; state files `dispatch-gate-state.json` / baseline | Exit codes (0 GO / 2 HOLD / 3 BLOCK for residency conflict); baseline PID exclusion; cooldown/ramp/burst detection; watcher for zero-token waiting | `tools/dispatch-gate.ps1` header (D-232/#386, T541/#695, T588/#785), lines showing residency target/block logic | Advisory/operational gate (not an OpenCode scheduler primitive). Windows process model assumptions. |
| Dispatch throttle/cooldown state | FW deterministic enforcement | Stagger consecutive heavy dispatches even when host looks idle | `tools/dispatch-throttle.ps1` (shim), state `tools/dispatch-gate-state.json` (machine-local) | Persisted cooldown/wave classification (`-ChildKind/-EstimateChildCost`) consumed by gate | `tools/dispatch-gate.ps1` header references throttle + hold delay/ramp params; `tools/dispatch-throttle.ps1` present | Machine-local state; effectiveness depends on gate being consulted before dispatch. |
| Parallel cap / budget guard | FW integration/policy + deterministic enforcement | Bound concurrency to safe host limits | `tools/agent-budget.ps1`, `tools/dispatch-exempt.json` (D-238), AGENTS.md cap guidance | Budget check scripts; deterministic-task exemption recorded; cap guidance (20) | `tools/agent-budget.ps1`, `tools/dispatch-exempt.json` exist; AGENTS.md "cap 20..." / D-238 exemption rule | "Cap 20" is policy/configured bound; actual safe parallelism is workload-dependent (Workstream 4). |
| Zero-token dispatch watcher | FW integration/policy | Avoid LLM polling cost while waiting for GO | `tools/dispatch-gate-watch.ps1` | Background shell watch loop; exits on GO/HOLD state; no in-turn LLM re-poll | `tools/dispatch-gate-watch.ps1` exists; AGENTS.md "never re-poll in-turn" | Operational optimization; relies on operator/agent following rule. |
| Queue/duplicate-dispatch guard | FW integration/policy | Avoid duplicate or uncontrolled queued dispatches | `tools/dispatch-queue.ps1`, `tools/duplicate-dispatch-guard.ps1`, `tools/dispatch-watcher.md` (ref) | Queue/drain-waiter pattern documented; guard scripts/tests exist | `tools/dispatch-queue.ps1`, `tools/duplicate-dispatch-guard-tests.ps1` present; gate header references drain-waiter pattern | Process discipline still required; not a kernel scheduler. |

### 3.5 Model / resource orchestration

| Capability | Class | User problem solved | Implementation location | Enforcement mechanism | Evidence pointer | Notes / limitation |
|---|---|---|---|---|---|---|
| Model/provider selection at dispatch | Native OpenCode (model selection) + FW integration/policy | Route work to suitable/available model | OpenCode model parameter; FW policy `tools/worker-model-select.ps1` (shim -> module) | Policy: resolve via `worker-model-select.ps1 -Depth 1`; no hardcoded paid model | `tools/worker-model-select.ps1` exists (shim to `modules/factory-tools/tools/worker-model-select.ps1`); AGENTS.md "Dispatch model..." | FW policy is instruction-level unless enforced by wrapper; script exists for deterministic selection. |
| Resident-model conflict guard (Basalt/local) | FW deterministic enforcement + external dependency | Prevent violating one-model-resident invariant / wrong GPU-local load | `tools/dispatch-gate.ps1` residency target check (T588/#785) | Exit 3 BLOCK when requested model conflicts with loaded resident / server unreachable (fail closed) | `tools/dispatch-gate.ps1` header + `Get-DispatchResidencyTarget` / residency block logic (observed) | Specific to local Basalt-Ada + configured endpoint; not portable as-is. |
| Fallback on rate limit (429) inside same session | FW integration/policy | Preserve progress when model rate-limited | AGENTS.md dispatch rule; `tools/agent-fallback-swap.ps1` | Policy instructs swap inside same subagent session along fallback chain | `tools/agent-fallback-swap.ps1` exists; AGENTS.md "429 -> swap model INSIDE same subagent session" | Policy + tooling aid; runtime behavior depends on agent compliance/provider errors. |
| Time-routed / off-peak model routing | FW integration/policy + external dependency | Use cheaper/free models when appropriate; reserve peak models | `modules/factory-agents/agents/time-routed.md`; `tools/deepseek-usage-audit.py`; AGENTS model-routing rules | Policy routes by window/provider; time-routed agent pinned externally by config/switcher | `modules/factory-agents/agents/time-routed.md` exists; `tools/deepseek-usage-audit.py` exists; AGENTS "time-routed" / dispatch model notes | Depends on provider pricing/windows and external switcher config; not enforced by harness engine. |
| Compaction/context budgeting | Native OpenCode config + FW integration/policy | Reduce context bloat/cost | `config/opencode.json.template` (`compaction`, `tool_output`); `tools/context-budget-*.ps1` | Config sets compaction/buffer/keep; linters/compactors enforce budgets in repo workflows | `config/opencode.json.template` (compaction.auto/background/buffer/keep, tool_output max_lines/max_bytes); `tools/context-budget-lint.ps1`, `context-budget-compact.ps1` present | Budget lint is FW enforcement in CI/scripts when run; OpenCode compaction is native. |

### 3.6 Project inheritance / portability

| Capability | Class | User problem solved | Implementation location | Enforcement mechanism | Evidence pointer | Notes / limitation |
|---|---|---|---|---|---|---|
| Project init/bootstrap templates | FW integration/policy | Start new project with harness structure | `tools/bootstrap.ps1`, `tools/factory.ps1`, `modules/factory-tools/tools/project-*.ps1` (present in module tree), harness templates | Scripted init creates `.harness` structure/docs | `tools/bootstrap.ps1` exists; `modules/factory-core/engine/templates/` dir exists; README "init" | Windows/PowerShell-first; cross-platform path not fully evidenced here. |
| Central module install/sync model | FW integration/policy | Reuse engine/tools/agents across projects | `modules/factory-core/`, `modules/factory-tools/`, `modules/factory-agents/` + `tools/factory-modules.ps1`; shim wrappers in `tools/` forward to module implementations (T068) | Module layout + shim-forwarding contract; demo/maintenance scripts (`tools/demo-central-engine.ps1`) | `modules/` dirs exist; `tools/factory-modules.ps1` exists; 55 `tools/*.ps1` shims contain `Compatibility shim` marker forwarding to `modules/factory-tools/tools/*` | Actual central install/sync script names were not evidenced in this worktree; observed mechanism is module layout + shim forwarding (gap: no single verified install/sync entrypoint cited). |
| Project registry / move session to project | Native OpenCode session/worktree APIs + FW policy | Keep work attached to right project | `AGENTS.md` rule 5; OpenCode `session.move` / worktree tools available | Policy requires register + move | `AGENTS.md` "New project..." | Not validated in this task; depends on local OpenCode tool availability. |
| Portability across unrelated projects/OSes | Gap / roadmap (partially unverified) | Reproduce factory outside this repo/Windows | Some scripts/templates exist; many tools are PowerShell (`.ps1`) | No complete cross-platform proof in this inventory | 165 files in `tools/` (mostly `.ps1` scripts/tests; 55 compatibility shims); only 1 workflow (`ci.yml`); no Linux/macOS execution evidence gathered | Claim should be "portable with adaptation" only after Workstream 5 validation. |

### 3.7 Governance / audit

| Capability | Class | User problem solved | Implementation location | Enforcement mechanism | Evidence pointer | Notes / limitation |
|---|---|---|---|---|---|---|
| Permission prompts for destructive/sensitive actions | Native OpenCode config + FW policy | Reduce accidental destructive/secret-leaking actions | `config/opencode.json.template` permissions | OpenCode permission system asks/blocks per configured patterns | `config/opencode.json.template` (`read`/`shell` ask rules) | Configurable; not a guarantee against all misuse. |
| Human-review gate for sensitive paths/decisions | FW integration/policy (+ process gate) | Owner control over high-risk changes | AGENTS.md G7/human review; `question` tool; system-installed `human-auth` skill (not a repo path) | Policy requires explicit review; merge-readiness/policy enforces G7 classification | runtime `AGENTS.md` "G7..." / "Merges..."; system skill `human-auth` present in session | Some steps remain operator-dependent by design. |
| Decision gate / append-only decision record | FW integration/policy + deterministic enforcement | Prevent undocumented/unsafe irreversible decisions | `tools/decision-gate.ps1`; `.harness/DECISIONS.md` (project state) | Decision-gate script + policy requires decision records | `tools/decision-gate.ps1` exists; README/templates include `DECISIONS.md` | Effectiveness depends on consistent invocation (process discipline). |
| Audit trail (journal, evidence, issue/PR links) | FW deterministic enforcement + external dependency | Reconstruct what happened and why | `.harness/journal.jsonl`, `.harness/evidence/*`, GH issues/PRs | Append-only journal; evidence files; merge/readiness records; PR/issue references | README state model; `merge-readiness` admission record path; AGENTS.md "Issue FIRST, cross-link..." | External audit depends on GitHub; local audit depends on using harness. |
| CI gate (tests/lint/check) | FW integration/policy + external dependency | Catch regressions before merge | `.github/workflows/ci.yml`; `tools/check.ps1` / test scripts | GitHub Actions runs configured checks (contents not deeply audited here) | `.github/workflows/ci.yml` exists | Only one workflow file observed; coverage depth not measured in this task. |

### 3.8 Observability

| Capability | Class | User problem solved | Implementation location | Enforcement mechanism | Evidence pointer | Notes / limitation |
|---|---|---|---|---|---|---|
| Dispatch telemetry / local dashboard surfaces | FW integration/policy | Understand dispatch behavior and bottlenecks | `tools/dispatch-telemetry.ps1`, `tools/dashboard/` (dir; contains `launch.ps1`, `index.html`, `app.js`, `style.css`, `README.md`) | Scripted logging/aggregation/rendering | tool files/dir present in worktree (`Test-Path` verified) | Prior draft named non-existent dashboard/events scripts; corrected to verified paths only. Completeness/uptime not proven here. |
| Gate/queue/watcher state visibility | FW deterministic enforcement (state files) + policy | Diagnose HOLD/BLOCK reasons | `tools/dispatch-gate.ps1`, `tools/dispatch-gate-watch.ps1`, `tools/dispatch-queue.ps1`, `tools/dispatch-watcher.md` | Gate prints reason codes/states; queue/gate state JSON files (machine-local) | `tools/dispatch-gate.ps1` header (exit codes/reasons); tool files present; `tools/dispatch-gate-state.json` is machine-local (may be absent in worktree) | Machine-local state; some files git-ignored by design. |
| Usage/budget observability | FW integration/policy | Track token/cost/usage risk | `tools/deepseek-usage-audit.py`, `tools/console-usage-export.py`, `tools/worker-model-audit.ps1`, `tools/token-budget-drift-check.ps1`, `tools/token-spend-alert.py`, `tools/rules-token-audit.ps1` | Scripts parse/export usage | files present in `tools/` (`Test-Path` verified) | Prior draft named a non-existent usage-audit script; corrected to verified paths only. Depends on provider logs/console exports; not real-time OpenCode-native metric. |

## 4. Claimed differentiators (consolidated)

| Differentiator | User problem | Implementation location (primary) | Enforcement mechanism | Evidence pointer | Class |
|---|---|---|---|---|---|
| File-backed task lifecycle with no-complete-without-verify | Prevent "done" claims with no durable evidence | `modules/factory-core/engine/harness.ps1`, `.harness/*` | Status machine + verify gating + journal/evidence files | `harness.ps1` header/command switch; README task model | FW deterministic enforcement |
| Admission+merge readiness fail-closed gates | Prevent unsafe merges and missing admission evidence | `modules/factory-tools/tools/merge-readiness.ps1`, `.harness/evidence/admission/*` | Exit-code gates; missing/non-ACCEPT record fails; PR checks evaluated | `merge-readiness.ps1` admission gate section; AGENTS G1-G8 rule | FW deterministic enforcement + external dependency |
| Dispatch gate with residency conflict BLOCK | Avoid host thrash and one-model-resident violations | `tools/dispatch-gate.ps1` (+ throttle/state) | Exit 0/2/3 semantics; baseline/cooldown/ramp; residency pre-check | `dispatch-gate.ps1` header and residency logic | FW deterministic enforcement |
| GitHub-authoritative board mirror discipline | Avoid local/remote board drift | `harness.ps1` sync-from-github + AGENTS/PROJECT policy | Sync-before-claim/status; fail-closed propagation | `harness.ps1` dispatch lines ~7320-7337; AGENTS "Board authority" | FW integration/policy + deterministic enforcement + external dependency |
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
| Board authority policy | `AGENTS.md` states GitHub Issues authoritative (D-246/T538), `.harness/tasks.json` local mirror, reconcile via `harness.ps1 sync-from-github`; claims/status propagate fail-closed. |
| Central engine mirror used operationally | `AGENTS.md` directs harness engine use from `D:\oc-factory-whip.worktrees\origin-main\orchestration\harness\harness.ps1` (engine v2.2.8) rather than stale main checkout; this is an operational policy/evidence pointer, not re-validated by running both here. |

## 6. Coverage map (required areas)

| Required coverage area | Inspected sources (representative) | Classification outcome summary | Confidence / caveat |
|---|---|---|---|
| Task management | `modules/factory-core/engine/harness.ps1`, `README.md`, `.harness/WORKFLOW.md`, AGENTS.md board rules | FW deterministic enforcement + policy around native agent/session primitives | High for code/policy presence; no live mutation test in this task. |
| Verification | `harness.ps1` verify/complete paths, `modules/factory-agents/agents/verifier.md`, `merge-readiness.ps1` | FW deterministic enforcement (state gate + admission/readiness) + process role separation | High for gating design; semantic verification quality unmeasured. |
| Durability/recovery | `README.md` (disk/journal/mirror), `state_index.py`, checkpoint notes in harness header, backup/doctor scripts | FW deterministic enforcement for state; scripts/policy for ops recovery | Medium-high; no induced-failure recovery drill here. |
| Parallel execution | `config/opencode.json.template` worktrees plugin, `dispatch-gate.ps1`, `dispatch-throttle.ps1`, budget/queue tools | Native subagents/worktrees + FW enforcement/policy for safe concurrency | Medium; real throughput/conflict rates deferred to Workstream 4. |
| Model/resource orchestration | `worker-model-select.ps1` shim, `dispatch-gate.ps1` residency block, `agent-fallback-swap.ps1`, compaction config | Mix of native model selection/config + FW policy/enforcement | Medium; no runtime model-fallback exercise. |
| Project inheritance/portability | `tools/bootstrap.ps1`, `tools/factory-modules.ps1`, `tools/demo-central-engine.ps1`, `modules/*` layout, module shims, template/config | Mostly FW integration/policy; portability partly gap | Low-medium for portability claim; Windows/PS bias evident; no verified single install/sync entrypoint script found. |
| Governance | `config/opencode.json.template` permissions, AGENTS G7/human review, `decision-gate.ps1`, merge-readiness | Native permission prompts + FW policy/deterministic gates | Medium-high; operator dependence remains by design. |
| Observability | `tools/dispatch-telemetry.ps1`, `tools/dashboard/` (launch.ps1/app.js/index.html), usage audit/export scripts (`tools/deepseek-usage-audit.py`, `tools/console-usage-export.py`, `tools/worker-model-audit.ps1`), gate reason codes/state files | FW integration/policy tooling; some machine-local state | Medium; no dashboard/runtime telemetry capture in this task. |

## 7. Gaps / risks / unverified (honest)

| Item | Class | Why it matters | Evidence / note |
|---|---|---|---|
| End-to-end reproducibility on a fresh unrelated project | Gap / roadmap | Epic #861 central test not yet proven by this doc | No fresh-project bootstrap trial executed in T933. |
| Cross-platform portability (non-Windows/PowerShell) | Gap / roadmap | Most enforcement/tools are `.ps1`; local infra assumptions exist | Tool inventory dominated by PowerShell; Basalt/local watchdog scripts Windows-specific. |
| Enforcement depends on callers using harness/policy | Gap / roadmap | Bypassing scripts can bypass deterministic gates | Engine is deterministic when used; agent/operator compliance still required for some flows. |
| GitHub dependency for board authority / PR gates | External dependency / risk | Outage/auth loss degrades workflow | `sync-from-github`, `gh` GraphQL in merge-readiness. |
| Evidence quality vs evidence existence | Gap / roadmap | Deterministic records do not guarantee semantic correctness | Verifier role/policy exists; no escaped-defect measurement here. |
| No runtime execution of merge/admission/gate commands in this task | Limitation | This is an evidence-backed inventory, not an operational proof run | Inspection only; no `harness.ps1 verify/complete`, no merge-readiness run. |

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

## 9. Inspection scope (what was actually inspected)

Inspected (real paths): `modules/factory-core/engine/{harness.ps1,README.md,harness-tests.ps1,state_index.py}`; `modules/factory-agents/agents/*.md`; `modules/factory-tools/tools/*` (selected + presence); `tools/*` (inventory/presence + selected headers: `tools/dispatch-gate.ps1`, `tools/worker-model-select.ps1`, `tools/merge-readiness.ps1` shim); `config/opencode.json.template`; `.github/workflows/ci.yml`; `skills/*` (repo); `docs/investigation/*` (listing); `.harness/WORKFLOW.md` (worktree); main-checkout board item `D:\oc-factory-whip\.harness\tasks.json` (T933 only, read-only).

Mechanical path audit (this revision): extracted 114 backticked path-like tokens from this doc; verified 91 repo-relative path candidates exist in worktree (`Test-Path`) + 2 runtime-absolute paths exist; classified 18 as glob/command-pattern tokens; reviewed remaining 16 non-resolving tokens as non-path/placeholders/machine-local state (`tools/dispatch-gate-state.json`, may be absent by design), plugin slug, commit/repo slug, conceptual `.harness/*` state-file names (worktree holds only `WORKFLOW.md` + `evidence/`), or file+line ref (`modules/factory-core/engine/harness.ps1:5921`, file verified). No remaining cited repo-file path was left unverified as an existing file claim.

Not inspected/re-run: full `harness-tests.ps1` execution, live GitHub sync, live merge-readiness against a PR, fresh-project bootstrap trial, OpenCode upstream docs fetch, provider fallback runtime test.

## 10. Bottom line

Factory Whip's defensible delta (at this baseline) is **not** the existence of agents/plugins/worktrees themselves; it is the **file-backed, fail-closed production protocol** layered on OpenCode primitives: deterministic task state + verification gating, admission/merge readiness checks, dispatch/resource guards, and board-audit discipline. The main unproven claim remains the epic's central test: repeatable, low-operator, cross-project reproduction under real end-to-end load and failure injection (Workstreams 2-6).