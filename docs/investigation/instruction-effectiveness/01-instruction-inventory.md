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

Hash = SHA-256 (first 12 hex chars shown; full hash in `01-instructions.json`). Repo-file mtimes reflect the isolated worktree checkout at `2026-12-25T15:27`, not upstream edit times; live-config mtimes are the actual deployed snapshot mtimes. All 112 files were atomized; `instr` = number of extracted atomic directives.

| id | path | scope | lines | tokens | instr | sha256:12 | mtime |
|---|---|---|---:|---:|---:|---|---|
| `S001` | `C:\Users\<user>\.config\opencode\AGENTS.md` | `global-live` | 17 | 857 | 10 | `4fcf7a54cdd8` | 2026-12-24T08:37:19 |
| `S002` | `config\AGENTS.md` | `global-canonical` | 26 | 575 | 18 | `0497bbd6c1b6` | 2026-12-25T15:27:53 |
| `S003` | `modules\factory-config\config\AGENTS.md` | `global-canonical` | 26 | 575 | 18 | `0497bbd6c1b6` | 2026-12-25T15:27:58 |
| `S004` | `modules\factory-agents\agents\orchestrator.md` | `role-canonical:orchestrator` | 27 | 870 | 11 | `e61002a1cb20` | 2026-12-25T15:27:58 |
| `S005` | `modules\factory-agents\agents\implementer.md` | `role-canonical:implementer` | 43 | 575 | 10 | `597cc0c3402c` | 2026-12-25T15:27:58 |
| `S006` | `modules\factory-agents\agents\verifier.md` | `role-canonical:verifier` | 76 | 1045 | 13 | `bb65353a66fd` | 2026-12-25T15:27:58 |
| `S007` | `modules\factory-agents\agents\documenter.md` | `role-canonical:documenter` | 35 | 433 | 11 | `375786c5c17a` | 2026-12-25T15:27:58 |
| `S008` | `modules\factory-agents\agents\time-routed.md` | `role-canonical:time-routed` | 58 | 824 | 11 | `fb1979540a99` | 2026-12-25T15:27:58 |
| `S009` | `C:\Users\<user>\.config\opencode\agents\documenter.md` | `role-live:documenter` | 35 | 435 | 11 | `736c6276ff06` | 2026-12-20T17:51:58 |
| `S010` | `C:\Users\<user>\.config\opencode\agents\implementer.md` | `role-live:implementer` | 37 | 489 | 9 | `7f526870a708` | 2026-12-20T17:51:58 |
| `S011` | `C:\Users\<user>\.config\opencode\agents\orchestrator.md` | `role-live:orchestrator` | 22 | 627 | 7 | `13a19b6ff4b6` | 2026-12-20T17:51:58 |
| `S012` | `C:\Users\<user>\.config\opencode\agents\time-routed.md` | `role-live:time-routed` | 16 | 438 | 6 | `482db233cc6c` | 2026-12-19T18:24:09 |
| `S013` | `C:\Users\<user>\.config\opencode\agents\verifier.md` | `role-live:verifier` | 25 | 472 | 12 | `f588fcaa34ad` | 2026-12-19T18:24:09 |
| `S014` | `config\opencode.json.template` | `config-template` | 64 | 765 | 0 | `bd4c185b571d` | 2026-12-25T15:27:53 |
| `S015` | `C:\Users\<user>\.config\opencode\skills\basalt-release-update\SKILL.md` | `skill-live:basalt-release-update` | 108 | 1419 | 19 | `175ce77c9cd7` | 2026-12-24T05:45:58 |
| `S016` | `C:\Users\<user>\.config\opencode\skills\build-onto-steam-deck\SKILL.md` | `skill-live:build-onto-steam-deck` | 62 | 1250 | 15 | `c3aeab3dba05` | 2026-12-23T20:41:57 |
| `S017` | `C:\Users\<user>\.config\opencode\skills\codebase-investigation\SKILL.md` | `skill-live:codebase-investigation` | 30 | 436 | 12 | `1fcf113a2b2c` | 2026-12-21T16:04:44 |
| `S018` | `C:\Users\<user>\.config\opencode\skills\documentation-maintenance\SKILL.md` | `skill-live:documentation-maintenance` | 28 | 456 | 12 | `ea18e6ad61d9` | 2026-12-21T16:04:00 |
| `S019` | `C:\Users\<user>\.config\opencode\skills\environment-reference\SKILL.md` | `skill-live:environment-reference` | 24 | 591 | 3 | `7d43da7d8870` | 2026-12-21T16:17:00 |
| `S020` | `C:\Users\<user>\.config\opencode\skills\game-dev-dictionary\SKILL.md` | `skill-live:game-dev-dictionary` | 27 | 290 | 3 | `f71a542585ad` | 2026-12-21T16:02:47 |
| `S021` | `C:\Users\<user>\.config\opencode\skills\git-workflow\SKILL.md` | `skill-live:git-workflow` | 26 | 423 | 11 | `ba86c4f5051b` | 2026-12-21T16:05:48 |
| `S022` | `C:\Users\<user>\.config\opencode\skills\harness-rules\SKILL.md` | `skill-live:harness-rules` | 58 | 1637 | 25 | `0e09dafedc98` | 2026-12-25T03:35:14 |
| `S023` | `C:\Users\<user>\.config\opencode\skills\headless-godot-policy\SKILL.md` | `skill-live:headless-godot-policy` | 46 | 581 | 6 | `37fcaaa56f06` | 2026-12-24T06:27:31 |
| `S024` | `C:\Users\<user>\.config\opencode\skills\human-auth\SKILL.md` | `skill-live:human-auth` | 44 | 489 | 17 | `3f3a3f95ec45` | 2026-12-21T16:02:47 |
| `S025` | `C:\Users\<user>\.config\opencode\skills\implementation-workflow\SKILL.md` | `skill-live:implementation-workflow` | 29 | 438 | 13 | `14f69a806860` | 2026-12-21T16:06:17 |
| `S026` | `C:\Users\<user>\.config\opencode\skills\inference-optimisation\SKILL.md` | `skill-live:inference-optimisation` | 79 | 1521 | 33 | `b8ccb7b5bc4c` | 2026-12-21T15:53:53 |
| `S027` | `C:\Users\<user>\.config\opencode\skills\livestream-setup\SKILL.md` | `skill-live:livestream-setup` | 32 | 378 | 13 | `0d476e1c46e2` | 2026-12-21T15:55:18 |
| `S028` | `C:\Users\<user>\.config\opencode\skills\local-remote-toggle\SKILL.md` | `skill-live:local-remote-toggle` | 40 | 557 | 3 | `94636814d69a` | 2026-12-21T16:16:41 |
| `S029` | `C:\Users\<user>\.config\opencode\skills\model-archive\SKILL.md` | `skill-live:model-archive` | 47 | 1035 | 15 | `583ca65be85c` | 2026-12-21T16:12:02 |
| `S030` | `C:\Users\<user>\.config\opencode\skills\systematic-debugging\SKILL.md` | `skill-live:systematic-debugging` | 33 | 571 | 14 | `07b0306162b3` | 2026-12-21T16:01:26 |
| `S031` | `C:\Users\<user>\.config\opencode\skills\task-decomposition\SKILL.md` | `skill-live:task-decomposition` | 38 | 571 | 13 | `c9257e997481` | 2026-12-21T16:01:26 |
| `S032` | `C:\Users\<user>\.config\opencode\skills\thanos-snap\SKILL.md` | `skill-live:thanos-snap` | 54 | 788 | 20 | `a4b1d8bd5b15` | 2026-12-21T17:36:27 |
| `S033` | `C:\Users\<user>\.config\opencode\skills\upstream-pr-identity\SKILL.md` | `skill-live:upstream-pr-identity` | 38 | 539 | 13 | `0c26cf57b4ce` | 2026-12-21T16:08:36 |
| `S034` | `C:\Users\<user>\.config\opencode\skills\verify-work\SKILL.md` | `skill-live:verify-work` | 34 | 541 | 11 | `a8d2506afa70` | 2026-12-21T16:01:26 |
| `S035` | `C:\Users\<user>\.config\opencode\skills\working-copy-cleanup\SKILL.md` | `skill-live:working-copy-cleanup` | 70 | 969 | 18 | `9cd8cb59de82` | 2026-12-21T15:53:53 |
| `S036` | `C:\Users\<user>\.config\opencode\skills\xqc-swarm\SKILL.md` | `skill-live:xqc-swarm` | 19 | 554 | 7 | `97b6c724329f` | 2026-12-21T16:02:48 |
| `S037` | `skills\game-design\SKILL.md` | `skill-canonical:game-design` | 130 | 4449 | 44 | `ab0271b59a34` | 2026-12-25T15:28:02 |
| `S038` | `skills\godot\SKILL.md` | `skill-canonical:godot` | 122 | 2377 | 32 | `12b03baa5e2d` | 2026-12-25T15:28:03 |
| `S039` | `skills\harness-rules\SKILL.md` | `skill-canonical:harness-rules` | 133 | 4504 | 37 | `1271d028f13b` | 2026-12-25T15:28:03 |
| `S040` | `skills\local-remote-toggle\SKILL.md` | `skill-canonical:local-remote-toggle` | 133 | 1411 | 15 | `e465066c8d24` | 2026-12-25T15:28:03 |
| `S041` | `skills\xqc-swarm\SKILL.md` | `skill-canonical:xqc-swarm` | 30 | 836 | 10 | `77a50f608fbc` | 2026-12-25T15:28:03 |
| `S042` | `skills\game-project-deployment.md` | `skill-canonical` | 92 | 1224 | 10 | `986ad00f3b20` | 2026-12-25T15:28:03 |
| `S043` | `docs\workflow\agent-definition-sync.md` | `workflow-policy` | 137 | 1789 | 20 | `23d04c044767` | 2026-12-25T15:27:55 |
| `S044` | `docs\workflow\agent-orchestration-policy.md` | `workflow-policy` | 106 | 2831 | 44 | `93854770a36f` | 2026-12-25T15:27:55 |
| `S045` | `docs\workflow\agent-session-gc.md` | `workflow-policy` | 156 | 1699 | 17 | `212a578fd6b7` | 2026-12-25T15:27:55 |
| `S046` | `docs\workflow\async-orchestration.md` | `workflow-policy` | 125 | 1603 | 35 | `ae55c5714a51` | 2026-12-25T15:27:55 |
| `S047` | `docs\workflow\autonomous-merge-policy.md` | `workflow-policy` | 197 | 3130 | 36 | `8a2f35ced110` | 2026-12-25T15:27:55 |
| `S048` | `docs\workflow\bounded-delegation.md` | `workflow-policy` | 132 | 1660 | 17 | `adfa363a9f41` | 2026-12-25T15:27:56 |
| `S049` | `docs\workflow\brownfield-discovery.md` | `workflow-policy` | 62 | 701 | 23 | `03e9f8387ea3` | 2026-12-25T15:27:56 |
| `S050` | `docs\workflow\compaction-cost-routing.md` | `workflow-policy` | 56 | 1588 | 21 | `10bad9d0c1f5` | 2026-12-25T15:27:56 |
| `S051` | `docs\workflow\container-isolation.md` | `workflow-policy` | 221 | 2805 | 42 | `25ea2e46a8d2` | 2026-12-25T15:27:56 |
| `S052` | `docs\workflow\context-budget.md` | `workflow-policy` | 80 | 857 | 3 | `63504e03b653` | 2026-12-25T15:27:56 |
| `S053` | `docs\workflow\cost-practices.md` | `workflow-policy` | 142 | 3348 | 69 | `c14a42b0f54b` | 2026-12-25T15:27:56 |
| `S054` | `docs\workflow\credential-safe-diagnostics.md` | `workflow-policy` | 39 | 429 | 12 | `58dc919ad356` | 2026-12-25T15:27:56 |
| `S055` | `docs\workflow\cron-registry.md` | `workflow-policy` | 63 | 1122 | 6 | `1283e0f4744b` | 2026-12-25T15:27:56 |
| `S056` | `docs\workflow\decision-model-gating.md` | `workflow-policy` | 158 | 1876 | 18 | `d9f83fe9fa8c` | 2026-12-25T15:27:56 |
| `S057` | `docs\workflow\deterministic-context-reduction.md` | `workflow-policy` | 92 | 1025 | 9 | `5e730913406a` | 2026-12-25T15:27:56 |
| `S058` | `docs\workflow\deterministic-testing-profiles.md` | `workflow-policy` | 108 | 1670 | 27 | `8a0b60132fa3` | 2026-12-25T15:27:56 |
| `S059` | `docs\workflow\dispatch-gate-sustained-hold.md` | `workflow-policy` | 86 | 1123 | 15 | `6639574c5ab6` | 2026-12-25T15:27:56 |
| `S060` | `docs\workflow\docs-drift-check.md` | `workflow-policy` | 100 | 1354 | 17 | `026fc1d19410` | 2026-12-25T15:27:56 |
| `S061` | `docs\workflow\factory-module-lifecycle.md` | `workflow-policy` | 115 | 1426 | 28 | `d65e88061628` | 2026-12-25T15:27:56 |
| `S062` | `docs\workflow\factory-modules.md` | `workflow-policy` | 88 | 892 | 16 | `c8135f3dc656` | 2026-12-25T15:27:56 |
| `S063` | `docs\workflow\factory-project-install.md` | `workflow-policy` | 133 | 1459 | 20 | `a0ea2a9493f0` | 2026-12-25T15:27:56 |
| `S064` | `docs\workflow\free-model-availability-probe.md` | `workflow-policy` | 180 | 2407 | 27 | `653197b93b79` | 2026-12-25T15:27:56 |
| `S065` | `docs\workflow\git-hygiene.md` | `workflow-policy` | 82 | 895 | 17 | `4f672f57d8e0` | 2026-12-25T15:27:56 |
| `S066` | `docs\workflow\github-identity.md` | `workflow-policy` | 124 | 1788 | 20 | `72ae34bafc78` | 2026-12-25T15:27:56 |
| `S067` | `docs\workflow\github-source-of-truth.md` | `workflow-policy` | 72 | 987 | 36 | `2b592b3a8cde` | 2026-12-25T15:27:56 |
| `S068` | `docs\workflow\global-pause-play.md` | `workflow-policy` | 48 | 646 | 17 | `666f460641b5` | 2026-12-25T15:27:56 |
| `S069` | `docs\workflow\harness-metrics.md` | `workflow-policy` | 50 | 611 | 6 | `53f2627945de` | 2026-12-25T15:27:56 |
| `S070` | `docs\workflow\harness-owner-lease.md` | `workflow-policy` | 32 | 588 | 15 | `2e9d8ad02098` | 2026-12-25T15:27:57 |
| `S071` | `docs\workflow\harness-token-hygiene.md` | `workflow-policy` | 52 | 1299 | 6 | `f9afb48c4dad` | 2026-12-25T15:27:57 |
| `S072` | `docs\workflow\human-auth.md` | `workflow-policy` | 38 | 429 | 10 | `e47bb15d1d98` | 2026-12-25T15:27:57 |
| `S073` | `docs\workflow\idle-batch-reencode.md` | `workflow-policy` | 126 | 1417 | 18 | `d088278ba673` | 2026-12-25T15:27:57 |
| `S074` | `docs\workflow\idle-work-scheduling.md` | `workflow-policy` | 111 | 1188 | 50 | `a2a05c94183d` | 2026-12-25T15:27:57 |
| `S075` | `docs\workflow\intra-task-parallelism.md` | `workflow-policy` | 142 | 1551 | 5 | `2c8a8955f9a6` | 2026-12-25T15:27:57 |
| `S076` | `docs\workflow\llama-swap-integration.md` | `workflow-policy` | 101 | 1186 | 13 | `c2640a3eb7ad` | 2026-12-25T15:27:57 |
| `S077` | `docs\workflow\merge-gate-audit-20261214.md` | `workflow-policy` | 47 | 1075 | 7 | `d0c6e52416dc` | 2026-12-25T15:27:57 |
| `S078` | `docs\workflow\model-fallback-adapter.md` | `workflow-policy` | 96 | 1017 | 17 | `f26706cb2e4d` | 2026-12-25T15:27:57 |
| `S079` | `docs\workflow\orchestrator-fallback.md` | `workflow-policy` | 99 | 1091 | 29 | `7dbd95b8e50f` | 2026-12-25T15:27:57 |
| `S080` | `docs\workflow\owner-decisions.md` | `workflow-policy` | 102 | 1195 | 18 | `8b281a220ebe` | 2026-12-25T15:27:57 |
| `S081` | `docs\workflow\project-issue-intake.md` | `workflow-policy` | 151 | 1769 | 20 | `ea61dd672b83` | 2026-12-25T15:27:57 |
| `S082` | `docs\workflow\project-onboarding.md` | `workflow-policy` | 220 | 3221 | 41 | `adcaa78d3f1c` | 2026-12-25T15:27:57 |
| `S083` | `docs\workflow\qwen35-worker-serving.md` | `workflow-policy` | 137 | 1872 | 35 | `2630d99b493e` | 2026-12-25T15:27:57 |
| `S084` | `docs\workflow\required-reading.md` | `workflow-policy` | 71 | 718 | 16 | `127a8213e51c` | 2026-12-25T15:27:57 |
| `S085` | `docs\workflow\scope-config-precedence.md` | `workflow-policy` | 86 | 1027 | 1 | `14726dbc7f40` | 2026-12-25T15:27:57 |
| `S086` | `docs\workflow\shadow-merge-queue.md` | `workflow-policy` | 139 | 1616 | 22 | `8b29a47adf41` | 2026-12-25T15:27:57 |
| `S087` | `docs\workflow\structured-context.md` | `workflow-policy` | 67 | 577 | 12 | `a44cad5fb32d` | 2026-12-25T15:27:57 |
| `S088` | `docs\workflow\usage-audit-template.md` | `workflow-policy` | 32 | 616 | 13 | `4a8c2a36c9a4` | 2026-12-25T15:27:57 |
| `S089` | `docs\workflow\vision-attachments.md` | `workflow-policy` | 106 | 1194 | 21 | `5b00e33e2ba2` | 2026-12-25T15:27:57 |
| `S090` | `docs\workflow\windows-defender-guidance.md` | `workflow-policy` | 172 | 1871 | 14 | `dff3e8d1c603` | 2026-12-25T15:27:57 |
| `S091` | `docs\workflow\worker-model-allocation.md` | `workflow-policy` | 306 | 5953 | 40 | `d3ef869e5057` | 2026-12-25T15:27:57 |
| `S092` | `docs\workflow\z-delegation.md` | `workflow-policy` | 92 | 1004 | 14 | `6973cba82586` | 2026-12-25T15:27:57 |
| `S093` | `docs\workflow\z-escalation.md` | `workflow-policy` | 97 | 1403 | 37 | `58f9d2522a4b` | 2026-12-25T15:27:57 |
| `S094` | `orchestration\harness\README.md` | `harness-readme` | 42 | 796 | 13 | `b81bbac272cc` | 2026-12-25T15:28:02 |
| `S095` | `modules\factory-core\engine\templates\CHANGELOG.md` | `harness-template` | 8 | 43 | 1 | `73a84559d767` | 2026-12-25T15:27:58 |
| `S096` | `modules\factory-core\engine\templates\codebase-map.md` | `harness-template` | 45 | 183 | 14 | `343b69e627cc` | 2026-12-25T15:27:58 |
| `S097` | `modules\factory-core\engine\templates\context.md` | `harness-template` | 37 | 394 | 0 | `deddcff33c23` | 2026-12-25T15:27:58 |
| `S098` | `modules\factory-core\engine\templates\decision-question.md` | `harness-template` | 57 | 518 | 8 | `dd7555aef927` | 2026-12-25T15:27:58 |
| `S099` | `modules\factory-core\engine\templates\DECISIONS.md` | `harness-template` | 11 | 85 | 4 | `435cc814c255` | 2026-12-25T15:27:58 |
| `S100` | `modules\factory-core\engine\templates\PROJECT.md` | `harness-template` | 16 | 99 | 3 | `7449e526ac3c` | 2026-12-25T15:27:58 |
| `S101` | `modules\factory-core\engine\templates\task-brief.md` | `harness-template` | 84 | 1292 | 25 | `80f77efa0138` | 2026-12-25T15:27:58 |
| `S102` | `modules\factory-core\engine\templates\TEST_RESULTS.md` | `harness-template` | 11 | 97 | 4 | `f1dd96a379a9` | 2026-12-25T15:27:58 |
| `S103` | `ARCHITECTURE.md` | `project-level` | 276 | 4378 | 27 | `2e3a869c81be` | 2026-12-25T15:27:53 |
| `S104` | `DEPENDENCIES.md` | `project-level` | 98 | 1832 | 5 | `48fdafd23450` | 2026-12-25T15:27:53 |
| `S105` | `C:\Users\<user>\.config\opencode\orchestration\harness\README.md` | `live-harness-protocol` | 957 | 15501 | 147 | `f07a4bd714c1` | 2026-12-23T20:59:18 |
| `S106` | `C:\Users\<user>\.config\opencode\orchestration\docs\workflow\defender-operations.md` | `live-workflow-policy` | 43 | 587 | 10 | `eeabf31a4cb0` | 2026-12-22T22:50:42 |
| `S107` | `C:\Users\<user>\.config\opencode\orchestration\vendor\opencode-worktrees\skills\worktree-isolation\SKILL.md` | `live-plugin-skill` | 46 | 597 | 9 | `539526c27035` | 2026-12-21T16:03:12 |
| `S108` | `C:\Users\<user>\.config\opencode\orchestration\harness\SKILLS.md` | `live-harness-catalog` | 131 | 1709 | 26 | `63f950264f75` | 2026-12-18T03:45:35 |
| `S109` | `C:\Users\<user>\.config\opencode\orchestration\harness\templates\task-brief.md` | `live-harness-template` | 76 | 1143 | 23 | `1da619be2634` | 2026-12-18T04:25:14 |
| `S110` | `C:\Users\<user>\.config\opencode\orchestration\harness\templates\decision-question.md` | `live-harness-template` | 55 | 483 | 8 | `f0a9041beb6a` | 2026-12-17T08:31:02 |
| `S111` | `C:\Users\<user>\.config\opencode\orchestration\harness\templates\PROJECT.md` | `live-harness-template` | 16 | 99 | 3 | `31e12c2df386` | 2026-12-13T09:46:19 |
| `S112` | `C:\Users\<user>\.config\opencode\orchestration\harness\templates\DECISIONS.md` | `live-harness-template` | 11 | 85 | 4 | `7f0f5f2bf5dc` | 2026-12-13T09:46:19 |

**Live-vs-shipped hash/mtime divergence (key pairs):**

| canonical | canonical sha:12 / mtime | live | live sha:12 / mtime |
|---|---|---|---|
| `config\AGENTS.md` | `0497bbd6c1b6` / 2026-12-25T15:27:53 | `C:\Users\<user>\.config\opencode\AGENTS.md` | `4fcf7a54cdd8` / 2026-12-24T08:37:19 |
| `modules\factory-agents\agents\implementer.md` | `597cc0c3402c` / 2026-12-25T15:27:58 | `C:\Users\<user>\.config\opencode\agents\implementer.md` | `7f526870a708` / 2026-12-20T17:51:58 |
| `modules\factory-agents\agents\orchestrator.md` | `e61002a1cb20` / 2026-12-25T15:27:58 | `C:\Users\<user>\.config\opencode\agents\orchestrator.md` | `13a19b6ff4b6` / 2026-12-20T17:51:58 |
| `modules\factory-agents\agents\verifier.md` | `bb65353a66fd` / 2026-12-25T15:27:58 | `C:\Users\<user>\.config\opencode\agents\verifier.md` | `f588fcaa34ad` / 2026-12-19T18:24:09 |
| `modules\factory-agents\agents\documenter.md` | `375786c5c17a` / 2026-12-25T15:27:58 | `C:\Users\<user>\.config\opencode\agents\documenter.md` | `736c6276ff06` / 2026-12-20T17:51:58 |
| `modules\factory-agents\agents\time-routed.md` | `fb1979540a99` / 2026-12-25T15:27:58 | `C:\Users\<user>\.config\opencode\agents\time-routed.md` | `482db233cc6c` / 2026-12-19T18:24:09 |
| `skills\harness-rules\SKILL.md` | `1271d028f13b` / 2026-12-25T15:28:03 | `C:\Users\<user>\.config\opencode\skills\harness-rules\SKILL.md` | `0e09dafedc98` / 2026-12-25T03:35:14 |
| `orchestration\harness\README.md` | `b81bbac272cc` / 2026-12-25T15:28:02 | `C:\Users\<user>\.config\opencode\orchestration\harness\README.md` | `f07a4bd714c1` / 2026-12-23T20:59:18 |
| `modules\factory-core\engine\templates\task-brief.md` | `80f77efa0138` / 2026-12-25T15:27:58 | `C:\Users\<user>\.config\opencode\orchestration\harness\templates\task-brief.md` | `1da619be2634` / 2026-12-18T04:25:14 |

Exact duplicate check: `config/AGENTS.md` and `modules/factory-config/config/AGENTS.md` are byte-identical (same SHA-256; canonical packaged twice).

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
