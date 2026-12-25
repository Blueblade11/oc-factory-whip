# Local preprocessing gate (T512, issue #668)

Default: **OFF**. See `docs/local-preprocessing-interface.md` and `docs/reports/2026-12-25-local-preprocessing-gate-report.md`.

## When to use (only if explicitly enabled)

```powershell
# Deterministic fallback (default, no local model) - safe everywhere
pwsh tools/local-preprocess.ps1 -Operation extract-constraints -InFile .\issue.md -Id T512 -Project . -Json

# Opt-in local model (status probe must report loaded=true; bounded timeout; budgeted)
pwsh tools/local-preprocess.ps1 -Operation summarize -InFile .harness/evidence/tool-output/<hash>.txt `
  -Id T512 -Project . -Enabled -MinPromptBytes 20000 -MaxCallsPerTask 3 -MaxTokens 1024 -TimeoutSec 15 `
  -StatusUrl http://127.0.0.1:8080/v1/status -ChatUrl http://127.0.0.1:8080/v1/chat/completions -Json
```

## Rules

- Never triggers model load/unload; status probe is read-only GET.
- Fails closed: unavailable/timeout/non-JSON/invalid-schema model output => deterministic fallback to T511 compiler/bounded summary (invalid invoked output never surfaces as fixed-schema result).
- Originals never replaced; appended block carries source path + SHA-256; never-compress lines preserved verbatim.
- Do not call a live Basalt endpoint in CI; use `-StatusJsonPath` / `-ChatResponsePath` fixtures for tests.
- Revisit default only after a real T513 A/B run meets thresholds (>=15% paid input down, <=+10% wall time, zero acceptance-criteria loss).
