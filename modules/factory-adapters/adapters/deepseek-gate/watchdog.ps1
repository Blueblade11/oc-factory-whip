<#
.SYNOPSIS
DeepSeek price-gate watchdog: start the local proxy only when it is down.

.DESCRIPTION
Checks the proxy health endpoint (/_gate/health) on the configured listen
host/port. If the proxy is healthy, exits 0 with no action. If it is down or
unreachable, invokes start-proxy.ps1 (same directory) to start it.

Designed for Windows Scheduled Task use (logon + periodic) via the
windowless launcher pattern:
  wscript.exe //B //NoLogo <repo>\tools\task-hidden-launcher.vbs `
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File `
    <repo>\tools\deepseek-gate\watchdog.ps1

start-proxy.ps1 already refuses double-starts and verifies process identity;
this watchdog does not stop or kill any process. It never touches Basalt-Ada
or any unrelated process.

Works on Windows PowerShell 5.1 and pwsh 7. UTF-8 BOM encoding (5.1 safety).

.EXAMPLE
.\watchdog.ps1
.EXAMPLE
.\watchdog.ps1 -ConfigPath C:\temp\gate-config.json
#>
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$PythonExe
)

$ErrorActionPreference = 'Stop'

$GateDir = $PSScriptRoot
if (-not $GateDir) { $GateDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $ConfigPath) { $ConfigPath = Join-Path $GateDir 'gate-config.json' }

$StartProxy = Join-Path $GateDir 'start-proxy.ps1'

function Fail([string]$Message) {
    [Console]::Error.WriteLine("deepseek-price-gate watchdog: $Message")
    exit 1
}

function Test-HealthOk([string]$Url) {
    # Prefer curl.exe (available on Windows 10+) to avoid .NET HttpWebRequest
    # hangs observed in PS5.1. Fall back to .NET with no proxy.
    try {
        $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
        if ($curl) {
            $prevEAP = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            $text = (& $curl.Source -s --max-time 2 --noproxy '*' $Url 2>$null | Out-String).Trim()
            $ErrorActionPreference = $prevEAP
            if ($LASTEXITCODE -eq 0 -and $text -match '"status"\s*:\s*"ok"') { return $true }
            return $false
        }
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = 'GET'
        $req.Timeout = 2000
        $req.ReadWriteTimeout = 2000
        $req.Proxy = $null
        $resp = $req.GetResponse()
        try {
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
            $body = $sr.ReadToEnd()
            $sr.Close()
        }
        finally {
            $resp.Close()
        }
        return ($body -match '"status"\s*:\s*"ok"')
    }
    catch {
        return $false
    }
}

if (-not (Test-Path -LiteralPath $StartProxy)) {
    Fail "start-proxy.ps1 not found at $StartProxy"
}

# --- resolve listen host/port from config (fail closed on bad config) --------
$listenHost = '127.0.0.1'
$listenPort = 8791
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Fail "config file not found: $ConfigPath"
}
$cfg = $null
try {
    $cfg = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $ConfigPath).Path) | ConvertFrom-Json
}
catch {
    Fail "cannot parse config $ConfigPath : $($_.Exception.Message)"
}
if ($null -eq $cfg -or $cfg -isnot [pscustomobject]) {
    Fail "config $ConfigPath must be a JSON object"
}
if ($cfg.listenHost) { $listenHost = [string]$cfg.listenHost }
$listenPortInt = 0
if ($null -eq $cfg.listenPort -or
    -not [int]::TryParse([string]$cfg.listenPort, [ref]$listenPortInt) -or
    $listenPortInt -lt 1 -or $listenPortInt -gt 65535) {
    Fail "config listenPort must be an integer 1-65535 (got: $($cfg.listenPort))"
}
$listenPort = $listenPortInt
$HealthUrl = "http://${listenHost}:$listenPort/_gate/health"

# --- health check (no-op when healthy) --------------------------------------
if (Test-HealthOk $HealthUrl) {
    Write-Output "deepseek-price-gate watchdog: proxy healthy at $HealthUrl; no action"
    exit 0
}

# --- proxy down: start it (start-proxy.ps1 handles double-start/identity) ----
Write-Output "deepseek-price-gate watchdog: proxy not healthy at $HealthUrl; starting..."

# Invoke start-proxy.ps1 as a child PowerShell process via direct command
# invocation (& exe -File ...), NOT Start-Process -NoNewWindow -Wait.
# Reason: Start-Process -NoNewWindow -Wait shares the console and can report a
# spurious exit code -1 (or destabilize the detached pythonw child) when the
# watchdog itself runs as a console process under Task Scheduler / powershell.exe.
# Direct invocation keeps console semantics normal, preserves start-proxy.ps1's
# explicit exit code via $LASTEXITCODE, and does NOT propagate start-proxy's
# `exit` into this watchdog process (unlike & script.ps1 dot-less invocation).
$psExe = $null
if ($PSVersionTable.PSEdition -eq 'Core') {
    $cmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($cmd) { $psExe = $cmd.Source }
}
if (-not $psExe) {
    $cmd = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if ($cmd) { $psExe = $cmd.Source }
}
if (-not $psExe) { Fail "no PowerShell executable found (pwsh.exe/powershell.exe)" }

$spArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $StartProxy, '-ConfigPath', $ConfigPath)
if ($PythonExe) { $spArgs += @('-PythonExe', $PythonExe) }

$global:LASTEXITCODE = 0
try {
    & $psExe @spArgs
    $rc = $LASTEXITCODE
}
catch {
    Fail "start-proxy.ps1 invocation threw: $($_.Exception.Message)"
}
if ($null -eq $rc) { $rc = 0 }
if ($rc -ne 0) {
    Fail "start-proxy.ps1 exited with code $rc"
}

# start-proxy.ps1 exits 0 only after its own health verification; trust that
# result but do a brief best-effort confirmation for clearer logs.
$healthyAfter = $false
for ($i = 0; $i -lt 5; $i++) {
    if (Test-HealthOk $HealthUrl) { $healthyAfter = $true; break }
    Start-Sleep -Milliseconds 300
}

if ($healthyAfter) {
    Write-Output "deepseek-price-gate watchdog: proxy started and healthy at $HealthUrl"
}
else {
    # start-proxy already reported success + health OK; do not fail closed here
    # on a transient post-check miss.
    Write-Output "deepseek-price-gate watchdog: start-proxy exited OK (health recheck inconclusive at $HealthUrl)"
}
exit 0