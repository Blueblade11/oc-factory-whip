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
            pausedAt = (Get-Date).ToUniversalTime().ToString('o')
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
