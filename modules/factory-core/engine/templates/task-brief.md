# Task brief (dispatch template)

<!-- The orchestrator fills this in and passes it as the subagent prompt. -->
<!-- Subagent depth is read from experimental.subagent_depth in the active OpenCode config (default 1 when unset); the brief must be fully self-contained. -->

You are working as the **{{ROLE}}** agent on task **{{TASK_ID}}** of project **{{PROJECT}}**.

## Task

- **Title:** {{TITLE}}
- **Description:** {{DESC}}
- **Expected outcome:** {{OUTCOME}}
- **Acceptance criteria:** {{ACCEPT}}
- **Files in scope:** {{FILES}}  ← do not modify files outside this list
- **Dependencies (already completed):** {{DEPS_SUMMARY}}
- **Priority:** {{PRIORITY}}
- **Issue context (populated by Oscar at dispatch):** {{ISSUE_NUMBER}} · {{ISSUE_TITLE}} · {{ISSUE_CONTEXT}}
- **Child session ID (repair-resume):** {{SESSION_ID}}  ← on first dispatch leave empty and record the `sessionID` the `subagent` tool returns (task notes or `event -Type note`); fill it when this brief resumes a repair instead of dispatching fresh — see the repair-resume note below and the harness README "Repair-resume and severity routing".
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
6. Issue context is supplied above (`{{ISSUE_NUMBER}}`, `{{ISSUE_TITLE}}`,
   `{{ISSUE_CONTEXT}}`) and the linked GitHub issue's title carries the task ID
   (`Tnnn: Category - Description`). Do not call `gh issue*` yourself; report
   GitHub-relevant facts (status changes, blockers, evidence) to Oscar in your
   report and he updates the issue.
7. **GPU exclusivity (bench/serve on a shared host):** if this task starts a server or runs benchmarks on a host with a live production model server, the brief MUST state the exclusivity protocol - unload production via API only (`/v1/unload`; NEVER kill Basalt-Ada processes; if 409 `model_busy`, STOP and wait for an owner-granted exclusive window), confirm VRAM free (`nvidia-smi`), bench exclusively, restore (`/v1/load`). Two engines cannot share one GPU for same-model loads; concurrent runs invalidate A/B timings. See `docs/workflow/bench-gpu-exclusivity.md`.
8. Dispatch model selection (owner 2026-12-18): if you spawn a child subagent
   (depth 2 - one level only), run `tools/worker-model-select.ps1 -Depth 2` and
   pass `selected_model` as the child's `model`; on a rate limit (429/quota) or
   model/provider failure swap to the next `fallback_chain` entry and retry the
   same brief. Depth-1 models are selected by the orchestrator.

<!-- Repair-resume (orchestrator-side; full protocol: harness README "Repair-resume and
     severity routing"). Record the implementer child `sessionID` at dispatch (task notes
     or `event -Type note` — no engine schema change). On a blocker/major verify-fail,
     resume that child session with the defect list instead of a fresh dispatch; fall back
     to fresh dispatch when resumption is unavailable (different parent session, child
     compacted/evicted or otherwise unusable). Every repair — resumed or fresh — consumes
     the SAME attempt budget and is journalled as a fail/reopen cycle; the worktree branch
     is kept until the repair completes. Resumption reuses the child's prompt prefix (KV-
     cache benefit); a compacted/evicted child pays a full re-read. -->

## Worktree isolation (isolated agents: implementer, general, build)

Isolated coding subagents run in their own git worktree + branch (opencode-worktrees
plugin, global config — no per-project setup). The plugin prepends your worktree
path, branch and base to this brief automatically.

- Use repo-root-relative paths (resolved inside your worktree); never absolute paths
  into the main checkout — edits and git commands targeting it are refused.
- Evidence goes in the canonical worktree-relative root .harness/evidence/<TASK_ID>/
  (resolved inside your worktree). Do NOT write evidence to an absolute main-checkout
  path; the impl-done/merge lifecycle auto-collects it into the main checkout.
- Commit your work on your branch when done (stage only your files); the orchestrator
  reviews, merges and cleans up. Never merge into the main checkout yourself.
- Your worktree starts from the repo's default branch, NOT from the orchestrator's
  uncommitted changes; if the task depends on those, say so in your report.

## Reporting format

Before handoff, run a self-diff check in your worktree (`git status --porcelain` +
`git diff`), confirm only the in-scope files changed, stage only those files on your
branch, and record the check in your report.

Return a concise report: CHANGED (files + summary; must match the self-diff check), WHY,
EXERCISED (commands/checks run), DEVIATIONS, BLOCKER (if any), SELF-DIFF (clean / what
the diff contains).
