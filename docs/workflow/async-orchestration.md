# Asynchronous orchestration: dispatch and session availability (T116 / issue #234)

Canonical protocol for non-blocking delegation. Oscar dispatches a worker, records
the durable handle, finishes his turn, and stays available; completion arrives
asynchronously. Reuses existing infrastructure only — no new engine verb, agent,
manager session, monitoring service, or schema change.

## Scope & authority

- Applies to the orchestrator (`agents/orchestrator.md`; in the module layout
  `modules/factory-agents/agents/orchestrator.md`) coordinating the harness board.
- Companion to the orchestrator section `## Asynchronous delegation and session
  availability` and the harness README subsection `### Asynchronous dispatch and
  session availability (T116, issue #234)`.
- Does not alter verification gating, attempt limits, file claims, worktree
  isolation, or any PR/merge gate.

## Verified runtime behaviour

Facts verified against OpenCode v2.5.1 source and official docs (authoritative):

- OpenCode `subagent` tool **always** runs children in the background: the call
  returns immediately with a `sessionID`; there is no foreground/background
  parameter in v2.5.1.
- Each time a child goes idle, a synthetic
  `<background-result kind="subagent" sessionID="..." state="..." description="...">`
  message is injected into the PARENT session and wakes it (v2.3.0+). Multiple
  reports can arrive (one per later work round); `state="running"` means more
  background work is pending. The tool explicitly tells the parent: DO NOT
  sleep, poll, or proactively check progress.
- A parent may end its turn while children run; completion wakes it. Closing a
  child session is supported via `subagent` with the same `sessionID` (same
  parent session only, verified by `existing.parentID === context.sessionID`);
  the worktree plugin recreates the worktree on the SAME branch for a
  continuation by the same parent. A clean child's worktree/branch is
  auto-removed on finish, so the worker must commit before ending.
- `experimental.subagent_depth` is 2 in the live config; preserve depth 2. There
  is no hard child-count cap in OpenCode; the Factory's own budget/maxParallel
  rules govern concurrency.
- Compaction does NOT automatically preserve a running child's sessionID in
  parent context — record it durably.
- Factory caveat: `docs/workflow/agent-session-gc.md` deletes FINISHED child
  sessions >= 24 h idle, so a durable task/session record must be written before
  that window closes.

## Dispatch-and-return steps

1. Select ready tasks (`harness.ps1 next`) within `maxParallel` and file-claim
   constraints.
2. Dispatch one subagent per task with a self-contained brief; pass the
   dispatch-time model from `tools/worker-model-select.ps1`.
3. Capture the returned `sessionID` (and worktree branch when reported).
4. Record the handle durably (see Tracking contract).
5. Finish the current turn. Do not wait for results. Stay available for new
   instructions; new instructions are handled without resuming, re-dispatching
   or interrupting existing workers unless explicitly intended.
6. On the next activation (notification, new user instruction, or fresh
   session), inspect outstanding work, match the completion signal to its board
   task, collect the final report, then run `impl-done` → independent
   `verifier` → `verify` stages → `complete` → PR/merge gates.

## Tracking contract

Record at dispatch, with no engine schema change:

- child `sessionID`
- board task id
- worktree branch (when available)

Via task notes or `harness.ps1 event -Type note -Id <task> -Detail "..."`.
This is the durable resume/recovery handle: it survives compaction and protects
against the 24 h finished-child GC. Board identity stays branch + commit
(I85E); the sessionID is the resume handle only.

## Completion & result recovery

- **Automatic signal (v2.5.1):** `<background-result kind="subagent" ...>`
  wakes the parent on idle; `state="running"` means more work pending. Do not
  poll session APIs.
- **On next activation:** run `harness.ps1 checkpoint`, `list`, `report`,
  `reap`; match the result/sessionID to its board task; collect the worker's
  final report; then continue the existing workflow:
  `impl-done -Files/-Tests -Ref <branch>` → independent `verifier` → `verify`
  stages → `complete` → PR/merge gates.
- **Repair-resume:** for blocker/major verifier findings, resume the recorded
  child session with the defect list; fall back to a fresh dispatch carrying the
  same brief plus the defect list when resumption is unavailable (different
  parent session, child unusable/compacted). Resumed repairs consume the SAME
  attempt budget; the worktree branch is kept until repair completes. See
  harness README `### Repair-resume and severity routing (T064, issue #148)`.

## Failure & interruption handling

- Failed, interrupted or abandoned workers keep their task state. Use existing
  `fail`/`reopen`/attempt-limit, `reap`, and the repair-resume path.
- `reap` reconciles stale claims; paused tasks are protected.
- The 24 h finished-child GC deletes idle finished child sessions; write the
  durable record before that window closes.
- Compaction does not preserve a running child's sessionID; the durable record
  is the recovery source.
- Never bypass a gate or downgrade acceptance criteria.

## Safeguards preserved

- Sole orchestrator; no additional manager agents, persistent management
  sessions, or hierarchy.
- Depth 2 (`experimental.subagent_depth`); agent budget; `maxParallel`.
- Worktree isolation; file-ownership claims; independent verification.
- GitHub issue tracking; task lifecycle; PR review and human authorisation
  gates.

## Version caveat

The automatic `<background-result>` notification is verified for OpenCode v2.5.1
(installed). For older or unknown OpenCode versions, do not assume
notifications: fall back to board/journal inspection (`checkpoint`/`list`/
`reap`) plus the recorded sessionID. Re-verify when upgrading OpenCode.

## Limitations

- No new monitoring service, manager agent, or management session is introduced.
- No automatic job queue in the harness; dispatch remains orchestrator-driven.
- No engine schema change, harness verb, or journal event type is added.
- Direct OpenCode subagent calls cannot be intercepted (protocol/prompt-level
  enforcement only), per `docs/workflow/agent-orchestration-policy.md`.
