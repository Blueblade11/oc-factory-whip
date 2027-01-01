#Requires -Version 5.1
# cron-tests.ps1 - hermetic tests for cron-export.ps1 / cron-run.ps1 (T1175).
param()
$ErrorActionPreference = 'Stop'

$helperDir = $PSScriptRoot
$exportScript = Join-Path $helperDir 'cron-export.ps1'
$runScript = Join-Path $helperDir 'cron-run.ps1'
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Invoke-Pwsh {
    param([string[]]$CliArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& $hostExe @CliArgs 2>&1)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    $text = (@($out) | ForEach-Object { [string]$_ }) -join "`n"
    return [pscustomobject]@{ Output = $text; ExitCode = $code }
}

$root = Join-Path ([System.IO.Path]::GetTempPath()) ('cron-tests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root -Force | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)

function New-Registry {
    param([string]$Path, [array]$Entries)
    $obj = [ordered]@{ version = 1; crons = @($Entries) }
    $obj | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Make-Entry {
    param([hashtable]$H)
    return [pscustomobject]$H
}

# fixture scripts
$okScript = Join-Path $root 'ok.ps1'
$failScript = Join-Path $root 'fail.ps1'
$slowScript = Join-Path $root 'slow.ps1'
[System.IO.File]::WriteAllText($okScript, "Write-Output 'runner-ok'; exit 0", $utf8)
[System.IO.File]::WriteAllText($failScript, "Write-Output 'runner-fail'; exit 1", $utf8)
[System.IO.File]::WriteAllText($slowScript, "Start-Sleep -Seconds 10; Write-Output 'done'; exit 0", $utf8)

$repoRoot = Join-Path $root 'repo'
New-Item -ItemType Directory -Path $repoRoot -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $repoRoot 'tools') -Force | Out-Null
Copy-Item $okScript (Join-Path $repoRoot 'tools\ok.ps1') -Force
Copy-Item $failScript (Join-Path $repoRoot 'tools\fail.ps1') -Force
Copy-Item $slowScript (Join-Path $repoRoot 'tools\slow.ps1') -Force
# a python-ish entry
$pyScript = Join-Path $repoRoot 'tools\token.py'
[System.IO.File]::WriteAllText($pyScript, "print('py-ok')", $utf8)

# registry for runner tests
$regPath = Join-Path $root 'registry.json'
$entries = @(
    @{ name = 'ok-job'; cron = '0 8 * * *'; shell = 'tools/ok.ps1' },
    @{ name = 'fail-job'; cron = '0 8 * * *'; shell = 'tools/fail.ps1' },
    @{ name = 'slow-job'; cron = '0 8 * * *'; shell = 'tools/slow.ps1' },
    @{ name = 'paused-job'; cron = '0 8 * * *'; shell = 'tools/ok.ps1'; status = 'paused'; pausedReason = 'manual' },
    @{ name = 'badstatus-job'; cron = '0 8 * * *'; shell = 'tools/ok.ps1'; status = 'retired' },
    @{ name = 'nonportable-job'; cron = '0 8 * * *'; shell = ('tools/x.ps1 -PythonExe "C:\' + 'Users\X\AppData\Local\pythonw.exe"') },
    @{ name = 'missing-job'; cron = '0 8 * * *'; shell = 'tools/nope.ps1' },
    @{ name = 'py-job'; cron = '0 8 * * *'; shell = 'python tools/token.py' }
)
New-Registry -Path $regPath -Entries $entries

Write-Host '== runner: ok =='
$r = Invoke-Pwsh @('-NoProfile', '-File', $runScript, '-Name', 'ok-job', '-RepoRoot', $repoRoot, '-Registry', $regPath)
Assert 'runner ok exit 0' ($r.ExitCode -eq 0) ('code=' + $r.ExitCode + ' out=' + $r.Output)
$stateFile = Join-Path $repoRoot '.harness\cron-state\ok-job.json'
Assert 'state file exists' (Test-Path -LiteralPath $stateFile)
$st = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
Assert 'state status ok' ($st.status -eq 'ok') ('got=' + $st.status)
Assert 'state exitCode 0' ([int]$st.exitCode -eq 0)
$logFile = Join-Path $repoRoot '.harness\logs\ok-job.log'
Assert 'log file exists' (Test-Path -LiteralPath $logFile)
$logText = [System.IO.File]::ReadAllText($logFile)
Assert 'log has start header' ($logText -match '=== ok-job start')
Assert 'log has end header' ($logText -match '=== ok-job end')
Assert 'log contains output' ($logText -match 'runner-ok')

Write-Host '== runner: failed =='
$r = Invoke-Pwsh @('-NoProfile', '-File', $runScript, '-Name', 'fail-job', '-RepoRoot', $repoRoot, '-Registry', $regPath)
Assert 'runner fail exit 1' ($r.ExitCode -eq 1) ('code=' + $r.ExitCode)
$st = Get-Content -LiteralPath (Join-Path $repoRoot '.harness\cron-state\fail-job.json') -Raw | ConvertFrom-Json
Assert 'state status failed' ($st.status -eq 'failed') ('got=' + $st.status)

Write-Host '== runner: timeout =='
$r = Invoke-Pwsh @('-NoProfile', '-File', $runScript, '-Name', 'slow-job', '-RepoRoot', $repoRoot, '-Registry', $regPath, '-TimeoutSec', '1')
Assert 'runner timeout exit 124' ($r.ExitCode -eq 124) ('code=' + $r.ExitCode + ' out=' + $r.Output)
$st = Get-Content -LiteralPath (Join-Path $repoRoot '.harness\cron-state\slow-job.json') -Raw | ConvertFrom-Json
Assert 'state status timeout' ($st.status -eq 'timeout') ('got=' + $st.status)

Write-Host '== runner: rotation =='
$bigLog = Join-Path $repoRoot '.harness\logs\ok-job.log'
$bigContent = 'X' * 2000000
[System.IO.File]::WriteAllText($bigLog, $bigContent, $utf8)
$r = Invoke-Pwsh @('-NoProfile', '-File', $runScript, '-Name', 'ok-job', '-RepoRoot', $repoRoot, '-Registry', $regPath, '-MaxLogBytes', '1000')
Assert 'rotation exit 0' ($r.ExitCode -eq 0) ('code=' + $r.ExitCode)
Assert 'rotation .log.1 exists' (Test-Path -LiteralPath ($bigLog + '.1')) ('path=' + $bigLog + '.1')

Write-Host '== runner: overlap-skip =='
# hold lock manually via Enter function by dot-sourcing? Instead use a separate pwsh process holding lock is complex.
# Use cron-single-instance helper lock file manually.
$lockDir = Join-Path $repoRoot '.harness\cron-locks'
New-Item -ItemType Directory -Path $lockDir -Force | Out-Null
$tok = 'held-' + 'token'
$meta = @{ name = 'ok-job'; pid = $PID; processStartUtc = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o'); host = $env:COMPUTERNAME; startedAtUtc = [datetime]::UtcNow.ToString('o'); token = $tok; script = '' }
[System.IO.File]::WriteAllText((Join-Path $lockDir 'ok-job.lock'), ($meta | ConvertTo-Json -Compress), $utf8)
$r = Invoke-Pwsh @('-NoProfile', '-File', $runScript, '-Name', 'ok-job', '-RepoRoot', $repoRoot, '-Registry', $regPath)
Assert 'overlap exit 0' ($r.ExitCode -eq 0) ('code=' + $r.ExitCode + ' out=' + $r.Output)
$st = Get-Content -LiteralPath (Join-Path $repoRoot '.harness\cron-state\ok-job.json') -Raw | ConvertFrom-Json
Assert 'overlap status skipped-overlap' ($st.status -eq 'skipped-overlap') ('got=' + $st.status)
# cleanup lock
Remove-Item -LiteralPath (Join-Path $lockDir 'ok-job.lock') -Force -ErrorAction SilentlyContinue

Write-Host '== runner: inactive refusal =='
$r = Invoke-Pwsh @('-NoProfile', '-File', $runScript, '-Name', 'paused-job', '-RepoRoot', $repoRoot, '-Registry', $regPath)
Assert 'paused refusal exit 2' ($r.ExitCode -eq 2) ('code=' + $r.ExitCode)
$r = Invoke-Pwsh @('-NoProfile', '-File', $runScript, '-Name', 'badstatus-job', '-RepoRoot', $repoRoot, '-Registry', $regPath)
Assert 'badstatus refusal exit 2' ($r.ExitCode -eq 2) ('code=' + $r.ExitCode)
$r = Invoke-Pwsh @('-NoProfile', '-File', $runScript, '-Name', 'nonportable-job', '-RepoRoot', $repoRoot, '-Registry', $regPath)
Assert 'nonportable refusal exit 2' ($r.ExitCode -eq 2) ('code=' + $r.ExitCode)
$r = Invoke-Pwsh @('-NoProfile', '-File', $runScript, '-Name', 'missing-job', '-RepoRoot', $repoRoot, '-Registry', $regPath)
Assert 'missing refusal exit 2' ($r.ExitCode -eq 2) ('code=' + $r.ExitCode)

Write-Host '== runner: python mapping =='
# create fake python3 stub in temp PATH
$stubDir = Join-Path $root 'stubbin'
New-Item -ItemType Directory -Path $stubDir -Force | Out-Null
$pyStub = Join-Path $stubDir 'python3.bat'
[System.IO.File]::WriteAllText($pyStub, "@echo off`r`nexit 0`r`n", [System.Text.Encoding]::ASCII)
$oldPath = $env:PATH
$env:PATH = $stubDir + ';' + $env:PATH
$r = Invoke-Pwsh @('-NoProfile', '-File', $runScript, '-Name', 'py-job', '-RepoRoot', $repoRoot, '-Registry', $regPath)
$env:PATH = $oldPath
Assert 'py-job exit 0' ($r.ExitCode -eq 0) ('code=' + $r.ExitCode + ' out=' + $r.Output)

# ---------- export tests ----------
Write-Host '== export: systemd shapes =='
$reg2 = Join-Path $root 'registry2.json'
$entries2 = @(
    @{ name = 'active-job'; cron = '0 8 * * *'; shell = 'tools/ok.ps1'; status = 'active' },
    @{ name = 'paused-job2'; cron = '0 8 * * *'; shell = 'tools/ok.ps1'; status = 'paused'; pausedReason = 'waiting' },
    @{ name = 'other-status'; cron = '0 8 * * *'; shell = 'tools/ok.ps1'; status = 'retired' },
    @{ name = 'nonportable-job2'; cron = '0 8 * * *'; shell = 'tools/x.ps1 -Exe "C:\Temp\pythonw.exe"' },
    @{ name = 'missing-job2'; cron = '0 8 * * *'; shell = 'tools/nope.ps1' },
    @{ name = 'ambig-job'; cron = '0 8 1 * 1'; shell = 'tools/ok.ps1' },
    @{ name = 'time-routed'; cron = '1 1,4,6,10 * * 1-5'; shell = 'tools/ok.ps1' }
)
New-Registry -Path $reg2 -Entries $entries2
# copy ok.ps1 to repo2
$repo2 = Join-Path $root 'repo2'
New-Item -ItemType Directory -Path $repo2 -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $repo2 'tools') -Force | Out-Null
Copy-Item $okScript (Join-Path $repo2 'tools\ok.ps1') -Force
$outDir2 = Join-Path $root 'out2'
$r = Invoke-Pwsh @('-NoProfile', '-File', $exportScript, '-Format', 'systemd', '-RepoRoot', $repo2, '-Registry', $reg2, '-OutDir', $outDir2)
Assert 'export systemd exit 0' ($r.ExitCode -eq 0) ('code=' + $r.ExitCode + ' out=' + $r.Output)
$manifest = Get-Content -LiteralPath (Join-Path $outDir2 'manifest.json') -Raw | ConvertFrom-Json
$emittedNames = @($manifest.emitted)
$skippedArr = @($manifest.skipped)
Assert 'emitted contains active-job' ($emittedNames -contains 'active-job')
Assert 'emitted contains time-routed' ($emittedNames -contains 'time-routed')
# paused reason
$pausedSkip = $skippedArr | Where-Object { $_.name -eq 'paused-job2' }
Assert 'paused skip reason' ($pausedSkip.reason -eq 'paused: waiting') ('got=' + $pausedSkip.reason)
$otherSkip = $skippedArr | Where-Object { $_.name -eq 'other-status' }
Assert 'other status skip' ($otherSkip.reason -eq 'status=retired') ('got=' + $otherSkip.reason)
$npSkip = $skippedArr | Where-Object { $_.name -eq 'nonportable-job2' }
Assert 'nonportable skip' ($npSkip.reason -match '^non-portable:') ('got=' + $npSkip.reason)
$msSkip = $skippedArr | Where-Object { $_.name -eq 'missing-job2' }
Assert 'missing skip' ($msSkip.reason -eq 'missing-script: tools/nope.ps1') ('got=' + $msSkip.reason)
$ambSkip = $skippedArr | Where-Object { $_.name -eq 'ambig-job' }
Assert 'calendar-unsupported skip' ($ambSkip.reason -match '^calendar-unsupported:') ('got=' + $ambSkip.reason)
# files
Assert 'service file exists' (Test-Path -LiteralPath (Join-Path $outDir2 'oc-factory-time-routed.service'))
Assert 'timer file exists' (Test-Path -LiteralPath (Join-Path $outDir2 'oc-factory-time-routed.timer'))
$timerText = [System.IO.File]::ReadAllText((Join-Path $outDir2 'oc-factory-time-routed.timer'))
Assert 'timer OnCalendar Mon..Fri' ($timerText -match 'OnCalendar=Mon\.\.Fri') ('text=' + $timerText)
Assert 'timer contains 01,04,06,10' ($timerText -match '01,04,06,10') ('text=' + $timerText)
Assert 'timer Persistent' ($timerText -match 'Persistent=true')
Assert 'timer AccuracySec' ($timerText -match 'AccuracySec=1s')
# every emitted timer's OnCalendar line ends with ' UTC'
$timerFiles = @(Get-ChildItem -LiteralPath $outDir2 -Filter 'oc-factory-*.timer' -ErrorAction SilentlyContinue)
foreach ($tf in $timerFiles) {
    $tt = [System.IO.File]::ReadAllText($tf.FullName)
    $ocLine = @($tt -split "`n" | Where-Object { $_.Trim() -match '^OnCalendar=' }) | Select-Object -First 1
    Assert ("OnCalendar ends with UTC (" + $tf.Name + ")") ($ocLine.Trim() -match ' UTC$') ('line=' + $ocLine)
}
$svcText = [System.IO.File]::ReadAllText((Join-Path $outDir2 'oc-factory-active-job.service'))
Assert 'service Type oneshot' ($svcText -match 'Type=oneshot')
Assert 'service TimeoutStartSec' ($svcText -match 'TimeoutStartSec=360')

Write-Host '== export: crontab at UTC-8 =='
$outDir3 = Join-Path $root 'out3'
$r = Invoke-Pwsh @('-NoProfile', '-File', $exportScript, '-Format', 'cron', '-RepoRoot', $repo2, '-Registry', $reg2, '-OutDir', $outDir3, '-TzOffsetMinutes', '-480')
Assert 'export cron exit 0' ($r.ExitCode -eq 0) ('code=' + $r.ExitCode + ' out=' + $r.Output)
$crontabFile = Join-Path $outDir3 'crontab'
Assert 'crontab file exists' (Test-Path -LiteralPath $crontabFile)
$ct = [System.IO.File]::ReadAllText($crontabFile)
Assert 'crontab marker start' ($ct -match '# >>> oc-factory-whip managed block >>>')
Assert 'crontab marker end' ($ct -match '# <<< oc-factory-whip managed block <<<')
Assert 'crontab contains 17,20,22' ($ct -match '17,20,22') ('text=' + $ct)
Assert 'crontab contains 0-4' ($ct -match '0-4') ('text=' + $ct)
Assert 'crontab contains 1 2' ($ct -match '1 2 ') ('text=' + $ct)
Assert 'crontab contains 1-5' ($ct -match '1-5') ('text=' + $ct)

Write-Host '== export: real registry default =='
$realRepo = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$realReg = Join-Path $realRepo 'config\cron-registry.json'
$realOut = Join-Path $root 'realout'
$r = Invoke-Pwsh @('-NoProfile', '-File', $exportScript, '-RepoRoot', $realRepo, '-Registry', $realReg, '-OutDir', $realOut)
Assert 'real export exit 0' ($r.ExitCode -eq 0) ('code=' + $r.ExitCode + ' out=' + $r.Output)
$realManifest = Get-Content -LiteralPath (Join-Path $realOut 'manifest.json') -Raw | ConvertFrom-Json
$realSkipped = @($realManifest.skipped)
$deepSkip = $realSkipped | Where-Object { $_.name -eq 'deepseek-pricegate-watchdog' }
Assert 'deepseek skipped non-portable' ($deepSkip.reason -match '^non-portable:') ('got=' + $deepSkip.reason)
$staleSkip = $realSkipped | Where-Object { $_.name -eq 'stale-open-pr-watchdog' }
Assert 'stale skipped status' ($staleSkip.reason -eq 'status=pending-orchestrator-registration') ('got=' + $staleSkip.reason)

# ---------- install tests ----------
Write-Host '== install: systemd stubs =='
$homeDir = Join-Path $root 'fakehome'
New-Item -ItemType Directory -Path $homeDir -Force | Out-Null
$unitDir = Join-Path $homeDir '.config\systemd\user'
New-Item -ItemType Directory -Path $unitDir -Force | Out-Null
# stale units
[System.IO.File]::WriteAllText((Join-Path $unitDir 'oc-factory-stale.timer'), 'x', $utf8)
[System.IO.File]::WriteAllText((Join-Path $unitDir 'oc-factory-stale.service'), 'x', $utf8)

$stubBin = Join-Path $root 'stubbin2'
New-Item -ItemType Directory -Path $stubBin -Force | Out-Null
$systemctlStub = Join-Path $stubBin 'systemctl.bat'
$loginctlStub = Join-Path $stubBin 'loginctl.bat'
$crontabStub = Join-Path $stubBin 'crontab.bat'
[System.IO.File]::WriteAllText($systemctlStub, "@echo off`r`nexit 0`r`n", [System.Text.Encoding]::ASCII)
[System.IO.File]::WriteAllText($loginctlStub, "@echo off`r`necho Linger=yes`r`nexit 0`r`n", [System.Text.Encoding]::ASCII)
[System.IO.File]::WriteAllText($crontabStub, "@echo off`r`nexit 0`r`n", [System.Text.Encoding]::ASCII)

$oldHome = $env:USERPROFILE
$oldHome2 = $env:HOME
$oldPath = $env:PATH
$env:USERPROFILE = $homeDir
$env:HOME = $homeDir
$env:PATH = $stubBin + ';' + $env:PATH

# export + install systemd
$instOut = Join-Path $root 'instout'
$r = Invoke-Pwsh @('-NoProfile', '-File', $exportScript, '-Format', 'systemd', '-RepoRoot', $repo2, '-Registry', $reg2, '-OutDir', $instOut, '-Install')
Assert 'install systemd exit 0' ($r.ExitCode -eq 0) ('code=' + $r.ExitCode + ' out=' + $r.Output)
Assert 'stale timer removed' (-not (Test-Path -LiteralPath (Join-Path $unitDir 'oc-factory-stale.timer')))
Assert 'new unit installed' (Test-Path -LiteralPath (Join-Path $unitDir 'oc-factory-active-job.timer'))

# both-format refusal: cron install when timer present
$instOut2 = Join-Path $root 'instout2'
$r = Invoke-Pwsh @('-NoProfile', '-File', $exportScript, '-Format', 'cron', '-RepoRoot', $repo2, '-Registry', $reg2, '-OutDir', $instOut2, '-TzOffsetMinutes', '-480', '-Install')
Assert 'cron install refused (timer present)' ($r.ExitCode -eq 2) ('code=' + $r.ExitCode + ' out=' + $r.Output)

# remove timers to allow cron install
Get-ChildItem -LiteralPath $unitDir -Filter 'oc-factory-*.timer' -ErrorAction SilentlyContinue | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
Get-ChildItem -LiteralPath $unitDir -Filter 'oc-factory-*.service' -ErrorAction SilentlyContinue | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
$r = Invoke-Pwsh @('-NoProfile', '-File', $exportScript, '-Format', 'cron', '-RepoRoot', $repo2, '-Registry', $reg2, '-OutDir', $instOut2, '-TzOffsetMinutes', '-480', '-Install')
Assert 'cron install exit 0' ($r.ExitCode -eq 0) ('code=' + $r.ExitCode + ' out=' + $r.Output)

$env:USERPROFILE = $oldHome
$env:HOME = $oldHome2
$env:PATH = $oldPath

try { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue } catch { }
Write-Host ("cron-tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0