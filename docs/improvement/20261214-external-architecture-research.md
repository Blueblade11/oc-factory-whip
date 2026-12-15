# External Agent-Architecture Research Report

> **DEFERRED (owner directive 2026-12-14):** frozen historical research record;
> self-improvement is not an active objective. Preserved, not acted upon.

**Date:** 2026-12-14 · **Initiative:** overnight mission — OC Harness quality & continuous improvement
**Method:** web research on publicly documented systems; every claim below is sourced. Facts vs hypotheses are marked. Adaptation verdicts are Oscar's judgement, to be validated by measurement before adoption.

## 1. Systems examined

| System | What it is | Primary source |
|---|---|---|
| OpenHands (ex-OpenDevin) | Open event-stream agent platform; V0→V1 SDK migration (arXiv:2511.03690) | paper + public repo docs; third-party architecture write-ups |
| SWE-agent | LM-agent + Agent-Computer Interface (ACI) for repo-level fixes | paper (ACI-for-SWE) + swe-agent.com docs |
| Claude Code | Anthropic's terminal agent: CLAUDE.md scopes, subagents, hooks, compaction funnel | Anthropic best-practices + community engineering write-ups |
| OpenAI Codex (cloud) | Sandbox-per-task agent; test-loop-as-reward; PR-as-deliverable | public docs/guides |
| Aider | Git-native pair-programming CLI: repo map, architect/editor modes, per-turn commits | aider docs + guides |
| Reflexion / self-evolving agents research | verbal self-reflection → episodic memory; experience retention across tasks | arXiv:2303.11366; arXiv:2608.03392 survey |
| Anthropic "Building Effective Agents" | pattern taxonomy (chaining, routing, parallelization, orchestrator-workers, evaluator-optimizer) | Anthropic guide + multi-agent research system post |
| Benchmarks: SWE-bench Verified, Terminal-Bench 2.0 | hidden-test grading; end-state verification | official harness docs + comparative analyses |

## 2. Techniques worth adopting (ranked by expected value for OC Harness)

### T1. Failure-lesson loop (Reflexion pattern) — HIGH value
- **Problem it solves:** retries repeat the same mistakes; journal records failures but nothing consumes them (audit area 2/10).
- **How others do it:** Reflexion converts a failed trajectory into a verbal lesson stored in episodic memory and re-injected into the next attempt; frozen model, no fine-tuning. The 2608.03392 survey's core finding: a *retained* change counts as self-improvement only if it demonstrably benefits later decisions.
- **Evidence:** published gains (HumanEval 80%→91% per multiple sources); ablation caveat — reflection without a reliable evaluator signal eliminates the gain entirely (multiple sources agree). Our verifier gate + engine test suite IS that reliable signal, so the precondition holds.
- **OC adaptation:** on `fail`/verify-fail, the brief's `-Note` root-cause becomes a structured lesson keyed by task id + files; `next`/dispatch injects prior lessons for the same task/files into the new brief. Engine-side: journal already has the data; needs a lessons query + brief-injection convention (process rule first, engine feature second).
- **Expected benefit:** fewer repeated failures on retry (attempt-limit escalations dropped). **Complexity:** low (process rule + small `lessons` query). **Risk:** overgeneralized memories (survey's warning) → lessons must be scoped to task+files and expire on Completed. **Measure:** attempt-count distribution per task, escalation rate, from journal.

### T2. Stuck detection (OpenHands pattern) — HIGH value
- **Problem it solves:** agents looping/ineffective are invisible until reap (pid-dead) or human notice.
- **How others do it:** OpenHands ships stuck detection for five recurring loop patterns that auto-breaks the cycle.
- **Evidence:** shipped feature in a 70k-star production platform (multiple sources).
- **OC adaptation:** reap already handles dead pids; add a *liveness-without-progress* check: InProgress task whose journal shows no activity in N minutes (and worker pid alive) → flag to orchestrator (not auto-requeue — false positives are costly with local models). Needs H005's journal event granularity (per-command events exist; per-progress events don't).
- **Expected benefit:** earlier intervention on stalled workers. **Complexity:** medium. **Risk:** flagging healthy long tasks → threshold must be configurable per task. **Measure:** false-positive rate of flags; time-to-detection vs today.

### T3. Internal eval suite for agent behaviour (benchmark discipline) — HIGH value
- **Problem it solves:** prompt/instruction changes (agents/*.md) have no regression net; only the engine has one (103 assertions).
- **How others do it:** SWE-bench Verified = human-validated tasks graded by hidden fail-to-pass + pass-to-pass tests, **no LLM judge at grading**; Terminal-Bench = end-state verification. Community consensus: "public benchmarks are a filter, internal evals are the verdict."
- **Evidence:** official harness design docs; the grading-is-deterministic principle is consistent across sources.
- **OC adaptation:** a `tools/evals/` directory of fixed board scenarios (init→add→dispatch→fail→retry→complete sequences with deterministic expected end-states) run against the engine + (optionally) a scripted agent-role prompt contract. Engine-side scenarios extend harness-tests.ps1 philosophy; agent-prompt evals need a model call per trial → expensive locally; start with engine scenarios only.
- **Expected benefit:** regressions caught pre-merge (currently caught by verifier rounds — reactive). **Complexity:** medium. **Risk:** eval drift from engine changes (mitigation: version them like the engine). **Measure:** regressions reaching main vs caught in eval.

### T4. Compaction funnel discipline (Claude Code pattern) — MEDIUM value
- **Problem it solves:** auto-compaction is lossy; early decisions vanish mid-session (our own D3/F4 findings and the 20261214 audit corroborate).
- **How others do it:** Claude Code compacts in stages — lossless first (prune stale tool results), then distill to structured notes, LLM summary last; durable state lives in files (CLAUDE.md re-injected, TODO files, hooks for backup/restore). OpenHands' Condenser pipeline is the same idea (prune → summarize → window).
- **Evidence:** Anthropic guidance + community profiling (auto-compact threshold behaviour) + OpenHands design.
- **OC adaptation:** we already do the file-state part (board + CHECKPOINT FR-07 + PROJECT_STATE rendering). Gap: our compaction config is live-server-side (65536/30%/15000, verified) and engine-side there is no "checkpoint before compaction" trigger. Process rule: orchestrator runs `checkpoint` before long unattended stretches (cheap, already built). No engine change needed.
- **Expected benefit:** fewer lost decisions across compaction. **Complexity:** trivial (process rule). **Risk:** none. **Measure:** post-compaction recovery incidents (should trend to 0).

### T5. ACI-style minimal interfaces (SWE-agent) — MEDIUM value, already largely honoured
- **Problem:** complex command surfaces increase agent error rates.
- **How others do it:** SWE-agent raised SWE-bench Lite 11.0%→18.0% with the *same model* purely via interface design (bounded outputs, few simple commands, summarized search). Principle: LM agents are a distinct user category.
- **Evidence:** paper + replication write-ups.
- **OC adaptation:** harness.ps1 verbs are already single-purpose with explicit errors; the test-suite-first culture matches. Gap check for future features: every new verb must stay one-concept (H003 checkpoint renders one artifact — good). Keep `next`/`list` outputs bounded (they are). No action beyond a design rule recorded in DECISIONS.
- **Measure:** agent command-error rate (exit≠0 from harness verbs) via journal.

### T6. Test-loop-as-reward / done-when (Codex) — MEDIUM value, partially built
- **How others do it:** Codex runs the repo's own test suite in a loop until green; the reward is concrete (suite passes when code runs) and citations point at verifiable terminal logs; delivery stops at PR for human review.
- **OC adaptation:** our verify gate already encodes done-when (acceptance criteria + stages 1–6 + evidence). Codex's *citation* idea matches our evidence-file discipline. Gap: nothing forces an implementer to run the suite before `impl-done` (verifier does it after). Process rule candidate: impl-done brief must cite suite output. Low complexity.
- **Measure:** verifier stage-3 first-pass rate.

### T7. Repo-map context (Aider) — LOW value for us
- Aider's tree-sitter repo map exists because its chat sends minimal repo context. Our sessions get PROJECT_STATE/TASKS/CHECKPOINT renders + file claims; a symbol-level map would add engine complexity for a single-model, board-driven system. **Reject** (record reasoning; revisit if context-construction incidents appear).

### T8. Orchestrator-workers / evaluator-optimizer (Anthropic patterns) — CONFIRMATION, not adoption
- OC Harness already implements both (orchestrator dispatches; implementer generates, verifier evaluates). Anthropic's key insight — generation and evaluation are different cognitive tasks, so separate the agents — validates our implementer/verifier split. Their warning applies: evaluator-optimizer "turns circular with no reliable evaluation criterion" → our verifier independence rule (never fixes code, evidence-based) is load-bearing and must never be weakened by self-improvement changes.

## 3. Explicit non-adoptions (with reasons)

- **Docker sandboxes / cloud parallelism (Codex/OpenHands):** infrastructure complexity the mission forbids adding without demonstrated need; our worktree isolation covers the parallelism need locally.
- **Multi-model architect/editor split (Aider):** violates the single-resident-model constraint (Basalt-Ada router).
- **Wholesale framework adoption:** mission constraint — no parallel orchestration systems; OC Harness's deterministic PowerShell engine IS the differentiator (Anthropic: "deterministic code beats agents for high-frequency, low-complexity work").

## 4. Verified facts vs hypotheses

**Verified (sourced):** all §2 "how others do it" statements trace to cited public docs/papers. SWE-agent's 11→18% ACI effect; Reflexion ablation (reflection w/o reliable signal = no gain); Claude Code compaction funnel ordering; SWE-bench grading has no LLM judge; Codex test-loop-as-reward.

**Hypotheses (to measure before adoption):** T1's attempt-rate reduction in OUR setting; T2's false-positive rate at any threshold; T3's catch-rate vs reactive verifier catches. None of these is claimed as achieved.

## 5. Recommended next steps (feed into roadmap)

1. T1 as a process rule + journal `lessons` query (small engine feature, candidate for post-C005 board task).
2. T4 process rule (checkpoint before unattended stretches) — adopt immediately, zero cost.
3. T3 engine-scenario evals directory — schedule after central-engine tasks (touches harness-tests).
4. T2 after H005 telemetry exists (needs event granularity).
5. Continuous-improvement loop design (mission §5) must encode: every adopted technique gets a measurement plan; verifier independence is a permanent invariant; no self-modification of safety gates.