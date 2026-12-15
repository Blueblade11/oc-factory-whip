# Contributing

This repository is the canonical source of the global OpenCode execution
harness. Contributions change harness behaviour, so they follow the same
disciplined workflow the harness itself enforces.

## Ground rules

1. **One task, one branch, one worktree.** Coding work is dispatched to an
   isolated subagent (`implementer`/`general`/`build`) that gets its own git
   worktree and branch `worktree-<agent>-<id>`. Work only inside your
   worktree; the main checkout is off limits.
2. **Self-contained briefs.** Subagent depth is 1 — a subagent cannot spawn
   children. Everything needed must be in the brief (use
   `orchestration/harness/templates/task-brief.md`).
3. **Files in scope.** Touch only the files your task owns. Report (do not fix)
   unrelated defects you find.
4. **Never claim "verified".** Independent verification (stages 1–6) is a
   separate verifier's job. Report what you exercised and the outcomes.
5. **No secrets, no state, no models.** Never commit credentials, `.harness/`
   state, worktrees, caches, or model/runtime artefacts (see `.gitignore` and
   `docs/DECISIONS.md` D-006).

## Workflow

1. Read `docs/DECISIONS.md` (append-only) and the relevant docs before changing
   behaviour. Supersede decisions; never delete them.
2. Make the change in your worktree. Follow existing conventions; keep context
   lean; do not introduce dependencies or patterns without need.
3. Exercise the change as far as the environment allows and capture real
   output. For engine changes, run `orchestration/harness/harness-tests.ps1`
   (must stay 147/147). For install/config changes, run `tools/doctor.ps1`.
4. Commit on your branch, staging only your files:
   `git add <your files> && git commit -m "Txxx: <what & why>"`.
5. The orchestrator reviews the diff, runs relevant tests, merges approved
   work (`git merge --no-ff <branch>`), re-verifies, then cleans up
   (`git worktree remove <path>` && `git branch -d <branch>`). Unreviewed
   changes are never merged.

## Documentation

- Keep docs evidence-based: cite concrete files/sections; mark assumptions.
- Update `docs/DECISIONS.md` for architecture-level choices.
- Update `docs/reports/` with verification/migration evidence.
- Match the tone of existing docs: precise, tables/diagrams where useful, no
  marketing fluff.

## Issue discipline

See `docs/ISSUE_POLICY.md`. Classification, priority and closure follow the
global backlog policy; GitHub is the source of truth for backlog but is never a
hard dependency for local orchestration.

## Safety

Respect `SECURITY.md` and the Basalt-Ada hard rules (never kill the inference
server; one resident model; destructive git/shell stays behind the `ask` gate).