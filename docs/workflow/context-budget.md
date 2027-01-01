# Context budget

Every byte in an agent's context is paid for on every turn. This gate keeps the
always-loaded instruction and record files bounded, and moves the overflow of
the decision log into an archive instead of deleting it.

## Thresholds (bytes)

| Target | Budget |
| --- | --- |
| global instruction file (`<user home>/.config/opencode/AGENTS.md`), only if present | 8000 |
| `.harness/DECISIONS.md` | 65536 |
| `.harness/PROJECT_STATE.md` | 12288 |
| `docs/**/*.md` (each file) | 40960 |

Overrides: `-GlobalAgentsMaxBytes`, `-DecisionsMaxBytes`, `-ProjectStateMaxBytes`,
`-DocMaxBytes`.

## Excluded

Rendered artifacts and VCS metadata are not context input and are never
counted: `.git/`, `.harness/evidence/**`, `.harness/journal.jsonl`,
`.harness/tasks.json`, `.harness/TASKS.md`, `.harness/DELIVERABLES.md`.

## Lint

```powershell
pwsh tools/context-budget-lint.ps1 -Root .
pwsh tools/context-budget-lint.ps1 -Root . -Json
# T1020/#992: per-file bytes + chars/4 token delta for changed *.md vs base
pwsh tools/context-budget-lint.ps1 -Root . -SkipGlobalAgents -ChangedOnly -BaseRef origin/main
```

Read-only and deterministic. One line per target with the PASS/FAIL ratio, and
on FAIL the remediation (`context-budget-compact.ps1 -Apply` for the decision
log, the file to edit otherwise). Exit codes: `0` PASS (warnings allowed),
`1` violation, `2` usage/IO error. Missing targets are skipped, never failed.

`-ChangedOnly -BaseRef <sha>` reports per changed `*.md` file: bytes, chars/4
token estimate, and delta vs the merge-base with base. In this mode
always-loaded budget breaches FAIL; on-demand doc budget breaches WARN (exit 0)
so the signal is visible without blocking unrelated doc work. Wired in CI
preflight (keyed on changed `*.md`) and `.githooks/pre-push` (warn-only; install
`git config core.hooksPath .githooks`).

It also checks decision ids: an id whose entry appears in BOTH
`.harness/DECISIONS.md` and `docs/DECISIONS.md` is a warning, and the same id
appearing twice in the SAME file is a failure (a true duplicate entry). Only
entry start lines count, so prose cross-references ("supersedes D-010") are not
duplicates.

## Compact (lossless)

```powershell
pwsh tools/context-budget-compact.ps1 -Root .            # dry-run, writes nothing
pwsh tools/context-budget-compact.ps1 -Root . -Apply     # write
pwsh tools/context-budget-compact.ps1 -Root . -Apply -KeepRecent 20
```

The live `.harness/DECISIONS.md` keeps a header naming the archive, a compact
index of ALL entries (id, one-line title, location), and the most recent
`-KeepRecent` entries (default 15) in full. Older entry text is moved VERBATIM,
in original order, to `.harness/archive/DECISIONS-<year>.md` (appended when the
file exists; `DECISIONS-undated.md` for entries without a date).

The archive is the canonical older text: entries are moved, never deleted.
Before writing, the tool verifies that the moved + kept text reconstructs the
original entries exactly (size accounting + SHA-256) and re-parses the rendered
outputs entry by entry; if any check fails it refuses to apply and writes
nothing. Re-running on an already compacted file is a no-op. Exit codes are the
same as the linter.

`docs/DECISIONS.md` is intentionally not compacted: it is the owner-facing
pointer log, and whether it becomes a pointer to the canonical `.harness` log
is an owner decision.

## Merge readiness

`merge-readiness.ps1` runs the linter against the repo as a gate: clean is
non-blocking, and readiness only FAILs when the linter FAILs. The machine-level
global instruction file is skipped there (a PR is gated on repo content), and
`-SkipContextBudget` tolerates an unavailable repo path.

## Shift-left intent

Today the gate runs on demand and at merge readiness. The next step is to run
the same lint at report/write time (when a decision, state or doc file is
written), so an over-budget file is caught before it reaches a merge, and to
extend compaction to the other rendered artifacts through their generators.
