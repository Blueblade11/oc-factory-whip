# Cost Practices (T221-T223 / #305)

**Date:** 2026-12-21  
**Status:** guidance recorded (doc-only). No live config, no agent/module code, and no server/process state changed.  
**Scope:** three cost levers from the 2026-12-21 usage-reduction audit (evidence recorded outside the repo: `D:\usage-reduction-investigation\findings-2026-12-21.md`). This document is the T221-T223 deliverable under D-209/D-210; it does not copy CSV rows, request IDs, user IDs, or audit session IDs into the repo.

## Evidence baseline (from the audit)

The audit covered a 48-minute request-log slice (1,000 requests, all succeeded, no errors/retries): 4,865,646 input tokens, 556,649 output tokens, 301,150 reasoning tokens, 71,532,032 cache-read tokens, 0 cache-write tokens, logged cost 0.2637 (units as logged). Cache reads dominated token accounting (~15x uncached input). 501/1,000 calls ended with `tool_calls`; 249 calls were on the paid `hy4-flash` model and accounted for essentially all logged cost. The 25 `hy4-flash` calls above 20k input tokens accounted for 64% of total logged cost.

Root-cause context (already recorded): the largest early spike was auto-compaction on a long-lived paid session (a full-conversation summary request), not a normal user prompt. T219 raised `compaction.buffer` from 30% to 45%; T220 evaluated compaction model routing / `keep.tokens` and made no config change (see `docs/workflow/compaction-cost-routing.md` and D-208).

## 1. Cache warmth (T221)

### Evidence

- Cache-write tokens were **0** across the audited slice; cache reuse was observed only as cache reads after context had already been established.
- Two oversized cold first-turn calls on the paid `hy4-flash` model showed ~145.8k and ~253.8k uncached input tokens with only ~0.8k/1.3k cache-read tokens (logged cost 0.0103 and 0.0184). Immediately after, the same sessions settled to ~400-800 uncached input tokens with ~147k cache-read tokens per call - the cached profile.
- The cost concentration is consistent: large cold/rehydrated requests dominate paid cost, while steady-state cached turns are cheap.

### Recommended practice

- **Establish cache warmth deliberately before expensive work.** When a large stable context must be sent on a paid model, prefer a short warm-up call that carries the same stable prefix/context on the same model/provider path first, so subsequent calls can reuse the cached prefix.
- **Free-tier first pass is a possible warm-up only with caveats.** Sending the large context once through a free tier may help if the provider shares prompt-cache state across the same underlying model/path; it does not help if cache is isolated by model, tier, session, or account route. Because the audit shows 0 cache-write tokens and no provider cache contract, treat cross-tier warm-up as an experiment, not a guaranteed saving.
- **Avoid accidental cold starts.** Do not introduce avoidable prompt-prefix churn (reordering stable instructions/files, unnecessary fresh sessions, or large context rebuilds) right before paid-model work.
- **After compaction/recovery, expect a cold turn.** A post-compaction context re-send is effectively a cold/rehydrated request; plan for it (T219/T220 cover compaction controls) rather than assuming cache warmth survives.

### Expected saving

- **Mechanism:** convert a cold paid turn (hundreds of thousands of uncached input tokens) into a steady-state cached turn (hundreds of uncached input tokens plus cache reads).
- **Evidence-based magnitude:** the two observed cold calls cost 0.0287 of 0.2637 logged cost (10.9%) in two requests. If a comparable 253.8k-input cold call becomes a ~700-uncached-input cached call, uncached input for that turn drops by ~99.7% (provider pricing/caching policy determines the actual money saving).
- **Confidence:** medium for same-path warm-up reducing uncached input; low for free-tier-first-pass producing durable cross-tier reuse (unproven).

### Limitations / uncertainty

- Cache behavior is inferred from token accounting (0 cache writes, large cache reads later), not a provider guarantee.
- Unknown: cache TTL, cache key scope (model/tier/session/prefix/route), whether warm-up survives compaction, and whether free and paid routes share cache.
- A warm-up call has its own cost/latency; a warm-up on the paid model is only worthwhile when it prevents a larger cold rehydration.
- No live A/B measurement was run in this task; this is evidence-based guidance, not a verified runtime change.

### How to verify

1. Capture a before/after request-log slice outside the repo for a controlled cold start (same model/provider path, same stable context).
2. Record first-turn uncached input, cache-read tokens, and logged cost; perform one deliberate warm-up; then run the real turn.
3. Confirm the real turn shows materially lower uncached input and materially higher cache-read tokens than the cold baseline.
4. Repeat after a compaction/restart boundary to measure cache durability.
5. Keep logs/IDs outside the repo; commit only summarized, non-sensitive conclusions.

## 2. Session reuse (T222)

### Evidence

- The audit window was a 48-minute slice of sessions that had been running for days (confirmed by local OpenCode session metadata outside the repo). Two long-lived sessions carried most of the workload (424 and 322 calls; ~35.5M and ~23.2M cache-read tokens respectively).
- New/rehydrated large sessions re-pay cold-cache cost: the observed cold paid turns occurred when large context was re-sent with near-zero cache reads.
- Auto-compaction on a long-lived paid session produced a 253.8k-input compaction/recovery spike. T219 reduced compaction frequency pressure by raising `compaction.buffer` to 45%; T220 kept `keep.tokens` at 15000 and did not route compaction to a free model because safety was not proven.

### Recommended practice

- **Reuse an existing session for continued work on the same context.** Prefer resuming a live session over starting a fresh session that requires rehydrating a large prompt.
- **Compact deliberately at natural boundaries.** When context must shrink, prefer an intentional compaction/reset point (after a milestone, with a clear handoff summary) over waiting for auto-compaction at an inconvenient moment.
- **Keep current conservative compaction settings.** Retain `compaction.buffer = 45%` and `compaction.keep.tokens = 15000` (current live config, per T219/D-208/T220) unless a future change is proven safe. Do not lower `keep.tokens` speculatively; it does not address the full-conversation compaction-request root cause.
- **Start a fresh session only when justified.** Use a new session for genuinely stale/conflicting context, a different task domain, or when a compacted summary would be safer than carrying over noise. Do not start a new session merely for tidiness.

### Expected saving

- **Mechanism:** avoids repeated cold-cache ramps and avoids unnecessary full-context rehydration on paid models.
- **Evidence-based magnitude:** the dominant paid-cost events in the audit were large cold/compaction-related rehydrations; steady-state reused sessions were ~700 uncached input tokens plus cache reads. Avoiding one 253.8k-input paid rehydration saves ~253k uncached input tokens on that turn (cost impact depends on model pricing).
- **Confidence:** high for avoiding cold-start rehydration; medium for reducing compaction incidents (compaction still occurs in long-lived sessions).

### Limitations / uncertainty

- Long-lived sessions accumulate context and eventually trigger compaction; reuse trades cold-start cost for eventual compaction risk.
- Cache-read growth in reused sessions is mostly accounting for stable cached context, but it still reflects large prompts being processed.
- No automatic session-reuse policy is implemented in code; this is operator/dispatch guidance.
- Cross-session reuse is constrained by task isolation and safety (unrelated tasks should not share stale context).

### How to verify

1. For the same task class, compare a resumed session against a fresh session (logs outside repo).
2. Measure first-turn uncached input, cache-read ratio, total paid-model calls, and whether auto-compaction fired.
3. Confirm resumed sessions avoid the cold rehydration profile (large uncached input + near-zero cache reads) seen in the audit.
4. Record only aggregate metrics in-repo; keep session IDs/request logs outside the repo.

## 3. Tool-call batching (T223)

### Evidence

- 501 of 1,000 audited calls ended with `tool_calls` (roughly half). Each extra tool round-trip re-sends context and adds another model turn.
- The audit's existing recommendation was to batch related tool reads and keep output caps in place. The 2026-12-20 context-optimisation work had already set output caps; this task confirms them as current/read-only.

### Recommended practice

- **Batch independent reads/searches.** When files/queries are known up front, issue parallel tool calls in one turn instead of sequential single-file peeks.
- **Read narrowly.** Use targeted `grep`/`glob` to locate relevant code before reading files; read only needed sections/files.
- **Avoid redundant round-trips.** Do not re-read unchanged files or repeat the same search without a reason; reuse information already in context.
- **Keep outputs bounded (current caps, read-only).** `tool_output.max_lines = 400` and `tool_output.max_bytes = 20480` are the current live caps (verified by Oscar, 2026-12-21; read-only for this task). Do not write or change these values in config.
- **Prefer one structured batch over many micro-calls.** For example, read a small set of related files in parallel, then act, rather than read-act-read-act in a long serial chain when the reads are independent.

### Expected saving

- **Mechanism:** fewer tool round-trips mean fewer model calls that resend context.
- **Evidence-based magnitude:** with ~50% of calls ending in `tool_calls`, batching independent calls can materially reduce call count. Illustratively, collapsing two sequential read turns into one removes one full context resend; across a long session this compounds.
- **Confidence:** medium. The direction is clear from the audit, but the actual reduction depends on task shape and how many calls are truly independent. No live A/B measurement was run in this task.

### Limitations / uncertainty

- Dependent steps cannot be parallelized (later calls need earlier results).
- Over-batching can reduce correctness or produce oversized outputs; caps mitigate size but not relevance.
- Some tool churn is necessary (verification, iterative debugging, confirming edits).
- This guidance does not change model behavior or config; savings require disciplined tool use.

### How to verify

1. Pick a representative task and count tool-call turns / total requests before and after batching.
2. Confirm the task outcome is unchanged and no required reads were skipped.
3. Review request logs outside the repo for the share of calls ending in `tool_calls` and for total request count.
4. Spot-check that outputs remain within the existing 400-line / 20480-byte caps and that no config keys were changed.

## Non-goals / constraints

- No live config changes (tool-output caps, compaction settings, model pins, and all other keys remain untouched).
- No process/server control (no start/stop/restart/load/unload).
- No model identifiers added under `agents/**` or `modules/factory-core/**`.
- No G7 paths changed (`agents/**`, `config/**`, `.github/**`, doctor/bootstrap/backup/restore scripts untouched).
- No CSV rows, request IDs, user IDs, or audit session IDs added to the repo.

## References

- Audit (outside repo): `D:\usage-reduction-investigation\findings-2026-12-21.md`
- Prior compaction decisions: `docs/workflow/compaction-cost-routing.md` (T220 / D-208), `docs/DECISIONS.md` D-208
- Worker dispatch/cost context: `docs/workflow/worker-model-allocation.md`
- Related issues: #305 (T221-T223), #299/#300/#301/#303 (free-tier/dispatch defaults, separate scope)

## 4. Billing boundary - local DB vs gateway console export (T240 / #332)

Standing note for audits involving `opencode-go` (gateway-billed) traffic:

- **Local OpenCode DB rows carry no dollar values for `opencode-go` traffic.** The local session DB (`opencode.db`, `session_message.data.cost` / token fields) records request/token accounting but is not an authoritative billing ledger for gateway-routed `opencode-go` usage.
- **The OpenCode console usage export is the authoritative billing source** for gateway-billed traffic: `GET https://opencode.ai/console/api/v2/usage/export?range=7d|30d|90d` (declared period required).
- **Do not reconcile the two naively.** Local DB and gateway export differ in scope, clock, model attribution, and pricing units. Use local token rows for usage-shape investigation; use the gateway export for billed dollars. Any mapping is best-effort context only.
- **Tooling:** `python tools/console-usage-export.py --range 30d --token-env OPENCODE_CONSOLE_TOKEN --out <out-dir>` fetches the export (token read at runtime; never logged/committed) and can map gateway records to local token usage where possible (`--db <opencode.db snapshot>`). For offline/hermetic review, pass `--input <export.json>`.
- **Audit template:** see `docs/workflow/usage-audit-template.md` for the standing report skeleton and billing-boundary checklist.
