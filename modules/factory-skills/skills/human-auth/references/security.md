# human-auth security

- Operation-specific: each authorization binds to one operation/target/scope hash.
- No blanket or persistent escalation; no reuse (single consume; post-complete refused).
- Silence/ambiguity/missing responses are recorded as Rejected (fail-closed).
- Never bypass repo policies, branch protection, or required checks.
- Never expose credentials/tokens/secrets: redact every recorded field; raw secrets absent from ledger and audit.
- Materially different retries or operations require fresh authorization.
- Failed authorization leaves the operation unexecuted.
- Failed operation discards authorization and requires a fresh one.
- Corrupt ledger is a hard stop (exit 2); never silently repaired.
- Atomic writes + journal-before-write + single-writer lock.
- State dir isolation: `-StateDir` override keeps tests hermetic; default never touched by tests.