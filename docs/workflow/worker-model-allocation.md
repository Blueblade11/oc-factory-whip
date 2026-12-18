# Worker Model Allocation — Depth-Based Dispatch Chain

Owner directive 2026-12-18 (current harness). Supersedes the 2026-12-17 strict
tier order for dispatch. Governs **temporary grunt-work workers only**
(dispatched subagents / delegated worker tasks). Does NOT govern Oscar's primary
model, the read-only `plan` (Perry) agent, or mandatory independent verification
unless dispatched as a subagent.

## Dispatch-time chains

Models are chosen **at dispatch time** from the chain for the dispatched
subagent's depth — never a fixed per-agent pin:

| Depth | Chain (first try → fallback) |
|---|---|
| **1** — subagent dispatched by the orchestrator / top level | **free `opencode-go` models in rotation**: `opencode-go/beam-contributor`, `opencode-go/subq-savant-1.4-free`, `opencode-go/iceman-contributor-free` → `opencode-go/hy4-flash` → `llama-local/qwen3.5-4b` (local llama.cpp) |
| **2** — child spawned by a level-1 worker | `opencode-go/hy4-flash` → `llama-local/qwen3.5-4b` (local llama.cpp) |

- **Free models** are the eligible + fresh entries of the infinite-quota
  eligibility registry, tried **in rotation** (durable round-robin cursor) so
  consecutive depth-1 dispatches cycle through all eligible free models.
- **`opencode-go/hy4-flash`** is the first paid fallback at both depths.
- **`llama-local/qwen3.5-4b`** (llama.cpp) is always the final fallback.
- Depth follows the active `experimental.subagent_depth` (read at runtime): with
  depth 2 the orchestrator dispatches level-1 workers; a worker spawning a
  level-2 child uses the depth-2 chain. Depth 2 never uses the free models.

## Rate limits / failures — swap models, same brief

When a dispatched model is **rate-limited** (HTTP 429 / quota exhausted) or
unavailable (model/provider error), the orchestrator **swaps to the next model
in the chain** and retries the **same task brief** (re-dispatch with the next
`model`, or switch the session model via the OpenCode API):

1. Attempt the current candidate with the selected model.
2. On rate limit / unavailable / provider error: take the next entry from
   `fallback_chain` and retry the same brief (do not start a different task,
   do not lose the brief).
3. Record each swap (task note / journal event) — failed or incomplete work is
   never silently discarded.
4. If the chain is exhausted: escalate (`tier: none` / owner) — never silently
   drop the task, never pin a single model by hand.

`-ExcludeModel` re-runs the selector without the rate-limited model(s); the
model is excluded for that dispatch, not globally blacklisted.

## Periodic rate-limit check and model cool-off (T097, owner 2026-12-18)

A Windows Scheduled Task **`OpenCode Worker Rate-Limit Check`** runs
`tools/worker-rate-limit-check.ps1` **every 10 minutes**. It inspects recent
subagent sessions (sessions with a `parentID`, active or updated within the
lookback window) via the OpenCode API (`/api/session/active`,
`/api/session`, `/api/session/{id}/message`) for provider rate-limit errors
(HTTP 429 / `provider.rate-limit` / "rate limit") and cools off each affected
model:

- **Cooldown state:** `orchestration/state/worker-model-cooldown.json`
  (gitignored) - entry per `providerID/modelID`: `rate_limited_at`,
  `cool_off_until`, `source`, `retry_after_ms`.
- **Duration:** `clamp(retryAfterMs, 60s, CooldownMinutes*60)` (default
  `CooldownMinutes=60`); no retry-after (or manual mark) => 60 minutes; never
  more than 1 hour from detection; any later existing expiry is preserved.
- **Selector:** `worker-model-select.ps1` omits cooling models from
  `selected_model` and `fallback_chain` until `cool_off_until`; expired entries
  are ignored; corrupt cooldown state is ignored with a recorded reason
  (advisory, never blocks dispatch). Output includes `cooldown_state`
  (`path`, `active`).
- **Retry with next model priority:** on a rate limit the same brief is retried
  with the next model priority in the ordered chain (depth 1: free opencode-go
  rotation -> `opencode-go/hy4-flash` -> `llama-local/qwen3.5-4b`; depth 2:
  `hy4-flash` -> `llama-local/qwen3.5-4b`). An immediate dispatch failure calls
  `-MarkRateLimited <provider/model>`; the checker's output `next_selection`
  previews the next-priority model/chain (selector invoked with
  `-NoRotationAdvance -SkipLocalProbe`).
- The checker performs no inference calls, never starts/stops servers, and does
  not modify sessions; it only writes cooldown state (atomic temp+rename).
- Commands:
  `pwsh tools/worker-rate-limit-check.ps1` (periodic/manual check);
  `pwsh tools/worker-rate-limit-check.ps1 -MarkRateLimited opencode-go/beam-contributor -SkipDetection`
  (immediate mark); `pwsh tools/worker-rate-limit-check-tests.ps1` (33
  assertions, PS 7 + PS 5.1).

**Windowless scheduled-task launch (T107, issue #221).** The task runs as the
interactive user (InteractiveToken). `-WindowStyle Hidden` on `powershell.exe`
alone still flashes a console window under InteractiveToken because Windows
creates the console before PowerShell hides it. The task therefore launches
through the windowless VBScript launcher
(`tools/task-hidden-launcher.vbs`, window style 0, synchronous wait, child exit
code propagated via `WScript.Quit` so `LastTaskResult` reflects the real
result):

- **Program/script:** `wscript.exe`
- **Arguments (exact, re-register as-is):** `//B //NoLogo "D:\oc-factory-whip\tools\task-hidden-launcher.vbs" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "D:\oc-factory-whip\tools\worker-rate-limit-check.ps1"`
- **Trigger:** every 10 minutes (unchanged).

`//B //NoLogo` suppress script-engine UI and the banner. Do not revert to a
direct `powershell.exe ... -WindowStyle Hidden` action.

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
Local llama.cpp = the `llama-local` provider (`qwen3.5-4b`). The selector
performs a read-only GET `${WorkerUrl}/health` (default `http://10.0.0.18:8080`)
and reports reachability in `local_availability`; the final chain entry always
includes `llama-local/qwen3.5-4b` and the dispatch attempt is the authority.
Never start/stop/unload/restart anything.

### 3. Cheaper-Model Audit
Same cadence. Rank top 3 paid chat models by cost, capability, context, reliability.
Exclude free (tier-1), decision/embedding types, missing/ambiguous pricing.
Reassess each audit; no stale claims. (`hy4-flash` is the audited top cheaper
model and the designated first paid fallback.)

## Selector

`tools/worker-model-select.ps1 -Depth <1|2>` prints JSON:

- `depth` — 1 or 2
- `selected_model` — first candidate; pass it as the `subagent` tool's `model`
- `fallback_chain` — ordered candidates to try on rate limit / failure
- `tier` — `free-rotation` | `hy4-flash` | `local` | `none`
- `rotation_index`, `rotation_count` — free-model cursor position (depth 1)
- `reasons`, `registry_evidence_timestamps`, `local_availability`, `checked_at`

Options: `-ExcludeModel <model-id...>` (skip rate-limited/failed models),
`-CooldownStatePath <file>` (default `orchestration/state/worker-model-cooldown.json`,
gitignored), `-NoRotationAdvance` (read-only preview; no cursor advance),
`-SkipLocalProbe` (skip the advisory llama.cpp health probe),
`-RotationStatePath <file>`, `-RecordPath <file>` (append audit records),
`-Now <iso>` (tests), `-WorkerHealthFixturePath <file>` (tests).

Tier `none` (chain empty) exits non-zero with `no eligible worker model —
escalate to Oscar/owner`.

Exit 0 with `selected_model`; exit non-zero with `tier: none` and
`no eligible worker model — escalate to Oscar/owner` when the chain is empty.

## Operating rules

- Depth chain order is strict; swap forward only.
- Free models rotate for depth 1; depth 2 never uses free models.
- Rate-limited/unavailable model → swap to the next chain entry, same brief,
  record the swap; escalate when the chain is exhausted.
- Never pin a single static model per agent. Config model pins are defaults only
  for dispatches that did not pass an explicit `model`; the orchestrator always
  passes the dispatch-time selected model.
- Never start/stop/unload/restart any inference server to change models.

## Audit cadence

Periodic (e.g. weekly). Command: `pwsh tools/worker-model-audit.ps1`.
Scheduling is a deployment step (not created here).

## Example usage

```powershell
pwsh tools/worker-model-select.ps1 -Depth 1   # level-1 subagent dispatch
pwsh tools/worker-model-select.ps1 -Depth 2   # level-2 child (spawned by a level-1 worker)
pwsh tools/worker-model-select.ps1 -Depth 1 -ExcludeModel opencode-go/beam-contributor
pwsh tools/worker-model-allocation-tests.ps1  # 51 assertions, PS 7 + PS 5.1
```
