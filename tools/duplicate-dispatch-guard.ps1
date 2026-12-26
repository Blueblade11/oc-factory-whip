#Requires -Version 5.1
<#
.SYNOPSIS
    D-224 duplicate-dispatch guard (T548 / #513 split 3/3). Refusal-only,
    coupled to the real agent-budget slot manager (tools/agent-budget.ps1).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$TaskId,
    [string]$Owner = 'worker',
    [string]$SessionId = '',
    [string]$StatePath = 'tools/dispatch-inflight.json',
    [string]$BudgetStatePath = '',
    [string]$GateVerdictFixture = '',
    [switch]$Release,
    [switch]$Status,
    [int]$TtlSec = 600
)
$ErrorActionPreference = 'Stop'

$abShim = Join-Path $PSScriptRoot 'agent-budget.ps1'
if (-not (Test-Path -LiteralPath $abShim)) { Write-Error "agent-budget shim not found: $abShim"; exit 2 }
$psExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }

function Invoke-Budget([string[]]$Arguments) {
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$abShim) + $Arguments
    if ($BudgetStatePath) { $argList += @('-StatePath',$BudgetStatePath) }
    if ($GateVerdictFixture) { $argList += @('-GateVerdictFixture',$GateVerdictFixture) }
    $o = [System.IO.Path]::GetTempFileName(); $e = [System.IO.Path]::GetTempFileName()
    try {
        $proc = Start-Process -FilePath $psExe -ArgumentList $argList -Wait -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e
        $outRaw = Get-Content -LiteralPath $o -Raw -ErrorAction SilentlyContinue
        $errRaw = Get-Content -LiteralPath $e -Raw -ErrorAction SilentlyContinue
    } finally { Remove-Item -LiteralPath $o,$e -Force -ErrorAction SilentlyContinue }
    $oVal = ''; if ($outRaw) { $oVal = ([string]$outRaw).Trim() }
    $eVal = ''; if ($errRaw) { $eVal = ([string]$errRaw).Trim() }
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Out = $oVal; Err = $eVal }
}

function Read-Registry([string]$p) {
    if (Test-Path -LiteralPath $p) { try { return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) } catch { return $null } }
    return $null
}
function Write-Registry([string]$p, $obj) {
    $dir = Split-Path -Parent $p
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $json = ($obj | ConvertTo-Json -Depth 8)
    $tmpReg = "$p.tmp.$PID"
    [System.IO.File]::WriteAllText($tmpReg, $json, (New-Object System.Text.UTF8Encoding($false)))
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
    Move-Item -LiteralPath $tmpReg -Destination $p -Force
}

# Per-task lock serializes concurrent guard invocations
$lockPath = "$StatePath.$($TaskId -replace '[^A-Za-z0-9_-]','_').lock"
$lockDir = Split-Path -Parent $lockPath
if ($lockDir -and -not (Test-Path -LiteralPath $lockDir)) { New-Item -ItemType Directory -Path $lockDir -Force | Out-Null }
$lockFile = $null; $deadline = (Get-Date).AddSeconds(30)
while ($true) {
    try { $lockFile = [System.IO.File]::Open($lockPath,[System.IO.FileMode]::OpenOrCreate,[System.IO.FileAccess]::ReadWrite,[System.IO.FileShare]::None); break }
    catch { if ((Get-Date) -ge $deadline) { Write-Error "guard lock timeout: $lockPath"; exit 2 }; Start-Sleep -Milliseconds 25 }
}
try {
    $state = Read-Registry $StatePath
    if ($null -eq $state) { $state = [pscustomobject]@{ inFlight = @() } }
    $inFlight = @(); if ($state.inFlight) { $inFlight = @($state.inFlight) }
    # Normalize PowerShell 5.1 serialised DateTimeOffset values to ISO-8601 UTC
    foreach ($e in @($inFlight)) {
        if ($null -ne $e.timestamp -and $e.timestamp -is [datetime]) {
            $e.timestamp = $e.timestamp.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ',[System.Globalization.CultureInfo]::InvariantCulture)
        } elseif ($null -ne $e.timestamp -and ([string]$e.timestamp) -notmatch '^\d{4}-\d{2}-\d{2}T') {
            $e.timestamp = ([DateTimeOffset]::Parse([string]$e.timestamp)).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ',[System.Globalization.CultureInfo]::InvariantCulture)
        }
    }
    $now = [DateTimeOffset]::UtcNow

    # TTL / stale expiry: prune entries older than TtlSec, reap real budget slots
    $kept = [System.Collections.Generic.List[object]]::new()
    $expired = [System.Collections.Generic.List[object]]::new()
    foreach ($e in @($inFlight)) {
        $bad = $false
        try {
            $rawTs = [string]$e.timestamp
            if ($rawTs -match '^\d{4}-\d{2}-\d{2}T') {
                $ts = [DateTimeOffset]::Parse($rawTs, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
            } else {
                $ts = [DateTimeOffset]::Parse($rawTs) # PowerShell-writer fallback
            }
            $age = [Math]::Abs(($now - $ts).TotalSeconds)
            if ($age -gt $TtlSec) { $bad = $true }
        } catch { $bad = $true }
        if ($bad) { $expired.Add($e) } else { $kept.Add($e) }
    }
    # Cross-check liveness against real agent-budget slots: an entry whose slot
    # was released/reaped externally is stale, not in-flight. TTL still governs
    # registry entry age.
    if ($kept.Count -gt 0) {
        $liveStatus = Invoke-Budget -Arguments @('-Status')
        if ($liveStatus.ExitCode -eq 0 -and $liveStatus.Out) {
            try {
                $liveIds = @{}
                foreach ($s in @(($liveStatus.Out | ConvertFrom-Json).slots)) { if ($s -and $s.slot_id) { $liveIds[[string]$s.slot_id] = $true } }
                $alive = [System.Collections.Generic.List[object]]::new()
                foreach ($e in @($kept.ToArray())) {
                    if ($e.slotId -and -not $liveIds.ContainsKey([string]$e.slotId)) { $expired.Add($e) }
                    else { $alive.Add($e) }
                }
                $kept = $alive
            } catch {}
        }
    }
    $keptArr = @($kept.ToArray())
    if ($expired.Count -gt 0) {
        Invoke-Budget -Arguments @('-Reap') | Out-Null
        $inFlight = $keptArr; $state.inFlight = $keptArr
        Write-Registry $StatePath $state
    }

    if ($Status) {
        $budget = Invoke-Budget -Arguments @('-Status')
        Write-Output ([pscustomobject]@{ task_id=$TaskId; in_flight=@($inFlight | Where-Object { $_.taskId -eq $TaskId }).Count; expired_pruned=$($expired.Count); budget_state=($budget.Out | ConvertFrom-Json) } | ConvertTo-Json -Depth 8)
        exit 0
    }

    if ($Release) {
        foreach ($e in @($inFlight | Where-Object { $_.taskId -eq $TaskId -and $_.owner -eq $Owner })) {
            if ($e.slotId) { Invoke-Budget -Arguments @('-Release','-Slot',[string]$e.slotId) | Out-Null }
        }
        $relStatus = Invoke-Budget -Arguments @('-Status')
        if ($relStatus.ExitCode -eq 0 -and $relStatus.Out) {
            try {
                foreach ($s in @(($relStatus.Out | ConvertFrom-Json).slots)) {
                    if ($s -and $s.task_id -eq $TaskId -and $s.slot_id) { Invoke-Budget -Arguments @('-Release','-Slot',[string]$s.slot_id) | Out-Null }
                }
            } catch {}
        }
        $inFlight = @($inFlight | Where-Object { -not ($_.taskId -eq $TaskId -and $_.owner -eq $Owner) })
        $state.inFlight = @($inFlight)
        Write-Registry $StatePath $state
        Write-Host "released:$TaskId"; exit 0
    }

    # Duplicate check against in-flight registry
    $existing = @($inFlight | Where-Object { $_.taskId -eq $TaskId -and $_.owner -eq $Owner })
    if ($existing.Count -gt 0) {
        Write-Host "duplicate dispatch refused: task $TaskId already in-flight (session $($existing[0].sessionId), slot $($existing[0].slotId))"
        exit 2
    }

    # Acquire real agent-budget slot BEFORE recording in-flight
    $acq = Invoke-Budget -Arguments @('-Acquire','-Kind','top-level','-Owner',$Owner,'-TaskId',$TaskId)
    if ($acq.ExitCode -ne 0 -or -not $acq.Out) { Write-Host "duplicate-dispatch guard: budget acquire denied: $($acq.Err)"; exit 2 }
    if (-not $SessionId) { $SessionId = 'pending' }
    $entry = [pscustomobject]@{ taskId=$TaskId; owner=$Owner; sessionId=$SessionId; slotId=$acq.Out; timestamp=$now.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ',[System.Globalization.CultureInfo]::InvariantCulture) }
    $inFlight = @($inFlight + $entry); $state.inFlight = @($inFlight)
    Write-Registry $StatePath $state
    Write-Host "allowed:$TaskId slot=$($acq.Out)"; exit 0
} finally {
    if ($lockFile) { $lockFile.Close(); $lockFile.Dispose() }
}
