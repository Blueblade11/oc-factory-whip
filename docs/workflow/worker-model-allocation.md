# Worker Model Allocation — Cost-First Depth-Based Dispatch Chain

Owner routing policy 2026-12-26 (T903/#812; supersedes the 2026-12-19 T140/#261
chain order for dispatch) + 2026-12-20 local-removal directive. Primary objective:
use the cheapest, least capable model that can reliably complete each task — do
not default to stronger models out of caution. Governs **temporary grunt-work
workers only** (dispatched subagents / delegated worker tasks). Does NOT govern
Oscar's primary model, the read-only `plan` (Perry) agent, or mandatory
independent verification unless dispatched as a subagent.

## Dispatch-time chains

Models are chosen **at dispatch time** from the chain for the dispatched
subagent's depth — never a fixed per-agent pin:

| Depth | Chain (first try → fallback) |
|---|---|
| **1** — subagent dispatched by the orchestrator / top level | **free `opencode-go` models in rotation**: `opencode-go/beam-contributor`, `opencode-go/subq-savant-1.4-free`, `opencode-go/iceman-contributor-free` → paid fallback: `commandcode/deepseek/deepseek-v4.1-flash` (off-peak / holiday-exempt) or `commandcode/z-ai/glm-5.3-flash` (peak window) → local tail candidates when the tunnel probe succeeds |
| **2** — child spawned by a level-1 worker | **free `opencode-go` models in rotation** → same peak/off-peak paid fallback → local tail candidates |
| **Escalation** — `-Escalation`, hard engineering only | the single paid model: `commandcode/deepseek/deepseek-v4.1-flash` (off-peak) / `commandcode/z-ai/glm-5.3-flash` (peak) |

- **Free models** are the eligible + fresh entries of the infinite-quota
  eligibility registry, tried **in rotation** (durable round-robin cursor) so
  consecutive dispatches cycle through all eligible free models.
- **Paid fallback — off-peak DeepSeek takeover (owner directive 2026-12-26):**
  the selector evaluates the DeepSeek gate schedule
  (`tools\deepseek-gate\gate-config.json`, mirrored semantics of gate.py) at the
  dispatch instant. OFF-PEAK or CN-holiday-exempt → `commandcode/deepseek/deepseek-v4.1-flash`.
  Inside a peak window → `commandcode/z-ai/glm-5.3-flash`. Gate unreadable/invalid
  fails open to `glm-5.3-flash`. `-PaidModel <id>` pins explicitly (tests /
  operator override); output carries `paid_model`.
- **`opencode-go/deepseek-v4.1-flash` is removed from every chain** (owner
  directive 2026-12-26): never appears in rotation, paid fallback, or escalation.
- **Local candidates are tail-only** (T006/#649 interpretation, owner directive
  2026-12-24): the free `opencode-go` rotation and the paid model come first;
  local candidates (`basalt/*`, `llama-local/*`) are appended at the TAIL of
  `fallback_chain` only when the desktop-local / tunnel health probe succeeds,
  and the chain stays opencode-go-only when the probe fails.
- **Oscar's orchestration pin and the build/implementer pins are
  schedule-managed** (T908/#826, T912/#830; `config/AGENTS.md` + live config):
  the top-level `model` and `agents.{time-routed,orchestrator,build,implementer}.model`
  follow the DeepSeek gate switcher — off-peak `commandcode/deepseek/deepseek-v4.1-flash`,
  peak `commandcode/z-ai/glm-5.3-flash` (see `docs/model-time-routing.md`).
  `commandcode/z-ai/glm-5.3-flash` remains the peak-window paid model for both
  the orchestration pin and the paid worker fallback.
- `-Escalation` is for hard engineering only, selected explicitly by the
  orchestrator, never automatic and never a default; it skips the free rotation
  and does not advance the rotation cursor.
- Depth follows the active `experimental.subagent_depth` (read at runtime): with
  depth 2 the orchestrator dispatches level-1 workers; a worker spawning a
  level-2 child uses the depth-2 chain.
- Keep worker briefs narrow and context limited; never let the same worker be
  the sole independent verifier of risky changes (route through the independent
  verifier).

## Search delegation (D-078, supersedes D-061/T104/#218)

Every search operation (`websearch`/`webfetch` and codebase/research lookups
`grep`/`glob`/`explore`) MUST be delegated to a subagent and MUST NOT be run
inline by the orchestrator. The search subagent model is selected at dispatch
time via `worker-model-select.ps1 -Depth 1` using the normal depth-1 chain
(free `opencode-go` rotation -> peak/off-peak paid fallback: off-peak
`commandcode/deepseek/deepseek-v4.1-flash`, peak `commandcode/z-ai/glm-5.3-flash`
-> local tail candidates) - **not** a glm-5.3-flash-only override.

On 429/quota or provider failure, swap to the next `fallback_chain` entry and
retry the same brief, record the swap, and escalate if the chain is exhausted.
Record evidence (subagent model, session ID, query/brief, artifact) for
material searches. No model identifier may be added to `agents/**` or
`modules/factory-core/**` (T067/Q-2 boundary invariant). Protocol/prompt-level
rule only (no mechanical interceptor); live global instruction is the "Search
delegation" paragraph in `~/.config/opencode/AGENTS.md` (D-078).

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
  with the next model priority in the ordered chain (depth 1 and depth 2: free
  opencode-go rotation -> paid model [off-peak
  `commandcode/deepseek/deepseek-v4.1-flash` / peak
  `commandcode/z-ai/glm-5.3-flash`] -> local tail candidates when the tunnel
  probe succeeds; `-Escalation`: the single paid model only). An immediate
  dispatch failure calls
  `-MarkRateLimited <provider/model>`; the checker's output `next_selection`
  previews the next-priority model/chain (selector invoked with
  `-NoRotationAdvance -SkipLocalProbe`).
- The checker performs no inference calls, never starts/stops servers, and does
  not modify sessions; it only writes cooldown state (atomic temp+rename).
- Commands:
  `pwsh tools/worker-rate-limit-check.ps1` (periodic/manual check);
  `pwsh tools/worker-rate-limit-check.ps1 -MarkRateLimited opencode-go/beam-contributor -SkipDetection`
  (immediate mark); `pwsh tools/worker-rate-limit-check-tests.ps1` (82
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

### 2. Local Model Availability (tail-only)
Local inference is the `llama-local` provider (`qwen3.5-4b`, served by the
llama-swap router at `http://127.0.0.1:8090`, read-only probe `GET /health`) and
`basalt/*` (Basalt-Ada at `http://127.0.0.1:8080`). The selector performs a
read-only probe and reports reachability in `local_availability`; when the
desktop-local / tunnel probe succeeds, local candidates are appended at the
**tail** of the chain after every opencode-go entry (T006/#649); when it fails,
the chain stays opencode-go-only. The dispatch attempt is the authority. Never
start/stop/unload/restart anything.

### 3. Cheaper-Model Audit
Same cadence. Rank top 3 paid chat models by cost, capability, context, reliability.
Exclude free (tier-1), decision/embedding types, missing/ambiguous pricing.
Reassess each audit; no stale claims. (`hy4-flash` is the audited top cheaper opencode-go model; the orchestration and
build/implementer pins are schedule-managed — off-peak
`commandcode/deepseek/deepseek-v4.1-flash` / peak `commandcode/z-ai/glm-5.3-flash`,
T908/#826, T912/#830 — and the paid worker fallback is the gate-selected
`commandcode/deepseek/deepseek-v4.1-flash` (off-peak) /
`commandcode/z-ai/glm-5.3-flash` (peak), per owner direction 2026-12-26,
T903/#812.)

## Selector

`tools/worker-model-select.ps1 -Depth <1|2>` prints JSON:

- `depth` — 1 or 2
- `selected_model` — first candidate; pass it as the `subagent` tool's `model`
- `fallback_chain` — ordered candidates to try on rate limit / failure
- `tier` — `free-rotation` | `deepseek-flash` | `glm-5.3-flash` | `local` | `none`
- `paid_model` — the gate-resolved (or `-PaidModel`-pinned) paid fallback model for this dispatch
- `rotation_index`, `rotation_count` — free-model cursor position
- `reasons`, `registry_evidence_timestamps`, `local_availability`, `checked_at`

Options: `-Escalation` (hard-engineering escalation chain = the single paid
model; never automatic), `-PaidModel <id|auto>` (default `auto` = DeepSeek gate
schedule decides peak/off-peak; explicit id pins), `-OffPeakPaidModel`,
`-PeakPaidModel`, `-GateConfigPath`, `-ExcludeModel <model-id...>`
(skip rate-limited/failed models), `-CooldownStatePath <file>` (default
`orchestration/state/worker-model-cooldown.json`, gitignored),
`-WorkerUrl <url>` (default `http://127.0.0.1:8090`), `-NoRotationAdvance`
(read-only preview; no cursor advance), `-SkipLocalProbe` (skip the advisory
llama.cpp health probe), `-RotationStatePath <file>`, `-RecordPath <file>`
(append audit records), `-Now <iso>` (tests; also the gate evaluation instant),
`-WorkerHealthFixturePath <file>` (tests).

Tier `none` (chain empty) exits non-zero with `no eligible worker model —
escalate to Oscar/owner`.

Exit 0 with `selected_model`; exit non-zero with `tier: none` and
`no eligible worker model — escalate to Oscar/owner` when the chain is empty.

## Operating rules

- Depth chain order is strict; swap forward only.
- Free models rotate at both depths; paid fallback is the gate-selected model
  (off-peak `commandcode/deepseek/deepseek-v4.1-flash` / peak
  `commandcode/z-ai/glm-5.3-flash`), and Oscar's orchestration pin plus the
  build/implementer pins are schedule-managed by the same DeepSeek gate switcher
  (off-peak deepseek / peak glm-5.3-flash; T908/#826, T912/#830).
- `-Escalation` is for hard engineering tasks only, chosen explicitly by the
  orchestrator — never a default and never automatic.
- Rate-limited/unavailable model → swap to the next chain entry, same brief,
  record the swap; escalate when the chain is exhausted.
- Keep instructions narrow and context limited; no worker may be the sole
  independent verifier of risky changes.
- Never pin a single static model per agent. Config model pins are defaults only
  for dispatches that did not pass an explicit `model`; the orchestrator always
  passes the dispatch-time selected model. (The top-level `model` and the
  `time-routed`/`orchestrator`/`build`/`implementer` pins are the schedule-managed
  exception: the DeepSeek gate switcher rewrites them — see
  `docs/model-time-routing.md`.)
- Never start/stop/unload/restart any inference server to change models.

## Measurement (owner request 2026-12-19)

Track hosted-token savings, completion/escalation rates, time and defects from
harness journal/evidence and selector records (`-RecordPath`; `tier` values
`free-rotation` / `deepseek-flash` / `glm-5.3-flash` / `local`). No new automatic
instrumentation is added in this policy change.

## Audit cadence

Periodic (e.g. weekly). Command: `pwsh tools/worker-model-audit.ps1`.
Scheduling is a deployment step (not created here).

## Example usage

```powershell
pwsh tools/worker-model-select.ps1 -Depth 1   # level-1 subagent dispatch
pwsh tools/worker-model-select.ps1 -Depth 2   # level-2 child (spawned by a level-1 worker)
pwsh tools/worker-model-select.ps1 -Depth 1 -ExcludeModel opencode-go/beam-contributor
pwsh tools/worker-model-select.ps1 -Depth 1 -Escalation   # hard engineering only
pwsh tools/worker-model-allocation-tests.ps1  # 121 assertions, PS 7 + PS 5.1
```
