#Requires -Version 5.1
<#
.SYNOPSIS
    Stop/recovery for the Phase 1 llama-swap router (issue #53, board PH3).

.DESCRIPTION
    Stops ONLY the llama-swap router process, then verifies that Basalt-Ada is
    healthy on its direct endpoint (http://127.0.0.1:8080/health) - the recovery
    path documented in docs/workflow/llama-swap-integration.md.

    PID resolution (in order):
      1. The PID file written by start-llama-swap.ps1 (llama-swap.pid), validated
         against the live process name.
      2. The process listening on 127.0.0.1:8090, validated against the process
         name 'llama-swap'.
    If neither resolves to a llama-swap process, the script aborts without
    touching anything. It NEVER kills any other process (Basalt-Ada, llama-server
    children, etc. are out of scope), and never registers/unregisters services.

    After the stop, Basalt-Ada direct health is polled; a non-healthy Basalt is
    reported as a failed recovery (exit 1). If a model was resident behind the
    router, unload it via the Basalt-Ada API (POST /v1/unload) if desired - that
    is a Basalt-side operation, not performed by this script.

.PARAMETER RuntimeDir
    Runtime directory (holds llama-swap.pid). Default: $env:USERPROFILE\llama-swap

.PARAMETER Port
    Router port to cross-check when no PID file exists. Default: 8090

.PARAMETER BasaltHealthUrl
    Basalt-Ada direct health endpoint. Default: http://127.0.0.1:8080/health

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File stop-llama-swap.ps1
#>
[CmdletBinding()]
param(
    [string]$RuntimeDir = "$env:USERPROFILE\llama-swap",
    [int]$Port = 8090,
    [string]$BasaltHealthUrl = 'http://127.0.0.1:8080/health',
    [int]$StopTimeoutSec = 20,
    [int]$HealthTimeoutSec = 15
)

$ErrorActionPreference = 'Stop'

$LogFile = Join-Path $RuntimeDir 'phase1-stop.log'
$pidFile = Join-Path $RuntimeDir 'llama-swap.pid'

function Write-Log([string]$Message) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Host $line
    if (Test-Path $RuntimeDir) { Add-Content -LiteralPath $LogFile -Value $line }
}

# --- resolve the llama-swap PID (never anything else) ------------------------
$target = $null
if (Test-Path -LiteralPath $pidFile) {
    $pidText = (Get-Content -LiteralPath $pidFile -Raw).Trim()
    $pidValue = 0
    if ([int]::TryParse($pidText, [ref]$pidValue)) {
        $proc = Get-Process -Id $pidValue -ErrorAction SilentlyContinue
        if ($null -ne $proc -and $proc.ProcessName -eq 'llama-swap') { $target = $proc }
        elseif ($null -ne $proc) {
            Write-Error "PID file names PID $pidValue but that process is '$($proc.ProcessName)', not llama-swap. Refusing to stop it."
            exit 1
        }
        else { Write-Log "PID file is stale (PID $pidValue not running); falling back to port lookup" }
    }
}
if ($null -eq $target) {
    $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($null -ne $conn) {
        $proc = Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
        if ($null -ne $proc -and $proc.ProcessName -eq 'llama-swap') { $target = $proc }
        else {
            Write-Error "Port $Port is owned by '$($proc.ProcessName)' (PID $($proc.Id)), not llama-swap. Refusing to proceed; nothing was killed."
            exit 1
        }
    }
}

if ($null -eq $target) {
    Write-Log "llama-swap is not running (no PID file match, nothing listening on $Port). Skipping stop."
} else {
    Write-Log "stopping llama-swap (PID $($target.Id)) - the ONLY process this script may stop"
    Stop-Process -Id $target.Id
    $deadline = (Get-Date).AddSeconds($StopTimeoutSec)
    $gone = $false
    while ((Get-Date) -lt $deadline) {
        if ($null -eq (Get-Process -Id $target.Id -ErrorAction SilentlyContinue)) { $gone = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if (-not $gone) {
        Write-Error "llama-swap (PID $($target.Id)) did not exit within ${StopTimeoutSec}s. NOT escalating to a force-kill - investigate manually."
        exit 1
    }
    Write-Log "llama-swap exited cleanly"
    if (Test-Path -LiteralPath $pidFile) { Remove-Item -LiteralPath $pidFile -Force }
}

# --- verify Basalt-Ada direct health (recovery check) -------------------------
Write-Log "verifying Basalt-Ada direct health: $BasaltHealthUrl (timeout ${HealthTimeoutSec}s)"
$deadline = (Get-Date).AddSeconds($HealthTimeoutSec)
$healthy = $false
while ((Get-Date) -lt $deadline) {
    try {
        $resp = Invoke-WebRequest -Uri $BasaltHealthUrl -UseBasicParsing -TimeoutSec 5
        if ($resp.StatusCode -eq 200) { $healthy = $true; break }
    } catch { }
    Start-Sleep -Milliseconds 500
}
if (-not $healthy) {
    Write-Error "RECOVERY INCOMPLETE: Basalt-Ada direct health ($BasaltHealthUrl) did not return 200 within ${HealthTimeoutSec}s. Check the Basalt-Ada server state; clients must stay on the direct endpoint until it recovers."
    exit 1
}

Write-Log "SUCCESS: router stopped; Basalt-Ada healthy on its direct endpoint (:8080)."
exit 0