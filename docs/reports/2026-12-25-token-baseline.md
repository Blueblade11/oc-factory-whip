# Token baseline report (T513, issue #666) — 2026-12-25

## Source
Read-only snapshot of C:\Users\<user>\.local\share\opencode\opencode.db (v2 schema), via
tools/deepseek-usage-audit.py --out .harness/evidence/T513/out.
Window: **full DB span at snapshot time, 2026-12-17 through 2026-12-25 UTC** (the audit
tool has no date filter; per-day rows in by_day.csv are authoritative). Totals below are
model-family totals (all variants of a model summed); per-variant rows are in by_model.csv.

## Aggregates (fresh run, snapshot 2026-12-25)
- Requests: 84,355 total (4,322 local basalt, 80,033 external, 158 metered DeepSeek).
- Per-provider/model family totals (prompt = miss+hit; all variants summed):
  - opencode-go/hy4-flash: 31,851 req, 3,920.53M prompt, 250.33M miss, 3,670.20M hit
  - opencode-go/subq-savant-1.4-free: 19,891 req, 1,756.46M prompt, 103.81M miss, 1,652.65M hit
  - opencode-go/deepseek-v4.1-flash: 3,460 req, 773.17M prompt, 49.41M miss, 723.76M hit
  - opencode-go/iceman-contributor-free: 13,005 req, 660.16M prompt, 48.77M miss, 611.39M hit
  - opencode-go/beam-contributor: 10,099 req, 578.46M prompt, 12.89M miss, 565.58M hit
  - basalt/qwen4-local: 4,285 req, 363.51M prompt, 41.99M miss, 321.52M hit
  - opencode/deepseek-v4.1-flash-free: 1,211 req, 91.12M prompt, 6.65M miss, 84.47M hit
  - opencode/subq-savant-1.4-free: 260 req, 65.48M prompt, 10.84M miss, 54.64M hit
  - deepseek/deepseek-flash (metered): 158 req, 16.47M prompt, 2.37M miss, 14.10M hit; $0.4633 reported
  - opencode-go/subq-savant-1.5: 94 req, 6.27M prompt, 0.54M miss, 5.73M hit
  - llama-local/qwen3.5-9b: 22 req, 0.25M prompt; llama-local/qwen3.5-4b: 15 req, 0 prompt tokens recorded
  - opencode/hy4-flash-free: 4 req, 0.24M prompt
- Cache hit ratio overall: ~93.6% (7,704.3M hit of 8,232.1M total input across all requests).
- DeepSeek metered: 158 req, 16.47M prompt, 2.37M miss, 14.10M hit; $0.4633 reported.
- Cache breaks: 17 of 158 DeepSeek req, 2.25M miss tokens (94.8% of DeepSeek miss).
  Miss concentration: top 10% of requests (by miss tokens) carry 92.1% of all miss tokens.
- Tool parts: 148 calls in DeepSeek sessions, 277,063 chars (~69,266 tokens est at chars/4).
- Prompt-token distribution (all requests): p50 84,137 / p90 196,505 / max 229,477; mean 104,214.
  67 requests over 100k prompt; 15 over 200k; 9 under 10k.

## Harness telemetry gap
- .harness/journal.jsonl has 5,371 events with zero usage= records; tasks.json has one non-null
  usage field (T225, note string "PR294 integration pending", not real counts).
- -Tokens/-Usage params exist on complete/verify but nothing populates them (wiring gap documented;
  follow-up wiring tracked under epic #658).

## Audit tool
- tools/deepseek-usage-audit.py runs green against read-only snapshot; exports CSV/JSON to
  .harness/evidence/T513/out. Verified read-only: copies db+wal+shm to a temp dir and opens the
  copy with sqlite3 mode=ro; the live DB is never opened for writing. Confirmed v2-schema
  compatible (reads session_v2 / session_message / session_part).
- Fresh re-run (verifier, 2026-12-25) reproduced the metered aggregates exactly (158 req,
  $0.46334, 2,370,032 miss, 148 tool calls); total-request delta vs the implementer snapshot
  (85,015 vs 84,355) is expected live-DB growth, not a reproduction failure.