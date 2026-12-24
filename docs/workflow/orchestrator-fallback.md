# Orchestrator model fallback watchdog

OpenCode has no per-agent fallback field, so if the orchestrator's provider is
down the session fails with "Model unavailable". `tools/orchestrator-fallback.ps1`
flips `agents.orchestrator.model` between a primary and a fallback model based
on provider reachability.

The tool is provider-agnostic and ships with no host identity: no provider,
model, endpoint, port, key path or user path is named in it. Host identity is
supplied at run time through a host adapter file and/or explicit parameters -
the fallback is opt-in. The adapter contract is documented in
[`model-fallback-adapter.md`](model-fallback-adapter.md).

## Tool

- `tools/orchestrator-fallback.ps1` (generic model-fallback watchdog; the
  `plan`-agent variant is `tools/perry-fallback.ps1`).
- Offline tests: `tools/orchestrator-fallback-tests.ps1` (55 assertions; pass on
  PowerShell 7).

## Behaviour

- Probe: an optional, free, no-inference `GET` of the adapter's models endpoint.
  Only an HTTP 2xx counts as reachable. No probe URL configured => no outage
  evidence => the primary model is enforced.
- Reachable -> `agents.orchestrator.model = <primary model>`.
- Unreachable -> `agents.orchestrator.model = <fallback model>`.
- Only the single field `agents.orchestrator.model` is rewritten; everything else
  in `opencode.json` is byte-identical (targeted brace/string-aware edit plus a
  post-edit structural guard that fails closed on any mismatch).
- Idempotent: no write and no backup when the field already holds the desired value.
- Operator-change protection: if the field holds a third value (neither primary nor
  fallback), the script refuses to write (exit 1) unless `-Force` is given.
- Fail closed: corrupt config, missing `agents.orchestrator` block, malformed
  adapter or structural-guard mismatch -> no write, non-zero exit.
- Every real write is preceded by a timestamped backup and performed atomically
  (temp file + `Move-Item` in the same directory). OpenCode hot-reloads the config.

## Parameters

- `-AdapterPath` (default `~/.config/opencode\adapters\orchestrator-fallback.json`)
- `-ConfigPath` (default `~/.config/opencode\opencode.json`)
- `-AgentId` (default `orchestrator`)
- `-PrimaryModel` / `-FallbackModel` (no defaults; adapter or explicit)
- `-ProbeUrl` (no default; adapter or explicit)
- `-ProbeKeyFile` (alias `-KeyFile`; no default; read at run time only)
- `-TimeoutSec` (default `10`)
- `-ProbeOnly` (probe and report only; never writes)
- `-Force` (overwrite an operator-pinned value)
- `-BackupDir` (default `<config dir>\backups\orchestrator-fallback`)
- `-Quiet` (suppress progress output; for scheduled-task runs)

## Exit codes

- `0` = ok / no-op
- `1` = error (no write)
- `2` = fallback applied this run
- `3` = recovery (primary) applied this run
- `4` = `-ProbeOnly` found the provider unreachable (diagnostic)

## Diagnostics

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\orchestrator-fallback.ps1 -ProbeOnly
```

## One-shot enforce

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\orchestrator-fallback.ps1 -Quiet
```

## Scheduled-task deployment (DOCUMENTED ONLY - do NOT register live)

**Canonical registration (this machine):** OpenCode shell cron
`orchestrator-model-fallback` (`*/5 * * * *`, UTC) — see
[`config/cron-registry.json`](../../config/cron-registry.json) and
[`cron-registry.md`](cron-registry.md).

Registration is an owner/coordinator deployment step, not performed by this
script and not performed by the implementer. The Windows Scheduled Task example
below is a legacy/manual fallback for a machine without the OpenCode cron
(use `pwsh` per T397/#489 PS7-only policy):

```powershell
schtasks /Create /F /TN "Orchestrator Model Fallback" /SC MINUTE /MO 5 ^
  /TR "pwsh -NoProfile -ExecutionPolicy Bypass -File \"<deploy root>\tools\orchestrator-fallback.ps1\" -Quiet"
```

Adjust the path to the deployed copy as needed. The task runs every 5 minutes and
is idempotent (no write when already correct).

## Safety notes

- Never terminates or restarts the inference server; at most a single GET.
- Never prints, copies or commits the probe token; it is read from the adapter's
  key file at runtime only.
- No live scheduled task is registered by this repository; registration is a
  documented deployment step for the owner.
