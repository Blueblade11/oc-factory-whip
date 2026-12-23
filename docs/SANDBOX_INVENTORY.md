# D:\ Sandbox Inventory (2026-12-14) - condensed

> **Condensed 2026-12-22 (T302, issue #346).** Historical inventory and cleanup
> record; nothing was moved, archived or deleted without explicit approval.
> Full per-directory table (git marker, `.harness`, last-write times,
> classification evidence) and "Actions taken" remain in git history
> (`git log --follow -p -- docs/SANDBOX_INVENTORY.md`).

## Summary

- **Classified stale scratch workspaces** (test sandboxes, setup workspace,
  retired model-optimisation workspace); active projects with git/`.harness`
  state were marked "possibly active" and left untouched pending human
  confirmation. Reference scan found no live config or harness references to
  any sandbox.
- **Disposition:** classifications were subsequently executed under an
  authorised cleanup task; root-level historical reports were candidates for
  the same archival decision. Current reports are condensed under
  [`reports/`](reports/) with links to canonical records.

## Canonical records

- Decisions: `.harness/DECISIONS.md`, [`DECISIONS.md`](DECISIONS.md)
- Related history: [`reports/cleanup-20261214.md`](reports/cleanup-20261214.md),
  [`workflow/human-auth.md`](workflow/human-auth.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues
