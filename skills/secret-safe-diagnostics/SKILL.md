---
name: secret-safe-diagnostics
description: Credential-safe diagnostics and secret handling. Use when handling credentials, diagnostics, logs, config inspection, process/environment dumps, or evidence. Enforces redaction and verification without disclosure.
---

# secret-safe-diagnostics

Reusable skill (not an agent). Enforces credential-safe diagnostics using `tools/secret-redaction.ps1` and `docs/workflow/credential-safe-diagnostics.md`.

## Objectives

- Prevent secret disclosure in responses, terminal output, transcripts, logs, issues, commits, evidence.
- Prefer structured, redacted inspection over raw dumps.
- Verify credentials via success/failure without printing values.

## When to use

- Inspecting configuration, process command lines, environment dumps.
- Writing logs, reports, evidence bundles.
- Any task touching credentials or diagnostics.

## Workflow

1. Never print raw credential-bearing files or env dumps.
2. Redact text/objects/command lines/env dumps before forwarding or persisting.
3. Verify credentials via authenticated requests (success/failure only).
4. For subagents, pass only redacted/non-secret data.

## Constraints

- No real credential values in tests/fixtures/docs/commits.
- Redaction failure = verification failure.
- Do not auto-broaden remediation on exposure.

## References

- `docs/workflow/credential-safe-diagnostics.md`
- `tools/secret-redaction.ps1`
- `tools/secret-redaction-tests.ps1`