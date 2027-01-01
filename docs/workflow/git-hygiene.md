# Git hygiene: worktrees, branches, stashes and diverged main

Non-destructive procedure for keeping a local checkout healthy (T338, issue
#278). The audit tool only reports; every cleanup step below is a separate,
owner-authorized action.

## Audit first

```powershell
pwsh tools/git-hygiene-audit.ps1                    # human report
pwsh tools/git-hygiene-audit.ps1 -Json              # machine-readable
pwsh tools/git-hygiene-audit.ps1 -Root D:\repo -Verbose
```

The audit is read-only: no fetch, no prune, no ref update, no index write
(`GIT_OPTIONAL_LOCKS=0`). It inventories worktrees, local branches, stashes and
the primary branch's divergence from `origin/<primary>` and classifies each
item:

| Class | Meaning | Action |
|---|---|---|
| KEEP | active or authoritative (primary checkout, checked-out branch, in-sync main) | none |
| REVIEW | a decision is needed (unpushed commits, dirty tree, locked worktree, stash, unmerged branch, divergence) | inspect, then decide |
| CLEANABLE | no unique work is at risk | run the suggested command only after authorization |

Verdicts are only as fresh as the last fetch - the audit never fetches. Run
`git fetch --all --prune` first when behind/merged counts matter.

## Rules

1. Any destructive command needs explicit owner authorization. Suggested
   commands in the report are advisory text; the tool never executes them.
2. Non-destructive by design (refuse rather than lose work), no extra approval:
   `git worktree prune`, `git worktree remove <clean finished worktree>`,
   `git branch -d <merged branch>`, `git merge --ff-only origin/main`.
3. Never without explicit owner approval: `git branch -D`,
   `git reset --hard`, `git clean -fd`, `git worktree remove --force`,
   `git stash drop` / `clear`, `git push --force`.
4. Stashes are kept until reviewed (`git stash show -p stash@{n}` first).
5. Reconcile main by preserving local commits: merge or rebase onto
   `origin/main`. Never reset local main to `origin/main`.

## Cleanup procedure

### Worktrees

- CLEANABLE: confirm no agent or session uses the path, then
  `git worktree remove "<path>"`. Delete the branch only when the report
  suggested `git branch -d` (merged).
- prunable: `git worktree prune` removes stale administrative entries only.
- locked: REVIEW. Inspect the reason in `git worktree list --porcelain`;
  `git worktree unlock "<path>"` only when certain it is unused.
- REVIEW (dirty / unpushed / detached): commit or push the work first, or keep
  the worktree.

### Branches

- `git branch -d <name>` only for merged branches. `-d` refuses unmerged work
  by design - that refusal is the safety net; do not bypass it with `-D`.
- Unpushed: push the branch or keep it.
- No remote counterpart and unmerged: inspect `git log --oneline main..<name>`;
  push if the work should be kept, otherwise the owner decides.

### Stashes

- Review each: `git stash show -p stash@{n}`.
- If still wanted, apply it or `git stash branch <name> stash@{n}`; drop only
  after review and approval.

### Diverged main

- Behind only: `git merge --ff-only origin/main`.
- Ahead only: push the local commits (or move them to a branch).
- Diverged: `git log --oneline --left-right origin/main...main`, then
  `git merge origin/main` (or `git rebase origin/main` after saving a backup
  branch). Resolve conflicts normally; never `git reset --hard`.

## Optional local pre-commit syntax guard

For an opt-in, clone-local `.git/hooks/pre-commit` that runs the full-tree
PowerShell syntax guard before each commit, see
[`docs/workflow/local-pre-commit-syntax-guard.md`](local-pre-commit-syntax-guard.md)
(T372/#459). No hook is installed or committed under `.github` (G7).

## Tests

`pwsh tools/git-hygiene-audit-tests.ps1` runs hermetic TEMP fixtures on
PowerShell 7 and asserts classifications, JSON validity, zero mutations
and that no destructive flag is ever suggested.
