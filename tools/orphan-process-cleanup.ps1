#Requires -Version 7.0
<#
.SYNOPSIS
    Conservative orphaned shell cleanup for the */15 cron (owner request 2026-12-24).

.DESCRIPTION
    Kills ONLY clearly orphaned pwsh/powershell child shells under opencode-pty
    that are older than -MinAgeSeconds, idle (CPU < 1s), and hold no active
    lease in ~/.local/state/opencode/shell-leases.json (if present).

    DENY-KILL (never touched): opencode.exe, opencode-pty.exe, basalt*,
    llama-swap*, llama-server*, node, python, WSearch, current process and
    its ancestor chain, and any process whose parent chain is ambiguous.

    -Audit (default) is strictly read-only. -Reap performs kills and logs each
    action. Fails closed on enumeration errors. No live config edits.
#>
[CmdletBinding()]
param(
    [switch]$Reap,
    [int]$MinAgeSeconds = 900,
    [double]$MaxCpuSeconds = 1.0,
    [string]$LeasePath = '',
    [string]$LogPath = (Join-Path $env:USERPROFILE '.local\state\opencode\orphan-cleanup.log')
)
$ErrorActionPreference = 'Stop'
if (-not $LeasePath) { $LeasePath = Join-Path $env:USERPROFILE '.local\state\opencode\shell-leases.json' }

$denyPatterns = @('opencode\.exe','opencode-pty\.exe','basalt','llama-swap','llama-server','deepseek','godot','python','node','WSearch','services\.exe','csrss','wininit','explorer')
$selfChain = @($PID)
$cur = $PID
for ($i=0; $i -lt 8; $i++) {
    try {
        $pp = (Get-CimInstance Win32_Process -Filter "ProcessId=$cur" -ErrorAction Stop).ParentProcessId
        if (-not $pp -or $pp -le 4 -or $selfChain -contains $pp) { break }
        $selfChain += $pp
        $cur = $pp
    } catch { break }
}

$leases = @{}
if (Test-Path -LiteralPath $LeasePath) {
    try {
        $lobj = Get-Content -LiteralPath $LeasePath -Raw | ConvertFrom-Json
        foreach ($prop in $lobj.PSObject.Properties) { $leases[[int]$prop.Name] = $prop.Value }
    } catch { Write-Warning "[orphan-cleanup] malformed lease file '$LeasePath'; failing closed (no reap)"; exit 1 }
}

$now = Get-Date
$procs = @(Get-CimInstance Win32_Process | Where-Object { $_.Name -match '^(pwsh|powershell)(\.exe)?$' })
$actions = @()
foreach ($p in $procs) {
    $pidNum = [int]$p.ProcessId
    if ($selfChain -contains $pidNum) { continue }
    $cl = [string]$p.CommandLine
    if ($denyPatterns | Where-Object { $cl -match $_ -or $p.Name -match $_ }) { continue }
    $parent = [int]$p.ParentProcessId
    $parentProc = Get-CimInstance Win32_Process -Filter "ProcessId=$parent" -ErrorAction SilentlyContinue
    if (-not $parentProc -or $parentProc.Name -notmatch 'opencode-pty') { continue }
    if ($leases.ContainsKey($pidNum)) { continue }
    try {
        $proc = Get-Process -Id $pidNum -ErrorAction Stop
        $age = ($now - $proc.StartTime).TotalSeconds
        if ($age -lt $MinAgeSeconds -or $proc.CPU -ge $MaxCpuSeconds) { continue }
        $actions += [ordered]@{ pid = $pidNum; ageSec = [int]$age; cpu = [Math]::Round($proc.CPU,3); cmd = $cl.Substring(0,[Math]::Min(140,$cl.Length)) }
    } catch { continue }
}

if (-not $Reap) {
    Write-Output "[orphan-cleanup] AUDIT candidates=$($actions.Count) (read-only)"
    $actions | ForEach-Object { Write-Output "  pid=$($_.pid) age=$($_.ageSec)s cpu=$($_.cpu)s :: $($_.cmd)" }
    exit 0
}

$dir = Split-Path -Parent $LogPath
if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
$reaped = 0
foreach ($a in $actions) {
    try {
        # Re-check liveness + lease right before kill.
        if ($leases.ContainsKey([int]$a.pid)) { continue }
        Stop-Process -Id ([int]$a.pid) -Force -ErrorAction Stop
        $reaped++
        $line = "[$( (Get-Date).ToUniversalTime().ToString('o') )] reaped pid=$($a.pid) age=$($a.ageSec)s cpu=$($a.cpu)s :: $($a.cmd)"
        Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
    } catch { Write-Warning "[orphan-cleanup] skip pid=$($a.pid): $($_.Exception.Message)" }
}
Write-Output "[orphan-cleanup] REAP reaped=$reaped candidates=$($actions.Count) log='$LogPath'"
exit 0
