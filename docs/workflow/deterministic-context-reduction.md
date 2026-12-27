# Workflow: deterministic context reduction (T511, issue #667)

Phase 1 of epic #658 provides explicit, hermetic commands for bounding memory
carriers and assembling traceable task context. All commands are read-only
except where `-Apply` is stated; none require network access or modify live
OpenCode configuration.

## 1. Bounded report rendering

```
pwsh orchestration/harness/harness.ps1 report -Project . [-KeepCompleted 20] [-KeepMilestones 20]
```

- `TASKS.md`: all active tasks + last `-KeepCompleted` completed tasks.
- `DELIVERABLES.md`: last `-KeepCompleted` verified deliverables + Outstanding work.
- `PROJECT_STATE.md`: last `-KeepMilestones` completed milestones + omission
  count + pointer to `harness.ps1 list/next/report` and
  `.harness/archive/milestones-<year>.md` / `.harness/archive/PROJECT_STATE-*.md`.
- Every rendered file carries `> Full history: harness.ps1 list/next/report`
  and the T313 engine's byte caps + verbatim archive rotation remain active
  underneath (journal `archive` events are unchanged).

## 2. Context-budget lint

```
pwsh tools/context-budget-lint.ps1 -Root . [-Json] [-SkipGlobalAgents]
```

Byte thresholds (from `.harness/evidence/T312/MEMORY-CONTEXT-AUDIT.md`):
`AGENTS.md <= 8000`, `.harness/DECISIONS.md <= 65536`,
`.harness/PROJECT_STATE.md <= 12288`, `docs/**/*.md <= 40960`.
Exit 1 on violation with a remediation command; missing targets are skipped.
Not wired into CI or merge-readiness by T511 (G7); a later change may call it
from `merge-readiness.ps1` (the linter is already designed for that gate and
`docs/workflow/context-budget.md` documents `-SkipContextBudget`).

## 3. DECISIONS index and archive

```
pwsh tools/decisions-index-archive.ps1 -Root . [-KeepRecent 15]        # dry-run
pwsh tools/decisions-index-archive.ps1 -Root . -Apply -KeepRecent 15   # write
```

- Keeps a title index of all `D-NN` entries plus the most recent N and **all
  owner-binding decisions** in full.
- Owner-binding marker convention (case-insensitive): `owner-approved`,
  `owner approval`, `owner directive`, `owner decision`, `owner-binding`, or
  `binding: owner`.
- Older entries move verbatim to `.harness/archive/DECISIONS-<year>.md`
  (`DECISIONS-undated.md` when undated), with a top pointer in the live file.
- Append-only: existing archive bytes are never rewritten; losslessness is
  verified by SHA-256 before writing; re-running is a no-op.
- `docs/DECISIONS.md` is a separate owner-facing pointer log and is never
  merged with `.harness/DECISIONS.md`.

## 4. Task Context Compiler

```
pwsh tools/context-compiler.ps1 -Id T511 -Project . -NoIssue
pwsh tools/context-compiler.ps1 -Id T511 -Project . -IssueBodyPath .\issue.md -Json
```

Emits `.harness/evidence/context/<id>/CONTEXT.md` and `context-index.json`.
Every section carries relative source paths + SHA-256; invalidation is keyed
by `(taskId + all input hashes)`. Identical inputs produce identical output
with no timestamps. See `docs/context-compiler-design.md` for inputs,
cache-prefix discipline and the T512 fallback relationship.

## 5. External tool-output artifacts

```
some-command | pwsh tools/tool-output-artifact.ps1 -Project . -ThresholdBytes 20480
pwsh tools/tool-output-artifact.ps1 -InFile big.log -Project . -Json
```

Above the threshold (default 20KB, matching the live `tool_output` cap), the
full output is stored at `.harness/evidence/tool-output/<sha256>.txt` and a
bounded head+tail summary with size, hash and relative artifact path is emitted
for injection into a brief. Lines matching `tools/context-never-compress.json`
pass through untouched. This does **not** hook into or alter live OpenCode
runtime caps.

## 6. Hermetic verification

```
pwsh -NoProfile -ExecutionPolicy Bypass -File tools/phase1-context-reduction-tests.ps1
pwsh -NoProfile -ExecutionPolicy Bypass -File orchestration/harness/harness-tests.ps1
```

The aggregator runs the bounded-report, never-compress, compiler,
tool-output-artifact, decisions-index-archive, context-budget-lint and
context-budget-compact fixture suites on PowerShell 7 (`pwsh`) with no network.
