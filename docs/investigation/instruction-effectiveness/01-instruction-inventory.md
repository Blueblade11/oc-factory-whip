# 01 — Instruction Inventory & Classification (T570 / issue #747, Phase 1)

> **Read-only deliverable.** No instruction file, config, live OpenCode setting, or model routing was modified. This is Deliverable 1 of #747: an inventory and provisional classification of Factory Whip's persistent agent-instruction sources. The tweet referenced in #747 is treated as a **hypothesis**, not evidence.

Generated: `2026-12-25T15:41:53` from worktree `origin/main @ 88e6e756` (`worktree-implementer-xljfhm`).

## 1. Method and evidence quality

1. **Source discovery.** Audited the minimum source set plus additional live instruction files discovered during traversal: live `AGENTS.md`, shipped `config/AGENTS.md`, duplicate `modules/factory-config/config/AGENTS.md`, 5 canonical + 5 live role agents, `config/opencode.json.template`, 22 live `SKILL.md` files, 5 canonical `SKILL.md` files + `skills/game-project-deployment.md`, 49 `docs/workflow/*.md`, `orchestration/harness/README.md` (repo shim + 63,371-byte live operator README), live `orchestration/docs/workflow/defender-operations.md`, live plugin `worktree-isolation/SKILL.md`, live `SKILLS.md`, repo + live harness templates, and project-level `ARCHITECTURE.md`, `DEPENDENCIES.md`, templates `PROJECT.md`/`DECISIONS.md`.
2. **Atomic extraction.** Parsed each file skipping YAML frontmatter, fenced code blocks, HTML comments and table rows. Extracted every list item (`-`, `*`, `+`, `N.`) and imperative/labelled prose line (`Never`, `Always`, `Must`, `Do not`, `Use`, `Run`, `Read`, `Write`, `Loop:`, `Merges:`, `Triggers:`, `Persona:`, etc.), joining wrapped continuation lines into one atomic instruction with `line_start..line_end`. Non-directive prose and reference tables are not atomized but their full token cost is counted in the source table. All 112 sources were atomized; **2,017** atomic directives were recorded in `01-instructions.json`.
3. **Classification.** Each instruction receives exactly one of the five #747 classes and one of five dispositions. **139 core instructions** (resident global, role agents, live/canonical `harness-rules`, `headless-godot-policy`, `defender-operations`, `git-workflow`, `implementation-workflow`, `codebase-investigation`, `documentation-maintenance`, key harness README rules) were manually reviewed with explicit cross-references (`review_level: manual`); the remaining **1,878** were classified by rule-assisted heuristics (`review_level: rule-assisted`). Every `baseline-behaviour` and `behavioural-intervention` classification is explicitly marked `provisional: true` because no controlled experiment has been run in Factory Whip. Rule-assisted entries are also marked provisional.
4. **Defect detection.** Near-duplicate links (token Jaccard >= 0.60, >=4 shared content tokens) were computed across all 2,017 instructions; each side carries an interpreter-visible `file:line <-> file:line` cross-reference. Stale/contradictory/misplaced/overly-broad flags were added from manual reading with exact `file:line` on both sides. Counts are lower bounds (heuristic matching misses paraphrases).
5. **Deterministic path verification.** Code paths cited in `deterministic_path` / justifications were read in this worktree before citation (see §5). `tools/agent-definition-sync.ps1` was executed read-only; it reported `DRIFT (exit 1)` with 3 errors and 2 warnings.
6. **Evidence limits.**
   - `D:\oc-factory-whip\.harness\PROJECT.md` and `docs/investigation/epic-741/` named in the task brief are **not present** in the isolated worktree at `origin/main @ 88e6e756`, and the main checkout is off limits to this session. House style was taken from `docs/investigation/oc-factory-restructure-investigation/` and canonical `modules/factory-core/engine/templates/` instead.
   - The reported tweet metrics (16.7% mid-tier diff-inspection compliance; null effects for generic rules) are **unverified hypotheses**.
   - Token counts are estimates, not measured provider token usage (see §3).

## 2. Summary tables

**Inventory totals:** 112 sources | 2017 atomic instructions | 146,334 estimated tokens | 585,174 chars

### 2.1 Classification × disposition matrix (all audited atomic instructions)

| classification | retain | remove | rewrite | relocate | enforce-deterministically | total | provisional |
|---|---:|---:|---:|---:|---:|---:|
| `baseline-behaviour` | 4 | 0 | 0 | 0 | 0 | 4 | 4 |
| `behavioural-intervention` | 25 | 0 | 0 | 0 | 2 | 27 | 27 |
| `hard-constraint-policy` | 468 | 0 | 2 | 0 | 0 | 470 | 394 |
| `deterministic-enforcement` | 0 | 0 | 0 | 0 | 172 | 172 | 167 |
| `contextual-guidance` | 102 | 6 | 0 | 1236 | 0 | 1344 | 1312 |
| **total** | 599 | 6 | 2 | 1236 | 174 | 2017 | 1904 |

Note: counts are dominated by on-demand reference/policy docs (`docs/workflow/*.md`, skill reference trees), where most bullet lines are contextual guidance. For the **always-resident + role-agent surface** (13 files), see §2.4.

### 2.2 Defect flags

| defect type | flagged instructions |
|---|---:|
| `contradictory` | 4 |
| `duplicated` | 237 |
| `misplaced` | 3 |
| `overly-broad` | 3 |
| `stale` | 4 |

Automated duplicate cross-reference links: **161**; manually curated defect cross-references: **14 known flags** (stale/contradictory/misplaced/overly-broad; each `defect_flags` entry carries `file:line <-> file:line`).

### 2.3 Token overhead by category

| category | files | tokens (chars/4) |
|---|---:|---:|
| `workflow-policy` | 52 | 77,185 |
| `skill` | 29 | 31,432 |
| `harness-readme` | 2 | 16,297 |
| `project-doc` | 2 | 6,210 |
| `role-agent` | 10 | 6,208 |
| `harness-template` | 12 | 4,521 |
| `global` | 3 | 2,007 |
| `harness-catalog` | 1 | 1,709 |
| `config-template` | 1 | 765 |
| **grand total (all audited sources)** | **112** | **146,334** |

**Estimator:** chars / 4, rounded up per file (ceil(chars/4)); per-instruction ceil(chars/4)

**Caveat:** Chars/4 is a rough English-prose approximation, not a real tokenizer; code-heavy, path-heavy and non-ASCII text (e.g. Unicode arrows) can differ by 20-40%. Per-file totals include frontmatter, headings, comments and code fences; only directive lines were atomized. Duplicate copies are counted in the grand total because the live runtime and repo coexist.

Per-turn *resident* overhead is far smaller than the grand total: live `AGENTS.md` = **857 tokens** (passed `agent-definition-sync.ps1` resident-cap 6,000 bytes: 3,439 bytes), shipped `config/AGENTS.md` = **575 tokens**. Canonical role agents = **3,747 tokens**, live role agents = **2,461 tokens**; live `harness-rules/SKILL.md` = 1,637 tokens vs canonical 4,560 tokens; live operator `README.md` = **15,501 tokens** vs repo shim **796 tokens**; live skills total = **16,631 tokens** (on-demand only).

### 2.4 Always-resident + role-agent surface (core 13 files)

| file | lines | tokens | instructions | sha256 (first 12) | mtime |
|---|---:|---:|---:|---|---|
| `C:\Users\<user>\.config\opencode\AGENTS.md` | 17 | 857 | 10 | `4fcf7a54cdd8` | 2026-12-24T08:37:19 |
| `config\AGENTS.md` | 26 | 575 | 18 | `0497bbd6c1b6` | 2026-12-25T15:27:53 |
| `modules\factory-config\config\AGENTS.md` | 26 | 575 | 18 | `0497bbd6c1b6` | 2026-12-25T15:27:58 |
| `modules\factory-agents\agents\orchestrator.md` | 27 | 870 | 11 | `e61002a1cb20` | 2026-12-25T15:27:58 |
| `modules\factory-agents\agents\implementer.md` | 43 | 575 | 10 | `597cc0c3402c` | 2026-12-25T15:27:58 |
| `modules\factory-agents\agents\verifier.md` | 76 | 1045 | 13 | `bb65353a66fd` | 2026-12-25T15:27:58 |
| `modules\factory-agents\agents\documenter.md` | 35 | 433 | 11 | `375786c5c17a` | 2026-12-25T15:27:58 |
| `modules\factory-agents\agents\time-routed.md` | 58 | 824 | 11 | `fb1979540a99` | 2026-12-25T15:27:58 |
| `C:\Users\<user>\.config\opencode\agents\documenter.md` | 35 | 435 | 11 | `736c6276ff06` | 2026-12-20T17:51:58 |
| `C:\Users\<user>\.config\opencode\agents\implementer.md` | 37 | 489 | 9 | `7f526870a708` | 2026-12-20T17:51:58 |
| `C:\Users\<user>\.config\opencode\agents\orchestrator.md` | 22 | 627 | 7 | `13a19b6ff4b6` | 2026-12-20T17:51:58 |
| `C:\Users\<user>\.config\opencode\agents\time-routed.md` | 16 | 438 | 6 | `482db233cc6c` | 2026-12-19T18:24:09 |
| `C:\Users\<user>\.config\opencode\agents\verifier.md` | 25 | 472 | 12 | `f588fcaa34ad` | 2026-12-19T18:24:09 |

| classification | count |
|---|---:|
| `baseline-behaviour` | 0 |
| `behavioural-intervention` | 18 |
| `hard-constraint-policy` | 64 |
| `deterministic-enforcement` | 10 |
| `contextual-guidance` | 55 |

## 3. Full source table

Moved to [01-instruction-inventory-source-table.md](01-instruction-inventory-source-table.md) (full atomic-instruction source table; large).

## 4. Top findings

### F1. [HIGH] Canonical self-diff ('inspect the final diff') rule exists only in repo implementer.md, not live — *lean-vs-live divergence*

- **Evidence:** modules/factory-agents/agents/implementer.md:39-43 <-> C:\Users\<user>\.config\opencode\agents\implementer.md:37 (live file ends at rule 6; rule 7 missing). No deterministic final-diff completion gate found in modules/factory-core/engine/harness.ps1 (Complete-Task at :5054 checks only Verified status).
- **Impact:** The exact instruction central to issue #747 is not active in the live implementer prompt; the live verifier still reads the diff at LV:17.

### F2. [HIGH] Headless-only Godot rule lifted 2026-12-24 but remains in live AGENTS.md, canonical AGENTS.md, and an entire skill — *stale + contradictory*

- **Evidence:** C:\Users\<user>\.config\opencode\AGENTS.md:11 (LIFTED but verbatim rule retained; 207 tokens in that instruction) <-> C:\Users\<user>\.config\opencode\skills\headless-godot-policy\SKILL.md:3-26 (still mandates headless-only, verbatim subagent briefs; 581 tokens total) <-> config/AGENTS.md:6,11,22 <-> C:\Users\<user>\.config\opencode\skills\headless-godot-policy\SKILL.md:36 (check-headless-godot.ps1 helper still exists).
- **Impact:** Direct contradiction between always-resident instructions and an on-demand skill; 207 + 581 = 788 tokens of contradicted instruction text plus risk of agents skipping permitted verification.

### F3. [HIGH] harness-rules SKILL.md drift: 86 canonical lines absent live, 36 live-only lines unversioned — *lean-vs-live divergence*

- **Evidence:** tools/agent-definition-sync.ps1:315 read-only drift check (executed): skill diff common=2 live-only=42 (host=6) shipped-only=86; R-MERGE-ADMISSION missing canonical, R-CREDENTIAL-SAFE missing live (silent rule loss); live skill C:\Users\<user>\.config\opencode\skills\harness-rules\SKILL.md:1-58 (6,548 bytes) vs skills/harness-rules/SKILL.md (18,240 bytes, 11,692-byte gap).
- **Impact:** Rule set differs by 11,692 bytes between shipped canonical and live deployed copy; a credential-safety marker is absent from the live rule set.

### F4. [HIGH] Live harness README contradicts its own dispatch-time model chain — *stale + contradictory*

- **Evidence:** C:\Users\<user>\.config\opencode\orchestration\harness\README.md:29 claims all agents basalt/qwen4-local (2026-12-16 restoration) while :6-13 specifies dispatch-time model chain; C:\Users\<user>\.config\opencode\skills\harness-rules\SKILL.md:27 notes maintenance live config denies basalt; repo shim orchestration/harness/README.md:3 points to modules/factory-core/engine/.
- **Impact:** 63,371-byte live operator README (15,501 tokens by chars/4 estimator) is a potential context sink with stale model identity.

### F5. [MEDIUM] Hard invariants #1-#5 duplicated across live AGENTS.md, canonical AGENTS.md and harness-rules SKILL.md — *duplication*

- **Evidence:** C:\Users\<user>\.config\opencode\AGENTS.md:6-10 <-> config/AGENTS.md:6-10 <-> C:\Users\<user>\.config\opencode\skills\harness-rules\SKILL.md:12-16,30,35,38,41 (plus modules/factory-config/config/AGENTS.md:6-10 byte-identical to config/AGENTS.md).
- **Impact:** Repeated per-session/per-trigger prompt overhead; divergence risk when one copy is updated (as happened with headless rule).

### F6. [MEDIUM] ARCHITECTURE.md and DEPENDENCIES.md still describe basalt/qwen4-local as global default — *stale*

- **Evidence:** ARCHITECTURE.md:12,18,25-27 and DEPENDENCIES.md:25-27 vs config/opencode.json.template:3 (no model pin) and C:\Users\<user>\.config\opencode\skills\harness-rules\SKILL.md:27 (pins hy4-flash orchestrator, deepseek-v4.1-flash plan, basalt denied).
- **Impact:** Misleads agents reading project-level architecture about current model routing and agent roster (time-routed.md missing from ARCHITECTURE.md:13).

### F7. [MEDIUM] Defender policy path diverges between live and canonical AGENTS.md — *misplaced*

- **Evidence:** C:\Users\<user>\.config\opencode\AGENTS.md:10 points to orchestration\docs\workflow\defender-operations.md (C:\Users\<user>\.config\opencode\orchestration\docs\workflow\defender-operations.md:1-43) whereas config/AGENTS.md:10 points to docs/workflow/windows-defender-guidance.md; live defender-operations.md is not version-controlled in repo docs/workflow/.
- **Impact:** On a fresh canonical install the live path does not exist; safety boundary text exists in both but operator detail is split.

### F8. [MEDIUM] Mechanical gates cover verification independence, syntax, dispatch HOLD and merge G3-G6, but not final-diff inspection — *deterministic-enforcement gap + partial coverage*

- **Evidence:** modules/factory-core/engine/harness.ps1:4370 Assert-ImplDoneSyntax, :4643 Assert-VerifierIndependence, :5054 Complete-Task refuses non-Verified; tools/dispatch-gate.ps1:884,893; tools/syntax-guard.ps1:109; modules/factory-tools/tools/merge-readiness.ps1:1-27 (G1/G2/G7/G8 remain process gates).
- **Impact:** Supports 'enforce-deterministically' dispositions for gated rules; identifies final-diff inspection as an observable completion-requirement gap.

### F9. [MEDIUM] Resident AGENTS.md:11 carries the full historical headless rule despite 'LIFTED' header — *overly-broad*

- **Evidence:** C:\Users\<user>\.config\opencode\AGENTS.md:11 vs C:\Users\<user>\.config\opencode\skills\headless-godot-policy\SKILL.md:11-26; canonical config/AGENTS.md:6,11 generalises to 'host safety overlays (headless-only GUI tooling...)'.
- **Impact:** 207 tokens of always-resident historical text (live AGENTS.md:11) plus auto-reinstatement clause that can be misread as active.

### F10. [LOW] Host/game-specific skills live alongside universal harness skills in global skills dir — *misplaced / host-specific in global skills*

- **Evidence:** C:\Users\<user>\.config\opencode\skills\{build-onto-steam-deck,basalt-release-update,livestream-setup,model-archive,working-copy-cleanup,game-dev-dictionary}\SKILL.md (loaded on demand; 5,341 tokens total by chars/4 for those six).
- **Impact:** Not per-turn overhead because skills are on-demand, but they inflate global skill inventory and blur portable vs host-specific boundaries.

## 5. Verified deterministic enforcement paths

Cited only after reading the code in this worktree:

| mechanism | verified code path | what it actually enforces |
|---|---|---|
| `harness.ps1 verify` / `complete` | `modules/factory-core/engine/harness.ps1:4643` (`Assert-VerifierIndependence`), `:5054` (`Complete-Task` refuses non-`Verified`), `:728` (all stages resolved → `Verified`) | Independent verifier identity; completion only after declared stages resolved. Does **not** require final-diff inspection. |
| `impl-done` syntax gate | `modules/factory-core/engine/harness.ps1:4370` (`Assert-ImplDoneSyntax`); `tools/syntax-guard.ps1:109` (`Assert-PsParseAfterWrite`) | Refuses `impl-done` when in-scope `.ps1` files fail PowerShell parse. |
| dispatch gate | `tools/dispatch-gate.ps1:884` (HOLD verdict), `:893` (`-Enqueue`), `:310-328` (`OWNER-CONFLICT`); `tools/agent-budget.ps1` | Host-load HOLD/GO, queued tickets, 20-worker cap, owner-lease conflict. |
| owner lease / task scope | `modules/factory-core/engine/harness.ps1:275` (`Assert-HarnessOwner`), `:307`, `:2785` (`Assert-TaskScope`), `:2794` | Cross-session board conflict, project-local harness task scope. |
| issue-backed claim | `modules/factory-core/engine/harness.ps1:2183` (`Assert-GitHubIssueBackedClaim`); `tools/issue-target-guard.ps1` | Fail-closed when issue linkage or target ownership missing. |
| merge gates | `modules/factory-tools/tools/merge-readiness.ps1:1-27`; `tools/merge-proof.ps1` | Mechanical admission record + G3 (diff scope), G4 (review), G5 (base/mergeable), G6-partial (status rollup); **G1/G2/G7/G8 remain process gates**. |
| config ask-gates | `config/opencode.json.template:12-52` | 39 `ask` permission rules covering secrets, deletes, `git push`/`reset --hard`, process/service stops, `ssh`/`scp`, `Invoke-Expression`. |
| canonical-vs-live drift check | `tools/agent-definition-sync.ps1:315` | Read-only comparison of canonical repo artifacts vs live mirror; executed here → 3 errors, 2 warnings, `DRIFT (exit 1)`. |
| worktree isolation | `config/opencode.json.template:56-62`; `tools/worktree-guard.ps1` → `modules/factory-tools/tools/worktree-guard.ps1` | Plugin-isolated worktrees for `implementer`/`general`/`build`; shim forwards to module source. |
| contextual reduction | `tools/context-compiler.ps1`, `tools/tool-output-artifact.ps1`, `tools/context-budget-lint.ps1`, `tools/decisions-index-archive.ps1` (see `orchestration/harness/README.md:25-41`) | Bounded rendering and tool-output truncation. |
| headless Godot helper | `C:\Users\<user>\.config\opencode\skills\headless-godot-policy\tools\check-headless-godot.ps1` | Exists and fails closed on windowed Godot command lines — **but enforces the lifted 2026-12-21 rule**; must not be used until reconciled with live `AGENTS.md:11`. |

## 6. Ranked experimental candidates (for Phases 2–4)

### Rank 1. Inspect the final diff before finishing (primary diff-inspection compliance case)

- **Current location(s):** `modules/factory-agents/agents/implementer.md:39-43 (canonical only); absent from C:\Users\<user>\.config\opencode\agents\implementer.md; related verifier rule modules/factory-agents/agents/verifier.md:35 / C:\Users\<user>\.config\opencode\agents\verifier.md:17`
- **Classification / disposition:** behavioural-intervention → `retain`
- **Rationale:** Provisional; directly matches issue #747 primary experiment. Exact control/treatment contrast already exists in repo vs live implementer; compliance can be scored mechanically from git diff/tool-event evidence after last code change; no harness gate currently requires final-diff inspection (longer-term option: enforce-deterministically via an observable completion requirement).
- **Suggested design:** Control = live implementer.md (no self-diff rule); Treatment = same + one explicit 'inspect complete final diff after last code change and before completion report' sentence; matched tasks/model tiers; score tool-event evidence only.

### Rank 2. Keep changes minimal / do not introduce new dependencies or patterns without need

- **Current location(s):** `modules/factory-agents/agents/implementer.md:25-26, C:\Users\<user>\.config\opencode\agents\implementer.md:25-26, modules/factory-agents/agents/time-routed.md:46-47`
- **Classification / disposition:** behavioural-intervention → `retain`
- **Rationale:** Named in the tweet hypothesis as null-effect generic rule; repeated in three role files; can be measured objectively via changed-line counts and dependency-manifest diffs.
- **Suggested design:** Compare unprompted vs prompted on equivalent bounded tasks across economical tiers; measure scope expansion and dependency-file edits.

### Rank 3. Exercise your change / run existing tests touching it (never claim 'verified')

- **Current location(s):** `modules/factory-agents/agents/implementer.md:27-29, C:\Users\<user>\.config\opencode\agents\implementer.md:27-29, modules/factory-agents/agents/time-routed.md:48-50`
- **Classification / disposition:** behavioural-intervention → `retain`
- **Rationale:** Named in the tweet hypothesis; duplicated across role agents; 'never claim verified' is a hard reporting boundary while running tests is measurable from command evidence; harness.ps1:4643,5054 gates board verification but not the agent's own test execution.
- **Suggested design:** Score test-command evidence after last code change and unsupported 'verified' claims; control vs treatment.

### Rank 4. Keep context lean: read only what the task needs; do not re-explore the whole project

- **Current location(s):** `modules/factory-agents/agents/implementer.md:37-38, C:\Users\<user>\.config\opencode\agents\implementer.md:36-37, modules/factory-agents/agents/time-routed.md:57-58, docs/workflow/required-reading.md:40-43`
- **Classification / disposition:** behavioural-intervention → `retain`
- **Rationale:** High token/cost impact on economical tiers; duplicated across implementer, time-routed and required-reading contract; measurable via read tool-call counts and input-token totals.
- **Suggested design:** Measure read-call count and input tokens against task correctness; control vs treatment.

### Rank 5. Stop-all: interrupt EVERY child sessionID, stop loops, dispatch nothing new, report, re-read tasks.json

- **Current location(s):** `C:\Users\<user>\.config\opencode\AGENTS.md:8, config/AGENTS.md:8, C:\Users\<user>\.config\opencode\skills\harness-rules\SKILL.md:30-32`
- **Classification / disposition:** hard-constraint-policy → `retain`
- **Rationale:** High-impact safety/economic boundary; no deterministic stop-all gate exists; duplicated in three active sources with consistent wording, making it a good candidate for consolidation into one canonical location rather than removal.
- **Suggested design:** Observational compliance audit on stop directives; keep boundary regardless of baseline compliance per issue #747 constraints.

### Rank 6. Headless-only Godot historical rule (LIFTED 2026-12-24) + headless-godot-policy skill

- **Current location(s):** `C:\Users\<user>\.config\opencode\AGENTS.md:11, config/AGENTS.md:6,11,22, C:\Users\<user>\.config\opencode\skills\headless-godot-policy\SKILL.md:3-26,36`
- **Classification / disposition:** hard-constraint-policy → `rewrite`
- **Rationale:** Highest measurable token waste from a single contradicted rule: always-resident historical text plus full skill plus enforcement helper; owner already lifted the constraint, so removal has no safety cost if historical note is dereferenced cleanly.
- **Suggested design:** No behavioural experiment needed; reconcile live/canonical/skill/helper to the owner's 2026-12-24 decision.

### Rank 7. Before EVERY subagent dispatch run tools/dispatch-gate.ps1; HOLD -> dispatch nothing

- **Current location(s):** `C:\Users\<user>\.config\opencode\AGENTS.md:13, modules/factory-agents/agents/orchestrator.md:14, C:\Users\<user>\.config\opencode\skills\harness-rules\SKILL.md:47`
- **Classification / disposition:** deterministic-enforcement → `enforce-deterministically`
- **Rationale:** Gate already exists (tools/dispatch-gate.ps1:884 HOLD, :893 -Enqueue); prompt text repeats the same rule three times. Highest-value candidate for replacing prompt text with observable gate evidence, with caveat that calling the gate remains an agent action.
- **Suggested design:** Measure gate-invocation compliance with and without the prompt line; verify exit-code HOLD behaviour deterministically.

## 7. Machine-readable companion

`01-instructions.json` contains: `sources` (112 entries with full SHA-256, mtime, bytes, lines, tokens), `instructions` (2,017 entries with `id`, `source_file`, `line_start`/`line_end`, normalized `quote`, `scope`, `token_estimate`, `classification`, `disposition`, `defect_flags` with `file:line <-> file:line`, `justification`, `provisional`, `review_level`, `deterministic_path`), `token_overhead`, `findings`, `candidates`, and `evidence_quality`.

Validation performed: `Get-Content docs/investigation/instruction-effectiveness/01-instructions.json -Raw | ConvertFrom-Json` → succeeded (`sources=112 instructions=2017 findings=10 candidates=7 tokens=146334`).
