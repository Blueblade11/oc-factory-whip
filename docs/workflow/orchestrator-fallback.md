# Orchestrator automatic fallback watchdog (qwen4-local <-> hy4-flash)

Owner directive 2026-12-21 (T228, issue #315). The orchestrator now runs on the
local `basalt/qwen4-local`. OpenCode v2 has no per-agent fallback field
(ARCHITECTURE.md §8, D-019); if Basalt-Ada is down, the orchestrator session
fails with "Model unavailable". This watchdog flips `agents.orchestrator.model`
between the local primary and the external fallback based on Basalt reachability.

## Tool

- `tools/orchestrator-fallback.ps1` (modelled on `tools/perry-fallback.ps1`,
  with the **inverted** probe: Basalt-Ada reachability, not OpenCode Go).
- Offline tests: `tools/orchestrator-fallback-tests.ps1` (26 assertions; pass on
  PowerShell 7 and 5.1).

## Behaviour

- Probe: a free, no-inference authenticated `GET` of
  `http://127.0.0.1:8080/v1/models` using the key in
  `C:\Users\Blu\AppData\Local\Basalt-Ada\api-key.txt` (read at runtime only;
  never printed, copied or committed). Only an HTTP 2xx counts as reachable.
- Reachable -> `agents.orchestrator.model = basalt/qwen4-local` (primary).
- Unreachable -> `agents.orchestrator.model = opencode-go/hy4-flash` (fallback).
- Only the single field `agents.orchestrator.model` is rewritten; everything else
  in `opencode.json` is byte-identical (targeted brace/string-aware edit plus a
  post-edit structural guard that fails closed on any mismatch).
- Idempotent: no write and no backup when the field already holds the desired value.
- Operator-change protection: if the field holds a third value (neither primary nor
  fallback), the script refuses to write (exit 1) unless `-Force` is given.
- Fail closed: corrupt config, missing `agents.orchestrator` block, probe error or
  structural-guard mismatch -> no write, non-zero exit.
- Every real write is preceded by a timestamped backup and performed atomically
  (temp file + `Move-Item` in the same directory). OpenCode hot-reloads the config.

## Parameters

- `-ConfigPath` (default `%USERPROFILE%\.config\opencode\opencode.json`)
- `-AgentId` (default `orchestrator`)
- `-PrimaryModel` (default `basalt/qwen4-local`)
- `-FallbackModel` (default `opencode-go/hy4-flash`)
- `-ProbeUrl` (default `http://127.0.0.1:8080/v1/models`)
- `-KeyFile` (default `C:\Users\Blu\AppData\Local\Basalt-Ada\api-key.txt`)
- `-TimeoutSec` (default `10`)
- `-ProbeOnly` (probe and report only; never writes)
- `-Force` (overwrite an operator-pinned value)
- `-BackupDir` (default `<config dir>\backups\orchestrator-fallback`)
- `-Quiet` (suppress progress output; for scheduled-task runs)

## Exit codes

- `0` = ok / no-op
- `1` = error (no write)
- `2` = fallback applied this run (Basalt-Ada unreachable)
- `3` = recovery (primary) applied this run (Basalt-Ada reachable again)
- `4` = `-ProbeOnly` found Basalt-Ada unreachable (diagnostic)

## Diagnostics

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\orchestrator-fallback.ps1 -ProbeOnly
```

## One-shot enforce

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tools\orchestrator-fallback.ps1 -Quiet
```

## Scheduled-task deployment (DOCUMENTED ONLY - do NOT register live)

Registration is an owner/coordinator deployment step, not performed by this script
and not performed by the implementer. Example (run manually by the owner after
verification):

```powershell
schtasks /Create /F /TN "Orchestrator Model Fallback" /SC MINUTE /MO 5 ^
  /TR "powershell -NoProfile -ExecutionPolicy Bypass -File \"D:\oc-factory-whip\tools\orchestrator-fallback.ps1\" -Quiet"
```

Adjust the path to the deployed copy as needed. The task runs every 5 minutes and
is idempotent (no write when already correct).

## Safety notes

- Never terminates or restarts Basalt-Ada; only a single authenticated GET.
- Never prints, copies or commits the API key; it is read from the key file at
  runtime only.
- Single-resident-model rules are unaffected: the fallback points the orchestrator
  at the external `opencode-go/hy4-flash`, not at another Basalt profile.
- No live scheduled task is registered by this repository; registration is a
  documented deployment step for the owner.