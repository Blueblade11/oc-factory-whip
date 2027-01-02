#Requires -Version 5.1
<#
.SYNOPSIS
    Zero-token watcher for dispatch-gate.ps1 (oc-factory-whip #795).

.DESCRIPTION
    Runs the host-load dispatch gate on an interval with NO model/LLM in the
    loop, so an orchestrator session can wait for admission without spending
    tokens on repeated gate checks. Tracks the previous verdict in a machine-
    local state file and, on a HOLD->(GO|GO-SINGLE) transition, optionally
    invokes a callback (script path) and/or exits so a caller can react.

    In -Loop mode (default) it polls until a GO transition, then exits 0.
    In -Once mode it performs a single sample and exits 0 on GO / 2 on HOLD,
    printing the gate's first line - suitable for external schedulers that
    only want to act on exit code (zero tokens, zero waste).

    Advisory only: this script never kills processes and never mutates
    harness state. It is a thin loop around dispatch-gate.ps1.

.PARAMETER GatePath
    Path to dispatch-gate.ps1. Defaults to dispatch-gate.ps1 next to this script.

.PARAMETER IntervalSec
    Seconds between samples in -Loop mode (default 60).

.PARAMETER MaxMinutes
    Hard stop after N minutes (0 = no limit; default 0).

.PARAMETER Once
    Single sample, no loop. Exit 0 = GO (or transition to GO), 2 = still HOLD.

.PARAMETER OnGoScript
    Optional path to a .ps1 invoked once on the HOLD->GO transition (before
    exiting in -Loop mode). Receives the gate result line on stdin.

.PARAMETER StatePath
    Machine-local state file for the previous verdict (default: alongside the
    gate's dispatch-gate-state.json, named dispatch-gate-watch-state.json).

.PARAMETER GateArgs
    Extra arguments passed through to dispatch-gate.ps1 as a raw argument
    string, e.g. -GateArgs '-ChildKind godot -ThrashFreeMB 1024'.

.EXAMPLE
    # Foreground wait (blocks the calling shell, zero tokens):
    pwsh -File tools\dispatch-gate-watch.ps1 -IntervalSec 45 -MaxMinutes 30

    # Scheduler wiring (external cron / automation, one sample per tick):
    pwsh -File tools\dispatch-gate-watch.ps1 -Once
#>
[CmdletBinding()]
param(
    [string]$GatePath = '',
    [int]$IntervalSec = 60,
    [int]$MaxMinutes = 0,
    [switch]$Once,
    [string]$OnGoScript = '',
    [string]$StatePath = '',
    [string]$GateArgs = '',
    # T1393/#1387: board scope for the gate (the board being mutated). Forwarded to dispatch-gate.ps1.
    [string]$Project = ''
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if (-not $GatePath) {
    $GatePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'tools\dispatch-gate.ps1'
    if (-not (Test-Path $GatePath)) { $GatePath = Join-Path $PSScriptRoot 'dispatch-gate.ps1' }
}
if (-not (Test-Path $GatePath)) { throw "dispatch-gate.ps1 not found at '$GatePath'" }

if (-not $StatePath) {
    # Prefer the gate's own state dir (tools-local, machine-local, gitignored by convention)
    $StatePath = Join-Path (Split-Path -Parent $GatePath) 'dispatch-gate-watch-state.json'
}

function Read-PrevVerdict {
    param([string]$Path)
    if (Test-Path $Path) {
        try {
            $j = Get-Content $Path -Raw | ConvertFrom-Json
            return [string]$j.lastVerdict
        } catch { return '' }
    }
    return ''
}

function Write-PrevVerdict {
    param([string]$Path, [string]$Verdict, [string]$Line)
    try {
        @{ lastVerdict = $Verdict; lastLine = $Line; at = (Get-Date).ToUniversalTime().ToString('o') } |
            ConvertTo-Json -Compress | Set-Content -Path $Path -Encoding utf8
    } catch {
        Write-Warning ("watch-state write failed: " + $_.Exception.Message)
    }
}

$deadline = if ($MaxMinutes -gt 0) { (Get-Date).AddMinutes($MaxMinutes) } else { $null }
$prev = Read-PrevVerdict -Path $StatePath
$run = 0

while ($true) {
    $run++
    $line = ''
    $verdict = 'HOLD'
    try {
        $gateInvokeArgs = $GateArgs
        if (-not [string]::IsNullOrWhiteSpace($Project)) {
            $gateInvokeArgs = ("-Project '" + ($Project -replace "'", "''") + "' " + $gateInvokeArgs).Trim()
        }
        $out = & pwsh -NoProfile -Command ("& '" + $GatePath + "' " + $gateInvokeArgs)
        $exit = $LASTEXITCODE
        $line = [string](@($out) | Select-Object -First 1)
        $verdict = if ($exit -eq 0) { 'GO' } else { 'HOLD' }
    } catch {
        $line = "[WATCH-ERROR] " + $_.Exception.Message
        $verdict = 'ERROR'
    }

    $transition = ($prev -ne 'GO' -and $verdict -eq 'GO')
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Write-Output ("[watch run=$run prev=$prev verdict=$verdict transition=$transition] " + $line)

    if ($transition) {
        Write-PrevVerdict -Path $StatePath -Verdict $verdict -Line $line
        if ($OnGoScript -and (Test-Path $OnGoScript)) {
            try {
                $line | & $OnGoScript
            } catch {
                Write-Warning ("OnGoScript failed: " + $_.Exception.Message)
            }
        }
        if (-not $Once) { exit 0 }
    } elseif ($verdict -ne 'ERROR') {
        Write-PrevVerdict -Path $StatePath -Verdict $verdict -Line $line
    }

    if ($Once) { if ($verdict -eq 'GO') { exit 0 } else { exit 2 } }
    if ($deadline -and (Get-Date) -gt $deadline) {
        Write-Output "[watch] MaxMinutes reached; exiting (last verdict=$verdict)"
        exit 3
    }
    Start-Sleep -Seconds ([Math]::Max(5, $IntervalSec))
}
