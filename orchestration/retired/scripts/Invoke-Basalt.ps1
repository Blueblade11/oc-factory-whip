<#
.SYNOPSIS
    Basalt-Ada control wrapper for the sequential delegation architecture.
.DESCRIPTION
    Wraps the Basalt-Ada HTTP API (OpenAI-compatible server on port 8080) with
    timeouts, retries and structured output. Compatible with Windows PowerShell 5.1
    and PowerShell 7+.

    Actions:
      health        GET /health            - server + load progress
      models        GET /v1/models         - all configured models with status
      status        GET /v1/status         - shown model's runtime status
      unload        POST /v1/unload        - unload a model (frees VRAM between requests)
      load          POST /v1/load          - load/swap to a model ahead of requests
      wait-offline  poll until model is unloaded AND GPU memory freed
      wait-loaded   poll until model reports loaded
.EXAMPLE
    .\Invoke-Basalt.ps1 -Action unload -Model qwen4-local
    .\Invoke-Basalt.ps1 -Action wait-offline -TimeoutSec 240
.NOTES
    Part of the global orchestration layer: C:\Users\<user>\.config\opencode\orchestration
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('health', 'models', 'status', 'unload', 'load', 'wait-offline', 'wait-loaded')]
    [string]$Action,

    [string]$Model = 'qwen4-local',

    # HTTP timeout per request (seconds)
    [int]$TimeoutSec = 60,

    # Total wait budget for wait-offline / wait-loaded (seconds)
    [int]$WaitTimeoutSec = 300,

    # Poll interval for wait-* actions (seconds)
    [int]$PollIntervalSec = 3,

    # GPU memory (MiB) below which the card counts as "free" for wait-offline
    [int]$VramFreeThresholdMib = 2048,

    # wait-offline: stabilization period after the first sub-threshold GPU
    # reading (CUDA context teardown, other GPU apps settling), and the number
    # of consecutive sub-threshold readings required to confirm release.
    [int]$StabilizeSec = 5,
    [int]$ConfirmReadings = 2,

    # unload: max seconds to wait for in-flight requests to drain before
    # attempting the unload (the server's own 409-busy remains the hard gate)
    [int]$BusyWaitSec = 60,

    # unload: quiescence check - the server's request counter must stay
    # unchanged for QuiesceStableSec before the unload is attempted (drain
    # evidence). Best effort: external clients (other OpenCode sessions, the
    # web console, maintenance traffic) can submit at any time, so this
    # shrinks the race window but cannot close it; after QuiesceMaxWaitSec the
    # unload proceeds anyway. The post-unload wait-offline verification (with
    # external-reload detection) remains the hard gate.
    [int]$QuiesceStableSec = 6,
    [int]$QuiesceMaxWaitSec = 30,

    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'OrchestrationState.ps1')
$RegistryPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'registry.json'
$Registry = Get-Content $RegistryPath -Raw | ConvertFrom-Json
$Base = $Registry.primary.api.base_url.TrimEnd('/')
$KeyFile = $Registry.primary.api.key_file

function Get-BasaltKey {
    if (-not (Test-Path $KeyFile)) { throw "Basalt API key file not found: $KeyFile" }
    return (Get-Content $KeyFile -Raw).Trim()
}

function Invoke-BasaltApi {
    param(
        [string]$Method,
        [string]$Path,
        [object]$Body = $null,
        [int]$Timeout = 60
    )
    $headers = @{ Authorization = "Bearer $(Get-BasaltKey)" }
    $params = @{
        Uri         = "$Base$Path"
        Method      = $Method
        Headers     = $headers
        TimeoutSec  = $Timeout
        ContentType = 'application/json'
    }
    if ($null -ne $Body) { $params.Body = ($Body | ConvertTo-Json -Depth 10 -Compress) }
    try {
        $resp = Invoke-RestMethod @params
        return @{ ok = $true; status = 200; data = $resp }
    }
    catch {
        $resp = $_.Exception.Response
        if ($null -ne $resp) {
            # Try to read the error body for the server's message
            $code = $null; $msg = $null
            try {
                $stream = $resp.GetResponseStream()
                $reader = New-Object System.IO.StreamReader($stream)
                $errText = $reader.ReadToEnd()
                $errJson = $errText | ConvertFrom-Json
                if ($errJson.error.message) { $msg = $errJson.error.message }
            } catch { }
            try { $code = [int]$resp.StatusCode } catch { $code = 0 }
            return @{ ok = $false; status = $code; error = $(if ($msg) { $msg } else { $_.Exception.Message }) }
        }
        return @{ ok = $false; status = 0; error = $_.Exception.Message }
    }
}

function Get-ModelStatusValue {
    param([object]$ModelsResponse, [string]$Name)
    if ($null -eq $ModelsResponse) { return $null }
    $list = $ModelsResponse.data
    if ($null -eq $list) { return $null }
    foreach ($m in $list) {
        if ($m.id -eq $Name) {
            if ($m.status -and $m.status.value) { return $m.status.value }
            return $null
        }
    }
    return 'not-found'
}

$result = [ordered]@{ action = $Action; model = $Model; ok = $false }

switch ($Action) {
    'health' {
        $r = Invoke-BasaltApi -Method GET -Path '/health' -Timeout $TimeoutSec
        $result.ok = $r.ok
        if ($r.ok) { $result.data = $r.data } else { $result.error = $r.error; $result.http_status = $r.status }
    }
    'models' {
        $r = Invoke-BasaltApi -Method GET -Path '/v1/models' -Timeout $TimeoutSec
        $result.ok = $r.ok
        if ($r.ok) { $result.data = $r.data } else { $result.error = $r.error; $result.http_status = $r.status }
    }
    'status' {
        $r = Invoke-BasaltApi -Method GET -Path '/v1/status' -Timeout $TimeoutSec
        $result.ok = $r.ok
        if ($r.ok) { $result.data = $r.data } else { $result.error = $r.error; $result.http_status = $r.status }
    }
    'unload' {
        # Pre-check: wait for in-flight requests to drain (the server's 409
        # busy remains the hard gate; we simply avoid racing it).
        $busyDeadline = (Get-Date).AddSeconds($BusyWaitSec)
        while ((Get-Date) -lt $busyDeadline) {
            $st = Invoke-BasaltApi -Method GET -Path '/v1/status' -Timeout 15
            if (-not $st.ok) { break }   # cannot tell; let the unload attempt decide
            $running = 0; $queued = 0
            if ($st.data.concurrency) {
                $running = [int]$st.data.concurrency.running
                $queued = [int]$st.data.concurrency.queued
            }
            if ($running -eq 0 -and $queued -eq 0) { break }
            Start-Sleep -Seconds 2
        }
        # Pre-check 2 (quiescence): the request counter must stay unchanged for
        # QuiesceStableSec - evidence that no client is actively submitting work.
        # Best effort only: external clients can submit at any instant, so this
        # shrinks the race window, it does not close it. After QuiesceMaxWaitSec
        # the unload proceeds anyway; wait-offline verification is the hard gate.
        $quiesced = $false
        $qDeadline = (Get-Date).AddSeconds($QuiesceMaxWaitSec)
        $lastReqs = -1; $stableSince = $null
        while ((Get-Date) -lt $qDeadline) {
            $st = Invoke-BasaltApi -Method GET -Path '/v1/status' -Timeout 15
            if (-not $st.ok) { break }
            $reqs = [long]$st.data.activity.requests
            if ($reqs -ne $lastReqs) { $lastReqs = $reqs; $stableSince = Get-Date }
            elseif ($stableSince -and ((Get-Date) - $stableSince).TotalSeconds -ge $QuiesceStableSec) { $quiesced = $true; break }
            Start-Sleep -Seconds 2
        }
        $result.data = [ordered]@{ quiesced_before_unload = $quiesced }
        $r = Invoke-BasaltApi -Method POST -Path '/v1/unload' -Body @{ model = $Model } -Timeout $TimeoutSec
        $result.ok = $r.ok
        if ($r.ok) {
            if ($null -ne $r.data) { $result.data.unload_response = $r.data }
            # The handler answers 200 with status "unloaded"; 409 busy surfaces as an error.
        }
        else { $result.error = $r.error; $result.http_status = $r.status }
    }
    'load' {
        # POST /v1/load blocks server-side until the load finishes, then answers.
        $r = Invoke-BasaltApi -Method POST -Path '/v1/load' -Body @{ model = $Model } -Timeout $WaitTimeoutSec
        $result.ok = $r.ok
        if ($r.ok) { $result.data = $r.data } else { $result.error = $r.error; $result.http_status = $r.status }
    }
    'wait-offline' {
        # Two-phase verification per the resource-management rules:
        #  1) the Basalt API must report the model 'unloaded'
        #  2) GPU memory must be verifiably released: stabilization period for
        #     CUDA context teardown, then N consecutive sub-threshold readings.
        #     Fails closed if the GPU cannot be measured.
        # External-contention detection: Basalt auto-loads its shown model on
        # ANY incoming request (auto_load=true) and offers no request gate on
        # Windows (native /sleep+/wake is Linux-only - verified live: 501).
        # Another client (second OpenCode session, web console, maintenance
        # traffic) can silently reload the model mid-verification; any observed
        # reload fails the check closed with a diagnosable reason.
        $deadline = (Get-Date).AddSeconds($WaitTimeoutSec)
        $lastStatus = $null
        $statusOk = $false
        $sawUnloaded = $false
        $externalReload = $false
        while ((Get-Date) -lt $deadline) {
            $m = Invoke-BasaltApi -Method GET -Path '/v1/models' -Timeout 15
            if ($m.ok) {
                $lastStatus = Get-ModelStatusValue -ModelsResponse $m.data -Name $Model
                if ($lastStatus -eq 'unloaded') { $statusOk = $true; $sawUnloaded = $true; break }
                if ($sawUnloaded -and ($lastStatus -eq 'loaded' -or $lastStatus -eq 'loading')) {
                    $externalReload = $true; break
                }
            }
            Start-Sleep -Seconds $PollIntervalSec
        }
        if ($externalReload) {
            $result.data = @{ external_reload_detected = $true; model_status = $lastStatus }
            $result.error = "external client reloaded '$Model' during release verification (auto_load; another Basalt client is active); fail-closed - switching aborted"
        }
        elseif (-not $statusOk) {
            $result.error = "model never reported 'unloaded' within ${WaitTimeoutSec}s (last status: $lastStatus)"
        }
        else {
            $gpu = Wait-GpuRelease -ThresholdMib $VramFreeThresholdMib -TimeoutSec $WaitTimeoutSec `
                -StabilizeSec $StabilizeSec -ConfirmReadings $ConfirmReadings -PollIntervalSec $PollIntervalSec
            if (-not $gpu.ok -and -not [bool]$gpu.unverifiable) {
                # GPU never became (or stopped being) free: check for an external
                # auto-reload during the stabilization/confirm window.
                $m2 = Invoke-BasaltApi -Method GET -Path '/v1/models' -Timeout 15
                $st2 = $null
                if ($m2.ok) { $st2 = Get-ModelStatusValue -ModelsResponse $m2.data -Name $Model }
                if ($st2 -eq 'loaded' -or $st2 -eq 'loading') { $externalReload = $true }
            }
            $result.data = @{
                model_status             = $lastStatus
                gpu_verified             = $gpu.ok
                gpu_used_mib             = $gpu.gpu_used_mib
                gpu_unverifiable         = [bool]$gpu.unverifiable
                external_reload_detected = [bool]$externalReload
            }
            $result.ok = $gpu.ok
            if (-not $gpu.ok) {
                if ($externalReload) {
                    $result.error = "external client reloaded '$Model' during the GPU-release verification window (auto_load; another Basalt client is active); GPU at $($gpu.gpu_used_mib) MiB; fail-closed - switching aborted"
                }
                elseif ($gpu.unverifiable) { $result.error = 'GPU memory could not be measured (fail-closed)' }
                else { $result.error = "model unloaded but GPU still at $($gpu.gpu_used_mib) MiB (threshold $VramFreeThresholdMib) after stabilization" }
            }
        }
    }
    'wait-loaded' {
        $deadline = (Get-Date).AddSeconds($WaitTimeoutSec)
        $lastStatus = $null
        while ((Get-Date) -lt $deadline) {
            $m = Invoke-BasaltApi -Method GET -Path '/v1/models' -Timeout 15
            if ($m.ok) {
                $lastStatus = Get-ModelStatusValue -ModelsResponse $m.data -Name $Model
                if ($lastStatus -eq 'loaded') {
                    $result.ok = $true
                    $result.data = @{ model_status = $lastStatus }
                    break
                }
            }
            Start-Sleep -Seconds $PollIntervalSec
        }
        if (-not $result.ok) {
            $result.error = "timed out after ${WaitTimeoutSec}s (last model status: $lastStatus)"
        }
    }
}

if (-not $Quiet) { $result | ConvertTo-Json -Depth 8 }
if (-not $result.ok) { exit 1 } else { exit 0 }
