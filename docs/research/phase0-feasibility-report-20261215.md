# Phase 0 Feasibility Report - bounded delegation (2026-12-15)

> **Condensed 2026-12-22 (T302, issue #346).** Historical read-only research and
> proof plan; full architecture options, PID baselines, switching-cost estimates
> and P1–P7 proof steps remain in git history
> (`git log --follow -p -- docs/research/phase0-feasibility-report-20261215.md`).

## Outcome summary

- **Scope (2026-12-15):** read-only feasibility study for coordinating the
  resident Basalt-Ada model with a separate local llama.cpp worker via a
  swap adapter; nothing installed, started, stopped or reconfigured.
- **Plan:** seven-stage proof (P1–P7) covering safe unload/handoff, VRAM
  release, reverse restore, no co-residency, FIFO queueing during handoffs and
  Basalt-Ada process survival; estimated ~35–50 s round trip per delegation
  cycle, to be amortised per batch. Owner authorization was required for the
  runtime-disruptive proof.
- **Disposition:** later governed by owner decision D-012 and the Z-workstream;
  current serving/delegation rules are in
  [`../workflow/qwen35-worker-serving.md`](../workflow/qwen35-worker-serving.md),
  [`../workflow/bounded-delegation.md`](../workflow/bounded-delegation.md) and
  [`Z006-worker-benchmark.md`](Z006-worker-benchmark.md).

## Canonical records

- Decisions: `.harness/DECISIONS.md` (D-009/D-010/D-012),
  [`../DECISIONS.md`](../DECISIONS.md)
- Related research: [`llama-swap-capability-verification.md`](llama-swap-capability-verification.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues/9, #53
