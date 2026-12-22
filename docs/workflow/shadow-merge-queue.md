# Shadow integration queue

`modules/factory-tools/tools/shadow-merge-queue.ps1` (installed as
`tools/shadow-merge-queue.ps1`) pre-merges admitted PR branches locally
**before** the orchestrator's serial PR merge step (T319 / issue #375;
follow-through on T305 / #349 and T306 / #351; design Option Q3 in
`.harness/evidence/T306/SWARM-ARCHITECTURE-DESIGN.md` §3.3 and §5.2 step 3).

## Why

Integration is the bottleneck, not worker capacity (#349): every accepted
merge moves `main` and invalidates every in-flight branch, so conflicts and
broken integrations are discovered one PR at a time inside the serial merge
lane. The shadow queue runs the next K admitted branches through a throwaway
integration branch first, so a conflict or a failing check is visible before a
single real merge is spent.

## What it does

For each run the helper:

1. resolves `-BaseRef` and every `-Branches` entry to a commit (all must
   exist; nothing is fetched);
2. creates a detached temporary git worktree at the base commit;
3. merges the branches in the given order (`--no-ff`), recording per branch
   whether it pre-merged or conflicted. A conflicting branch is ejected and the
   rest of the queue is still tried, so one run shows every branch's status;
   conflict paths are reported;
4. optionally runs `-CheckCommand` inside the shadow worktree (the integrated
   tree) and records its exit code;
5. emits a deterministic report (merge order, conflicts, check result,
   recommendation) and removes the worktree.

## What it never does

- It never pushes, and it never merges, closes or approves a real PR.
- It never changes branch protection or any merge-authority gate.
- It never fetches (run `git fetch` first if the refs must be current).
- It never writes to the source working tree or its refs: the merges happen in
  a detached temp worktree that is removed afterwards, so `git for-each-ref`,
  `git worktree list` and `git status` are unchanged.

It is a pre-flight aid, not a gate: G1-G8 and the
`merge-admission` / `merge-readiness` records still decide every real merge
(`docs/workflow/autonomous-merge-policy.md`).

## Usage

```powershell
# pre-flight the next K admitted branches in dependency order
pwsh tools/shadow-merge-queue.ps1 -Branches worktree-a,worktree-b

# with the affected checks and a persisted JSON report
pwsh tools/shadow-merge-queue.ps1 -Branches worktree-a,worktree-b `
    -CheckCommand 'pwsh -NoProfile -File tools/module-layout-tests.ps1' `
    -Json -ReportPath .harness/evidence/T319/sample-report.json
```

| Parameter | Default | Meaning |
| --- | --- | --- |
| `-Branches` | (required) | Branch names or any commit-ish, in intended merge order. Comma-separated or an array. |
| `-BaseRef` | `origin/main` | Integration base. |
| `-RepoPath` | `.` | Repository to read refs from. |
| `-CheckCommand` | none | PowerShell command run in the shadow worktree after the pre-merges. Exit 0 = pass. |
| `-Json` | off | Emit JSON instead of text. |
| `-ReportPath` | none | Also write the JSON report to this file. |
| `-KeepShadow` | off | Keep the temp worktree (debugging); its path is printed to stderr and the caller must remove it with `git worktree remove --force <path>`. |

## Report

JSON fields (text output renders the same facts):

| Field | Meaning |
| --- | --- |
| `base_ref`, `base_commit` | Base that was integrated onto. |
| `branches[]` | Per input branch: `order`, `name`, `tip`, `status` (`merged`, `already-merged`, `conflict`), `merge_commit`, `conflicts[]`, `detail`. |
| `merge_order` | Branches that pre-merged, in integration order. |
| `conflicts[]` | Per conflicted branch: `branch`, `paths[]`, `detail`. |
| `check` | `ran`, `command`, `exit_code`, `status` (`passed`/`failed`/`skipped`), `output` (last 40 lines). |
| `validation` | `merged_tips_reachable`, `worktree_clean` - fast post-merge integrity checks. |
| `shadow_head` | Final shadow commit (base when nothing merged). |
| `recommendation` | `merge` or `do-not-merge`. |
| `reason` | Why the recommendation was made. |

Determinism: the shadow merge commits use a fixed identity and fixed
author/committer dates, so the same repo state and branch order produce the
same report bytes. `-CheckCommand` output is only as deterministic as the
command itself.

Text example:

```
shadow-merge-queue: base origin/main @ 1a2b3c4
  1. MERGED         worktree-a @ 1111111 -> 2222222
  2. CONFLICT       worktree-b @ 3333333: shared/probes.txt
check: skipped (no -CheckCommand, or nothing pre-merged)
merge order: worktree-a
recommendation: do-not-merge - 1 branch(es) did not pre-merge cleanly: worktree-b
```

## How the orchestrator uses it

1. Every queued PR already has an ACCEPT `merge-admission` record.
2. Order the queue by dependency, then conflict risk (hot files last), then
   priority.
3. Run the shadow queue over the next K entries (optionally with the affected
   check).
4. `recommendation: merge` - merge the real PRs through the PR API in
   `merge_order`, re-checking G5 for each head PR immediately before its merge.
5. `recommendation: do-not-merge` - eject the conflicting entry, rebase it at
   admission and rerun the shadow; never merge a PR that failed the shadow.
6. `main` must not move between the shadow run and the merges. Re-run the
   shadow after any merge or rebase: keep batches short.

## Limits

- Checks run twice (shadow plus the required CI) unless CI artifacts are
  reused.
- The base is whatever the refs say at run time; the helper does not fetch, and
  a stale base makes the report stale.
- The check runs once on the batch head, not per branch, so a failure needs a
  bisect of the batch.
- Detection only: conflicts are reported, never auto-resolved.
- The check runs synchronously with no timeout.
- One integrator: concurrent runs create separate temp worktrees but share the
  object database and the moving base, so serialise them.

## Tests

`modules/factory-tools/tools/shadow-merge-queue-tests.ps1` is hermetic: it
builds throwaway git repos in TEMP (no network, no remote, no real PR) and
covers clean pre-merges, deterministic reports, conflict pairs (both orders),
eject-and-continue, already-merged entries, check pass/fail/skip and output
capture, usage errors, `-ReportPath`, `-KeepShadow`, and that the source repo's
refs, worktrees and status are untouched. Run it with either edition:

```powershell
pwsh -NoProfile -File modules/factory-tools/tools/shadow-merge-queue-tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/shadow-merge-queue-tests.ps1
```
