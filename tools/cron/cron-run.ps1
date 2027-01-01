#Requires -Version 5.1
<#
.SYNOPSIS
    Run a registered cron entry (T1175).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Name,
    [string]$RepoRoot = '',
    [string]$Registry = '',
    [int]$TimeoutSec = 0,
    [int]$MaxLogBytes = 1048576
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = [System.IO.Path]::GetFullPath((Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) ''))
}
if ([string]::IsNullOrWhiteSpace($Registry)) {
    $Registry = Join-Path $RepoRoot 'config\cron-registry.json'
}
if ($TimeoutSec -le 0) { $TimeoutSec = 300 }

if (-not (Test-Path -LiteralPath $Registry -PathType Leaf)) {
    Write-Host "cron-run: ERROR - registry not found: $Registry"
    exit 2
}
$reg = Get-Content -LiteralPath $Registry -Raw | ConvertFrom-Json
$entry = $null
foreach ($c in $reg.crons) { if ([string]$c.name -eq $Name) { $entry = $c; break } }
if ($null -eq $entry) {
    Write-Host "cron-run: ERROR - entry not found: $Name"
    exit 2
}

$status = ''
if ($entry.PSObject.Properties.Name -contains 'status') { $status = [string]$entry.status }
$pausedReason = ''
if ($entry.PSObject.Properties.Name -contains 'pausedReason') { $pausedReason = [string]$entry.pausedReason }
$shell = [string]$entry.shell
$timeoutEntry = $TimeoutSec
if ($entry.PSObject.Properties.Name -contains 'timeoutSec') { $timeoutEntry = [int]$entry.timeoutSec }
if ($TimeoutSec -eq 300 -and ($entry.PSObject.Properties.Name -contains 'timeoutSec')) { $TimeoutSec = $timeoutEntry }

# eligibility
$skipReason = ''
if (-not [string]::IsNullOrWhiteSpace($status) -and $status -ne 'active') {
    if ($status -eq 'paused' -and -not [string]::IsNullOrWhiteSpace($pausedReason)) { $skipReason = "paused: $pausedReason" }
    else { $skipReason = "status=$status" }
}
if ($skipReason) {
    Write-Host "cron-run: ERROR - inactive entry ($skipReason)"
    exit 2
}
# non-portable
$frag = ''
if ($shell -match '[A-Za-z]:\\') { $frag = $Matches[0] }
elseif ($shell -match 'pythonw\.exe') { $frag = 'pythonw.exe' }
elseif ($shell -match 'AppData') { $frag = 'AppData' }
if ($frag) {
    Write-Host "cron-run: ERROR - non-portable entry: $frag"
    exit 2
}
# missing script
$scriptPath = ''
$tokens = @($shell -split '\s+')
$execs = @('python','python3','pythonw','pwsh','powershell','node','bash','sh')
if ($execs -contains $tokens[0].ToLowerInvariant()) {
    if ($tokens.Count -ge 2) { $scriptPath = $tokens[1].Trim('"',"'") }
}
else { $scriptPath = $tokens[0].Trim('"',"'") }
if ($scriptPath) {
    $full = Join-Path $RepoRoot $scriptPath
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
        Write-Host "cron-run: ERROR - missing script: $scriptPath"
        exit 2
    }
}

# map leading python -> python3
if ($shell -match '^python\s') {
    $shell = 'python3 ' + $shell.Substring(7)
}

# dot-source single instance helper
$helperPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'cron-single-instance.ps1'
$cronName = $Name
. $helperPath
$Name = $cronName

$lockDir = Join-Path $RepoRoot '.harness\cron-locks'
$lock = Enter-CronSingleInstance -Name $Name -StaleAfterSec 900 -LockDir $lockDir -OwnerScript $Name
if (-not $lock.Acquired) {
    # skipped-overlap
    $stateDir = Join-Path $RepoRoot '.harness\cron-state'
    if (-not (Test-Path -LiteralPath $stateDir -PathType Container)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
    $state = [ordered]@{
        name = $Name
        host = $env:COMPUTERNAME
        lastRunAt = [datetime]::UtcNow.ToString('o')
        exitCode = 0
        status = 'skipped-overlap'
        durationMs = 0
        log = (Join-Path $RepoRoot (".harness\logs\$Name.log"))
    }
    $statePath = Join-Path $stateDir ($Name + '.json')
    $tmp = $statePath + '.tmp'
    $state | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $tmp -Encoding UTF8
    [System.IO.File]::Move($tmp, $statePath, $true)
    Write-Host "cron-run: $Name skipped-overlap"
    exit 0
}

$logsDir = Join-Path $RepoRoot '.harness\logs'
if (-not (Test-Path -LiteralPath $logsDir -PathType Container)) { New-Item -ItemType Directory -Path $logsDir -Force | Out-Null }
$logPath = Join-Path $logsDir ($Name + '.log')

# rotation
if (Test-Path -LiteralPath $logPath -PathType Leaf) {
    $fi = Get-Item -LiteralPath $logPath
    if ($fi.Length -gt $MaxLogBytes) {
        $rot = $logPath + '.1'
        if (Test-Path -LiteralPath $rot) { Remove-Item -LiteralPath $rot -Force -ErrorAction SilentlyContinue }
        Move-Item -LiteralPath $logPath -Destination $rot -Force
    }
}

$start = [datetime]::UtcNow
# run via pwsh
$pwshExe = (Get-Command pwsh -ErrorAction SilentlyContinue)
if (-not $pwshExe) { $pwshExe = (Get-Process -Id $PID).Path }
else { $pwshExe = $pwshExe.Source }
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $pwshExe
$psi.WorkingDirectory = $RepoRoot
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
[void]$psi.ArgumentList.Add('-NoProfile')
[void]$psi.ArgumentList.Add('-NonInteractive')
[void]$psi.ArgumentList.Add('-Command')
[void]$psi.ArgumentList.Add($shell)

$proc = New-Object System.Diagnostics.Process
$proc.StartInfo = $psi
$stdout = New-Object System.Text.StringBuilder
$stderr = New-Object System.Text.StringBuilder
$stdoutEvent = Register-ObjectEvent -InputObject $proc -EventName OutputDataReceived -Action { if ($EventArgs.Data -ne $null) { [void]$Event.MessageData.Append($EventArgs.Data + "`n") } } -MessageData $stdout
$stderrEvent = Register-ObjectEvent -InputObject $proc -EventName ErrorDataReceived -Action { if ($EventArgs.Data -ne $null) { [void]$Event.MessageData.Append($EventArgs.Data + "`n") } } -MessageData $stderr
try {
    [void]$proc.Start()
    $proc.BeginOutputReadLine()
    $proc.BeginErrorReadLine()
    $timedOut = $false
    if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
        $timedOut = $true
        try { $proc.Kill($true) } catch { try { $proc.Kill() } catch { } }
        $proc.WaitForExit()
    }
    # ensure async events flushed
    Start-Sleep -Milliseconds 100
}
finally {
    Unregister-Event -SubscriptionId $stdoutEvent.Id -ErrorAction SilentlyContinue
    Unregister-Event -SubscriptionId $stderrEvent.Id -ErrorAction SilentlyContinue
}

$end = [datetime]::UtcNow
$durationMs = [int]($end - $start).TotalMilliseconds
$exitCode = 0
$statusRun = 'ok'
if ($timedOut) {
    $exitCode = 124
    $statusRun = 'timeout'
}
else {
    $exitCode = $proc.ExitCode
    if ($exitCode -ne 0) { $statusRun = 'failed' }
    else { $statusRun = 'ok' }
}

# write log
$utf8 = New-Object System.Text.UTF8Encoding($false)
$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine("=== $Name start $($start.ToString('o')) ===")
[void]$sb.Append($stdout.ToString())
$errText = $stderr.ToString()
if ($errText) { [void]$sb.AppendLine("--- stderr ---"); [void]$sb.Append($errText) }
[void]$sb.AppendLine("=== $Name end $($end.ToString('o')) exit=$exitCode durationMs=$durationMs ===")
[System.IO.File]::AppendAllText($logPath, $sb.ToString(), $utf8)

# state file
$stateDir = Join-Path $RepoRoot '.harness\cron-state'
if (-not (Test-Path -LiteralPath $stateDir -PathType Container)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
$state = [ordered]@{
    name = $Name
    host = $env:COMPUTERNAME
    lastRunAt = $end.ToString('o')
    exitCode = $exitCode
    status = $statusRun
    durationMs = $durationMs
    log = $logPath
}
$statePath = Join-Path $stateDir ($Name + '.json')
$tmp = $statePath + '.tmp'
$state | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $tmp -Encoding UTF8
[System.IO.File]::Move($tmp, $statePath, $true)

# release lock
[void](Exit-CronSingleInstance -Lock $lock)

exit $exitCode