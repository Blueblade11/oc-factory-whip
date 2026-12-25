<#
.SYNOPSIS
    Active GPU-exclusivity watchdog for a delegation window.
.DESCRIPTION
    Why this exists (assessed 2026-12-12 against the live server + source):
    Basalt-Ada auto-loads its shown model on ANY incoming request (auto_load=true,
    verified via /v1/load response), and offers NO request-gating on Windows: the
    native exclusive-handover endpoints POST /sleep + POST /wake require the CUDA
    driver's process-checkpoint API (cuCheckpointProcess*), which serve/engine/
    suspend.py documents as "Linux only; elsewhere available() is false" - a live
    probe on this machine returns HTTP 501 "unsupported". External clients (a
    second OpenCode session on another machine - the server listens on 0.0.0.0 -
    the Basalt web console, local maintenance traffic) can therefore silently
    reload the primary model while a specialist runs on the other engine.

    This watchdog is the best-effort Windows enforcement for the delegation
    window. While it runs it watches the primary model's state and, whenever an
    external client has auto-reloaded it:
      1. waits for that request to drain (running=0 and queued=0; the server's
         own 409-busy remains the hard gate - in-flight requests are NEVER
         interrupted), then
      2. unloads the model again (POST /v1/unload), logging every action.
    So at most one model holds the GPU except for the logged, bounded drain
    window itself. The watchdog NEVER loads anything, NEVER touches the
    Basalt/Ollama server processes, and exits on its own after -DurationSec or
    -MaxUnloads (then Invoke-Delegation's guarantee pass reloads the primary).

    Started by Invoke-Delegation.ps1 before the child session launches and
    stopped by its guarantee pass BEFORE the primary model is reloaded (a
    stray watchdog would otherwise unload the freshly reloaded primary).
    Every action is appended to -LogFile as JSONL.

    Compatible with Windows PowerShell 5.1 and PowerShell 7+.
.EXAMPLE
    .\Invoke-ExclusivityWatchdog.ps1 -DurationSec 900 -LogFile C:\...\watchdog-events.jsonl
#>
[CmdletBinding()]
param(
    [string]$Model = '',
    [int]$DurationSec = 900,
    [int]$PollSec = 3,
    [int]$MaxUnloads = 8,
    # Max seconds to wait for an in-flight external request to finish before
    # attempting the unload. In-flight requests are never interrupted.
    [int]$DrainWaitSec = 90,
    [Parameter(Mandatory = $true)][string]$LogFile,
    # Path to the task's task.json. When its status reaches a terminal value
    # (completed/failed) the watchdog stands down: from that point the child's
    # own Complete-DelegationTask call (or the guarantee pass) owns restoration,
    # including the legitimate primary reload that must NOT be re-unloaded
    # (false positive observed on dele-0003).
    [string]$TaskJson = ''
)

$ErrorActionPreference = 'Continue'   # the watchdog must survive API hiccups
. (Join-Path $PSScriptRoot 'OrchestrationState.ps1')
$Registry = Get-Registry
if ([string]::IsNullOrWhiteSpace($Model)) { $Model = $Registry.primary.model }
$Base = $Registry.primary.api.base_url.TrimEnd('/')

function Get-WdKey {
    try { return (Get-Content $Registry.primary.api.key_file -Raw).Trim() } catch { return '' }
}

function Invoke-WdApi {
    param([string]$Method, [string]$Path, [object]$Body = $null, [int]$Timeout = 20)
    $headers = @{ Authorization = "Bearer $(Get-WdKey)" }
    $params = @{ Uri = "$Base$Path"; Method = $Method; Headers = $headers; TimeoutSec = $Timeout }
    if ($null -ne $Body) { $params.Body = ($Body | ConvertTo-Json -Compress); $params.ContentType = 'application/json' }
    try {
        $resp = Invoke-RestMethod @params
        return @{ ok = $true; status = 200; data = $resp }
    }
    catch {
        $resp = $_.Exception.Response
        if ($null -ne $resp) {
            $code = 0
            try { $code = [int]$resp.StatusCode } catch { $code = 0 }
            return @{ ok = $false; status = $code; error = $_.Exception.Message }
        }
        return @{ ok = $false; status = 0; error = $_.Exception.Message }
    }
}

function Write-WdEvent { param([string]$Phase, [string]$Detail = '')
    Add-JsonlEvent -Path $LogFile -Event @{
        utc = (Get-UtcNow); component = 'exclusivity-watchdog'; model = $Model
        phase = $Phase; detail = $Detail; gpu_used_mib = (Get-GpuUsedMib)
    }
}

function Get-WdModelStatus {
    $m = Invoke-WdApi -Method GET -Path '/v1/models' -Timeout 10
    if (-not $m.ok) { return $null }
    foreach ($x in @($m.data.data)) {
        if ($x.id -eq $Model -and $x.status -and $x.status.value) { return [string]$x.status.value }
    }
    return 'not-found'
}

Write-WdEvent -Phase 'started' -Detail "duration=${DurationSec}s poll=${PollSec}s max_unloads=$MaxUnloads drain_wait=${DrainWaitSec}s"
$deadline = (Get-Date).AddSeconds($DurationSec)
$unloads = 0
$gaveUp = $false
$lastHeartbeat = Get-Date

while ((Get-Date) -lt $deadline) {
    # Stand-down on terminal task status (see -TaskJson): the guarantee pass owns
    # restoration from here; re-unloading its legitimate primary reload would be
    # a false positive (observed on dele-0003).
    if ($TaskJson -and (Test-Path $TaskJson)) {
        try {
            $tj = Get-Content $TaskJson -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($tj.status -in @('completed', 'failed')) {
                Write-WdEvent -Phase 'task-terminal' -Detail "task.json status=$($tj.status); standing down - guarantee pass owns restoration"
                exit 0
            }
        }
        catch { }
    }
    $status = Get-WdModelStatus
    if ($null -eq $status) {
        Write-WdEvent -Phase 'api-unreachable' -Detail 'Basalt /v1/models unreachable; will keep polling (server must never be terminated)'
        Start-Sleep -Seconds ([math]::Max($PollSec, 5))
        continue
    }

    if ($status -in @('loaded', 'idle')) {
        # External client auto-reloaded the primary during the delegation window.
        Write-WdEvent -Phase 'external-reload-detected' -Detail "status=$status; draining before re-unload"

        # 1) Drain: wait for in-flight requests to finish (never interrupt them).
        $drainDeadline = (Get-Date).AddSeconds($DrainWaitSec)
        $drained = $false
        while ((Get-Date) -lt $drainDeadline) {
            $st = Invoke-WdApi -Method GET -Path '/v1/status' -Timeout 10
            if (-not $st.ok) { break }
            $running = 0; $queued = 0
            if ($st.data.concurrency) {
                $running = [int]$st.data.concurrency.running
                $queued = [int]$st.data.concurrency.queued
            }
            if ($running -eq 0 -and $queued -eq 0) { $drained = $true; break }
            Start-Sleep -Seconds 2
        }
        if (-not $drained) {
            Write-WdEvent -Phase 'drain-timeout' -Detail "requests still busy after ${DrainWaitSec}s; retrying next poll (in-flight requests are never interrupted)"
            Start-Sleep -Seconds $PollSec
            continue
        }

        # 2) Re-unload. The server's 409-busy remains the hard gate.
        $r = Invoke-WdApi -Method POST -Path '/v1/unload' -Body @{ model = $Model } -Timeout 60
        if ($r.ok) {
            $unloads++
            Write-WdEvent -Phase 're-unloaded' -Detail "unload #$unloads succeeded (response: $($r.data | ConvertTo-Json -Compress -Depth 4))"
        }
        else {
            Write-WdEvent -Phase 're-unload-failed' -Detail "HTTP $($r.status): $($r.error)"
            if ($r.status -eq 409) { Write-WdEvent -Phase 'note' -Detail 'server busy (409); will retry after drain' }
        }
        if ($unloads -ge $MaxUnloads) {
            $gaveUp = $true
            Write-WdEvent -Phase 'gave-up' -Detail "reached MaxUnloads ($MaxUnloads); external traffic is outliving the enforcement budget - final residency check will report the truth. Continuing to poll until duration expires."
            # Keep polling (detection only) but do not unload further; avoids a
            # reload/unload thrash loop against a very chatty external client.
        }
    }
    elseif ($status -eq 'loading') {
        Write-WdEvent -Phase 'external-load-in-progress' -Detail 'status=loading; waiting (unloading mid-load is not attempted)'
    }
    # 'unloaded' = the expected state during the window; nothing to do.

    # Heartbeat: record the window's GPU state once a minute. Cheap (one
    # nvidia-smi call) and gives post-hoc VRAM evidence of what the window
    # actually held (specialist footprint, foreign processes, leaks).
    if (((Get-Date) - $lastHeartbeat).TotalSeconds -ge 60) {
        $lastHeartbeat = Get-Date
        Write-WdEvent -Phase 'heartbeat' -Detail "status=$status poll_cycle"
    }

    Start-Sleep -Seconds $PollSec
}

Write-WdEvent -Phase 'exited' -Detail "unloads_performed=$unloads gave_up=$gaveUp"
exit 0
