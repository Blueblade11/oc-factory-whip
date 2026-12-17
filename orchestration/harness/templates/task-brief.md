# Task brief (dispatch template)

<!-- The orchestrator fills this in and passes it as the subagent prompt. -->
<!-- Subagent depth is 1: the brief must be fully self-contained. -->

You are working as the **{{ROLE}}** agent on task **{{TASK_ID}}** of project **{{PROJECT}}**.

## Task

- **Title:** {{TITLE}}
- **Description:** {{DESC}}
- **Expected outcome:** {{OUTCOME}}
- **Acceptance criteria:** {{ACCEPT}}
- **Files in scope:** {{FILES}}  ← do not modify files outside this list
- **Dependencies (already completed):** {{DEPS_SUMMARY}}
- **Priority:** {{PRIORITY}}
- **Structured context (if any):** {{CONTEXT_REF}} (path to CONTEXT.md / REQ-NNN ids; omit if none)

## Required reading (read these FIRST, before any other work)

<!-- Mandatory read-first contract (GSD-derived). List the files the subagent MUST
     read before acting: project context (CONTEXT.md), relevant source files, and
     the tests that cover them. Keep the list lean — only what this task needs;
     never whole-repo dumps. If a listed file is missing, report it rather than
     guessing. See docs/workflow/required-reading.md. -->

{{REQUIRED_READING}}

## Rules

1. Work only within the files in scope; report (do not fix) unrelated defects you find.
2. When implementation is complete, stop and report: what changed, why, files touched,
   how you exercised it, and any deviation from the acceptance criteria.
3. Never mark anything "verified" yourself — independent verification is a separate stage.
4. If blocked, stop and report the exact blocker instead of guessing.
5. Keep context lean: read only what this task needs; do not re-explore the whole project.
6. The linked GitHub issue's title must carry the task ID (`Tnnn: Category — Description`).

## Worktree isolation (isolated agents: implementer, general, build)

Isolated coding subagents run in their own git worktree + branch (opencode-worktrees
plugin, global config — no per-project setup). The plugin prepends your worktree
path, branch and base to this brief automatically.

- Use repo-root-relative paths (resolved inside your worktree); never absolute paths
  into the main checkout — edits and git commands targeting it are refused.
- Commit your work on your branch when done (stage only your files); the orchestrator
  reviews, merges and cleans up. Never merge into the main checkout yourself.
- Your worktree starts from the repo's default branch, NOT from the orchestrator's
  uncommitted changes; if the task depends on those, say so in your report.

## Reporting format

Return a concise report: CHANGED (files + summary), WHY, EXERCISED (commands/checks run),
DEVIATIONS, BLOCKER (if any).
