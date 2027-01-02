#Requires -Version 7.0
<#
.SYNOPSIS
    Idempotent install/start for the Phase 1 llama-swap router (issue #53, board PH3).

.DESCRIPTION
    Machine-local installer for the llama-swap "hold + direct proxy" integration
    (see docs/workflow/llama-swap-integration.md). Steps, in order:

      1. Sync the four verified artefacts (swap.yaml, basalt-hold.ps1, sampler.ps1,
         conn-sampler.ps1) from this repo directory into the runtime directory,
         byte-identical (SHA256-compared; copied only when missing or different).
      2. Validate the config:  llama-swap.exe -config swap.yaml -validate
      3. Start llama-swap on 127.0.0.1:8090 ONLY if nothing is listening there yet
         (idempotent re-run); the PID is recorded in llama-swap.pid.
      4. Health-gate on http://127.0.0.1:8090/health until 200 or timeout.

    Safety: never kills anything, never stops existing processes, never registers
    autostart/services. If the health gate times out the process is LEFT RUNNING
    and reported (exit 2) - the operator decides; this script will not kill it.

    Requires: llama-swap.exe already present in the runtime directory (the script
    does not download or install anything).

.PARAMETER RuntimeDir
    Runtime directory holding llama-swap.exe and the live swap.yaml.
    Default: $env:USERPROFILE\llama-swap

.PARAMETER Listen
    Listen address for llama-swap. Default: 127.0.0.1:8090
    (the default 0.0.0.0:8080 would collide with Basalt-Ada).

.PARAMETER HealthTimeoutSec
    Seconds to wait for the :8090/health gate after starting. Default: 30

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File start-llama-swap.ps1
#>
[CmdletBinding()]
param(
    [string]$RuntimeDir = "$env:USERPROFILE\llama-swap",
    [string]$Listen = '127.0.0.1:8090',
    [int]$HealthTimeoutSec = 30
)

$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
$pqPath = $null
$pqDir = $PSScriptRoot
for ($i = 0; $i -lt 8 -and $pqDir; $i++) {
    foreach ($cand in @((Join-Path $pqDir 'process-quoting.ps1'), (Join-Path $pqDir 'tools\process-quoting.ps1'))) {
        if (Test-Path -LiteralPath $cand -PathType Leaf) { $pqPath = $cand; break }
    }
    if ($pqPath) { break }
    $pqDir = Split-Path -Parent $pqDir
}
if (-not $pqPath) { throw 'T1005: shared helper process-quoting.ps1 not found' }
. $pqPath

$ArtefactNames = @('swap.yaml', 'basalt-hold.ps1', 'sampler.ps1', 'conn-sampler.ps1')
$LogFile = Join-Path $RuntimeDir 'phase1-start.log'

function Write-Log([string]$Message) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    if (Test-Path $RuntimeDir) { Add-Content -LiteralPath $LogFile -Value $line }
}

function Test-PortListening([int]$Port) {
    $null -ne (Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
}

function Get-ListenerProcess([int]$Port) {
    $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -eq $conn) { return $null }
    Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
}

# --- parse listen address ---------------------------------------------------
if ($Listen -notmatch '^(?<host>[^:]+):(?<port>\d+)$') {
    Write-Error "Unrecognised -listen value: $Listen (expected host:port, e.g. 127.0.0.1:8090)"
    exit 1
}
$listenHost = $Matches['host']
$listenPort = [int]$Matches['port']
$healthUrl = "http://${listenHost}:${listenPort}/health"
$configPath = Join-Path $RuntimeDir 'swap.yaml'
$exePath = Join-Path $RuntimeDir 'llama-swap.exe'
$pidFile = Join-Path $RuntimeDir 'llama-swap.pid'

if (-not (Test-Path -LiteralPath $exePath)) {
    Write-Error "llama-swap.exe not found at $exePath. This script never downloads or installs binaries; place the verified exe in the runtime directory first."
    exit 1
}
if (-not (Test-Path -LiteralPath $RuntimeDir)) {
    Write-Error "Runtime directory not found: $RuntimeDir"
    exit 1
}

# --- 1. sync verified artefacts (byte-identical, hash-compared) --------------
Write-Log "== phase 1 llama-swap install/start (runtime: $RuntimeDir) =="
$sourceDir = $PSScriptRoot
foreach ($name in $ArtefactNames) {
    $src = Join-Path $sourceDir $name
    $dst = Join-Path $RuntimeDir $name
    if (-not (Test-Path -LiteralPath $src)) {
        Write-Error "Repo artefact missing: $src"
        exit 1
    }
    $srcHash = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash
    $dstHash = $null
    if (Test-Path -LiteralPath $dst) { $dstHash = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash }
    if ($srcHash -eq $dstHash) {
        Write-Log "artefact OK (hash match): $name"
    } else {
        Copy-Item -LiteralPath $src -Destination $dst -Force
        $newHash = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash
        if ($newHash -ne $srcHash) {
            Write-Error "Hash mismatch after copying $name (source $srcHash, dest $newHash)"
            exit 1
        }
        Write-Log "artefact synced: $name (SHA256 $srcHash)"
    }
}

# --- 2. validate config ------------------------------------------------------
Write-Log "validating config: llama-swap.exe -config `"$configPath`" -validate"
$validateOut = & $exePath -config $configPath -validate 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Error "Config validation FAILED (exit $LASTEXITCODE):`n$($validateOut | Out-String)"
    exit 1
}
Write-Log "config validation OK: $($validateOut | Out-String)".Trim()

# --- 3. start only if nothing listens on the port ----------------------------
if (Test-PortListening $listenPort) {
    $owner = Get-ListenerProcess $listenPort
    if ($null -eq $owner -or $owner.ProcessName -ne 'llama-swap') {
        Write-Error "Port ${listenPort} is already listening, owned by '$($owner.ProcessName)' (PID $($owner.Id)) - not llama-swap. Refusing to proceed; nothing was killed."
        exit 1
    }
    Write-Log "llama-swap already listening on ${Listen} (PID $($owner.Id)) - skipping start (idempotent)"
} else {
    Write-Log "starting llama-swap on ${Listen} ..."
    $proc = Start-QuotedProcess -FilePath $exePath `
        -ArgumentList @('-config', $configPath, '-listen', $Listen) `
        -WorkingDirectory $RuntimeDir -PassThru
    Set-Content -LiteralPath $pidFile -Value $proc.Id -Encoding ascii
    Write-Log "started llama-swap (PID $($proc.Id)); PID recorded in $pidFile"
}

# --- 4. health gate ----------------------------------------------------------
Write-Log "health-gating $healthUrl (timeout ${HealthTimeoutSec}s) ..."
$deadline = (Get-Date).AddSeconds($HealthTimeoutSec)
$healthy = $false
while ((Get-Date) -lt $deadline) {
    try {
        $resp = Invoke-WebRequest -Uri $healthUrl -UseBasicParsing -TimeoutSec 5
        if ($resp.StatusCode -eq 200) { $healthy = $true; break }
    } catch { }
    Start-Sleep -Milliseconds 500
}
if (-not $healthy) {
    Write-Error "Health gate FAILED: $healthUrl did not return 200 within ${HealthTimeoutSec}s. The process was NOT killed - inspect $RuntimeDir and stop manually with stop-llama-swap.ps1 if needed."
    exit 2
}

Write-Log "SUCCESS: llama-swap router healthy on ${Listen} (client-facing endpoint)."
Write-Log "Recovery path if needed: stop-llama-swap.ps1 (stops llama-swap only, then verifies Basalt :8080 direct health)."
exit 0