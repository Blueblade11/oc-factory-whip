# Periodic README drift-check and low-token auto-refresh (T003 / #635; hardened T504 / #636)

Owner directive 2026-12-24: keep the root `README.md` current with the
implementation without spending significant model tokens on routine checks.

## Design

**Deterministic first, model only on drift.** The daily check is a pure
PowerShell script (`tools/docs-drift-check.ps1`) with no inference, no network
calls and no state mutation (it only writes a file when `-ReportPath` is
explicitly supplied). Clean runs cost **0 model tokens**.

The scheduled `shell` action runs `tools/docs-auto-refresh.ps1`. On actionable
drift (`high` or `medium`) it files a GitHub issue (issue-first policy) and
writes a compact `.harness/docs-drift-pending.json` handoff plus
`.harness/docs-drift-report.json`, spending **0 model tokens** in the scheduled
action itself. **Board-task creation, agent dispatch and handoff deletion are
NOT automated by any script** — they are manual/orchestrator-side steps
described in [Manual follow-up](#manual-follow-up-on-drift).

## What is checked

| Check | Kind | Severity | Source of truth |
|---|---|---|---|
| Broken relative markdown link targets (path before `#`; `#anchor` fragments are **not** validated) | `broken-link` | high | live filesystem |
| Canonical `modules/factory-*` layout not reflected | `layout-drift` | high/medium | `modules/*/manifest.json` |
| References to removed root-level paths | `retired-path` | high | live filesystem |
| Live agent names absent from README | `roster-drift` | medium | `modules/factory-agents/agents/*.md` |
| Model IDs in README absent from live config/rotation catalog | `model-pin-drift` | medium | `modules/factory-config/**`, `worker-model-select.ps1` |
| Curated superseded phrases | `stale-claim` | high | `tools/docs-drift-check.ps1` denylist |
| Engine version / verb list omissions | `engine-version`, `verb-list` | low | `harness.ps1 help` |

Model IDs are matched on alphanumeric boundaries so trailing sentence
punctuation (`.`) or a trailing dash is not included in the ID. Engine verbs
are matched on non-word, non-hyphen boundaries so a verb name inside a
hyphenated word (e.g. `docs-drift-report.json`) is not treated as a mention.

`MINOR` verdicts (low severity only) are informational and exit 0; they never
wake a model. `DRIFT` (any high or medium finding) exits 1.

## Invocation

```
pwsh -NoProfile -File tools/docs-drift-check.ps1              # human-readable
pwsh -NoProfile -File tools/docs-drift-check.ps1 -Json        # machine-readable
pwsh -NoProfile -File tools/docs-drift-check.ps1 -Quiet       # verdict line only
pwsh -NoProfile -File tools/docs-drift-check.ps1 -ReportPath <path>

pwsh -NoProfile -File tools/docs-auto-refresh.ps1             # scheduled action
pwsh -NoProfile -File tools/docs-auto-refresh.ps1 -DryRun     # read-only report
```

Checker exit codes: `0` CLEAN or MINOR, `1` DRIFT, `2` error/unreadable inputs.
Auto-refresh exit codes: `0` CLEAN/MINOR, `1` DRIFT, `2` checker or `gh` error.

`-DryRun` is strictly read-only: no report, handoff or issue-body file is
written or deleted, and `gh` is never invoked.

## Scheduled automation

- ID: `aut_2a7b1c359001QRoHKNPt2NxM5k`
- Name: `daily-readme-drift-check`
- Trigger: cron `0 8 * * *` (daily, 08:00 UTC)
- Action: `shell` running `tools/docs-auto-refresh.ps1` — **0 model tokens on every run**, including drift detection and issue creation.
- No Basalt-Ada server or config changes; no concurrent model residency.

`tools/docs-auto-refresh.ps1` wraps the checker:
- `CLEAN` / `MINOR`: clears any stale `.harness/docs-drift-pending.json`, exits 0.
- `DRIFT`: files a GitHub issue in `Blueblade11/oc-factory-whip` (issue-first,
  via `gh issue create`), writes `.harness/docs-drift-report.json` and compact
  `.harness/docs-drift-pending.json`, exits 1. The temporary
  `.harness/docs-drift-issue-body.md` is removed on both success and failure
  paths; on `gh` failure the script exits 2 without writing a handoff.

## Manual follow-up (on drift)

The handoff file is a **file-based prompt for the operator/orchestrator**, not
an automated trigger: no code checks `.harness/docs-drift-pending.json` on a
timer or creates board tasks from it. When working from the handoff:

1. Create a board task cross-linked to the issue URL in the handoff
   (`harness.ps1 add` / `link-issue`), following README step 2 ("Issue first").
2. Run `tools/dispatch-gate.ps1` before dispatch.
3. Dispatch `documenter` with the compact `summary` from the handoff (no
   broad reading; minimal tokens).
4. Follow harness protocol: `impl-done` → independent `verifier` (stages 1, 2, 6)
   → `complete`; close issue only after verification, then delete the handoff.
5. Update the stale-claim denylist only when a superseded fact is deliberately
   retired, so the detector does not re-flag resolved phrases.

## Limitations

- Detects structural/factual drift expressible as filesystem or config facts;
  prose-level semantic drift still needs human or periodic model review.
- Relative link `#anchor` fragments are ignored; only the target file's
  existence is validated.
- No anchor checking or board-task/issue-auto-fix automation exists; drift
  follow-up is manual/orchestrator-side.
- The stale-claim denylist is curated and must be maintained when policies change.
- Automation runs only while the scheduled shell trigger and `gh` auth are active.
