# Model Time Routing (TR002, GitHub issue #181)

Additive `agents.time-routed` block in `config/opencode.json.template` and the
operational rules for a DeepSeek-backed, off-peak-oriented agent pin. The live
config (`%USERPROFILE%\.config\opencode\opencode.json`) is **not** edited by
this change — the template is the reviewable proposal; adoption is a separate
owner-approved step.

> **G7 human review required.** `config/opencode.json.template` is a
> human-review-required path under `docs/workflow/autonomous-merge-policy.md`
> (G7 scope): any PR touching it must be reviewed and merged by the human
> owner (Blueblade11), never merged autonomously.

## The template block

```json
"time-routed": {
    "model": "opencode-go/deepseek-v4.1-flash"
}
```

(inside the existing `agents` object; full block shown in
`config/opencode.json.template`)

- **Strictly additive.** Every existing agent, provider and default-model
  entry is preserved byte-for-byte; no other entry changes.
- **Initial model:** `opencode-go/deepseek-v4.1-flash` — the managed OpenCode
  Go provider. It is a candidate routing target only; nothing else pins it.
  See `docs/reports/20261217-deepseek-usage-audit.md` for how
  `opencode-go/*` DeepSeek usage is billed on this machine (managed /
  subscription provider; no per-token charge recorded).
- The block does not alter the top-level default (`basalt/qwen4-local`) or
  any existing agent pin.

## UTC peak windows

DeepSeek prices API usage lower off-peak. The authoritative schedule lives in
[`docs/deepseek-price-gate.md`](deepseek-price-gate.md) (owner-confirmed
2026-12-16; source: <https://api-docs.deepseek.com/quick_start/pricing>):

| Window (UTC) | Days | Treatment |
|---|---|---|
| 01:00–04:00 | Mon–Fri only | **Peak** |
| 06:00–10:00 | Mon–Fri only | **Peak** |
| 04:00–06:00, 10:00–01:00 | Mon–Fri | Off-peak |
| all day | Sat + Sun | Off-peak |

Windows are **start-inclusive, end-exclusive** (`04:00:00` sharp is off-peak;
`01:00:00` sharp is peak).

## CN holiday alignment

Covered Chinese public holidays are treated as **off-peak**: the holiday
exemption overrides the peak windows (State Council notices, coverage
2025–2027 in `tools/deepseek-gate/holidays-cn.json`). Coverage ends 2027 —
2028+ dates are treated as non-holidays (peak applies normally) until the
calendar is updated; that is the safe direction. Details:
[`docs/deepseek-price-gate.md`](deepseek-price-gate.md) § Holiday coverage.

## Scheduled evaluation: 4 boundary triggers (TR005, issue #192, decision D-035)

The switcher (`tools/model-schedule/set-time-routed-model.ps1`) is driven by
**4 boundary triggers per weekday** (UTC, Mon–Fri), **replacing the earlier
every-5-minute polling proposal** — that repetition is removed; evaluation
happens only at these four instants per weekday:

| Trigger (UTC) | Relative to the schedule | Fires |
|---|---|---|
| 00:59 | 1 min before the 01:00 peak start | Mon–Fri |
| 04:01 | 1 min after the 04:00 peak end | Mon–Fri |
| 05:59 | 1 min before the 06:00 peak start | Mon–Fri |
| 10:01 | 1 min after the 10:00 peak end | Mon–Fri |

Each trigger runs the switcher with `-AtBoundary`: the script finds the
nearest configured peak-window boundary (start or end instant) within a
60-second tolerance of the real UTC clock and evaluates the schedule **at
that boundary instant** (gate config remains the single source of truth;
`gate.py` and `gate-config.json` are unchanged):

- **Pre-peak triggers (00:59, 05:59)** match a window START boundary; start
  is inclusive, so the decision is PEAK → `vercel/deepseek/deepseek-v4.1-flash-1214`
  (owner-approved peak target, 2026-12-31; switcher default).
- **Post-peak triggers (04:01, 10:01)** match a window END boundary; end is
  exclusive, so the decision is OFF-PEAK → `commandcode/deepseek/deepseek-v4.1-flash`.
- **Covered CN holidays still override:** at a holiday pre-peak instant the
  boundary is found but evaluation yields `holiday_exempt` → off-peak
  (deepseek), per the holiday-exemption rule above.
- **Fail closed:** if no boundary is within tolerance (wrong firing time,
  clock skew, unexpected day), the run exits 1 without writing.

## Vercel provider and dispatch validation (T932 / #859)

- The Vercel AI Gateway provider relies on OpenCode's built-in provider plus
  the OpenCode auth store (no explicit settings block in
  `config/opencode.json.template`; that template is G7 human-review only and
  is not modified by this change).
- Dispatch model arguments are validated fail-closed by
  `tools/dispatch-model-string.ps1`: a clean `provider/model` string with an
  optional `#variant` suffix (none/low/medium/high/xhigh/max), rejecting
  whitespace, newlines, XML/tool payloads and other forbidden characters.
  `-AsOfUtc` is rejected together with `-AtBoundary` (ambiguous evaluation
  time); `-Status -AtBoundary` stays read-only (prints real now, chosen
  boundary, decision, target model and current value, exit 0).

### Local-time conversion caveat (machine currently UTC-7)

Windows scheduled tasks are registered in **local** time, while the triggers
above are UTC instants. This machine is currently **UTC-7**, so the three
early-UTC triggers roll back into the previous local day, and their weekday
sets are offset by one day (the UTC day boundary 00:00 falls inside the
local day at UTC-7):

| Trigger (UTC, Mon–Fri) | Local time (UTC-7) | Local weekdays to register |
|---|---|---|
| Mon–Fri 00:59 | previous day **17:59** | Sun, Mon, Tue, Wed, Thu |
| Mon–Fri 04:01 | previous day **21:01** | Sun, Mon, Tue, Wed, Thu |
| Mon–Fri 05:59 | previous day **22:59** | Sun, Mon, Tue, Wed, Thu |
| Mon–Fri 10:01 | same day **03:01** | Mon, Tue, Wed, Thu, Fri |

Registering 17:59/21:01/22:59 on Mon–Fri local would target the WRONG UTC
days (it would cover UTC Tue–Sat, miss Monday's peak start, and the Saturday
run would fail closed with no boundary within tolerance). If the machine's
time zone ever changes — including DST
transitions in a DST-observing zone — re-derive this table before touching
the scheduled tasks. The scheduled-task registration itself is a separate
orchestrator deployment step (post-verification), not part of this change.

### Missed-run risk (owner-accepted)

With only 4 triggers per weekday and **no polling recovery net**, a missed or
failed run leaves `agents.time-routed.model` stale until the next trigger
(machine off/asleep, task latency beyond the 60 s tolerance, etc.). The owner
accepted this risk in D-035 / issue #192. Fail-closed semantics keep the
failure safe: a late or misaligned run never writes a stale decision, and the
next trigger self-corrects.

## DeepSeek price-gate scope — what this does NOT change

The local price gate (`tools/deepseek-gate/`, runbook in
[`docs/deepseek-price-gate.md`](deepseek-price-gate.md)) governs **only
direct `api.deepseek.com` traffic**: it gates OpenCode's local `deepseek`
provider when that provider is repointed at the loopback proxy
(`http://127.0.0.1:8791/v1`). Traffic to `opencode-go/*` models — including
`opencode-go/deepseek-v4.1-flash` used by the `time-routed` block — goes to
the managed OpenCode Go endpoint and is **not** touched, routed or blocked by
the gate. The `time-routed` block therefore has no interaction with the
price gate; the gate remains the sole authority for direct DeepSeek requests,
and direct `api.deepseek.com` calls by any other tool are not gated either.

## Session stickiness

An existing OpenCode session **keeps the model it selected** at session start.
Config changes — including this template block once (and if) it is adopted
into the live config — do not silently re-model a running session; reselect
the model if a session should follow a new pin. This matches the existing
profile/stickiness rule documented for the Basalt/Perry setup in
`config/AGENTS.md`.

## Scheduled task (windowless launch, T107 / issue #221)

The **`OpenCode Time-Routed Model`** Windows Scheduled Task runs the switcher at
4 weekday boundary triggers (unchanged) as the interactive user
(InteractiveToken). `-WindowStyle Hidden` on `powershell.exe` alone still
flashes a console window under InteractiveToken because Windows creates the
console before PowerShell hides it, so the task launches through the windowless
VBScript launcher (`tools/task-hidden-launcher.vbs`, window style 0, synchronous
wait, child exit code propagated via `WScript.Quit` so `LastTaskResult` reflects
the real result). `//B //NoLogo` suppress script-engine UI and the banner.

Exact action to register (re-register as-is; 4 weekday boundary triggers
unchanged):

- **Program/script:** `wscript.exe`
- **Arguments:** `//B //NoLogo "D:\oc-factory-whip\tools\task-hidden-launcher.vbs" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "D:\oc-factory-whip\tools\model-schedule\set-time-routed-model.ps1" -AtBoundary -Quiet`

The companion **`OpenCode Worker Rate-Limit Check`** task (every 10 minutes) uses
the same launcher:

- **Program/script:** `wscript.exe`
- **Arguments:** `//B //NoLogo "D:\oc-factory-whip\tools\task-hidden-launcher.vbs" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "D:\oc-factory-whip\tools\worker-rate-limit-check.ps1"`

Do not revert either task to a direct `powershell.exe ... -WindowStyle Hidden`
action.

## Review path

1. Template + docs land via PR (this change).
2. G7 human review of `config/opencode.json.template` is required before
   merge (owner Blueblade11; see
   `docs/workflow/autonomous-merge-policy.md`).
3. Adoption into the live config is a separate owner-approved step; the live
   config and all existing pins are untouched by this PR.

## Scheduled trigger and boundary tolerance (`-AtBoundary`)

**Canonical registration (this machine, T1098 / #1074):** the live OpenCode
Model Schedule automations are three UTC crons (`59 0,5 * * 1-5`,
`1 4,10 * * 1-5`, and the weekend reconcile `0 19 * * 0,6`) that run the
**origin-main mirror** switcher shim
`F:\Opencode Projects\oc-factory-whip.worktrees\origin-main\tools\model-schedule\set-time-routed-model.ps1`
with `-AgentIds 'time-routed,orchestrator,build,implementer' -ScheduleOwnedOnly`
(plus `-AtBoundary` on the two weekday boundary crons). The canonical contract
(ids, crons, commands, targets) lives in
[`config/model-schedule-automations.json`](../config/model-schedule-automations.json)
and is validated/diffed by `tools/model-schedule-automations.ps1`
(`-CheckSpec`, `-Audit -InventoryPath`, `-PrintUpdatePayload`). Never point the
automations back at the stale local main checkout, `sync-factory-live.ps1`, or
the `factory-live` runtime copy. Owner-approved targets (2026-12-31): off-peak
`commandcode/deepseek/deepseek-v4.1-flash`, peak
`vercel/deepseek/deepseek-v4.1-flash-1214` (both switcher defaults;
`tools/model-schedule-peak-target-drift-check.ps1` checks repo-vs-deployed
drift). Legacy Windows Scheduled Task name: **`Time-Routed Model Boundary`**;
`config/cron-registry.json` ID backfill is tracked in #1075.

`tools/model-schedule/set-time-routed-model.ps1` supports a boundary-triggered
mode for cron/scheduled-task use (`-AtBoundary`). When `-AtBoundary` is set,
the script accepts a run only when the evaluation instant (`-Now` / `-AsOfUtc`,
or current UTC time) is within `-BoundaryToleranceSec` seconds of a configured
peak-window boundary (a window `startUtc` or `endUtc`, seconds-of-day, UTC).
Runs outside that tolerance fail closed (exit 1, no config write, no backup) so
mid-window or accidental invocations cannot flip the pin.

**Reconciled trigger/tolerance semantics (T108 / #222):** post-peak scheduled
triggers fire at **boundary+60s** (60 seconds after the peak-window end, e.g.
`10:01:00Z` for the `06:00-10:00` window). The default
`-BoundaryToleranceSec` is **120s** = 60s scheduled trigger offset + 60s jitter
margin. This means a boundary+60s trigger (and normal scheduler jitter around it)
is accepted, while far-off invocations still fail closed. Pre-peak triggers at
boundary-60s (e.g. `05:59:00Z` before the `06:00` start) are also within
tolerance. The tolerance does not change the peak/off-peak decision or the model
mapping; it only gates whether a boundary-triggered invocation is allowed to act.

**Observed failure (2026-12-18):** the post-peak trigger at 03:01 local /
`10:01:00Z` (boundary+60s after the `10:00:00Z` peak end) was rejected by a
strict 60s boundary gate because scheduler jitter pushed the actual invocation
past the tolerance (`LastTaskResult=1`, no write, stale `hy4-flash` pin during
off-peak). Widening the default tolerance to 120s (offset + jitter margin)
accepts the intended boundary+60s trigger while preserving fail-closed behaviour
for out-of-window runs.

Live scheduled-task re-registration / verification is an operator step after the
change is verified and merged (not performed by this script).
