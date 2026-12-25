<#
.SYNOPSIS
    Ollama control wrapper for the sequential delegation architecture.
.DESCRIPTION
    Wraps the local Ollama API (http://127.0.0.1:11434). Specialists run on Ollama
    because the Basalt-Ada engine does not support their architectures.

    IMPORTANT: this script never starts or stops the Ollama SERVER. It only
    loads/unloads individual MODELS, as required by the server-lifecycle rules.

    Actions:
      ps            list currently loaded models (GET /api/ps)
      tags          list pulled models (GET /api/tags)
      available     check a specific model is pulled
      warm          explicitly load a model (tiny request, keep_alive=N minutes)
      stop          unload a model immediately (POST /api/generate keep_alive=0)
      wait-unloaded poll until a model is gone from /api/ps AND GPU memory is
                    verifiably released (stabilization period + confirm readings)

    GPU-release verification: a successful API response does NOT mean VRAM is
    already freed. wait-unloaded measures nvidia-smi, waits a configurable
    stabilization period for CUDA context teardown, and requires N consecutive
    sub-threshold readings before reporting success. Fails closed if the GPU
    cannot be measured.

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
.EXAMPLE
    .\Invoke-Ollama.ps1 -Action warm -Model 'qwen3.5:9b' -KeepAliveMin 30
    .\Invoke-Ollama.ps1 -Action stop -Model 'qwen3.5:9b'
    .\Invoke-Ollama.ps1 -Action wait-unloaded -Model 'qwen3.5:9b' -StabilizeSec 5
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('ps', 'tags', 'available', 'warm', 'stop', 'wait-unloaded')]
    [string]$Action,

    [string]$Model = '',

    [int]$TimeoutSec = 60,
    [int]$WaitTimeoutSec = 180,
    [int]$PollIntervalSec = 2,

    # warm: how long Ollama keeps the model loaded after warming (minutes).
    # The orchestration layer always stops specialists explicitly; this is a
    # safety net for crashed delegations.
    [int]$KeepAliveMin = 30,

    # warm: total budget for the load (a cold 6-7 GB load from NVMe takes time)
    [int]$WarmTimeoutSec = 300,

    # GPU-release verification (wait-unloaded)
    [int]$VramThresholdMib = 2048,
    [int]$StabilizeSec = 5,
    [int]$ConfirmReadings = 2,

    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'OrchestrationState.ps1')
$Base = 'http://127.0.0.1:11434'

function Invoke-OllamaApi {
    param([string]$Method, [string]$Path, [object]$Body = $null, [int]$Timeout = 30)
    $params = @{
        Uri         = "$Base$Path"
        Method      = $Method
        TimeoutSec  = $Timeout
        ContentType = 'application/json'
    }
    if ($null -ne $Body) { $params.Body = ($Body | ConvertTo-Json -Depth 10 -Compress) }
    try {
        $resp = Invoke-RestMethod @params
        return @{ ok = $true; data = $resp }
    }
    catch {
        return @{ ok = $false; error = $_.Exception.Message }
    }
}

function Get-LoadedModels {
    $r = Invoke-OllamaApi -Method GET -Path '/api/ps' -Timeout 10
    if (-not $r.ok) { return $null }
    $models = @()
    if ($r.data.models) {
        foreach ($m in $r.data.models) { $models += $m.name }
    }
    return $models
}

$result = [ordered]@{ action = $Action; ok = $false }
if ($Model) { $result.model = $Model }

switch ($Action) {
    'ps' {
        $r = Invoke-OllamaApi -Method GET -Path '/api/ps' -Timeout $TimeoutSec
        $result.ok = $r.ok
        if ($r.ok) { $result.data = $r.data } else { $result.error = $r.error }
    }
    'tags' {
        $r = Invoke-OllamaApi -Method GET -Path '/api/tags' -Timeout $TimeoutSec
        $result.ok = $r.ok
        if ($r.ok) { $result.data = $r.data } else { $result.error = $r.error }
    }
    'available' {
        $r = Invoke-OllamaApi -Method GET -Path '/api/tags' -Timeout $TimeoutSec
        if (-not $r.ok) { $result.error = $r.error }
        else {
            $found = $false
            foreach ($m in $r.data.models) { if ($m.name -eq $Model) { $found = $true } }
            $result.ok = $found
            if (-not $found) { $result.error = "model '$Model' is not pulled (run: ollama pull $Model)" }
        }
    }
    'warm' {
        if (-not $Model) { $result.error = 'warm requires -Model' }
        else {
            # Explicit model load: a tiny non-streaming request forces Ollama to
            # load the model now, before the delegated subtask starts.
            $body = @{
                model      = $Model
                prompt     = '.'
                stream     = $false
                keep_alive = "${KeepAliveMin}m"
                options    = @{ num_predict = 1 }
            }
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $r = Invoke-OllamaApi -Method POST -Path '/api/generate' -Body $body -Timeout $WarmTimeoutSec
            $sw.Stop()
            if ($r.ok) {
                $loaded = Get-LoadedModels
                $isLoaded = $false
                if ($loaded) { foreach ($l in $loaded) { if ($l -eq $Model) { $isLoaded = $true } } }
                $result.ok = $isLoaded
                $result.data = @{
                    loaded          = $isLoaded
                    load_seconds    = [math]::Round($sw.Elapsed.TotalSeconds, 1)
                    keep_alive_min  = $KeepAliveMin
                    loaded_models   = $loaded
                }
                if (-not $isLoaded) { $result.error = "warm request succeeded but '$Model' is not in /api/ps" }
            }
            else { $result.error = $r.error }
        }
    }
    'stop' {
        if (-not $Model) { $result.error = 'stop requires -Model' }
        else {
            # keep_alive=0 with an empty prompt unloads the model immediately.
            # The Ollama SERVER process is never touched.
            $r = Invoke-OllamaApi -Method POST -Path '/api/generate' `
                -Body @{ model = $Model; prompt = ''; keep_alive = 0 } -Timeout $TimeoutSec
            if ($r.ok) {
                $loaded = Get-LoadedModels
                $still = $false
                if ($loaded) { foreach ($l in $loaded) { if ($l -eq $Model) { $still = $true } } }
                $result.ok = -not $still
                if ($still) { $result.error = "model '$Model' still reported loaded after stop" }
                else { $result.data = @{ stopped = $Model; loaded_models = $loaded } }
            }
            else { $result.error = $r.error }
        }
    }
    'wait-unloaded' {
        if (-not $Model) { $result.error = 'wait-unloaded requires -Model' }
        else {
            # 1) poll /api/ps until the model is gone
            $deadline = (Get-Date).AddSeconds($WaitTimeoutSec)
            $last = $null
            $gone = $false
            while ((Get-Date) -lt $deadline) {
                $loaded = Get-LoadedModels
                if ($null -ne $loaded) {
                    $present = $false
                    foreach ($l in $loaded) { if ($l -eq $Model) { $present = $true } }
                    if (-not $present) { $gone = $true; break }
                    $last = $loaded -join ', '
                }
                else { $gone = $true; break }   # /api/ps unreachable: treat via GPU check below
                Start-Sleep -Seconds $PollIntervalSec
            }
            # 2) verify GPU memory actually released (stabilization + confirm readings)
            $gpu = Wait-GpuRelease -ThresholdMib $VramThresholdMib -TimeoutSec $WaitTimeoutSec `
                -StabilizeSec $StabilizeSec -ConfirmReadings $ConfirmReadings -PollIntervalSec $PollIntervalSec
            $result.data = @{
                api_model_gone   = $gone
                still_loaded     = $(if ($gone) { $null } else { $last })
                gpu_verified     = $gpu.ok
                gpu_used_mib     = $gpu.gpu_used_mib
                gpu_unverifiable = [bool]$gpu.unverifiable
            }
            $result.ok = ($gone -and $gpu.ok)
            if (-not $result.ok) {
                $parts = @()
                if (-not $gone) { $parts += "model still loaded after ${WaitTimeoutSec}s: $last" }
                if (-not $gpu.ok) {
                    if ($gpu.unverifiable) { $parts += 'GPU memory could not be measured (fail-closed)' }
                    else { $parts += "GPU still at $($gpu.gpu_used_mib) MiB (threshold $VramThresholdMib)" }
                }
                $result.error = $parts -join '; '
            }
        }
    }
}

if (-not $Quiet) { $result | ConvertTo-Json -Depth 8 }
if (-not $result.ok) { exit 1 } else { exit 0 }
