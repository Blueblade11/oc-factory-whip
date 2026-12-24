# DeepSeek UTC Price Gate

Local, fail-closed proxy that keeps every OpenCode DeepSeek request out of
DeepSeek's official peak hours (UTC). Standard-library Python only; no
dependencies; no real credentials stored anywhere in this directory.

**Main documentation:** [`docs/deepseek-price-gate.md`](../../docs/deepseek-price-gate.md)
(architecture, schedule table, fail-closed semantics, runbook, limitations).

## Quick commands

```powershell
# Route OpenCode's deepseek provider through the gate (backs up the config first)
powershell -NoProfile -ExecutionPolicy Bypass -File .\set-gate.ps1 -Action Enable `
  -ConfigPath $env:USERPROFILE\.config\opencode\opencode.json

# Start the proxy hidden (pythonw) + health-check; writes logs\proxy.pid
powershell -NoProfile -ExecutionPolicy Bypass -File .\start-proxy.ps1

# Watchdog: start the proxy only when down (safe no-op when healthy).
# Used by the scheduled task (logon + every 5 min); see docs runbook.
powershell -NoProfile -ExecutionPolicy Bypass -File .\watchdog.ps1

# Status: gate decision for the current UTC clock + proxy health
powershell -NoProfile -ExecutionPolicy Bypass -File .\set-gate.ps1 -Action Status `
  -ConfigPath $env:USERPROFILE\.config\opencode\opencode.json

# Stop the proxy (verifies PID identity first) and unroute OpenCode
powershell -NoProfile -ExecutionPolicy Bypass -File .\stop-proxy.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File .\set-gate.ps1 -Action Disable `
  -ConfigPath $env:USERPROFILE\.config\opencode\opencode.json
```

## Tests

```powershell
# From the repo root (or from this directory):
$env:USERPROFILE\AppData\Local\Programs\Python\Python312\python.exe -m unittest discover -s tools\deepseek-gate -v
```

No real network calls: the suite uses localhost fake upstreams and an
injected clock. `logs\` (runtime PID/JSONL state) is never committed.