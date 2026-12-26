# Merge & GitHub (G1-G8) + human authorization

Human owner **Blueblade11** (repo ownership, settings, product direction, G7 sign-off); AI developer **OscarOcHarness** (`Oscar <oscar.oc.harness@protonmail.com>`). New repos always under `Blueblade11` (access via `tools/grant-new-repo-access.ps1`; `docs/workflow/github-identity.md`). Both accounts authenticated locally (gh keyring; Oscar active); never log tokens/credentials.

- Dev git ops run as `OscarOcHarness`. Autonomous merges only when every gate G1-G8 of `docs/workflow/autonomous-merge-policy.md` passes, via **PR merge API only** (`gh api -X PUT repos/Blueblade11/oc-factory-whip/pulls/<n>/merge --input <json>`; `gh pr merge` verb is blocked) - never direct push, never bypass flags. Note: G6 branch-protection readback via the non-admin Oscar token can return 404 even when protection exists - verify as `Blueblade11` (switch, read, switch back) before declaring G6 failed.
- D-220 (2026-12-21): per-merge `human-auth` ledger waived for merges into `Blueblade11`-owned repos; auto-approve when all gates pass. G6 and G7 remain binding; `human-auth` skill still applies to sensitive ops outside that waiver. Any unverifiable gate fails closed (no merge, escalate).
- Human authorization / ledger: load the `human-auth` skill and `docs/workflow/human-auth.md` (invocation, security behaviour, examples, limitations).
