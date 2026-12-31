# Docs style guidance (T302, issue #346)

Applies to `docs/**/*.md` and top-level status/briefing Markdown. Goal: reduce
token waste from stale, redundant historical narration while keeping canonical
audit records intact.

## Canonical vs narrative

- **Canonical records — never condense or delete:** `.harness/evidence/**`,
  `.harness/DECISIONS.md`, `.harness/journal.jsonl`, required G8 audit records,
  decision logs (`docs/DECISIONS.md`, `docs/investigation/**/DECISIONS.md`),
  [`orchestration/harness/HARNESS_AUDIT_REPORT.md`](../orchestration/harness/HARNESS_AUDIT_REPORT.md)
  and the archival reference records
  [`docs/investigation/861-capability-matrix.md`](investigation/861-capability-matrix.md)
  (epic #861 deliverable) and
  [`docs/workflow/worker-model-allocation.md`](workflow/worker-model-allocation.md)
  (authoritative owner-directive policy, T1130/#1133).
  These are the authoritative evidence trail; link to them, do not rewrite them.
- **Narrative docs — condense:** dated status snapshots, one-off audit reports,
  frozen designs, benchmark logs and superseded deployment narrations. Replace
  long chronological prose, tables of obsolete config values and repeated
  command transcripts with a short outcome summary plus canonical links.
- **Do not delete audit history:** preserved full text stays in git history
  (`git log --follow -p -- <path>`); reference it from condensed docs.

## Condensation recipe

1. Keep the title, status/freeze notice (if any) and decisive outcomes.
2. Add a `## Canonical records` section linking to the governing decisions,
   evidence, issues/PRs and git-history command.
3. Mark superseded settings or model names explicitly as historical; do not
   present them as live defaults.
4. Keep live runbooks executable: preserve required commands and safety
   guarantees; cut only duplicated explanations and obsolete alternatives.

## Linter thresholds

Run `pwsh tools/docs-linter.ps1 -Root .` (read-only). Per in-scope Markdown
file, defaults are:

| Check | Threshold |
|---|---|
| File size | 24,576 bytes |
| Line count | 300 lines |
| Retired-stack identifier mentions | 3 per file |
| Dated snapshot / frozen / queue-status markers | 1 per file |
| Canonical link when historical markers exist | required |

Additional paths may be excluded for concurrent work with
`-ExcludePath docs/path.md`; canonical records are always excluded. Exit 0 =
pass, 1 = violation, 2 = usage/IO error. Tests: `pwsh tools/docs-linter-tests.ps1`
(hermetic, PowerShell 7).

Merge-readiness runs the linter as a mechanical gate
(`tools/merge-readiness.ps1`; `-DocsRoot`, `-SkipDocsLint`). A clean docs tree
is non-blocking; a linter FAIL fails readiness.
