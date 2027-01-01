#Requires -Version 5.1
# cron-single-instance-tests.ps1 - hermetic tests for cron-single-instance.ps1
# (T1174).
#
# Every scenario uses a throwaway lock directory and throwaway fixture scripts
# under the system temp directory: no network, no gh call, no real cron and no
# access to this checkout's .harness state. The helper is dot-sourced for
# object-level assertions and also invoked as a child process to cover the
# real CLI contract (-Script, -ScriptArgs, -CiGate, -Status, exit codes).
#
# Run with either edition:
#   pwsh -NoProfile -File tools/cron-single-instance-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools/cron-single-instance-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$helper = Join-Path $PSScriptRoot 'cron-single-instance.ps1'
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Test-Throws {
    param([scriptblock]$Block)
    try { & $Block | Out-Null; return $false } catch { return $true }
}

# Dot-source BEFORE defining test variables: the helper's param block runs in
# caller scope (same pattern as the other dot-sourceable tools).
. $helper

$root = Join-Path ([System.IO.Path]::GetTempPath()) ('cron-single-instance-tests-' + [guid]::NewGuid().ToString('N'))
$ld = Join-Path $root 'locks'
New-Item -ItemType Directory -Path $ld -Force | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-Fixture {
    param([string]$FileName, [string]$Body)
    $p = Join-Path $root $FileName
    [System.IO.File]::WriteAllText($p, $Body, (New-Object System.Text.UTF8Encoding($true)))
    return $p
}

function New-ManualLock {
    param([string]$LockName, [hashtable]$Meta)
    $p = Join-Path $ld ($LockName + '.lock')
    [System.IO.File]::WriteAllText($p, ($Meta | ConvertTo-Json -Compress), $utf8)
    return $p
}

function Invoke-CronCli {
    param([string[]]$CliArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& $hostExe -NoProfile -File $helper @CliArgs 2>&1)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    $text = (@($out) | ForEach-Object { [string]$_ }) -join "`n"
    return [pscustomobject]@{ Output = $text; ExitCode = $code }
}

$logFile = Join-Path $root 'ran.log'
$okScript = Write-Fixture 'fixture-ok.ps1' (@(
    '$log = Join-Path $PSScriptRoot "ran.log"',
    'Add-Content -LiteralPath $log -Value ("ran:" + ($args -join "|"))',
    'Write-Output ("fixture-ok:" + ($args -join "|"))',
    'exit 0'
) -join "`n")
$failScript = Write-Fixture 'fixture-fail.ps1' "Write-Output 'fixture-fail'`nexit 7"
function Reset-RanLines {
    if (Test-Path -LiteralPath $logFile) { Remove-Item -LiteralPath $logFile -Force }
}
function Get-RanText {
    if (Test-Path -LiteralPath $logFile) { return ((@(Get-Content -LiteralPath $logFile)) -join "`n") }
    return ''
}
Reset-RanLines

Write-Host '== lock path + name validation =='
$p0 = Get-CronLockPath -Name 'merge-queue' -LockDir $ld
Assert 'lock path is <lockdir>/<name>.lock' ($p0 -eq (Join-Path $ld 'merge-queue.lock')) "got $p0"
Assert 'empty name throws' (Test-Throws { Get-CronLockPath -Name '' -LockDir $ld })
Assert 'path traversal name throws' (Test-Throws { Get-CronLockPath -Name '../evil' -LockDir $ld })
Assert 'space in name throws' (Test-Throws { Get-CronLockPath -Name 'a b' -LockDir $ld })
Assert 'dot/underscore/dash names allowed' ((Get-CronLockPath -Name 'a.b_c-1' -LockDir $ld) -eq (Join-Path $ld 'a.b_c-1.lock'))

Write-Host '== acquire / refuse / release =='
$a = Enter-CronSingleInstance -Name 'merge-queue' -StaleAfterSec 900 -LockDir $ld
Assert 'enter acquires fresh lock' ([bool]$a.Acquired) ('reason=' + $a.Reason)
Assert 'lock file created' (Test-Path -LiteralPath $a.LockPath -PathType Leaf)
Assert 'metadata records name/pid/token' (($a.Metadata.name -eq 'merge-queue') -and ([int]$a.Metadata.pid -eq $PID) -and ($a.Token -eq [string]$a.Metadata.token) -and ($a.Token.Length -gt 0))
$st = Get-CronLockStatus -Name 'merge-queue' -LockDir $ld
Assert 'status reports held with live holder' ($st.Held -and ($st.Reason -eq 'held') -and ([int]$st.Holder.pid -eq $PID)) ('reason=' + $st.Reason)
$b = Enter-CronSingleInstance -Name 'merge-queue' -StaleAfterSec 900 -LockDir $ld
Assert 'second enter refused while live owner holds lock' ((-not $b.Acquired) -and ($b.Reason -eq 'held') -and ([int]$b.Holder.pid -eq $PID))
Assert 'refused enter does not replace holder lock' ((Read-CronLockMetadata -Path $a.LockPath).token -eq $a.Token)
Assert 'no leftover temp files after acquire/refuse' (@(Get-ChildItem -LiteralPath $ld -Filter '*.tmp' -Force).Count -eq 0)
$rel = Exit-CronSingleInstance -Lock $a
Assert 'exit releases own lock' ($rel -and -not (Test-Path -LiteralPath $a.LockPath))
$st2 = Get-CronLockStatus -Name 'merge-queue' -LockDir $ld
Assert 'status free after release' ((-not $st2.Held) -and ($st2.Reason -eq 'free'))
Assert 'exit of already-released lock is idempotent' ((Exit-CronSingleInstance -Lock $a) -and -not (Test-Path -LiteralPath $a.LockPath))
Assert 'exit of non-acquired lock is a no-op' (-not (Exit-CronSingleInstance -Lock $b))

Write-Host '== stale-lock expiry: owner dead (probe) + token safety =='
$s1 = Enter-CronSingleInstance -Name 'dead-probe' -LockDir $ld -Now ([datetime]::UtcNow)
$s2 = Enter-CronSingleInstance -Name 'dead-probe' -LockDir $ld -Now ([datetime]::UtcNow) -ProcessProbe { param($m) $false }
Assert 'lock with dead owner is reclaimed' ($s2.Acquired -and ($s2.Token -ne $s1.Token)) ('reason=' + $s2.Reason)
Assert 'old holder token cannot delete reclaimed lock' ((-not (Exit-CronSingleInstance -Lock $s1)) -and (Test-Path -LiteralPath $s2.LockPath -PathType Leaf))
Assert 'reclaimed lock carries new owner token' ((Read-CronLockMetadata -Path $s2.LockPath).token -eq $s2.Token)
[void](Exit-CronSingleInstance -Lock $s2)

Write-Host '== stale-lock expiry: dead pid, pid reuse, age, corrupt =='
$nowUtc = [datetime]::UtcNow
$deadP = New-ManualLock -LockName 'dead-pid' -Meta @{
    name = 'dead-pid'; pid = 2147483647; processStartUtc = '2020-01-01T00:00:00.0000000Z'
    host = $env:COMPUTERNAME; startedAtUtc = $nowUtc.ToString('o'); token = '<redacted>'; script = ''
}
$stDead = Get-CronLockStatus -Name 'dead-pid' -LockDir $ld -StaleAfterSec 900
Assert 'non-existent pid reported stale-owner-dead' ((-not $stDead.Held) -and ($stDead.Reason -eq 'stale-owner-dead')) ('reason=' + $stDead.Reason)
$d = Enter-CronSingleInstance -Name 'dead-pid' -LockDir $ld -StaleAfterSec 900
Assert 'dead-pid lock reclaimed on enter' ($d.Acquired -and ($d.Token -ne '<redacted>'))
[void](Exit-CronSingleInstance -Lock $d)

$reuseP = New-ManualLock -LockName 'pid-reuse' -Meta @{
    name = 'pid-reuse'; pid = $PID; processStartUtc = '2001-01-01T00:00:00.0000000Z'
    host = $env:COMPUTERNAME; startedAtUtc = $nowUtc.ToString('o'); token = '<redacted>'; script = ''
}
$stReuse = Get-CronLockStatus -Name 'pid-reuse' -LockDir $ld -StaleAfterSec 900
Assert 'reused pid (start time mismatch) reported stale-owner-dead' ((-not $stReuse.Held) -and ($stReuse.Reason -eq 'stale-owner-dead')) ('reason=' + $stReuse.Reason)
$r1 = Enter-CronSingleInstance -Name 'pid-reuse' -LockDir $ld -StaleAfterSec 900
Assert 'reused-pid lock reclaimed' ($r1.Acquired -and ($r1.Token -ne '<redacted>'))
[void](Exit-CronSingleInstance -Lock $r1)

$t0 = [datetime]::UtcNow.AddSeconds(-10)
$e1 = Enter-CronSingleInstance -Name 'age-expiry' -LockDir $ld -StaleAfterSec 60 -Now $t0
$stFresh = Get-CronLockStatus -Name 'age-expiry' -LockDir $ld -StaleAfterSec 60 -Now $t0.AddSeconds(30)
Assert 'live unexpired lock is held' ($stFresh.Held -and ($stFresh.AgeSeconds -ge 29))
$stOld = Get-CronLockStatus -Name 'age-expiry' -LockDir $ld -StaleAfterSec 60 -Now $t0.AddSeconds(61)
Assert 'lock older than StaleAfterSec is stale-expired' ((-not $stOld.Held) -and ($stOld.Reason -eq 'stale-expired')) ('reason=' + $stOld.Reason)
$e2 = Enter-CronSingleInstance -Name 'age-expiry' -LockDir $ld -StaleAfterSec 60 -Now $t0.AddSeconds(61)
Assert 'expired lock reclaimed (hung owner)' ($e2.Acquired -and ($e2.Token -ne $e1.Token))
[void](Exit-CronSingleInstance -Lock $e2)
[void](Exit-CronSingleInstance -Lock $e1)

$corruptP = Join-Path $ld 'corrupt.lock'
[System.IO.File]::WriteAllText($corruptP, 'not-json{', $utf8)
$stCor = Get-CronLockStatus -Name 'corrupt' -LockDir $ld
Assert 'corrupt metadata reported stale-invalid-metadata' ((-not $stCor.Held) -and ($stCor.Reason -eq 'stale-invalid-metadata')) ('reason=' + $stCor.Reason)
$c1 = Enter-CronSingleInstance -Name 'corrupt' -LockDir $ld
Assert 'corrupt lock reclaimed' $c1.Acquired
[void](Exit-CronSingleInstance -Lock $c1)
[System.IO.File]::WriteAllText((Join-Path $ld 'empty.lock'), '', $utf8)
$c2 = Enter-CronSingleInstance -Name 'empty' -LockDir $ld
Assert 'empty lock file reclaimed' $c2.Acquired
[void](Exit-CronSingleInstance -Lock $c2)

Write-Host '== lock dir resolution =='
$savedEnvDir = $env:OC_CRON_LOCK_DIR
try {
    $env:OC_CRON_LOCK_DIR = $ld
    Assert 'OC_CRON_LOCK_DIR overrides default lock dir' ((Get-CronLockPath -Name 'envtest') -eq (Join-Path $ld 'envtest.lock'))
    $otherDir = Join-Path $root 'other-locks'
    Assert 'explicit -LockDir wins over env' ((Get-CronLockPath -Name 'envtest' -LockDir $otherDir) -eq (Join-Path $otherDir 'envtest.lock'))
}
finally { $env:OC_CRON_LOCK_DIR = $savedEnvDir }

Write-Host '== CI-in-progress probe (pure, hermetic) =='
$okRollup = '[{"number":12,"statusCheckRollup":[{"name":"selftest","status":"COMPLETED","conclusion":"SUCCESS"},{"name":"build","state":"SUCCESS"}]}]'
$ciOk = Get-PrCiInProgress -RollupJson $okRollup
Assert 'completed checks -> not in progress' ((-not $ciOk.InProgress) -and ($ciOk.PendingCount -eq 0) -and ($ciOk.ProbeError -eq '')) ('err=' + $ciOk.ProbeError)
$pendingRollup = '[{"number":12,"statusCheckRollup":[{"name":"selftest","status":"COMPLETED","conclusion":"SUCCESS"}]},{"number":14,"statusCheckRollup":[{"name":"selftest","status":"IN_PROGRESS","conclusion":null}]}]'
$ciP = Get-PrCiInProgress -RollupJson $pendingRollup
Assert 'IN_PROGRESS check -> in progress' ($ciP.InProgress -and ($ciP.PendingCount -eq 1) -and ([int]$ciP.Pending[0].Pr -eq 14) -and ($ciP.Pending[0].Name -eq 'selftest'))
$ciQueued = Get-PrCiInProgress -RollupJson '[{"number":7,"statusCheckRollup":[{"name":"selftest","status":"QUEUED"}]}]'
Assert 'QUEUED check -> in progress' ($ciQueued.InProgress -and ($ciQueued.PendingCount -eq 1))
$ciGhChecks = Get-PrCiInProgress -RollupJson '[{"name":"build","state":"PENDING","bucket":"pending"}]'
Assert 'gh pr checks pending bucket -> in progress' ($ciGhChecks.InProgress -and ($ciGhChecks.PendingCount -eq 1))
$ciBucketOnly = Get-PrCiInProgress -RollupJson '[{"name":"build","bucket":"pending"}]'
Assert 'bucket pending alone -> in progress' $ciBucketOnly.InProgress
$ciExpected = Get-PrCiInProgress -RollupJson '[{"name":"required","state":"EXPECTED"}]'
Assert 'EXPECTED required check -> in progress' $ciExpected.InProgress
$ciFail = Get-PrCiInProgress -RollupJson '[{"name":"a","state":"FAILURE"},{"name":"b","conclusion":"FAILURE","status":"COMPLETED"}]'
Assert 'completed failed checks are not in progress' (-not $ciFail.InProgress)
$ciEmpty = Get-PrCiInProgress -RollupJson '[]'
Assert 'empty open-PR rollup -> not in progress' ((-not $ciEmpty.InProgress) -and ($ciEmpty.ProbeError -eq ''))
$ciSingle = Get-PrCiInProgress -RollupJson '{"number":5,"statusCheckRollup":[{"name":"x","status":"WAITING"}]}'
Assert 'single PR object shape parsed' ($ciSingle.InProgress -and ([int]$ciSingle.Pending[0].Pr -eq 5))
$ciBad = Get-PrCiInProgress -RollupJson 'not-json'
Assert 'invalid JSON fails closed (InProgress + ProbeError)' ($ciBad.InProgress -and ($ciBad.ProbeError -ne '') -and ($ciBad.PendingCount -eq 0))
$ciNone = Get-PrCiInProgress
Assert 'missing CI source fails closed' ($ciNone.InProgress -and ($ciNone.ProbeError -ne ''))
$rollupFile = Join-Path $root 'rollup.json'
[System.IO.File]::WriteAllText($rollupFile, $pendingRollup, $utf8)
$ciFile = Get-PrCiInProgress -RollupFile $rollupFile
Assert 'RollupFile input parsed' ($ciFile.InProgress -and ($ciFile.PendingCount -eq 1))
$ciObjs = Get-PrCiInProgress -Rollup @([pscustomobject]@{ name = 'y'; state = 'PENDING' })
Assert 'pre-parsed objects parsed' $ciObjs.InProgress
Assert 'Test-PrCiInProgress true when pending' (Test-PrCiInProgress -RollupJson $pendingRollup)
Assert 'Test-PrCiInProgress false when clean' (-not (Test-PrCiInProgress -RollupJson $okRollup))
Assert 'Test-PrCiInProgress fail-closed on bad JSON' (Test-PrCiInProgress -RollupJson 'nope')

Write-Host '== -ScriptArgs tokenizer =='
$toks = @(Split-CronArgumentString -Text '-Alpha -Beta')
Assert 'tokenizer splits whitespace' (($toks.Count -eq 2) -and ($toks[0] -eq '-Alpha') -and ($toks[1] -eq '-Beta'))
$toks2 = @(Split-CronArgumentString -Text '"-Message" "hello world"')
Assert 'tokenizer preserves quoted spaces' (($toks2.Count -eq 2) -and ($toks2[0] -eq '-Message') -and ($toks2[1] -eq 'hello world')) ('got=' + ($toks2 -join '|'))
Assert 'tokenizer ignores blank input' (@(Split-CronArgumentString -Text '   ').Count -eq 0)

Write-Host '== CLI wrapper (child process) =='
Reset-RanLines
$r1 = Invoke-CronCli @('-Name', 'cli-basic', '-LockDir', $ld, '-StaleAfterSec', '900', '-Script', $okScript)
Assert 'cli runs wrapped script (exit 0)' (($r1.ExitCode -eq 0) -and ($r1.Output -match 'fixture-ok')) ('code=' + $r1.ExitCode + ' out=' + $r1.Output)
Assert 'wrapped script actually ran' ((Get-RanText) -match 'ran:')
Assert 'lock released after cli run' (-not (Test-Path -LiteralPath (Join-Path $ld 'cli-basic.lock')))

Reset-RanLines
$r2 = Invoke-CronCli @('-Name', 'cli-args', '-LockDir', $ld, '-Script', $okScript, '-ScriptArgs', '-Alpha -Beta')
Assert 'cli forwards dash-prefixed args via -ScriptArgs string' (($r2.ExitCode -eq 0) -and ($r2.Output -match 'fixture-ok:-Alpha\|-Beta')) ('code=' + $r2.ExitCode + ' out=' + $r2.Output)

$r4 = Invoke-CronCli @('-Name', 'cli-fail', '-LockDir', $ld, '-Script', $failScript)
Assert 'cli propagates wrapped script exit code' (($r4.ExitCode -eq 7) -and ($r4.Output -match 'fixture-fail')) ('code=' + $r4.ExitCode)
Assert 'lock released after failed cli run' (-not (Test-Path -LiteralPath (Join-Path $ld 'cli-fail.lock')))

$held = Enter-CronSingleInstance -Name 'cli-held' -LockDir $ld -StaleAfterSec 900
Reset-RanLines
$r5 = Invoke-CronCli @('-Name', 'cli-held', '-LockDir', $ld, '-StaleAfterSec', '900', '-Script', $okScript)
Assert 'child cli skips while parent holds lock (exit 0)' (($r5.ExitCode -eq 0) -and ($r5.Output -match 'skip') -and ($r5.Output -match ('pid ' + $PID))) ('out=' + $r5.Output)
Assert 'skipped run does not execute wrapped script' ((Get-RanText) -eq '')
Assert 'skipped run leaves holder lock intact' ((Read-CronLockMetadata -Path $held.LockPath).token -eq $held.Token)
$r5b = Invoke-CronCli @('-Name', 'cli-held', '-LockDir', $ld, '-StaleAfterSec', '900', '-Script', $okScript, '-Json')
Assert 'skip -Json emits parseable JSON with Reason lock-held' (($r5b.Output -match '"Reason"\s*:\s*"lock-held"') -and ($r5b.Output -match '"HolderPid"')) ('out=' + $r5b.Output)
[void](Exit-CronSingleInstance -Lock $held)
$r6 = Invoke-CronCli @('-Name', 'cli-held', '-LockDir', $ld, '-StaleAfterSec', '900', '-Script', $okScript)
Assert 'child cli runs once lock is released' (($r6.ExitCode -eq 0) -and ((Get-RanText) -match 'ran:')) ('out=' + $r6.Output)

[void](New-ManualLock -LockName 'cli-stale' -Meta @{
    name = 'cli-stale'; pid = 2147483647; processStartUtc = '2020-01-01T00:00:00.0000000Z'
    host = $env:COMPUTERNAME; startedAtUtc = ([datetime]::UtcNow).ToString('o'); token = '<redacted>'; script = ''
})
Reset-RanLines
$r7 = Invoke-CronCli @('-Name', 'cli-stale', '-LockDir', $ld, '-StaleAfterSec', '900', '-Script', $okScript)
Assert 'cli reclaims crashed-owner lock and runs' (($r7.ExitCode -eq 0) -and ((Get-RanText) -match 'ran:')) ('out=' + $r7.Output)
Assert 'cli removed reclaimed lock after run' (-not (Test-Path -LiteralPath (Join-Path $ld 'cli-stale.lock')))

$held2 = Enter-CronSingleInstance -Name 'cli-status' -LockDir $ld -StaleAfterSec 900
$r8 = Invoke-CronCli @('-Name', 'cli-status', '-LockDir', $ld, '-Status', '-Json')
Assert 'status cli exit 3 while held and JSON reports held' (($r8.ExitCode -eq 3) -and ($r8.Output -match '"Held"\s*:\s*true')) ('code=' + $r8.ExitCode + ' out=' + $r8.Output)
[void](Exit-CronSingleInstance -Lock $held2)
$r9 = Invoke-CronCli @('-Name', 'cli-status', '-LockDir', $ld, '-Status')
Assert 'status cli exit 0 when free' (($r9.ExitCode -eq 0) -and ($r9.Output -match 'free')) ('code=' + $r9.ExitCode + ' out=' + $r9.Output)

$busyFile = Join-Path $root 'rollup-busy.json'
[System.IO.File]::WriteAllText($busyFile, '[{"number":21,"statusCheckRollup":[{"name":"selftest","status":"IN_PROGRESS"}]}]', $utf8)
$cleanFile = Join-Path $root 'rollup-clean.json'
[System.IO.File]::WriteAllText($cleanFile, '[{"number":21,"statusCheckRollup":[{"name":"selftest","status":"COMPLETED","conclusion":"SUCCESS"}]}]', $utf8)
Reset-RanLines
$r10 = Invoke-CronCli @('-Name', 'cli-cigate', '-LockDir', $ld, '-Script', $okScript, '-CiGate', '-RollupFile', $busyFile)
Assert 'CiGate skips run while PR CI in progress (exit 0)' (($r10.ExitCode -eq 0) -and ($r10.Output -match 'skip') -and ($r10.Output -match 'ci-in-progress')) ('out=' + $r10.Output)
Assert 'CiGate-skipped run does not execute wrapped script' ((Get-RanText) -eq '')
Assert 'CiGate-skipped run leaves no lock behind' (-not (Test-Path -LiteralPath (Join-Path $ld 'cli-cigate.lock')))
$r11 = Invoke-CronCli @('-Name', 'cli-cigate', '-LockDir', $ld, '-Script', $okScript, '-CiGate', '-RollupFile', $cleanFile)
Assert 'CiGate runs wrapped script when CI is clean' (($r11.ExitCode -eq 0) -and ((Get-RanText) -match 'ran:')) ('out=' + $r11.Output)
Reset-RanLines
$r12 = Invoke-CronCli @('-Name', 'cli-cigate2', '-LockDir', $ld, '-Script', $okScript, '-CiGate')
Assert 'CiGate fails closed (skip) when CI state is unknown' (($r12.ExitCode -eq 0) -and ($r12.Output -match 'ci-state-unknown') -and ((Get-RanText) -eq '')) ('out=' + $r12.Output)

Write-Host '== CLI usage errors =='
$r13 = Invoke-CronCli @('-LockDir', $ld, '-Script', $okScript)
Assert 'missing -Name exits 2' (($r13.ExitCode -eq 2) -and ($r13.Output -match 'ERROR')) ('code=' + $r13.ExitCode)
$r14 = Invoke-CronCli @('-Name', 'cli-noscript', '-LockDir', $ld)
Assert 'missing -Script exits 2' ($r14.ExitCode -eq 2)
$r15 = Invoke-CronCli @('-Name', 'cli-badscript', '-LockDir', $ld, '-Script', (Join-Path $root 'does-not-exist.ps1'))
Assert 'nonexistent -Script exits 2' ($r15.ExitCode -eq 2)
$r16 = Invoke-CronCli @('-Name', 'bad name!', '-LockDir', $ld, '-Script', $okScript)
Assert 'invalid -Name exits 2' ($r16.ExitCode -eq 2)

try { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue } catch { }
Write-Host ("cron-single-instance-tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
