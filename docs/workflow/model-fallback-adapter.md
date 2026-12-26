# Model fallback host adapter

The fallback watchdogs (`tools/perry-fallback.ps1` for the read-only `plan`
agent, `tools/orchestrator-fallback.ps1` for the `orchestrator`) keep one
agent's `model` field aligned with provider reachability. OpenCode defines an
agent `model` as a single value - there is no per-agent fallback field - so an
unavailable provider leaves the agent failing with "Model unavailable".

The shipped tools are **provider-agnostic**: they name no provider, model,
endpoint, port, key path or user path. Host identity enters only through an
explicitly installed adapter file and/or explicit parameters. Without an
adapter the tools do nothing (opt-in, exit 0).

## Adapter file

Default locations (override with `-AdapterPath`):

| Tool | Default adapter path |
|---|---|
| `tools/perry-fallback.ps1` | `~/.config/opencode\adapters\plan-fallback.json` |
| `tools/orchestrator-fallback.ps1` | `~/.config/opencode\adapters\orchestrator-fallback.json` |

Schema (JSON object):

```json
{
  "schema": 1,
  "agent": "<agent id>",
  "primaryModel": "<provider>/<model>",
  "fallbackModel": "<provider>/<model>",
  "probeUrl": "<models endpoint URL>",
  "probeKeyFile": "<path to a bearer token file>",
  "timeoutSec": 10
}
```

- `primaryModel` / `fallbackModel` are the two values the managed field may
  hold. They are required for the adapter to be usable.
- `probeUrl` is optional. The probe is a free `GET` of that URL (a models
  listing; never a completion request). Only an HTTP 2xx counts as reachable;
  4xx/5xx and network errors count as unavailable. With no probe URL there is
  no outage evidence, so the primary model is enforced.
- `probeKeyFile`, when set, is read at run time and sent as
  `Authorization: Bearer <token>`. It is never printed, copied or committed.
- `timeoutSec` is the probe timeout (default 10).
- `agent` overrides the tool's role default (`plan` / `orchestrator`).

Unknown keys, an unsupported `schema`, a wrong value type or a malformed file
fail closed (exit 1): an installed adapter is never silently half-applied.

Explicit command-line parameters always win over adapter values, so a host can
run one-off overrides without editing the adapter:

```powershell
# Adapter-driven (what the cron/scheduled task runs):
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\perry-fallback.ps1 -Quiet

# Explicit values, no adapter file:
pwsh tools\perry-fallback.ps1 -ExternalModel 'provider/model-a' `
    -FallbackModel 'provider/model-b' -ProbeUrl 'https://example.invalid/v1/models'
```

**Canonical registration (this machine):** OpenCode shell cron
`adapter-model-fallback` (`*/5 * * * *`, UTC) — see
[`config/cron-registry.json`](../../config/cron-registry.json) and
[`cron-registry.md`](cron-registry.md). Legacy Windows Scheduled Task name:
`Adapter Model Fallback`.

## Behaviour

- Probe reachable -> `agents.<id>.model = primaryModel`.
- Probe unreachable -> `agents.<id>.model = fallbackModel`.
- Only that single field is rewritten; the rest of `opencode.json` stays
  byte-identical (targeted brace/string-aware edit plus a post-edit structural
  guard that fails closed on any mismatch).
- Idempotent: no write and no backup when the field already holds the desired
  value.
- Operator-change protection: a third value is left alone (exit 1) unless
  `-Force` is passed.
- Every real write is preceded by a timestamped backup and performed
  atomically (temp file + `Move-Item` in the same directory). OpenCode
  hot-reloads the config.
- `-ProbeOnly` never writes (exit 0 reachable / 4 unreachable).
- `-HoldFallback` (Perry tool only) suppresses auto-recovery.

Exit codes: `0` ok/no-op, `1` error (no write), `2` fallback applied,
`3` recovery applied, `4` `-ProbeOnly` found the provider unreachable.

## Tests

- `tools/perry-fallback-tests.ps1` (module source:
  `modules/factory-tools/tools/perry-fallback-tests.ps1`)
- `tools/orchestrator-fallback-tests.ps1`

Both suites are offline and host-neutral: synthetic `demo/*` model IDs and a
loopback mock server only. They run on PowerShell 7.
