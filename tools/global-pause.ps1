<#
.SYNOPSIS
  Global factory pause (T030 / issue #82). Durable, shared across projects.
  Sets orchestration/state/global-pause.json, refuses new dispatch/claims,
  reports in-flight work, and unloads the production model only when idle.
#>
param(
    [string]$StatePath,
    [string]$Registry,
    [string]$Reason = '',
    [string]$BasaltUrl = 'http://127.0.0.1:8080',
    [switch]$DryRun,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

$engineDir = Split-Path -Parent $PSScriptRoot
if (-not $engineDir) { $engineDir = (Resolve-Path '.').Path }
# registry default
if (-not $Registry) { $Registry = Join-Path (Split-Path -Parent $PSScriptRoot) 'orchestration\state\projects.json' }
# hmm: PSScriptRoot is tools/, parent is repo root; orchestration/state is under repo
if (-not (Test-Path $Registry)) { $Registry = Join-Path $PSScriptRoot '..\orchestration\state\projects.json' }

if (-not $StatePath) { $StatePath = Join-Path (Split-Path -Parent $PSScriptRoot) 'orchestration\state\global-pause.json' }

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
    } else {
        $obj = [ordered]@{
            paused = $true
            pausedAt = (Get-Date).ToUniversalTime().ToString('o')
            reason = $Reason
        }
        $obj | ConvertTo-Json -Depth 5 | Set-Content -Path $StatePath -Encoding utf8
        Write-Output "Global pause ENABLED: $StatePath"
    }

    # reconcile active work
    $projects = @()
    if (Test-Path -LiteralPath $Registry) {
        try { $reg = Get-Content -LiteralPath $Registry -Raw | ConvertFrom-Json; $projects = @($reg.projects) } catch { Write-Warning "Registry unreadable: $_" }
    }
    $inFlight = @()
    foreach ($p in $projects) {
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

    # unload model
    if ($DryRun) {
        Write-Output "[DryRun] Would POST $BasaltUrl/v1/unload to release VRAM."
        return
    }
    try {
        $resp = Invoke-RestMethod -Method Post -Uri "$BasaltUrl/v1/unload" -TimeoutSec 30 -ErrorAction Stop
        Write-Output "Production model unloaded via Basalt lifecycle (llama-swap/Basalt remain running)."
    } catch {
        Write-Warning "Model unload failed: $_. Global pause state remains active; retry /pause or unload manually."
    }
} finally {
    if ($stream) { $stream.Dispose() }
}