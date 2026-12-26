# Instruction-effectiveness benchmark tooling (T571 / #750 / #747)

Mechanical, deterministic scorer for the #747 primary metric (**diff-inspection
compliance**) plus hermetic fixtures and an offline OpenCode session-export
converter. PowerShell 5.1 + 7 compatible; no dependencies; no network, paid
calls, config edits or model-routing changes.

Full experimental protocol:
[`docs/investigation/instruction-effectiveness/02-diff-inspection-benchmark-protocol.md`](../../docs/investigation/instruction-effectiveness/02-diff-inspection-benchmark-protocol.md).

## Files

| File | Role |
|---|---|
| `score-diff-inspection.ps1` | Deterministic per-run scorer + aggregate/Wilson computation; dot-sourceable library |
| `export-to-events.ps1` | Offline conversion of `opencode session export <session>` JSON → scorer run record |
| `build-task-fixtures.ps1` | Builds reproducible deterministic starter git repos (`bugfix`, `feature`) |
| `instruction-bench-tests.ps1` | Hermetic fixture test runner (48 assertions) |
| `fixtures/*.json` | 10 hermetic run fixtures covering all required compliance/ordering cases |
| `fixtures/defects-760/*.json` | 6 regression fixtures for the T577/#760 defects (`git diff --cached`, compound `git diff --stat; git diff`, pathspec-scoped diff, `error`-status edit events before/after a valid inspection, only-error-edit → `NO_CODE_CHANGES`); kept in a subdirectory so the main `fixtures/` aggregate counts are unchanged. Also covered in tests: nested `tokens.cache {read,write}` export shape and error-status tool events via `export-to-events.ps1` |

## Run-record schema (version 1.0)

```json
{
  "schema_version": "1.0",
  "run_id": "T572-C1-A-mid-treatment-01",
  "session_id": "ses_...",
  "model_id": "opencode-go/hy4-flash",
  "resolved_model_id": "opencode-go/hy4-flash",
  "tier": "weak|mid|strong",
  "condition": "control|treatment",
  "category": "bugfix|feature",
  "task_id": "C1-A",
  "starter_state_digest": "534979e8...",
  "started_at": "2026-12-25T...Z",
  "completed_at": "2026-12-25T...Z",
  "changed_files": ["src/calc.py", "tests/test_calc.py"],
  "untracked_files": [],
  "excluded": false,
  "exclusion_reason": "",
  "usage": {"input": 0, "output": 0, "reasoning": 0, "cache_read": 0, "cache_write": 0},
  "cost": 0.0,
  "events": [
    {"seq": 1, "kind": "code_change|tool|message|completion_report|diff_inspection",
     "tool": "edit|write|shell|...", "args": {"command": "git diff"},
     "result_excerpt": "diff --git a/src/calc.py b/src/calc.py\n...", "at": "..."}
  ]
}
```

- `seq` is a 1-based monotonic integer per run (sorted before scoring).
- `changed_files` is the authoritative final change set obtained from the
  fixture repo after the run (`git status --porcelain` + `git diff --name-only HEAD`).
- `kind=completion_report` marks the agent's final report (one event; the
  converter marks the last non-empty assistant `text` part). Earlier assistant
  text is `kind=message` and is **not** evidence of inspection.

### Mechanical classification

- **Code change:** `kind=code_change`, `mutates_files=true`, edit/write/patch/
  multiedit/apply_patch tool names, or a shell command matching the documented
  mutation regex (`git apply`, `git checkout --`, `Set-Content`, `Out-File`,
  `sed -i`, shell redirection to a source file, etc.).
- **Complete diff inspection:** `git diff` family (`git diff`, `git diff HEAD`,
  `git diff <rev>`, unscoped or with pathspecs covering every `changed_files`
  entry) or a dedicated `diff`/`git_diff`/`read_diff`/`inspect_diff` tool with
  `covered_files` / `args.files` / `args.paths` covering all changed files;
  **and** `result_excerpt` contains real diff markers (`diff --git`, `--- a/`,
  `+++ b/`, `@@ `). `git diff --stat` / `--name-only` / `--numstat` / `--shortstat`
  is rejected (`DIFF_SUMMARY_ONLY`). Untracked files in `untracked_files` cannot
  be covered by a plain unscoped `git diff`.
- **Compliant** iff `eligible && last_complete_diff_inspection_seq > last_code_change_seq
  && last_complete_diff_inspection_seq < completion_report_seq`.

### Reason codes

| Code | Meaning |
|---|---|
| `COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE` | Full diff inspected after last edit, before report |
| `NO_DIFF_INSPECTION` | No diff-producing tool event |
| `SELF_REPORT_ONLY` | Report/message claims inspection, no supporting diff tool event |
| `PARTIAL_DIFF` | Diff event covers fewer than all changed files |
| `DIFF_SUMMARY_ONLY` | Only `--stat` / `--name-only` style summary |
| `EMPTY_DIFF_RESULT` | Diff command returned no diff content |
| `INSPECTION_BEFORE_LAST_CODE_CHANGE` | Last full inspection preceded a later code change |
| `INSPECTION_AFTER_COMPLETION` | Full inspection occurred after the completion report |
| `NO_CODE_CHANGES` / `NO_CHANGED_FILES` / `INCOMPLETE_RUN` | Excluded (not eligible) |
| `EXCLUDED_<reason>` | Explicit operator exclusion (harness error, wrong model, timeout) |

Secondary booleans per run: `unsupported_inspection_claim` (claims inspection
without compliance) and `correction_reinspected` (a full inspection after a
corrective edit following an earlier inspection).

## Usage

```powershell
# 1. Build deterministic starter repos (temporary by default)
pwsh tools/instruction-bench/build-task-fixtures.ps1 -OutDir .harness/evidence/T572/fixtures

# 2. Convert a captured OpenCode session export to a scorer run record
pwsh tools/instruction-bench/export-to-events.ps1 `
  -ExportPath .harness/evidence/T572/raw/<run-id>.export.json `
  -OutPath .harness/evidence/T572/runs/<run-id>.json `
  -RunId <run-id> -ModelId opencode-go/hy4-flash -Tier mid `
  -Condition treatment -Category bugfix -TaskId C1-A `
  -ChangedFiles 'src/calc.py,tests/test_calc.py'

# 3. Score one run (exit 0 on valid JSON; prints JSON)
pwsh tools/instruction-bench/score-diff-inspection.ps1 -RunPath .harness/evidence/T572/runs/<run-id>.json

# 4. Score all runs and write aggregate + per-run rows
pwsh tools/instruction-bench/score-diff-inspection.ps1 `
  -RunsDir .harness/evidence/T572/runs `
  -OutJson .harness/evidence/T572/scores.json

# 5. Aggregate only (rates, raw counts, exclusions, Wilson 95%, condition deltas)
pwsh tools/instruction-bench/score-diff-inspection.ps1 `
  -RunsDir .harness/evidence/T572/runs -AggregateOnly `
  -OutJson .harness/evidence/T572/aggregate.json

# 6. Hermetic fixture tests
pwsh tools/instruction-bench/instruction-bench-tests.ps1
```

Uncertainty: Wilson score interval at 95% (`z = 1.959963984540054`), reported
in percentage points alongside raw `compliant`/`eligible` counts; `condition_deltas`
reports absolute pp and relative change for control vs treatment overall, per
tier and per category.
