# GSD Core Selective Adoption - research & implementation plan (GSD001, #111)

> **Condensed 2026-12-22 (T302, issue #346).** Research and planning only; no
> production code changes and no GSD Core install were made. Full file:line
> comparisons, phase breakdown and acceptance criteria remain in git history
> (`git log --follow -p -- docs/research/GSD-CORE-ADOPTION.md`).

## Executive summary

GSD Core (`open-gsd/gsd-core`, `@opengsd/gsd-core`, MIT) is a meta-prompting,
context-engineering, spec-driven framework (five-step phase loop, `.planning/`
artifacts, fresh-context subagents, plan-checker gate, brownfield mappers).
The factory already has an equivalent or stronger execution engine
(`harness.ps1`: task graph, file claims, verification stages 1–6, worktree
isolation, journal-derived recovery, receipt gates, merge admission). The
useful deltas are therefore narrow, opt-in conventions — not a new system.

| Area | Verdict | Delta |
|---|---|---|
| Structured requirements/planning artifacts | ADAPT (small) | Optional `CONTEXT.md`-style artifact + requirement-ID traceability |
| Context assembly for self-contained briefs | ADAPT (small) | `<required_reading>` gating convention + optional JSON context payload |
| Pre-execution plan validation | DEFER (medium) | Stages 1–6 + verifier already overlap; adapt small subset only if proven |
| Brownfield onboarding/discovery | ADAPT (medium) | Optional read-only discovery pass producing `.harness`-adjacent docs |

## Canonical records

- Issue: https://github.com/Blueblade11/oc-factory-whip/issues/111 (GSD001)
- Decisions: `.harness/DECISIONS.md`, [`../DECISIONS.md`](../DECISIONS.md)
- Related guidance: [`../workflow/brownfield-discovery.md`](../workflow/brownfield-discovery.md),
  [`../workflow/required-reading.md`](../workflow/required-reading.md),
  [`../workflow/structured-context.md`](../workflow/structured-context.md)
