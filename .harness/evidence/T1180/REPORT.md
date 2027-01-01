# T1180 — Deterministic audit of kept worktrees / `worktree-*` branches (swarm wave)

**Mode:** read-only. Nothing was deleted, pruned, pushed or commented. Cleanup commands are emitted in `cleanup-commands.txt` and are **owner-authorised only**.

**Snapshot:** `2026-12-31T07:11:12-07:00`, base `origin/main` = `d6bbd2dbf734b087740efe50a941e38c03ab3f6a`
(`snapshot-timestamp.txt`, `origin-main.sha`). Inputs: `worktrees.porcelain.txt`, `origin-worktree-branches.txt`, `branches.txt`.

> The swarm is live: an earlier capture at 06:14 had 314 worktrees / 218 origin `worktree-*` branches, the 07:11 refresh had 331 / 220. All counts below are for the 07:11 snapshot and drift as the wave runs. Re-check with `git worktree list --porcelain` and `git ls-remote origin 'refs/heads/worktree-*'` immediately before running any cleanup command.

## Method (deterministic, zero inference)

1. `git worktree list --porcelain` → registered worktree metadata (path, HEAD, branch, locked, detached).
2. `git ls-remote origin 'refs/heads/worktree-*'` → `worktree-*` branches that still exist on origin.
3. `git for-each-ref refs/heads` → local branch refs and their worktree paths.
4. Classification of each origin `worktree-*` branch (`analyze.ps1` → `classification.csv`):
   - **ACTIVE** — registered worktree, `locked opencode-worktrees:ses_*` (a live worker session holds it) → never touch.
   - **KEPT** — registered worktree, unlocked → kept from the swarm wave.
   - **ORPHANED** — no registered worktree in git's metadata, branch still present on origin.
   - `merged_into_main` — commit reachable from `refs/remotes/origin/main` (`git rev-list` membership).
   - `local_branch` / `sha_match` / `local_object` — local ref exists, matches origin sha, object present locally.
5. `git worktree prune --dry-run --verbose` → empty (`prune-dryrun.txt`): no stale registered entries git could prune.

**Limitation (isolation):** the worker was confined to its own worktree, so the filesystem under `F:/Opencode Projects/oc-factory-whip.worktrees/` could not be enumerated directly. Classification is therefore from git's registry only. `worktree-*` directories left on disk after their `.git` metadata was removed are not visible to git and are not enumerated here (they would be plain folders, not worktrees); the git-visible orphan signal is an origin `worktree-*` branch with no registered worktree (ORPHANED below).

## Summary (snapshot 07:11)

| class | count | meaning |
|---|---:|---|
| origin `refs/heads/worktree-*` | 220 | audited branches |
| ACTIVE (locked worktree) | 4 | live sessions; DO NOT TOUCH |
| KEPT (unlocked registered worktree) | 70 | 28 merged into origin/main, 42 unmerged |
| ORPHANED (no worktree metadata, branch on origin) | 146 | 105 merged into origin/main, 41 unmerged |
| registered worktrees (all branches) | 331 | includes 13 non-`worktree-*` named worktrees, 4 detached, 1 broken `t242-merge` entry |
| local `refs/heads/worktree-*` (all) | 426 | 313 with registered worktree, 113 local-only refs with no worktree |
| locked worktrees (all branches) | 31 | 4 on origin `worktree-*` (ACTIVE), rest on local-only branches |
| `git worktree prune --dry-run` candidates | 0 | no prunable metadata |

## Cleanup candidates

### A. ACTIVE — 4 (do not touch; locked)
`worktree-implementer-21dqj1`, `worktree-implementer-3e2m67`, `worktree-implementer-cklojp`, `worktree-implementer-v3bi5w`
(`candidates-active.csv`).

### B1. KEPT worktrees, branch already merged into origin/main — 28 (owner candidate removals)
`candidates-kept-merged.csv`; commands per item in `cleanup-commands.txt`:
`git worktree remove "<path>"` → `git branch -D <name>` → `git push origin --delete <name>`.

### B2. KEPT worktrees, unmerged work — 42 (REVIEW ONLY, no delete commands emitted)
`candidates-kept-unmerged.csv`. One of these has local branch sha ≠ origin sha (`worktree-implementer-0a2mx1`); all 42 are listed in `cleanup-commands.txt` as comments only.

Additional verified check on B1 (KEPT + merged): for the 9 items whose local branch sha differs from the origin sha, the local sha is **also** reachable from `origin/main` (verified against `git rev-list origin/main`), so the emitted `branch -D`/`push --delete` do not discard unmerged local work.

### C1. ORPHANED origin branches, already merged into origin/main — 105 (safe delete candidates)
No registered worktree, no local branch ref, commit reachable from `origin/main`.
`candidates-orphaned-merged.csv`; each has `git push origin --delete <name>` in `cleanup-commands.txt`.

### C2. ORPHANED origin branches, unmerged work — 41 (REVIEW ONLY, preserve)
`candidates-orphaned-unmerged.csv`: 26 have matching local branch, 10 have diverged local branch, 5 have no local branch ref. No delete command emitted.

## Anomalies flagged (owner review)

- **`t242-merge` broken metadata**: registered at `F:/Opencode Projects/oc-factory-whip/.git/worktrees/t242-merge` with `HEAD 0000000000000000000000000000000000000000`, no branch. `git worktree prune --dry-run` lists nothing; needs manual inspection of the admin entry (candidate command in `cleanup-commands.txt` §D).
- **Detached worktrees (4)**: `origin-main`, `origin-main/origin/worktree-implementer-abzyb0` (nested inside origin-main — suspicious nested worktree), `verifier-t1130`, `C:/Users/Blu/AppData/Local/Temp/t986-verify-scratch`. No branch attached; flagged in §D.
- **Local/origin sha divergence (20 branches)**: 9 in KEPT-merged (local sha also merged into origin/main → safe), 1 in KEPT-unmerged (`worktree-implementer-0a2mx1`), 10 in ORPHANED-unmerged. Examples: `worktree-implementer-zgxrm3` origin `1554674` vs local `025b79a`; `worktree-general-5ar8ab` origin `442f5c7` vs local `d5f4819`. Listed in `analysis-out.txt` tail and `candidates-*.csv` (`sha_match=False`).
- **13 non-`worktree-*` branch worktrees** (named kept worktrees for docs/integration/verify/feat) are out of scope for branch deletion; listed in `analysis-out.txt`.
- **113 local-only `worktree-*` branch refs** without a registered worktree (never pushed to origin): informational, not deletion candidates in this audit.

## Files

- `worktrees.porcelain.txt`, `origin-worktree-branches.txt`, `branches.txt` — raw snapshot inputs
- `analyze.ps1`, `gen-candidates.ps1` — deterministic scripts (re-runnable)
- `classification.csv` — per-branch classification (220 rows)
- `analysis-out.txt` — summary + anomaly lists
- `candidates-*.csv`, `cleanup-commands.txt` — candidate lists and owner-authorised command sheet
- `prune-dryrun.txt` (empty), `snapshot-timestamp.txt`, `origin-main.sha`
