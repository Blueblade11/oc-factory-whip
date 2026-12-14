<#
.SYNOPSIS
    Verifies that at most one inference engine holds the GPU (single-residency check).
.DESCRIPTION
    Combines three sources of truth:
      - Basalt-Ada /v1/models (which Basalt models report 'loaded')
      - Ollama /api/ps        (which models Ollama currently holds)
      - nvidia-smi            (actual GPU memory use + per-process compute apps)
    Exit code 0 = single residency holds; 1 = both engines resident or check failed.
.EXAMPLE
    .\Test-SingleModelResidency.ps1
#>
[CmdletBinding()]
param(
    [int]$TimeoutSec = 15
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'OrchestrationState.ps1')
$Registry = Get-Registry

$basaltLoaded = @()
$basaltError = $null
try {
    $headers = @{ Authorization = "Bearer $((Get-Content $Registry.primary.api.key_file -Raw).Trim())" }
    $resp = Invoke-RestMethod -Uri "$($Registry.primary.api.base_url)/v1/models" -Headers $headers -TimeoutSec $TimeoutSec
    foreach ($m in $resp.data) {
        if ($m.status.value -eq 'loaded' -or $m.status.value -eq 'loading') { $basaltLoaded += $m.id }
    }
}
catch { $basaltError = $_.Exception.Message }

$ollamaLoaded = @()
$ollamaError = $null
try {
    $resp = Invoke-RestMethod -Uri "$($Registry.engines.ollama.api_base)/api/ps" -TimeoutSec $TimeoutSec
    foreach ($m in $resp.models) { $ollamaLoaded += $m.name }
}
catch { $ollamaError = $_.Exception.Message }

$gpuUsed = Get-GpuUsedMib
$allProcs = @(Get-GpuProcesses)
# WDDM drivers list every GUI process; keep only inference-engine processes for the verdict.
$procs = @($allProcs | Where-Object { $_.engine })

# Server liveness: BOTH inference servers must stay running at all times; only
# individual models are ever loaded/unloaded.
$basaltProc = @(Get-CimInstance Win32_Process -Filter "Name='basalt.exe'" -ErrorAction SilentlyContinue)
$ollamaProc = @(Get-Process ollama -ErrorAction SilentlyContinue)
$servers = [ordered]@{
    basalt_process  = ($basaltProc.Count -gt 0)
    ollama_process  = ($ollamaProc.Count -gt 0)
    basalt_api_up   = ($null -eq $basaltError)
    ollama_api_up   = ($null -eq $ollamaError)
}
$serversOk = $servers.basalt_process -and $servers.ollama_process -and $servers.basalt_api_up -and $servers.ollama_api_up

$bothResident = ($basaltLoaded.Count -gt 0 -and $ollamaLoaded.Count -gt 0)
$ok = (-not $bothResident) -and $serversOk

$result = [ordered]@{
    ok               = $ok
    single_residency = (-not $bothResident)
    servers          = $servers
    servers_ok       = $serversOk
    basalt_loaded    = $basaltLoaded
    basalt_error     = $basaltError
    ollama_loaded    = $ollamaLoaded
    ollama_error     = $ollamaError
    gpu_used_mib     = $gpuUsed
    gpu_processes    = $procs
    verdict          = $(if ($bothResident) {
            'VIOLATION: both engines hold models simultaneously'
        } elseif (-not $serversOk) {
            'VIOLATION: an inference server is not running (must never be terminated for model switching)'
        } elseif ($basaltLoaded.Count -gt 0) {
            "primary engine resident ($($basaltLoaded -join ', '))"
        } elseif ($ollamaLoaded.Count -gt 0) {
            "specialist engine resident ($($ollamaLoaded -join ', '))"
        } else {
            'no model resident in either engine'
        })
}
$result | ConvertTo-Json -Depth 8
if ($ok) { exit 0 } else { exit 1 }
