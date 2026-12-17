<#
.SYNOPSIS
Stop the local DeepSeek price-gate proxy started by start-proxy.ps1.

.DESCRIPTION
Reads <gate-dir>\logs\proxy.pid, then VERIFIES the process command line
actually references this directory's proxy.py before stopping anything.
If the PID is stale (process gone) the PID file is removed and the script
exits 0. If the command line cannot be verified (protected process, PID
reuse, unrelated process) the script REFUSES to stop anything and exits 1.
Processes that are not this proxy -- including any Basalt-Ada server
process -- are never touched.

Works on Windows PowerShell 5.1 and pwsh 7. UTF-8 BOM encoding (5.1 safety).

.EXAMPLE
.\stop-proxy.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$GateDir = $PSScriptRoot
$ProxyPy = Join-Path $GateDir 'proxy.py'
$PidFile = Join-Path $GateDir 'logs\proxy.pid'

function Fail([string]$Message) {
    [Console]::Error.WriteLine("deepseek-price-gate stop-proxy: $Message")
    exit 1
}

if (-not (Test-Path -LiteralPath $PidFile)) {
    Write-Output "deepseek-price-gate: not running (no PID file at $PidFile)"
    exit 0
}

$rawPid = ''
try { $rawPid = (Get-Content -LiteralPath $PidFile -Raw) } catch { }
$procId = 0
if (-not [int]::TryParse(($rawPid | ForEach-Object { $_.Trim() }), [ref]$procId) -or $procId -le 0) {
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    Fail "PID file does not contain a valid PID (raw: '$rawPid'); PID file removed"
}

$proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
if (-not $proc) {
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    Write-Output "deepseek-price-gate: process $procId not running; removed stale PID file"
    exit 0
}

$cmdline = $null
try {
    $cmdline = (Get-CimInstance Win32_Process -Filter "ProcessId=$procId" -ErrorAction Stop).CommandLine
}
catch {
    $cmdline = $null
}

if (-not $cmdline) {
    Fail "REFUSING to stop PID ${procId}: command line unavailable, cannot verify it is this directory's proxy.py. No process was touched."
}
if ($cmdline.IndexOf($ProxyPy, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
    Fail "REFUSING to stop PID ${procId}: command line does not reference '$ProxyPy' (possible PID reuse). No process was touched."
}

Stop-Process -Id $procId -Force

$exited = $false
for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Milliseconds 250
    if (-not (Get-Process -Id $procId -ErrorAction SilentlyContinue)) { $exited = $true; break }
}
Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue

if ($exited) {
    Write-Output "deepseek-price-gate: stopped proxy (PID $procId); PID file removed"
    exit 0
}
Fail "sent stop to PID $procId but the process still appears alive; PID file removed"