# Credential-safe diagnostics

- Never emit credential values (API keys, passwords, tokens, cookies, private keys, connection strings) in responses, terminal output, logs, issues, commits, or evidence.
- No unrestricted dumps of credential-bearing files/configs, raw env dumps, or raw process command lines with inline secrets.
- Use `tools/secret-redaction.ps1` (`Redact-SecretText`, `Redact-SecretObject`, `Redact-ProcessCommandLine`, `Redact-EnvironmentDump`) and policy `docs/workflow/credential-safe-diagnostics.md`.
- Verify credentials via authenticated request success/failure; never print them. Redaction failure = verification failure.
