# EXP-004 benchmark summary — run `full1`

144 calls; modes: adaptive, chinese, english; categories: architecture, code-analysis, codegen, coordination, debugging, multi-step, planning, tool-selection. Metrics come from server `usage` (tokens) and SSE timings; CJK ratios are character-based language-detection only.

## Per-mode overall

| mode | n | success | completion tokens (med [min–max]) | TTFT s (med [min–max]) | total s (med [min–max]) | cjk reasoning (mean) | cjk content (mean) | cap hits | retries |
|---|---|---|---|---|---|---|---|---|---|
| adaptive | 48 | 0.92 | 501.0 [37–3918] | 0.06 [0.02–0.89] | 4.6 [0.2–38.4] | 0.000 | 0.000 | 0 | 0 |
| chinese | 48 | 0.85 | 1050.5 [32–6146] | 0.07 [0.02–0.93] | 9.2 [0.2–58.1] | 0.066 | 0.000 | 0 | 0 |
| english | 48 | 0.83 | 718.0 [39–5353] | 0.06 [0.02–7.54] | 8.3 [0.2–51.2] | 0.000 | 0.000 | 0 | 0 |

## Per-mode per-category

| mode | category | n | success | completion tokens (med [min–max]) | TTFT s (med) | total s (med) | cjk reasoning (mean) | cjk content (mean) |
|---|---|---|---|---|---|---|---|---|
| adaptive | architecture | 6 | 1.00 | 2428.5 [1404–3918] | 0.07 | 24.0 | 0.000 | 0.000 |
| adaptive | code-analysis | 6 | 1.00 | 1137.0 [499–1720] | 0.06 | 10.5 | 0.000 | 0.000 |
| adaptive | codegen | 6 | 1.00 | 467.5 [96–811] | 0.07 | 3.1 | 0.000 | 0.000 |
| adaptive | coordination | 6 | 1.00 | 1705.5 [731–3630] | 0.06 | 16.2 | 0.000 | 0.000 |
| adaptive | debugging | 6 | 1.00 | 129.0 [93–299] | 0.05 | 1.6 | 0.000 | 0.000 |
| adaptive | multi-step | 6 | 1.00 | 50.5 [41–154] | 0.05 | 0.6 | 0.000 | 0.000 |
| adaptive | planning | 6 | 0.33 | 2064.0 [1648–2484] | 0.07 | 19.9 | 0.000 | 0.000 |
| adaptive | tool-selection | 6 | 1.00 | 46.0 [37–91] | 0.05 | 0.5 | 0.000 | 0.000 |
| chinese | architecture | 6 | 1.00 | 3583.5 [1340–6146] | 0.07 | 34.6 | 0.151 | 0.000 |
| chinese | code-analysis | 6 | 0.83 | 1602.0 [821–2882] | 0.07 | 14.8 | 0.176 | 0.000 |
| chinese | codegen | 6 | 1.00 | 900.5 [421–1436] | 0.07 | 6.7 | 0.137 | 0.000 |
| chinese | coordination | 6 | 1.00 | 1810.5 [618–2856] | 0.07 | 16.4 | 0.000 | 0.000 |
| chinese | debugging | 6 | 1.00 | 109.0 [101–137] | 0.07 | 0.7 | 0.000 | 0.000 |
| chinese | multi-step | 6 | 0.83 | 40.0 [32–100] | 0.05 | 0.3 | 0.000 | 0.000 |
| chinese | planning | 6 | 0.17 | 1845.5 [1276–2956] | 0.07 | 17.8 | 0.064 | 0.000 |
| chinese | tool-selection | 6 | 1.00 | 61.0 [46–139] | 0.05 | 0.7 | 0.000 | 0.000 |
| english | architecture | 6 | 1.00 | 2007.0 [629–5353] | 0.06 | 17.9 | 0.000 | 0.000 |
| english | code-analysis | 6 | 1.00 | 1544.5 [591–2021] | 0.06 | 13.3 | 0.000 | 0.000 |
| english | codegen | 6 | 0.83 | 651.5 [427–750] | 3.04 | 6.8 | 0.000 | 0.000 |
| english | coordination | 6 | 1.00 | 2005.0 [1163–2492] | 0.06 | 19.1 | 0.000 | 0.000 |
| english | debugging | 6 | 1.00 | 160.0 [99–285] | 0.05 | 1.4 | 0.000 | 0.000 |
| english | multi-step | 6 | 1.00 | 65.5 [39–102] | 0.04 | 0.6 | 0.000 | 0.000 |
| english | planning | 6 | 0.00 | 1730.0 [1247–2385] | 0.06 | 16.6 | 0.000 | 0.000 |
| english | tool-selection | 6 | 0.83 | 50.0 [39–77] | 0.04 | 0.4 | 0.000 | 0.000 |

## Paired chinese/english completion-token ratios

| task | n pairs | median CN/EN ratio | range |
|---|---|---|---|
| architecture-01 | 3 | 2.130 | 1.433–2.543 |
| architecture-02 | 3 | 1.365 | 1.148–2.611 |
| code-analysis-01 | 3 | 1.169 | 0.987–1.426 |
| code-analysis-02 | 3 | 1.069 | 0.868–1.787 |
| codegen-01 | 3 | 0.884 | 0.729–2.447 |
| codegen-02 | 3 | 1.760 | 1.225–2.093 |
| coordination-01 | 3 | 0.972 | 0.600–2.456 |
| coordination-02 | 3 | 0.664 | 0.250–1.196 |
| debugging-01 | 3 | 1.065 | 0.795–1.384 |
| debugging-02 | 3 | 0.389 | 0.382–0.565 |
| multi-step-01 | 3 | 1.077 | 0.974–1.152 |
| multi-step-02 | 3 | 0.376 | 0.374–0.980 |
| planning-01 | 3 | 1.205 | 0.744–1.435 |
| planning-02 | 3 | 1.408 | 0.797–1.695 |
| tool-selection-01 | 3 | 1.179 | 1.133–1.651 |
| tool-selection-02 | 3 | 1.805 | 0.927–1.929 |

Overall median CN/EN completion-token ratio: **1.150** (n=48 pairs). Ratio < 1 means chinese used fewer completion tokens than english on that pair.

## Language-compliance flags

- adaptive: reasoning CJK ratio observed spread 0.000–0.000 (mean 0.000) — no threshold; mixture is the intended behaviour
- chinese: mean reasoning CJK ratio 0.066 (expected > 0.3) → VIOLATION
- english: mean reasoning CJK ratio 0.000 (expected < 0.05) → OK
- content CJK: all calls ≤ 0.02 (final responses English as required)
- per-call reasoning-language violations: 42: chinese/codegen-01/t1 (cjk 0.000); chinese/codegen-01/t2 (cjk 0.165); chinese/codegen-01/t3 (cjk 0.000); chinese/codegen-02/t2 (cjk 0.177); chinese/codegen-02/t3 (cjk 0.165); chinese/debugging-01/t1 (cjk 0.000); chinese/debugging-01/t2 (cjk 0.000); chinese/debugging-01/t3 (cjk 0.000); chinese/debugging-02/t1 (cjk 0.000); chinese/debugging-02/t2 (cjk 0.000); chinese/debugging-02/t3 (cjk 0.000); chinese/code-analysis-01/t1 (cjk 0.000); chinese/code-analysis-01/t2 (cjk 0.000); chinese/code-analysis-01/t3 (cjk 0.000); chinese/code-analysis-02/t3 (cjk 0.000); chinese/planning-01/t1 (cjk 0.000); chinese/planning-01/t2 (cjk 0.000); chinese/planning-02/t1 (cjk 0.000); chinese/planning-02/t2 (cjk 0.000); chinese/planning-02/t3 (cjk 0.000); chinese/architecture-01/t1 (cjk 0.000); chinese/architecture-01/t3 (cjk 0.000); chinese/architecture-02/t2 (cjk 0.000); chinese/architecture-02/t3 (cjk 0.000); chinese/multi-step-01/t1 (cjk 0.000); chinese/multi-step-01/t2 (cjk 0.000); chinese/multi-step-01/t3 (cjk 0.000); chinese/multi-step-02/t1 (cjk 0.000); chinese/multi-step-02/t2 (cjk 0.000); chinese/multi-step-02/t3 (cjk 0.000); chinese/tool-selection-01/t1 (cjk 0.000); chinese/tool-selection-01/t2 (cjk 0.000); chinese/tool-selection-01/t3 (cjk 0.000); chinese/tool-selection-02/t1 (cjk 0.000); chinese/tool-selection-02/t2 (cjk 0.000); chinese/tool-selection-02/t3 (cjk 0.000); chinese/coordination-01/t1 (cjk 0.000); chinese/coordination-01/t2 (cjk 0.000); chinese/coordination-01/t3 (cjk 0.000); chinese/coordination-02/t1 (cjk 0.000); chinese/coordination-02/t2 (cjk 0.000); chinese/coordination-02/t3 (cjk 0.000)

## Failed / errored calls

- english/codegen-02/t3: tests failed: XIV'

solution.py:68: ValueError
=========================== short test summary info ===========================
FAILED test_solution.py::test_subtractive - ValueError: invalid Roman num
- english/planning-01/t1: missing keywords: tests
- english/planning-01/t2: missing keywords: tests
- english/planning-01/t3: missing keywords: tests
- english/planning-02/t1: missing keywords: tests
- english/planning-02/t2: missing keywords: tests
- english/planning-02/t3: missing keywords: backup, tests
- english/tool-selection-02/t1: JSON mismatch: got {"arguments": {"include": "**/*.py", "pattern": "TODO"}, "tool": "grep_search"}
- chinese/code-analysis-01/t3: missing keywords: empty
- chinese/planning-01/t2: missing keywords: tests
- chinese/planning-01/t3: missing keywords: tests
- chinese/planning-02/t1: missing keywords: tests
- chinese/planning-02/t2: missing keywords: tests
- chinese/planning-02/t3: missing keywords: backup, tests
- chinese/multi-step-02/t2: expected '2', got '**2**'
- adaptive/planning-01/t1: missing keywords: tests
- adaptive/planning-01/t3: missing keywords: tests
- adaptive/planning-02/t1: missing keywords: tests
- adaptive/planning-02/t3: missing keywords: tests

_Rubric-check successes are weaker evidence than executable (pytest/exact) checks — see README.md limitations._
