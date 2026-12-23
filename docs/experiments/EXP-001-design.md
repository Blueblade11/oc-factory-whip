# EXP-001 — Adaptive Multilingual Reasoning: Design (draft)

> Status: DRAFT pending X002 architecture findings. Hypotheses in
> `docs/research/MULTILINGUAL-REASONING.md` §3. Feature is **experimental,
> disabled by default**; production behaviour unchanged.

## 1. Feature surface (X003)

Location: `tools/reasoning-language/` (new; no existing files touched).

- `strategies.py` — pure-Python, stdlib only:
  - `STRATEGIES: dict[str, str]` with keys `english|chinese|adaptive`.
  - `render(strategy) -> str` returns the instruction fragment (raises on unknown).
  - CLI: `python strategies.py render --strategy adaptive` (for humans/agents
    pasting into agent prompts), `python strategies.py validate --config c.json`.
- `config.schema.json` + `config.example.json`:
  `{"default": "english", "agents": {"<agent-name>": "english|chinese|adaptive"}}`
  — absence of an entry = disabled (current behaviour). `english` = no injection.
- `tests/test_strategies.py` — pytest-style asserts runnable via `python -m
  pytest` or the included `run-tests.ps1` (pytest may be absent → fallback
  asserts): valid strategies render; unknown rejected; every fragment mandates
  English final responses; chinese fragment mandates Chinese reasoning +
  code-preservation; adaptive fragment forbids forced switching.

### Instruction fragments (the product)

**chinese** (reason in Chinese, answer in English) — STRONG-EXPLICIT wording
(pilot 2026-12-14: the original permissive wording produced 0% reasoning
compliance on swift-qwen4; see EXP-001-pilot-compliance.md):
```
Reasoning-language strategy (experimental): You must conduct your ENTIRE internal reasoning and thinking process in Chinese (简体中文) for this task — every reasoning step, every consideration, written in Chinese. Code, identifiers, file paths, commands, formulas and technical terminology remain in their original form (never translate code or syntax). Your final response to the user must be in English.
```

**adaptive** (natural selection, no forcing):
```
Reasoning-language strategy (experimental): you may reason in English, Chinese,
or a mixture of both — whichever is most effective for each sub-task. Do not
force a language switch. Preserve technical terminology and precise reasoning;
keep code, identifiers, file paths and commands in their required syntax. Your
final response to the user must always be in English.
```

**english**: no fragment (feature disabled == current behaviour; benchmark uses
an explicit English-only instruction for controlled comparison — see §2).

### OpenCode integration seam (CONFIRMED by X002 inspection, OpenCode 2.5.1)
- **Custom agents** (`agents\*.md`): the Markdown body **is** the system prompt —
  appending the rendered fragment to an opted-in agent's body enables it
  per-agent, off-by-default (absence = no fragment). V2 config key is
  `agents.<id>.system` for new JSON agents; **there is no `prompt` field in V2**
  (deprecated V1 — do not use).
- **Built-in agents** (build/plan/general/explore): no clean per-agent seam —
  `system` would *replace* the built-in prompt; `request.body` overlays are
  schema-valid but not sent by the runner. Fallback: inject the fragment at
  **user-prompt level** via the harness task brief for harness-dispatched
  subagents (per task, fully opt-in).
- The module never edits configs itself; `render` output is copied in by the
  operator. Disabling = removing the fragment. No server, model, or routing
  changes; tool calls/structured outputs unaffected (fragment constrains
  reasoning language only).

## 2. Benchmark (X004)

Harness: `tools/reasoning-language/benchmark/` — Python 3.12 stdlib only
(`urllib` streaming SSE for TTFT; `usage` from response; `reasoning_content`
captured for language-compliance analysis). API: Basalt-Ada
`http://127.0.0.1:8080/v1/chat/completions`, model `swift-qwen4` (resident),
API key from `%LOCALAPPDATA%\Basalt-Ada\api-key.txt` (never logged).

Server capabilities confirmed from source (X002): SSE streaming yes;
`stream_options.include_usage: true` → usage-only final chunk; **reasoning
tokens count in chat usage** (changelog 0.7.2); `reasoning_content` in stream
deltas and non-stream message; `X-Request-Id` response header; `/props`
reports effective sampling defaults (record once at run start);
`return_progress` available. **No server restart needed** (hard rule respected:
no config/log-flag changes).

- **Factors:** mode ∈ {english, chinese, adaptive} × task × trial (3 trials,
  fixed seed order, temperature per server default — record actual params).
  Mode instruction = rendered fragment (english mode gets explicit
  "Reason and respond entirely in English." for symmetry; documented).
- **Task categories** (mission list → Oscar workload): code generation,
  debugging, codebase analysis (given-snippet), implementation planning,
  architectural reasoning, multi-step problem solving, tool selection
  (structured JSON tool-call), multi-agent coordination (dispatch plan).
  ~2 tasks/category = 16 tasks; identical prompt text across modes.
- **Success checks:** executable wherever possible (generated code →
  `compileall` + hidden pytest; debugging → fixed tests pass; tool selection →
  exact expected tool-call JSON; multi-step → exact answer; planning/
  architecture → rubric keyword coverage + verifier spot-review of samples).
  Success is the guardrail: a mode that saves tokens but drops success loses.
- **Metrics per call:** prompt/completion/total tokens (server `usage`),
  TTFT (first SSE delta), total time, success bool, CJK ratio of
  `reasoning_content` (compliance), CJK ratio of final content (must be ~0),
  retries (API errors), language-mix entropy for adaptive traces.
- **Outputs:** `results/<ts>/calls.jsonl` + `summary.md` (per-mode, per-
  category medians/ranges; paired CN/EN token ratios per task; compliance
  table). No character-count estimates anywhere.

## 3. Risks & guardrails
- Degeneration risk in non-EN/ZH languages (lit §2.7) → EN/ZH/mixed only.
- Long CoT → cap max_tokens (record if any call hits cap; re-run policy).
- Single-resident-model rule → benchmark is read-only inference; no /v1/load.
- Judge bias → deterministic checks first; LLM/verifier review only as
  spot-check, never sole criterion for token claims.
- Cost: ~16 tasks × 3 modes × 3 trials ≈ 144 calls; run as background job
  with resumable checkpoint file.

## 4. Delivery (X005)
Feature branch `feat/adaptive-multilingual-reasoning` → PR with overview,
research refs, methodology, measured results, limitations, enable/disable
instructions. Docs synced; OSCAR_STATUS + backlog updated; verifier pass.

## Canonical records
- [`EXP-001-results.md`](EXP-001-results.md),
  [`../research/MULTILINGUAL-REASONING.md`](../research/MULTILINGUAL-REASONING.md),
  [`../research/RESEARCH_JOURNAL.md`](../research/RESEARCH_JOURNAL.md)
- Decisions: `.harness/DECISIONS.md`, [`../DECISIONS.md`](../DECISIONS.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues