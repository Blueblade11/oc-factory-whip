# CONTEXT template (structured context artifact) — OPTIONAL

<!-- Adapted from GSD Core (open-gsd/gsd-core) discuss-phase context.md; opt-in only. -->
<!-- Use when a project/task needs structured discussion/requirement capture before dispatch. -->
<!-- Optional: reuse `.harness/DECISIONS.md` by pointer rather than duplicating decisions. -->
<!-- Optional requirement IDs: task acceptance criteria and GitHub issue bodies may carry `REQ-NNN` ids, -->
<!-- referenced in tasks.json notes. No engine schema change. -->
<!-- Optional `spec_lock` note: when a PRD/acceptance doc exists, treat its requirements as locked. -->

Copy this template to `<project>\.harness\CONTEXT.md` (or `evidence\<TASK>\CONTEXT.md` for a single task),
fill the six blocks, then reference it from task briefs.

<domain>
<!-- What area/feature/phase this context covers. Scope boundaries. -->
</domain>

<decisions>
<!-- Numbered D-NN decisions. Format: D-NN: <decision> — reversibility: <reversible|irreversible>, rationale: <why>. -->
<!-- D-01: Use X — reversibility: reversible, rationale: ... -->
</decisions>

<canonical_refs>
<!-- MANDATORY: full relative paths to authoritative sources (specs, ADRs, code). -->
<!-- e.g. docs/specs/foo.md; src/module/Bar.cs -->
</canonical_refs>

<code_context>
<!-- Relevant existing code, patterns, constraints found in the repo. -->
</code_context>

<specifics>
<!-- Concrete requirements, edge cases, examples, acceptance specifics. -->
</specifics>

<deferred>
<!-- Out-of-scope items explicitly deferred (with reason / future task). -->
</deferred>