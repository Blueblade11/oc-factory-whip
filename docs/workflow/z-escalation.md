# Z-workstream: evidence-based escalation policy

Issue #145 (tracking), umbrella #9. Companion to Z004 (delegation agents + default-disabled gate); see
`docs/workflow/z-delegation.md` (PR #144) when available — referenced by name, not hard-linked.

## Principles

- **Evidence-based only.** Escalation is triggered by externally observable
  evidence, never by a worker's self-assessed competence or confidence.
- **Worker never self-assesses competence.** Workers execute the brief and report
  outcomes; they do not decide whether to escalate.
- **Vice evaluates evidence** and recommends; **Oscar decides** and dispatches
  Qwen4 takers. Vice has no dispatch authority.
- **Externally observable triggers only** (list):
  1. verifier failure (a declared verification stage recorded `fail`);
  2. repeated failed attempts (task returns to `Failed` more than once);
  3. unmet acceptance criteria (verifier stage 1/6 or review finds criteria not
     satisfied);
  4. file-claim violation (overlapping claims refused by the engine, or
     out-of-scope writes);
  5. attempt-limit reached (`reopen` refused because `attempts >= maxAttempts`).
- **Max ONE escalation per task** (anti-loop). A second failure after escalation
  is terminal: Blocked + owner-decision question prompt.
- **Preserve completed work.** Escalation never discards prior verified work;
  the Qwen4 taker continues from the recorded state/checkpoint.
- **Verify-before-modify.** The Qwen4 taker verifies what exists (stages 1-6
  evidence, checkpoint manifest, diff) before changing anything.
- **Delegation gated.** Vice/Qwen3.5 worker engagement requires the Z004 gate
  (`tools/z-delegation-gate.ps1`) enabled; otherwise escalation runs Qwen4-only.

## Trigger table

| Trigger | Observable signal | Detected by | Action |
|---|---|---|---|
| Verifier failure | `verify -Stage N -Result fail` recorded | Verifier/Oscar | Vice evidence summary; Oscar decides |
| Repeated failed attempts | task `Failed` more than once (`attempts > 1`) | Oscar | Vice evidence summary; Oscar decides |
| Unmet acceptance criteria | stage 1 or 6 fail citing criteria | Verifier | Vice evidence summary; Oscar decides |
| File-claim violation | engine refuses overlapping claim, or out-of-scope write | Engine/Oscar | Block + Vice review; no auto retry |
| Attempt-limit | `reopen` refused (`attempts >= maxAttempts`) | Engine | `Blocked` + escalation + owner question if needed |

## Mapping to harness mechanics

- Verification stages 1-6 and `verify` verb: failures are the primary trigger
  signal; re-verification after correction must pass all declared stages.
- `attempts`/`maxAttempts`, `fail`, `reopen`: bounded retry; at limit the engine
  transitions to `Blocked` and emits escalation.
- `block`/`unblock`: terminal holding state during escalation. The worker-death
  gate (`Assert-WorkerDead`, same pid+start-time identity logic as `reap`) applies
  to `block` and `fail` (refuses while the recorded worker is still alive; the
  engine never terminates processes); `unblock` has no worker-death gate. `unblock`
  is refused when `attempts >= maxAttempts` (bounded recovery / escalation).
- File claims (`files`, `claim`, `merge-admission`): conflicts are hard rejects;
  escalation must reconcile scope before retry.
- Journal events (`event -Type ...`): every escalation step is journalled
  (trigger, Vice summary, Oscar decision, Qwen4 taker handoff, re-verify).
- Owner-decision question prompts (`question` tool): genuine owner decisions
  (e.g. accept degraded outcome, change scope) raised by Oscar; subagents return
  `DECISION-REQUIRED` blocks.
- Z004 gate: delegation refused unless enabled; escalation falls back to
  Qwen4-only when disabled.
- Checkpoints (`impl-done -Ref`, `restore`): preserve completed work across
  escalation; Qwen4 taker verifies against manifest before modifying.

## Anti-loop guarantees

- Max 1 escalation per task; recorded in task notes/journal (convention, e.g.
  `event`/note marking `escalated=true` — not an engine field).
- Bounded attempts (`maxAttempts`); no unbounded retry.
- Explicit terminal states: `Blocked`, or an owner-decision question prompt.
- No automatic retry loops: Oscar must explicitly `reopen` or `unblock`.
- Escalation is journalled; re-escalation of the same task is refused.

## Examples

Walkthrough A — verifier fail:
1. Verifier records `verify -Stage 3 -Result fail` (tests failing).
2. Oscar invokes Vice to produce an evidence summary (failing tests, diff, scope).
3. Oscar decides to escalate; records decision in journal + DECISIONS.
4. Qwen4 taker is dispatched with the brief + evidence; verifies existing state
   (stages 1-6 evidence, checkpoint manifest, diff) before modifying.
5. Taker corrects; verifier re-runs all declared stages; on pass, `complete`.

Walkthrough B — attempt-limit:
1. Task fails repeatedly until `attempts >= maxAttempts`; `reopen` is refused and
   the engine transitions the task to `Blocked` (escalation recorded).
2. Oscar raises an owner-decision question prompt (re-strategise vs accept).
3. On owner answer, Oscar re-scopes into a new task (or otherwise records the
   owner decision and proceeds on a fresh task). Plain `unblock` is refused at the
   attempt limit (`attempts >= maxAttempts`); recovery is by splitting/re-scoping,
   not by unblocking the exhausted task.

## Limitations

- Policy, not automatic orchestration: Oscar executes each step; no hidden
  automation triggers escalation.
- Vice only when the Z004 gate is enabled; otherwise Qwen4-only escalation.
- Does not change engine schema or add new commands.