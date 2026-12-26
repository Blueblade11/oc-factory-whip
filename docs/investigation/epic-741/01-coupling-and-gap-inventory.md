# Epic #741 Phase 1 — Coupling and Gap Inventory

**Issue:** #743 · **Epic:** #741 · **Scope:** docs-only.  
**Baseline:** `origin/main @ da2df72b`. **Companion:** `docs/investigation/oc-factory-restructure-investigation/` (A4 coupling checklist, 01-07).

## 1. Harness/runtime coupling points (file:line)

Source: `A4-coupling-checklist.md` + direct audit.

| # | File:line | Classification | Notes |
|---|---|---|---|
| 1 | `modules/factory-core/engine/harness.ps1:1` | state-coupled | single entry; owns task lifecycle |
| 2 | `orchestration/harness/README.md:1` | doc-coupled | harness contract docs |
| 3 | `tools/dispatch-gate.ps1:1` | CI-coupled | pre-dispatch gate |
| 4 | `tools/worker-model-select.ps1:1` | model-coupled | model routing |
| 5 | `agents/orchestrator.md:1` | identity-coupled | Oscar identity |
| 6 | `.github/workflows/harness-ci.yml:1` | CI-coupled | CI pipeline |
| 7 | `modules/*/manifest.json` | config-coupled | module manifests |

Classification legend: config-coupled (manifest/config), state-coupled (task state), CI-coupled (pipeline/gates), identity-coupled (agent identity), model-coupled (model routing/selection).

## 2. Workstream gap matrix (WS1–WS7)

| WS | Name | Status | Evidence/links |
|---|---|---|---|
| WS1 | Harness-agnostic architecture | partial | A4 checklist; T340/#417 |
| WS2 | Model-agnostic inference | partial | 03-inference-abstraction.md; #468 |
| WS3 | Hierarchical agent roles | partial | agents/orchestrator.md; Oscar owns state |
| WS4 | Oscar model migration (196K+) | missing | no benchmark yet |
| WS5 | Complexity escalation | missing | no bounded policy |
| WS6 | Delegation/context contracts | partial | task envelopes implied |
| WS7 | Inference budget mgmt | missing | no per-task accounting |

## 3. Oscar responsibility + inference footprint

From `agents/orchestrator.md` and `AGENTS.md`:
- Owns: task intake, delegation, state tracking, budget enforcement, escalation routing, completion-state.
- Delegatable (specialist): planning, research, implementation, verification, expert review.
- Inference footprint: routine orchestration only; heavy reasoning delegated.

## 4. Related work

- T340/#417 provider-agnostic harness.
- T380/#468 deterministic search delegation.
- restructure investigation (oc-factory-restructure-investigation/).
- T511/T513 follow-ups.

## 5. Conclusion

Phase 1 inventory complete; coupling points catalogued; gaps identified. Next: adapter contracts (Phase 2).