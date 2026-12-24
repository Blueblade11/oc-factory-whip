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

## Review path

1. Template + docs land via PR (this change).
2. G7 human review of `config/opencode.json.template` is required before
   merge (owner Blueblade11; see
   `docs/workflow/autonomous-merge-policy.md`).
3. Adoption into the live config is a separate owner-approved step; the live
   config and all existing pins are untouched by this PR.

## Scheduled trigger and boundary tolerance (`-AtBoundary`)

**Canonical registration (this machine):** OpenCode shell cron
`time-routed-model-boundary` (`1 1,4,6,10 * * 1-5`, UTC) — see
[`config/cron-registry.json`](../config/cron-registry.json) and
[`docs/workflow/cron-registry.md`](workflow/cron-registry.md). Legacy Windows
Scheduled Task name: **`Time-Routed Model Boundary`**.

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
