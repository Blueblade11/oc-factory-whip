<#
.SYNOPSIS
  Global factory pause (T030 / issue #82). Durable, shared across projects.
  Sets orchestration/state/global-pause.json, refuses new dispatch/claims,
  reports in-flight work, and releases inference memory only when idle.

.DESCRIPTION
  Provider-agnostic lifecycle contract: the pause state is the factory
  contract; unloading the production model is an OPTIONAL inference lifecycle
  endpoint supplied by the host. No endpoint, port or provider is assumed or
  configured by default - when no endpoint is supplied the pause state is
  still written and no HTTP request is made. Host identity enters only via
  the caller: -ServiceUrl (base URL) plus -UnloadPath, or a full -UnloadUri.
#>
param(
    [string]$StatePath,
    [string]$Registry,
    [string]$Reason = '',
    # Optional inference lifecycle endpoint (host-supplied; no default).
    [string]$ServiceUrl,
    [string]$UnloadPath = '/v1/unload',
    # Full unload URI; when set it wins over -ServiceUrl/-UnloadPath.
    [string]$UnloadUri,
    # Stop-all sentinel contract (T1085): explicit set/clear/read.
    #   -StopAll       active=true + reason + setAt in stop-all.json
    #   -ClearStopAll  active=false + clearedAt (fail closed on corrupt state)
    #   -ReadStopAll   exit 0 clear / 4 active / 2 unreadable-corrupt
    [switch]$StopAll,
    [switch]$ClearStopAll,
    [switch]$ReadStopAll,
    [string]$StopAllPath,
    # Optional frozen UTC timestamp for deterministic tests (ISO-8601).
    [string]$Now,
    [switch]$DryRun,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

# Resolve the optional unload target: an explicit full URI wins, otherwise a
# host-supplied base URL is combined with the (overridable) lifecycle path.
$target = $UnloadUri
if (-not $target -and $ServiceUrl) {
    $target = $ServiceUrl.TrimEnd('/') + '/' + $UnloadPath.TrimStart('/')
}

# Install root: live install = parent of tools/; module source checkout =
# <repo>/modules/factory-tools/tools -> <repo> (the orchestration/ marker decides).
$engineDir = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $engineDir 'orchestration'))) {
    $engineDir = Split-Path -Parent (Split-Path -Parent $engineDir)
}
if (-not $engineDir) { $engineDir = (Resolve-Path '.').Path }

# --- Stop-all sentinel contract (T1085 / #1061) ------------------------------
# Shared state: orchestration/state/stop-all.json
#   active (bool, required), reason (string), setAt / clearedAt (UTC ISO-8601).
# The marker is read fail-closed by dispatch-gate-consult.ps1 and auto-dispatch.ps1:
# absent or active=false is clear; active=true or unreadable/corrupt/empty blocks
# every new dispatch. This tool never touches the inference server.
$stopAllModes = @($StopAll, $ClearStopAll, $ReadStopAll) | Where-Object { $_ }
if ($stopAllModes.Count -gt 1) { throw 'Specify at most one of -StopAll, -ClearStopAll, -ReadStopAll.' }

function Get-StopAllRawString {
    # Read a JSON string property verbatim from raw text. ConvertFrom-Json on
    # PS 7.5+ coerces ISO-8601 strings to DateTime, and PS 5.1 renders DateTime
    # with the current locale, so round-tripping timestamps through the parsed
    # object loses ISO fidelity. Returns $null when absent or not a string.
    param([string]$Json, [string]$Name)
    if ([string]::IsNullOrEmpty($Json) -or [string]::IsNullOrEmpty($Name)) { return $null }
    $pattern = '"' + [regex]::Escape($Name) + '"\s*:\s*"((?:[^"\\]|\\.)*)"'
    $m = [regex]::Match($Json, $pattern)
    if (-not $m.Success) { return $null }
    $val = $m.Groups[1].Value
    return $val.Replace('\"', '"').Replace('\\', '\')
}

function Get-StopAllTimestamp {
    if (-not [string]::IsNullOrWhiteSpace($Now)) {
        try {
            return [DateTimeOffset]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture).ToUniversalTime().ToString('o')
        } catch { throw "invalid -Now '$Now': $($_.Exception.Message)" }
    }
    return [DateTimeOffset]::UtcNow.UtcDateTime.ToString('o')
}

function Write-StopAllState {
    param([string]$Path, $Object)
    $tmp = "$Path.tmp-$([Guid]::NewGuid().ToString('N'))"
    $Object | ConvertTo-Json -Depth 5 | Set-Content -Path $tmp -Encoding utf8
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

if ($stopAllModes.Count -eq 1) {
    if (-not $StopAllPath) { $StopAllPath = Join-Path $engineDir 'orchestration\state\stop-all.json' }
    $StopAllPath = [System.IO.Path]::GetFullPath($StopAllPath)
    $saLockDir = Split-Path -Parent $StopAllPath
    if (-not (Test-Path -LiteralPath $saLockDir -PathType Container)) { New-Item -ItemType Directory -Force -Path $saLockDir | Out-Null }
    $saLockPath = Join-Path $saLockDir 'stop-all.lock'

    $saDeadline = (Get-Date).AddSeconds(10)
    $saStream = $null
    while ($true) {
        try {
            $saStream = [System.IO.File]::Open($saLockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            break
        } catch [System.IO.IOException] {
            if ((Get-Date) -ge $saDeadline) { throw 'Stop-all state is locked; retry shortly.' }
            Start-Sleep -Milliseconds 100
        }
    }
    try {
        $saExists = Test-Path -LiteralPath $StopAllPath -PathType Leaf
        $saState = $null
        $saRaw = $null
        $saReadError = $null
        if ($saExists) {
            try {
                $saRaw = Get-Content -LiteralPath $StopAllPath -Raw -ErrorAction Stop
                if ([string]::IsNullOrWhiteSpace($saRaw)) { throw 'state is empty' }
                $saState = $saRaw | ConvertFrom-Json -ErrorAction Stop
                if ($null -eq $saState -or -not ($saState.PSObject.Properties.Name -contains 'active')) { throw "missing 'active' field" }
                if ($saState.active -isnot [bool]) { throw "'active' is not boolean" }
            } catch {
                $saReadError = $_.Exception.Message
                $saState = $null
            }
        }
        $saActive = ($saState -and [bool]$saState.active)
        $saReason = ''
        if ($saState -and ($saState.PSObject.Properties.Name -contains 'reason')) { $saReason = [string]$saState.reason }
        $saSetAt = ''
        if ($saState -and ($saState.PSObject.Properties.Name -contains 'setAt')) {
            # Preserve the original ISO-8601 string (avoid DateTime coercion).
            $saSetAt = Get-StopAllRawString -Json $saRaw -Name 'setAt'
            if ($null -eq $saSetAt) { $saSetAt = [string]$saState.setAt }
        }

        if ($ReadStopAll) {
            if ($saReadError) {
                [Console]::Error.WriteLine("STOP-ALL marker unreadable/corrupt at '$StopAllPath' (fail closed): $saReadError")
                exit 2
            }
            if ($saActive) {
                Write-Output "STOP-ALL ACTIVE at $StopAllPath (reason='$saReason', setAt='$saSetAt')"
                exit 4
            }
            Write-Output "STOP-ALL clear at $StopAllPath"
            exit 0
        }

        if ($StopAll) {
            if ($saReadError -and -not $Force) {
                [Console]::Error.WriteLine("STOP-ALL marker unreadable/corrupt at '$StopAllPath' (fail closed): $saReadError. Recovery: inspect/repair/remove only if no stop-all intended, or re-run with -Force.")
                exit 2
            }
            if ($saActive -and -not $Force) {
                Write-Output "Already STOP-ALL active (since $saSetAt; reason='$saReason'). Idempotent: no state change."
                return
            }
            $saObj = [ordered]@{
                active = $true
                reason = [string]$Reason
                setAt  = (Get-StopAllTimestamp)
            }
            Write-StopAllState -Path $StopAllPath -Object $saObj
            Write-Output "STOP-ALL ENABLED: $StopAllPath (reason='$Reason')"
            return
        }

        if ($ClearStopAll) {
            if ($saReadError) {
                [Console]::Error.WriteLine("STOP-ALL marker unreadable/corrupt at '$StopAllPath' (fail closed, not clearing): $saReadError. Recovery: inspect/repair state manually.")
                exit 2
            }
            if (-not $saActive) {
                Write-Output 'STOP-ALL is not active. No changes made.'
                return
            }
            $saObj = [ordered]@{
                active        = $false
                clearedAt     = (Get-StopAllTimestamp)
                clearedReason = $saReason
            }
            Write-StopAllState -Path $StopAllPath -Object $saObj
            Write-Output "STOP-ALL CLEARED: $StopAllPath"
            return
        }
    } finally {
        if ($saStream) { $saStream.Dispose() }
    }
}

# registry default
if (-not $Registry) { $Registry = Join-Path $engineDir 'orchestration\state\projects.json' }
$Registry = [System.IO.Path]::GetFullPath($Registry)

if (-not $StatePath) { $StatePath = Join-Path $engineDir 'orchestration\state\global-pause.json' }

$lockPath = Join-Path (Split-Path -Parent $StatePath) 'global-pause.lock'
$lockDir = Split-Path -Parent $StatePath
if (-not (Test-Path $lockDir)) { New-Item -ItemType Directory -Force -Path $lockDir | Out-Null }

# acquire lock
$deadline = (Get-Date).AddSeconds(10)
$stream = $null
while ($true) {
    try {
        $stream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        break
    } catch [System.IO.IOException] {
        if ((Get-Date) -ge $deadline) { throw "Global pause state is locked; retry shortly." }
        Start-Sleep -Milliseconds 100
    }
}

try {
    # read state fail-safe
    if (Test-Path -LiteralPath $StatePath) {
        try { $raw = Get-Content -LiteralPath $StatePath -Raw -ErrorAction Stop; if (-not $raw.Trim()) { throw 'empty' }; $st = $raw | ConvertFrom-Json -ErrorAction Stop } catch {
            throw "Global pause state unreadable at '$StatePath': $($_.Exception.Message). Recovery: inspect/repair/remove only if no pause intended."
        }
    } else { $st = $null }

    $already = ($st -and [bool]$st.paused)
    if ($already) {
        Write-Output "Already globally paused (since $($st.pausedAt)). Idempotent: no state change."
        # do NOT re-run reconcile/unload
        return
    } else {
        $obj = [ordered]@{
            paused = $true
            pausedAt = [DateTimeOffset]::UtcNow.UtcDateTime.ToString('o')
            reason = $Reason
        }
        $tmp = "$StatePath.tmp-$([Guid]::NewGuid().ToString('N'))"
        $obj | ConvertTo-Json -Depth 5 | Set-Content -Path $tmp -Encoding utf8
        if (Test-Path -LiteralPath $StatePath) { Remove-Item -LiteralPath $StatePath -Force }
        Move-Item -LiteralPath $tmp -Destination $StatePath -Force
        Write-Output "Global pause ENABLED: $StatePath"
    }

    # reconcile active work
    $projects = @()
    if (Test-Path -LiteralPath $Registry) {
        try { $reg = Get-Content -LiteralPath $Registry -Raw | ConvertFrom-Json; $projects = @($reg.projects) } catch { Write-Warning "Registry unreadable: $_" }
    }
    $inFlight = @()
    foreach ($entry in $projects) {
        # Registry entries are either legacy string paths or C002 objects
        # ({ path, registeredAt }). Normalise; skip anything else (#193).
        if ($entry -is [string]) { $p = $entry }
        elseif ($entry -and $entry.PSObject.Properties['path']) { $p = [string]$entry.path }
        else { $p = $null }
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $hp = Join-Path $p '.harness\tasks.json'
        if (-not (Test-Path $hp)) { continue }
        try { $board = Get-Content $hp -Raw | ConvertFrom-Json; foreach ($t in @($board.tasks)) { if ($t.status -in @('Assigned','InProgress','AwaitingVerification')) { $inFlight += [pscustomobject]@{ project = $p; id = $t.id; status = $t.status } } } } catch { }
    }
    if ($inFlight.Count -gt 0) {
        Write-Output "In-flight work still active (will reach safe stopping points; not terminated):"
        $inFlight | Format-Table -AutoSize | Out-String | Write-Output
        Write-Output "Model NOT unloaded yet (workers not idle). Re-run /pause after workers idle."
        return
    }

    # unload inference model (only when the host configured a lifecycle endpoint)
    if (-not $target) {
        Write-Output "No inference lifecycle endpoint configured (-ServiceUrl or -UnloadUri); model unload skipped. Global pause state is active."
        return
    }
    if ($DryRun) {
        Write-Output "[DryRun] Would POST $target to release inference memory."
        return
    }
    try {
        $resp = Invoke-RestMethod -Method Post -Uri $target -TimeoutSec 30 -ErrorAction Stop
        Write-Output "Inference model unloaded via the configured lifecycle endpoint (the inference server keeps running)."
    } catch {
        Write-Warning "Inference unload failed: $_. Global pause state remains active. Recovery: retry /pause after workers idle, or release memory through the inference server's own lifecycle API; the server keeps running."
    }
} finally {
    if ($stream) { $stream.Dispose() }
}
