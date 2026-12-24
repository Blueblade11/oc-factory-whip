# Credential-safe diagnostics and secret handling

Policy for preventing credential disclosure across agents, tools, logs, issues, and evidence (T063 / issue #106).

## What counts as a secret

API keys, passwords, tokens, cookies, private keys, connection strings, and equivalent authentication material. Local-only does not make a value safe.

## Prohibited (unrestrained output)

- Complete dumps of credential-bearing files (service config, API-key files).
- Raw environment dumps.
- Raw process command lines containing inline secret args.
- Printing a credential to prove it was loaded/updated.

## Safe alternatives

- Structured inspection returning only approved non-secret fields (use `Redact-SecretObject`).
- Verify credentials via authenticated request success/failure (HTTP 200 vs 401), never print the value.
- Verify key-file presence/length/hash without printing contents.
- Redact before logging/forwarding/persisting (`Redact-SecretText`, `Redact-ProcessCommandLine`, `Redact-EnvironmentDump`).

## Verification without disclosure

Verify via success/failure status. Redaction failure = verification failure.

## Delegation and shared state

Same rules for subagents. Never pass raw credentials to agents that only need config inspection or connectivity checks.

## Incident handling

If a secret is exposed: stop propagation, report without repeating the value, identify affected credential types/surfaces, recommend rotation. Do not auto-broaden remediation.

## Helper and tests

- Helper: `tools/secret-redaction.ps1` (functions + script entry).
- Tests: `tools/secret-redaction-tests.ps1` (synthetic values only).
- Run on PowerShell 7 (`pwsh`); Windows PowerShell 5.1 is no longer supported.