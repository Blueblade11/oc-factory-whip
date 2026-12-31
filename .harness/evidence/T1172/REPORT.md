# T1172 — Why required check `selftest` reports "Required status check selftest is expected" (HTTP 405) while `gh pr checks` shows `selftest pass`

- Task: T1172 (investigation; read-only GitHub API, no push/PR/comment)
- Repo: `Blueblade11/oc-factory-whip`
- Captured (UTC): 2026-12-31T14:15:52Z (live reads; main tip `20a28d3d78e25eecc7d60d234a7cef4893069686`)
- Worktree/branch: `worktree-implementer-1oksep` (base `d6bbd2db`)

## Verdict

**(d) strict `BEHIND` propagation.** Branch protection on `main` has `strict = true`
("Require branches to be up to date before merging") and requires the check
`selftest` pinned to app id `15368` (github-actions), `enforce_admins = true`.
After `main` advanced (2026-12-31T13:17:54Z, merge of #1210 → `20a28d3d`), every
open PR head was left behind the base. Under strict mode GitHub's merge API
returns HTTP 405 `Required status check "selftest" is expected.` for a behind
head **even though a green `selftest` check-run exists on the exact head SHA**.
`gh pr checks` and `statusCheckRollup` read only head-commit check runs and do
not surface `BEHIND`, so they keep printing `selftest pass`.

Ruled out:

| Candidate | Verdict | Evidence |
|---|---|---|
| (a) stale `gh pr checks` from an older run | **No** | `statusCheckRollup` commit oid == PR `headRefOid` for 38/38 open PRs; the single `selftest` CheckRun on each head SHA is `completed/success` (or `failure`) with `head_sha == headRefOid` (see `open-prs-statuscheckrollup.json`, `pr-1156.json`, `pr-1192.json`). The pass is on the current head, not an older SHA. |
| (b) `app_id` mismatch | **No** | Required: `{app_id: 15368, context: "selftest"}`. Actual `selftest` check-run: `app.id = 15368`, `app.slug = github-actions` on both PRs. Every Actions job run in the snapshot has `app.id 15368`; only GitGuardian is `46505`. |
| (c) `context` name mismatch | **No** | Required context `selftest` == check-run `name: "selftest"` (the `selftest` aggregator job in `.github/workflows/ci.yml`, job id/name `selftest`, runs on `pull_request` — an eligible event per GitHub docs). |
| (d) strict `BEHIND` propagation | **Yes** | All 38 open PRs are `mergeStateStatus = BEHIND` (GraphQL) / `mergeable_state = behind` (REST) with `mergeable = MERGEABLE`; 28 of them have `selftest` completed/success on the exact head SHA — the exact symptom population ("gh pr checks shows selftest pass" yet merge 405s). |

Red herring: the combined commit-status API returns `state = pending, total_count = 0`
for these head SHAs. That is normal for Actions check-runs (Actions publishes
check runs, not commit statuses; either satisfies required checks) and is not a
blocker (GitHub docs; see also external corroboration below).

## Evidence

### 1. Branch protection / required check configuration

`GET /repos/Blueblade11/oc-factory-whip/branches/main/protection`
(saved in `repo-protection-and-main-timeline.json`):

```json
"required_status_checks": {
  "strict": true,
  "contexts": ["selftest"],
  "checks": [{ "app_id": 15368, "context": "selftest" }]
},
"enforce_admins": true
```

### 2. PR #1156 (worktree-implementer-3a7d3b)

| Field | Value |
|---|---|
| `headRefOid` | `081f6b8f843d379f36774980aaa197c9516e544c` |
| `base.sha` (merge base on main) | `d6bbd2dbf734b087740efe50a941e38c03ab3f6a` (main tip 12:55:09Z) |
| `mergeable` / `mergeable_state` | `true` / `behind` (REST), `MERGEABLE` / `BEHIND` (GraphQL) |
| `merge_commit_sha` (test merge) | `8c44ed2b8398ef7d85b8d80730609b1bf785c5a8` → `check-runs total_count = 0` |
| `selftest` check-run on head | `name selftest`, `status completed`, `conclusion success`, `head_sha 081f6b8f84…`, `app.id 15368`, `app.slug github-actions`, `started_at 13:05:22Z`, `completed_at 13:05:25Z`, `check_suite 52968842309` (run `pull_request`, created 12:58:32Z, updated 13:05:26Z) |
| combined status | `state pending, total_count 0, statuses []` |
| `gh pr checks 1156` | `selftest pass 3s` (rollup state `SUCCESS`) |

Timeline: head pushed 12:58:28Z → CI run created 12:58:32Z → `selftest` success
13:05:25Z (base then `d6bbd2d`, PR was CLEAN) → main advances to `20a28d3d` at
13:17:54Z (merge of #1210) → PR is now BEHIND while its `selftest` check-run on
`081f6b8f` is still green.

### 3. PR #1192 (worktree-general-mnm6eo)

| Field | Value |
|---|---|
| `headRefOid` | `4f3c706cd4eb81ec9ec6e28f1901ebb90ff6375d` |
| `base.sha` | `d6bbd2dbf734b087740efe50a941e38c03ab3f6a` |
| `mergeable` / `mergeable_state` | `true` / `behind` (REST), `MERGEABLE` / `BEHIND` (GraphQL) |
| `merge_commit_sha` | `4c1701660625d43c828d3af76ee7793c9a103e54` → `check-runs total_count = 0` |
| `selftest` check-run on head | `completed`, `conclusion success`, `head_sha 4f3c706cd4…`, `app.id 15368`, `app.slug github-actions`, `completed_at 13:04:06Z` |
| combined status | `state pending, total_count 0, statuses []` |
| `gh pr checks 1192` | `selftest pass 3s` (rollup state `SUCCESS`) |

### 4. Population snapshot (all open PRs, GraphQL)

`open-prs-statuscheckrollup.json`: 38 open PRs —
- 38/38 `mergeStateStatus = BEHIND`, `mergeable = MERGEABLE`
- 38/38 rollup commit oid == PR `headRefOid` (no stale rollup)
- 38/38 have exactly 1 `selftest` CheckRun on the exact head SHA: **28 SUCCESS**, 10 FAILURE
- 28 PRs therefore exhibit the reported symptom (green `selftest` on exact head, merge
  blocked); the failing 10 are genuine CI failures, a separate case.

Note on API caching: the first REST read of #1156 in this session returned
`mergeable_state: "clean"` while a read moments later (and GraphQL) returned
`BEHIND`. Mergeability is computed asynchronously; any pre-merge check must be
re-evaluated fresh, never from a cached/earlier field.

### 5. Mechanism and external corroboration

- GitHub docs, "Troubleshooting required status checks": if branch protection
  requires the branch to be up to date, "merge or rebase the base branch into
  your branch"; required checks must pass on the latest commit SHA; when the
  test merge commit has no status, the head commit's checks are what must pass;
  combined statuses/check-runs with the same name would both have to pass
  (there is no `selftest` commit status here — only a check-run).
- GitHub's 405 wording does not say "out of date". Corroboration (public issue
  `bitrix24/b24ui#353`): "`Required status check "ci" is expected` is also what
  GitHub returns when the branch is behind its base and the ruleset requires
  branches to be up to date. It does not say 'out of date'; it says the check is
  expected, while a green check for that exact head SHA sits right there."
  It also notes the combined status API `total_count: 0` for such commits "is
  expected and harmless — the workflow publishes a check run, not a commit
  status".
- `.github/workflows/ci.yml`: the `selftest` job is the required aggregator;
  workflow triggers on `pull_request` (eligible event), so the check is
  legitimately reported on the head SHA.

### 6. Why the merge was attempted at all (gap in current tooling)

- `tools/merge-readiness.ps1` already has `Gate 'G5 clean' (mergeStateStatus -eq 'CLEAN')`
  and a G6 rollup gate, but the rollup gate accepts `SUCCESS` without pinning
  `app_id` or the exact head SHA, and does not surface `BEHIND` itself (G5 does).
- `tools/merge-proof.ps1` `Invoke-VerifiedMerge` calls
  `PUT repos/<repo>/pulls/<n>/merge` with no pre-flight, and on a non-zero exit
  only reports `merge-api-failed` with the raw 405 text — which reads like a CI
  problem ("Required status check selftest is expected") when the real cause is
  BEHIND.
- `gh pr checks` exit code / output reflects only head-commit check runs, so it
  cannot be used as a mergeability signal under strict protection.

## Deterministic merge-readiness rule (zero-inference, fail-closed)

Implementable as-is: `.harness/evidence/T1172/merge-readiness-rule.ps1`
(`-SelfTest` = 10 offline assertions, all PASS; live mode `-Pr N` returns exit 0
PASS / 1 FAIL / 2 UPDATE_REQUIRED).

Rule — evaluate immediately before calling the merge API, from fresh API reads
(never cached values):

1. Fresh GraphQL on the PR: `state`, `mergeable`, `mergeStateStatus`, `headRefOid` (H).
   Require `state = OPEN`, `mergeable = MERGEABLE`, `mergeStateStatus = CLEAN`.
   If `mergeStateStatus = BEHIND` → **UPDATE_REQUIRED**: do not call merge; merge
   `origin/main` into the head (or `PUT /pulls/N/update-branch` with
   `expected_head_sha = H`), wait for the NEW head SHA to get its own `selftest`
   run, then re-evaluate. Any other non-CLEAN value → FAIL.
2. List check-runs for the **exact head SHA H**:
   `GET /repos/{owner}/{repo}/commits/{H}/check-runs?filter=all&per_page=100`.
   Keep runs with `name == "selftest"` AND `app.id == 15368`. Require ≥ 1 run;
   take the newest by `completed_at`/`started_at`/`id`; require
   `head_sha == H`, `status == "completed"`, `conclusion == "success"`.
   No run from app 15368 → FAIL (name reported by another app, or still expected).
3. The combined commit-status list may be empty/`pending` (`total_count 0`) — not
   a blocker. A same-named commit status, if ever present, must also pass.
4. Re-read `headRefOid`; it must still equal H (head may have moved mid-check);
   otherwise restart at step 1.
5. Only then `PUT /repos/{owner}/{repo}/pulls/{n}/merge`.
6. If the merge API still returns 405, classify with `Resolve-Merge405Reason`:
   - `Required status check "<ctx>" is expected` + current `mergeStateStatus = BEHIND`
     → cause `BEHIND` (update branch, do not retry the merge);
   - same message + `CLEAN` → `CHECK_NOT_REPORTED_ON_HEAD` (wait for the check);
   - message mentions not-up-to-date/behind → `BEHIND`; otherwise `UNKNOWN`
     (inspect raw output, never blind-retry).

`gh pr checks` / `statusCheckRollup` showing `selftest pass` is never sufficient
evidence of mergeability; it only proves head-SHA check runs, not `CLEAN`.

## Follow-ups (out of T1172 scope; T1172 writes only `.harness/evidence/T1172/`)

1. Wire the exact-head `selftest` (app 15368, `head_sha == headRefOid`, completed/success)
   gate and the 405 classifier into `modules/factory-tools/tools/merge-readiness.ps1`
   (strengthen G6) and call the pre-flight from `Invoke-VerifiedMerge`
   (`modules/factory-tools/tools/merge-proof.ps1`) so a behind PR fails as
   UPDATE_REQUIRED instead of a misleading merge-api 405.
2. Surface `mergeStateStatus` (BEHIND) wherever dispatch/merge-queue decides to
   merge; all 38 open PRs are BEHIND after a single main advance, so batching
   merges without re-updating branches will systematically hit this.
3. On the 10 open PRs with `selftest = FAILURE` on the exact head, triage as
   genuine CI failures (separate from this 405 class).

## Files in this evidence folder

| File | Content |
|---|---|
| `REPORT.md` | this report |
| `pr-1156.json` | PR #1156 snapshot: head/base sha, mergeable_state, all check-runs, `selftest` run detail (app id/slug, head_sha, timestamps), combined status |
| `pr-1192.json` | same snapshot for PR #1192 |
| `open-prs-statuscheckrollup.json` | raw GraphQL snapshot of all open PRs: mergeStateStatus, mergeable, headRefOid, statusCheckRollup contexts (`selftest` CheckRun conclusion per PR) |
| `repo-protection-and-main-timeline.json` | branch protection (`strict`, required checks `[{app_id:15368, context:"selftest"}]`, enforce_admins) + main commit timeline + test-merge-commit check-run counts (0) |
| `merge-readiness-rule.ps1` | deterministic pre-merge gate + 405 classifier, with `-SelfTest` (10 assertions) and live `-Pr N` mode |

## Reproduce

```powershell
gh api repos/Blueblade11/oc-factory-whip/branches/main/protection `
  --jq '.required_status_checks'
gh api repos/Blueblade11/oc-factory-whip/pulls/1156 `
  --jq '{head:.head.sha,base:.base.sha,mergeable_state,merge_commit_sha}'
gh api "repos/Blueblade11/oc-factory-whip/commits/081f6b8f843d379f36774980aaa197c9516e544c/check-runs" `
  --jq '.check_runs[] | select(.name=="selftest") | {name,status,conclusion,head_sha,app:.app.id,completed_at}'
gh api repos/Blueblade11/oc-factory-whip/commits/081f6b8f843d379f36774980aaa197c9516e544c/status `
  --jq '{state,total_count}'
gh pr checks 1156
pwsh .harness/evidence/T1172/merge-readiness-rule.ps1 -SelfTest
pwsh .harness/evidence/T1172/merge-readiness-rule.ps1 -Pr 1156   # exit 2 = UPDATE_REQUIRED (BEHIND)
pwsh .harness/evidence/T1172/merge-readiness-rule.ps1 -Pr 1192   # exit 2 = UPDATE_REQUIRED (BEHIND)
```

## Limitations

The merge API was deliberately not called (it is not a dry-run endpoint and would
attempt a real merge). The 405 attribution rests on: protection config
(`strict=true`), live `mergeStateStatus=BEHIND` + green exact-head `selftest`
check-run from the pinned app on both named PRs and 26 others, the GitHub docs
entry for up-to-date requirement, and the public corroboration of the exact 405
message for BEHIND heads.
