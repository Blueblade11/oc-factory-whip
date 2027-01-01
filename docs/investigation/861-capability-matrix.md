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

## 3. Capability matrix (concise; full evidence rows archived)

Full 7-column evidence rows per capability (User problem / Implementation / Enforcement / Evidence / Notes): [`archive/861-capability-matrix-rows.md`](archive/861-capability-matrix-rows.md). Classes per §2.

### 3.1 Task management / board authority

| Capability | Class | Primary implementation | Note |
|---|---|---|---|
| Specialized agent roles (orchestrator/implementer/verifier/documenter) | Native OpenCode + FW integration/policy | `modules/factory-agents/agents/{orchestrator,implementer,verifier,documenter,time-routed}.md` | Role primitive native; contracts/prompts are FW policy. |
| Persistent task graph with statuses/deps/attempts | FW deterministic enforcement | `modules/factory-core/engine/harness.ps1`; `.harness/tasks.json`, `journal.jsonl`, `.harness/TASKS.md` | Engine-enforced transitions, dep checks, journal. |
| File-claim conflict control | FW deterministic enforcement | `harness.ps1` (`Invoke-ClaimsCheck`) | Refuses conflicting active claims. |
| Board authority = GitHub Issues; local mirror reconciled | FW integration/policy + deterministic enforcement + external dependency | `harness.ps1 sync-from-github`; runtime AGENTS.md / `.harness/PROJECT.md` | Fail-closed propagation; needs GitHub/auth. |
| Deterministic reassignment / recovery transitions | FW deterministic enforcement | `harness.ps1 reassign` | Preserves verification records/attempts; journaled. |
| Human-readable rendered state | FW deterministic enforcement | `harness.ps1 report` -> `.harness/TASKS.md`, `PROJECT_STATE.md`, `DELIVERABLES.md` | Freshness depends on running report. |

### 3.2 Verification / merge gates

| Capability | Class | Primary implementation | Note |
|---|---|---|---|
| Declared verification stages (1-6) + verify records | FW deterministic enforcement | `harness.ps1 verify`; `.harness/evidence/<task>/` | `complete` refused unless task Verified. |
| Independent verifier role (no self-verify) | FW integration/policy (+ process gate) | `modules/factory-agents/agents/verifier.md`; verify identity `-By` | Harness checks + role policy. |
| Merge admission record (I85C) required before readiness | FW deterministic enforcement | `modules/factory-tools/tools/merge-readiness.ps1`; `.harness/evidence/admission/<task>-<ref>/record.json` | Fail-closed if missing/unreadable/non-ACCEPT; local gate only. |
| PR merge readiness gates G1-G8 / review/CI checks | FW deterministic enforcement + external dependency | `merge-readiness.ps1`; `docs/workflow/autonomous-merge-policy.md` | GraphQL/`gh` + lint gates; needs GitHub/auth. |
| G7 human-review path guard | FW deterministic enforcement (path policy) + integration/policy | `merge-readiness`; runtime AGENTS.md G7 paths | Sensitive paths require owner review; merge via PR API only. |

### 3.3 Durability / recovery

| Capability | Class | Primary implementation | Note |
|---|---|---|---|
| Disk-backed state survives restart/compaction | FW deterministic enforcement | `.harness/tasks.json`, `journal.jsonl`, evidence dirs; harness report/list/next | File state is source of truth; journal append-only. |
| Journal + migration/verify-mirror for SQLite optional mirror | FW deterministic enforcement | `harness.ps1 migrate/verify-mirror`; `modules/factory-core/engine/state_index.py` | Hash-guarded dual-write; optional Python; no read cutover. |
| Checkpoint / receipt evidence for impl/complete | FW deterministic enforcement | `harness.ps1` checkpoints (`.harness/evidence/checkpoints/<id>/manifest.json`) | COMPLETED derived from records; forensic scan. |
| Engine self-tests for state-machine rules | FW deterministic enforcement (regression guard) | `modules/factory-core/engine/harness-tests.ps1` | Not executed in T933. |
| Watchdog/supervision for resident/local runtime | FW integration/policy + external dependency | `tools/basalt-resident-watchdog.ps1`, `tools/basalt-residency-guard.ps1` | Windows/PowerShell/local-infra specific. |
| Backup/bootstrap/doctor/restore scripts | FW integration/policy + external dependency | `tools/backup.ps1`, `tools/bootstrap.ps1`, `modules/factory-tools/tools/doctor.ps1`, `tools/restore.ps1`, `tools/factory.ps1` | Needs operator/env prerequisites. |

### 3.4 Parallel execution

| Capability | Class | Primary implementation | Note |
|---|---|---|---|
| Subagent/background delegation | Native OpenCode | OpenCode runtime `subagent` tool | Native; FW adds usage policy. |
| Git worktree isolation for editing subagents | Native OpenCode plugin + FW integration/policy | `config/opencode.json.template` plugin `opencode-worktrees`; skill `worktree-isolation` | Needs plugin + git worktrees. |
| Dispatch gate (load/cooldown/ramp) | FW deterministic enforcement | `tools/dispatch-gate.ps1`; `tools/dispatch-throttle.ps1`; `tools/dispatch-gate-state.json` | Exit 0 GO / 2 HOLD / 3 BLOCK; baseline PID exclusion. |
| Dispatch throttle/cooldown state | FW deterministic enforcement | `tools/dispatch-throttle.ps1`; `tools/dispatch-gate-state.json` | Persisted cooldown/wave classification; machine-local. |
| Parallel cap / budget guard | FW integration/policy + deterministic enforcement | `tools/agent-budget.ps1`; `tools/dispatch-exempt.json` (D-238) | Cap 20 is policy/config bound. |
| Zero-token dispatch watcher | FW integration/policy | `tools/dispatch-gate-watch.ps1` | No in-turn LLM re-poll. |
| Queue/duplicate-dispatch guard | FW integration/policy | `tools/dispatch-queue.ps1`, `tools/duplicate-dispatch-guard.ps1`, `tools/dispatch-watcher.md` | Needs process discipline. |

### 3.5 Model / resource orchestration

| Capability | Class | Primary implementation | Note |
|---|---|---|---|
| Model/provider selection at dispatch | Native OpenCode (model selection) + FW integration/policy | `tools/worker-model-select.ps1` (shim -> module) | Policy `-Depth 1`; no hardcoded paid model. |
| Resident-model conflict guard (Basalt/local) | FW deterministic enforcement + external dependency | `tools/dispatch-gate.ps1` residency target check (T588/#785) | Exit 3 BLOCK on conflict/unreachable (fail closed). |
| Fallback on rate limit (429) inside same session | FW integration/policy | policy; `tools/agent-fallback-swap.ps1` | Swap inside same subagent session along fallback chain. |
| Time-routed / off-peak model routing | FW integration/policy + external dependency | `modules/factory-agents/agents/time-routed.md`; `tools/deepseek-usage-audit.py` | Provider windows/external switcher; not harness-enforced. |
| Compaction/context budgeting | Native OpenCode config + FW integration/policy | `config/opencode.json.template`; `tools/context-budget-*.ps1` | Native compaction; FW budget lint when run. |

### 3.6 Project inheritance / portability

| Capability | Class | Primary implementation | Note |
|---|---|---|---|
| Project init/bootstrap templates | FW integration/policy | `tools/bootstrap.ps1`, `tools/factory.ps1`, `modules/factory-core/engine/templates/` | Windows/PowerShell-first. |
| Central module install/sync model | FW integration/policy | `modules/factory-{core,tools,agents}/`; 55 `tools/*.ps1` shims (T068) | No single verified install/sync entrypoint cited (gap). |
| Project registry / move session to project | Native OpenCode session/worktree APIs + FW policy | runtime AGENTS.md rule 5; OpenCode `session.move`/worktree tools | Not validated here. |
| Portability across unrelated projects/OSes | Gap / roadmap (partially unverified) | scripts/templates; mostly PowerShell (`.ps1`) | No cross-platform proof yet (W5). |

### 3.7 Governance / audit

| Capability | Class | Primary implementation | Note |
|---|---|---|---|
| Permission prompts for destructive/sensitive actions | Native OpenCode config + FW policy | `config/opencode.json.template` permissions | Configurable; not foolproof. |
| Human-review gate for sensitive paths/decisions | FW integration/policy (+ process gate) | AGENTS G7/human review; `question` tool; system `human-auth` skill | Operator-dependent by design. |
| Decision gate / append-only decision record | FW integration/policy + deterministic enforcement | `tools/decision-gate.ps1`; `.harness/DECISIONS.md` | Depends on consistent invocation. |
| Audit trail (journal, evidence, issue/PR links) | FW deterministic enforcement + external dependency | `.harness/journal.jsonl`, `.harness/evidence/*`, GH issues/PRs | Depends on GitHub + harness use. |
| CI gate (tests/lint/check) | FW integration/policy + external dependency | `.github/workflows/ci.yml`; `tools/check.ps1` | 1 workflow only; depth not measured. |

### 3.8 Observability

| Capability | Class | Primary implementation | Note |
|---|---|---|---|
| Dispatch telemetry / local dashboard surfaces | FW integration/policy | `tools/dispatch-telemetry.ps1`; `tools/dashboard/` | Completeness unproven. |
| Gate/queue/watcher state visibility | FW deterministic enforcement (state files) + policy | `tools/dispatch-gate.ps1`, `tools/dispatch-gate-watch.ps1`, `tools/dispatch-queue.ps1` | Some state git-ignored (machine-local). |
| Usage/budget observability | FW integration/policy | `tools/deepseek-usage-audit.py`, `tools/console-usage-export.py`, `tools/worker-model-audit.ps1`, `tools/token-budget-drift-check.ps1`, `tools/token-spend-alert.py`, `tools/rules-token-audit.ps1` | Provider logs/exports; not a real-time native metric. |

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

## 5a-9. Evidence appendix (archived, on demand)

Original §5a (Concrete evidence notes / spot checks), §6 (Coverage map), §8 (Source inventory snapshot) and §9 (Inspection scope) are preserved verbatim in [`archive/861-capability-matrix-evidence.md`](archive/861-capability-matrix-evidence.md); the full §3 evidence rows live in [`archive/861-capability-matrix-rows.md`](archive/861-capability-matrix-rows.md). Canonical record: this doc + issue #861.

## 7. Gaps / risks / unverified (honest)

| Item | Class | Why it matters | Evidence / note |
|---|---|---|---|
| End-to-end reproducibility on a fresh unrelated project | Gap / roadmap | Epic #861 central test not yet proven by this doc | No fresh-project trial in T933. |
| Cross-platform portability (non-Windows/PowerShell) | Gap / roadmap | Most enforcement/tools are `.ps1`; local infra assumptions exist | PowerShell-heavy; local watchdogs Windows-specific. |
| Enforcement depends on callers using harness/policy | Gap / roadmap | Bypassing scripts can bypass deterministic gates | Deterministic when used; some flows still need compliance. |
| GitHub dependency for board authority / PR gates | External dependency / risk | Outage/auth loss degrades workflow | `sync-from-github` + `gh` GraphQL. |
| Evidence quality vs evidence existence | Gap / roadmap | Deterministic records do not guarantee semantic correctness | Verifier role exists; escaped-defect rate unmeasured. |
| No runtime execution of merge/admission/gate commands in this task | Limitation | This is an evidence-backed inventory, not an operational proof run | Inspection only; no `modules/factory-core/engine/harness.ps1 verify/complete`, no merge-readiness run. |

## 10. Bottom line

Factory Whip's defensible delta (at this baseline) is **not** the existence of agents/plugins/worktrees themselves; it is the **file-backed, fail-closed production protocol** layered on OpenCode primitives: deterministic task state + verification gating, admission/merge readiness checks, dispatch/resource guards, and board-audit discipline. The main unproven claim remains the epic's central test: repeatable, low-operator, cross-project reproduction under real end-to-end load and failure injection (Workstreams 2-6).
