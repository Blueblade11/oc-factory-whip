<#
.SYNOPSIS
    Specialist-side guard: make sure the primary model is NOT resident during
    the delegation window.
.DESCRIPTION
    Defense-in-depth for the delegation protocol. The orchestrator unloads the
    primary before launching a specialist, but a background maintenance request
    (or a retried step) can reload it (Basalt auto_load=true). This script:
      1. checks Basalt /v1/models for the primary's status
      2. if loaded/loading: issues POST /v1/unload and waits until the engine
         reports 'unloaded' again (wait-offline, with external-reload detection)
      3. verifies GPU memory is below the WINDOW FLOOR (-GpuFloorMib, default
         from registry policy.swap.specialist_window_gpu_floor_mib = 10240 MiB).
         IMPORTANT: during a delegation window the specialist legitimately
         occupies VRAM (light ~7-9 GiB), so a blanket "GPU < 2 GiB" check could
         never pass here (that threshold is for the orchestrator-side check in
         New-DelegationTask, which runs BEFORE the specialist is loaded). The
         floor must satisfy: max(specialist footprint) < floor < primary's
         resident footprint (~10.9 GiB observed for qwen4-local).
      4. exits 0 only when the primary is verifiably not resident and the GPU
         is under the floor; otherwise exits 1 with the reason (the specialist
         must then abort and report to the orchestrator).
    This script never touches task state and never loads anything.
.NOTES
    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
.EXAMPLE
    .\Ensure-PrimaryOffline.ps1 -WaitTimeoutSec 240
#>
[CmdletBinding()]
param(
    [int]$WaitTimeoutSec = 240,
    [int]$PollIntervalSec = 3,
    # GPU ceiling for the delegation window (see .DESCRIPTION). 0 = use the
    # registry default (policy.swap.specialist_window_gpu_floor_mib).
    [int]$GpuFloorMib = 0
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'OrchestrationState.ps1')
$Registry = Get-Registry
$primary = $Registry.primary.model
$basaltScript = Join-Path $PSScriptRoot 'Invoke-Basalt.ps1'

if ($GpuFloorMib -le 0) {
    $GpuFloorMib = 10240
    if ($Registry.policy.swap.PSObject.Properties['specialist_window_gpu_floor_mib']) {
        $GpuFloorMib = [int]$Registry.policy.swap.specialist_window_gpu_floor_mib
    }
}

$out = [ordered]@{ ok = $false; primary = $primary; gpu_floor_mib = $GpuFloorMib }

$models = & $basaltScript -Action models 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    $out.error = "cannot reach Basalt API: $($models.Trim())"
    $out | ConvertTo-Json -Depth 6
    exit 1
}

$status = $null
try {
    $parsed = $models | ConvertFrom-Json
    foreach ($m in $parsed.data.data) { if ($m.id -eq $primary) { $status = $m.status.value } }
}
catch {
    $out.error = "cannot parse /v1/models response: $($_.Exception.Message)"
    $out | ConvertTo-Json -Depth 6
    exit 1
}

$out.observed_status = $status

if ($status -eq 'loaded' -or $status -eq 'loading') {
    $out.action_taken = 'unload-issued'
    $unloadOut = & $basaltScript -Action unload -Model $primary -TimeoutSec $Registry.policy.swap.unload_timeout_sec 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        $out.error = "primary was '$status' and unload failed; specialist must NOT start (would share the GPU): $($unloadOut.Trim())"
        $out | ConvertTo-Json -Depth 6
        exit 1
    }
}
else {
    $out.action_taken = 'none-needed'
}

$wait = & $basaltScript -Action wait-offline -Model $primary `
    -WaitTimeoutSec $WaitTimeoutSec -PollIntervalSec $PollIntervalSec `
    -VramFreeThresholdMib $GpuFloorMib 2>&1 | Out-String
if ($LASTEXITCODE -ne 0) {
    $out.error = "primary not verifiably offline within $($WaitTimeoutSec)s: $($wait.Trim())"
    $out | ConvertTo-Json -Depth 6
    exit 1
}

$out.ok = $true
try { $out.gpu = ($wait | ConvertFrom-Json).data } catch { $out.gpu_raw = $wait.Trim() }
$out | ConvertTo-Json -Depth 6
exit 0