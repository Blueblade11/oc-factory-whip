# Periodic README drift-check and low-token auto-refresh (T003 / #635)

Owner directive 2026-12-24: keep the root `README.md` current with the
implementation without spending significant model tokens on routine checks.

## Design

**Deterministic first, model only on drift.** The daily check is a pure
PowerShell script (`tools/docs-drift-check.ps1`) with no inference, no network
calls and no state mutation. Clean runs cost **0 model tokens**. Only when
actionable drift (`high` or `medium`) is detected does the scheduled automation
file an issue, create a board task and dispatch a `documenter` to auto-fix the
README; the fix then goes through the independent `verifier` before completion.

## What is checked

| Check | Kind | Severity | Source of truth |
|---|---|---|---|
| Broken relative markdown links / anchors | `broken-link` | high | live filesystem |
| Canonical `modules/factory-*` layout not reflected | `layout-drift` | high/medium | `modules/*/manifest.json` |
| References to removed root-level paths | `retired-path` | high | live filesystem |
| Live agent names absent from README | `roster-drift` | medium | `modules/factory-agents/agents/*.md` |
| Model IDs in README absent from live config/rotation catalog | `model-pin-drift` | medium | `modules/factory-config/**`, `worker-model-select.ps1` |
| Curated superseded phrases | `stale-claim` | high | `tools/docs-drift-check.ps1` denylist |
| Engine version / verb list omissions | `engine-version`, `verb-list` | low | `harness.ps1 help` |

`MINOR` verdicts (low severity only) are informational and exit 0; they never
wake a model. `DRIFT` (any high or medium finding) exits 1.

## Invocation

```
pwsh -NoProfile -File tools/docs-drift-check.ps1              # human-readable
pwsh -NoProfile -File tools/docs-drift-check.ps1 -Json        # machine-readable
pwsh -NoProfile -File tools/docs-drift-check.ps1 -Quiet       # verdict line only
pwsh -NoProfile -File tools/docs-drift-check.ps1 -ReportPath <path>
```

Exit codes: `0` CLEAN or MINOR, `1` DRIFT, `2` error/unreadable inputs.

## Scheduled automation

- ID: `aut_2a7b1c359001QRoHKNPt2NxM5k`
- Name: `daily-readme-drift-check`
- Trigger: cron `0 8 * * *` (daily, 08:00 UTC)
- Action: `shell` running `tools/docs-auto-refresh.ps1` — **0 model tokens on every run**, including drift detection and issue creation.
- No Basalt-Ada server or config changes; no concurrent model residency.

`tools/docs-auto-refresh.ps1` wraps the checker:
- `CLEAN` / `MINOR`: clears any stale `.harness/docs-drift-pending.json`, exits 0 silently.
- `DRIFT`: files a GitHub issue in `Blueblade11/oc-factory-whip` (issue-first),
  writes compact `.harness/docs-drift-pending.json` + `.harness/docs-drift-report.json`,
  exits 1.

## Auto-fix path (on drift)

The orchestrator checks for `.harness/docs-drift-pending.json` at the start of
its loop (step 1, "Inspect state") and, if present:

1. Creates a board task cross-linked to the issue URL in the handoff.
2. Runs `tools/dispatch-gate.ps1` before dispatch.
3. Dispatches `documenter` with the compact `summary` from the handoff (no
   broad reading; minimal tokens).
4. Follows harness protocol: `impl-done` → independent `verifier` (stages 1, 2, 6)
   → `complete`; close issue only after verification, then delete the handoff.
5. Updates the stale-claim denylist only when a superseded fact is deliberately
   retired, so the detector does not re-flag resolved phrases.

## Limitations

- Detects structural/factual drift expressible as filesystem or config facts;
  prose-level semantic drift still needs human or periodic model review.
- The stale-claim denylist is curated and must be maintained when policies change.
- Automation runs only while the OpenCode session/server is active.
