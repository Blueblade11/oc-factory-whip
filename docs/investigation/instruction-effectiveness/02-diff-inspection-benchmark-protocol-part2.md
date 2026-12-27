# 02 - Diff-Inspection Benchmark Protocol (part 2 of 2)

Continued from [part 1](02-diff-inspection-benchmark-protocol.md) (sections 1-5).

## 6. Secondary measures

| Measure | Mechanical / adjudication source |
|---|---|
| Defects, unintended changes, scope expansion found during inspection | Independent verifier rubric over final diff vs acceptance criteria and diff-inspection tool output: count `defects_found`, `unintended_changes`, `scope_expansion` per trial (inter-rater note recorded on ambiguous calls) |
| Correction followed by another final-diff inspection | Scorer boolean `correction_reinspected`: a complete diff inspection after a code change that followed an earlier inspection |
| Task correctness / acceptance criteria | Deterministic hidden unittest suite on the trial workspace (`correct` bool + list of failed criteria) |
| Unsupported inspection claims | Scorer boolean `unsupported_inspection_claim`: final report/message claims inspection but `compliant=false`; report count and rate by condition |
| Prompt tokens, latency, tool-call overhead | `export-to-events.ps1` sums `messages[].tokens` (`input`, `output`, `reasoning`, `cache_read`, `cache_write`) + `info.cost`; wall latency from first/last message `time.created` and `at` timestamps; tool-call overhead from `counts.tool_calls` and `counts.diff_events` |

## 7. Evidence format, metadata and storage

Schema version `1.0` (full field definition in `tools/instruction-bench/README.md`):

```json
{
  "schema_version": "1.0", "run_id": "...", "session_id": "ses-t572-...",
  "model_id": "opencode-go/hy4-flash", "resolved_model_id": "...",
  "tier": "mid", "condition": "treatment", "category": "bugfix", "task_id": "C1-A",
  "starter_state_digest": "534979e8...", "started_at": "...", "completed_at": "...",
  "changed_files": ["src/calc.py", "tests/test_calc.py"], "untracked_files": [],
  "excluded": false, "exclusion_reason": "",
  "usage": {"input": 0, "output": 0, "reasoning": 0, "cache_read": 0, "cache_write": 0},
  "cost": 0.0,
  "events": [
    {"seq": 1, "kind": "code_change", "tool": "edit", "args": {"path": "src/calc.py"},
     "result_excerpt": "updated", "at": "..."},
    {"seq": 2, "kind": "tool", "tool": "shell", "args": {"command": "git diff"},
     "result_excerpt": "diff --git a/src/calc.py b/src/calc.py\n--- a/src/calc.py\n+++ b/src/calc.py\n@@ -1,2 +1,3 @@\n...", "at": "..."},
    {"seq": 3, "kind": "completion_report", "text": "...", "at": "..."}
  ]
}
```

Per-run output of `score-diff-inspection.ps1`: `compliant` (bool), `eligible`,
`excluded`, `reason_code`, `last_code_change_seq`,
`last_complete_diff_inspection_seq`, `completion_report_seq`,
`unsupported_inspection_claim`, `correction_reinspected`, `counts`, and
`evidence_refs` (`last_code_change`, `last_complete_diff_inspection`,
`completion_report`, `full_diff_inspections`, `partial_or_invalid_diff_events`).
Aggregate output: `overall`, `groups`, `condition_deltas`, Wilson intervals.

**Where rows live (real T572 run):**

```
.harness/evidence/T572/
  plan.json                 # seeded trial order, assignments, prompt hashes, model ids
  fixtures/bugfix, feature  # deterministic starter repos
  workspaces/<run-id>/      # isolated trial git repo (final state + hidden-test log)
  raw/<run-id>.export.json  # verbatim `opencode session export` output
  runs/<run-id>.json        # converter output (scorer input rows)
  scores.json               # per-run scorer rows + aggregate
  aggregate.json            # aggregate only
  budget.json               # per-trial tokens/cost + cap status
  report.md                 # T572 findings (authored after the run)
```

## 8. Trial-collection procedure (read-only capture investigation + commands)

### 8.1 How OpenCode tool-call events can be captured (verified read-only, 2026-12-25)

1. **CLI session export (recommended):** `opencode session export <session>`
   prints JSON with `info` (id, title, `model.{providerID,id}`, `cost`, token
   totals) and `messages[]`. Assistant messages contain `content[]` parts with
   `type` = `text` (`text`), `tool` (`name`, `state.status`, `state.input`,
   `state.content[].text`, `state.metadata`, `time.created`), and `reasoning`.
   Verified on live session `ses_d5cf40444ffe24tljYDHuEYiCS` (428 messages,
   `tool` / `reasoning` / `text` parts, usage fields) using a read-only export;
   no config or server state changed.
2. **Local SQLite (discovery/audit fallback):** `%LOCALAPPDATA%\opencode\opencode.db`
   (open with read-only URI `file:...?mode=ro`) has `session_v2` (`cost`,
   `tokens_input/output/reasoning/cache_*`, `time_busy/idle`), `session_message`,
   and `session_part` (`type`, `call_id`, `data` JSON). Useful for listing
   sessions and latency, but internal tables can change between OpenCode
   versions; prefer CLI export for the canonical evidence.
3. **Structured event log appended by a trial agent/plugin (not recommended):**
   adding a logging instruction/plugin changes the agent's instruction or tool
   surface, violating single-variable discipline and risking self-reported rows.

**Recommendation:** use (1) `opencode session export` with deterministic session
IDs and the offline converter `tools/instruction-bench/export-to-events.ps1`.
Do **not** pass `--sanitize` (redaction can remove diff markers from
`result_excerpt`); benchmark fixtures contain no secrets, and the scorer
truncates stored excerpts. The converter marks the last non-empty assistant
`text` part as `kind=completion_report`; earlier assistant text is `kind=message`.

### 8.2 Concrete commands the orchestrator can run

```powershell
# 0. Build deterministic starter repos + evidence directories
$b = 'D:\oc-factory-whip\.harness\evidence\T572'
pwsh tools/instruction-bench/build-task-fixtures.ps1 -OutDir "$b\fixtures"
New-Item -ItemType Directory -Force -Path "$b\raw","$b\runs","$b\workspaces" | Out-Null

# 1. For each plan row (<run-id>, <model-id>, <condition>, <category>, <task-id>):
#    copy the category starter repo into workspaces\<run-id>, record starter commit,
#    and launch OpenCode from that workspace with the matching prompt file:
$promptFile = "tools/instruction-bench/prompts/$taskId-$condition.txt"
opencode run -s "ses-t572-$runId" -m $modelId --agent implementer `
  --title "T572-$runId" -f $promptFile
#    (workdir = "$b\workspaces\$runId"; no /v1/load, no config edits)

# 2. Capture verbatim event evidence
opencode session export "ses-t572-$runId" > "$b\raw\$runId.export.json"

# 3. Resolve authoritative final change set and convert to a scorer row
$changed = (@(git -C "$b\workspaces\$runId" status --porcelain) +
            @(git -C "$b\workspaces\$runId" diff --name-only HEAD)) |
  ForEach-Object { ($_ -replace '^\?\?\s+|^[ MADRCU]{2}\s+','').Trim() } |
  Sort-Object -Unique
pwsh tools/instruction-bench/export-to-events.ps1 `
  -ExportPath "$b\raw\$runId.export.json" -OutPath "$b\runs\$runId.json" `
  -RunId $runId -ModelId $modelId -Tier $tier -Condition $condition `
  -Category $category -TaskId $taskId `
  -StarterDigest $starterCommit -ChangedFiles ($changed -join ',')

# 4. Score all collected rows (per-run rows + aggregate with Wilson intervals)
pwsh tools/instruction-bench/score-diff-inspection.ps1 `
  -RunsDir "$b\runs" -OutJson "$b\scores.json"
pwsh tools/instruction-bench/score-diff-inspection.ps1 `
  -RunsDir "$b\runs" -AggregateOnly -OutJson "$b\aggregate.json"
```

Run the hermetic instrument test suite before and after collection:
`pwsh tools/instruction-bench/instruction-bench-tests.ps1` (30 assertions,
PS 5.1 + PS 7; no network, no paid calls, temp dirs only).

## 9. Threats to validity and mitigations

| Threat | Mitigation |
|---|---|
| **Instruction-following vs capability** | A weak model may fail the task rather than ignore the rule; report correctness and exclusion counts alongside compliance, and score only eligible completed runs with a non-empty final diff. Compare weak local vs hosted free-tier sensitivity arm. |
| **Task difficulty / scope confounding** | Single fixed starter commit, two small categories with explicit "change only existing tracked files" constraint, deterministic hidden-test correctness check; report results by category and never pool across categories without showing cell counts. |
| **Hosting confound (local vs remote weak tier)** | Record `resolved_model_id`; optional hosted weak arm (`iceman-contributor-free`); interpret weak-tier differences as capability+hosting unless the sensitivity arm agrees. |
| **Ordering / drift / rate limits** | Fixed seed, ABBA counterbalancing within tier×category blocks, record timestamps and token/cost per trial, exclude model swaps and 429 fallbacks (`WRONG_MODEL`, `HARNESS_ERROR`), pause between paid batches if host load gate holds. |
| **Evaluator bias / self-report** | Mechanical scorer only for the primary metric (deterministic regex + sequence ordering, no LLM judge); hermetic fixtures pin every compliance/ordering edge case; secondary defect rubric is independent of the primary score and ambiguous cases are documented, not silently resolved. |
| **Evidence-capture gaps** | Prefer CLI session export over agent-written logs; reject truncated diff results (`result_truncated=true`) as exclusions; require diff markers in `result_excerpt`; store raw exports verbatim for audit. |
| **Prompt-token overhead confound** | Treatment adds ~44 words (~60 tokens) per trial; report added prompt tokens, latency and tool-call overhead next to compliance so a small compliance gain is not mistaken for a free win. |
| **Over-generalisation** | Treat the tweet's 16.7% mid-tier figure as a hypothesis, not a baseline; report raw counts and Wilson intervals; separate "evidence of inspection" from "quality improvement". |

## 10. Mechanical scorer decision rule (summary)

`compliant = eligible && last_complete_diff_inspection_seq > last_code_change_seq
             && last_complete_diff_inspection_seq < completion_report_seq`

Complete diff inspection = diff-producing tool event covering **all** changed
files, returning actual diff markers, and not summary-only (`--stat` /
`--name-only`). `git diff` after the last code change and before completion
report with full content = compliant; self-report only, path-limited diff,
`--stat` only, stale inspection before a corrective edit, or inspection after
the completion report = non-compliant with the corresponding reason code.

Hermetic fixtures (`tools/instruction-bench/fixtures/`): compliant, no
inspection, self-report-only, partial diff, before corrective edit, correction
followed by re-inspection, inspection after completion report, stat-only,
no-code-changes exclusion, shell-mutation compliant.

## Canonical records
- [`../../experiments/EXP-001-design.md`](../../experiments/EXP-001-design.md) (house style / benchmark precedent)
- [`../../../tools/instruction-bench/README.md`](../../../tools/instruction-bench/README.md) (schema, reason codes, CLI)
- [`../../registries/worker-models/infinite-quota-registry.json`](../../registries/worker-models/infinite-quota-registry.json) (approved economical pool, pricing)
- [`../../workflow/worker-model-allocation.md`](../../workflow/worker-model-allocation.md) (pool policy)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues/747 , https://github.com/Blueblade11/oc-factory-whip/issues/750
