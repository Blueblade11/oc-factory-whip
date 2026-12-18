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
