# Compaction cost routing (T220 / #305)

**Date:** 2026-12-21  
**Status:** research + decision recorded; **no live config change applied** (not proven safe).  
**Scope:** lever 1 remainder from the 2026-12-21 usage-reduction audit (`D:\usage-reduction-investigation\findings-2026-12-21.md`). T219 already raised `compaction.buffer` 30% -> 45%. This note covers only (a) whether auto-compaction model routing is configurable, and (b) whether lowering `keep.tokens` below 15000 is safe.

## Evidence (read-only)

- Installed OpenCode: `opencode v2.6.6` (`opencode --version`).
- Config schema: `https://opencode.ai/config.json` (fetched 2026-12-21). Top-level `compaction` schema properties are only: `auto` (boolean), `background` (boolean), `keep.tokens` (integer >= 0), `buffer` (percent or integer), `prune` (boolean, deprecated). **No `model` field** on top-level `compaction`.
- Official docs: `https://opencode.ai/docs/compaction/` (fetched 2026-12-21). Confirms the same top-level fields and states: "By default OpenCode writes the summary itself, using the session's model. Set `agents.compaction.model` to use another model for summaries:" (example `agents.compaction.model = "anthropic/claude-sonnet-5-5"`). Also states: "If that model cannot be resolved, OpenCode falls back to the session's model."
- Schema confirms `agents` accepts any agent name with `Config.AgentEncoded` (`model` supported), so `agents.compaction.model` is a valid supported equivalent (not `compaction.model`).
- Provider/model `settings.compaction.type` (`summary` | `native`) is a different control (local summary vs provider-native compaction endpoint). It does **not** route compaction to a different model; native compaction uses the session's model/provider per docs.
- Live config (read-only): `C:\Users\<user>\.config\opencode\opencode.json` currently `compaction: { auto: true, background: true, buffer: "45%", keep: { tokens: 15000 } }`. No `agents.compaction` override is present. Top-level/orchestrator model are local Basalt pins (LOCAL mode) and were not touched.

## How compaction cost behaves (relevant mechanics)

- Docs: "When a session approaches the model's context limit, OpenCode summarizes the entire current conversation. It also keeps the most recent conversation, about 15,000 tokens by default, beside the summary..." and "Sending the full conversation lets the summary request reuse the normal request's prompt cache..."
- Therefore the compaction request size is driven by the full conversation being summarized. `keep.tokens` controls how much recent conversation is *retained after* compaction, not the size of the compaction summary request itself.
- The audit's verified cost spike was an auto-compaction on a paid `hy4-flash` session (large full-conversation compaction request). Lowering `keep.tokens` would not have prevented that compaction request; it would only reduce post-compaction retained context (marginal follow-on effect) at the cost of losing recent detail.

## Decision 1 — compaction model routing

**Supported?** Yes — via `agents.compaction.model` (v2.6.6 docs + schema). Not via top-level `compaction.model`.

**Apply now?** **No (not proven safe).** A config change was considered but not applied because the task requires "proven safe" and the following risks are unresolved by static evidence alone:

1. **Rate-limit / failure behavior:** free opencode-go models can return 429/quota errors. The compaction docs document "too long" recovery (retry once, no switch to summary for native overflow), but do not document safe behavior when the configured compaction model is rate-limited/unavailable during background compaction. A failed/misbehaving compaction path risks stalled or degraded sessions.
2. **Quality not verified live:** compaction is lossy and summary quality matters. No live compaction run was executed against a free model in this task (research/decision only), so quality is not proven equivalent.
3. **Scope of effect:** `agents.compaction.model` applies to compaction summaries globally. That changes compaction behavior for every session/model (including local Basalt sessions) — beneficial for paid-cost avoidance but a cross-session behavior change that needs deliberate validation.

**Candidate (for a future proven-safe trial):** none currently qualified. `opencode-go/subq-savant-1.4-free` was previously listed here as free, but is deprecated and no longer served by opencode-go as of 2026-12-24 (models.dev PR #17679; live models endpoint omits it); do not use it. The remaining free models (`opencode-go/beam-contributor`, `opencode-go/iceman-contributor-free`) are unverified for compaction safety. Any trial must: back up config; change only `agents.compaction.model`; validate JSON; read back; confirm a one-key nested diff; verify a real compaction completes on the chosen free model; keep rollback ready.

**Net:** mechanism exists; safe-to-apply is **not proven** by this static audit. No config change made.

## Decision 2 — lower `keep.tokens` below 15000

**Decision: keep at 15000 (no change).**

Rationale:
- 15000 is the documented default and the current live value.
- Lowering `keep.tokens` reduces retained recent context after compaction (higher context-loss risk: recent tool results/decisions/file details summarized away sooner).
- It does **not** address the verified root cause (full-conversation auto-compaction request on a paid model); the expected saving is marginal/indirect at best.
- No conservative lower value is proven safe for this project's long-running mixed local/cloud sessions. The task allows change only when a conservative safe value is proven; none was proven.

## Live config state

**Untouched.** No write was performed against `C:\Users\<user>\.config\opencode\opencode.json`. Verified current compaction block remains: `auto=true`, `background=true`, `buffer="45%"`, `keep.tokens=15000` (read-only confirmation during this task).

## Constraints / compliance

- No CSV/request-log data or session IDs copied into the repo.
- No model identifiers added under `agents/**` or `modules/factory-core/**`.
- No G7 paths changed (`agents/**`, `config/**`, `.github/**`, doctor/bootstrap/backup/restore scripts untouched).
- No process/server control; no /v1/load|/v1/unload.
- No model pins, buffer, auto/background, or any other config key changed.
