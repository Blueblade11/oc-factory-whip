# EXP-004 benchmark summary — run `smoke1`

3 calls; modes: adaptive, chinese, english; categories: codegen. Metrics come from server `usage` (tokens) and SSE timings; CJK ratios are character-based language-detection only.

## Per-mode overall

| mode | n | success | completion tokens (med [min–max]) | TTFT s (med [min–max]) | total s (med [min–max]) | cjk reasoning (mean) | cjk content (mean) | cap hits | retries |
|---|---|---|---|---|---|---|---|---|---|
| adaptive | 1 | 1.00 | 123 [123–123] | 19.58 [19.58–19.58] | 20.2 [20.2–20.2] | 0.000 | 0.000 | 0 | 0 |
| chinese | 1 | 1.00 | 412 [412–412] | 4.00 [4.00–4.00] | 6.9 [6.9–6.9] | 0.000 | 0.000 | 0 | 0 |
| english | 1 | 1.00 | 697 [697–697] | 13.68 [13.68–13.68] | 20.2 [20.2–20.2] | 0.000 | 0.000 | 0 | 0 |

## Per-mode per-category

| mode | category | n | success | completion tokens (med [min–max]) | TTFT s (med) | total s (med) | cjk reasoning (mean) | cjk content (mean) |
|---|---|---|---|---|---|---|---|---|
| adaptive | codegen | 1 | 1.00 | 123 [123–123] | 19.58 | 20.2 | 0.000 | 0.000 |
| chinese | codegen | 1 | 1.00 | 412 [412–412] | 4.00 | 6.9 | 0.000 | 0.000 |
| english | codegen | 1 | 1.00 | 697 [697–697] | 13.68 | 20.2 | 0.000 | 0.000 |

## Paired chinese/english completion-token ratios

| task | n pairs | median CN/EN ratio | range |
|---|---|---|---|
| codegen-01 | 1 | 0.591 | 0.591–0.591 |

Overall median CN/EN completion-token ratio: **0.591** (n=1 pairs). Ratio < 1 means chinese used fewer completion tokens than english on that pair.

## Language-compliance flags

- adaptive: reasoning CJK ratio observed spread 0.000–0.000 (mean 0.000) — no threshold; mixture is the intended behaviour
- chinese: mean reasoning CJK ratio 0.000 (expected > 0.3) → VIOLATION
- english: mean reasoning CJK ratio 0.000 (expected < 0.05) → OK
- content CJK: all calls ≤ 0.02 (final responses English as required)
- per-call reasoning-language violations: 1: chinese/codegen-01/t1 (cjk 0.000)

## Failed / errored calls

None.

_Rubric-check successes are weaker evidence than executable (pytest/exact) checks — see README.md limitations._
