# Autonomous merge policy (policy-controlled merges)

Effective 2026-12-14, authorized by `Blueblade11` (operator directive). Replaces
the human-only-merge rule for PRs inside the autonomous scope below. Identity
separation is **unchanged**: new repositories belong to `Blueblade11`,
development Git operations use `OscarOcHarness` (`docs/workflow/github-identity.md`).

Oscar merges **autonomously, only when every gate passes**, and only via the PR
merge API — never by direct push. Any gate that cannot be verified **fails
closed**: no merge, escalate to the human with the evidence gap.

**Amended 2026-12-21 by explicit `Blueblade11` operator directive** (recorded as
D-220 in `.harness/DECISIONS.md`, issue #343): the per-merge `human-auth`
authorization ledger is waived for merges into repositories owned by
`Blueblade11` — see the section below. All other rules in this policy are
unchanged.

## Human-auth waiver for merges into Blueblade11-owned repos (2026-12-21)

Per the operator directive above, the per-merge `human-auth` ledger and its
native `question` approval prompt are **not required** for a PR merge into a
repository whose owner is `Blueblade11`. When the mechanical gates pass, Oscar
auto-approves and merges via the PR merge API only — no ledger, no owner prompt.

- **Unchanged and still mandatory:** G1 board, G2 tests (PowerShell 7), G3 diff
  scope, G4 independent verifier report, G5 dependency/base currency, **G6
  branch-protection verification exactly as specified below, plus the
  merge-via-API-only route** (never direct push, never `--admin`/bypass flags),
  G8 audit, and the persisted `merge-admission` record (`ACCEPT`, flags
  triaged). This waiver removes ONLY the per-merge human-auth ledger; it does
  not retire, relax, or reinterpret G6. If `main` protection cannot be verified,
  G6 fails closed: no merge until the owner restores protection or grants a
  fresh, explicitly recorded one-off G6 exception for a specific PR.
- **Policy-change PRs:** a PR that modifies this policy or the CI workflow stays
  subject to hard rule 6 — explicit human review/merge is required, and this
  waiver must NEVER be used to merge its own enabling PR.
- **G7 exception retained:** PRs whose diff touches any human-approval-required
  path (`.github/**`, `tools/bootstrap.ps1`, `tools/backup.ps1`,
  `tools/restore.ps1`, `tools/doctor.ps1`, `config/opencode.json.template`,
  `agents/**`) still require explicit human review/merge. This waiver does not
  apply to them.
- **Scope:** only repos owned by `Blueblade11` (in practice
  `Blueblade11/oc-factory-whip`). Third-party/upstream repos remain under the
  existing identity and human-approval rules; never file or merge under
  `OscarOcHarness` there.
- **Rationale/context:** `main` protection was previously unverifiable (404),
  so G6 was satisfied only by explicit, owner-approved one-off exceptions. This
  standing directive removes the per-merge human-auth ledger requirement for
  non-G7 merges; it does NOT supersede G6 protection verification. Until
  protection is restored and read back, G6 remains unsatisfied and merges fail
  closed unless the owner grants a fresh one-off G6 exception for a specific
  PR. The waiver removes the approval-latency failure mode (expired ledgers,
  stale bases) observed on wave-1; it relaxes no test, verifier, admission,
  protection, or API-only requirement.

## Absolute hard rules (never, under any circumstance)

1. Never `git push origin main` (or force-push any branch); Oscar merges only
   through `gh pr merge` / `PUT /repos/{owner}/{repo}/pulls/{n}/merge`.
2. Never use `--admin`, `--auto`-bypass, or any flag that bypasses checks,
   reviews, or protection; never request or use admin permissions.
3. Never merge with: failing/pending required checks, unresolved review
   threads, a `CHANGES_REQUESTED` review, a non-`MERGEABLE` or non-`CLEAN`
   PR, a stale base (not current with its base branch), or conflicts.
4. Never merge PRs outside the G7 scope whitelist; never touch branch
   protection, rulesets, repo settings, or token permissions (Oscar is not
   admin — keep it that way).
5. Never merge PR #30, #31, #32, or this policy PR until explicitly released
   by the operator (standing instruction at policy adoption). **Status:
   RELEASED 2026-12-14** — operator merged #30 (`9b7c69f`), #31 (`bc5e789`),
   #32 (`59dd9aa`) and the policy PR #34 (`a0a3145`). This exclusion is spent;
   future releases are recorded in `logs/oscar_activity.log`.
6. Never weaken this policy, the gates, or branch protection; never merge a
   PR that modifies this policy or the CI workflow outside the G7 approval
   path (human review required).

## Gates — all mandatory, evidence recorded per merge (G8)

- **G1 Board:** the PR's task is `Completed` on the board; every declared
  verification stage recorded `pass` with `-By` verifier attribution and an
  evidence path present on disk (`.harness/evidence/<task>/`).
  **Directive-track exception:** work performed under an explicit operator
  directive with no board task is classified **NOT APPLICABLE — HUMAN
  AUTHORIZATION REQUIRED** (the directive itself is the authorization; cite
  the directive + activity-log entry). G1 must **never** be marked PASS
  merely because no board task existed; the exception is recorded, not scored.
- **G2 Tests:** full harness suite freshly run on **PowerShell 7** (`pwsh`),
  0 failures, exit 0; log archived (`.harness/evidence/` or CI artifact).
  Windows PowerShell 5.1 is no longer supported or tested - this is
  unconditional. The `harness-ci` workflow became PS7-only on 2026-12-25
  (PR #698, merge d62859a: `selftest_ps51`/`dispatch_ps51` jobs and the
  PS5.1 targeted step removed), so the `selftest` required check now covers
  PS7 exclusively. The former "until the CI workflow is PS7-only" condition
  is satisfied; do not reintroduce PS5.1 jobs or dual-edition acceptance
  criteria without an owner decision. Code-side cleanup of lingering PS5.1
  branches is tracked in issue #494.
- **G3 Diff scope:** PR changed files ⊆ the task's declared files-in-scope
  (board `files` + task brief); zero out-of-scope files. Verify with
  `tools/merge-readiness.ps1 -Pr <n> -ExpectedFiles <manifest>`.
- **G4 Review:** zero unresolved review conversations; no `CHANGES_REQUESTED`;
  the independent verifier report is present **on disk** (`.harness/evidence/`
  or the PR review record) with verifier attribution. Absence of blocking
  reviews alone is **not** sufficient evidence — the positive artifact
  (verifier report) is required. If the operator adds required human reviews
  later, Oscar waits for them — never bypasses.
- **G5 Dependency order (stacked PRs):** each PR targets its expected
  predecessor branch; that predecessor is already merged into the next level
  of the stack before this PR merges. Immediately before merging, verify the
  PR is current against its base and `MERGEABLE` + `CLEAN`
  (`gh pr view <n> --json baseRefName,mergeable,mergeStateStatus`).
- **G6 Branch protection:** `main` is protected exactly as specified below,
  including the explicit `required_conversation_resolution.enabled = true`
  field (read it back — do not infer it from the require-PR rule object);
  Oscar's direct push to `main` is rejected by GitHub (verified, not assumed —
  `push:true` alone does NOT guarantee this); Oscar merges via the PR API only.
  **Read-only verification method for direct-push rejection** (a real push
  test is forbidden, and a dry-run of an up-to-date branch proves nothing):
  (a) protection object shows require-PR **on** + `enforce_admins.enabled =
  true` + `restrictions = null` (no bypass list) — GitHub rejects every push
  to a protected branch that is not a PR merge, for all actors; (b) Oscar's
  repo permissions show `admin = false`, so `enforce_admins` cannot exempt
  him. **Recorded limitation:** live 403 rejection is never observed without
  a forbidden push attempt; G6 is therefore satisfied by configuration
  semantics + readback, and is upgraded to "observed" only if a legitimate
  push rejection occurs and is recorded.
- **G7 Scope whitelist (mechanical since T1084 / issue #1060):** autonomous
  scope = engine (`orchestration/harness/harness.ps1`, `harness-tests.ps1`,
  harness README), docs, and repo tooling **except** the approval-required
  paths below. **Human-approval-required (never autonomous):** `.github/**`,
  `tools/bootstrap.ps1`, `tools/backup.ps1`, `tools/restore.ps1`,
  `tools/doctor.ps1`, `config/opencode.json.template`, `agents/**`, plus their
  module-side mirrors (`modules/factory-tools/tools/bootstrap.ps1`,
  `modules/factory-tools/tools/backup.ps1`,
  `modules/factory-tools/tools/restore.ps1`,
  `modules/factory-tools/tools/doctor.ps1`,
  `modules/factory-config/template/opencode.json.template`,
  `modules/factory-agents/agents/**`). The canonical machine-readable list is
  `modules/factory-tools/tools/g7-paths.json`; `tools/merge-readiness.ps1`
  evaluates every changed path, prints a per-path verdict, and fails closed if
  any G7 path lacks `-G7ApprovalRef <human-auth id>` resolving to an
  Approved/Consumed/Completed human-auth ledger grant bound to that PR by the
  owner (`-HumanAuthStateDir` overrides the default ledger directory). A
  missing/unreadable path list or a truncated changed-file list (>=100 files)
  also fails closed.
- **G8 Audit:** every autonomous merge produces: (a) an issue comment with the
  G1–G7 checklist, evidence links, and the merge commit SHA; (b) an
  `logs/oscar_activity.log` entry; (c) a board `event` journal entry.
  G8 obligations attach to **autonomous** merges only. Historical records
  (pre-policy protection application/removal, owner-merged PRs) are archived
  as-is; gaps found in them are recorded as historical audit findings
  (see `docs/workflow/merge-gate-audit-20261214.md`), not G8 violations.
- **Admission record (engine/tool layer — issue #85 batch 2, I85C, 2026-12-16):**
  every merge requires a persisted `merge-admission` record with verdict
  `ACCEPT`, produced from the PR diff by `harness.ps1 merge-admission -Project
  <p> -Id <task> -Ref <ref> (-Files .. | -Base .. -Head ..)` and stored at
  `.harness/evidence/admission/<task>-<ref>/record.json`.
  `tools/merge-readiness.ps1` REQUIRES it and fails closed when absent —
  missing evidence is rejection, not a skip. G1–G8 remain the human
  confirmation layer; the engine/tool layer mechanically enforces the admission
  artifact (a REJECT verdict exits non-zero by design).

## Branch protection — exact settings (applied by Blueblade11; Oscar cannot)

Recommended `main` protection (UI: Settings → Branches → Add branch protection
rule; or the REST calls below — owner only):

- Require a pull request before merging: **on** (direct pushes rejected,
  including for admins — "Restrict pushes that match existing branches" /
  "allowed to merge: collaborators only" is insufficient for Oscar's
  verification; the point is Oscar must never push `main` directly).
- Required status checks: **`selftest`** — the actual check-run name (a
  single-job GitHub Actions workflow names its check run after the job, NOT
  `workflow / job`; verified against the check-runs API, 2026-12-14).
- Require branches to be up to date before merging: **on** (enforces G5 currency).
- Require conversation resolution: **on** (enforces G4 threads).
- Required approving reviews: **0** (no human reviewer is configured; adding
  one later automatically becomes binding on Oscar — hard rule 3).
- Allow force pushes: **off**; Allow deletions: **off**.
- Do not bypass: this policy never uses admin bypass.

Verification commands (run after application; Oscar runs the read-only ones):

```powershell
gh api repos/Blueblade11/oc-factory-whip/branches/main/protection   # settings present
gh api repos/Blueblade11/oc-factory-whip/branches/main/protection/required_status_checks   # strict=true, contexts=[selftest]
# Conversation resolution MUST be read back explicitly (top-level field; do not infer):
gh api repos/Blueblade11/oc-factory-whip/branches/main/protection --jq '.required_conversation_resolution.enabled'   # must be True
# Direct-push rejection: verified via the read-only method in G6 above
# (require-PR + enforce_admins + restrictions=null + Oscar admin=false).
# No push probe of any kind (dry-run proves nothing; real push is forbidden).
# PR merge path works (read-only today; exercised for real only under the gates):
gh pr view <n> --json mergeable,mergeStateStatus,baseRefName
```

## Merge readiness checklist (run per PR; `tools/merge-readiness.ps1`)

1. `tools/merge-readiness.ps1 -Pr <n> -ExpectedFiles <f1,f2,...> -Project <p>
   -AdmissionTask <id> -AdmissionRef <ref>` - the REQUIRED admission-record
   gate (fail closed; produced by `harness.ps1 merge-admission`, see above) +
   G3/G4/G5 GitHub-side checks (base match, mergeable/clean, review state,
   check rollup, diff-scope containment) + G7 changed-path whitelist (pass
   `-G7ApprovalRef <human-auth id>` when a human-approval-required path is
   touched).
2. G1 board + G2 suite evidence: confirm on the board and in evidence archives.
3. G7 path check: mechanical per-path verdict from `tools/merge-readiness.ps1`
   (every changed file inside autonomous scope, or a recorded owner approval
   reference for each G7 path).
4. G6: protection verified (above) and PR merged **via API only**.
5. G8: post the audit comment + log + board event with the merge SHA.

## Standing exclusions

- PR #30, #31, #32 and the CI/policy PR itself: **released by the operator
  2026-12-14** (all merged: #30 `9b7c69f`, #31 `bc5e789`, #32 `59dd9aa`,
  #34 `a0a3145`). No standing exclusions currently in force.
- Historical PR bodies are records — never edited to reflect this policy.
- Local worktree integration rules (subagent branches → local checkout) are
  unchanged and out of scope for this policy.