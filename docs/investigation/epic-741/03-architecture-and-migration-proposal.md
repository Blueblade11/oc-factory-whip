# Epic #741 Phase 1 - Architecture and Migration Proposal

Issue #746 / board task T561, closing Phase 1 of epic #741. Depends on and synthesizes:

- T558 (#743): [01-coupling-and-gap-inventory.md](01-coupling-and-gap-inventory.md) - 15+ cited coupling points, WS1-WS7 gap matrix.
- T559 (#744): [02-contracts-and-boundaries.md](02-contracts-and-boundaries.md) + [schemas/](schemas/) - harness adapter, inference interface, role, envelope and result contracts.
- T560 (#745): [../../reports/2026-12-25-oscar-196k-benchmark.md](../../reports/2026-12-25-oscar-196k-benchmark.md) - 196K usable-context gate; only qwen4-local passes; quality dimensions unmeasured (probe not run).

Reconciled with the restructure investigation ([06-migration-plan.md](../oc-factory-restructure-investigation/06-migration-plan.md), [07-findings-index.md](../oc-factory-restructure-investigation/07-findings-index.md)) and its open follow-ups T347/T349/T352/T357/T358/T359/T360, T380 (section 6).

Scope: docs-only. Zero code or live-config changes. Declared independent verification stages: [1, 6]. Baseline: origin/main @ 8e65d5c. Non-goals from #741 apply throughout: no single-harness/provider/model dependency, no premium/high-cost models (including DeepSeek V4 Pro), no unrestricted recursive delegation, no big-bang rewrite, no sacrificing validation for cost.

## 1. Target architecture

The module split from the restructure migration is already implemented (`modules/factory-core`, `factory-config`, `factory-agents`, `factory-adapters`, `factory-tools`, `factory-commands`, `factory-skills`, `factory-themes`). The proposal assigns each T559 contract to a module and states what must not change; interface details are normative in [02-contracts-and-boundaries.md](02-contracts-and-boundaries.md) sections 2-6 and are not restated here.

| Layer (module) | Owns (from T559) | Must NOT contain | Contract |
|---|---|---|---|
| `factory-core` | Task state machine, dependency graph, scheduling, budgets, escalation policy, validation, envelope issuance, result reconciliation, usage accounting, predicate matching (fail-closed) | Provider/model/endpoint identity, harness invocation syntax, transport, secrets | Harness adapter calls it owns; role/envelope/result contracts; deterministic control boundary (T559 s.6) |
| `factory-config` | Profiles, capability registry, role-model pool bindings, adapter selection via `profile.harness.adapter` | Inline credentials, premium-tier entries | [profile.schema.json](../oc-factory-restructure-investigation/profile.schema.json), [capability-declaration.schema.json](schemas/capability-declaration.schema.json) |
| `factory-adapters` | Harness adapter implementations (`harness-adapter/1`), inference transport, session/process lifecycle, event normalization, tool execution under declared permissions | Task state, `.harness/` writes, budget/escalation policy, backend restart/kill/unload | [harness-adapter.schema.json](schemas/harness-adapter.schema.json) |
| `factory-agents` | Role text for `coordinator` (Oscar), `planning`, `research`, `implementation`, `verification`, `expert_review` | `model:` frontmatter, provider prose, state authority | [role-contract.schema.json](schemas/role-contract.schema.json); authority flags enforced by `factory-core` |

Data flow (one dispatch round-trip): coordinator builds a `task-envelope/1` -> adapter `dispatch` -> adapter `streamEvents` normalizes progress -> specialist returns `task-result/1` -> `factory-core` reconciles status/validation evidence/usage -> budget and escalation gates consult `recordUsage`. Neither specialist nor adapter transitions state; completion requires all `declaredVerifyStages` passing plus explicit coordinator `complete` (T559 s.6).

Inference: `factory-core` never names a provider or model. It evaluates `CapabilityPredicate` against declarations in the registry (economic tier restricted to `local|free|economic`) and binds a profile-declared `<providerKey>/<modelId>`. Substitution is a profile/registry edit only (T559 s.3.1 shows local-to-hosted coordinator and planning-role rotation without core changes).

Determinism invariants carried forward unchanged from the live engine: fixed transition graph, journal append, idempotent verbs, `attempts`/`maxAttempts`, dispatch-gate authorization, worktree isolation, verifier independence (no self-verify), safe-boundary scan, and "budget enforcement never restarts, kills or unloads the primary inference backend".

## 2. Workstream-to-phase mapping (WS1-WS7)

| WS | Name | Status after Phase 1 | Phase | Remaining gap to close |
|---|---|---|---|---|
| WS1 | Harness-agnostic factory architecture | partial: contract + 2 mappings designed (T559 s.2, s.2.1); coupling catalogued (T558 #1-#10) | P2 (interfaces), P5 (2nd harness demo) | No adapter module implements `harness-adapter/1` yet; no non-OpenCode harness demo |
| WS2 | Model-agnostic inference + capability registry | partial: interface + capability schema designed (T559 s.3) | P2 (registry), P4 (accounting) | Registry not populated with measured declarations; provider config still coupled in live template |
| WS3 | Hierarchical agent roles | partial: role contracts designed (T559 s.4) | P3 | Oscar still universal reasoning agent; role authority not enforced in code |
| WS4 | Oscar model migration (196K+) | partial: gate methodology + probe done (T560); only qwen4-local passes | P4 (benchmark completion before any migration) | Quality/reliability/resource dimensions unmeasured; no second >=196K candidate in pool |
| WS5 | Complexity-based escalation | missing -> designed: bounded policy sketch, deterministic triggers only, maxDepth=2 (T559 s.6) | P3 | No implementation; `z-escalation.md` is the doc-level precedent |
| WS6 | Delegation/context contracts | partial: envelope/result schemas exist (T559 s.5) | P3 | Schemas not wired into dispatch path |
| WS7 | Inference budget + resource management | missing -> designed: `recordUsage`, per-task/role ceilings (T559 s.3, s.6) | P4 | No token/cost attribution exists today |

## 3. Phased migration plan (epic #741 phases 2-5)

Dependency order follows T559 s.7: adapter interface + profile/capability registry first (WS1/WS2), then role/envelope/result wiring (WS3/WS6), then escalation and budgets (WS5/WS7), with WS4 measurements feeding declarations without core changes. Each phase keeps the previous behavior byte-compatible until the next is verified - the same non-breaking discipline as the restructure plan ([06-migration-plan.md](../oc-factory-restructure-investigation/06-migration-plan.md)).

### Phase 2 - Abstraction (WS1, WS2)

- Tasks: define `harness-adapter/1` module seam in `factory-adapters` behind the T559 s.2 operations; move provider/endpoint/credential selection into `factory-config` profiles (retire the legacy template path per T357); stand up the capability registry seeded with measured-only declarations (from T560: qwen4-local n_ctx/usable context; everything else `unmeasured`, never advertised values).
- Back-compat: OpenCode remains the default adapter; `factory-core` keeps its current public verbs; existing `.harness/` state files untouched.
- Verification: two harness mappings (OpenCode + headless CLI stub) pass `describe/dispatch/collectResult` round-trips against a read-only fixture project; registry validation against `capability-declaration.schema.json`; docs-linter + existing self-tests.
- Rollback: adapter selection is additive - removing `profile.harness.adapter` restores the current built-in path; profiles are versioned (`schema: 1`) with the existing render golden-diff guard.

### Phase 3 - Hierarchical orchestration (WS3, WS5, WS6)

- Tasks: enforce role authority flags in `factory-core` (specialists: all-false); route dispatch through `task-envelope/1` and reconcile `task-result/1`; strip `model:`/provider prose from agent definitions (alignment with T349/T359 guard scans); implement bounded escalation (deterministic triggers only; model uncertainty advisory; maxDepth=2; one escalation per task; prefer in-pool decomposition over tier raises).
- Back-compat: subagent prompts gain an envelope preamble - behavior for existing tasks unchanged; escalation terminal state reuses the existing `Blocked` path plus owner-decision question.
- Verification: envelope/result schema conformance on every new dispatch; authority violation is a fail-closed core error; escalation unit tests cover depth/retry/spend bounds and "no repeated low-value attempts"; existing task lifecycle suite passes.
- Rollback: role enforcement behind a core flag; envelope parsing degrades gracefully to plain prompts until cutoff, then remains schema-optional for legacy tasks.

### Phase 4 - Budgets and validation (WS7, WS4)

- Tasks: implement `recordUsage` attribution by `(taskId, roleId, dispatchId)`; per-task/per-role token/request/wall-clock/spend ceilings with pre-dispatch admission and mid-run enforcement; complete the T560 probe run (long-context recall, tools, structured output, decomposition, recovery, resources, reliability, quantization) and populate the registry with measured declarations; keep coordinator assignment configurable (no live-config edits in this phase either - profiles change only in a project's own copy).
- Back-compat: budgets default to unlimited-equivalent for legacy tasks so no in-flight task blocks; concurrency controls unchanged.
- Verification: usage events reconcile against server-reported usage; budget enforcement tests include escalation cost ceilings and the backend-safety invariant; benchmark evidence stored under `.harness/evidence/` and cited; baseline comparison report (token, cost, latency, reliability, host resources) delivered.
- Rollback: enforcement is a gate in front of dispatch - disabling the budget module restores pre-Phase-4 dispatch ordering; no state migration required.

### Phase 5 - Migration (WS1 demo, WS2 demo, hardening)

- Tasks: demonstrate two harness configurations (OpenCode + headless CLI worker) and two inference providers (local + hosted economic) with `factory-core`/`factory-agents` byte-identical; document adapter/registry extension procedures; retire shims marked in earlier phases; run the full lifecycle validation (task intake -> completion, dependency management, concurrency, completion validation).
- Back-compat: existing projects' `.harness/` state, journal and board flow remain functional unmodified; global update leaves project state byte-identical (restructure acceptance #4).
- Verification: the 15 epic acceptance criteria table (section 7) all checked; harness/provider substitution round-trips recorded as evidence; restructure acceptance criteria #1-#7 re-run.
- Rollback: per-module rollback pattern from restructure phase 5 (`factory update -Module`, hash-tracked manifests) applies to adapter/config modules; `factory-core` update stays behind the safe-boundary scan.

### What must not change (all phases)

1. Engine lifecycle: versioned `factory-core`, registry, atomic update with rollback, journal rebuild, safe-boundary scan.
2. Verification gating: declared verify stages, independent verifier, no implementer self-verification, evidence recorded via harness verify.
3. Existing task state: `.harness/tasks.json` as single source of truth, journal append semantics, idempotent verbs, `attempts` limits, reopen/unblock refusal at limits.
4. Deterministic control: state transitions, scheduling, escalation limits and completion criteria remain core code, never model discretion.
5. Resource safety: no automatic restart/kill/unload of the primary inference backend.
6. Non-goals: no premium models in any pool, no single-harness/provider requirement, no unrestricted recursive delegation.

## 4. Reconciliation with the restructure investigation

Restructure migration status: phases 1-3 of its plan are landed as the current module layout (F-06/F-07 portable engine anchor preserved; Q-1..Q-6 owner decisions resolved 2026-12-17/18). Epic #741 does not re-open that migration; it extends it. Explicit mapping of open follow-ups:

| Open item | Title (issue) | Relationship to #741 | Scheduled |
|---|---|---|---|
| T347 (#428) | Doctor resolves provider from live config, neutral diagnostics | `factory-config` owns provider resolution; doctor becomes registry-aware in P2 | P2 |
| T349 (#430) | Optional worker adapter tools/agent, no personal paths | Prototype second-path worker; feeds P5 harness demo; no personal paths invariant | P2/P5 |
| T352 (#433) | Config-driven provider peak gate + time-routed model | A policy above the capability registry; must not reintroduce provider identity in core | P2 (policy hook), P4 (routing) |
| T357 (#438) | Renderer: no Basalt provider defaults in legacy template path | Direct P2 task - provider identity leaves config rendering | P2 |
| T358 (#439) | Hermetic deployability with non-Basalt OpenAI-compatible stub | Same discipline as P5 two-provider substitution proof; reuse its stub harness | P5 |
| T359 (#440) | Guard scan modules for host identity | Extends P3 agent identity scan to adapters/registry (no endpoint/key paths shipped) | P3 |
| T360 (#441) | Retarget host-specific test fixtures to host profile/adapter | Prerequisite for hermetic P2/P5 verification | P2 |
| T380 (#468) | Deterministic investigate/search delegation to explore/general workers | Concrete instance of WS6 envelope routing; implement as first envelope-wired delegation | P3 |

Coordination rule (from #741): reuse and extend; no parallel implementations of #417/#468 work inside #741 tasks.

## 5. Risk register

| # | Risk | Impact | Mitigation | Phase |
|---|---|---|---|---|
| R1 | Adapter boundary leaks: state writes, budgets or identity creep into `factory-adapters` | Core independence lost silently | Guard scans (T359-style) + boundary check in doctor; adapter schema declares exclusions | P2-P5 |
| R2 | Capability registry filled with advertised, not measured, values | Wrong role binding, silent quality loss | Declarations require `measurement` provenance; unmeasured dimensions stored as `unmeasured`; fail-closed `check` | P2/P4 |
| R3 | Coordinator model swap degrades orchestration reliability | Stalls, bad delegations, state errors | T560 gate + full benchmark before migration; keep qwen4-local until reliability >= thresholds; assignment stays configurable | P4 |
| R4 | Benchmark probe (T560) remains unrun | WS4 stalls, registry has only 2 presets | Probe script is a P4 first task; evidence under `.harness/evidence/` | P4 |
| R5 | Budget accounting drift vs actual server usage | Budget ceilings meaningless | Reconcile `usage` in task-result against provider-reported usage; mismatch blocks reconciliation | P4 |
| R6 | Escalation bound bypass (specialists self-escalating or looping) | Runaway cost | Authority flags enforced in core; model uncertainty advisory only; maxDepth=2, retries and spend ceilings enforced | P3 |
| R7 | Envelope rollout breaks legacy prompts/tasks | Dispatch failures | Schema-optional for legacy tasks; graceful degradation in P3; rollback flag | P3 |
| R8 | Quantization (int8 KV) harms long-context recall | Coordinator misses instructions at 196K | T560 quantization dimension must pass (delta <= 3%) before any coordinator migration | P4 |
| R9 | Duplication with T340/#417 follow-through | Two competing abstraction layers | Section 4 mapping; #741 tasks cite and extend existing issues | all |
| R10 | Shim/legacy template path retired too early | Live installs break | Retirement checkpoint only after P5 verification, mirroring restructure phase 3 discipline | P5 |

## 6. Owner decisions required (G7)

1. Second-harness choice for the P5 demonstration: headless CLI worker stub (recommended, matches T349/T358) vs another agent platform.
2. Coordinator binding policy: hold on qwen4-local until the full T560 benchmark passes (recommended) vs early migration once the gate alone passes.
3. Escalation bound confirmation: maxDepth=2, one escalation per task, terminal `Blocked` + owner question (T559 s.6 sketch) - confirm or adjust numbers.
4. Spend unit definition for `maxSpendUnits`: local GPU-seconds vs cost-units normalization across local/hosted.
5. Whether T352's time-routed peak gate is expressed as registry policy (recommended) or stays a separate config layer.
6. Registry seeding policy: allow hosted `free`/`economic` declarations at Phase 2 (recommended) or defer all hosted entries to Phase 4.
7. Shim retirement checkpoint timing after P5 verification.

## 7. Epic #741 acceptance-criteria mapping

| # | Criterion | Satisfied by | Verify how |
|---|---|---|---|
| 1 | Core without harness/provider dependency | P2 interfaces; P5 demos | Boundary scans + two-harness/two-provider round-trips |
| 2 | Harness behavior behind documented adapters | T559 s.2 + adapter module (P2) | Adapter schema validation; doctor boundary check |
| 3 | Model/provider selection configurable apart from orchestration | P2 registry/profiles | Profile-only substitution test (T559 s.3.1) |
| 4 | Capability/role declarations machine-readable | T559 schemas; P2 seeding | JSON Schema validation in check pipeline |
| 5 | Oscar limited to operational coordination | P3 role enforcement | Authority-flag tests; agent text scans (T359) |
| 6 | Migration candidate via documented benchmark, >=196K usable | T560 (gate done) + P4 full benchmark | Evidence under `.harness/evidence/`; thresholds in T560 s.2 |
| 7 | Oscar footprint/reliability measured vs baseline | P4 benchmark report | Baseline comparison report cited in board |
| 8 | Delegation via standardized contracts | P3 envelope/result wiring | Schema conformance per dispatch |
| 9 | Bounded deterministic escalation | P3 policy | Depth/retry/spend unit tests |
| 10 | Pool excludes premium/high-cost models | T559 tier restriction (`local|free|economic`) | Registry validation rejects other tiers |
| 11 | Inference consumption attributable to task+role | P4 `recordUsage` | Usage reconciliation tests |
| 12 | Existing lifecycle/dependency/concurrency/completion functional | invariant (section 3) | Existing self-tests + suites each phase |
| 13 | Two harness configurations without core modification | P5 demo | Round-trip evidence, core diff byte-identical |
| 14 | Two inference providers without orchestration change | P5 demo | Same as 13 |
| 15 | Benchmarks show cost/resource/quality trade-offs of hierarchical allocation | P4 report | Board-cited benchmark report |

Explicit gaps not closable inside #741 phases as scoped: no second >=196K economical candidate currently exists in the local catalogue (T560 s.3) - WS4 robustness depends on hosted `economic` additions or a second local preset, an owner decision (section 6.6); hosted provider capacity/cost data unmeasured until P4.

## 8. Phase 1 exit statement

Phase 1 is complete with this document: coupling inventoried (T558), contracts designed (T559), coordinator gate benchmarked (T560), architecture assigned to modules, migration phases 2-5 sequenced with back-compat, rollback and verification per phase, risks and owner decisions enumerated, and every epic acceptance criterion mapped. Phases 2-5 can be decomposed into board tasks directly from sections 2-4.
