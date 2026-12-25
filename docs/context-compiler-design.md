# Deterministic Task Context Compiler — design (T511, issue #667 / epic #658)

## Objective

Reduce paid (cache-miss) input tokens without losing acceptance criteria or
traceability. Measurement context: `docs/reports/2026-12-25-token-baseline.md`
(~93.6% cache hit overall, paid-token concentration in cache breaks, p90 prompt
196,505) and `docs/reports/2026-12-25-token-benchmark-methodology.md`
(>=15% paid input reduction, <=+10% wall-clock, zero acceptance-criteria loss).
Compaction fidelity evidence (`docs/reports/20261217-keep-tail-compaction-fidelity.md`)
shows older content is either summarized or silently lost; therefore every
reduction here is **additive/indexed with source hashes**, never destructive.

## Inputs, outputs, and traceability

`tools/context-compiler.ps1 -Id <taskId> -Project <root> [-NoIssue | -IssueBodyPath <file>]`

Reads canonical inputs in stable sorted key order and writes:
- `<Project>/.harness/evidence/context/<taskId>/CONTEXT.md` — six-block
  structured context matching `modules/factory-core/engine/templates/context.md`
  (`domain`, `decisions`, `canonical_refs`, `code_context`, `specifics`, `deferred`),
- `<Project>/.harness/evidence/context/context-index.json` — invalidation index.

Inputs (each hashed with SHA-256 over exact UTF-8 bytes):
1. `<Project>/.harness/tasks.json` — the task entry: title, status, deps, notes,
   accept, files, verification stage declarations/results, linked issue number.
2. Linked GitHub issue body via `gh issue view --json body --jq .body` when
   available; offline fallback skips the body and records a warning in
   `<deferred>` and on stdout (never calls the network with `-NoIssue`).
   When fetched, the body is stored as a content-addressed artifact under
   `<Project>/.harness/evidence/issue-bodies/<sha256>.md` and provenance
   references that repo/project-relative path (no pseudo-URI).
3. `.harness/CONTEXT.md` and `.harness/evidence/<taskId>/CONTEXT.md` — the
   six-block convention from `docs/workflow/structured-context.md` (opt-in).
4. `.harness/DECISIONS.md` and `docs/DECISIONS.md` — **pointer-only** references
   (`D-NN -> <relative path>:<line> sha256=<hash>`). Decision bodies are never
   copied; the two logs stay separate (duplicate D-ids across them are allowed).
5. Template `modules/factory-core/engine/templates/context.md` (defines block
   order) and `tools/context-never-compress.json` (protected categories).

Every emitted section begins with
`<!-- source: <relative-path> sha256=<hex>; ... -->`, and a `## Source provenance`
table lists all inputs with relative paths (no absolute drive paths) and full
SHA-256 digests. `CONTEXT.md` contains **no timestamps**, so identical inputs
always produce byte-identical output on PowerShell 7 (`pwsh`).

## Invalidation keying

`context-index.json` maps `taskId -> { taskId, inputHashes, outputHash, builtAt }`.
- Rebuild when `taskId` is missing, any input key/hash differs, the rendered
  output file is missing or its hash differs from `outputHash`, or `-Force` is set.
- Otherwise status is `up-to-date` and neither `CONTEXT.md` nor `builtAt` changes.
- `builtAt` lives only in the index metadata (never in hashed content), so cache
  comparisons are unaffected by clock drift.

## Never-compress contract

`tools/context-never-compress.json` is the shared protected-category registry
used by both the compiler and `tools/tool-output-artifact.ps1`:
`issue-board-mapping`, `acceptance-criteria`, `verify-stage-declarations`,
`hard-rules`, `decision-entries`, `git-identity`, `exact-paths-commands-errors`.
Matching lines pass through **verbatim** — never truncated, paraphrased or
deduplicated. Tool-output summaries append any protected lines outside the
head/tail window in a dedicated protected-lines block (an explicit boundedness
exception required for correctness).

## Cache-prefix discipline

The compiler output is designed to sit **after** a stable system/developer
prefix:
- Inject compiled `CONTEXT.md` after the stable prefix; never alter the prefix
  itself (changing it invalidates the shared cache for every turn).
- No mid-session model or variant switches; keep one resident model per session.
- Only rebuild context when an input hash changes; `up-to-date` runs write
  nothing, preserving the prefix byte-for-byte.
- Prefer pointers (decisions, archives, tool-output artifacts) over inlining
  historical text.

## Downstream: T512 local-preprocessing gate

The deterministic compiler is the **fallback input** for T512's local
preprocessing gate: when the local gate is unavailable, disabled or fails
closed, dispatch can consume `context-compiler.ps1` output instead of reduction
depends on a live model call. Both paths share the same never-compress registry
and provenance format, so the benchmark arms in the T513 methodology remain
comparable.

## Related components

| Component | Role |
| --- | --- |
| `orchestration/harness/harness.ps1` (`report`) | Bounded default views: active + last N completed, last K milestones, `harness.ps1 list/next/report` pointer; T313 engine byte caps + verbatim archive rotation remain underneath. |
| `tools/context-budget-lint.ps1`, `tools/context-budget-compact.ps1` | T312 byte thresholds (AGENTS.md <= 8KB, DECISIONS <= 64KB, PROJECT_STATE <= 12KB, docs/*.md <= 40KB) and lossless decision compaction; shims to the canonical module sources. |
| `tools/decisions-index-archive.ps1` | Title index of all D-entries, recent N + all owner-binding entries in full, older entries appended verbatim to `.harness/archive/DECISIONS-<year>.md`; docs/DECISIONS.md stays separate. |
| `tools/tool-output-artifact.ps1` | Stores full command output externally under `.harness/evidence/tool-output/<sha256>.txt` above 20KB and emits a bounded summary + path for brief injection; does not change live OpenCode runtime caps. |
| `tools/context-never-compress.json` | Shared protected-category patterns. |

## Invariants / non-goals

- No live global config edits, no Basalt/llama-swap interaction, no model pins,
  no `.github/**` changes, no network in hermetic tests.
- Nothing is deleted: archive steps move older text verbatim and are idempotent.
- Not a hook into OpenCode runtime: all tools are invoked explicitly by briefs
  or (later) merge-readiness; no CI wiring is introduced by T511.
