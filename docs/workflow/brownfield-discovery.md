# Brownfield onboarding and codebase discovery (optional, read-only)

GSD-derived, opt-in procedure adapted into the factory harness. No engine change,
no GSD Core install, no new agents, no onboarding command, no drift detection.

## When to use

- Onboarding an **existing** repository (not greenfield) before planning.
- Manual/opt-in: only when a compact codebase map would improve briefs and
  planning. Greenfield projects do not need it.

## How it works

1. The orchestrator (not a subagent) fans out parallel read-only `explore`
   subagents (subagent depth is 1, so the orchestrator fans out; a single
   agent may also do one sequential pass).
2. Each pass is **read-only**: no repo modifications, no commits, no tool writes
   beyond the map output location.
3. Inputs: manifests, top-level layout, key source/test files, CI config, docs.
4. Output: a compact codebase map at `.harness/CODEBASE.md` (or
   `docs/research/CODEBASE-<project>.md` if a committed artifact is wanted),
   using `orchestration/harness/templates/codebase-map.md`.

## Map sections (seven)

1. **Stack** — languages, frameworks, tooling, CI.
2. **Architecture** — major components and their responsibilities.
3. **Structure** — directory layout and where things live.
4. **Conventions** — naming, style, commit/PR conventions, verification gates.
5. **Testing** — test suites, how to run, pins/counts.
6. **Integrations** — external services, APIs, plugins.
7. **Concerns** — limitations, risks, compatibility burdens.

Plus a provenance header: `last_mapped_commit`, `mapped_at`, `mapped_by`.

## Relationship to Areas 1 & 2

- The produced map can be referenced from `CONTEXT.md` `<code_context>` /
  `<canonical_refs>` and from briefs' `<required_reading>` block.
- Treat the map as a snapshot; re-run the procedure after large changes (manual).

## Limitations

- Manual/opt-in; no drift detection; no automated onboarding command.
- No new agents; reuses `explore`/`general`.
- Map may go stale; provenance header records the commit it reflects.

## Worked example (condensed excerpt)

From `.harness/evidence/GSD004/sample-codebase-map.md` (produced read-only during
GSD004):

- **Stack**: PowerShell 5.1/7 harness engine + self-tests (161 assertions); OpenCode
  config + skills; GitHub Actions CI; Markdown workflow contracts.
- **Architecture**: `orchestration/harness/` (engine + templates), `.harness/`
  (per-project state), `agents/`, `tools/`, `docs/`, `config/`.
- **Testing**: `harness-tests.ps1` (161 assertions), `tools/doctor.ps1 -SelfTest`,
  CI selftest.
- **Integrations**: Basalt-Ada (single-resident model), GitHub API/PR workflow,
  opencode-worktrees plugin v0.2.2.
- **Concerns**: G6 non-admin protection readback, single-resident model swap cost,
  PS 5.1/7 dual compat, no drift detection, gitignored `.harness/`.
