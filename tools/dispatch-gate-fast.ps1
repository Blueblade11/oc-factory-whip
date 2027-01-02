#Requires -Version 5.1
<#
.SYNOPSIS
    Fast dispatch-gate policy preset for high-capacity hosts (D-236;
    2026-12-27 policy: light/remote free in parallel, local-heavy queued).

.DESCRIPTION
    Wraps tools/dispatch-gate.ps1 with owner-approved faster limits:
      - MaxLoadPercent 95 (host may saturate to 95% before CPU HOLD)
      - MaxWaveProcs   12 (up from 6)
      - StaggerSec      2 (down from 8)
      - HoldDelaySec    8 (down from 30)
      - RampWindowSec  45, RampCpuDelta 25, RampThreadsDelta 40
    Additional args are forwarded verbatim to dispatch-gate.ps1.
    The concurrency cap is the board maxParallel (shared resolver, T1396);
    advisory only (exit 0 GO, exit 2 HOLD); never kills processes.
    For read-only verifier dispatch during wave-proc HOLD, pass -ChildKind light
    together with -NoRecord (lightweight dispatch records no heavy-child lease).
    T1176: -RemoteWave forwards through and treats remote/vercel-routed
    lightweight waves as fast-preset eligible (fan-out up to the board
    maxParallel; local-heavy work keeps the legacy host-load safety).
#>
[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [object[]]$ForwardArgs
)
$ErrorActionPreference = 'Stop'
$gate = Join-Path $PSScriptRoot 'dispatch-gate.ps1'
$preset = @(
    '-MaxLoadPercent', '95',
    '-MaxWaveProcs', '12',
    '-StaggerSec', '2',
    '-HoldDelaySec', '8',
    '-RampWindowSec', '45',
    '-RampCpuDelta', '25',
    '-RampThreadsDelta', '40'
)
# Avoid Get-Process for self-exe lookup (~1 ms vs ~30 ms); the child gate
# reuses the shared short-TTL telemetry cache so its probe cost is minimal.
$exe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
$argsAll = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $gate) + $preset + @($ForwardArgs | ForEach-Object { [string]$_ })
& $exe @argsAll
exit $LASTEXITCODE
