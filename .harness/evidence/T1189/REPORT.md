# T1189 — Owner-decision brief: eliminate the strict-check BEHIND 405 race

- **Task:** T1189 — deterministic owner-decision brief for enabling GitHub
  `allow_auto_merge` and/or `merge_group` on `Blueblade11/oc-factory-whip`.
- **Base:** `origin/main` @ `d6bbd2d` (isolated worktree `implementer-9ms7xt`).
- **Date:** 2026-12-31.
- **Scope:** read-only evidence and proposal only. **No GitHub setting,
  ruleset, branch protection, workflow, or repository file was modified; no
  push, PR, comment, or issue action was taken.**
- **Outcome:** recommendation is **Option B — `merge_group` trigger in
  `ci.yml` + a repository ruleset requiring the merge queue**. `allow_auto_merge`
  alone does **not** eliminate the BEHIND race. Exact owner-run change and
  deterministic rollback are in §4–§5.

---

## 1. Exact current state (read-only read-back, 2026-12-31 UTC)

### 1.1 Branch protection on `main`

`gh api repos/Blueblade11/oc-factory-whip/branches/main/protection`:

```json
{
  "required_status_checks": {
    "strict": true,
    "contexts": ["selftest"],
    "checks": [{ "context": "selftest", "app_id": 15368 }]
  },
  "required_pull_request_reviews": {
    "dismiss_stale_reviews": false,
    "require_code_owner_reviews": false,
    "require_last_push_approval": false,
    "required_approving_review_count": 0
  },
  "required_signatures": { "enabled": false },
  "enforce_admins": { "enabled": true },
  "required_linear_history": { "enabled": false },
  "allow_force_pushes": { "enabled": false },
  "allow_deletions": { "enabled": false },
  "block_creations": { "enabled": false },
  "required_conversation_resolution": { "enabled": true },
  "lock_branch": { "enabled": false },
  "allow_fork_syncing": { "enabled": false }
}
```

Key line: **`required_status_checks.strict = true`** with a single required
context `selftest` (GitHub Actions app_id 15368). This is the strict "Require
branches to be up to date before merging" setting that creates the race.

### 1.2 Repository merge settings

`gh api repos/Blueblade11/oc-factory-whip --jq '{...}'`:

| Setting | Current value |
|---|---|
| `allow_auto_merge` | **`false`** |
| `allow_update_branch` | `false` |
| `allow_squash_merge` | `true` |
| `allow_merge_commit` | `true` |
| `allow_rebase_merge` | `true` |
| `delete_branch_on_merge` | `false` |
| `default_branch` | `main` |

### 1.3 Rulesets

`gh api repos/Blueblade11/oc-factory-whip/rulesets` → **empty array** (no
repository rulesets; no merge queue configured). There is therefore **no
`merge_queue` rule** anywhere on `main`.

### 1.4 Workflow trigger

Only workflow: `.github/workflows/ci.yml` (`harness-ci`). Current triggers:

```yaml
on:
  pull_request:
  push:
    branches: [main]
```

There is **no `merge_group:` trigger**. Required check `selftest` is produced
by the `selftest` aggregator job (lines 381–406), which gates all parallel
jobs; a `merge_group` run would need this workflow to be triggered by the
`merge_group` event to report `selftest` on the queue's temporary ref.

### 1.5 Read-only note

The local `gh` session used for these read-backs reports `admin: true` on the
repo. Policy hard rule 4 forbids Oscar touching branch protection, rulesets,
or repo settings; **no write endpoint was called**.

---

## 2. The 405 race: diagnosis and arithmetic

### 2.1 Incident (T456 / PR #610, recorded in issue #625 and T494 merge-proof tests)

- `2026-12-24T03:59:36Z` — PR #577 merged to `main` (`fa362f0`).
- Between that moment and `04:01:22Z` — orchestrator's
  `PUT repos/.../pulls/610/merge` returned **HTTP 405
  `Required status check "selftest" is expected.`**
- `2026-12-24T04:01:22Z` — orchestrator **false-stamped** the merge (commented
  #574 closed / `event -Type merge` / `complete`) although #610 was still OPEN
  (106 s after #577 landed).
- `2026-12-24T04:01:32Z` — branch-update commit `15a7ee30` ("Merge branch
  'main' into worktree-implementer-t1yjlb"), 116 s after #577 landed.
- `2026-12-24T04:10:06Z` — #610 actually merged (`9521955`), i.e. **514 s
  (8 m 34 s)** after the branch update, and **~8 m 44 s** after the 405.

### 2.2 Mechanism

With `strict = true`, GitHub only accepts `selftest` as satisfying the required
check when it was run on a commit whose base is current. When `main` advances:

1. The PR becomes `BEHIND`.
2. The existing `selftest` run (on the old base) is no longer "expected" on the
   current base → the merge API answers 405, not a stale "mergeable" flag.
3. Any merge attempt whose **pre-merge read** (G5 `merge-readiness` /
   `mergeStateStatus=CLEAN`) ran before the other merge, and whose **PUT**
   lands after it, fails. This is a true time-of-check/time-of-use race: no
   tightening of the pre-check closes a window of width `W > 0`.
4. Recovery is not just retry: the branch must be updated (`gh pr update-branch`
   or push a merge of `main`), then `selftest` must re-run on the new head
   (~8.5 min observed).

The T494 guard (`tools/merge-proof.ps1`, issue #625) prevents the *secondary*
false-stamp damage (no `event -Type merge`/`complete`/issue close unless
`merged=true` + SHA proven), but it does **not** prevent the 405 or the 8.5 min
recovery cost.

### 2.3 Race arithmetic from measured merge cadence

Sample: last 30 merged PRs (2026-12-27 → 2026-12-31). `main` merge rate λ:

| Window | Merges | Span | λ | Mean gap |
|---|---:|---:|---:|---:|
| Active day 2026-12-31 (02:02:06Z → 13:17:55Z) | 24 | 40,549 s | 2.13 /h (1 / 1,690 s) | 1,690 s |
| Burst 2026-12-31 10:14:11Z → 13:17:55Z | 17 | 11,024 s | **5.55 /h (1 / 649 s)** | 689 s (median 571 s, min 188 s) |

Burst consecutive gaps: 188, 273, 332, 249, 571, 753, 356, 984, 2368, 909, 657,
364, 497, 559, 598, 1366 s — **3/16 ≤ 300 s, 10/16 ≤ 600 s**. During an
orchestrated swarm the merge process is Poisson-like at λ ≈ 5.55 /h, not
rare-event.

Collision probability per merge attempt for a check-to-PUT window `W`
(`P = 1 − e^(−λW)`):

| `W` | Burst λ = 5.55/h | Day λ = 2.13/h |
|---:|---:|---:|
| 15 s | 2.3 % | 0.9 % |
| 30 s | 4.5 % | 1.8 % |
| 60 s | 8.8 % | 3.5 % |
| 106 s (observed #577→false-stamp) | 15.1 % | 6.1 % |
| 120 s | 16.9 % | 6.9 % |
| 300 s | 37.0 % | 16.3 % |

Expected 405s over one 17-merge burst: **≈1.5 at W=60 s, ≈2.6 at W=106 s**.
The incident sits exactly on this curve: #577 landed 106 s before the failed
attempt, and the pre-check necessarily ran before #577 landed (otherwise the PR
would already have been `BEHIND`). Cost per hit: one 405 + one §2.1 recovery
(~514 s + CI rerun) *plus* exposure to the T456 false-stamp failure mode if the
API result is not asserted.

**Conclusion:** the race is not an edge case; at 17–24 merges/day and swarm
bursts of ≤ 10-minute spacing, ~1 in 7–11 merges at W ≈ 60 s is at risk.

---

## 3. Option comparison: `allow_auto_merge` vs `merge_group`

### Option A — enable repository `allow_auto_merge: true`

Benefit:
- One boolean, instant, no workflow change, no G7 path.
- Allows `gh pr merge --auto` / GraphQL `enablePullRequestAutoMerge`; GitHub
  performs the merge itself once requirements pass, so the orchestrator never
  holds a check→PUT window: **no 405 error and no PUT-race**.
- Respects all protection (no `--admin`); merge still only via GitHub, not a
  direct push.

Risks / limits:
- **Does not remove BEHIND.** GitHub's own documentation says the merge queue
  "provides the same benefits as Require branches to be up to date before
  merging, but does not require a pull request author to update their pull
  request branch and wait for status checks to finish" — auto-merge is not a
  branch updater. With `strict=true`, if `main` moves before GitHub merges, the
  PR simply stays armed and `BEHIND`; it still needs `update-branch` + CI rerun
  (the same 8.5 min recovery, minus the 405).
- Auto-merge can fire **asynchronously** later. If armed before G1 (board
  Completed), G4 (verifier report on disk), or G7 human review, GitHub merges
  on `selftest` alone — silently bypassing the human-layer gates. Arming must
  stay strictly after G1–G8 pre-merge checks, and the orchestrator must poll
  `Assert-MergeProof` before stamping merge/complete/close (T494 guard).
- **Policy wording conflict:** `docs/workflow/autonomous-merge-policy.md` hard
  rule 2 says never use "`--admin`, `--auto`-bypass, or any flag that bypasses
  checks". `--auto` does not bypass checks, but the wording is ambiguous and
  would require an owner-approved policy edit (a policy PR, human-merged per
  hard rule 6) before it could be used.
- `tools/shell-command-preflight.ps1` denies `gh pr merge*` and points at the
  PUT API path; the auto-merge path would need a sanctioned replacement
  (GraphQL or an amended rule) and `merge-proof` would need an "arm + await
  proof" mode.

### Option B — `merge_group` trigger + merge queue rule (recommended)

Benefit:
- **Eliminates the race by construction.** The queue builds a temporary
  `gh-readonly-queue/main/pr-N-...` merge commit on the latest base and runs
  required checks on it; when `selftest` passes, GitHub merges atomically.
  There is no manual `update-branch`, no stale-base PUT, and no 405.
- Matches the G5 policy goal ("up to date before merging") without the
  check→merge window.
- **No `--admin` and no policy hard-rule 2 conflict:** enqueueing is not a
  bypass flag; protection (`require-PR`, `enforce_admins`, `strict`,
  `required_conversation_resolution`) continues to apply, and direct pushes
  remain rejected.
- Works with hard rule 6 / G7: the `ci.yml` change goes through owner human
  review, exactly as the policy requires.
- Rollback is deleting one named ruleset; the classic protection object is
  untouched.

Risks / required changes:
- **`merge_group` workflow coverage is mandatory.** GitHub docs: without the
  `merge_group` trigger the required check is never reported on the queue ref
  and the PR is removed from the queue on timeout. The trigger plus the
  changed-path handling for `merge_group` must be merged to `main` **before**
  the queue rule is enabled.
- **Merge path change:** with the `merge_queue` rule active, a direct
  `PUT /pulls/{n}/merge` is rejected; the orchestrator must enqueue via
  GraphQL `enqueuePullRequest` and confirm asynchronously with
  `Assert-MergeProof` (the merge SHA is created by GitHub at queue dequeue).
  `tools/merge-proof.ps1` / `merge-readiness.ps1` need a follow-up task
  (new issue + board task per shift-left). Until that lands, only the owner
  merges.
- **G1–G8 impact:** G1 (board Completed) and G4/G7 (verifier, human review) are
  *not* enforced by the queue — the ruleset only enforces `selftest` + queue
  mechanics. The orchestrator must still run G1–G8 before enqueueing, and must
  not stamp merge/`complete` until `Assert-MergeProof` confirms the dequeue
  merge (T494 guard applies unchanged). G2 gains coverage on the merged result;
  G3 unchanged (PR diff); G5 satisfied by the queue; G6 spec/readback must add
  the ruleset read-back; G8 audit records the queue merge commit.
- **Ruleset API payload** (from the REST ruleset schema) uses the `merge_queue`
  rule; current repo has zero rulesets, so a new ruleset is additive and
  independently removable.
- Queue adds latency only when PRs pile up; `max_entries_to_merge: 1` with
  `grouping_strategy: ALLGREEN` keeps one PR per group (no batched merge
  ambiguity, consistent with current squash-merge gate evidence).

### Recommendation

**Option B.** Option A is a useful stopgap only if the owner wants a zero-file
change right now: it removes the *error* (405) and the false-stamp trigger,
but the BEHIND+update-branch loop and its 8.5 min cost remain whenever `main`
moves. Option B removes the race itself and keeps hard rules 2/4/6 intact.
If both are enabled, the merge queue takes precedence ("Allow auto-merge does
not apply to branches that require a merge queue").

---

## 4. Exact owner-approved settings change (proposed — NOT executed)

All steps are owner-only (repo settings/rulesets: policy hard rule 4; `.github/**`
is G7 human-review). Nothing below was run by this task.

### Step 0 — Owner decision record

Owner approves Option B (and optionally Option A). Record decision in
`.harness/DECISIONS.md` / board.

### Step 1 — `ci.yml` merge_group support (G7 human-reviewed PR, merged by owner FIRST)

`.github/workflows/ci.yml` is G7 approval-required; the PR modifying it needs
explicit human review/merge (hard rule 6) and must not use the autonomous
waiver. Exact diff (three changed-path blocks + trigger; no other behavior
changes):

```diff
--- a/.github/workflows/ci.yml
+++ b/.github/workflows/ci.yml
@@ -19,6 +19,7 @@ name: harness-ci
 
 on:
   pull_request:
+  merge_group:
   push:
     branches: [main]
 
@@ -54,6 +55,8 @@ jobs:
           if ('${{ github.event_name }}' -eq 'pull_request') {
             git fetch --no-tags origin ${{ github.base_ref }}
             $changed = @(git diff --name-only "origin/${{ github.base_ref }}...HEAD")
+          } elseif ('${{ github.event_name }}' -eq 'merge_group') {
+            $changed = @(git diff --name-only '${{ github.event.merge_group.base_sha }}...HEAD')
           } else {
             $before = '${{ github.event.before }}'
             if ($before -match '^0+$') {
@@ -132,6 +135,8 @@ jobs:
           if ('${{ github.event_name }}' -eq 'pull_request') {
             git fetch --no-tags origin ${{ github.base_ref }}
             $changed = @(git diff --name-only "origin/${{ github.base_ref }}...HEAD")
+          } elseif ('${{ github.event_name }}' -eq 'merge_group') {
+            $changed = @(git diff --name-only '${{ github.event.merge_group.base_sha }}...HEAD')
           } else {
             $before = '${{ github.event.before }}'
             if ($before -match '^0+$') { $changed = @(git ls-tree -r --name-only HEAD) }
@@ -360,6 +365,8 @@ jobs:
           if ('${{ github.event_name }}' -eq 'pull_request') {
             git fetch --no-tags origin ${{ github.base_ref }}
             $changed = @(git diff --name-only "origin/${{ github.base_ref }}...HEAD")
+          } elseif ('${{ github.event_name }}' -eq 'merge_group') {
+            $changed = @(git diff --name-only '${{ github.event.merge_group.base_sha }}...HEAD')
           } else {
             $before = '${{ github.event.before }}'
             if ($before -match '^0+$') { $changed = @(git ls-tree -r --name-only HEAD) }
```

Notes on the diff:
- All three jobs that compute changed paths (`changes`, `preflight` syntax
  guard, `targeted_tool_tests`) already check out with `fetch-depth: 0`, so the
  `base_sha` object is present; `merge_group` uses the payload's base/head
  SHAs, never `github.event.before` (empty on `merge_group`).
- Unknown `.ps1` paths still fail closed to the full run via
  `tools/select-ci-scope.ps1`.
- Concurrency needs **no change**: `cancel-in-progress` is
  `github.event_name == 'pull_request'` (false for `merge_group`), and the
  group's `github.event.pull_request.number` is empty on `merge_group`, so it
  falls back to the unique `github.run_id` — queue runs are never cancelled.
- `selftest` (required check) is reported by the same aggregator job on the
  `merge_group` run.

Owner verification after the PR merges:

```powershell
gh api repos/Blueblade11/oc-factory-whip/contents/.github/workflows/ci.yml `
  --jq '.content' | ForEach-Object { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($_)) } |
  Select-String -Pattern 'merge_group'
```

### Step 2 — Owner creates the merge-queue ruleset on `main`

Exact payload (`merge-queue-ruleset.json`, keep it outside the repo or attach
to the owner decision):

```json
{
  "name": "main-merge-queue",
  "target": "branch",
  "enforcement": "active",
  "bypass_actors": [],
  "conditions": {
    "ref_name": { "include": ["refs/heads/main"], "exclude": [] }
  },
  "rules": [
    {
      "type": "merge_queue",
      "parameters": {
        "merge_method": "SQUASH",
        "grouping_strategy": "ALLGREEN",
        "max_entries_to_build": 1,
        "max_entries_to_merge": 1,
        "min_entries_to_merge": 1,
        "min_entries_to_merge_wait_minutes": 0,
        "check_response_timeout_minutes": 60
      }
    }
  ]
}
```

Owner command (idempotent guard first, then create):

```powershell
# 0) confirm absent (must print [] before creating)
gh api repos/Blueblade11/oc-factory-whip/rulesets --jq '.[].name'
# 1) create
gh api --method POST repos/Blueblade11/oc-factory-whip/rulesets `
  --input merge-queue-ruleset.json | Out-File -Encoding utf8 ruleset-created.json
# 2) read back (must show enforcement=active, merge_queue, no bypass actors)
gh api repos/Blueblade11/oc-factory-whip/rulesets --jq '.[] | {id,name,enforcement,target}'
gh api repos/Blueblade11/oc-factory-whip/rules/branches/main
gh api repos/Blueblade11/oc-factory-whip/branches/main/protection `
  --jq '{strict:.required_status_checks.strict, contexts:.required_status_checks.contexts, conv:.required_conversation_resolution.enabled, admins:.enforce_admins.enabled}'
```

Expected: rulesets contains `main-merge-queue`; `/rules/branches/main`
contains both the classic-protection rules and `merge_queue`; classic
protection unchanged (`strict=true`, `contexts=[selftest]`,
`required_conversation_resolution=true`, `enforce_admins=true`).

### Step 3 — Orchestrator follow-up (separate issue + board task, shift-left)

Before the queue is used in automation:
1. `tools/merge-proof.ps1` / `merge-readiness.ps1`: replace `Invoke-VerifiedMerge`'s
   direct `PUT pulls/{n}/merge` with enqueue (`GraphQL enqueuePullRequest`,
   `expectedHeadOid` = current PR head) + `Assert-MergeProof` polling
   (`merged=true`, `mergeCommitSha` recorded) — no stamp until proven.
2. `docs/workflow/autonomous-merge-policy.md` + `docs/workflow/github-source-of-truth.md`:
   G5 becomes "enqueue only when PR is CLEAN and G1–G8 pre-merge gates pass";
   G6 read-back adds the rulesets endpoint; G8 records the queue merge commit.
3. `tools/shell-command-preflight.ps1`: add a sanctioned enqueue replacement
   (currently only the PUT API path is sanctioned).
4. Optionally update `docs/workflow/autonomous-merge-policy.md` hard rule 2
   wording if Option A is also enabled (`--auto` on an up-to-date, fully-gated
   PR is not a bypass).

*Ordering:* Step 1 → Step 2 → Step 3 can run in parallel only after Step 2's
`ci.yml` is on `main`; do not enable the queue rule before the `merge_group`
trigger is on `main`, or queued PRs will time out waiting for `selftest`.

---

## 5. Deterministic rollback

Settings-only changes; no branch, commit, workflow (Option B settings leg), or
task state is altered. Both paths are idempotent and verified by read-back.

### Option B rollback (merge queue)

```powershell
# 1) find the exact ruleset by name (do not delete other rulesets)
$rs = gh api repos/Blueblade11/oc-factory-whip/rulesets --jq '.[] | select(.name=="main-merge-queue") | .id'
if (-not $rs) { Write-Host 'main-merge-queue not present - nothing to roll back'; exit 0 }
# 2) delete ONLY that ruleset
gh api --method DELETE "repos/Blueblade11/oc-factory-whip/rulesets/$rs"
# 3) read back: must be empty; classic protection unchanged
gh api repos/Blueblade11/oc-factory-whip/rulesets --jq '.[].name'
gh api repos/Blueblade11/oc-factory-whip/rules/branches/main
gh api repos/Blueblade11/oc-factory-whip/branches/main/protection `
  --jq '{strict:.required_status_checks.strict, contexts:.required_status_checks.contexts, conv:.required_conversation_resolution.enabled, admins:.enforce_admins.enabled}'
```

- After the delete, the orchestrator's existing `PUT pulls/{n}/merge` path works
  again immediately (classic protection was never changed).
- The `merge_group:` trigger in `ci.yml` is inert without the ruleset; leave it
  (harmless; it only fires if a queue exists) or revert it via an owner-reviewed
  G7 PR. **Reverting `ci.yml` is not required to stop the queue behavior.**
- Rollback trigger: queued PR fails/removes due to missing `selftest` on
  `merge_group`, `check_response_timeout_minutes` expiry, or any G1–G8
  regression after enablement.

### Option A rollback (`allow_auto_merge`)

```powershell
gh api --method PATCH repos/Blueblade11/oc-factory-whip -F allow_auto_merge=false
gh api repos/Blueblade11/oc-factory-whip --jq '{allow_auto_merge, allow_update_branch, allow_squash_merge, allow_merge_commit, allow_rebase_merge}'
```

Expected: `allow_auto_merge=false` (matches current state); all other merge
settings unchanged. Disabling auto-merge does not revert any PR already merged.

### If both were enabled

Rollback order: delete `main-merge-queue` ruleset first (restores direct merge
path), then `allow_auto_merge=false`; re-read both endpoints.

---

## 6. Gate / policy compatibility matrix

| Gate / rule | Option A `allow_auto_merge` | Option B `merge_group` + queue |
|---|---|---|
| G1 board Completed | Enforced only by orchestrator discipline before arming; async merge can outrun board | Same discipline before enqueue; queue only re-runs CI |
| G2 tests PS7 `selftest` | Same workflow/check | Same check, now also run on merged queue head (stronger) |
| G3 diff scope | Unchanged (PR diff) | Unchanged (PR diff; G3 pre-enqueue) |
| G4 review/verifier report | Must be complete before arming | Must be complete before enqueue |
| G5 base currency | **Not fixed** — BEHIND still blocks; needs update-branch | **Fixed** — queue builds on latest base; no update-branch |
| G6 protection | Unchanged; no bypass | Classic protection unchanged + ruleset read-back added |
| G7 `.github/**` human review | No workflow change | `ci.yml` diff requires owner human review/merge |
| G8 audit | Record merge SHA after async confirm | Record queue merge SHA after `Assert-MergeProof` |
| `--admin` avoidance | Yes (uses GitHub merge) | Yes (queue respects protection; no bypass actors) |
| Hard rule 2 (`--auto` wording) | Needs policy clarification/edit | No policy amendment needed |
| D-246 (Issues = source of truth) | Merge can happen unobserved; must not sync status without proof | Enqueue/merge async; board status still only advanced from GitHub truth via `Assert-MergeProof` |
| Failure mode removed | 405 error removed; BEHIND/wait remains | 405 + BEHIND-wait + update-branch loop removed |
| Rollback | One PATCH flag | Delete one named ruleset |

---

## 7. Residual risks and follow-ups

- No live settings, ruleset, workflow, merge, or push was performed; the
  `ci.yml` diff and ruleset payload are proposals only and were not exercised
  against GitHub.
- The exact `merge_queue` ruleset API payload follows the current REST ruleset
  schema (`merge_queue` rule with those seven parameters); GitHub validates the
  payload on the owner's POST and the read-back in §4 Step 2 is the acceptance
  check.
- `allow_auto_merge` remains `false`; `allow_update_branch` remains `false`;
  branch protection and rulesets are untouched at commit time.
- Follow-up tasks (shift-left, to be filed by orchestrator): (1) adapt
  `merge-proof`/`merge-readiness` for queue enqueue + async proof; (2) policy
  docs G5/G6/G8 update; (3) `shell-command-preflight` sanctioned enqueue path.
- The T494 merge-proof guard (issue #625) remains mandatory under either
  option: it is what prevents the secondary false-stamp seen with the 405.
