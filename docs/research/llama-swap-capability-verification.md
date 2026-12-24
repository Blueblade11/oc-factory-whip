# llama-swap capability verification (2026-12-15)

> **Condensed 2026-12-22 (T302, issue #346).** Historical read-only source/docs
> study of `mostlygeek/llama-swap` @ `5dd665e5`, release v282. Nothing was
> installed or run. Full VERIFIED/ASSUMED claims with path:line citations
> remain in git history
> (`git log --follow -p -- docs/research/llama-swap-capability-verification.md`).

## Summary

- **Canonical upstream:** https://github.com/mostlygeek/llama-swap (Go, zero
  deps). Native Windows/amd64 release zip exists (`llama-swap_282_windows_amd64.zip`,
  sha256 prefix `d5d2ee.f26ef4`); Windows CI runs `-race` package tests plus a
  subprocess taskkill tree-kill suite. No Windows/arm64 build.
- **Lifecycle:** `cmd`/`cmdStop` with readiness and failure handling;
  process-tree termination is real on Windows; an outdated third-party mirror
  claiming "Windows untested" is contradicted by upstream CI.
- **Disposition:** study only, no production change. The bounded-delegation
  serving design and later measured outcome are recorded in
  [`../workflow/qwen35-worker-serving.md`](../workflow/qwen35-worker-serving.md),
  [`phase0-feasibility-report-20261215.md`](phase0-feasibility-report-20261215.md)
  and [`Z006-worker-benchmark.md`](Z006-worker-benchmark.md).

## Canonical records

- Upstream source: https://github.com/mostlygeek/llama-swap
- Decisions: `.harness/DECISIONS.md`, [`../DECISIONS.md`](../DECISIONS.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues/9, #53
