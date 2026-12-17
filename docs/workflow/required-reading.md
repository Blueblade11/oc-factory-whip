# Required reading (mandatory read-first contract)

GSD-derived, opt-in convention adapted into the factory harness. No engine change,
no GSD Core install, no new agents, no new tools.

## What it is

A `<required_reading>`-style block in every task brief (`templates/task-brief.md`)
that declares the files the subagent MUST read first, before any other work.
It is a docs/template contract only: the engine schema, verification stages,
and harness tests are unchanged.

## What to list (and how many)

Lean context rationale — list only what this task needs:

- Project context: `.harness/CONTEXT.md` (when present) and/or the relevant
  `REQ-NNN` requirement IDs.
- Relevant source files the change touches or depends on (repo-root-relative
  paths).
- The tests that cover those sources (so the subagent understands expected
  behaviour before editing).
- Any decision/contract doc the task depends on (e.g. `DECISIONS.md` entries).

Do NOT list whole-repo dumps, generated files, or unrelated modules. A handful
of files is typical; if the list grows beyond ~8-10, split the task or narrow
scope. Missing file → report it rather than guess.

## How the orchestrator fills it

- Populate `{{REQUIRED_READING}}` in `templates/task-brief.md` with a short
  bulleted list of repo-root-relative paths (one per line) when dispatching.
- Derive entries from the task's files-in-scope, its structured context
  (`CONTEXT.md` / `REQ-NNN`), and the tests covering those files.
- Omit the block's content (or write "none") only when the task genuinely
  needs no prior reading; prefer at least project context when available.

## How the subagent uses it

- Read every listed file first, before editing or running commands.
- Treat the list as mandatory, not suggestive: if a listed file is missing or
  unreadable, report it (do not guess or silently skip).
- Keep further reads targeted; do not re-explore the whole project.

## Relation to CONTEXT.md and the optional helper

- Complements `docs/workflow/structured-context.md`: CONTEXT.md captures
  discussion/requirements; `<required_reading>` ensures it (and the relevant
  source/tests) is actually read before work starts.
- The optional `tools/context-payload.ps1` helper (deferred, per
  `docs/research/GSD-CORE-ADOPTION.md` Area 2) would emit a JSON context
  payload for a task id; it is NOT implemented in this change. Manual brief
  filling suffices today.

## What it does NOT change

- No engine schema or validation change; no harness-tests change.
- No new agents, no GSD Core install, no `tools/*.ps1` helper.
- Opt-in in practice: tasks without a populated list are unaffected, though
  populating it is recommended.

## Example snippet

```
## Required reading (read these FIRST, before any other work)

- .harness/CONTEXT.md
- src/foo/bar.py
- tests/test_bar.py
- docs/workflow/required-reading.md
```
