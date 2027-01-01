# GitHub identity, ownership and access workflow

Established 2026-12-14 by the human operator (`Blueblade11`). This is the standard
workflow for all current and future projects. No tokens or credentials are ever
written to logs, docs, or this file (gh masks them in `gh auth status`).

## Identities

| Role | Account | Notes |
|---|---|---|
| Human / repository owner | `Blueblade11` | Repo ownership, settings, permissions, product direction, priorities, final approval of G7 human-review paths |
| AI developer / orchestrator | `OscarOcHarness` | All implementation Git operations |

Oscar's Git identity (global config, verified 2026-12-14):

```
user.name  = Oscar
user.email = oscar@example.invalid
```

No repository-level identity overrides exist in `oc-factory-whip` (checked
`git config --local`). Commits made before the 2026-12-14 identity change remain
authored by `Blu` and are **not** retroactively reassigned.

## Rules

1. **Repository creation** — all new GitHub repositories are created under
   `Blueblade11`. Never under `OscarOcHarness`. Ownership and admin control stay
   with `Blueblade11`; no ownership transfers. **New project repos are PRIVATE by
   default** (`gh repo create --private` / `visibility=private`; owner directive
   #553, 2026-12-23) — making a new project public, or adding it to shared factory
   surfaces (factory board, factory issues), requires explicit owner approval.
2. **Access** — when a new repo appears under `Blueblade11`, `OscarOcHarness` is
   invited as a collaborator with **Write (push)** access, the invitation is
   accepted, and access is **verified** before any assumption of activity
   (routine below). Pending invitations are never re-sent as duplicates.
3. **Development operations as Oscar** — branch creation, commits, pushes/pulls,
   PR creation/updates, issue management where authorised. Oscar commits use the
   identity above.
4. **Merge authority — policy-controlled (2026-12-14, authorized by
   `Blueblade11`)** — Oscar merges PRs **autonomously only when every gate of
   `docs/workflow/autonomous-merge-policy.md` (G1–G8) passes**, and only via the
   PR merge API (never direct push, never bypass flags). PRs touching G7
   human-approval-required paths need explicit human review/merge. PR #30, #31,
   #32 and the policy PR (#34) were explicitly released and merged on
   2026-12-14 (follow-up corrections #35/#37); merge authority remains
   policy-controlled. Any
   unverifiable gate fails closed (no merge, escalate). This supersedes both the
   earlier direct-to-main practice and the interim human-only-merge rule.
5. **Human authority** — `Blueblade11` retains repository settings/permissions,
   product direction, and final approval unconditionally.
6. **Task/issue scope follows the project (T361, issue #442)** — a session whose
   active project is not the canonical harness source repository
   (`Blueblade11/oc-factory-whip`, identified by its git remote,
   `.harness/canonical-source` or `-CanonicalSource`) must never create, claim,
   start, verify or complete harness/factory tasks (`Tnnn` from the harness
   board) and must never file or comment on `Blueblade11/oc-factory-whip` issues
   or PRs. Project-local boards hold only that project's tasks, scoped to its
   own issue tracker; the harness engine refuses such mutations
   deterministically.
7. **Fork-first for public-repo work (T1026, issue #911)** - fork under
   `Blueblade11`, clone with `origin`=fork and `upstream`=parent, file issues/PRs
   on the fork, sync often, and draft owner-reviewed PRs only after certification
   (upstream-facing drafts require explicit owner approval). See
   [`fork-first.md`](fork-first.md) and `tools/fork-first-guard.ps1`.

## Access automation routine

GitHub has **no native mechanism** that auto-grants a collaborator on a user's
newly created repos (orgs + teams are the native path, but these are user-owned
repos and transfers are prohibited). The gap is closed by a polling routine:

- **Script:** `tools/grant-new-repo-access.ps1` (PowerShell 7;
  sits beside `doctor.ps1`/`bootstrap.ps1` — the repo's operational tools dir;
  not part of the deployed engine scope).
- **Baseline:** `tools/repo-access-baseline.json` — repos already granted; only
  repos missing from it are processed, so existing repos are never touched
  (unless `-All` is passed explicitly). Seeded 2026-12-14 with the 9 existing
  repos.
- **Flow per new repo:** (as owner) check collaborator → check pending
  invitation (skip re-send) → `PUT /repos/{owner}/{repo}/collaborators/OscarOcHarness`
  (push) → (as invitee) accept via `PATCH /user/repository_invitations/{id}` →
  **verify** `GET /repos/{owner}/{repo}` reports `permissions.push == true` →
  baseline only verified grants. Idempotent; the originally active gh account is
  always restored (finally block).
- **Usage:** `pwsh tools/grant-new-repo-access.ps1` (default run), `-DryRun`,
  `-SeedBaseline` (initialisation), `-All` (explicitly touch existing repos).
- **Scheduling (optional):** **Canonical registration (this machine):** OpenCode shell cron
  `grant-new-repo-access` (`0 9 * * *`, UTC) — see
  [`config/cron-registry.json`](../../config/cron-registry.json) and
  [`cron-registry.md`](cron-registry.md). Legacy/manual fallback (Windows Task Scheduler):
  `schtasks /Create /TN "grant-new-repo-access" /SC DAILY /ST 09:00 /TR "pwsh -NoProfile -File <repo-root>\tools\grant-new-repo-access.ps1"`.
  The script is safe to run repeatedly (no-op when nothing is new).

### Known limitation (fine-grained PATs)

Accepting a repository invitation (`PATCH /user/repository_invitations/{id}`)
requires user-level invitation support. A **fine-grained PAT may not support it**;
the script then reports "invited, accept manually via web UI" and leaves the repo
un-baselined (retried next run). A **classic PAT with `repo` scope** supports the
full automatic flow.

## Current state (verified 2026-12-14)

- Both accounts authenticated in the gh keyring: `OscarOcHarness` (active),
  `Blueblade11` (available for administration; classic `gho_` token, scopes
  gist/read:org/repo/workflow).
- No pending invitations on `OscarOcHarness`; `oc-factory-whip` shows
  collaborator-level permissions (`permissions.push == true` in the API).
- **RESOLVED 2026-12-14** — write access restored by the operator. Branch
  pushes, PR creation (#30–#32), and issue comments all succeeded as
  `OscarOcHarness`. Oscar remains **non-admin** (`admin:false`) — a deliberate
  safeguard: Oscar cannot modify branch protection, repo settings, or his own
  token permissions (see `docs/workflow/autonomous-merge-policy.md`, hard rule 4).
- git push authenticates as `OscarOcHarness` (verified by successful pushes).

## Verification evidence (2026-12-14)

- `gh auth status`: both accounts, Oscar active.
- `git config --global` = Oscar identity; no local overrides; history intact
  (pre-change commits still `Blu`).
- `git push --dry-run` → 403 (token scope, not identity: "denied to
  OscarOcHarness"); API ref-create probe → same 403.
- `grant-new-repo-access.ps1 -DryRun` → lists 9 repos, no writes, no account
  switch. `-SeedBaseline` → 9 repos baselined, nothing granted, active account
  restored. Default re-run → "nothing new (9 repo(s) all baselined)", account
  restored. AST parse 0 errors on PowerShell 7; BOM intact.
- End-to-end new-repo test: pending a user-created scratch repo (create under
  `Blueblade11` → run script → confirm auto-invite/accept/verify → delete).