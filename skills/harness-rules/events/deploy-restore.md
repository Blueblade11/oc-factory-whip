# Deploy / restore / restart + environment & server safety

Single-server machine: OpenCode runs against **Basalt-Ada** (`http://127.0.0.1:8080`, key file `C:\Users\<user>\AppData\Local\Basalt-Ada\api-key.txt`). One model resident at a time; router swaps on API request (`POST /v1/load` / `/v1/unload` for pre-swap control). Never terminate Basalt-Ada/inference-server processes. Profile/config edits require owner-coordinated restart with a backup of `basalt_config.json`; maintenance denials are removed only as a separate owner-directed step.

- Deploy of canonical repo files to live user config requires owner approval (G7).
- Load `environment-reference` (profiles, keys, API-key rotation, Google Sheets MCP, model-artifact storage; only when relevant), `BACKUP_AND_RECOVERY.md`, and `docs/workflow/harness-token-hygiene.md` before deploy/restore.
- Run `tools\factory-modules.ps1 verify` and `tools\module-layout-tests.ps1` after any config change.
- Inference smoke: use `>=64 max_tokens` (reasoning channel can consume tiny budgets).

Residency check:

```powershell
Invoke-RestMethod http://127.0.0.1:8080/v1/models -Headers @{Authorization="Bearer $((Get-Content "$env:LOCALAPPDATA\Basalt-Ada\api-key.txt" -Raw).Trim())"}
```

Resident invariant: `AGENTS.md` invariant 1 (server/model safety).
