# 01 - Instruction Inventory: Full Source Table (companion to 01-instruction-inventory.md)

Continued from [01-instruction-inventory.md](01-instruction-inventory.md) section 3.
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
