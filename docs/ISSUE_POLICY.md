# Issue & Backlog Policy

GitHub (`Blueblade11/oc-factory-whip`, public) is the canonical backlog for
harness development. This policy tells Oscar (the orchestrator) how to classify,
create, update and close issues — and why GitHub is never a hard dependency for
running the harness locally.

## Harness/factory task scope (canonical source only)

Harness and factory tasks (`Tnnn` on the harness board) and the
`Blueblade11/oc-factory-whip` tracker belong to the canonical harness source
repository. A session whose active project is **not** that repository - in
particular a project carrying a project-local `.factory/` layer or a copied
`.harness/` engine - must **never** create, claim, start, verify, complete or
comment on harness/factory tasks, and must never file or comment on
`Blueblade11/oc-factory-whip` issues or PRs. A project-local board holds only
that project's own tasks, scoped to that project's own issue tracker.

The engine enforces this deterministically (T361, issue #442): mutation verbs
refuse canonical `Tnnn` ids and canonical-repo issue targets when the project is
a project-local harness copy. The canonical source is detected by marker (git
remote slug, `.harness/canonical-source`, or explicit `-CanonicalSource`), never
by a hardcoded machine path.

## Classification

Classify every incoming request automatically (do not ask the human to classify):

| Class | Meaning |
|---|---|
| **Epic** | Large initiative, multiple deliverables |
| **Feature** | New functionality |
| **Bug** | Existing functionality behaving incorrectly |
| **Improvement** | Enhancement to existing functionality |
| **Task** | Specific implementation or maintenance work |

Priority: **P0** critical reliability/security/correctness · **P1** high-value
core · **P2** workflow efficiency/capability · **P3** optional/experimental.

## Triage (on every new request)

1. Understand the intended outcome.
2. One targeted duplicate search per new request:
   `gh issue list --search "<distinctive board-id/title terms>" --limit 20
   --json number,title,state,labels`. Reuse that result for the create/reuse
   decision and every downstream check; never repeat an unchanged search in the
   same request; never dump the whole backlog.
3. Determine classification + priority (classify once at intake).
4. Decide: standalone issue, parent issue, or sub-issue.
5. Identify dependencies and scope implications.
6. Create/update the issue (labels: class + `P<n>`). Fetch full details
   (`gh issue view`) only when the search result is ambiguous or a mapping
   repair/close evidence needs them.
7. Ask the human only when requirements or key design decisions are genuinely
   ambiguous.

## Decomposition

- Small, self-contained changes → standalone issue.
- Large features → parent issue with independently implementable sub-issues.
- Minor steps → checklists inside the parent issue (avoid deep hierarchies).
- Independently delegable work → its own sub-issue.
- Never create duplicate issues; never silently discard a request.

## Execution & tracking

- Only move work into implementation when requirements are clear and
  dependencies are satisfied.
- Coding subagents receive isolated git worktrees/branches (this harness).
- Oscar reviews, tests and integrates completed work; GitHub must reflect the
  real implementation state.
- Link each issue to its harness task id (`Txxx`) and branch when relevant.
- Comment only at meaningful milestones: implementation started; blocked or
  verify-fail as one consolidated update; implementation completed and
  verified; concise close evidence. No comment per minor step.
- Change labels/status only when the classification genuinely changes (no
  redundant edits).
- Close issues with a short evidence note (what was verified, where).

## GitHub is not a hard dependency

Local orchestration (`.harness/` task board, agents, worktrees, engine) works
fully offline. If GitHub is unavailable:
- continue local work; queue issue sync;
- reconcile when connectivity returns (create/update/close to match reality);
- never block a local task on a GitHub call.

## Projects board (deferred)

GitHub Projects v2 needs the `read:project` token scope
(`gh auth refresh -s read:project` — interactive, human action). Until granted,
Issues + labels are the backlog; the Projects board is an optional view layered
on top. Do not treat the missing board as a blocker.

## Current backlog seeds

- **P0** Compaction reliability ("Compaction summary reached the output token
  limit") — tracked by issue #2 (CLOSED 2026-12-14: root cause fixed + independently verified; reopen on new failure signature).
- **P1** GitHub Projects scope grant (human action).
- **P1** Branch naming with task ids — accepted as-is for now (D-003);
  reconsider only if upstream `opencode-worktrees` adds it.
- **P2** Sandbox archival decisions (human approval; see
  `docs/SANDBOX_INVENTORY.md`).