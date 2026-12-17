# Research Journal — external engineering for the Oscar harness

> Ongoing log of external investigations. Each entry: project/author, source URL,
> pattern, how it works, strengths/weaknesses, applicability to Oscar, complexity/risk,
> license, and the accept/reject/defer decision. Concepts are adapted, never copied.

---

## R-001 — OpenHands (All Hands AI) — event-sourced state + condenser system
- **Sources:** https://github.com/All-Hands-AI/OpenHands · https://docs.openhands.dev/sdk/arch/condenser · paper: https://arxiv.org/abs/2511.03690 (Smith et al., 2025) · PRs #2021, #5306, #7578
- **Pattern:** all interaction is immutable events in an append-only EventLog; `ConversationState` is the single mutable source; condensation is recorded **in the event stream** as `Condensation` events (`forgotten_event_ids` + summary), and a `View` is a read-time projection applied on top — so any truncated history is deterministically reproducible from the log after reload. `LLMSummarizingCondenser`: keep first N + last M events, LLM-summarize the middle, target `max_size // 2`; triggers on threshold **or** on context-window-exceeded errors.
- **Strengths:** crash-consistent replay; condenser statelessness (state lives in the log); graceful degradation path (truncation = same mechanism as condensers).
- **Weaknesses:** complexity; two-path persistence (base_state.json + event dir) has its own sync surface.
- **Applicability to Oscar:** HIGH conceptually. Oscar's `journal.jsonl` is already append-only event-sourcing and `tasks.json` a materialized snapshot — same shape. The borrowable delta: **recover/verify `tasks.json` from the journal** (journal as ultimate authority when the snapshot looks corrupt) and record compaction-style "view projections" if harness-level context views are ever added.
- **Comparison:** Oscar's engine already has atomic snapshot writes + append journal + corruption errors; missing only journal-derived rebuild.
- **Complexity/risk:** medium (rebuild logic + tests); risk contained by atomic writes already in place.
- **License:** MIT (no code copied; concept only).
- **Decision:** **DEFERRED** → backlog IMP-005 (journal-derived state rebuild). Revisit when a real corruption incident occurs or as scheduled hardening.

## R-002 — Claude Code (Anthropic) — graduated compaction pipeline + subagent isolation
- **Sources:** https://code.claude.com/docs/en/sub-agents · deep analysis: https://arxiv.org/abs/2604.14228 ("Dive into Claude Code")
- **Pattern:** five-layer compaction with **graduated degradation** (budget reduction → snip → microcompact → context collapse → full auto-compact), least disruptive first; compaction is **append-only** (boundary markers + summary events; stored history never mutated); subagents write **sidechain transcripts** (separate .jsonl) and return **summaries only**; agent teams coordinate via **file-lock inboxes** (zero-dependency, fully inspectable plain-text state); worktree isolation for coding subagents; per-subagent `autoCompactWindow`.
- **Strengths:** predictability via ordering; auditability (everything inspectable as files); context conservation discipline.
- **Weaknesses:** 5 interacting layers are hard to reason about (their own analysis admits it); token cost of isolated agents (~7× in agent teams).
- **Applicability to Oscar:** the file-based inspectable coordination Oscar already uses (board + journal + evidence files) matches their agent-team mailbox philosophy — validation, not change. The compaction-layer insight is upstream (OpenCode), already handled by FU.1's output-limit fix. Sidechain-transcript principle already holds (subagent reports return summaries; worktrees isolate).
- **Decision:** **ACCEPTED as validation** (no code change). The `preTokens`-style compaction metadata idea feeds IMP-002 (doctor compaction-log monitor).

## R-003 — LangGraph (LangChain) — checkpointers, durability modes, pending writes
- **Sources:** https://docs.langchain.com/oss/python/langgraph/checkpointers · https://github.com/langchain-ai/langgraph
- **Pattern:** checkpoint at every super-step boundary; **per-task pending writes** so successful nodes in a failed super-step are not re-run; durability modes `exit`/`async`/`sync` (performance↔consistency tradeoff made explicit); resume replays from the last checkpoint with completed task results restored; JSON-serializable task outputs required for checkpointing.
- **Strengths:** precise failure granularity; explicit durability dial; fault tolerance without re-running successful work.
- **Weaknesses:** in-memory default loses runs on restart (must pick SQLite/Postgres); replay semantics need idempotency discipline.
- **Applicability to Oscar:** Oscar's engine journals **every command** (claim/start/impl-done/verify/complete/reap) — effectively per-transition checkpointing, finer than super-steps. Atomic snapshot write = their "sync" mode. The pending-writes idea maps to: a task's evidence records are written as they happen (already true — `verify` persists per stage), so a mid-verification crash doesn't lose completed stages. **Confirmed already-aligned; no change.**
- **Decision:** **REJECTED as new work** (already equivalent); noted for future reference.

## R-004 — Letta / MemGPT (Letta AI; Packer et al.) — memory hierarchy as OS
- **Sources:** https://www.letta.com/blog/agent-memory/ · paper: https://arxiv.org/abs/2310.08560 · https://github.com/letta-ai/letta
- **Pattern:** context window treated as constrained memory; core (in-context, editable) / recall / archival (out-of-context, retrieved) tiers; the LLM manages memory via tool calls ("syscalls").
- **Strengths:** unbounded effective context; self-editing memory.
- **Weaknesses:** complexity; retrieval quality dependence; for a task-board harness the "conversation memory" problem is already externalized to files.
- **Applicability to Oscar:** LOW — Oscar persists task state in `.harness/` files by design (durable, inspectable), which is their archival tier implemented trivially. No memory-tool layer needed.
- **Decision:** **REJECTED** (architecture mismatch; files already serve the role).

## R-005 — resilient-multi-agent-orchestrator (pankajbaid567) — failure classification + reflection loop
- **Source:** https://github.com/pankajbaid567/resilient-multi-agent-orchestrator
- **Pattern:** planner → dependency graph → scheduler dispatching ready steps in parallel waves (`MAX_CONCURRENT_STEPS`); each step: execute → validate (deterministic checks, then LLM judge; verdict taken from scores not stated verdict) → retry with judge feedback under `MAX_RETRIES` → reflector (modify/decompose/skip/abort); provider errors **classified**: 4xx fails fast; 5xx/429/timeouts retried with backoff+jitter; model fallback chain + per-model circuit breakers; checkpoint after every wave.
- **Strengths:** explicit failure taxonomy drives retry policy; validation-before-retry prevents retrying garbage; budget/deadline stops.
- **Weaknesses:** LangGraph-coupled; LLM-judge adds cost/nondeterminism.
- **Applicability to Oscar:** MEDIUM. Oscar's retry is attempt-count → Blocked escalation with no failure taxonomy. Borrowable concept: **classify failure kind in the journal/notes** (e.g. `transient` vs `permanent`) so `reopen` guidance and any future auto-retry policy can differ. Oscar's verify stages already play the deterministic-validation role; the LLM judge is unnecessary (independent verifier role covers it).
- **Decision:** **DEFERRED** → backlog IMP-006 (failure-kind annotation in `fail`/verify-fail records). Low complexity; do after IMP-001/002.

## R-006 — Deep Agents on Render scaffold — durable orchestration wiring
- **Source:** https://github.com/render-examples/deepagents-on-render-py
- **Pattern:** orchestrator + `task`-tool subagents; Postgres checkpointer keyed by thread; subagents dispatched as separate workflow tasks with their own retries/timeouts; human-in-the-loop interrupts resume across restarts.
- **Applicability to Oscar:** LOW-MEDIUM — validates the "durable state + independently executed subagents + resumable interrupts" shape Oscar already has (board = durable state; OpenCode subagents = independently executed workers; Blocked/deferred = resumable gates). No external workflow infra wanted (single-server rule).
- **Decision:** **REJECTED as new work** (architecture already equivalent; no infra expansion per mission guardrails).

## R-007 — GSD Core (open-gsd/gsd-core, @opengsd/gsd-core) — spec-driven development / context engineering

- **Sources:** https://github.com/open-gsd/gsd-core (branch `next`); docs: https://docs.opengsd.net/core/introduction ; key files: `gsd-core/workflows/discuss-phase.md`, `gsd-core/workflows/discuss-phase/templates/context.md`, `docs/reference/context-md.md`, `docs/reference/plan-md.md`, `docs/reference/planning-artifacts.md`, `agents/gsd-plan-checker.md`, `gds-core/references/nyquist-compliance.md`, `docs/features/codebase-mapping.md`, `docs/features/existing-codebase-onboarding.md`, `docs/adr/1990-existing-code-onboarding.md`, `docs/CLI-TOOLS.md` (init commands), `gds-core/workflows/onboard.md`.
- **Pattern:** five-step phase loop Discuss -> Plan -> Execute -> Verify -> Ship; durable `.planning/` artifacts (PROJECT/REQUIREMENTS/ROADMAP/STATE/CONTEXT/RESEARCH/PLAN/SUMMARY/VERIFICATION/UAT); fresh-context subagents; `gsd-tools.cjs init <workflow> <phase>` JSON context payloads; `<required_reading>` gating; `gsd-plan-checker` across 8-12 dimensions with up to 3 revision iterations; brownfield onboarding via 4 parallel codebase mappers producing 7 docs + project researchers (stack/features/architecture/pitfalls) + synthesizer.
- **Strengths:** excellent pre-execution decision capture (numbered D-NN decisions, mandatory canonical refs); context-payload discipline; plan quality gate; brownfield discovery.
- **Weaknesses:** heavy process overhead (8-12 dimensions per plan); assumes 200k-token subagents; npm/install-based; would duplicate the factory's already-strong engine if adopted wholesale.
- **Applicability to Oscar:** MEDIUM-HIGH for concepts 1, 2, 4 (adapt templates/conventions); LOW for concept 3 as a full gate (factory already verifies post-hoc); architecture mismatch if installed as a system.
- **Comparison:** Factory already covers task graph, file claims, verification stages 1-6, worktree isolation, journal recovery, receipt gates, merge admission; missing numbered decision blocks, required-reading contract, brownfield discovery, pre-dispatch plan quality gate.
- **Complexity/risk:** low-medium for docs/templates (Areas 1, 2, 4); medium for Area 3 (process overhead). Risk contained by keeping it opt-in and docs-only.
- **License:** MIT (concepts adapted, never copied; no code installed).
- **Decision:** **ADAPT (small) Areas 1, 2, 4; DEFER Area 3.** See `docs/research/GSD-CORE-ADOPTION.md`.

## R-008 - Z006 Qwen3.5-4B worker vs Qwen4 baseline benchmark (serialized inference, overhead charged)

- **Date:** 2026-12-17
- **Issue:** #146 (umbrella #9, depends on Z003; gate default-disabled)
- **Method:** Deterministic 10-task programmatic suite (arithmetic, JSON schema, instruction-following, tool-call, coding, needle, classification, JSON-array, format). Same prompts/acceptance for both; temperature 0, max_tokens 512; single run. Baseline: `qwen4-local` via Basalt-Ada `http://127.0.0.1:8080`. Worker: Qwen3.5-4B GGUF (`Qwen3.5-4B.gguf`, cached) via `llama-server` `http://127.0.0.1:8081` with swap lifecycle (unload qwen4-local -> start worker -> run suite -> stop worker -> restore qwen4-local in `finally`). Swap/coordination overhead measured and charged to worker total.
- **Results:** Qwen4 10/10 (100%), suite 5851 ms, 590 prompt / 464 completion tokens. Worker 8/10 (80%), suite 25697 ms, overhead 21816 ms, charged total 47513 ms, 585 prompt / 3110 completion tokens. Worker failures: T04 (exact-5-words instruction; reasoning exhausted max_tokens) and T09 (JSON array; reasoning exhausted max_tokens). Tool-call passed on both.
- **Comparison:** Worker underperformed on success (-20 pp), used ~6.7x completion tokens and ~8.1x charged total time (4.4x suite-only). No success-for-tokens trade in its favor.
- **Limitations:** Single run, small suite (10 tasks), no agent-loop/coordination load (worker called directly via API; delegation gated off by default). KV/cache not production-representative. Not production enablement.
- **Decision:** **REJECTED for production enablement (measurement only).** Gate stays disabled. Evidence: `.harness/evidence/Z006/` (results JSON, raw per-task responses, run logs).

---

## Summary of decisions
| Idea | Source | Decision | Backlog |
|---|---|---|---|
| Journal-derived state rebuild | R-001 OpenHands | deferred | IMP-005 |
| Compaction-log health monitor | R-002 Claude Code | accepted (ties to FU.1 follow-up) | IMP-002 |
| Failure-kind classification | R-005 resilient-orchestrator | deferred | IMP-006 |
| Reap fail-safe for corrupt identity | internal verifier obs. 2a | accepted | IMP-001 |
| Memory hierarchy / judge / infra | R-003/R-004/R-006 | rejected (mismatch/equivalent) | - |
| GSD Core spec-driven/context engineering | R-007 | adapt (Areas 1,2,4) / defer (Area 3) | GSD001 |
| Qwen3.5-4B worker vs Qwen4 baseline (serialized, overhead charged) | R-008 / Z006 (#146) | rejected for production enablement; gate stays disabled | - |
