<#
.SYNOPSIS
Start the local DeepSeek price-gate proxy hidden (pythonw.exe) and verify health.

.DESCRIPTION
Launches `pythonw.exe proxy.py --config <ConfigPath>` detached from the
console, writes the PID to <gate-dir>\logs\proxy.pid, then polls
/_gate/health on the configured listen host/port for up to 10 seconds.
If the proxy does not become healthy, the just-started process is stopped
(only after verifying its command line really is this directory's proxy.py)
and the script fails loudly (exit 1).

Refuses to start a second instance when the PID file already references a
live process whose command line contains proxy.py.

Works on Windows PowerShell 5.1 and pwsh 7. UTF-8 BOM encoding (5.1 safety).

.EXAMPLE
.\start-proxy.ps1
.EXAMPLE
.\start-proxy.ps1 -ConfigPath C:\temp\gate-config.json
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'gate-config.json'),
    [string]$PythonExe
)

$ErrorActionPreference = 'Stop'

$GateDir = $PSScriptRoot
$ProxyPy = Join-Path $GateDir 'proxy.py'
$LogDir = Join-Path $GateDir 'logs'
$PidFile = Join-Path $LogDir 'proxy.pid'

function Fail([string]$Message) {
    [Console]::Error.WriteLine("deepseek-price-gate start-proxy: $Message")
    exit 1
}

function Get-CommandLine([int]$ProcessId) {
    try {
        return (Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop).CommandLine
    }
    catch {
        return $null
    }
}

if (-not (Test-Path -LiteralPath $ProxyPy)) {
    Fail "proxy.py not found at $ProxyPy"
}
if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Fail "config file not found: $ConfigPath"
}

# --- read listen host/port from the config (fail closed on bad config) -------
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
$listenHost = $cfg.listenHost
$listenPort = $cfg.listenPort
if (-not $listenHost) { $listenHost = '127.0.0.1' }
# ConvertFrom-Json yields Int32 on Windows PowerShell 5.1 but Int64 on pwsh 7,
# so type-check via TryParse instead of -is [int] (issue #293).
$listenPortInt = 0
if ($null -eq $listenPort -or
    -not [int]::TryParse([string]$listenPort, [ref]$listenPortInt) -or
    $listenPortInt -lt 1 -or $listenPortInt -gt 65535) {
    Fail "config listenPort must be an integer 1-65535 (got: $listenPort)"
}
$listenPort = $listenPortInt
$HealthUrl = "http://${listenHost}:$listenPort/_gate/health"

# --- refuse to double-start ---------------------------------------------------
if (Test-Path -LiteralPath $PidFile) {
    $oldPid = 0
    $oldRaw = ''
    try { $oldRaw = (Get-Content -LiteralPath $PidFile -Raw) } catch { $oldRaw = '' }
    if ([int]::TryParse(($oldRaw | ForEach-Object { $_.Trim() }), [ref]$oldPid) -and $oldPid -gt 0) {
        $old = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
        if ($old) {
            $oldCmd = Get-CommandLine $oldPid
            if ($oldCmd -and $oldCmd.IndexOf('proxy.py', [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                Fail "proxy already running (PID $oldPid); use stop-proxy.ps1 first"
            }
        }
    }
    # Otherwise the PID file is stale (process gone / PID reused): overwrite below.
}

# --- resolve pythonw ------------------------------------------------------------
if (-not $PythonExe) {
    $PythonExe = $null
    $pythonCmd = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($pythonCmd) {
        $candidate = Join-Path (Split-Path -Parent $pythonCmd.Source) 'pythonw.exe'
        if (Test-Path -LiteralPath $candidate) { $PythonExe = $candidate }
    }
    if (-not $PythonExe) { Fail "pythonw.exe not found next to python.exe on PATH; pass -PythonExe <path to pythonw.exe>" }
}
if (-not (Test-Path -LiteralPath $PythonExe)) {
    Fail "pythonw executable not found: $PythonExe"
}

# --- launch ----------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}
$argLine = '"{0}" --config "{1}"' -f $ProxyPy, $ConfigPath
$proc = Start-Process -FilePath $PythonExe -ArgumentList $argLine -PassThru -WindowStyle Hidden
if (-not $proc) { Fail "Start-Process returned no process object" }
[System.IO.File]::WriteAllText($PidFile, [string]$proc.Id)

# --- health verification (max 10 s) ------------------------------------------------
$deadline = (Get-Date).AddSeconds(10)
$healthy = $false
while ((Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 400
    if (-not (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue)) { break }
    try {
        $resp = Invoke-RestMethod -Uri $HealthUrl -TimeoutSec 2 -ErrorAction Stop
        if ($resp.status -eq 'ok') { $healthy = $true; break }
    }
    catch { }
}

if (-not $healthy) {
    # Fail loudly: stop ONLY the process we just started, after verifying identity.
    $stillThere = Get-Process -Id $proc.Id -ErrorAction SilentlyContinue
    if ($stillThere) {
        $cmd = Get-CommandLine $proc.Id
        if ($cmd -and $cmd.IndexOf($ProxyPy, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
            Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
        }
    }
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    Fail "proxy did not answer /_gate/health at $HealthUrl within 10s (started process stopped, PID file removed)"
}

Write-Output "deepseek-price-gate: proxy running (PID $($proc.Id)) at http://${listenHost}:$listenPort; health OK"
Write-Output "deepseek-price-gate: PID file $PidFile"
exit 0