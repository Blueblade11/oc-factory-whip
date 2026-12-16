# Bounded delegation (worker agents)

> **RETIRED (2026-12-16, issue #105):** the `worker-4b`/`worker-9b` agent
> definitions were removed from the live OpenCode config and this repository
> on owner directive. The llama-swap router entries (`qwen3.5-4b`/`qwen3.5-9b`)
> and all historical records below are preserved. This document remains the
> canonical protocol reference should the capability ever be re-registered
> (requires owner decision + #60 evidence).

Part of issue #53 (epic), board task PH5. Evidence: `.harness/evidence/PH5/`
(live-verified 2026-12-14/15). This document records the repo-portable design of
bounded worker delegation on the **existing harness** — no new supervisor, no
new engine. The governing decision is D-012 in `docs/DECISIONS.md`.

## Purpose

Bounded worker delegation lets the orchestrator hand ONE self-contained brief
to a small worker agent, which executes it and stops:

- **Workers**: `worker-4b` and `worker-9b` agent definitions
  (`agents/worker-4b.md`, `agents/worker-9b.md`), `mode: subagent`, model
  pinned to the llama-swap provider entries `basalt/qwen3.5-4b` /
  `basalt/qwen3.5-9b`.
- **One brief, then stop**: each dispatch is a single self-contained task
  brief (objective, file scope, acceptance criteria). Workers do not plan,
  re-plan, or expand scope; decomposition stays with the orchestrator.

## Disabled by default

Delegation is **off unless explicitly dispatched by the orchestrator under an
owner-authorized bounded batch**. Worker definitions and model registrations
provide capability only; they do not enable automatic routing or autonomous
delegation. D-012 supersedes D-010's serving-path hold only. It does not approve
general enablement: the PH6 comparison found no productivity benefit on the
tested small workload, so default-off remains mandatory unless the owner makes
a later, evidence-backed decision.

## Orchestrator discipline: yield / dispatch / drain / resume

The router enforces exclusive model residency, so a worker window and the
Qwen4 primary model cannot co-reside. The orchestrator therefore runs each
batch in four phases:

1. **Dispatch** the batch (one worker agent, one brief, isolated worktree).
2. **Yield** ALL inference — no Qwen4 calls of any kind until the worker
   completes in the background. Rationale: any Qwen4 inference mid-batch
   forces a swap (unload worker / load primary), churning VRAM and latency.
3. **Drain** — confirm via sampler/board evidence that the worker window has
   closed (process sampler shows the worker gone; board records completion).
4. **Resume** — review the worker's diff, run independent verification, and
   integrate in dependency order like any other completed work.

## Completion barrier

Early restore of the primary model is prevented by three cooperating
mechanisms: the llama-swap FIFO queue, Basalt's busy-on-unload semantics, and
the board's verification gate. PROVEN by the PH5 evidence:

- `w1-procs.csv` (210 sampler rows) and `w2-procs.csv` (197 rows): **0
  co-residency rows** in either window — no row ever shows a worker engine
  and the Basalt/Qwen4 engine resident simultaneously.
- `timings.log` + baseline checks: Basalt `loaded=True` confirmed restored
  **only after drain**, never mid-window.

## Worktree isolation reuse

Worker agents are listed in the `opencode-worktrees` plugin's `isolatedAgents`
(v0.2.2), so each batch runs in its own branch + worktree, same as any other
isolated coding agent. Both PH5 batches ran isolated:

- W1: branch `worktree-worker-4b-61cbqm`, commit `6256ed5`
- W2: branch `worktree-worker-9b-4wh2ia`, commit `25e4a3d`

## E2E result (PH5 live campaign)

A W0 resolution smoke (trivial brief, correct response, model routing proven)
preceded the two bounded batches. Both batches ran the identical brief
(`reverse_words` + 4 stdlib unittests):

| Batch | Worker model | Result | Window (local) | Sampler rows | Co-residency | VRAM peak |
|-------|--------------|--------|----------------|--------------|--------------|-----------|
| W1 | Qwen3.5-4B | 4/4 tests pass (worker-reported AND orchestrator-independent re-run) | 22:24:51–22:26:46 (~1m55s incl. load) | 210 | 0 | 5.2 GiB |
| W2 | Qwen3.5-9B | 4/4 tests pass (worker-reported AND orchestrator-independent re-run) | 22:27:17–22:29:04 (~1m47s incl. load) | 197 | 0 | 7.45 GiB |

VRAM peaks are worker-exclusive, within the 12 GiB budget. W2 implementation
was exact; test class/method naming varies within spec.

## PH6 productivity result

The controlled PH6 comparison is recorded in D-012 and
`.harness/evidence/PH6/COMPARISON.md`. For the tested three-module workload:

| Mode | Elapsed time | Correctness |
|------|--------------|-------------|
| Qwen4-only baseline | 75 s | 4/4 per module |
| Qwen3.5-4B workers | 273 s | 4/4 per module |
| Qwen3.5-9B workers | 269 s | 4/4 per module |

All modes achieved 12/12 correctness, all three independent verifier runs
passed, and no rework was required. Delegation was slower on this workload;
benefit on larger workloads remains unproven. This is evidence against
automatic/default delegation, not evidence that the worker capability or
exclusive-residency mechanism failed.

## Worker capability limits (observed)

- **Small-model scope**: workers handle localized edits, small functions,
  small test additions, simple transformations — not open-ended development.
- **Thinking-budget caveat (9B)**: the hybrid-thinking channel can consume a
  small `max_tokens` budget entirely (empty content). Delegation prompts must
  budget >= 1024 tokens for thinking-enabled calls or set
  `enable_thinking=false` explicitly (DECISIONS.md, PH4 entry).
- **No children**: workers cannot spawn sub-agents
  (`experimental.subagent_depth = 1`); if a task needs decomposition, the
  worker reports it as a BLOCKER for the orchestrator to re-plan.

## G7 statement (status update 2026-12-15)

Changes under `agents/**` require human review per the autonomous-merge
policy. PR #58 was reviewed and **merged by the owner** (merge commit
`c9236a3`; worker defs + this document rebased on D-012 in `71bf683`). The
review requirement was honoured — nothing under `agents/**` was merged
autonomously. The merge does not alter the bounded-worker constraints, the
benchmark results, or the default-off policy recorded above.

## Cross-links

- Issue #53 (epic) — board task PH5.
- D-012: `docs/DECISIONS.md` (serving-path resolution and PH6 measurement).
- Evidence: `.harness/evidence/PH5/` (E2E-SUMMARY.md, w1/w2-procs.csv,
  timings.log); `.harness/evidence/PH6/COMPARISON.md`.
- Worker registration: PR #57 / board PH4 (Qwen3.5-9B worker entry).
