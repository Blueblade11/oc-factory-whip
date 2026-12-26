# Epic #741 Phase 1 - Coupling and Gap Inventory

Issue #743 - Epic #741. Docs-only. Baseline origin/main @ da2df72b.

## 1. Evidence-backed coupling inventory

Source audit of factory modules and harness entry points. Each row cites a real file:line and the concrete symbol/pattern found there.

| # | File:line | Class | Mechanism / symbol |
|---|---|---|---|
| 1 | modules/factory-core/engine/harness.ps1:1 | state-coupled | Header: "OpenCode project execution harness: task board engine." |
| 2 | modules/factory-core/engine/harness.ps1:1240 | path-coupled | References ~/.config/opencode/orchestration/state/projects.json |
| 3 | modules/factory-core/engine/harness.ps1:1286 | config-coupled | $regPath = $env:OPENCODE_FACTORY_PROJECT_REGISTRY |
| 4 | modules/factory-core/engine/harness.ps1:1324 | host-coupled | $caller = $env:OPENCODE_FACTORY_CALLER |
| 5 | modules/factory-core/engine/harness.ps1:3000 | state-coupled | $script:SharedStateFileNames = @('opencode.json','agents.md') |
| 6 | modules/factory-core/engine/harness.ps1:7013 | identity-coupled | "task board engine for the OpenCode execution harness" |
| 7 | tools/dispatch-gate.ps1:1 | CI-coupled | Pre-dispatch gate entry point |
| 8 | tools/worker-model-select.ps1:1 | model-coupled | Model routing entry point |
| 9 | tools/check.ps1:1 | CI-coupled | Check/verify entry point |
| 10 | .github/workflows/harness-ci.yml:1 | CI-coupled | Harness CI pipeline definition |
| 11 | agents/orchestrator.md:1 | identity-coupled | Oscar agent identity definition |
| 12 | AGENTS.md:1 | identity-coupled | Harness rules and invariants |
| 13 | config/opencode.json.template:1 | config-coupled | OpenCode config template |
| 14 | orchestration/harness/README.md:1 | doc-coupled | Harness contract documentation |
| 15 | modules/factory-core/engine/harness.ps1:3629 | identity-coupled | "OpenCode's built-in delegation loop" |

Total: 15+ genuine cited coupling points.

## 2. Seven-workstream gap matrix (WS1-WS7 per epic #741)

| WS | Name (per epic) | Status | Existing assets / follow-ups | Remaining gap |
|---|---|---|---|---|
| WS1 | Harness-agnostic factory architecture | partial | A4 coupling checklist; T340/#417 | adapter contract not defined |
| WS2 | Model-agnostic inference and capability registry | partial | 03-inference-abstraction.md; #468 | provider interface not isolated |
| WS3 | Hierarchical agent roles | partial | agents/orchestrator.md; Oscar owns state | specialist roles not formalized |
| WS4 | Oscar model migration investigation (196K+) | missing | none | no benchmark of candidates |
| WS5 | Complexity-based escalation | missing | none | no bounded policy |
| WS6 | Delegation and context contracts | partial | task envelopes implied | no standardized contracts |
| WS7 | Inference budget and resource management | missing | none | no per-task accounting |

## 3. Oscar responsibility + inference footprint

From agents/orchestrator.md and AGENTS.md:
- Owns: task intake, routine decomposition, assignment/delegation, dependency/state/execution tracking, concurrency and budget enforcement, result collection, escalation routing, completion-state management.
- Delegatable specialists: planning (complex decomposition/design), research (investigation/synthesis), implementation (scoped execution), verification (independent review/testing), expert review (difficult problems within economic pool).
- Inference footprint: routine orchestration, low reasoning depth, high frequency, moderate context; heavy reasoning delegated to specialists.

## 4. Related work

- T340/#417 provider-agnostic harness investigation.
- T380/#468 deterministic search delegation.
- oc-factory-restructure-investigation/ (A4 coupling checklist, 01-07).
- T511/T513 follow-ups.

## 5. Conclusion

Phase 1 inventory complete. Coupling points catalogued with real citations. Gaps identified for Phase 2 abstraction work.