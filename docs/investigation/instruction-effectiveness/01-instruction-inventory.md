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
| `C:\Users\Blu\.config\opencode\AGENTS.md` | 17 | 857 | 10 | `4fcf7a54cdd8` | 2026-12-24T08:37:19 |
| `config\AGENTS.md` | 26 | 575 | 18 | `0497bbd6c1b6` | 2026-12-25T15:27:53 |
| `modules\factory-config\config\AGENTS.md` | 26 | 575 | 18 | `0497bbd6c1b6` | 2026-12-25T15:27:58 |
| `modules\factory-agents\agents\orchestrator.md` | 27 | 870 | 11 | `e61002a1cb20` | 2026-12-25T15:27:58 |
| `modules\factory-agents\agents\implementer.md` | 43 | 575 | 10 | `597cc0c3402c` | 2026-12-25T15:27:58 |
| `modules\factory-agents\agents\verifier.md` | 76 | 1045 | 13 | `bb65353a66fd` | 2026-12-25T15:27:58 |
| `modules\factory-agents\agents\documenter.md` | 35 | 433 | 11 | `375786c5c17a` | 2026-12-25T15:27:58 |
| `modules\factory-agents\agents\time-routed.md` | 58 | 824 | 11 | `fb1979540a99` | 2026-12-25T15:27:58 |
| `C:\Users\Blu\.config\opencode\agents\documenter.md` | 35 | 435 | 11 | `736c6276ff06` | 2026-12-20T17:51:58 |
| `C:\Users\Blu\.config\opencode\agents\implementer.md` | 37 | 489 | 9 | `7f526870a708` | 2026-12-20T17:51:58 |
| `C:\Users\Blu\.config\opencode\agents\orchestrator.md` | 22 | 627 | 7 | `13a19b6ff4b6` | 2026-12-20T17:51:58 |
| `C:\Users\Blu\.config\opencode\agents\time-routed.md` | 16 | 438 | 6 | `482db233cc6c` | 2026-12-19T18:24:09 |
| `C:\Users\Blu\.config\opencode\agents\verifier.md` | 25 | 472 | 12 | `f588fcaa34ad` | 2026-12-19T18:24:09 |

| classification | count |
|---|---:|
| `baseline-behaviour` | 0 |
| `behavioural-intervention` | 18 |
| `hard-constraint-policy` | 64 |
| `deterministic-enforcement` | 10 |
| `contextual-guidance` | 55 |


## 3. Full source table

Moved to [01a-source-table.md](01a-source-table.md) to stay within the context/docs byte budget. Evidence content (all 112 sources) is preserved there unchanged.

## 4. Top findings

Moved to [01b-top-findings.md](01b-top-findings.md) to stay within the context/docs byte budget. Evidence content (F1-F10) is preserved there unchanged.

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
| headless Godot helper | `C:\Users\Blu\.config\opencode\skills\headless-godot-policy\tools\check-headless-godot.ps1` | Exists and fails closed on windowed Godot command lines — **but enforces the lifted 2026-12-21 rule**; must not be used until reconciled with live `AGENTS.md:11`. |


## 6. Ranked experimental candidates (for Phases 2-4)

Moved to [01c-ranked-candidates.md](01c-ranked-candidates.md) to stay within the context/docs byte budget. Evidence content (Ranks 1-7) is preserved there unchanged.

## 7. Machine-readable companion

`01-instructions.json` contains: `sources` (112 entries with full SHA-256, mtime, bytes, lines, tokens), `instructions` (2,017 entries with `id`, `source_file`, `line_start`/`line_end`, normalized `quote`, `scope`, `token_estimate`, `classification`, `disposition`, `defect_flags` with `file:line <-> file:line`, `justification`, `provisional`, `review_level`, `deterministic_path`), `token_overhead`, `findings`, `candidates`, and `evidence_quality`.

Validation performed: `Get-Content docs/investigation/instruction-effectiveness/01-instructions.json -Raw | ConvertFrom-Json` → succeeded (`sources=112 instructions=2017 findings=10 candidates=7 tokens=146334`).
