# Token baseline report (T513, issue #666) — 2026-12-25

## Source
Read-only snapshot of C:\Users\Blu\.local\share\opencode\opencode.db (v2 schema), via
tools/deepseek-usage-audit.py --out .harness/evidence/T513/out.

## Aggregates (17-24 Dec 2026 window, fresh run)
- Requests: 84,355 total (4,322 local, 80,033 external, 158 metered DeepSeek).
- Per-provider/model totals (prompt = miss+hit):
  - opencode-go/hy4-flash: 17,746 req, 2,058.48M prompt, 102.62M miss, 1,955.86M hit
  - opencode-go/subq-savant-1.4-free: 19,891 req, 1,581.36M prompt, 103.81M miss, 1,477.55M hit
  - opencode-go/iceman-contributor-free: 13,005 req, 660.16M prompt, 48.77M miss, 611.39M hit
  - opencode-go/beam-contributor: 10,099 req, 543.30M prompt, 11.03M miss, 532.27M hit
  - opencode-go/deepseek-v4.1-flash: 3,460 req, 720.27M prompt, 49.41M miss, 670.98M hit
  - basalt/qwen4-local: 4,285 req, 340.83M prompt, 42.00M miss, 298.84M hit
- Cache hit ratio overall: ~93.5%.
- DeepSeek metered: 158 req, 16.47M prompt, 2.37M miss, 14.10M hit; $0.4633 reported.
- Cache breaks: 17 of 158 DeepSeek req, 2.25M miss tokens (94.8% of DeepSeek miss).
- Tool parts: 148 calls in DeepSeek sessions, 277,063 chars (~69,266 tokens est).

## Harness telemetry gap
- .harness/journal.jsonl has 5,322 events with zero usage= records; tasks.json has one non-null usage field (note string).
- -Tokens/-Usage params exist on complete/verify but nothing populates them (wiring gap documented).

## Audit tool
- tools/deepseek-usage-audit.py runs green against read-only snapshot; exports CSV/JSON to .harness/evidence/T513/out.