# Z006 — Qwen3.5-4B worker vs Qwen4 baseline benchmark

Tracking: GitHub issue #146 (umbrella #9). Depends on Z003 (worker swap lifecycle, gate default-disabled). This benchmark is **measurement only**; it is NOT production enablement. Gate remains disabled.

## Method

- Same task suite (10 tasks) and acceptance checks for both models; temperature 0; max_tokens 512; identical prompts.
- Scoring is programmatic (no LLM judge): regex/parse/expected-value checks.
- Baseline: Qwen4 (`qwen4-local`) via Basalt-Ada at `http://127.0.0.1:8080`, model `qwen4-local`.
- Worker: Qwen3.5-4B via `llama-server` at `http://127.0.0.1:8081` (swap lifecycle: unload qwen4-local -> start worker -> run suite -> stop worker -> restore qwen4-local in `finally`).
- Overheads (unload + worker start/health + stop + Basalt restore) are measured and **charged** to the worker's total completion time.
- Baseline overhead = 0 (no swap).

### Task suite (categories)

| ID | Category | Task |
|---|---|---|
| T01 | arithmetic | 17 * 23 |
| T02 | arithmetic | distance = 60 mph * 2.5 h |
| T03 | json-schema | JSON object name/age/city |
| T04 | instruction-following | exactly 5 words |
| T05 | tool-call | get_weather(location=Paris) |
| T06 | coding | square_plus_one(4) |
| T07 | needle | retrieve meeting code AX7-99 |
| T08 | classification | sentiment of "I love this product" |
| T09 | json-array | first three primes |
| T10 | format | three colors, one per line |

## Results (single run, 2026-12-17)

### Overall

| Metric | Qwen4 baseline | Qwen3.5 worker (charged) |
|---|---:|---:|
| Task success | 10/10 (100%) | 8/10 (80%) |
| Suite wall time | 5851 ms | 25697 ms |
| Switch/coordination overhead | 0 ms | 21816 ms |
| **Total completion time (charged)** | **5851 ms** | **47513 ms** |
| Prompt tokens (total) | 590 | 585 |
| Completion tokens (total) | 464 | 3110 |

### Per-task

| ID | Qwen4 pass | Qwen4 wall ms | Qwen4 ctok | Worker pass | Worker wall ms | Worker ctok |
|---|---:|---:|---:|---:|---:|---:|
| T01 | yes | 863 | 17 | yes | 3078 | 375 |
| T02 | yes | 388 | 18 | yes | 2477 | 301 |
| T03 | yes | 894 | 84 | yes | 3352 | 409 |
| T04 | yes | 1033 | 125 | no | 4184 | 512 |
| T05 | yes | 650 | 56 | yes | 717 | 73 |
| T06 | yes | 571 | 55 | yes | 2018 | 244 |
| T07 | yes | 371 | 29 | yes | 1919 | 232 |
| T08 | yes | 271 | 12 | yes | 1806 | 218 |
| T09 | yes | 397 | 42 | no | 4182 | 512 |
| T10 | yes | 295 | 26 | yes | 1935 | 234 |

### Per-category (pass counts)

| Category | Qwen4 | Worker |
|---|---:|---:|
| arithmetic (2) | 2/2 | 2/2 |
| json-schema (1) | 1/1 | 1/1 |
| instruction-following (1) | 1/1 | 0/1 |
| tool-call (1) | 1/1 | 1/1 |
| coding (1) | 1/1 | 1/1 |
| needle (1) | 1/1 | 1/1 |
| classification (1) | 1/1 | 1/1 |
| json-array (1) | 1/1 | 0/1 |
| format (1) | 1/1 | 1/1 |

### Overhead breakdown (worker)

- Unload qwen4-local: ~1.46 s
- Worker start + health ready: ~2.54 s (health ready 2.54 s)
- Worker suite: 25.70 s
- Stop worker + restore qwen4-local: ~12.13 s (restore)
- Total charged overhead: ~21.82 s

## Comparison

- Success rate: Qwen4 100% vs worker 80%. Two worker failures (T04 exact word count, T09 JSON array) were due to the worker exhausting max_tokens on reasoning content (512 tokens) without producing a final answer.
- Tokens: worker used ~6.7x more completion tokens (3110 vs 464) largely due to reasoning/thinking overhead; prompt tokens comparable (585 vs 590).
- Latency: charged worker total ~8.1x slower (47.5 s vs 5.9 s) including swap overhead; even excluding overhead, worker suite ~4.4x slower.
- Success-for-tokens trade: worker does NOT improve success; it lowers success while costing more tokens and time. No success-for-tokens trade in its favor.

## Limitations

- Single run, small suite (10 tasks); no repeats averaged.
- Worker called directly via OpenAI-compatible API; no coordination/agent loop exercised (delegation agents gated off by default and not live).
- KV cache state, prompt caching, and concurrent load not representative of production.
- Small model reasoning overhead dominates token counts; max_tokens cap (512) caused two failures.
- Benchmark is NOT production enablement; gate remains default-disabled.

## Conclusion

Under serialized inference with overhead charged, the Qwen3.5-4B worker (80% success, 47.5 s charged, 3110 completion tokens) underperforms the Qwen4 baseline (100% success, 5.9 s, 464 completion tokens) on this suite. No basis to enable the worker for production; gate stays disabled. Raw evidence under `.harness/evidence/Z006/`.