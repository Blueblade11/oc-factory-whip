<#
.SYNOPSIS
  Global factory resume (T030 / issue #82). Only clears a deliberate pause.

.DESCRIPTION
  Provider-agnostic lifecycle contract: clearing the pause state is the
  factory contract; restoring inference availability is an OPTIONAL inference
  lifecycle endpoint supplied by the host. No endpoint, port or provider is
  assumed or configured by default - when no endpoint is supplied the pause
  state is still cleared and no HTTP request is made. Host identity enters
  only via the caller: -ServiceUrl (base URL) plus -LoadPath, or a full
  -LoadUri.
#>
param(
    [string]$StatePath,
    [string]$Registry,
    # Optional inference lifecycle endpoint (host-supplied; no default).
    [string]$ServiceUrl,
    [string]$LoadPath = '/v1/load',
    # Full load URI; when set it wins over -ServiceUrl/-LoadPath.
    [string]$LoadUri,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# Resolve the optional load target: an explicit full URI wins, otherwise a
# host-supplied base URL is combined with the (overridable) lifecycle path.
$target = $LoadUri
if (-not $target -and $ServiceUrl) {
    $target = $ServiceUrl.TrimEnd('/') + '/' + $LoadPath.TrimStart('/')
}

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

    if (-not $target) {
        Write-Output "No inference lifecycle endpoint configured (-ServiceUrl or -LoadUri); inference reload skipped."
        Write-Output "Reconcile persisted task state/checkpoints before dispatch resumes (run harness reap/sync as needed)."
        return
    }
    if ($DryRun) {
        Write-Output "[DryRun] Would POST $target to restore inference."
        return
    }
    try {
        $resp = Invoke-RestMethod -Method Post -Uri $target -TimeoutSec 60 -ErrorAction Stop
        Write-Output "Inference availability restored via the configured lifecycle endpoint (servers may also auto-load on first request)."
    } catch {
        Write-Warning "Inference load call failed: $_. Inference may auto-load on first request; state cleared."
    }

    Write-Output "Reconcile persisted task state/checkpoints before dispatch resumes (run harness reap/sync as needed)."
} finally {
    if ($stream) { $stream.Dispose() }
}
