# Vice Orchestrator Integration - frozen historical spec

> **FROZEN / REJECTED (owner directive 2026-12-14):** DO NOT PROCEED. Issue #1
> closed; decision D-009 accepted; board task V001 remains Blocked. Reopen only
> on a hardware change or explicit owner reversal backed by a new authorised
> benchmark. This file is a historical design record, not active scope.

## Summary of decision

- **Proposal (not implemented):** two-tier orchestration — a secondary
  "vice" orchestrator plus lightweight workers executing on a separate
  local server with unload/restore handoffs around the primary model.
- **Rejection basis:** 12 GB VRAM with ~10.9 GB held by the resident model
  (single-residency constraint) plus published evidence (arXiv 2611.33893,
  2611.24324) and the lightweight-worker investigation (#8, findings accepted)
  showed no measurable throughput path.
- **Related later work:** the bounded-delegation serving path was later decided
  separately (see [`../workflow/qwen35-worker-serving.md`](../workflow/qwen35-worker-serving.md),
  [`../workflow/bounded-delegation.md`](../workflow/bounded-delegation.md));
  it does not revive V001. Full original specification, task breakdown and
  hardware math remain in git history
  (`git log --follow -p -- docs/features/vice-orchestrator.md`).

## Canonical records

- Decisions: `.harness/DECISIONS.md` (D-009/D-010),
  [`../DECISIONS.md`](../DECISIONS.md),
  [`../investigation/oc-factory-restructure-investigation/DECISIONS.md`](../investigation/oc-factory-restructure-investigation/DECISIONS.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues/1, #8
