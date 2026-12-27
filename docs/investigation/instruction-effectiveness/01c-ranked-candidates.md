# 01c - Ranked experimental candidates (split from 01-instruction-inventory.md)

Split from 01-instruction-inventory.md to keep that index within the context/docs budget. Evidence content is unchanged; see the index for navigation.

## 6. Ranked experimental candidates (for Phases 2–4)

### Rank 1. Inspect the final diff before finishing (primary diff-inspection compliance case)

- **Current location(s):** `modules/factory-agents/agents/implementer.md:39-43 (canonical only); absent from C:\Users\Blu\.config\opencode\agents\implementer.md; related verifier rule modules/factory-agents/agents/verifier.md:35 / C:\Users\Blu\.config\opencode\agents\verifier.md:17`
- **Classification / disposition:** behavioural-intervention → `retain`
- **Rationale:** Provisional; directly matches issue #747 primary experiment. Exact control/treatment contrast already exists in repo vs live implementer; compliance can be scored mechanically from git diff/tool-event evidence after last code change; no harness gate currently requires final-diff inspection (longer-term option: enforce-deterministically via an observable completion requirement).
- **Suggested design:** Control = live implementer.md (no self-diff rule); Treatment = same + one explicit 'inspect complete final diff after last code change and before completion report' sentence; matched tasks/model tiers; score tool-event evidence only.

### Rank 2. Keep changes minimal / do not introduce new dependencies or patterns without need

- **Current location(s):** `modules/factory-agents/agents/implementer.md:25-26, C:\Users\Blu\.config\opencode\agents\implementer.md:25-26, modules/factory-agents/agents/time-routed.md:46-47`
- **Classification / disposition:** behavioural-intervention → `retain`
- **Rationale:** Named in the tweet hypothesis as null-effect generic rule; repeated in three role files; can be measured objectively via changed-line counts and dependency-manifest diffs.
- **Suggested design:** Compare unprompted vs prompted on equivalent bounded tasks across economical tiers; measure scope expansion and dependency-file edits.

### Rank 3. Exercise your change / run existing tests touching it (never claim 'verified')

- **Current location(s):** `modules/factory-agents/agents/implementer.md:27-29, C:\Users\Blu\.config\opencode\agents\implementer.md:27-29, modules/factory-agents/agents/time-routed.md:48-50`
- **Classification / disposition:** behavioural-intervention → `retain`
- **Rationale:** Named in the tweet hypothesis; duplicated across role agents; 'never claim verified' is a hard reporting boundary while running tests is measurable from command evidence; harness.ps1:4643,5054 gates board verification but not the agent's own test execution.
- **Suggested design:** Score test-command evidence after last code change and unsupported 'verified' claims; control vs treatment.

### Rank 4. Keep context lean: read only what the task needs; do not re-explore the whole project

- **Current location(s):** `modules/factory-agents/agents/implementer.md:37-38, C:\Users\Blu\.config\opencode\agents\implementer.md:36-37, modules/factory-agents/agents/time-routed.md:57-58, docs/workflow/required-reading.md:40-43`
- **Classification / disposition:** behavioural-intervention → `retain`
- **Rationale:** High token/cost impact on economical tiers; duplicated across implementer, time-routed and required-reading contract; measurable via read tool-call counts and input-token totals.
- **Suggested design:** Measure read-call count and input tokens against task correctness; control vs treatment.

### Rank 5. Stop-all: interrupt EVERY child sessionID, stop loops, dispatch nothing new, report, re-read tasks.json

- **Current location(s):** `C:\Users\Blu\.config\opencode\AGENTS.md:8, config/AGENTS.md:8, C:\Users\Blu\.config\opencode\skills\harness-rules\SKILL.md:30-32`
- **Classification / disposition:** hard-constraint-policy → `retain`
- **Rationale:** High-impact safety/economic boundary; no deterministic stop-all gate exists; duplicated in three active sources with consistent wording, making it a good candidate for consolidation into one canonical location rather than removal.
- **Suggested design:** Observational compliance audit on stop directives; keep boundary regardless of baseline compliance per issue #747 constraints.

### Rank 6. Headless-only Godot historical rule (LIFTED 2026-12-24) + headless-godot-policy skill

- **Current location(s):** `C:\Users\Blu\.config\opencode\AGENTS.md:11, config/AGENTS.md:6,11,22, C:\Users\Blu\.config\opencode\skills\headless-godot-policy\SKILL.md:3-26,36`
- **Classification / disposition:** hard-constraint-policy → `rewrite`
- **Rationale:** Highest measurable token waste from a single contradicted rule: always-resident historical text plus full skill plus enforcement helper; owner already lifted the constraint, so removal has no safety cost if historical note is dereferenced cleanly.
- **Suggested design:** No behavioural experiment needed; reconcile live/canonical/skill/helper to the owner's 2026-12-24 decision.

### Rank 7. Before EVERY subagent dispatch run tools/dispatch-gate.ps1; HOLD -> dispatch nothing

- **Current location(s):** `C:\Users\Blu\.config\opencode\AGENTS.md:13, modules/factory-agents/agents/orchestrator.md:14, C:\Users\Blu\.config\opencode\skills\harness-rules\SKILL.md:47`
- **Classification / disposition:** deterministic-enforcement → `enforce-deterministically`
- **Rationale:** Gate already exists (tools/dispatch-gate.ps1:884 HOLD, :893 -Enqueue); prompt text repeats the same rule three times. Highest-value candidate for replacing prompt text with observable gate evidence, with caveat that calling the gate remains an agent action.
- **Suggested design:** Measure gate-invocation compliance with and without the prompt line; verify exit-code HOLD behaviour deterministically.
