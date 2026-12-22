# Q4_K_XL optimisation report (2026-12-13)

> **Condensed 2026-12-22 (T302, issue #346).** Historical offline benchmark of
> a retired pack/profile; full benchmark tables and per-task results remain in
> git history (`git log --follow -p -- docs/reports/swift-qwen4-opt-report-20261213.md`).

## Outcome summary

- **Method:** stdlib Python harness (`D:\swift-qwen4-opt\bench\bench.py`) with
  11 standard + 5 hard tasks covering coding, reasoning, structured JSON,
  tool-call reliability and long-context retrieval; measured decode/prompt
  tok/s, TTFT, draft acceptance, reasoning/completion tokens, prefix-cache hits
  and VRAM/GPU/RAM sampling against the then-current local reference model.
- **Disposition:** benchmark-only investigation; no production config or engine
  change from this run. Both the candidate pack and its benchmark workspace are
  historical (see [`SANDBOX_INVENTORY.md`](../SANDBOX_INVENTORY.md)).
  Current model benchmarks and worker policy are in
  [`../research/Z006-worker-benchmark.md`](../research/Z006-worker-benchmark.md)
  and [`../workflow/worker-model-allocation.md`](../workflow/worker-model-allocation.md).

## Canonical records

- Decisions: `.harness/DECISIONS.md`, [`../DECISIONS.md`](../DECISIONS.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues
