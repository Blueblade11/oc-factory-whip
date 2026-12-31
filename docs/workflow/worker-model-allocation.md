# Worker Model Allocation — Depth-Based Dispatch Chain

Owner directive 2026-12-18 (supersedes 2026-12-17 strict tier order for dispatch). Governs **temporary grunt-work workers only** (dispatched subagents); not Oscar's primary model, the read-only `plan` (Perry) agent, or mandatory independent verification unless dispatched as a subagent.

Canonical records (audit history, decisions, evidence, issues/PRs): `.harness/DECISIONS.md`, `.harness/evidence/`, `.harness/WORKFLOW.md`, https://github.com/Blueblade11/oc-factory-whip/issues/398 (outage investigation), PRs #404 (T331/#399), #405 (T332/#400), #407 (T333/#402).

## Human-facing config tool (T962 / #914)

Use `modules/factory-tools/tools/worker-model-config.ps1` for safe routing config changes (`show`, `free add|remove|list`, `lead set|clear`, `provider allow|deny`, `pin set|clear`, `doctor`). Mutating verbs back up files, run selector preview (`-NoRotationAdvance`) + allocation tests, print diff, and require confirmation unless `-Yes`. The thin OpenCode command is `/model-config` (`modules/factory-commands/commands/model-config.md`).

## Dispatch-time chains

Models are chosen **at dispatch time** from the chain for the subagent's depth — never a fixed per-agent pin:

| Depth / Mode | Chain (first try -> fallback) |
|---|---|
| **1** - orchestrator / top-level | **temporary lead/first_pick** (`basalt/qwen4-local#low`, data-driven) -> **free rotation (`opencode-go` + 4 `commandcode` `:free` models; see [T584](worker-model-commandcode-refresh.md))** -> local -> CHEAP (remaining) |
| **2** - child of a level-1 worker | `commandcode/deepseek/deepseek-v4.1-flash` |
| **Escalation** (`-Escalation`, hard engineering only) | `opencode-go/deepseek-v4.1-flash` -> `commandcode/deepseek/deepseek-v4.1-flash` -> `basalt/qwen4-local` (DeepSeek omitted during peak; see below) |

- **Temporary depth-1 lead (T590/#786, reassigned T953/#890, reversible):** top-level `lead`/`first_pick` in `docs/registries/worker-models/model-category-buckets.json` is dispatched FIRST at depth 1, before the FREE rotation; currently `basalt/qwen4-local` (emitted as `basalt/qwen4-local#low` via the LOCAL entry's `default_variant`) to saturate the resident 6-slot local server, superseding the removed Command Code lead (T952/#888). Must resolve to an existing ACTIVE bucket entry (`default_variant` applied); removing the `lead` key restores free-first with NO code change. Lead is NOT in rotation-cursor math; cooldown / lease / `-ExcludeModel` still apply (a cooling/excluded lead falls through to the free rotation). Depth 2 / escalation unchanged.
- **No Command Code CHEAP pin (T952/#888):** the Command Code lead/first_pick override and CHEAP pin were removed from `model-category-buckets.json`; no paid Command Code entry remains in CHEAP. Paid fallback: `commandcode/deepseek/deepseek-v4.1-flash` (180k-capped).

**Reasoning-effort policy (T915 / #832):** all models low/none where possible (high only on explicit owner direction). Every class and chain defaults to `low`/`none` where the provider exposes the variant, and emitted strings carry `#low`/`#none` (e.g. `opencode-go/beam-contributor#low`, `vercel/deepseek/*#none`, `basalt/qwen4-local#low`). Models with no thinking variants (`opencode-go/iceman-contributor-free`, Command Code `:free`) are emitted as-is. Registry defaults live in `docs/registries/worker-models/model-category-buckets.json` (`thinking_policy` + per-entry `default_variant`); the selector coerces stale high/xhigh/max/medium defaults to none/low (or drops them when no none/low variant exists) and appends the policy suffix to bare bucket-mode escalation/host slots. Explicit inline `#variant` overrides and legacy `-NoCategoryBuckets` chains are preserved. Live `opencode.json` pins use `agents.<id>.variant` or the `#low`/`#none` suffix (documented host edits, never applied by the implementer).

- **Configured-provider validation (T1116 / #1099):** every emitted candidate must resolve in the active `opencode.json` as `<provider>/<model>[#variant]` (provider present, model key in its `models` map; the `opencode` umbrella provider is rejected). Unresolvable candidates are dropped with a reason; an unusable/missing config fails closed (non-zero, no selection). Standalone checker: `tools/check-model-ref.ps1 -Model <provider>/<model>[#variant] [-ConfigPath <path>]` (JSON; exit 0 resolvable, 1 unresolvable/fail-closed). `dispatch-gate.ps1` hard-BLOCKs (exit 3) on an unresolvable `-RequestedModel`/`-RequestedProvider` (`-ModelRefConfigPath` override). Config resolution: `-ConfigPath`/`-ModelConfigPath` -> `OPENCODE_FACTORY_MODEL_CONFIG` -> `~/.config/opencode/opencode.json`. Tests: `tools/check-model-ref-tests.ps1`.
- **Free models** are eligible + fresh registry entries in a durable round-robin; provider allowlist `buckets.free.providers` (`opencode-go`, `commandcode`; T584/#775), opencode-go order unchanged. `basalt/qwen4-local` is the registry-driven LOCAL backup and temporary depth-1 lead (T953/#890); `llama-local/qwen3.5-4b` stays GPU-local opt-in only (`-AllowLocalGpu`; T588/#785).
- Depth follows runtime `experimental.subagent_depth`; depth 2 never uses free models. Chain order is strict; swap forward only.
- **Local maintenance switch (#302):** `-ExcludeLocalModels` drops all `basalt/*` / `llama-local/*` models for that dispatch (default OFF, read-only; never loads/unloads/restarts/stops servers; skips the advisory health probe). With it ON: depth 1 = free rotation -> `commandcode/deepseek/deepseek-v4.1-flash`; depth 2 = same; escalation = `opencode-go/deepseek-v4.1-flash` -> `commandcode/deepseek/deepseek-v4.1-flash`.
- **Local/remote orchestrator switch (#314):** `local-remote-toggle` skill (`modules/factory-skills/skills/local-remote-toggle/`) edits only top-level `model` and `agents.orchestrator.model` in the OpenCode config (backup, atomic write, read-back, fail-closed, idempotent), never starting/stopping servers; worker dispatch chains are unaffected.
- **T067/Q-2 invariant:** no model IDs in `agents/**` or `modules/factory-core/**`; config model pins are defaults only when no explicit `model` was passed.

### Constrained role pool: `verifier` and `explorer` (#683, #669 / D-243, owner 2026-12-25)

Independent `verifier` and read-only `explorer` dispatches are restricted to **free rotation plus local Qwen4 ONLY**: `opencode-go/iceman-contributor-free`, `opencode-go/beam-contributor#low`, then `basalt/qwen4-local#low` (T915/#832 thinking defaults; iceman exposes no variant so it stays bare). No legacy paid Hy4-Flash pin is permitted for either role.

- Role membership, fallback order and the forbidden-model list are **content**, declared in `docs/registries/role-model-pool.json`; the resolver `tools/role-model-pool.ps1` stays provider-agnostic, no hardcoded host model defaults (T348/#429).
- Cooldown/exclusion fallback skips cooling entries in free rotation first, then uses `basalt/qwen4-local#low`, and escalates when the pool is exhausted; never falls back to a forbidden model. Matching is base-model-id aware, so `#low`/`#none` suffixed chain entries still match base-keyed cooldown state and bare config pins. `-ConfigPath` validates an existing `agents.<role>.model` pin against the pool and fails closed on violation.
- Regression suite: `pwsh tools/role-model-pool-tests.ps1` (68 assertions, PowerShell 5.1 + PowerShell 7).

## DeepSeek peak-price gate (#304, enforced) and search override

DeepSeek is **never used during peak**. Source of truth: `tools/deepseek-gate/gate-config.json` (`peakWindowsUtc`, `holidayExempt`, `holidaysPath`) + `tools/deepseek-gate/holidays-cn.json` (covered CN holidays exempt all day; weekends off-peak; windows start-inclusive/end-exclusive; currently Mon-Fri UTC 01:00-04:00 and 06:00-10:00). The HTTP proxy (`docs/deepseek-price-gate.md`) governs direct `api.deepseek.com` traffic and cannot see `opencode-go/*`, hence this dispatch-layer gate.

- `tools/worker-model-select.ps1` evaluates the schedule via `tools/model-schedule/deepseek-peak-gate.ps1` and **omits every DeepSeek model from ALL emitted chains during peak** (free rotation, depth 1/2, escalation), reporting `deepseek_gate` (`allowed`, `reason_code`, `reason`, `gate_config_path`, `evaluated_at`). Peak escalation = `commandcode/deepseek/deepseek-v4.1-flash` -> `basalt/qwen4-local`; off-peak/holidays DeepSeek is allowed and preferred. **Fail closed** on corrupt/missing config/calendar, invalid schedule or unparseable instant (`gate_error`).
- **Manual/direct pins** bypass the selector: before pinning DeepSeek run `pwsh tools/model-schedule/deepseek-peak-gate.ps1 -Model <provider/model>` (exit 0 allowed; exit 3 BLOCKED). No `-Model` prints decision JSON.
- **Search delegation (T104 / #218):** every search operation (`websearch`/`webfetch`; `grep`, `glob`, `explore`-style lookups) runs in a subagent explicitly dispatched with `model: opencode-go/hy4-flash` and a self-contained brief — never inline by the orchestrator, even when the session model matches. Narrow override of depth/rotation for searches only; all non-search dispatches keep the chains. Rate-limit swap rules still apply (after `hy4-flash`, follow the dispatch's chain). Record model, subagent `sessionID`, query/brief and artifact for the verifier; a search without a real subagent session does not satisfy this rule.

## Paid routing guard + daily spend watchdog (T920, #837)

Audit (T916/#833) found paid spend concentrated on `vercel/deepseek/deepseek-v4.1-flash-1214` and
`commandcode/deepseek/deepseek-v4.1-flash-fast` with large median prompts. The guard restricts those
routes and caps paid spend.

- **Policy (data, auditable):** `docs/registries/worker-models/paid-routing-policy.json` (schema v1.0).
  Defaults: restricted paid models = `vercel/deepseek/deepseek-v4.1-flash-1214`,
  `commandcode/deepseek/deepseek-v4.1-flash-fast`; `enforce_restricted_models=true`;
  per-task paid budget `1.00 USD`; per-session paid budget `3.00 USD`; daily paid budget `5.00 USD`;
  watchdog alert thresholds `daily_cost_alert_usd=5.0`, `median_prompt_threshold=150000`.
- **Selector enforcement:** `tools/worker-model-select.ps1` (module: `modules/factory-tools/tools/worker-model-select.ps1`)
  reads the policy and removes restricted paid models from the emitted chain (and, when budget state/DB
  shows a budget exceeded, removes paid models). Additive output field `paid_routing_guard` records the
  decision. Override/test seams: `-PaidRoutingPolicyPath`, `-PaidRoutingStatePath`, `-PaidRoutingDbPath`,
  `-PaidRoutingSessionId`, `-PaidRoutingTaskId`, `-PaidRoutingNowMs`, `-NoPaidRoutingGuard` (emergency only).
- **Guard tool (0-token shell):** `tools/paid-routing-guard.ps1` (module + root shim).
  - `-Mode guard -Model <id> [-SessionId ...] [-TaskId ...]` -> evaluates restricted route + budgets;
    exit 0 allowed, exit 1 blocked, exit 2 error; JSON via `-Json`.
  - `-Mode watchdog [-Hours 24]` -> reads OpenCode `opencode.db` read-only (python sqlite3) and alerts on
    daily paid cost and median prompt size; exit 1 ALERT, 0 OK, exit 2 error. Designed for a 0-token shell
    cron / scheduled task (no LLM).
- **Budget state (gitignored):** `orchestration/state/paid-routing-budget-state.json` (per-task/session
  accumulated paid cost recorded by the guard with `-RecordCostUsd`).
- **Never reintroduce `glm-5.3-flash`.** Do not bypass the guard to re-enable restricted routes without
  owner direction and a policy update.

## Rate limits / failures - in-session swap (T314, D-224, #356)

On HTTP 429 / quota exhaustion, timeout, or unavailable provider/model, **swap the model inside the same subagent session**: resume the existing child via the `subagent` tool with its recorded `sessionID`, the next `fallback_chain` entry as `model`, and the **same brief**. Spawn a fresh worker only if resumption is impossible (different parent, child gone/compacted). Never retry the same model; if it was last, escalate (`tier: none` / owner) — never silently drop a task or hand-pin a single model. Record each swap (model, reason, timestamp) in the task note/journal.

Rotation is automatic in **state tooling, not in-process inference retry**: `worker-rate-limit-check.ps1` persists cool-off (`-MarkRateLimited` / `-MarkTimeout`), the selector omits cooling models, and `-ExcludeModel` excludes the failed model for that dispatch (not a global blacklist); re-running the selector returns the next chain entry for the orchestrator's resume.

## Periodic rate-limit check, cool-off and resume directives (T097; T309/#342 D-224)

**Canonical registration:** OpenCode shell cron `worker-rate-limit-check` (`*/10 * * * *`, UTC) — see [`config/cron-registry.json`](../../config/cron-registry.json) and [`cron-registry.md`](cron-registry.md). Legacy Windows Scheduled Task name: **`OpenCode Worker Rate-Limit Check`**.

`tools/worker-rate-limit-check.ps1` runs every 10 minutes, inspecting recent subagent sessions (`parentID`, active/updated in lookback) via `/api/session/active`, `/api/session`, `/api/session/{id}/message` for HTTP 429 / `provider.rate-limit` / "rate limit" and cooling off affected models. Swap-eligible provider error classes (issue #1064, D-224) take the same cooldown + directive path: `provider.go-active` ("OpenCode Go is active"), `provider.rejected` ("Provider rejected this request"), `provider.unavailable` ("Upstream model provider is temporarily unavailable") and `provider.health-probe-skipped` ("provider health probe skipped"); other errors are ignored.

**Windowless scheduled-task launch (T107, issue #221).** Task runs as the interactive user (InteractiveToken). `-WindowStyle Hidden` on `powershell.exe` alone still flashes a console (Windows creates it before PowerShell hides it). Launch via the windowless VBScript launcher (`tools/task-hidden-launcher.vbs`, style 0, synchronous wait, child exit code propagated via `WScript.Quit` so `LastTaskResult` is real). Do not revert to a direct `powershell.exe ... -WindowStyle Hidden` action:

- **Program/script:** `wscript.exe`
- **Arguments (exact):** `//B //NoLogo "D:\oc-factory-whip\tools\task-hidden-launcher.vbs" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "D:\oc-factory-whip\tools\worker-rate-limit-check.ps1"`
- **Trigger:** every 10 min (unchanged).

- **Cooldown:** `orchestration/state/worker-model-cooldown.json` (gitignored): `rate_limited_at`, `cool_off_until`, `source`, `retry_after_ms`. Duration `clamp(retryAfterMs, 60s, CooldownMinutes*60)` (default 60 min, max 1 h from detection; later expiries preserved). Selector omits cooling entries and reports `cooldown_state` (`path`, `active`); corrupt state is ignored with a recorded reason (advisory). `-MarkTimeout <provider/model...>` uses `source: timeout`, default 5 min (`-MarkTimeoutMinutes` clamped `[1, CooldownMinutes]`), never retried immediately.
- **Resume directives (T309/#342, #1064):** for each swap-eligible session the checker emits a read-only `resume_directives` entry (no session writes): `sessionID`, `task`, `agent`, `parentID`, `failed_model`, `failed_message_id`, `rate_limited_at`, `error_class`, `reason`, `stuck`, preserved `brief` (from read-only `-DispatchLedgerPath` ledger `{sessions:{<id>:{task,brief|brief_text,fallback_chain,attempted_models,retry_keys,status,resumable}}}` else first user session message else `unavailable`), `next_model` + `next_selection.fallback_chain`, `chain_source`, `chain_exhausted`/`escalate`, `mode` (`resume-in-session`; `spawn-fallback` only if ledger says unresumable), and `retry_key = <sessionID>|<next_model>` (or `|exhausted`). A child still listed running whose **latest** message carries a swap-eligible provider error is `stuck: true` (stuck `time_busy` child after a 429) and **emits** its directive instead of being suppressed; a running child with newer non-error activity stays suppressed as `session-running`. Consume `suppressed: false` directives by resuming the same child with `next_model` and the same brief; dedupe by `retry_key` — completed or already-recorded retries (and non-stuck running children) land in `suppressed_resume_directives` with `suppression_reason`. Output `swap_audit` records `{timestamp, sessionID, task, failed_model, next_model, error_class, reason, retry_key}` per emitted directive; `tools/agent-fallback-swap.ps1` records/audits per-swap history (`swaps`: model, reason, timestamp) in its ledger. `next_selection` previews via selector `-NoRotationAdvance -SkipLocalProbe` (add `-ExcludeLocalModels` for local-maintenance preview); corrupt ledger is ignored. Checker does no inference, no session edits, no server starts/stops; only atomic temp+rename cooldown writes.
- **Commands:** `pwsh tools/worker-rate-limit-check.ps1`; `-MarkRateLimited <model> -SkipDetection`; `-MarkTimeout <model> -SkipDetection`; tests `pwsh tools/worker-rate-limit-check-tests.ps1` (89 assertions, PowerShell 5.1 + 7).

## Pre-dispatch provider health probe + circuit breaker (T331/#399, PR #404)

Details: [worker-model-allocation-health-probe.md](worker-model-allocation-health-probe.md).

## Transport-failure retry / re-queue (T332/#400, PR #405; Q2)

`tools/worker-dispatch-retry.ps1` closes the gap where connection-level failures left `Ready`/`AwaitingVerification` tasks stalled (#398 T330, 09:57–10:03Z `ECONNREFUSED` burst). Invoked by the dispatch loop and/or the 10-minute check (`-ScanSessions` or fixtures); never replaces the 429 cooldown path.

| Class | Signals | Action |
|---|---|---|
| `provider.rate-limit` | HTTP 429, rate limit / quota | Existing cooldown path only; no circuit, no double-cooling, no retry queue |
| `client.abort` | `AbortError`, cancel, `ECONNABORTED`, `ERR_CANCELED` | No circuit, no re-queue |
| `provider.transport` | `ECONNREFUSED`, `ENOTFOUND`, `EAI_AGAIN`, `ECONNRESET`, `EPIPE`, `EHOSTUNREACH`, `ENETUNREACH`, `fetch failed`, `socket hang up`, `getaddrinfo`, HTTP 5xx | Health/circuit record + provider-excluding re-select + bounded re-queue + audit/evidence |
| `unknown` | anything else | No mutation; escalate if persistent |

**Recovery on `provider.transport`:**

1. **Health/circuit:** atomically adds `consecutive_transport_failures`, `last_transport_failure_at`, `last_failure_model`, `last_error`, `circuit_open`, `circuit_state`, `circuit_open_until`, `source` under `providers.<provider>` in `orchestration/state/worker-model-health.json` (shared with T331/#399); 2 failures within 5 min open the circuit, a healthy probe half-opens/closes it; HTTP 429 never opens a circuit.
2. **Re-selection:** two read-only selector previews (`-NoRotationAdvance -SkipLocalProbe`): chain enumeration, then `-ExcludeModel` covering every candidate of the failed provider plus the failed model. Empty chain (`tier: none`) or unexcludable provider sets explicit `escalated: true` + `escalation_reason: no-healthy-candidate|failed-provider-not-excluded` in decision, queue entry and journal line.
3. **Bounded queue:** `<harnessDir>/dispatch-retry-queue.json`, backoff **30 s / 2 m / 5 m / 10 m / 15 m** (cap 15 min), default **5 retries** (`-MaxRetries`); exhaustion => `exhausted`/`escalated: true` -> owner. Due retries (`next_retry_at <= now`) reported in `due_retries`.
4. **Guards + locking:** reads `<harnessDir>/tasks.json`, re-queues only `Ready`/`AwaitingVerification`; suppresses `Assigned`, `InProgress`, `Verified`, `Completed`, `Blocked`, `Failed` and active sessions. Repeated failure with an existing `queued` entry is idempotent (`already-queued`, same `retry_key`). **`state.lock` is acquired BEFORE reading `tasks.json` and the retry queue**, serializing the entire read-modify-write of queue, health state and journal across concurrent dispatch loop / scheduled-check runs; `-DryRun`/`-Diagnose` never lock or write.
5. **Audit/redaction:** appends a journal-only `event` line (`cmd=event`, `type=dispatch-retry`, `retry_key`, `attempt`, `backoff_seconds`, `next_retry_at`, `selected_model`, `evidence`) to `<harnessDir>/journal.jsonl` (no `tasks.json` mutation; journal-derived rebuild stays valid) plus one JSON file in `<harnessDir>/evidence/dispatch-retry/`. Bearer tokens, `key=value` secrets and **URL userinfo** (`https://user:pass@host`) are redacted in all outputs.
6. **Diagnostic/safety:** `-DryRun`/`-Diagnose` rehearses classification, guards, selection preview and backoff with zero writes; `-ScanJournal` classifies journal transport lines (**unparseable timestamps fall back to check time**); `-ScanSessions` enables live `/api/session` scan (fixtures always scan). Never kill/restart sessions or inference processes; never load/unload/restart Basalt-Ada or touch `:8080`; never call `-MarkRateLimited` for 429. Tests: `pwsh tools/worker-dispatch-retry-tests.ps1` (58 assertions, PowerShell 7). See `.harness/WORKFLOW.md` for the dispatch-loop checklist.

## Proactive worker-outage alarm and wake-up (T333/#402, PR #407)

The 10-minute check appends an **outage-alert stage** (`tools/worker-outage-alert.ps1`) after cooldown, emitting `worker_outage_alert` at the top of its JSON output so a dead pool signals without an active orchestrator turn.

- **Triggers (any one):** (1) >=2 consecutive `provider.transport` failures across distinct dispatches (session messages or `-TransportEventsPath`); (2) a local worker in the active chain failing its health probe >=2 checks — **trigger #2 defaults `-HealthStatePath` to `orchestration/state/worker-model-health.json`** in both checker shim and alert stage when present (read-only, no script dependency); (3) empty chain (`tier=none`). HTTP 429 / `provider.rate-limit` is **never** an outage trigger.
- **Counter backfill:** explicit 9-key backfill — no `PSObject.Properties` enumeration on `[ordered]` hashtables.
- **State/dedupe/clear:** `orchestration/state/worker-outage-alert.json` (gitignored) and `.harness/evidence/worker-outage/<UTC>-<trigger|update|clear>.json` only on trigger, signature change or clear (no per-check spam). One open issue in `Blueblade11/oc-factory-whip` labelled `worker-outage` (UTC times, providers, last healthy probe, evidence path, link to #398); same trigger/provider signature reuses the issue without commenting, changed signature posts one update comment, **2 consecutive healthy checks** clear the alert and close the issue with a comment. **429 does not spam alerts.**
- **Wake-up helper:** dot-source `tools/worker-outage-alert.ps1`, call `Get-WorkerOutageAlert` (or `-AsJson`) at the top of the dispatch loop; when truthy, re-probe providers, re-run `worker-model-select.ps1` and re-queue stalled `Ready` tasks via companion retry tooling instead of waiting for owner escalation.
- **Dry-run/tests/safety:** `-OutageAlertDryRun` (or `-DryRun` on the alert script) rehearses trigger/dedupe/clear with **zero live GitHub writes** and **refuses default state/evidence paths** — writes only to explicit `-AlertStatePath` / `-AlertEvidenceDir`; `-NoOutageAlert` restores pure checker output. Tests: `pwsh tools/worker-outage-alert-tests.ps1` (58 assertions, PowerShell 7, fake `gh` guard). Never kills processes, changes model residency or logs credentials; no circular dependency on health probe / retry / llama-swap watchdog scripts (read-only state inputs only).

## Daily free-model availability probe (T229, owner 2026-12-21)

`tools/worker-model-availability-probe.ps1` re-verifies eligible free `opencode-go` models daily via a cheap stateless inference call (`POST /api/experimental/generate/text` through `opencode api`): success refreshes `last_verified_at`; 429 cools in `worker-model-cooldown.json` (`source: availability-probe`, <=1 h); provider error / confirmed model-gone sets `eligibility_status: ineligible` (provider-wide failure leaves registry unchanged and fails); corrupt registry fails closed (exit 2). No credential handling, no server start/stop/unload, no local-provider probing; results append to `orchestration/state/worker-model-availability-audit.jsonl`. Scheduled-task registration is deployment-only; `-Transport scan` mode and deployment command in `docs/workflow/free-model-availability-probe.md`. Tests: `pwsh tools/worker-model-availability-probe-tests.ps1` (PowerShell 7).

## Command Code provider (T584, #775)

4 `commandcode` `:free` models rotate in FREE; no Command Code CHEAP pin (removed by T952/#888, too expensive); paid fallback is `commandcode/deepseek/deepseek-v4.1-flash` (180k-capped). `tools/worker-model-commandcode-refresh.ps1` diffs the public catalog daily, snapshots changes and refreshes `last_verified_at` (7d max age). Full table, tests and daily Scheduled Task instructions (no live task in T584): [`worker-model-commandcode-refresh.md`](worker-model-commandcode-refresh.md).

## Components, selector and cadence

- **Infinite-Quota Eligibility Registry:** fetch OpenCode Go docs + models endpoint; eligible only when input/output price == 0 AND `go.monthly_usage == null` with no contradictory signals; missing/stale/ambiguous/contradictory => ineligible. Fields: `model_id`, `provider`, `eligibility_status`, `source_urls`, `evidence`, `retrieved_at`, `last_verified_at`, `caveats`; historical snapshots preserved; entries older than `max_age_days` (default 7) skipped.
- **Local availability:** `basalt/qwen4-local` (Basalt-Ada, `http://127.0.0.1:8080`); `-ProbeBasalt` is a read-only advisory probe reported in `local_availability.basalt`, dispatch attempt is authority. Never start/stop/unload/restart anything; `-ExcludeLocalModels` skips it; legacy llama.cpp probe params accepted for compatibility.
- **Cheaper-model audit / cadence:** rank top 3 paid chat models by cost, capability, context, reliability, excluding free, decision/embedding types and ambiguous pricing; `commandcode/deepseek/deepseek-v4.1-flash` is the paid (CHEAP) fallback (180k-capped). Periodic audit `pwsh tools/worker-model-audit.ps1` (scheduling is deployment-only).
- **Selector:** `tools/worker-model-select.ps1 -Depth <1|2>` (or `-Escalation`) prints `depth`, `selected_model`, `fallback_chain`, `tier` (`free-rotation`|`commandcode/deepseek/deepseek-v4.1-flash`|`local`|`none`), `exclude_local_models`, `deepseek_gate`, `rotation_index`, `rotation_count`, `provider_health`, `healthy_candidates`, `reasons`, `registry_evidence_timestamps`, `local_availability`, `checked_at`. Options: `-Escalation`, `-ExcludeModel`, `-ExcludeLocalModels`, `-GateConfigPath`, `-CooldownStatePath`, `-ProviderHealthStatePath`, `-ProviderHealthFixturePath`, `-LocalFallbackModel`, `-RecordTransportFailure` / `-TransportFailureReason` / `-TransportFailureStatus`, `-NoRotationAdvance`, `-SkipLocalProbe`, `-ProbeBasalt`, `-RotationStatePath`, `-RecordPath`, `-Now`, `-WorkerHealthFixturePath` (legacy), `-BasaltModelsFixturePath`. Exit 0 with `selected_model`; empty chain => non-zero, `tier: none`, "no eligible worker model — escalate to Oscar/owner".

## Operating rules and examples

- Free models rotate at depth 1, never at depth 2. On 429/timeout/unavailable: in-session swap per the rate-limits section (same brief, record it); fresh worker only if resumption impossible; escalate when exhausted. 429 stays model-level cooldown — never a provider circuit or outage alert.
- Never pin a single static model per agent (T067/Q-2). Orchestrator always passes the dispatch-time selected model. Never start/stop/unload/restart an inference server to change models.

```powershell
pwsh tools/worker-model-select.ps1 -Depth 1      # level-1 subagent dispatch
pwsh tools/worker-model-select.ps1 -Depth 2      # level-2 child
pwsh tools/worker-model-select.ps1 -Escalation   # hard-engineering chain
pwsh tools/worker-model-select.ps1 -Depth 1 -ExcludeModel opencode-go/beam-contributor
pwsh tools/worker-model-select.ps1 -Depth 1 -ExcludeLocalModels
pwsh tools/provider-health-probe.ps1             # cached parallel liveness probe
pwsh tools/worker-model-allocation-tests.ps1     # 347 assertions, PowerShell 7
pwsh modules/factory-tools/tools/model-schedule/deepseek-peak-gate-tests.ps1
```