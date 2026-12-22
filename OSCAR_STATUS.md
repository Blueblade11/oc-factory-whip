# Oscar - Continuous Status

> **Condensed 2026-12-22 (T302, issue #346).** Superseded dated status snapshots
> are no longer reproduced here; audit history is preserved in git history
> (`git log --follow -- OSCAR_STATUS.md`) and in the canonical records linked
> below. Do not read this file as a live deployment or head-commit assertion.

## Current direction (see canonical records)

- **Execution model:** single-server Basalt-Ada, one resident model at a time;
  orchestrator + dispatch-time worker-model rotation (`opencode-go` free pool →
  `opencode-go/hy4-flash` → `llama-local/qwen3.5-4b`). Worker-model and
  DeepSeek price-gate rules are authoritative in
  [`docs/workflow/worker-model-allocation.md`](docs/workflow/worker-model-allocation.md),
  [`docs/deepseek-price-gate.md`](docs/deepseek-price-gate.md) and
  [`docs/model-time-routing.md`](docs/model-time-routing.md).
- **Autonomous integration:** PR-based Factory workflow, G1–G8 gates and
  fail-closed admission records; authoritative policy is
  [`docs/workflow/autonomous-merge-policy.md`](docs/workflow/autonomous-merge-policy.md)
  and [`docs/workflow/github-identity.md`](docs/workflow/github-identity.md).
- **Active issue/PR state:** GitHub (`Blueblade11/oc-factory-whip`) is the
  canonical tracker; query it directly rather than trusting a prose snapshot.
- **Decision history:** `.harness/DECISIONS.md` (canonical, intact) and
  [`docs/DECISIONS.md`](docs/DECISIONS.md); per-project decisions live in each
  project's `.harness/DECISIONS.md`.

## Canonical records

- Decisions: `.harness/DECISIONS.md`, [`docs/DECISIONS.md`](docs/DECISIONS.md)
- Evidence & G8 audits: `.harness/evidence/**`, `.harness/journal.jsonl`,
  `logs/oscar_activity.log`, [`orchestration/harness/HARNESS_AUDIT_REPORT.md`](orchestration/harness/HARNESS_AUDIT_REPORT.md)
- Historical reports: [`docs/reports/`](docs/reports/) (condensed summaries
  with links to issues, PRs and evidence),
  [`docs/improvement/`](docs/improvement/), [`docs/research/`](docs/research/)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues and
  https://github.com/Blueblade11/oc-factory-whip/pulls
- Prior full status text: `git log --follow -p -- OSCAR_STATUS.md` (audit history
  retained in version control; canonical records above are unchanged).
