# EXP-004 benchmark summary — run `exp001b-pilot`

72 calls; modes: english; categories: architecture, code-analysis, codegen, coordination, debugging, multi-step, planning, tool-selection. Metrics come from server `usage` (tokens) and SSE timings; CJK ratios are character-based language-detection only.

## Per-mode overall

| mode | n | success | completion tokens (med [min–max]) | TTFT s (med [min–max]) | total s (med [min–max]) | cjk reasoning (mean) | cjk content (mean) | cap hits | retries |
|---|---|---|---|---|---|---|---|---|---|
| english | 72 | 0.72 | 1076.0 [34–2524] | 0.04 [0.02–0.47] | 7.6 [0.2–15.7] | 0.000 | 0.000 | 27 | 0 |

## Per-mode per-category

| mode | category | n | success | completion tokens (med [min–max]) | TTFT s (med) | total s (med) | cjk reasoning (mean) | cjk content (mean) |
|---|---|---|---|---|---|---|---|---|
| english | architecture | 9 | 0.56 | 2048 [2048–2048] | 0.04 | 14.5 | 0.000 | 0.000 |
| english | code-analysis | 9 | 1.00 | 1094 [868–1536] | 0.05 | 6.2 | 0.000 | 0.000 |
| english | codegen | 9 | 0.67 | 932 [528–2524] | 0.04 | 4.9 | 0.000 | 0.000 |
| english | coordination | 9 | 0.67 | 1289 [1024–1536] | 0.04 | 8.8 | 0.000 | 0.000 |
| english | debugging | 9 | 1.00 | 271 [211–348] | 0.04 | 1.4 | 0.000 | 0.000 |
| english | multi-step | 9 | 1.00 | 476 [165–1953] | 0.04 | 2.4 | 0.000 | 0.000 |
| english | planning | 9 | 0.11 | 1536 [1536–1536] | 0.05 | 10.5 | 0.000 | 0.000 |
| english | tool-selection | 9 | 0.78 | 154 [34–276] | 0.04 | 1.4 | 0.000 | 0.000 |

## Paired chinese/english completion-token ratios

No paired chinese/english calls available.

## Language-compliance flags

- english: mean reasoning CJK ratio 0.000 (expected < 0.05) → OK
- content CJK: all calls ≤ 0.02 (final responses English as required)
- per-call reasoning-language compliance: no individual violations

## Failed / errored calls

- english/codegen-e01/t1: tests failed: int' object has no attribute 'key'") raised in repr()] LRUCache object at 0x1c124db6900>.get

test_solution.py:22: AssertionError
=========================== short test summary info ====
- english/codegen-e01/t2: tests failed: int' object has no attribute 'key'") raised in repr()] LRUCache object at 0x19aec984590>.get

test_solution.py:22: AssertionError
=========================== short test summary info ====
- english/codegen-e01/t3: tests failed: , size=2).get

test_solution.py:31: AssertionError
=========================== short test summary info ===========================
FAILED test_solution.py::test_basic_put_get - assert 2 
- english/planning-e01/t1: missing keywords: conflict, test
- english/planning-e01/t2: missing keywords: conflict, test
- english/planning-e01/t3: missing keywords: concurren, conflict, test
- english/planning-e02/t2: missing keywords: rollback
- english/planning-e02/t3: missing keywords: rollback
- english/planning-e03/t1: missing keywords: idempotent, batch, transaction, test
- english/planning-e03/t2: missing keywords: idempotent, transaction, test
- english/planning-e03/t3: missing keywords: idempotent, test
- english/architecture-e01/t1: missing keywords: idempoten
- english/architecture-e01/t3: missing keywords: idempoten
- english/architecture-e03/t1: missing keywords: sorted, redis
- english/architecture-e03/t2: missing keywords: sorted, redis
- english/tool-selection-e02/t1: JSON mismatch: got {"arguments": {"path": "src/", "pattern": "(define|const|let|var|val|\\$\\w*|\\w+_\\w*\\s*=)\\s+.*\\bDEFAULT_TIMEOUT\\b|\\bDEFAULT_TIMEOUT\\b\\s*="}, "tool": "grep_search"}
- english/tool-selection-e02/t2: JSON mismatch: got {"arguments": {"path": "src/", "pattern": "(const|let|var|val|final)?\\s*(export\\s+)?DEFAULT_TIMEOUT\\s*[:=]"}, "tool": "grep_search"}
- english/coordination-e01/t1: missing keywords: handoff
- english/coordination-e03/t1: missing keywords: same file
- english/coordination-e03/t2: missing keywords: same file

_Rubric-check successes are weaker evidence than executable (pytest/exact) checks — see README.md limitations._
