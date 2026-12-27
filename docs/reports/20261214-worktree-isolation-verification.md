# Worktree isolation — implementation & verification record

Date: 2026-12-14 · Agent: Oscar (orchestrator) · Status: VERIFIED end-to-end

## Change

Global config `C:\Users\<user>\.config\opencode\opencode.json` (backup: `opencode.json.pre-worktrees.bak`):

```json
"plugins": [
  "-opencode.provider.ollama",
  { "package": "github:KelpHect/opencode-worktrees#v0.2.2",
    "options": { "isolatedAgents": ["implementer", "general", "build"] } }
]
```

Docs updated (no behaviour change): `AGENTS.md` harness section,
`orchestration\harness\README.md` ("Worktree isolation for coding subagents"),
`orchestration\harness\templates\task-brief.md` (isolation note).
Vendored source (reference only): `orchestration\vendor\opencode-worktrees` @ v0.2.2.

## Compatibility audit (pre-install)

OpenCode 2.5.1 vs plugin (tested on 2.0.30): verified against `@opencode/plugin@2.5.1`
and `@opencode/schema@2.5.1` type definitions — `Plugin.define`, `tool.hook
(execute.before/after)`, `permission.hook(evaluate)`, `shell.hook(create.before)`,
`session.hook(context/compaction)`, `session.get/create/move`, `skill.transform`,
`worktree.transform` + `Worktree.OperationError`, `event.subscribe`, `storage.*`,
`session.location.directory`, `session.execution.{started,succeeded,failed,interrupted}`
all present. Compatible.

## Classification

Isolated (modify project files): `implementer`, `general`, `build`.
Not isolated: `orchestrator` (primary), `plan`/`explore` (read-only),
`verifier` (analysis; writes confined to `.harness/evidence/`; must verify live state),
`documenter` (maintains `.harness/` records in place; fresh worktrees would strand them).

## Practical verification (test repo: %TEMP%\opencode\wt-verify\repo, no remote → local-HEAD base)

1. Two `general` subagents dispatched concurrently → distinct worktrees
   (`general-hyoebq`, `general-fisj0b`) and branches (`worktree-general-*`), both
   based on HEAD@1586660 (initial commit). PASS
2. Independent edits: alpha.txt committed only in A's worktree, beta.txt only in
   B's; main checkout files untouched. PASS
3. Oscar's working directory preserved: uncommitted `M README.md` baseline and
   branch `main`@1586660 untouched throughout all subagent runs. PASS
4. Completed work retained: both worktrees + branches kept for review after
   clean finish (1 commit ahead each). PASS
5. Empty worktree: no-op agent → worktree deregistered + branch deleted
   automatically; empty directory left behind (documented Windows handle
   behaviour; plugin retries, sweeps at next server start). PASS (with note)
6. Failure: agent interrupted (API `session.interrupt`) mid-run after committing
   → worktree + branch KEPT with commit f156ac6; no work loss. PASS
7. Integration: diffs reviewed (`git diff base..branch`), `git merge --no-ff`
   both branches into main (no conflicts), main checkout verified (both changes
   present, baseline intact), merged worktrees removed + branches `-d` deleted.
   PASS (dir deletion of merged worktrees also hit the Windows handle hold;
   deregistration + branch deletion succeeded)
8. Plugin hot-loaded via config watch (no service restart); bundled
   `worktree-isolation` skill registered automatically. PASS

## Known limitations (from plugin docs, observed or inherent)

- Branch naming fixed: `worktree-<agent>-<rand6>` — does not embed task/issue ids
  (task identity travels via subagent `description` + plugin status lines).
- Worktrees start from origin's default branch (or local HEAD without remote),
  NOT from the orchestrator's uncommitted working tree.
- Windows: empty/leftover worktree directories can persist until server restart
  (server holds handles); git-level deregistration still succeeds.
- Enforcement is pattern-based (common main-checkout reach paths only).
- Non-git directory → isolation fails with a clear error (use non-isolated agent).

## Not verified / out of scope this run

- `.worktreeinclude` copy behaviour (not exercised).
- `verifier`/`documenter` isolation (deliberately excluded, see classification).
- Plugin's own unit tests (bun not installed on this machine).