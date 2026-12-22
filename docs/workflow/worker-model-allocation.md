# Worker Model Allocation — Depth-Based Dispatch Chain

Owner directive 2026-12-18 (current harness). Supersedes the 2026-12-17 strict
tier order for dispatch. Governs **temporary grunt-work workers only**
(dispatched subagents / delegated worker tasks). Does NOT govern Oscar's primary
model, the read-only `plan` (Perry) agent, or mandatory independent verification
unless dispatched as a subagent.

## Dispatch-time chains

Models are chosen **at dispatch time** from the chain for the dispatched
subagent's depth — never a fixed per-agent pin:

| Depth / Mode | Chain (first try -> fallback) |
|---|---|
| **1** - subagent dispatched by the orchestrator / top level | **free `opencode-go` models in rotation**: `opencode-go/beam-contributor`, `opencode-go/subq-savant-1.4-free`, `opencode-go/iceman-contributor-free` -> `basalt/qwen4-local` -> `opencode-go/hy4-flash` |
| **2** - child spawned by a level-1 worker | `basalt/qwen4-local` -> `opencode-go/hy4-flash` |
| **Escalation** (`-Escalation`, hard engineering only) | `opencode-go/deepseek-v4.1-flash` -> `opencode-go/hy4-flash` -> `basalt/qwen4-local` (the DeepSeek entry is omitted during DeepSeek peak windows - see the peak-price gate below) |

- **Free models** are the eligible + fresh entries of the infinite-quota
  eligibility registry, tried **in rotation** (durable round-robin cursor) so
  consecutive depth-1 dispatches cycle through all eligible free models.
- **`basalt/qwen4-local`** (Basalt-Ada, local) is the first fallback after the
  free rotation at depth 1, and the first candidate at depth 2.
- **`opencode-go/hy4-flash`** is the paid fallback after `basalt/qwen4-local`
  at depth 1/2.
- **Escalation** (`-Escalation`) is for hard engineering only:
  `opencode-go/deepseek-v4.1-flash` -> `opencode-go/hy4-flash` ->
  `basalt/qwen4-local`. Never automatic. During DeepSeek peak windows the
  DeepSeek entry is omitted (hard gate below), leaving
  `opencode-go/hy4-flash` -> `basalt/qwen4-local`.
- Depth follows the active `experimental.subagent_depth` (read at runtime): with
  depth 2 the orchestrator dispatches level-1 workers; a worker spawning a
  level-2 child uses the depth-2 chain. Depth 2 never uses the free models.
- `llama-local/qwen3.5-4b` is no longer in any dispatch chain (replaced by
  `basalt/qwen4-local`, #279).
- **Local maintenance switch (#302):** pass `-ExcludeLocalModels` to the
  selector to drop every local-provider model (`basalt/*`, `llama-local/*`) from
  the chain for that dispatch. Default OFF = chain unchanged. The switch is
  read-only: it never loads, unloads, restarts or stops any server, and the
  advisory health probe is skipped entirely while it is ON. With it ON, depth 1
  is free rotation -> `opencode-go/hy4-flash`, depth 2 is
  `opencode-go/hy4-flash`, and escalation is
  `opencode-go/deepseek-v4.1-flash` -> `opencode-go/hy4-flash`.

## Local/remote orchestrator switch (#314)

The orchestrator's own model can be flipped between the remote default and the
local Basalt-Ada model with the `local-remote-toggle` skill
(`modules/factory-skills/skills/local-remote-toggle/`). It edits only the
top-level `model` and `agents.orchestrator.model` in the OpenCode config
(backup, atomic write, read-back, fail-closed, idempotent) and never starts,
stops or restarts any server. The worker dispatch chains in this document are
unaffected: the switch governs the orchestrator, not per-dispatch worker model
selection.

## DeepSeek peak-price gate (#304, enforced)

DeepSeek prices API usage higher during its peak hours and the owner's rule is
that DeepSeek is **never used during peak**. The schedule is NOT duplicated
here: the single source of truth is `tools/deepseek-gate/gate-config.json`
(`peakWindowsUtc`, `holidayExempt`, `holidaysPath`) plus
`tools/deepseek-gate/holidays-cn.json` (CN public holidays). Current peak
windows are Mon-Fri UTC 01:00-04:00 and 06:00-10:00, start-**inclusive** /
end-**exclusive**; covered CN holidays are exempt all day; weekends are
off-peak.

Enforcement (no longer advisory):

- `tools/worker-model-select.ps1` evaluates the schedule on every run
  (`tools/model-schedule/deepseek-peak-gate.ps1`, same semantics as
  `set-time-routed-model.ps1` / `gate.py`) and **omits every DeepSeek model
  from ALL emitted chains during peak** - free rotation, depth 1, depth 2 and
  escalation. The output reports `deepseek_gate` (`allowed`, `reason_code`,
  `reason`, `gate_config_path`, `evaluated_at`). At peak the escalation chain
  is `opencode-go/hy4-flash` -> `basalt/qwen4-local`.
- Off-peak and on covered CN holidays DeepSeek stays allowed and remains the
  escalation preference.
- **Fail closed:** a corrupt/missing gate config or holiday calendar, invalid
  schedule data, or an unparseable instant blocks DeepSeek (`gate_error`) -
  it is never silently allowed.
- **Manual/direct pins** (agent config, session model, hand-picked dispatch)
  bypass the selector, so before pinning DeepSeek on ANY path run the hard
  check:
  `pwsh tools/model-schedule/deepseek-peak-gate.ps1 -Model <provider/model>`
  - exit 0 = allowed, exit 3 = **BLOCKED (do not dispatch)**. Without
  `-Model` it reports the current schedule decision as JSON.
- The HTTP proxy (`docs/deepseek-price-gate.md`) still governs direct
  `api.deepseek.com` traffic; it cannot see `opencode-go/*` requests, which is
  exactly why this dispatch-layer gate exists.

## Search delegation (T104 / #218, owner 2026-12-18)

Every **search operation** runs inside a subagent that is explicitly dispatched
with model **`opencode-go/hy4-flash`** - never inline by the orchestrator on the
session/production model. Search operations are:

- **web search/fetch:** the `websearch` and `webfetch` tools;
- **codebase/research lookups:** `grep`, `glob`, and `explore`-style
  investigation (e.g. an `explore` subagent).

Dispatch shape: the `subagent` tool with an explicit `model:
opencode-go/hy4-flash` and a self-contained search brief. Delegation is required
even when the session model happens to be the same model: the search belongs to
a separately dispatched subagent session, not to the orchestrator's own turn.

### Precedence vs the depth chain

This is a **narrow override of the depth-based rotation for search operations
only**:

1. For a search operation the model is `opencode-go/hy4-flash` regardless of
   depth or the free-model rotation cursor - do not consult
   `tools/worker-model-select.ps1` for searches.
2. Every non-search dispatch (implementation, verification, documentation,
   general work) keeps the normal depth-chain selection above unchanged.
3. The rate-limit policy below still applies: on HTTP 429 / quota exhaustion or
   a provider/model failure, swap to the next entry of the documented chain
   (after `hy4-flash` follow the documented chain for the dispatch), retry the same brief,
   record the swap, and escalate when the chain is exhausted.

The policies are not contradictory: the rotation decides the worker model for
ordinary delegated work; this rule decides that searches must be delegated at
all, and pins their model. Where both could apply (a search), this rule wins;
otherwise the rotation applies.

### Evidence

For every delegated search, record for the verifier: the subagent's model
(`opencode-go/hy4-flash`), its session ID, the query/brief, and the resulting
artifact (findings or file written). A search claimed without a real subagent
dispatch and session ID does not satisfy this rule.

## Rate limits / failures / timeouts — swap models, same brief

When a dispatched model is **rate-limited** (HTTP 429 / quota exhausted),
**times out** (no response within the dispatch timeout), or is unavailable
(model/provider error), the orchestrator **swaps the model inside the same
subagent session**: it continues the existing child via the `subagent` tool
with its recorded `sessionID` and the next `fallback_chain` entry as `model`,
sending the **same task brief**. A fresh worker is spawned only when the
session cannot be resumed (different parent session, child gone/compacted):

1. Attempt the current candidate with the selected model.
2. On rate limit / timeout / unavailable / provider error: take the next entry
   from `fallback_chain` and resume the same child session with it as `model`
   (do not start a different task, do not lose the brief).
3. **Never retry the same model.** If the failed model is the last entry, do not
   dispatch it again: escalate instead.
4. Record each swap (model, reason, timestamp) in the task note / journal
   event — failed or incomplete work is never silently discarded. The
   rate-limit checker persists cool-off state (`source`, `cool_off_until`,
   `retry_after_ms`) and the selector's `-RecordPath` keeps the chain snapshot
   for audit.
5. If the chain is exhausted: escalate (`tier: none` / owner) — never silently
   drop the task, never pin a single model by hand.

`-ExcludeModel` re-runs the selector without the rate-limited model(s); the
model is excluded for that dispatch, not globally blacklisted.

**Automatic rotation contract:** rotation is automatic in the *state tooling*,
not in inference. The selector already omits cooling models, and
`worker-rate-limit-check.ps1` persists the cool-off (rate limit) or timeout
mark, so re-invoking the selector returns the next entry. There is no in-process
retry loop: the orchestrator performs the retry by resuming the same child
session (the `subagent` tool with the recorded `sessionID` and the next
`fallback_chain` entry as `model`). The contract is: on 429/quota, timeout or
failure, mark the model (checker `-MarkRateLimited` / `-MarkTimeout` or selector
`-ExcludeModel`), read the next `fallback_chain` entry, resume the same child
session with that model and the same brief, and never retry the failed model in
that rotation. Only if resumption is impossible (different parent session, child
gone/compacted) is a fresh worker spawned, carrying the same brief.

## Periodic rate-limit check and model cool-off (T097, owner 2026-12-18)

A Windows Scheduled Task **`OpenCode Worker Rate-Limit Check`** runs
`tools/worker-rate-limit-check.ps1` **every 10 minutes**. It inspects recent
subagent sessions (sessions with a `parentID`, active or updated within the
lookback window) via the OpenCode API (`/api/session/active`,
`/api/session`, `/api/session/{id}/message`) for provider rate-limit errors
(HTTP 429 / `provider.rate-limit` / "rate limit") and cools off each affected
model:

- **Cooldown state:** `orchestration/state/worker-model-cooldown.json`
  (gitignored) — entry per `providerID/modelID`: `rate_limited_at`,
  `cool_off_until`, `source`, `retry_after_ms`.
- **Duration:** `clamp(retryAfterMs, 60s, CooldownMinutes*60)` (default
  `CooldownMinutes=60`); no retry-after (or manual mark) => 60 minutes; never
  more than 1 hour from detection; any later existing expiry is preserved.
- **Selector:** `worker-model-select.ps1` omits cooling models from
  `selected_model` and `fallback_chain` until `cool_off_until`; expired entries
  are ignored; corrupt cooldown state is ignored with a recorded reason
  (advisory, never blocks dispatch). Output includes `cooldown_state`
  (`path`, `active`).
- **Timeout marks:** `-MarkTimeout <provider/model...>` records a dispatch
  timeout with `source: timeout` and a default 5-minute cool-off
  (`-MarkTimeoutMinutes`, clamped to `[1, CooldownMinutes]`). The model is then
  skipped by the selector until expiry — never retried immediately. Existing
  later expiries are preserved, exactly like rate-limit marks.
- **Retry with next model priority:** on a rate limit, timeout or failure the
  orchestrator swaps the model inside the same subagent session (resume via the
  `subagent` tool with the recorded `sessionID` and the next model priority in
  the ordered chain: depth 1: free opencode-go rotation -> `basalt/qwen4-local`
  -> `opencode-go/hy4-flash`; depth 2: `basalt/qwen4-local` ->
  `opencode-go/hy4-flash`; escalation: `opencode-go/deepseek-v4.1-flash` ->
  `opencode-go/hy4-flash` -> `basalt/qwen4-local`) and sends the same brief —
  never with the same model. A fresh worker is spawned only if the session
  cannot be resumed (different parent, child gone/compacted), carrying the same
  brief.
  An immediate dispatch failure calls `-MarkRateLimited <provider/model>` or
  `-MarkTimeout <provider/model>`; the checker's output `next_selection`
  previews the next-priority model/chain (selector invoked with
  `-NoRotationAdvance -SkipLocalProbe`; add `-ExcludeLocalModels` to preview the
  local-maintenance chain).
- **Resume directive (D-224, #342):** for every subagent session with a
  detected 429 the checker also emits a read-only `resume_directives` entry
  (never a session write) that the orchestrator consumes instead of guessing:
  - `sessionID`, `task` (from the dispatch ledger, else the session title or
    brief text), `agent`, `parentID`, `failed_model`, `failed_message_id`,
    `rate_limited_at`.
  - `brief` - the preserved task brief: `source: dispatch-ledger` with `path`
    (or `text`), else `source: session-message` with the first user message's
    `message_id` and verbatim `text`, else `source: unavailable`. The checker
    only reads history; it never edits or re-sends the session.
  - `next_model` + `next_selection.fallback_chain` - the next available entry
    of the dispatch's recorded `fallback_chain` (ledger) or of the selector
    preview, with every cooling, attempted or failed model removed: the cooled
    model is never repeated.
  - `chain_source` (`dispatch-ledger` | `selector` | `unavailable`),
    `chain_exhausted` + `escalate` (true when no next model remains: escalate
    to Oscar/owner, never silently drop), `mode` (`resume-in-session` per
    D-224, or `spawn-fallback` only when the ledger says the child is
    gone/compacted/unresumable) and `retry_key = <sessionID>|<next_model>` (or
    `<sessionID>|exhausted`).
  - **Consume:** for each directive with `suppressed: false`, resume the SAME
    child via the `subagent` tool with `sessionID` and `next_model` (same
    brief); `mode: spawn-fallback` means dispatch a fresh worker with the same
    brief instead. Record the swap (model, reason, timestamp, `retry_key`) in
    the task note/journal and in the dispatch ledger. Dedupe by `retry_key`: a
    session already running, completed, or whose `retry_key` is already
    recorded appears in `suppressed_resume_directives` with a
    `suppression_reason` (`session-running` | `session-completed` |
    `retry-recorded`) instead of `resume_directives`, so the same retry is
    never dispatched twice.
- **Dispatch ledger (optional, read-only input):** `-DispatchLedgerPath <file>`
  points at the orchestrator's JSON record
  `{ "sessions": { "<sessionID>": { "task", "brief" | "brief_text",
  "fallback_chain": [...], "attempted_models": [...], "retry_keys": [...],
  "status": "running|completed|failed|stalled|gone|compacted",
  "resumable": true } } }`. The checker only reads it (corrupt input is noted
  and ignored); without it the directive still works from the selector preview
  plus session history.
- The checker performs no inference calls, never starts/stops servers, and does
  not modify sessions; it only writes cooldown state (atomic temp+rename).
- Commands:
  `pwsh tools/worker-rate-limit-check.ps1` (periodic/manual check);
  `pwsh tools/worker-rate-limit-check.ps1 -MarkRateLimited opencode-go/beam-contributor -SkipDetection`
  (immediate mark);
  `pwsh tools/worker-rate-limit-check.ps1 -MarkTimeout opencode-go/beam-contributor -SkipDetection`
  (timeout mark); `pwsh tools/worker-rate-limit-check-tests.ps1` (74
  assertions, PS 7 + PS 5.1).

Canonical decision context: `.harness/DECISIONS.md`; investigation #398; companion T331/#399 (PR #404), T332/#400 (PR #405), T333/#402 (PR #407).

## Transport-failure retry / re-queue (T332 / #400, owner recommendation Q2)

`tools/worker-dispatch-retry.ps1` closes the gap where a connection-level
dispatch failure left `Ready` / `AwaitingVerification` tasks stalled for hours
(#398 T330): nothing re-probed or re-queued them after the 09:57–10:03Z
`ECONNREFUSED` burst. It is invoked by the orchestrator dispatch loop and/or
the 10-minute scheduled check (with `-ScanSessions` or OpenCode session fixtures),
and never replaces the 429 cool-off path.

### Classification (authoritative signal first)

| Class | Signals | Action |
|---|---|---|
| `provider.rate-limit` | HTTP 429, `provider.rate-limit`, rate limit / quota / too many requests | **Existing cooldown path only** (`worker-rate-limit-check.ps1` / `worker-model-cooldown.json`). No provider circuit, no double-cooling, no retry queue. |
| `client.abort` | `AbortError`, abort/cancel, `ECONNABORTED`, `ERR_CANCELED`, user cancellation | No circuit, no re-queue. |
| `provider.transport` | `ECONNREFUSED`, `ENOTFOUND`, `EAI_AGAIN`, `ECONNRESET`, `EPIPE`, `EHOSTUNREACH`, `ENETUNREACH`, `fetch failed`, `socket hang up`, `getaddrinfo`, HTTP 5xx | Health/circuit failure record + provider-excluding re-select + bounded re-queue + audit/evidence. |
| `unknown` | anything else | No mutation; escalate if persistent. |

### Recovery path on `provider.transport`

1. **Health/circuit state:** atomically records additive fields under
   `providers.<provider>` in `orchestration/state/worker-model-health.json`
   (shared with the companion pre-dispatch health probe / circuit breaker,
   #399). Fields: `consecutive_transport_failures`,
   `last_transport_failure_at`, `last_failure_model`, `last_error`,
   `circuit_open`, `circuit_state`, `circuit_open_until`, `source`.
   Two consecutive connection-level failures within 5 minutes open the
   provider circuit (`circuit_open: true`, `circuit_state: open`); a successful
   health probe half-opens/closes it. HTTP 429 **never** opens a provider
   circuit.
2. **Re-selection:** invokes `tools/worker-model-select.ps1` twice as read-only
   previews (`-NoRotationAdvance -SkipLocalProbe`, no Basalt probe): first to
   enumerate the chain, then with `-ExcludeModel` covering every candidate of
   the failed provider plus the failed model. The resulting `selected_model` /
   `fallback_chain` contains no candidate of the failed provider; an empty
   chain (`tier: none`) or an unexcludable failed provider is flagged
   `escalated: true` (`escalation_reason: no-healthy-candidate |
   failed-provider-not-excluded`) in the decision, queue entry and journal
   audit line so Oscar/owner escalation is explicit rather than silent.
3. **Bounded retry queue:** writes `<harnessDir>/dispatch-retry-queue.json`
   with exponential backoff **30 s / 2 m / 5 m / 10 m / 15 m** (capped at
   15 min) and a default cap of **5 retries** (`-MaxRetries`). On exhaustion
   the queue entry becomes `exhausted` / `escalated: true` and the orchestrator
   escalates to the owner. Due entries (`next_retry_at <= now`) are reported in
   `due_retries` for the dispatch loop to consume.
4. **Guards (no duplicate dispatch):** reads `<harnessDir>/tasks.json` and only
   re-queues `Ready` or `AwaitingVerification` tasks; `Assigned`,
   `InProgress`, `Verified`, `Completed`, `Blocked`, `Failed` and active
   OpenCode sessions are suppressed. A repeated failure while a `queued` entry
   exists for that task ID is idempotent (`already-queued`, same `retry_key`,
   no second queue entry or audit line). `state.lock` is acquired **before**
   reading `tasks.json` and the retry queue, so the entire read-modify-write of
   the queue, health state and journal is serialized across concurrent dispatch
   loop / scheduled-check invocations; `-DryRun` / `-Diagnose` never lock or
   write.
5. **Audit & evidence:** appends a harness-compatible journal-only `event` line
   (`cmd=event`, `type=dispatch-retry`, `retry_key`, `attempt`,
   `backoff_seconds`, `next_retry_at`, `selected_model`, `evidence`) to
   `<harnessDir>/journal.jsonl` — no `tasks.json` mutation, so
   journal-derived rebuild stays valid — and writes one JSON evidence file under
   `<harnessDir>/evidence/dispatch-retry/`. Credentials (Bearer tokens,
   key=value secrets and URL userinfo `https://user:pass@host`) are
   sanitized/redacted in all outputs.

**Hard safety rules:** never kill/restart OpenCode sessions or inference
processes; never load/unload/restart Basalt-Ada or touch `:8080`; never call
`-MarkRateLimited` for 429 (that belongs to `worker-rate-limit-check.ps1`).

### Read-only diagnostic / rehearsal

`-DryRun` (or `-Diagnose`) performs the full classification, harness guard,
provider-excluding selection preview and planned backoff computation with
**zero file writes**. `-ScanJournal` also classifies transport error lines in
`<harnessDir>/journal.jsonl` (unparseable timestamps fall back to the check
time); `-ScanSessions` enables the live OpenCode
`/api/session` + `/api/session/{id}/message` scan (fixtures always scan).

```powershell
pwsh tools/worker-dispatch-retry.ps1 -HarnessDir <project>\.harness -DryRun `
  -FailureText 'T501: connect ECONNREFUSED 127.0.0.1:8090' -FailedProvider llama-local
pwsh tools/worker-dispatch-retry.ps1 -HarnessDir <project>\.harness `
  -SessionsFixturePath <sessions.json> -ActiveFixturePath <active.json> -MessagesFixtureDir <dir>
pwsh tools/worker-dispatch-retry-tests.ps1   # 58 assertions, PS 7 + PS 5.1
```

See `.harness/WORKFLOW.md` for the operational dispatch-loop checklist.

## Proactive worker-outage alarm and orchestrator wake-up (T333, #402)

The 10-minute periodic check (`tools/worker-rate-limit-check.ps1`,
`OpenCode Worker Rate-Limit Check`) now appends an **outage-alert stage**
(`tools/worker-outage-alert.ps1`) after the cooldown check so a dead worker pool
raises a signal even when no orchestrator turn is active. The stage emits
`worker_outage_alert` at the top of the checker's JSON output.

- **Triggers** (any one):
  1. >=2 consecutive `provider.transport` failures (`ECONNREFUSED`,
     `ENOTFOUND`, `EAI_AGAIN`, connection-level 5xx) across **distinct
     dispatches** (session messages or `-TransportEventsPath`);
  2. a local worker in the active chain failing its health probe for >=2
     consecutive checks (defaults `-HealthStatePath` to the companion
     `orchestration/state/worker-model-health.json` in both the checker shim
     and the alert stage when present, read-only; no script dependency);
  3. selector chain empty (`tier=none`).
  - HTTP 429 / `provider.rate-limit` is **never** an outage trigger: rate limits
    remain model-level cooldowns in `worker-model-cooldown.json`.
- **State + evidence:** `orchestration/state/worker-outage-alert.json`
  (gitignored) and `.harness/evidence/worker-outage/<UTC>-<trigger|update|clear>.json`
  (written only on alert trigger, signature change, or clear — no per-check spam).
- **Deduplicated issue:** one open GitHub issue in `Blueblade11/oc-factory-whip`
  labelled `worker-outage`, with UTC timestamps, affected providers, last
  healthy probe, evidence path, and a link to #398. Repeat checks with the same
  trigger/provider signature reuse the issue without commenting; a changed
  signature posts one update comment. After **2 consecutive healthy checks** the
  alert clears automatically and the issue is closed with a comment.
- **Orchestrator wake-up (dispatch loop helper):** dot-source the alert script
  and call `Get-WorkerOutageAlert` at the top of the dispatch loop:

  ```powershell
  . tools/worker-outage-alert.ps1
  $outage = Get-WorkerOutageAlert   # or Get-WorkerOutageAlert -AsJson
  if ($outage) {
      # re-probe providers, re-run worker-model-select.ps1, and re-queue
      # stalled Ready tasks through companion retry tooling; do not wait for
      # owner escalation
  }
  ```

- **Dry-run / tests:** `-OutageAlertDryRun` (or `-DryRun` on the alert script)
  performs the full trigger/dedupe/clear rehearsal with **zero live GitHub
  writes**, refuses default state/evidence paths, and writes state/evidence
  only to explicitly supplied `-AlertStatePath` / `-AlertEvidenceDir`.
  `-NoOutageAlert` restores pure checker output. Tests:
  `pwsh tools/worker-outage-alert-tests.ps1` (58 assertions, PS 7 + PS 5.1,
  fake `gh` guard).
- **Safety:** never kills processes, never loads/unloads or changes model
  residency, never logs credentials; no circular dependency on companion health
  probe / retry / llama-swap watchdog scripts (read-only state inputs only).

## Daily free-model availability probe (T229, owner 2026-12-21)

The free rotation is only as good as its registry freshness: entries older than
`max_age_days` are skipped by the selector. A once-daily probe
(`tools/worker-model-availability-probe.ps1`) re-verifies every eligible free
`opencode-go` model through a cheap inference call
(`POST /api/experimental/generate/text` via `opencode api`, minimal prompt,
stateless, no tools) and keeps the registry honest:

- **Success:** the entry's `last_verified_at` is refreshed → stays in rotation.
- **Rate limit / quota (429):** the model is cooled off in the shared
  `orchestration/state/worker-model-cooldown.json` (same schema as the 10-minute
  checker, `source: availability-probe`, capped at 1 hour) → the selector skips
  it until expiry.
- **Provider error / confirmed model-gone:** `eligibility_status` is set to
  `ineligible` in the registry (provider-wide failures are never written - the
  registry is left unchanged and the run fails).
- **Corrupt registry:** fails closed (exit 2), nothing written.
- **Auth:** the probe never handles credentials - the OpenCode server holds them
  and `opencode api` authenticates the local call.
- **Safety:** it never starts/stops/unloads an inference server and never probes
  local-provider entries (`basalt/*`, `llama-local/*`). Every per-model result is
  appended to `orchestration/state/worker-model-availability-audit.jsonl`.

The probe is registered as a daily scheduled task at deployment time only
(nothing is registered by the change); full details, the downgrade
`-Transport scan` mode, exit codes and the deployment command are in
`docs/workflow/free-model-availability-probe.md`. Tests:
`pwsh tools/worker-model-availability-probe-tests.ps1` (PS 7 + PS 5.1).

## Pre-dispatch provider health probe + circuit breaker (T331, #399)

Dispatch-time liveness is checked **before** a worker is sent to a dead local
endpoint, so blind dispatches and blind resumes no longer burn minutes on
`ECONNREFUSED`. `tools/provider-health-probe.ps1` runs two parallel HTTP GETs
with a shared 1 s cancellation deadline (clamped 1–2 s, worst-case cold probe
<=2 s; cache hit does no network I/O, ~0 ms in-process):

| Key | Endpoint | Healthy condition | Positive / negative cache TTL |
|---|---|---|---|
| `local_llama` | `GET http://127.0.0.1:8090/health` | HTTP 2xx | 30 s / 60 s |
| `opencode_go` | `GET https://opencode.ai/inference/go/openai/v1/models` (public catalog, no credentials) | HTTP 2xx | 30 s / 60 s |

- **Cache / circuit state:** `orchestration/state/worker-model-health.json`
  (gitignored, atomic temp-file + rename). The file holds cached `providers`
  entries and `circuits`; probe writes preserve existing `circuits` verbatim.
  No token, API key, header or credential is ever read, logged or persisted.
  `-HealthForce` bypasses the cache; `-HealthNoWrite` is read-only;
  `-HealthFixturePath` supplies deterministic fixtures for tests (no network).
- **Safety:** Basalt-Ada on `:8080` is never probed, never reloaded, and no
  inference server process is started, stopped, loaded or unloaded.
  `tools/dispatch-gate.ps1` remains host-load-only (orthogonal).
- **Local candidate gate:** any `llama-local/*` candidate is removed from
  `fallback_chain` when `local_llama` is not healthy (2xx), with an explicit
  `reasons` entry naming the candidate, probe reason and HTTP status.
  `-SkipLocalProbe` (and `-ExcludeLocalModels` / legacy fixture mode) keeps the
  existing compatibility behavior: no live probe, candidate not health-gated.
  `-LocalFallbackModel` selects the local candidate slot (default
  `basalt/qwen4-local`; tests can pass `llama-local/qwen3.5-4b`).
- **Circuit breaker:** a provider circuit opens after **>=2 consecutive
  `provider.transport` failures within 5 minutes** (`ECONNREFUSED`,
  `ENOTFOUND`, `EAI_AGAIN`, `provider.transport`, or HTTP 5xx). Callers record
  failures via `-RecordTransportFailure <provider/model|provider>
  -TransportFailureReason <reason> -TransportFailureStatus <status>`, or by
  writing `circuits.<provider>.failures` into the shared health state. While a
  circuit is `open`, every model of that provider is omitted from
  `fallback_chain` with an explicit reason. **The only exit from `open` is a
  successful health probe:** `open` -> `half-open` (candidates allowed again),
  then a second successful probe -> `closed` (failure history cleared); an
  unsuccessful probe while `half-open` returns to `open`.
- **HTTP 429 is never a circuit event:** rate limits are model-level and owned
  by `orchestration/state/worker-model-cooldown.json` (see the cooldown section
  above). A 429 records a model-level reason and leaves the circuit closed.
- **No healthy candidate:** the selector exits non-zero with `tier: none`,
  `selected_model: null`, `healthy_candidates: []` so dispatch escalates
  immediately instead of failing blind.
- **Output:** `provider_health` (per-provider `healthy`, `http_status`,
  `reason`, `cache`, `checked_at`, `expires_at`, `circuit`,
  `consecutive_transport_failures`; `basalt.probed=false` because :8080 is out
  of scope) and `healthy_candidates` (the ordered models that passed all
  health/circuit gates, equal to `fallback_chain`).
- **Options:** `-ProviderHealthStatePath <file>`,
  `-ProviderHealthFixturePath <file>`, `-LocalFallbackModel <provider/model>`,
  `-RecordTransportFailure <target>`, `-TransportFailureReason <reason>`,
  `-TransportFailureStatus <int>`. Existing `-SkipLocalProbe` and
  `-NoRotationAdvance` remain compatible.
- **Tests:** `pwsh tools/worker-model-allocation-tests.ps1` (133 assertions,
  fixture-based, PS 7 + PS 5.1).

## Components

### 1. Infinite-Quota Eligibility Registry
Periodically fetch OpenCode Go docs + models endpoint; classify a chat model as
eligible only when cost input/output price == 0 AND `go.monthly_usage == null`
with no contradictory signals. Missing/stale/ambiguous/contradictory => ineligible.
Fields: model_id, provider, eligibility_status, source_urls, evidence,
retrieved_at, last_verified_at, caveats. Historical snapshots preserved.

Staleness: entries older than `max_age_days` (default 7, configurable) are
effectively ineligible (skipped by the selector, remaining entries rotate).

### 2. Local Model Availability
Local worker = `basalt/qwen4-local` (Basalt-Ada, `http://127.0.0.1:8080`).
The selector may perform a read-only advisory probe when `-ProbeBasalt` is set
(or when a Basalt models fixture is supplied for tests) and reports reachability
in `local_availability.basalt`; the dispatch attempt is the authority.
Never start/stop/unload/restart anything. With `-ExcludeLocalModels` the probe
is skipped entirely (no request reaches the local server). Deprecated llama.cpp
probe params (`WorkerUrl`/`WorkerHealthFixturePath`/`SkipLocalProbe`) are
accepted for backwards compatibility.

### 3. Cheaper-Model Audit
Same cadence. Rank top 3 paid chat models by cost, capability, context, reliability.
Exclude free (tier-1), decision/embedding types, missing/ambiguous pricing.
Reassess each audit; no stale claims. (`hy4-flash` is the audited top cheaper
model and the designated first paid fallback.)

## Selector

`tools/worker-model-select.ps1 -Depth <1|2>` (or `-Escalation`) prints JSON:

- `depth` — 1 or 2
- `selected_model` — first candidate; pass it as the `subagent` tool's `model`
- `fallback_chain` — ordered candidates to try on rate limit / timeout / failure
- `tier` — `free-rotation` | `hy4-flash` | `local` | `none`
- `exclude_local_models` - whether the maintenance switch was active
- `deepseek_gate` - DeepSeek peak-price decision (`allowed`, `reason_code`,
  `reason`, `gate_config_path`, `evaluated_at`); `allowed=false` means DeepSeek
  was omitted from every chain (peak or fail-closed)
- `rotation_index`, `rotation_count` - free-model cursor position (depth 1)
- `provider_health`, `healthy_candidates` - pre-dispatch provider liveness /
  circuit state and the ordered healthy model chain (T331, #399)
- `reasons`, `registry_evidence_timestamps`, `local_availability`, `checked_at`

Options: `-Escalation` (hard-engineering chain), `-ExcludeModel <model-id...>`
(skip rate-limited/failed models), `-ExcludeLocalModels` (maintenance switch:
drop local-provider models, read-only), `-GateConfigPath <file>` (DeepSeek gate
config; default resolves `gate-config.json` from the repo/adapter layout),
`-CooldownStatePath <file>` (default
`orchestration/state/worker-model-cooldown.json`, gitignored),
`-ProviderHealthStatePath <file>` (default
`orchestration/state/worker-model-health.json`, gitignored),
`-ProviderHealthFixturePath <file>` (deterministic health fixture),
`-LocalFallbackModel <provider/model>` (local candidate slot),
`-RecordTransportFailure <target>` / `-TransportFailureReason <reason>` /
`-TransportFailureStatus <int>` (circuit breaker transport failure input),
`-NoRotationAdvance` (read-only preview; no cursor advance),
`-SkipLocalProbe` (skip advisory local probe), `-ProbeBasalt` (advisory Basalt
reachability probe), `-RotationStatePath <file>`, `-RecordPath <file>` (append
audit records), `-Now <iso>` (tests), `-WorkerHealthFixturePath <file>` (legacy
llama.cpp fixture, compat), `-BasaltModelsFixturePath <file>` (Basalt probe
fixture, tests).

Tier `none` (chain empty) exits non-zero with `no eligible worker model —
escalate to Oscar/owner`.

Exit 0 with `selected_model`; exit non-zero with `tier: none` and
`no eligible worker model — escalate to Oscar/owner` when the chain is empty.

## Operating rules

- Depth chain order is strict; swap forward only.
- Free models rotate for depth 1; depth 2 never uses free models.
- Rate-limited/unavailable model → swap the model inside the same subagent
  session (next chain entry), same brief, record the swap; spawn a fresh worker
  only if resumption is impossible; escalate when the chain is exhausted.
- Never pin a single static model per agent. Config model pins are defaults only
  for dispatches that did not pass an explicit `model`; the orchestrator always
  passes the dispatch-time selected model.
- Never start/stop/unload/restart any inference server to change models.

## Audit cadence

Periodic (e.g. weekly). Command: `pwsh tools/worker-model-audit.ps1`.
Scheduling is a deployment step (not created here).

## Example usage

```powershell
pwsh tools/worker-model-select.ps1 -Depth 1      # level-1 subagent dispatch
pwsh tools/worker-model-select.ps1 -Depth 2      # level-2 child (spawned by a level-1 worker)
pwsh tools/worker-model-select.ps1 -Escalation   # hard-engineering escalation
pwsh tools/worker-model-select.ps1 -Depth 1 -ExcludeModel opencode-go/beam-contributor
pwsh tools/worker-model-select.ps1 -Depth 1 -ExcludeLocalModels  # local maintenance: no local-provider models
pwsh tools/provider-health-probe.ps1             # cached parallel provider liveness probe
pwsh tools/worker-model-allocation-tests.ps1     # PS 7 + PS 5.1
pwsh modules/factory-tools/tools/model-schedule/deepseek-peak-gate-tests.ps1  # peak gate, PS 7 + PS 5.1
```
