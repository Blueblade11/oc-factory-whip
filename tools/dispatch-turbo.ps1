#Requires -Version 7.0
<#
.SYNOPSIS
    Owner-controlled turbo toggle for the dispatch gate (T499 / #642).

.DESCRIPTION
    Persists a machine-local enable/disable flag in tools/dispatch-turbo.json.
    When enabled, tools/dispatch-gate.ps1 returns GO unconditionally (ignoring
    CPU%, wave trees/threads, memory pressure, sustained load and cooldown)
    with a visible [TURBO] banner. Intended for unattended overnight work when
    the owner does not care if the host is hammered.

    SAFETY: this toggle does NOT create a CPU busy-loop, does NOT bypass the
    agent-budget cap (20), does NOT terminate Basalt-Ada/opencode processes,
    and does NOT permit autonomous G7 merges. Work is still bounded by the
    task queue and agent budget; disable with -Disable when the owner returns.

.PARAMETER Enable / Disable / Status
    Mutate or inspect the toggle. At least one is required.

.PARAMETER Reason
    Optional free-text reason recorded with the toggle (default: 'overnight').

.PARAMETER PolicyPath
    Override the toggle JSON path (for hermetic tests).

.EXAMPLE
    pwsh tools/dispatch-turbo.ps1 -Enable -Reason 'sleeping'
    pwsh tools/dispatch-turbo.ps1 -Status
    pwsh tools/dispatch-turbo.ps1 -Disable
#>
[CmdletBinding()]
param(
    [switch]$Enable,
    [switch]$Disable,
    [switch]$Status,
    [string]$Reason = 'overnight high-throughput dispatch',
    [string]$PolicyPath = ''
)
$ErrorActionPreference = 'Stop'
if (-not $PolicyPath) { $PolicyPath = Join-Path $PSScriptRoot 'dispatch-turbo.json' }

function Read-TurboPolicy {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        return [ordered]@{ turbo_enabled = $false; reason = ''; set_at = $null }
    }
    try {
        $obj = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        if ($null -eq $obj -or -not ($obj.PSObject.Properties.Name -contains 'turbo_enabled')) {
            throw 'missing turbo_enabled field'
        }
        if ($obj.turbo_enabled -isnot [bool]) { throw 'turbo_enabled must be boolean' }
        return [ordered]@{
            turbo_enabled = [bool]$obj.turbo_enabled
            reason        = [string]$(if ($obj.PSObject.Properties.Name -contains 'reason') { $obj.reason } else { '' })
            set_at        = [string]$(if ($obj.PSObject.Properties.Name -contains 'set_at') { $obj.set_at } else { '' })
        }
    } catch {
        throw "dispatch-turbo policy is malformed ($Path); refusing to guess state: $($_.Exception.Message)"
    }
}

function Write-TurboPolicy {
    param([string]$Path, [bool]$Enabled, [string]$ReasonText)
    $state = [ordered]@{
        turbo_enabled = $Enabled
        reason        = $(if ($Enabled) { $ReasonText } else { '' })
        set_at        = (Get-Date).ToUniversalTime().ToString('o')
    }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $temp = "$Path.tmp.$PID"
    try {
        $json = $state | ConvertTo-Json -Depth 4
        [System.IO.File]::WriteAllText($temp, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
        $null = Get-Content -LiteralPath $temp -Raw | ConvertFrom-Json
        Move-Item -LiteralPath $temp -Destination $Path -Force
    } finally {
        if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
    }
    return $state
}

$modeCount = @($Enable, $Disable, $Status | Where-Object { $_ }).Count
if ($modeCount -ne 1) { throw 'Specify exactly one of -Enable, -Disable, -Status' }

if ($Status) {
    $s = Read-TurboPolicy -Path $PolicyPath
    $label = if ($s.turbo_enabled) { 'ENABLED' } else { 'DISABLED' }
    Write-Output "[dispatch-turbo] $label reason='$($s.reason)' set_at='$($s.set_at)' path='$PolicyPath'"
    exit 0
}

$newState = Write-TurboPolicy -Path $PolicyPath -Enabled ([bool]$Enable) -ReasonText $Reason
$label = if ($newState.turbo_enabled) { 'ENABLED' } else { 'DISABLED' }
if ($newState.turbo_enabled) {
    Write-Warning '[dispatch-turbo] TURBO ENABLED: dispatch gate HOLDs are bypassed; host CPU may be saturated. Use -Disable when done.'
}
Write-Output "[dispatch-turbo] $label reason='$($newState.reason)' set_at='$($newState.set_at)' path='$PolicyPath'"
exit 0
