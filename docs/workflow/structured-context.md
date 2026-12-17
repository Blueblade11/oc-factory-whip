# Structured context (optional)

GSD-derived, opt-in convention adapted into the factory harness. No engine change,
no GSD Core install, no new agents.

## What it is

An optional `.harness/CONTEXT.md` (or `evidence\<TASK>\CONTEXT.md`) artifact that
captures structured discussion/requirements before dispatch, using six fixed blocks.
It complements — does not replace — `PROJECT.md`/`DECISIONS.md`.

## The six blocks

- `<domain>` — what area/feature/phase this covers; scope boundaries.
- `<decisions>` — numbered `D-NN` decisions: `D-NN: <decision> — reversibility: <reversible|irreversible>, rationale: <why>`.
- `<canonical_refs>` — MANDATORY: full relative paths to authoritative sources.
- `<code_context>` — relevant existing code, patterns, constraints.
- `<specifics>` — concrete requirements, edge cases, acceptance specifics.
- `<deferred>` — out-of-scope items deferred (with reason/future task).

## Requirement IDs (REQ-NNN)

Task acceptance criteria and GitHub issue bodies may carry `REQ-NNN` ids; reference
them in tasks.json notes. No engine schema change (notes field already exists).

## How the orchestrator uses it

- When present, reference the CONTEXT.md path and REQ-NNN ids in the task brief
  (`{{CONTEXT_REF}}` placeholder in `templates/task-brief.md`).
- Reuse `.harness/DECISIONS.md` by pointer rather than duplicating decisions.
- Optional `spec_lock`: when a PRD/acceptance doc exists, treat its requirements as
  locked (GSD `--prd` path).

## What it does NOT change

- No engine schema or harness-tests change.
- `DECISIONS.md` remains the append-only authority; CONTEXT.md points to it.
- Opt-in only: projects without CONTEXT.md are unaffected.

## Example snippet

```
<domain>
Feature: structured context artifacts (GSD002). Scope: docs/templates only.
</domain>

<decisions>
D-01: Add optional context.md template — reversibility: reversible, rationale: low cost, opt-in.
</decisions>

<canonical_refs>
docs/research/GSD-CORE-ADOPTION.md
orchestration/harness/templates/task-brief.md
</canonical_refs>

<code_context>
Harness is docs/templates only; engine untouched.
</code_context>

<specifics>
Six blocks; REQ-NNN optional; spec_lock note optional.
</specifics>

<deferred>
Area 2 required_reading and Area 4 brownfield discovery — separate tasks.
</deferred>
```