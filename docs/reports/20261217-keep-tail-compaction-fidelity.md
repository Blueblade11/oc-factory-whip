# T066 / issue #150 - Empirical keep-tail compaction fidelity test

> **Condensed 2026-12-22 (T302, issue #346).** Historical test report; the full
> protocol, marker tables and command log remain in git history
> (`git log --follow -p -- docs/reports/20261217-keep-tail-compaction-fidelity.md`).
> No canonical records were modified.

## Outcome summary

- **Date/status (2026-12-17):** COMPLETE on scratch sessions; closed the T024
  (issue #76) caveat for the tested path — verbatim keep-tail retention of
  pre-compaction content was empirically proven, with residual gaps noted in
  section 6 of the original report.
- **Method:** marker-based fidelity test (distinctive markers injected at several
  conversation depths, manual compaction triggered, post-compaction active
  context inspected for verbatim survival vs summary-only vs lost).
- **Decisive result:** retained recent tail (including the latest user message
  and assistant answer) survived verbatim in `metadata.recent`; older markers
  appeared only in the structured summary or were absent. Scratch sessions were
  deleted and deletion verified (404). No config, engine or production session
  was modified.

## Canonical records

- Issue/PR: https://github.com/Blueblade11/oc-factory-whip/issues/150 (T066),
  #76 (T024), and related compaction guidance in
  [`../workflow/context-budget.md`](../workflow/context-budget.md)
- Decisions: `.harness/DECISIONS.md`, [`../DECISIONS.md`](../DECISIONS.md)
- Full protocol/evidence: git history via `git log --follow`
