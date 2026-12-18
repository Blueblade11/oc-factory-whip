<#
.SYNOPSIS
  Global factory resume (T030 / issue #82). Only clears a deliberate pause.
#>
param(
    [string]$StatePath,
    [string]$Registry,
    [string]$BasaltUrl = 'http://127.0.0.1:8080',
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# Install root: live install = parent of tools/; module source checkout =
# <repo>/modules/factory-tools/tools -> <repo> (the orchestration/ marker decides).
$engineDir = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $engineDir 'orchestration'))) {
    $engineDir = Split-Path -Parent (Split-Path -Parent $engineDir)
}
if (-not $StatePath) { $StatePath = Join-Path $engineDir 'orchestration\state\global-pause.json' }
$lockDir = Split-Path -Parent $StatePath
if (-not (Test-Path $lockDir)) { New-Item -ItemType Directory -Force -Path $lockDir | Out-Null }
$lockPath = Join-Path $lockDir 'global-pause.lock'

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
    if (Test-Path -LiteralPath $StatePath) {
        try { $raw = Get-Content -LiteralPath $StatePath -Raw -ErrorAction Stop; if (-not $raw.Trim()) { throw 'empty' }; $st = $raw | ConvertFrom-Json -ErrorAction Stop } catch {
            throw "Global pause state unreadable at '$StatePath': $($_.Exception.Message). Recovery: inspect/repair. Fail-safe: not resuming."
        }
    } else { $st = $null }

    if (-not $st -or -not [bool]$st.paused) {
        Write-Output "Factory is not globally paused. No changes made."
        return
    }

    $obj = [ordered]@{
        paused = $false
        clearedAt = (Get-Date).ToUniversalTime().ToString('o')
    }
    $tmp = "$StatePath.tmp-$([Guid]::NewGuid().ToString('N'))"
    $obj | ConvertTo-Json -Depth 5 | Set-Content -Path $tmp -Encoding utf8
    if (Test-Path -LiteralPath $StatePath) { Remove-Item -LiteralPath $StatePath -Force }
    Move-Item -LiteralPath $tmp -Destination $StatePath -Force
    Write-Output "Global pause CLEARED."

    if ($DryRun) {
        Write-Output "[DryRun] Would restore inference via $BasaltUrl/v1/load."
        return
    }
    try {
        $resp = Invoke-RestMethod -Method Post -Uri "$BasaltUrl/v1/load" -TimeoutSec 60 -ErrorAction Stop
        Write-Output "Inference availability restored via Basalt lifecycle (auto-load also applies on first request)."
    } catch {
        Write-Warning "Model load call failed: $_. Inference may auto-load on first request; state cleared."
    }

    Write-Output "Reconcile persisted task state/checkpoints before dispatch resumes (run harness reap/sync as needed)."
} finally {
    if ($stream) { $stream.Dispose() }
}