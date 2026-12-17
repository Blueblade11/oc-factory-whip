# GSD Core Selective Adoption — Research and Implementation Plan

Task: GSD001 (GitHub issue #111). Scope: research + planning only. No production code
changes, no GSD Core install.

## 1. Executive summary

GSD Core (`open-gsd/gsd-core`, `@opengsd/gsd-core`, MIT) is a meta-prompting,
context-engineering, spec-driven framework built around a five-step phase loop
(Discuss -> Plan -> Execute -> Verify -> Ship), durable `.planning/` Markdown/JSON
artifacts, fresh-context subagents, a plan-checker gate, and brownfield onboarding
via parallel codebase mappers. The factory already has an equivalent or stronger
execution engine (harness.ps1) with task graph, file claims, verification stages,
worktree isolation, journal-derived recovery, receipt gates, and merge admission.
The useful GSD deltas are therefore not a new system but four narrow, opt-in
conventions and artifacts that can be adapted into the existing harness without
replacing it.

Recommendations (per area):

| Area | Recommendation | Rationale |
|---|---|---|
| 1. Structured discussion/requirements/planning artifacts | ADAPT (small) | Factory has PROJECT.md/DECISIONS.md but no per-task/per-phase numbered decisions block or requirement-ID traceability. Add optional `CONTEXT.md`-style artifact + requirement IDs. |
| 2. Context assembly for self-contained briefs | ADAPT (small) | Brief template exists; add a `<required_reading>` gating convention and optional `init`-style JSON context payload generator. |
| 3. Pre-execution plan validation | DEFER (medium) | Factory already has stages 1-6 and verifier; plan-checker 8-12 dimensions overlap heavily. Adapt a subset as a pre-dispatch checklist, not a new agent, only if cost/benefit proven. |
| 4. Brownfield onboarding/architecture discovery | ADAPT (medium) | No codebase-mapping/onboarding flow exists. Add an optional, read-only discovery pass producing `.harness`-adjacent docs; do not install GSD. |

## 2. Current factory behaviour (file/line refs)

- `orchestration/harness/README.md` lines 28-45: per-project `.harness/` state tree
  (PROJECT.md, DECISIONS.md, TEST_RESULTS.md, CHANGELOG.md, tasks.json, journal.jsonl,
  evidence/, TASKS.md, PROJECT_STATE.md, DELIVERABLES.md).
- `orchestration/harness/README.md` lines 50-65: task model (id, desc, outcome,
  acceptance, agent, deps, priority, status, files, verification stages,
  deliverables, attempts).
- `orchestration/harness/README.md` lines 71-83: verification stages 1-6.
- `orchestration/harness/README.md` lines 84-104: loop (inspect, generate tasks,
  next, dispatch self-contained brief, impl-done, verify, integrate, report).
- `orchestration/harness/README.md` lines 105-117: dispatch rules, file claims,
  subagent depth 1, planning role = orchestrator + explore (+ Perry).
- `orchestration/harness/templates/task-brief.md` lines 1-44: dispatch template
  with Task fields, Rules, Worktree isolation, Reporting format.
- `agents/orchestrator.md` lines 51-100: harness loop, issue intake, dispatch,
  verify gate, failures, integrate.
- `agents/implementer.md` lines 1-38: scope, debugging, reporting, no self-verify.
- `docs/research/RESEARCH_JOURNAL.md`: R-001..R-006 convention (sources, pattern,
  strengths/weaknesses, applicability, complexity/risk, license, decision).

Strengths vs GSD: the factory already enforces journal-first writes, atomic state,
file-claim conflicts, worker-death gate, merge admission, checkpoint manifests,
receipt gates, and deterministic verification gating. These are stronger than GSD's
file-based state in several respects. GSD's distinctive value is the pre-execution
human/agent discussion artifact and the context-payload/required-reading contract.

## 3. Area-by-area analysis

### Area 1 — Structured discussion/requirements/planning artifacts before dispatch

Current factory behaviour:
- `PROJECT.md` carries objectives/architecture/constraints; `DECISIONS.md` is
  append-only. Neither is a per-phase numbered decision block consumed downstream.
- `task-brief.md` carries acceptance criteria and deps, but no requirement IDs
  linking tasks to a requirements document.
- GitHub issue intake requires acceptance criteria (README lines 118-187) but no
  requirement-ID traceability.

Gap: no numbered `<decisions>` block (D-NN) that researcher/planner/plan-checker
can consume; no REQUIREMENTS.md/ROADMAP.md artifact with requirement IDs mapped to
phases; no spec-lock concept.

GSD primary sources:
- https://github.com/open-gsd/gsd-core/blob/next/gsd-core/workflows/discuss-phase/templates/context.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/reference/context-md.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/how-to/discuss-a-phase.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/reference/planning-artifacts.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/how-to/plan-a-phase.md

GSD mechanism: `/gsd-discuss-phase` produces `{phase}-CONTEXT.md` with fixed XML
blocks `<domain>`, `<decisions>` (D-NN identifiers, reversibility, Claude's
Discretion), `<canonical_refs>` (mandatory, full relative paths), `<code_context>`,
`<specifics>`, `<deferred>`. A `<spec_lock>` variant locks requirements from a
`SPEC.md`. Downstream agents (researcher, planner, plan-checker Dimension 7)
read by block name. REQUIREMENTS.md carries IDs (REQ-001...); ROADMAP.md maps
phases to requirement IDs for traceability.

Smallest compatible improvement (adapt, not adopt):
- Add an optional `.harness/CONTEXT.md` (or per-task `CONTEXT-<id>.md` in
  evidence) using the six-block schema, with numbered D-NN decisions and a
  mandatory `<canonical_refs>` block. Reuse existing DECISIONS.md by appending a
  pointer rather than duplicating.
- Add optional requirement IDs to task acceptance criteria and GitHub issue
  bodies (`REQ-NNN`), referenced in `tasks.json` notes. No engine schema change
  required (notes field already exists).
- Add a light "spec-first" option: when a task has a PRD/acceptance doc, treat
  its requirements as locked (GSD `--prd` path).

Benefits: better self-containment of briefs; fewer re-asked questions; traceability.
Complexity: low (docs/templates only). Maintenance: low. Local-inference/API
impact: none (no new agents; optional researcher subagent reuse existing explore).

Acceptance criteria (for a future implementation task):
- A template `orchestration/harness/templates/context.md` exists with the six
  blocks and D-NN format.
- Task brief template references `CONTEXT.md`/requirement IDs when present.
- Engine/tests unchanged; docs-only verification (stages 1,6).

Verification strategy: static file presence + schema review by verifier; no engine
tests needed.

Recommendation: ADAPT (small). Defer code changes until a project actually needs
structured discussion; do not install GSD.

### Area 2 — Context assembly for self-contained agent briefs

Current factory behaviour:
- `task-brief.md` is filled manually by the orchestrator; subagent depth is 1
  (README lines 90-92), so briefs must carry everything.
- No machine-generated JSON context payload; no `<required_reading>` gating
  contract in agents/briefs (GSD uses `gsd-tools.cjs init <workflow> <phase>`).
- Worktree isolation skill + plugin provide path/branch/base injection.

Gap: brief assembly is manual and ad hoc; no enforced "read these files first"
contract; no deterministic context payload for a workflow/phase.

GSD primary sources:
- https://github.com/open-gsd/gsd-core/blob/next/docs/CLI-TOOLS.md (Init Commands)
- https://github.com/open-gsd/gsd-core/blob/next/src/init.cts
- https://github.com/open-gsd/gsd-core/blob/next/gsd-core/workflows/settings.md (`<required_reading>`)
- https://github.com/open-gsd/gsd-core/blob/next/scripts/static-checks/text-contracts/gates-taxonomy.cjs

GSD mechanism: `gsd-tools.cjs init <workflow> <phase>` returns a single JSON
payload (project info, config, state, workflow-specific data, absolute paths);
workflows check `@file:` for large payloads. `<required_reading>` blocks in
workflow/agent files gate mandatory file reads before execution. Subagents
receive only needed artifacts.

Smallest compatible improvement (adapt):
- Add a `<required_reading>` section to `task-brief.md` and agent definitions,
  listing the files the subagent must read first (CONTEXT.md, relevant source,
  tests). This is a docs/template change only.
- Optionally add a small PowerShell helper `tools/context-payload.ps1` that
  emits a JSON object with project state, task fields, and file list for a given
  task id, reading from `.harness/tasks.json` (read-only). This mirrors
  `gsd-tools init` but stays inside the factory and reuses existing state. Keep
  it optional and behind no new dependency.
- Do not replace the harness; the helper only reads.

Benefits: more reliable self-contained briefs; less context bloat; mechanical
consistency. Complexity: low-medium. Maintenance: low (read-only helper). API
impact: none.

Acceptance criteria:
- `task-brief.md` contains a `<required_reading>` block with placeholder.
- Optional helper documented and exercised with a sample task; no engine changes.

Verification: run helper on a temp project; assert JSON valid and paths resolve.

Recommendation: ADAPT (small) for the template contract; DEFER the helper until
a concrete need (manual briefs currently suffice).

### Area 3 — Pre-execution plan validation

Current factory behaviour:
- Verification stages 1-6 (README lines 71-83) are post-implementation; verifier
  is independent. `merge-admission` (README ~292-321) checks file overlap,
  interface flags, test evidence before merge.
- No pre-dispatch plan quality gate analogous to GSD's plan-checker (8-12
  dimensions, up to 3 revision iterations).
- Task `add` accepts acceptance criteria and files; no atomicity/file-count/context-
  fit checks at add time.

Gap: plans (task decompositions) are not validated for requirement coverage,
atomicity, dependency ordering, file scope, verification commands, context fit,
gap detection, or Nyquist/verifiability before dispatch.

GSD primary sources:
- https://github.com/open-gsd/gsd-core/blob/next/agents/gsd-plan-checker.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/reference/plan-md.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/how-to/plan-a-phase.md
- https://github.com/open-gsd/gsd-core/blob/next/gsd-core/references/nyquist-compliance.md

GSD mechanism: `gsd-plan-checker` reviews PLAN.md across dimensions (requirement
coverage, task completeness, dependency correctness, key links, scope sanity,
verification derivation, context compliance, scope reduction, architectural tier,
Nyquist compliance, cross-plan data contracts, CLAUDE.md compliance, research
resolution, pattern compliance) with BLOCKER/warning/info severities; revision
loop up to 3 iterations; then execute.

Smallest compatible improvement (adapt, not new agent):
- Reuse the existing verifier role and stages rather than adding a `plan-checker`
  agent. Add a pre-dispatch checklist derived from the 8 core dimensions, applied
  by the orchestrator during task `add`/planning (docs-level guidance in
  orchestrator.md or a new skill). Dimensions map to existing factory concepts:
  requirement coverage -> acceptance criteria + issue; atomicity -> one concern per
  task; dependency ordering -> deps; file scope -> files claims; verification
  commands -> stages + tests; context fit -> brief size; gap detection -> outcome;
  Nyquist/verifiability -> automated tests where supported.
- Do not add a revision loop engine feature; rely on existing reopen/attempt
  limits.

Benefits: fewer failed dispatches; clearer task quality. Complexity: medium
(process/docs, no engine). Maintenance: medium (checklist upkeep). API impact:
none. Cost: orchestrator effort per task; risk of over-gating simple tasks.

Acceptance criteria:
- A checklist document (e.g. `docs/research/` or `skills/`) listing the 8
  dimensions mapped to factory fields.
- Orchestrator guidance updated to apply it before dispatch (docs only).
- No engine changes; no new agent.

Verification: review-based; optional dry-run on an existing task board.

Recommendation: DEFER. The factory's post-hoc verification stages already catch
most failures, and the cost of a manual 8-dimension gate on every task is high
for a local-inference orchestrator. Revisit after measuring dispatch failure rate.

### Area 4 — Brownfield onboarding and architecture discovery

Current factory behaviour:
- No onboarding/mapping flow. A new project gets `harness.ps1 init` and manual
  PROJECT.md authoring. There is no parallel codebase analysis or research
  synthesizer.
- `explore` agent exists for read-only codebase questions but is ad hoc.

Gap: no structured brownfield discovery producing stack/features/architecture/
pitfalls research or a codebase map; onboarding of existing repos is manual.

GSD primary sources:
- https://github.com/open-gsd/gsd-core/blob/next/docs/tutorials/onboarding-an-existing-codebase.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/features/codebase-mapping.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/features/existing-codebase-onboarding.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/adr/1990-existing-code-onboarding.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/AGENTS.md (gsd-project-researcher,
  gsd-codebase-mapper, gsd-research-synthesizer)

GSD mechanism: `/gsd-onboard` detects brownfield state (code files/manifests,
codebase map completeness, existing design docs, partial planning state) and routes
to map-codebase/mapper agents (4 parallel: tech, arch, quality, concerns) producing
7 docs (STACK, ARCHITECTURE, STRUCTURE, CONVENTIONS, TESTING, INTEGRATIONS,
CONCERNS) with `last_mapped_commit` frontmatter; then `/gsd-new-project` with
parallel researchers (stack, features, architecture, pitfalls) + synthesizer ->
RESEARCH.md; ingest-docs for ADR/PRD/SPEC/RFC.

Smallest compatible improvement (adapt):
- Add an optional read-only "brownfield discovery" procedure documented as a
  skill or docs section: use the existing `explore` agent (parallel subagents) to
  produce a compact `.harness/CODEBASE.md` (or `docs/research/CODEBASE-<project>.md`)
  covering stack, architecture, conventions, concerns. No new agent required;
  reuse `explore`/`general`.
- Keep it opt-in and manual; do not add an onboarding command or install GSD.
- Reuse GSD's incremental `--paths` idea later if drift detection is wanted.

Benefits: faster onboarding of existing repos; better briefs. Complexity: medium
(docs + maybe a template). Maintenance: medium. API impact: none.

Acceptance criteria:
- A documented procedure and template for brownfield discovery using existing
  agents.
- No engine changes; no GSD install.

Verification: manual run on a sample repo producing the doc; verifier review.

Recommendation: ADAPT (medium), but only after Area 1/2 templates land, since
discovery output feeds CONTEXT/codebase docs.

## 4. Prioritised implementation plan

Dependencies: Area 1 templates -> Area 2 required_reading/briefs -> Area 4
discovery (consumes codebase docs) -> Area 3 checklist (optional, last).

Estimated scope (all docs/templates, no engine):
- Area 1: 1-2 days. Files: new template `orchestration/harness/templates/context.md`;
  edits to `task-brief.md`, orchestrator.md, maybe PROJECT.md template.
- Area 2: 0.5-1 day. Edits to `task-brief.md`, agent md files; optional helper
  deferred.
- Area 4: 1-2 days. New skill/doc + template `CODEBASE.md`.
- Area 3: 0.5-1 day, deferred until evidence of need.

Total: 3-6 days of docs/template work, zero engine changes.

## 5. Risks and constraints

- Do not create a second orchestration system; adapt conventions into existing
  harness only.
- Preserve engine/verification/worktree isolation/local architecture.
- No new agents unless necessary; reuse explore/general/implementer/verifier.
- No GSD Core install; concepts adapted, never copied.
- Local inference cost: keep any added researcher fan-out opt-in and bounded.

## 6. Sources (URLs)

GSD Core repository (default branch `next` unless noted):
- https://github.com/open-gsd/gsd-core
- https://github.com/open-gsd/gsd-core/blob/next/docs/ARCHITECTURE.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/USER-GUIDE.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/COMMANDS.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/CLI-TOOLS.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/AGENTS.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/reference/context-md.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/reference/plan-md.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/reference/planning-artifacts.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/how-to/discuss-a-phase.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/how-to/plan-a-phase.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/tutorials/onboarding-an-existing-codebase.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/features/codebase-mapping.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/features/existing-codebase-onboarding.md
- https://github.com/open-gsd/gsd-core/blob/next/docs/adr/1990-existing-code-onboarding.md
- https://github.com/open-gsd/gsd-core/blob/next/gsd-core/workflows/discuss-phase.md
- https://github.com/open-gsd/gsd-core/blob/next/gsd-core/workflows/discuss-phase/templates/context.md
- https://github.com/open-gsd/gsd-core/blob/next/gsd-core/workflows/plan-phase.md
- https://github.com/open-gsd/gsd-core/blob/next/gsd-core/workflows/map-codebase.md
- https://github.com/open-gsd/gsd-core/blob/next/gsd-core/workflows/onboard.md
- https://github.com/open-gsd/gsd-core/blob/next/agents/gsd-plan-checker.md
- https://github.com/open-gsd/gsd-core/blob/next/gsd-core/references/nyquist-compliance.md
- https://docs.opengsd.net/core/introduction
- https://docs.opengsd.net/core/concepts/workflow

Factory files inspected:
- `orchestration/harness/README.md`
- `orchestration/harness/templates/task-brief.md`
- `agents/orchestrator.md`, `agents/implementer.md`, `agents/verifier.md`,
  `agents/documenter.md`
- `docs/research/RESEARCH_JOURNAL.md`

## 7. Gaps identified (current vs proposed)

- No numbered decision blocks (D-NN) or requirement IDs.
- No `<required_reading>` gating contract in briefs/agents.
- No pre-dispatch plan quality gate (post-hoc verification only).
- No brownfield discovery/onboarding procedure.
- No machine-generated context payload (manual brief filling).
- Already covered and should NOT be duplicated: task graph, file claims, verification
  stages 1-6, worktree isolation, journal recovery, receipt gates, merge admission,
  checkpoint manifests.
