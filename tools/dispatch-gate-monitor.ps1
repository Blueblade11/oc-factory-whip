#Requires -Version 5.1
<#
.SYNOPSIS
    Dispatch-gate monitor: polls gate state and emits wake/notification events (T543 / #711).
#>
[CmdletBinding()]
param(
    [int]$PollIntervalSec = 60,
    [int]$IdleHoldThresholdSec = 300,
    [string]$StatePath = '',
    [string]$GateScript = '',
    [string]$GateStatePath = '',
    [switch]$Once,
    [switch]$DryRun,
    [switch]$Json,
    # T1393/#1387: board scope forwarded to dispatch-gate.ps1
    [string]$Project = ''
)
$ErrorActionPreference = 'Stop'
if ($PollIntervalSec -lt 1) { throw '-PollIntervalSec must be >= 1' }
if ($IdleHoldThresholdSec -lt 1) { throw '-IdleHoldThresholdSec must be >= 1' }
$root = $PSScriptRoot
if (-not $GateScript) { $GateScript = Join-Path $root 'dispatch-gate.ps1' }
if (-not $StatePath) { $StatePath = Join-Path $root '..\.harness\dispatch-gate-monitor.json' }
if (-not $GateStatePath) { $GateStatePath = Join-Path $root 'dispatch-gate-state.json' }

function Read-GateState {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Invoke-GateProbe {
    param([string]$ScriptPath, [string]$Project = '')
    try {
        $gateProbeArgs = @('-NoProfile','-File',$ScriptPath,'-Json')
        if (-not [string]::IsNullOrWhiteSpace($Project)) { $gateProbeArgs += @('-Project', $Project) }
        $out = (& pwsh @gateProbeArgs 2>&1 | Out-String)
        $code = $LASTEXITCODE
        $parsed = $null
        try { $parsed = $out.Trim() | ConvertFrom-Json } catch {}
        return [ordered]@{ exitCode = $code; parsed = $parsed; raw = $out }
    } catch {
        return [ordered]@{ exitCode = 1; parsed = $null; raw = $_.Exception.Message }
    }
}

# Load prior monitor state
$prior = $null
if (Test-Path -LiteralPath $StatePath) {
    try { $prior = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } catch { $prior = $null }
}
$prevVerdict = if ($prior) { [string]$prior.lastVerdict } else { '' }
$prevHoldStart = if ($prior -and $prior.holdStartedAt) { [datetime]$prior.holdStartedAt } else { $null }
$emitted = if ($prior -and $prior.emittedEvents) { @($prior.emittedEvents) } else { @() }

$probe = Invoke-GateProbe -ScriptPath $GateScript -Project $Project
$parsed = $probe.parsed
$verdict = if ($parsed -and $parsed.verdict) { [string]$parsed.verdict } else { 'UNKNOWN' }
# Fail closed: corrupt/unknown => HOLD-like (no false GO)
if ($probe.exitCode -ne 0 -and $verdict -ne 'GO') { $verdict = 'HOLD' }
if ($parsed -eq $null) { $verdict = 'HOLD' }

$now = [DateTimeOffset]::UtcNow
$events = @()
# HOLD->GO transition
if ($prevVerdict -eq 'HOLD' -and $verdict -eq 'GO') {
    $evt = [ordered]@{ type='wake'; from='HOLD'; to='GO'; at=$now.ToString('o') }
    if (-not $DryRun) { $events += $evt }
    else { $events += $evt }
}
# sustained-idle HOLD
$holdStarted = $prevHoldStart
if ($verdict -eq 'HOLD') {
    if ($holdStarted -eq $null) { $holdStarted = $now.UtcDateTime }
    $idleSec = ($now.UtcDateTime - $holdStarted).TotalSeconds
    if ($idleSec -ge $IdleHoldThresholdSec) {
        $key = "idlehold:$([int]($idleSec/$IdleHoldThresholdSec))"
        if ($emitted -notcontains $key) {
            $evt = [ordered]@{ type='notify'; reason='sustained-idle-hold'; idleSec=[int]$idleSec; at=$now.ToString('o'); dedupeKey=$key }
            $events += $evt
            $emitted += $key
        }
    }
} else {
    $holdStarted = $null
    $emitted = @()
}

$newState = [ordered]@{
    lastVerdict = $verdict
    lastPollAt = $now.ToString('o')
    holdStartedAt = if ($holdStarted) { $holdStarted.ToString('o') } else { $null }
    emittedEvents = $emitted
    events = $events
}
if (-not $DryRun) {
    $dir = Split-Path -Parent $StatePath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $newState | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $StatePath -Encoding UTF8
}
if ($Json) { Write-Output ($newState | ConvertTo-Json -Depth 8 -Compress) } else {
    foreach ($e in $events) { Write-Host ("[monitor] " + ($e | ConvertTo-Json -Compress)) }
    Write-Host "[monitor] verdict=$verdict"
}
exit 0