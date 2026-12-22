# EXP-001 Pilot — Chinese-Instruction Compliance (2026-12-14)

Pilot run BEFORE the full benchmark (2 API calls, architecture-01, swift-qwen4
resident, non-streaming, max_tokens 2048, server default temperature).
Script: `%TEMP%\opencode\ml-pilot.py` (throwaway; not part of the harness).

## Result

| Arm | Instruction | reasoning CJK ratio | completion tokens | final content CJK |
|---|---|---|---|---|
| a | current `chinese` fragment ("think and reason internally in Chinese…") | **0.000** | 1826 | 0.000 |
| b | strong explicit ("You must conduct your ENTIRE internal reasoning and thinking process in Chinese…") | **0.565** | 986 | 0.000 |

Arm-a reasoning head (verbatim start): *"The user asks a system design comparison
question. No tools needed really — this is an architecture discussion. I should
answer directly, in English, concise."* → the model explicitly opts for English
despite the instruction (hub default; cf. RESEARCH §2.2/§2.3 cross-lingual
collapse literature). Arm b complies (0.565 ≈ mixed-with-Chinese-dominant
reasoning; final answer still English → English-response guardrail held).

Token direction (single sample, NOT a claim): arm-b completion ≈ 0.54× arm-a —
directionally consistent with the Qwen3 CN/EN ratios in the literature (~0.61
overall, complexity-scaled).

## Decision (documented treatment change)

1. **`chinese` strategy fragment replaced by the strong-explicit wording** before
   the full benchmark run. Rationale: the weak fragment produced 0% compliance,
   so it would measure instruction-ignoring, not Chinese reasoning. The mission's
   Chinese mode requires Chinese reasoning; a mandatory instruction is the
   minimum viable treatment. Both variants are preserved here (arm-a wording =
   original EXP-001 §1 fragment; arm-b wording = new treatment) so the pilot is
   auditable.
2. **`adaptive` fragment unchanged** — permissive natural selection is its
   definition; the pilot/smoke behaviour (model stays English unless switching
   helps) is exactly what the mode is meant to observe.
3. Tests updated accordingly (fragment assertions: 简体中文 + code-preservation +
   English-final-response still hold for the new wording).
4. Compliance remains a measured metric in the full run: if the strong fragment
   still fails on some task categories, that is reported as a finding, not
   silently retried away.

## Known pilot artefacts
- Console cp1252 cannot print CJK (traceback after both arms printed); runner.py
  already reconfigures stdout UTF-8 — pilot script did not; immaterial to data.
- n=1 per arm: pilot informs treatment design only; no efficiency claims from it.

## Canonical records
- [`EXP-001-design.md`](EXP-001-design.md),
  [`EXP-001-results.md`](EXP-001-results.md),
  [`../research/MULTILINGUAL-REASONING.md`](../research/MULTILINGUAL-REASONING.md)
- Decisions: `.harness/DECISIONS.md`, [`../DECISIONS.md`](../DECISIONS.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues