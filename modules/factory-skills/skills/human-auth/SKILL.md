---
name: human-auth
description: Reusable human authorization gate for sensitive operations. Use when an operation requires explicit human approval before execution (merge, deploy, destructive action, secret access). Provides a ledger-backed, single-use, target-bound, fail-closed authorization flow with read-back verification and redaction. Triggered by requests like "needs human approval", "authorize this operation", "merge this PR with approval".
---

# human-auth

Reusable authorization skill (not an agent). Enforces explicit, single-use, target-bound human approval for sensitive operations using the deterministic ledger helper `human-auth.ps1`.

## Objectives

- Require explicit human approval before any sensitive operation.
- Bind authorization to one exact operation/target/scope (no blanket escalation).
- Fail closed on silence/ambiguity/missing approval.
- Verify outcome by read-back; discard authorization after completion.

## When to use

- Merging a specific PR, deploying, destructive file/system changes, secret access, or any action requiring a human gate.
- Whenever a policy says "ask" and the answer must be recorded + auditable.

## Workflow

1. **Detect** operation requiring authorization.
2. **Identify** exact permission boundary (operation/target/scope/consequences).
3. **Present** request via `new` (prints presentation card + scope hash). Lead with a plain-language preamble (what will happen, why approval is required, what changes, risk/exact scope, what happens on rejection), then show the verbatim ledger card as an appendix - do not replace or paraphrase the card; lint the composed text with `lint-preamble` (see `references/workflow.md`).
4. **Require explicit approval**: native `ask` gate + `decide -Decision approved|rejected -By <human> -Response "..."`. Silence/ambiguity = rejected (fail-closed).
5. **Execute** only the specifically authorized operation.
6. **Verify** outcome via `verify-result` (read-back expectations).
7. **Record** scope/result/evidence (redacted) via `complete`.
8. **Discard** authorization after completion (auto on complete).

Helper verbs: `new`, `decide`, `check`, `consume`, `verify-result`, `complete`, `discard`, `expire`, `redact`, `status`, `lint-preamble`. Exit codes: 0 ok / 1 refused or lint findings / 2 usage/internal.

State dir defaults to `~/.config/opencode/state/human-auth/` (override `-StateDir`); tests use temp dirs. Ledger JSON + append-only JSONL audit; atomic writes; journal-before-write; single-writer lock; fail-closed on corrupt state; `-Now` for time injection.

## Constraints

- Operation-specific only; no blanket/persistent escalation; no reuse.
- Never bypass repo policies/branch protection/required checks.
- Never store credentials/tokens/secrets; all recorded fields redacted.
- Materially different retries/operations need fresh authorization.
- Failed authorization leaves operation unexecuted; failed operation discards authorization and requires fresh one.

## Completion criteria

- Authorization consumed exactly once for the approved target.
- Outcome verified by read-back and recorded (redacted).
- Authorization discarded; audit trail intact.

## References

- `references/workflow.md`
- `references/security.md`
- `references/github-merge-example.md`

> Adapted from harness skill conventions (orchestration/harness/SKILLS.md).