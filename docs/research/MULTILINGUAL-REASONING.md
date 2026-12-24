# Adaptive Multilingual Reasoning — Research Review & Experiment Design

> Mission 2026-12-14: determine whether Qwen4 reasoning in English, Chinese, or a
> mixture can improve token efficiency / speed / quality while keeping user-facing
> responses English. **No assumption that Chinese is more efficient — measured, not
> assumed.** X001 deliverable (literature); architecture + design sections follow
> after X002/X003; results land in X004/X005.

## 1. Research questions

- RQ1: For swift-qwen4 on Oscar-style tasks (code, debugging, planning, analysis,
  coordination), does Chinese reasoning reduce generated tokens at equal success?
- RQ2: Does the effect hold outside mathematics (the literature's main domain)?
- RQ3: Is an adaptive/mixed strategy better than either fixed mode, and at what
  switching overhead?
- RQ4: What are the failure modes (style trade-offs, compliance, degeneration)?

## 2. Literature (primary sources, URLs verified 2026-12-14)

### 2.1 EfficientXLang — the anchor study
- **Paper:** Ahuja, Vaddamanu, Patra — *EfficientXLang: Towards Improving Token
  Efficiency Through Cross-Lingual Reasoning* — EMNLP 2025 Findings.
  https://arxiv.org/abs/2507.00246 · https://aclanthology.org/2025.findings-emnlp.845/
- **Code (MIT, official):** https://github.com/microsoft/EfficientXLang
- **Findings:** on 4 math datasets × 7 languages × {DeepSeek R1, Qwen2.5, Qwen3},
  reasoning in non-English languages **reduces token usage while preserving
  accuracy**; gains persist after translating traces back to English → genuine
  reasoning-style change, not surface compression. Effect size **depends on the
  model's multilingual strength**.
- **Methodology worth borrowing:** identical problems across languages; paired
  per-item CN/EN token ratios; GPT-4o pairwise trace judge with position-swap
  (`run_comparison.py`); binomial significance testing (`binomial_test.py`);
  optional trace translation to separate style from segmentation
  (`translate_reasoning_traces.py`).
- **Caveat:** math domain only; judge-based quality claims carry LLM-judge bias.

### 2.2 Reasoning hub languages — English and Chinese are hubs
- *Language Matters: How Do Multilingual Input and Reasoning Paths Affect Large
  Reasoning Models?* — https://arxiv.org/abs/2505.17407
- LRMs default to a small set of **"reasoning hub" languages — English and
  Chinese — regardless of input language**; reasoning in hub languages improves
  math/knowledge accuracy by up to 26.8%; forcing **non-hub** languages degrades.
  Larger models (QwQ-32B, Qwen3-30B-A3B) reason in English even from non-English
  inputs → thinking language is decoupled from response language.
- **For us:** Chinese is a hub language for Qwen-family models → Chinese reasoning
  is plausible-efficient a priori, but hub status alone doesn't predict savings on
  our task mix; and "model writes English final answer regardless of thinking
  language" is already the natural behaviour (validates our mode design).

### 2.3 Qwen3-specific replication — the strongest signal, with honest caveats
- **Repo (MIT):** https://github.com/PastaPastaPasta/llm-chinese-english —
  *Qwen3 Uses 40% Fewer Tokens When Reasoning in Chinese* (MATH-500, 500 items,
  Qwen3-30B-A3B-thinking, temp 0.1, paired EN/ZH, full raw data committed).
- **Findings:** same 97% accuracy; **CN/EN completion-token ratio 0.612
  [95% CI 0.584–0.640]**; advantage scales with difficulty (L1 0.93 → L5 0.65;
  aggregate L5 0.53); largest in abstract domains (number theory 0.61,
  intermediate algebra 0.64) and smallest in prealgebra (0.91).
- **Mechanism decomposition (their estimate):** ~15–20% tokenizer density +
  ~20–25% **reasoning style** — English CoT is exploratory/self-doubting
  ("Wait, let me check…"), Chinese CoT direct and confident ("shows only the
  solution path"). McNemar χ²=68 on failure-pattern asymmetry.
- **Self-declared limitations (important for us):** single model family; math
  only; **ceiling effect** (97% solvable — differences at the capability edge
  unknown); contamination; and their H1 hypothesis: *exploratory English style
  may win on genuinely novel/hard problems where edge-case catching matters*.
  They also cite **cross-lingual collapse** (models drift to English mid-CoT,
  Park et al. https://arxiv.org/abs/2506.05850) and test-time language forcing
  (Yong et al. https://arxiv.org/abs/2505.05408) as the *common* pattern that
  Qwen3 unusually escapes.
- **Relevance:** closest available evidence to our exact model family; the
  complexity-scaling and style findings transfer as *hypotheses*, not facts.

### 2.4 The domain counter-evidence — coding may not benefit
- *Mythbuster: Chinese Language Is Not More Efficient Than English in Vibe
  Coding* — https://arxiv.org/abs/2604.14210 — on **coding** tasks Chinese is
  **not** more token-efficient; tokenizer table shows Qwen-family ZH/EN token
  ratio ≈ 1.025 for comparable coding content.
- Corroborating tokenizer measurements: Qwen docs (https://qwen.readthedocs.io)
  1 token ≈ 1.5–1.8 ZH chars vs 3–4 EN chars, but prose-level tests
  (https://markhuang.ai/blog/chinese-token-myth) find ZH prose can cost
  **+12%** tokens on Qwen tokenizers → any CoT savings must come from
  *reasoning style*, not segmentation.
- **For us:** Oscar's workload is code/agent-centric → we must measure coding
  tasks separately; do not generalise math results.

### 2.5 Mixed-language reasoning — supports the adaptive mode
- Son et al., *Pushing on Multilingual Reasoning Models with Language-Mixed
  Chain-of-Thought* — ICLR 2026 — https://arxiv.org/abs/2510.04230 — switching
  between English (anchor) and the target language inside CoT **consistently
  outperforms monolingual CoT**, with larger gains on reasoning-heavy tasks;
  trained/validated across 9 models (4B–35B) incl. Qwen2.5 family.
- Related: *AdaMCoT* (AAAI 2026, adaptive pivot/symbolic-language selection per
  problem, https://ojs.aaai.org/index.php/AAAI/article/view/40678); *Rewrite
  What Matters: Adaptive Multilingual Query Rewriting*
  (https://openreview.net/forum?id=PtAxPfZLyk); *LANG* (ACL 2026, language-adaptive
  RL hints, https://aclanthology.org/2026.acl-long.2029.pdf).
- **For us:** adaptive mode = "natural switching without forcing" is literature-
  supported; no separate selector model needed (simple instruction-level policy).

### 2.6 Mechanistic background
- *Do Llamas Work in English?* — https://arxiv.org/abs/2402.10588 — internal
  "concept space" sits closer to English for English-dominated pretraining;
  explains why EN is the default hub but not why Qwen3's ZH style is terse.
- Survey: *A Survey of Multilingual Reasoning in Language Models* —
  https://arxiv.org/abs/2502.09457 (EMNLP 2025 Findings) — field map.

### 2.7 Qwen-family capability notes
- Qwen3 Technical Report — https://arxiv.org/abs/2505.09388 — 119 languages,
  36T tokens; thinking-mode budget control. Community reports (HF paper thread)
  of **degenerate repetition when reasoning in languages other than EN/ZH** →
  experiment restricted to EN/ZH (+mixed), no other languages.
- swift-qwen4 is a Qwen4-derived 35B-A3B MoE; **none of the above transfers
  automatically** — the benchmark measures, the literature only motivates.

## 3. Synthesis → hypotheses for X004

| # | Hypothesis (from lit) | Test |
|---|---|---|
| H1 | Chinese CoT reduces completion tokens at equal success on planning/analysis/math-like tasks | paired CN vs EN token counts + success checks |
| H2 | Coding/debugging tasks show no CN advantage (or negative) — domain dependence | per-category breakdown |
| H3 | Adaptive/mixed ≈ best-of-both with small switching overhead | adaptive vs both fixed modes, tokens + success + compliance |
| H4 | Style trade-off: direct CN style may miss edge cases at capability edge | success-rate guardrail; failure-case inspection |
| H5 | Model naturally stays in one language per task (no collapse) on Qwen-family | per-trace language-ratio analysis |

**Guardrails (from mission + lit):** success rate is never traded for tokens;
English final responses; code/identifiers/commands keep syntax; EN/ZH only;
no translation pipeline (model writes the English answer directly — hub
decoupling §2.2 makes this the natural behaviour); measured with the model's
own `usage` stats, never character counts.

## 4. Methodology choices borrowed (credited)

- Paired identical prompts across modes (EfficientXLang; PastaPastaPasta).
- Per-category reporting (their difficulty/subject scaling → our task categories).
- Language-compliance metric = CJK character ratio of the reasoning trace
  (their per-trace analysis); success = task-specific deterministic checks
  where possible (their exact-match + judge, upgraded to executable checks).
- Significance via paired tests on per-task ratios (their binomial/McNemar →
  we report medians + spread; n is small, so no over-claiming).

## 5. Status

- [x] Literature reviewed (this document) — X001 (`b263ce2`)
- [x] Architecture inspection — X002 (seams confirmed; EXP-001 design §1)
- [x] Strategy module + config — X003 (verifier PASS 7/7; merged `1a2cea5`)
- [x] Benchmark implementation + runs — X004 (run `full1`, 144 calls; data `b36217d`)
- [x] Results analysis - `docs/experiments/EXP-001-results.md` (X005); decision: chinese strategy rejected for production, adaptive retained opt-in, english default unchanged

## Canonical records
- [`../experiments/EXP-001-results.md`](../experiments/EXP-001-results.md),
  [`RESEARCH_JOURNAL.md`](RESEARCH_JOURNAL.md)
- Decisions: `.harness/DECISIONS.md`, [`../DECISIONS.md`](../DECISIONS.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues