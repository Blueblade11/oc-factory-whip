# Epic #741 Phase 1 - Contracts and Boundaries

Issue #744 / board task T559. Depends on T558 ([#743](https://github.com/Blueblade11/oc-factory-whip/issues/743)).
Docs and schemas only; no factory-core code or live config changes. Baseline origin/main @ 6cfb1765.
Declared independent verification stages: [1, 2, 6].

## 1. Contract map

| Contract | Machine-readable form | Owner | Workstream |
|---|---|---|---|
| Harness adapter | [harness-adapter.schema.json](schemas/harness-adapter.schema.json) | `factory-adapters` (optional); selection in `factory-config` profile | WS1 |
| Inference interface | [capability-declaration.schema.json](schemas/capability-declaration.schema.json) + [A1 profile schema](../oc-factory-restructure-investigation/profile.schema.json) | `factory-config` profile and capability registry | WS2, WS4, WS7 |
| Role contracts | [role-contract.schema.json](schemas/role-contract.schema.json) | `factory-agents` (role text), `factory-core` (authority enforcement) | WS3, WS5 |
| Task envelope | [task-envelope.schema.json](schemas/task-envelope.schema.json) | `factory-core` (issued by coordinator) | WS6 |
| Task result | [task-result.schema.json](schemas/task-result.schema.json) | Specialist role (returned to coordinator) | WS6 |
| Deterministic control boundary | This document, section 7 | `factory-core` exclusively | WS1, WS3, WS5, WS7 |

Reused designs (not duplicated): [02-component-boundaries.md](../oc-factory-restructure-investigation/02-component-boundaries.md),
[03-inference-abstraction.md](../oc-factory-restructure-investigation/03-inference-abstraction.md),
[A1-profile-schema.md](../oc-factory-restructure-investigation/A1-profile-schema.md),
[A4-coupling-checklist.md](../oc-factory-restructure-investigation/A4-coupling-checklist.md),
[role-model-pool.json](../../registries/role-model-pool.json), [z-escalation.md](../../workflow/z-escalation.md),
and T558 [01-coupling-and-gap-inventory.md](01-coupling-and-gap-inventory.md).

## 2. Harness adapter contract (WS1)

Stable interface isolating runtime mechanics from orchestration. `factory-core` calls only
this interface; an adapter module supplies the implementation.

| Operation | Signature | Responsibility |
|---|---|---|
| `describe()` | `() -> AdapterDescriptor` | Declares `adapterId`, `interfaceVersion = harness-adapter/1`, `capabilities[]`, `isolationMode`, `eventCursorStyle`. |
| `startSession` | `(roleRef, capabilityPredicateRef, workspaceRef, budgetRef) -> sessionHandle` | Creates an isolated execution session/worktree/process. |
| `dispatch` | `(sessionHandle, TaskEnvelope) -> dispatchReceipt` | Submits a standardized envelope; returns `dispatchId`, `accepted`, optional `reason`. |
| `streamEvents` | `(sessionHandle, cursor) -> NormalizedEvent[]` | Emits `{eventId, dispatchId, kind, timestamp, payload, cursor}`; `kind` in `started|progress|tool_call|result|error|terminated`. |
| `invokeTool` | `(sessionHandle, ToolRequest) -> ToolResponse` | Runs adapter-managed file/git/test tools under declared permissions. |
| `collectResult` | `(sessionHandle, dispatchId) -> TaskResult` | Translates terminal output into the standardized result contract. |
| `cancelSession` | `(sessionHandle) -> {terminated, reason}` | Cooperative cancellation only. |
| `health` | `() -> {reachable, degradedReasons[]}` | Diagnostic probe; warning-only. |

**Ownership:** adapter owns process management, tool invocation, session lifecycle, event
translation and transport/auth. `factory-core` owns task state transitions, dependency
graph, scheduling, budgets, escalation policy, validation and result reconciliation.
Adapter selection is a profile setting resolved by `factory-config`.

**Must NOT contain:** no provider, model, endpoint or key-path identity; no task state
schema or writes to `.harness/`; no budget, scheduling or escalation policy; no direct
restart/kill/unload of the primary inference backend; no hardcoded `OPENCODE_FACTORY_*`
caller assumptions in `factory-core`.

### 2.1 Two harness mappings (no factory-core change)

| Adapter operation | Mapping A: OpenCode harness | Mapping B: headless CLI worker (design sketch) |
|---|---|---|
| `startSession` | Spawn isolated subagent session via OpenCode session API in a git worktree | Launch a sandbox worker process/container with a fresh worktree and task workspace |
| `dispatch` | Pass envelope as the subagent prompt with role instructions | Write envelope to stdin or a task JSON artifact read by the worker |
| `streamEvents` | Translate session/journal events to `NormalizedEvent` | Translate NDJSON stdout records to `NormalizedEvent` |
| `invokeTool` | Delegate to OpenCode tool sandbox under declared permissions | Execute adapter-local PowerShell/git command runner |
| `collectResult` | Parse final subagent response into `TaskResult` | Read terminal result JSON artifact plus exit status |
| `cancelSession` | Cooperative session interrupt | Cooperative cancel token; never kill the inference backend |

Both mappings expose `harness-adapter/1`; switching changes only `profile.harness.adapter`
and the optional adapter module. `factory-core` and `factory-agents` are byte-identical.

## 3. Provider-independent inference interface and capability declaration (WS2, WS4, WS7)

| Operation | Signature | Responsibility |
|---|---|---|
| `resolve` | `(RoleContract, CapabilityPredicate, Policy) -> bindingRef` | Resolves a profile-defined `<providerKey>/<modelId>` (or `@none`) by matching capabilities; never constructs identity in core. |
| `capabilities` | `(bindingRef) -> CapabilityDeclaration` | Returns a declaration validated against [capability-declaration.schema.json](schemas/capability-declaration.schema.json). |
| `complete` | `(InferenceRequest) -> InferenceResponse` | Request carries `bindingRef`, `messages[]`, `toolSpecs[]`, `outputSpec`, `budget`, `metadata{taskId, roleId, escalationDepth}`; response carries `content`, `toolCalls[]`, `usage`, `finishReason`, `capabilityWarnings[]`. |
| `check` | `(CapabilityPredicate, CapabilityDeclaration) -> {satisfied, gaps[]}` | Deterministic fail-closed gate before dispatch. |
| `recordUsage` | `(taskId, roleId, dispatchId, usage) -> usageEvent` | Attributes tokens, requests, latency and cost to task and role for budget enforcement. |

**Capability declaration dimensions** (all machine-readable and measured, not advertised):
`context` (`maxContextTokens`, `usableContextTokens`, `maxOutputTokens`, long-context
degradation), `tools` (support, parallel calls, strict schemas, reliability),
`structuredOutput` (support, JSON Schema mode, reliability), `instructionFollowing`
(score, long-context score, recovery behavior), `codingAndReasoning` (coding, reasoning,
benchmark reference, evidence confidence), `latency` (`p50Ms`, `p95Ms`, `ttftMs`,
`tokensPerSecond`), `cost` (cost class, per-million token rates, local VRAM/RAM/KV-cache),
plus `economicTier`, `endpointClass`, `measurement` provenance and `limits`.

**Ownership:** `factory-config` (profiles + capability registry) owns declarations and
bindings; `factory-adapters` own transport; `factory-core` owns only predicate matching,
fail-closed selection and usage accounting. Economic tier is restricted to
`local|free|economic`; premium/high-cost models are excluded by policy.

**Must NOT contain:** no provider/model identifiers, endpoints or credentials in
`factory-core` or `factory-agents`; no inline secret in a declaration; no premium fallback;
no assumption of a specific local inference stack; no model self-selection by workers.

### 3.1 Two provider substitutions (no factory-core change)

1. **Local to hosted coordinator:** profile A binds `primary/coord-local`
   (`usableContextTokens >= 196000`, `endpointClass = local`, `economicTier = local`);
   profile B binds `remote/coord-economic` (same capability predicate satisfied,
   `endpointClass = hosted`, `economicTier = economic`). `resolve` and `complete` are
   unchanged; only the profile and capability registry entries differ.
2. **Planning role rotation:** required predicate
   (`minReasoningScore >= 0.80`, `structuredOutputRequired = true`,
   `allowedEconomicTiers = [local, free, economic]`) is satisfied first by a free hosted
   rotation candidate per [role-model-pool.json](../../registries/role-model-pool.json),
   then by an equivalent local candidate after rotation exhaustion. If no candidate
   satisfies the predicate, `check` fails closed to deterministic escalation/blocked;
   core never upgrades into a premium model.

## 4. Actor-agnostic role contracts (WS3, WS5)

Fields per [role-contract.schema.json](schemas/role-contract.schema.json): `roleId`,
`purpose`, `authority{ownsFactoryState, canDispatch, canTransitionState, canEscalate,
canWriteStateDir}`, `responsibilities[]`, `prohibitions[]`, `requiredCapabilities`,
`contextPolicy{maxContextTokens, allowedSources, compactionStrategy}`, `budgetPolicy`,
`inputContract = task-envelope/1`, `outputContract = task-result/1`, `escalationTarget`.

| Role | Authority | Responsibilities (summary) |
|---|---|---|
| `coordinator` (Oscar) | `ownsFactoryState=true`, `canDispatch=true`, `canTransitionState=true`, `canEscalate=true`, `canWriteStateDir=true` | Intake, routine decomposition, assignment, dependency/state/execution tracking, concurrency and budget enforcement, result collection and reconciliation, escalation routing, completion-state management. Requires usable context >= 196000; delegates deep reasoning. |
| `planning` | All authority flags `false` | Complex decomposition, design and implementation strategy; returns an actionable plan via `TaskResult`. |
| `research` | All authority flags `false` | Investigation and synthesis with cited evidence. |
| `implementation` | All authority flags `false` | Scoped technical execution within declared `fileClaims` and budgets. |
| `verification` | All authority flags `false` | Independent review, testing and stage evidence; never self-verifies its own implementation. |
| `expert_review` | All authority flags `false` | Difficult architectural/technical analysis within the approved economic model pool. |

**Ownership:** role text lives in `factory-agents` without `model:` frontmatter; authority
predicates are enforced by `factory-core`.

**Must NOT contain:** no model or provider identifiers; no harness-specific invocation
syntax; no state/dispatch/transition authority for specialists; no worker self-assessed
competence as escalation authority; no unrestricted recursive delegation.

## 5. Standardized task envelope and result contracts (WS6)

**Envelope** ([task-envelope.schema.json](schemas/task-envelope.schema.json)):
`envelopeVersion`, `taskId`, `parentTaskId`, `roleId`, `objective`,
`scope{inScope, outOfScope, fileClaims}`, `context{references, excerpts,
inheritedConstraints, maxContextTokens}`, `constraints[]`, `dependencies[{taskId,
requiredStatus}]`, `requiredCapabilities` (predicates only), `deliverables[]`,
`acceptanceCriteria[]`, `declaredVerifyStages[]`, `budgets{maxInputTokens,
maxOutputTokens, maxRequests, wallClockMs, maxEscalations, maxSpendUnits}`,
`escalationConditions[]`, `trace{createdByRole, correlationId, createdAt}`.

**Result** ([task-result.schema.json](schemas/task-result.schema.json)):
`resultVersion`, `taskId`, `dispatchId`, `roleId`, `status` in
`completed|partial|blocked|failed|needs_escalation`, `deliverables[{kind, ref, sha256}]`,
`references[]`, `decisions[]`, `assumptions[]`, `validationEvidence[{stage, outcome,
command, evidenceRef}]`, `usage{inputTokens, outputTokens, requests, latencyMs, costUnits}`,
`issues[]`, `blockers[]`, `recommendedNextActions[]`, `confidenceSignals` (advisory only),
`finishedAt`.

**Ownership:** `factory-core` creates envelopes and reconciles results; the assigned
specialist produces results and performs no state transition.

**Must NOT contain:** adapter session/cursor internals, provider/model identifiers,
credentials, direct `.harness/` state mutations, or self-granted escalation/dispatch
authority.

## 6. Deterministic control boundary (WS1, WS3, WS5, WS7)

`factory-core` code, not model discretion, owns:

| Area | Code-owned rules |
|---|---|
| State | Fixed transition graph (`intake -> planned -> assigned -> in_progress -> verify -> completed|blocked|failed`), journal append, file claims, idempotent verbs, `attempts`/`maxAttempts`, `reopen`/`unblock` refusal at limits. |
| Budgets | Per-task and per-role token/request/wall-clock/spend ceilings; pre-dispatch admission and mid-run enforcement; usage attributed by `(taskId, roleId, dispatchId)`; escalation cost ceiling. |
| Scheduling | Dependency satisfaction, concurrency caps, queue order, worktree isolation, dispatch-gate authorization, no unattended recursive delegation. |
| Escalation limits | Bounded depth (sketch: maxDepth=2), bounded retries, max one escalation per task per [z-escalation.md](../../workflow/z-escalation.md); deterministic triggers only (verifier failure, repeated failure, unmet acceptance criteria, file-claim violation, attempt-limit, cross-package/architectural or ambiguous-scope signals). Model-reported uncertainty is advisory evidence, not a trigger by itself. Prefer decomposition and delegation inside the economic pool before increasing capability tier; terminal `Blocked` plus owner-decision question on limits. |
| Completion criteria | All `declaredVerifyStages` pass, scope/diff check clean, no open blockers, linter/schema checks pass, explicit coordinator `complete`. Implementer never self-verifies. |

Resource safety invariant: budget enforcement never restarts, kills or unloads the
primary inference backend (epic #741 WS7).

## 7. Cross-links to T558 and WS1-WS7

T558 inventory [01-coupling-and-gap-inventory.md](01-coupling-and-gap-inventory.md)
cited 15+ coupling points (#1-#15) and an WS1-WS7 gap matrix. Mapping:

| T558 evidence | Contract / boundary | Workstream |
|---|---|---|
| #1, #5, #6, #15 state/identity coupling in `harness.ps1`; #7, #9, #10 CI coupling | Section 2 adapter interface + Section 6 state ownership | WS1 |
| #2, #3, #13 path/config coupling; #8 model-coupled shim | Section 3 profile binding, capability registry, no core identity | WS2 |
| #11, #12 agent/AGENTS identity coupling; Oscar responsibility footprint (section 3 of T558) | Section 4 role authority split, `model:` key forbidden | WS3 |
| T558 WS4 gap (no candidate benchmark) | Section 3.1 substitution predicate; >=196K usable context constraint | WS4 |
| T558 WS5 gap (no bounded policy) | Section 6 escalation limits sketch reusing `z-escalation.md` | WS5 |
| T558 WS6 gap (no standardized envelopes) | Section 5 envelope and result schemas | WS6 |
| T558 WS7 gap (no per-task accounting) | Section 3 `recordUsage` + Section 6 budgets | WS7 |

**Phase 2 dependency order:** adapter interface and profile schema first (WS1/WS2), then
role/envelope/result contracts (WS3/WS6), then escalation and budget enforcement (WS5/WS7),
with WS4 benchmark results feeding capability declarations without changing core.
