#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/factory-watchdog.ps1 (T1151 / #1284).

.DESCRIPTION
    Runs the watchdog in a child shell against fake inputs only: injected host
    CPU/memory overrides, a fake gh script reading JSON fixtures, a temp
    stack-queue log, a fake python command and a fake orphan audit script. No
    network call, no live session db, no live host probe.

    Covers: clear tick (exit 0 + WATCHDOG.md), alert tick (exit 2 + every alert
    class), missing stack-queue log, PR probe failure tolerance, merge-cadence
    clear case, session-store db-error tolerance.

    Run: pwsh -NoProfile -File tools/factory-watchdog-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$watchdog = Join-Path $repoRoot 'tools\factory-watchdog.ps1'
$hostExe = (Get-Process -Id $PID).Path
$work = Join-Path $env:TEMP ('opencode\factory-watchdog-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Write-Text {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, $utf8)
}
function Invoke-Watchdog {
    param([string[]]$WatchdogArgs)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $watchdog @WatchdogArgs 2>&1 | Out-String
    return [pscustomobject]@{ Output = $out; ExitCode = $LASTEXITCODE }
}
function Set-GhFixture {
    param([string]$Name, [string]$OpenJson, [string]$MergedJson, [string]$CheckCount)
    $dir = Join-Path $work "gh-$Name"
    Write-Text (Join-Path $dir 'open-prs.json') $OpenJson
    Write-Text (Join-Path $dir 'merged-prs.json') $MergedJson
    Write-Text (Join-Path $dir 'check-count.txt') $CheckCount
    $env:FAKE_GH_DIR = $dir
}

# Fake gh: routes pr list open/merged and api check-runs to fixture files.
$fakeGh = Join-Path $work 'fake-gh.ps1'
Write-Text $fakeGh @'
if ($env:FAKE_GH_MODE -eq 'fail') { exit 1 }
$dir = $env:FAKE_GH_DIR
if (-not $dir) { exit 1 }
if ($args -contains 'pr' -and $args -contains 'list') {
    if ($args -contains 'open') { Get-Content (Join-Path $dir 'open-prs.json') -Raw }
    elseif ($args -contains 'merged') { Get-Content (Join-Path $dir 'merged-prs.json') -Raw }
    else { exit 1 }
} elseif ($args -contains 'api') {
    Get-Content (Join-Path $dir 'check-count.txt') -Raw
} else { exit 1 }
'@

# Fake python: prints the probe payload from env (empty = no signals).
$fakePython = Join-Path $work 'fake-python.ps1'
Write-Text $fakePython @'
if ($env:FAKE_PY_MODE -eq 'fail') { exit 1 }
if ($env:FAKE_PY_OUT) { Write-Output $env:FAKE_PY_OUT }
'@

# Fake orphan audit script: prints the candidate count from env.
$fakeOrphan = Join-Path $work 'fake-orphan.ps1'
Write-Text $fakeOrphan @'
param([switch]$Audit, [int]$MinAgeSeconds = 900)
$n = 0
if ($env:FAKE_ORPHAN_COUNT) { $n = [int]$env:FAKE_ORPHAN_COUNT }
Write-Output "[orphan-cleanup] AUDIT candidates=$n (read-only)"
'@

$nowIso = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
$recentIso = (Get-Date).ToUniversalTime().AddMinutes(-2).ToString('yyyy-MM-ddTHH:mm:ssZ')
$oldIso = (Get-Date).ToUniversalTime().AddHours(-2).ToString('yyyy-MM-ddTHH:mm:ssZ')

function New-StackLog {
    param([string]$Name, [datetime]$LastWriteUtc)
    $p = Join-Path $work $Name
    Write-Text $p "line 1`nline 2`n"
    (Get-Item -LiteralPath $p).LastWriteTimeUtc = $LastWriteUtc
    return $p
}
function Get-BaseArgs {
    param([string]$Project, [string]$StackLog, [string]$Cpu, [string]$Mem, [string]$Orphan = '0')
    return @(
        '-Project', $Project,
        '-GhCommand', $fakeGh,
        '-StackQueueLogPath', $StackLog,
        '-PythonCommand', $fakePython,
        '-OrphanAuditScript', $fakeOrphan,
        '-CpuPercentOverride', $Cpu,
        '-FreeMemGBOverride', $Mem,
        '-Repo', 'test-owner/test-repo'
    )
}

try {
    $env:FAKE_GH_MODE = ''
    $env:FAKE_PY_MODE = ''
    $env:FAKE_PY_OUT = ''
    $env:FAKE_ORPHAN_COUNT = '0'
    $freshLog = New-StackLog 'stack-fresh.log' (Get-Date).ToUniversalTime()
    $staleLog = New-StackLog 'stack-stale.log' (Get-Date).ToUniversalTime().AddMinutes(-60)

    Write-Host '=== A. clear tick ==='
    $projA = Join-Path $work 'proj-clear'
    Set-GhFixture 'clear' '[{"number":5,"title":"work in progress","mergeStateStatus":"DIRTY","isDraft":false,"headRefOid":"aaa"}]' "[{`"number`":4,`"mergedAt`":`"$recentIso`"}]" '0'
    $rA = Invoke-Watchdog -WatchdogArgs (Get-BaseArgs -Project $projA -StackLog $freshLog -Cpu '12' -Mem '8.2')
    Assert 'A1 clear tick exits 0' ($rA.ExitCode -eq 0) "exit=$($rA.ExitCode) out=$($rA.Output)"
    Assert 'A2 clear tick prints ALERTS: 0' ($rA.Output -match 'ALERTS: 0') $rA.Output
    Assert 'A3 clear tick prints no ALERT line' (-not ($rA.Output -match '(?m)^ALERT:')) $rA.Output
    $mdA = Join-Path $projA '.harness\WATCHDOG.md'
    Assert 'A4 WATCHDOG.md written under project .harness (dir created)' (Test-Path -LiteralPath $mdA)
    if (Test-Path -LiteralPath $mdA) {
        $mdAText = Get-Content -LiteralPath $mdA -Raw
        Assert 'A5 WATCHDOG.md status clear' ($mdAText -match 'Status: clear') $mdAText
        Assert 'A6 WATCHDOG.md carries host note' ($mdAText -match 'cpu=12% freememGB=8\.2') $mdAText
        Assert 'A7 WATCHDOG.md carries stack-queue note' ($mdAText -match 'stack-queue\.log last written') $mdAText
        Assert 'A8 WATCHDOG.md carries orphan audit note' ($mdAText -match 'orphan audit candidates=0') $mdAText
    }

    Write-Host '=== B. alert tick (every alert class) ==='
    $projB = Join-Path $work 'proj-alerts'
    $env:FAKE_PY_OUT = 'kw=subagent-limit-error n=2'
    $env:FAKE_ORPHAN_COUNT = '3'
    Set-GhFixture 'alerts' '[{"number":9,"title":"green but unmerged","mergeStateStatus":"CLEAN","isDraft":false,"headRefOid":"bbb"},{"number":10,"title":"blocked one","mergeStateStatus":"BLOCKED","isDraft":false,"headRefOid":"ccc"}]' "[{`"number`":8,`"mergedAt`":`"$oldIso`"}]" '1'
    $rB = Invoke-Watchdog -WatchdogArgs (Get-BaseArgs -Project $projB -StackLog $staleLog -Cpu '97' -Mem '0.5')
    Assert 'B1 alert tick exits 2' ($rB.ExitCode -eq 2) "exit=$($rB.ExitCode) out=$($rB.Output)"
    Assert 'B2 alert count is 7' ($rB.Output -match 'ALERTS: 7') $rB.Output
    Assert 'B3 CPU alert' ($rB.Output -match 'ALERT: CPU at 97%') $rB.Output
    Assert 'B4 free memory alert' ($rB.Output -match 'ALERT: free memory 0\.5 GB < 1\.5 GB') $rB.Output
    Assert 'B5 CLEAN + selftest green unmerged PR alert' ($rB.Output -match 'ALERT: PR #9 is CLEAN \+ exact-head selftest green but not merged') $rB.Output
    Assert 'B6 merge cadence alert' ($rB.Output -match 'ALERT: no merge for 120 min while 2 non-DIRTY PR\(s\) wait') $rB.Output
    Assert 'B7 stack-queue stale alert' ($rB.Output -match 'ALERT: stack-queue\.log stale: last written 60 min ago') $rB.Output
    Assert 'B8 orphan candidates alert' ($rB.Output -match 'ALERT: 3 orphaned shell candidate\(s\)') $rB.Output
    Assert 'B9 session-store quota alert' ($rB.Output -match 'ALERT: subagent limit/quota failures seen in session store \(45m\): kw=subagent-limit-error n=2') $rB.Output
    $mdB = Join-Path $projB '.harness\WATCHDOG.md'
    Assert 'B10 WATCHDOG.md written with ALERTS: 7' ((Test-Path -LiteralPath $mdB) -and ((Get-Content -LiteralPath $mdB -Raw) -match '\*\*ALERTS: 7\*\*'))

    Write-Host '=== C. missing stack-queue log ==='
    $projC = Join-Path $work 'proj-missing-log'
    $env:FAKE_PY_OUT = ''
    $env:FAKE_ORPHAN_COUNT = '0'
    Set-GhFixture 'missing' '[{"number":5,"title":"wip","mergeStateStatus":"DIRTY","isDraft":false,"headRefOid":"aaa"}]' "[{`"number`":4,`"mergedAt`":`"$recentIso`"}]" '0'
    $missingLog = Join-Path $work 'does-not-exist.log'
    $rC = Invoke-Watchdog -WatchdogArgs (Get-BaseArgs -Project $projC -StackLog $missingLog -Cpu '10' -Mem '9')
    Assert 'C1 missing stack-queue log exits 2' ($rC.ExitCode -eq 2) "exit=$($rC.ExitCode) out=$($rC.Output)"
    Assert 'C2 missing stack-queue log alerts' ($rC.Output -match 'ALERT: stack-queue\.log missing at') $rC.Output
    Assert 'C3 only that alert' ($rC.Output -match 'ALERTS: 1') $rC.Output

    Write-Host '=== D. PR probe failure tolerated ==='
    $projD = Join-Path $work 'proj-gh-fail'
    $env:FAKE_GH_MODE = 'fail'
    $rD = Invoke-Watchdog -WatchdogArgs (Get-BaseArgs -Project $projD -StackLog $freshLog -Cpu '10' -Mem '9')
    $env:FAKE_GH_MODE = ''
    Assert 'D1 gh failure does not crash the watchdog (clear exit 0)' ($rD.ExitCode -eq 0) "exit=$($rD.ExitCode) out=$($rD.Output)"
    Assert 'D2 gh failure is reported as a note' ($rD.Output -match 'note: PR probe failed') $rD.Output
    Assert 'D3 no PR alerts on probe failure' (-not ($rD.Output -match 'ALERT: PR #|ALERT: no merge for')) $rD.Output

    Write-Host '=== E. merge cadence clear when only DIRTY work waits ==='
    $projE = Join-Path $work 'proj-cadence-clear'
    Set-GhFixture 'dirty-only' '[{"number":6,"title":"dirty","mergeStateStatus":"DIRTY","isDraft":false,"headRefOid":"ddd"}]' "[{`"number`":4,`"mergedAt`":`"$oldIso`"}]" '0'
    $rE = Invoke-Watchdog -WatchdogArgs (Get-BaseArgs -Project $projE -StackLog $freshLog -Cpu '10' -Mem '9')
    Assert 'E1 old merge with only DIRTY PRs is not an alert' ($rE.ExitCode -eq 0) "exit=$($rE.ExitCode) out=$($rE.Output)"
    Assert 'E2 last merge age still noted' ($rE.Output -match 'note: last merge #4 120 min ago') $rE.Output

    Write-Host '=== F. session-store db-error note only ==='
    $projF = Join-Path $work 'proj-db-error'
    $env:FAKE_PY_OUT = 'db-error: unable to open database file'
    Set-GhFixture 'db-error' '[{"number":6,"title":"dirty","mergeStateStatus":"DIRTY","isDraft":false,"headRefOid":"ddd"}]' "[{`"number`":4,`"mergedAt`":`"$recentIso`"}]" '0'
    $rF = Invoke-Watchdog -WatchdogArgs (Get-BaseArgs -Project $projF -StackLog $freshLog -Cpu '10' -Mem '9')
    $env:FAKE_PY_OUT = ''
    Assert 'F1 db-error is a note, not an alert' ($rF.ExitCode -eq 0) "exit=$($rF.ExitCode) out=$($rF.Output)"
    Assert 'F2 db-error note present' ($rF.Output -match 'note: session-store limit/error signals \(45m\): db-error:') $rF.Output
}
finally {
    $env:FAKE_GH_MODE = ''
    $env:FAKE_PY_MODE = ''
    $env:FAKE_PY_OUT = ''
    $env:FAKE_ORPHAN_COUNT = ''
    $env:FAKE_GH_DIR = ''
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
