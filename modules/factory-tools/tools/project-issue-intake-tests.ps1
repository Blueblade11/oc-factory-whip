# project-issue-intake-tests.ps1 - hermetic tests for T304 / issue #350.
#
# Every fixture (project boards, journals, registries, gh/harness stubs) is
# built under a temp directory; no real gh call, network call or registered
# project is touched. The source-project trees are snapshotted (file list +
# SHA-256) before and after dry-run AND -Apply runs and asserted unchanged.
#
# Run with either edition:
#   pwsh modules/factory-tools/tools/project-issue-intake-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/project-issue-intake-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$tool = Join-Path $PSScriptRoot 'project-issue-intake.ps1'
if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { throw "project-issue-intake.ps1 not found beside the tests: $PSScriptRoot" }
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0
$script:Fail = 0
$script:Failures = @()
function T {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "PASS  $Name" }
    else {
        $script:Fail++; $script:Failures += $Name
        Write-Host "FAIL  $Name $Detail" -ForegroundColor Red
    }
}

$work = Join-Path $env:TEMP ('intake-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$script:ScenarioCounter = 0

function New-Dir { param([string]$Path) New-Item -ItemType Directory -Force -Path $Path | Out-Null }

function Write-Text {
    param([string]$Path, [string]$Text)
    $parent = Split-Path -Parent $Path
    if ($parent) { New-Dir $parent }
    Set-Content -LiteralPath $Path -Value $Text -Encoding UTF8
}

function Write-Json {
    param([string]$Path, $Object)
    Write-Text $Path (ConvertTo-Json -InputObject $Object -Depth 10)
}

function Get-TreeSnapshot {
    # Full file list + SHA-256 + size (and directory list) - proves zero writes.
    param([string]$Root)
    if (-not (Test-Path -LiteralPath $Root)) { return '<missing>' }
    $lines = @()
    foreach ($d in @(Get-ChildItem -LiteralPath $Root -Recurse -Directory -Force -ErrorAction Stop | Sort-Object FullName)) {
        $lines += 'D ' + $d.FullName.Substring($Root.Length)
    }
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force -ErrorAction Stop | Sort-Object FullName)) {
        $hash = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
        $lines += ('F {0} {1} {2}' -f $f.FullName.Substring($Root.Length), $f.Length, $hash)
    }
    return ($lines -join "`n")
}

function New-JournalLine {
    param([string]$Cmd, [string]$TaskId, [string]$Detail)
    return ([ordered]@{ at = '2026-01-01T00:00:00Z'; cmd = $Cmd; task = $TaskId; detail = $Detail } | ConvertTo-Json -Compress)
}

function New-Scenario {
    # Base fixture: one project with all four signals, a registry, an issues list.
    param([string]$Name)
    $script:ScenarioCounter++
    $dir = Join-Path $work ("{0:d2}-{1}" -f $script:ScenarioCounter, $Name)
    $proj = Join-Path $dir 'project-alpha'
    $h = Join-Path $proj '.harness'
    New-Dir (Join-Path $h 'evidence\T001')
    Write-Text (Join-Path $h 'evidence\T001\run.log') 'evidence line 1'
    $board = [ordered]@{
        version = 1; project = $proj; maxParallel = 5
        tasks = @(
            [ordered]@{ id = 'T001'; title = 'blocked one'; status = 'Blocked'; attempts = 3; maxAttempts = 3; blockReason = 'gate G6 failed token=ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ012345' },
            [ordered]@{ id = 'T002'; title = 'done'; status = 'Completed'; attempts = 1; maxAttempts = 3 },
            [ordered]@{ id = 'T003'; title = 'failed one'; status = 'Failed'; attempts = 2; maxAttempts = 3; notes = 'stage 3 failed ses_abc123def456' }
        )
    }
    Write-Json (Join-Path $h 'tasks.json') $board
    $journal = @(
        (New-JournalLine 'add' 'T001' 'title=blocked one'),
        (New-JournalLine 'verify-fail' 'T001' "stage=3 result=fail note='flaky' token=ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ012345"),
        (New-JournalLine 'verify-fail' 'T001' "stage=3 result=fail note='flaky again' ses_abc123def456 path=C:\Users\SomeUser\AppData\Local\Basalt-Ada\api-key.txt"),
        (New-JournalLine 'verify-fail' 'T003' "stage=2 result=fail note='once'")
    )
    Write-Text (Join-Path $h 'journal.jsonl') ($journal -join "`n")
    Write-Text (Join-Path $h 'engine-pin') '>=9.0'
    Write-Text (Join-Path $h 'PROJECT.md') "# Project alpha`n`nEngine version: 2.2.5`n"
    $registry = Join-Path $dir 'projects.json'
    Write-Json $registry ([ordered]@{ version = 1; projects = @([ordered]@{ path = $proj }) })
    $issues = Join-Path $dir 'issues.json'
    Write-Json $issues @()
    return [pscustomobject]@{
        Dir      = $dir
        Project  = $proj
        Harness  = $h
        Registry = $registry
        Out      = (Join-Path $dir 'out')
        Issues   = $issues
        StubDir  = (Join-Path $dir 'stubs')
    }
}

function Invoke-Intake {
    param([string]$Registry, [string]$OutDir, [string[]]$Extra = @())
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tool, '-Registry', $Registry, '-EngineVersion', '2.2.5')
    if ($OutDir) { $argList += @('-OutDir', $OutDir) }
    $argList += $Extra
    # Windows PowerShell 5.1 turns native stderr into a terminating error under
    # EA Stop; the child's stderr is expected output here, so capture it.
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & $hostExe @argList 2>&1 | Out-String }
    finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}

function Read-Proposals {
    param([string]$OutDir)
    $path = Join-Path $OutDir 'proposals.json'
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return (Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json)
}

function Get-ProposalList {
    param($Report)
    if ($null -eq $Report) { return @() }
    return @($Report.proposals)
}

function Get-SignalNames {
    param($Report)
    return @(@(Get-ProposalList $Report) | ForEach-Object { [string]$_.signal } | Sort-Object)
}

function New-GhStub {
    # Canned gh: every `issue list` prints the issues file; `issue create` prints a URL.
    param([string]$Dir, [int]$ListExit = 0, [string]$CreateUrl = 'https://github.com/Blueblade11/oc-factory-whip/issues/900')
    New-Dir $Dir
    $issuesPath = Join-Path $Dir 'issues.json'
    if (-not (Test-Path -LiteralPath $issuesPath)) { Write-Json $issuesPath @() }
    $logPath = Join-Path $Dir 'gh-calls.log'
    $code = @"
param()
(@{ tool = 'gh'; args = @(`$args) } | ConvertTo-Json -Compress) | Add-Content -LiteralPath '$logPath'
if (`$args.Count -ge 2 -and `$args[0] -eq 'issue' -and `$args[1] -eq 'list') {
    if (Test-Path -LiteralPath '$issuesPath') { Get-Content -LiteralPath '$issuesPath' -Raw } else { '[]' }
    exit $ListExit
}
if (`$args.Count -ge 2 -and `$args[0] -eq 'issue' -and `$args[1] -eq 'create') {
    Write-Output '$CreateUrl'
    exit 0
}
if (`$args.Count -ge 2 -and `$args[0] -eq 'issue' -and `$args[1] -eq 'comment') {
    Write-Output 'commented'
    exit 0
}
exit 1
"@
    $path = Join-Path $Dir 'gh.ps1'
    Write-Text $path $code
    return $path
}

function New-HarnessStub {
    param([string]$Dir, [int]$ExitCode = 0)
    New-Dir $Dir
    $logPath = Join-Path $Dir 'harness-calls.log'
    $code = @"
`$line = @{ tool = 'harness'; args = @(`$args) } | ConvertTo-Json -Compress
Add-Content -LiteralPath '$logPath' -Value `$line
`$id = ''
for (`$i = 0; `$i -lt `$args.Count; `$i++) { if (`$args[`$i] -eq '-Id') { `$id = `$args[`$i + 1] } }
if ($ExitCode -ne 0) { Write-Error 'stub harness add failure'; exit $ExitCode }
Write-Output "`$id -> Pending"
exit 0
"@
    $path = Join-Path $Dir 'harness.ps1'
    Write-Text $path $code
    return $path
}

function Test-NoSecrets {
    # Asserts a text contains none of the planted secret shapes.
    param([string]$Text)
    foreach ($needle in @('ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ012345', 'ses_abc123def456', 'req_xyz789user', 'user_abc123def456', 'SomeUser', 'api-key')) {
        if ($Text -match [regex]::Escape($needle)) { return $false }
    }
    return $true
}

function New-BoardFixture {
    param([string]$Dir, [string[]]$TaskIds = @())
    $h = Join-Path $Dir '.harness'
    New-Dir $h
    $tasks = @()
    foreach ($id in $TaskIds) { $tasks += [ordered]@{ id = $id; title = $id; status = 'Completed' } }
    Write-Json (Join-Path $h 'tasks.json') ([ordered]@{ version = 1; project = $Dir; maxParallel = 5; tasks = @($tasks) })
    return $Dir
}

function Read-CallLog {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $lines = @()
    foreach ($line in @(Get-Content -LiteralPath $Path)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $lines += ($line | ConvertFrom-Json) } catch { }
    }
    return @($lines)
}

function Format-Call { param($Call) return (@($Call.args) -join ' ') }

try {
    # ========================================================================
    Write-Host 'A. dry-run baseline: all four signals, redacted evidence, zero writes'
    $s = New-Scenario 'baseline'
    $before = Get-TreeSnapshot $s.Project
    $r = Invoke-Intake -Registry $s.Registry -OutDir $s.Out -Extra @('-IssuesJson', $s.Issues)
    $after = Get-TreeSnapshot $s.Project
    $report = Read-Proposals $s.Out
    $signals = Get-SignalNames $report
    T 'A1 exit 0' ($r.Code -eq 0) $r.Out
    T 'A2 source project tree unchanged (dry-run)' ($before -eq $after)
    T 'A3 proposals.json and proposals.md written' ((Test-Path (Join-Path $s.Out 'proposals.json')) -and (Test-Path (Join-Path $s.Out 'proposals.md')))
    T 'A4 four proposals' (@(Get-ProposalList $report).Count -eq 4) (@(Get-ProposalList $report).Count)
    T 'A5 verify-fail-repeat signal' ($signals -contains 'verify-fail-repeat')
    T 'A6 task-blocked signal' ($signals -contains 'task-blocked')
    T 'A7 task-failed signal' ($signals -contains 'task-failed')
    T 'A8 engine-drift signal' ($signals -contains 'engine-drift')
    T 'A9 single verify-fail event does not propose (only one repeat)' (@(Get-ProposalList $report | Where-Object { $_.signal -eq 'verify-fail-repeat' }).Count -eq 1)
    T 'A10 all proposals start as new' (@(Get-ProposalList $report | Where-Object { $_.dedupe.state -ne 'new' }).Count -eq 0)
    $raw = Get-Content -LiteralPath (Join-Path $s.Out 'proposals.json') -Raw
    T 'A11 raw token never appears' ($raw -notmatch 'ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ012345')
    T 'A12 session id never appears' ($raw -notmatch 'ses_abc123def456')
    T 'A13 user name in a path never appears' ($raw -notmatch 'SomeUser')
    T 'A14 secret-bearing path segment redacted' ($raw -notmatch 'api-key')
    T 'A15 redaction marker present' (@(Get-ProposalList $report | Where-Object { $_.evidence -match '<redacted>' }).Count -ge 1)
    T 'A16 no gh call in IssuesJson mode' (-not (Test-Path (Join-Path $s.StubDir 'gh-calls.log')))

    # ========================================================================
    Write-Host 'B. dedupe against a canned issue list'
    $blockedKey = @(Get-ProposalList $report | Where-Object { $_.signal -eq 'task-blocked' })[0].key
    $canned = @([ordered]@{ number = 42; title = "[$blockedKey] Blocked task T001"; state = 'open'; url = 'https://github.com/Blueblade11/oc-factory-whip/issues/42'; body = 'existing' })
    Write-Json $s.Issues $canned
    $outB = Join-Path $s.Dir 'out-dedupe'
    $r = Invoke-Intake -Registry $s.Registry -OutDir $outB -Extra @('-IssuesJson', $s.Issues)
    $reportB = Read-Proposals $outB
    $blocked = @(Get-ProposalList $reportB | Where-Object { $_.key -eq $blockedKey })[0]
    $others = @(Get-ProposalList $reportB | Where-Object { $_.key -ne $blockedKey })
    T 'B1 exit 0' ($r.Code -eq 0) $r.Out
    T 'B2 matching proposal marked duplicate' ($blocked.dedupe.state -eq 'duplicate')
    T 'B3 duplicate records issue number and url' ($blocked.dedupe.issue -eq 42 -and $blocked.dedupe.url -like '*/issues/42')
    T 'B4 non-matching proposals stay new' (@($others | Where-Object { $_.dedupe.state -ne 'new' }).Count -eq 0)

    # ========================================================================
    Write-Host 'C. gh stub: one exact dedupe search per proposal'
    $sC = New-Scenario 'gh-dedupe'
    $ghC = New-GhStub -Dir $sC.StubDir
    # first run to learn the keys, then seed one matching issue
    $r0 = Invoke-Intake -Registry $sC.Registry -OutDir $sC.Out -Extra @('-Gh', $ghC)
    $reportC0 = Read-Proposals $sC.Out
    Remove-Item -LiteralPath (Join-Path $sC.StubDir 'gh-calls.log') -Force -ErrorAction SilentlyContinue
    $keyC = @(Get-ProposalList $reportC0)[0].key
    Write-Json (Join-Path $sC.StubDir 'issues.json') @([ordered]@{ number = 7; title = "[$keyC] seeded"; state = 'open'; url = 'https://github.com/Blueblade11/oc-factory-whip/issues/7'; body = '' })
    $outC = Join-Path $sC.Dir 'out2'
    $rC = Invoke-Intake -Registry $sC.Registry -OutDir $outC -Extra @('-Gh', $ghC)
    $calls = Read-CallLog (Join-Path $sC.StubDir 'gh-calls.log')
    $listCalls = @($calls | Where-Object { @($_.args) -contains 'list' })
    $reportC = Read-Proposals $outC
    $searchedKeys = @($listCalls | ForEach-Object { $a = @($_.args); $a[$a.IndexOf('--search') + 1] })
    T 'C1 first gh-backed run exit 0' ($r0.Code -eq 0) $r0.Out
    T 'C2 second gh-backed run exit 0' ($rC.Code -eq 0) $rC.Out
    T 'C3 one list call per proposal' ($listCalls.Count -eq @(Get-ProposalList $reportC).Count) "$($listCalls.Count)"
    T 'C4 every search term is exactly a proposal key' ((@($searchedKeys | Sort-Object) -join ',') -eq (@(@(Get-ProposalList $reportC) | ForEach-Object { $_.key } | Sort-Object) -join ','))
    T 'C5 --state all and --limit passed' (@($listCalls | Where-Object { (@($_.args) -join ' ') -match '--state all --limit 200' }).Count -eq $listCalls.Count)
    T 'C6 seeded key detected as duplicate' (@(Get-ProposalList $reportC | Where-Object { $_.key -eq $keyC })[0].dedupe.state -eq 'duplicate')

    # ========================================================================
    Write-Host 'D. fail closed: malformed registry'
    $sD = New-Scenario 'bad-registry'
    Write-Text $sD.Registry '{ this is not json'
    $r = Invoke-Intake -Registry $sD.Registry -OutDir $sD.Out -Extra @('-IssuesJson', $sD.Issues)
    T 'D1 exit 2' ($r.Code -eq 2) $r.Out
    T 'D2 nothing written to OutDir' (-not (Test-Path -LiteralPath $sD.Out))
    T 'D3 error mentions the registry' ($r.Out -match 'malformed registry JSON')

    # ========================================================================
    Write-Host 'E. fail closed: malformed board JSON (no dedupe, no apply)'
    $sE = New-Scenario 'bad-board'
    $ghE = New-GhStub -Dir $sE.StubDir
    Write-Text (Join-Path $sE.Harness 'tasks.json') '{ "tasks": [ '
    $before = Get-TreeSnapshot $sE.Project
    $r = Invoke-Intake -Registry $sE.Registry -OutDir $sE.Out -Extra @('-Gh', $ghE)
    $after = Get-TreeSnapshot $sE.Project
    $reportE = Read-Proposals $sE.Out
    T 'E1 exit 1' ($r.Code -eq 1) $r.Out
    T 'E2 source tree unchanged' ($before -eq $after)
    T 'E3 error recorded in proposals.json' (@($reportE.errors).Count -ge 1 -and (@($reportE.errors) -join ' ') -match 'tasks.json is malformed')
    T 'E4 no gh call after a scan error' (-not (Test-Path (Join-Path $sE.StubDir 'gh-calls.log')))

    # ========================================================================
    Write-Host 'F. fail closed: malformed journal line'
    $sF = New-Scenario 'bad-journal'
    Add-Content -LiteralPath (Join-Path $sF.Harness 'journal.jsonl') -Value 'this is not a journal line'
    $r = Invoke-Intake -Registry $sF.Registry -OutDir $sF.Out -Extra @('-IssuesJson', $sF.Issues)
    $reportF = Read-Proposals $sF.Out
    T 'F1 exit 1' ($r.Code -eq 1) $r.Out
    T 'F2 journal line error recorded' ((@($reportF.errors) -join ' ') -match 'journal.jsonl line 5 is not valid JSON')

    # ========================================================================
    Write-Host 'G. fail closed: dedupe query failure (no apply side effects)'
    $sG = New-Scenario 'dedupe-fail'
    $ghG = New-GhStub -Dir $sG.StubDir -ListExit 1
    $boardG = New-BoardFixture (Join-Path $sG.Dir 'board') @('T003')
    $harnessG = New-HarnessStub (Join-Path $sG.Dir 'harness-stub')
    $before = Get-TreeSnapshot $sG.Project
    $r = Invoke-Intake -Registry $sG.Registry -OutDir $sG.Out -Extra @('-Gh', $ghG, '-Apply', '-ApprovedBy', 'tester', '-BoardProject', $boardG, '-Harness', $harnessG)
    $after = Get-TreeSnapshot $sG.Project
    $calls = Read-CallLog (Join-Path $sG.StubDir 'gh-calls.log')
    T 'G1 exit 1' ($r.Code -eq 1) $r.Out
    T 'G2 source tree unchanged' ($before -eq $after)
    T 'G3 no issue create attempted' (@($calls | Where-Object { (@($_.args) -join ' ') -match '^issue create' }).Count -eq 0)
    T 'G4 no harness add attempted' (-not (Test-Path (Join-Path (Join-Path $sG.Dir 'harness-stub') 'harness-calls.log')))
    T 'G5 no apply receipt written' (-not (Test-Path (Join-Path $sG.Out 'apply-receipt.json')))

    # ========================================================================
    Write-Host 'H. -Apply: exact issue + board calls, compact ack, zero project writes'
    $sH = New-Scenario 'apply'
    $ghH = New-GhStub -Dir $sH.StubDir
    $boardH = New-BoardFixture (Join-Path $sH.Dir 'board') @('T003')
    $harnessH = New-HarnessStub (Join-Path $sH.Dir 'harness-stub')
    $before = Get-TreeSnapshot $sH.Project
    $boardBefore = Get-TreeSnapshot $boardH
    $r = Invoke-Intake -Registry $sH.Registry -OutDir $sH.Out -Extra @('-Gh', $ghH, '-Apply', '-ApprovedBy', 'tester', '-BoardProject', $boardH, '-Harness', $harnessH)
    $after = Get-TreeSnapshot $sH.Project
    $boardAfter = Get-TreeSnapshot $boardH
    $ghCalls = Read-CallLog (Join-Path $sH.StubDir 'gh-calls.log')
    $hCalls = Read-CallLog (Join-Path (Join-Path $sH.Dir 'harness-stub') 'harness-calls.log')
    $creates = @($ghCalls | Where-Object { (@($_.args) -join ' ') -match '^issue create' })
    $acks = @(Get-Content -LiteralPath (Join-Path $sH.Out 'ack.txt') | Where-Object { $_ })
    $receipt = Get-Content -LiteralPath (Join-Path $sH.Out 'apply-receipt.json') -Raw | ConvertFrom-Json
    T 'H1 exit 0' ($r.Code -eq 0) $r.Out
    T 'H2 source project tree unchanged (apply)' ($before -eq $after)
    T 'H3 board untouched by the intake itself (all writes go through harness)' ($boardBefore -eq $boardAfter)
    T 'H4 four issues created' ($creates.Count -eq 4) "$($creates.Count)"
    T 'H5 four board tasks added' ($hCalls.Count -eq 4) "$($hCalls.Count)"
    T 'H6 ack lines are compact (URL + board id + status only)' ($acks.Count -eq 4 -and @($acks | Where-Object { $_ -notmatch '^ACK \S+ board=T\d{3} status=filed$' }).Count -eq 0) ($acks -join ' | ')
    T 'H7 ack carries no evidence or intake key' (@($acks | Where-Object { $_ -match 'stage=|blockReason|intake-' }).Count -eq 0)
    T 'H8 every created title carries a proposal key' (@($creates | Where-Object { $t = @($_.args); $title = $t[$t.IndexOf('--title') + 1]; $title -notmatch '^\[intake-[a-z0-9-]+\] ' }).Count -eq 0)
    T 'H9 created issue bodies carry no premature board link' (@($creates | Where-Object { $t = @($_.args); $body = $t[$t.IndexOf('--body') + 1]; $body -match 'Board task:' }).Count -eq 0)
    $comments = @($ghCalls | Where-Object { (@($_.args) -join ' ') -match '^issue comment' })
    T 'H9b cross-link comment posted per filed issue with the real board id' ($comments.Count -eq 4 -and @($comments | Where-Object { $t = @($_.args); $body = $t[$t.IndexOf('--body') + 1]; $body -notmatch 'Board task: `T\d{3}`' }).Count -eq 0) "$($comments.Count)"
    T 'H10 every board task references its issue URL' (@($hCalls | Where-Object { (@($_.args) -join ' ') -notmatch 'https://github.com/Blueblade11/oc-factory-whip/issues/900' }).Count -eq 0)
    T 'H11 board ids are sequential from the next free id' ((@($hCalls | ForEach-Object { $a = @($_.args); $a[$a.IndexOf('-Id') + 1] }) -join ',') -eq 'T004,T005,T006,T007')
    T 'H12 board task descriptions are single-line' (@($hCalls | Where-Object { $a = @($_.args); $d = $a[$a.IndexOf('-Desc') + 1]; $d -match "`n" }).Count -eq 0)
    T 'H13 receipt records four filed results' (@($receipt.results).Count -eq 4 -and @($receipt.results | Where-Object { $_.status -ne 'filed' }).Count -eq 0)
    T 'H14 receipt stores the approval identity' ($receipt.approvedBy -eq 'tester')

    # ========================================================================
    Write-Host 'I. -Apply guards: approval required, invalid board refused'
    $sI = New-Scenario 'apply-guards'
    $ghI = New-GhStub -Dir $sI.StubDir
    $boardI = New-BoardFixture (Join-Path $sI.Dir 'board') @()
    $harnessI = New-HarnessStub (Join-Path $sI.Dir 'harness-stub')
    $r = Invoke-Intake -Registry $sI.Registry -OutDir $sI.Out -Extra @('-Gh', $ghI, '-Apply', '-BoardProject', $boardI, '-Harness', $harnessI)
    T 'I1 -Apply without -ApprovedBy exits 2' ($r.Code -eq 2) $r.Out
    T 'I2 no gh call without approval' (-not (Test-Path (Join-Path $sI.StubDir 'gh-calls.log')))
    $r = Invoke-Intake -Registry $sI.Registry -OutDir $sI.Out -Extra @('-Gh', $ghI, '-Apply', '-ApprovedBy', 'tester', '-BoardProject', (Join-Path $sI.Dir 'no-such-board'), '-Harness', $harnessI)
    T 'I3 missing board project exits 2' ($r.Code -eq 2) $r.Out
    T 'I4 no gh call with an invalid board' (-not (Test-Path (Join-Path $sI.StubDir 'gh-calls.log')))

    # ========================================================================
    Write-Host 'J. -Apply refuses a board that IS the source project'
    $sJ = New-Scenario 'board-is-source'
    $ghJ = New-GhStub -Dir $sJ.StubDir
    $harnessJ = New-HarnessStub (Join-Path $sJ.Dir 'harness-stub')
    $before = Get-TreeSnapshot $sJ.Project
    $r = Invoke-Intake -Registry $sJ.Registry -OutDir $sJ.Out -Extra @('-Gh', $ghJ, '-Apply', '-ApprovedBy', 'tester', '-BoardProject', $sJ.Project, '-Harness', $harnessJ)
    $after = Get-TreeSnapshot $sJ.Project
    $acks = @(Get-Content -LiteralPath (Join-Path $sJ.Out 'ack.txt') | Where-Object { $_ })
    $ghCalls = Read-CallLog (Join-Path $sJ.StubDir 'gh-calls.log')
    T 'J1 exit 0 (safety refusal, not a failure)' ($r.Code -eq 0) $r.Out
    T 'J2 source tree unchanged' ($before -eq $after)
    T 'J3 every ack is refused-board-is-source' ($acks.Count -eq 4 -and @($acks | Where-Object { $_ -match 'status=refused-board-is-source$' }).Count -eq 4) ($acks -join ' | ')
    T 'J4 no issue create for refused proposals' (@($ghCalls | Where-Object { (@($_.args) -join ' ') -match '^issue create' }).Count -eq 0)
    T 'J5 no harness add for refused proposals' (-not (Test-Path (Join-Path (Join-Path $sJ.Dir 'harness-stub') 'harness-calls.log')))

    # ========================================================================
    Write-Host 'K. OutDir must stay outside the project'
    $sK = New-Scenario 'outdir-inside'
    $inside = Join-Path $sK.Project 'intake-out'
    $before = Get-TreeSnapshot $sK.Project
    $r = Invoke-Intake -Registry $sK.Registry -OutDir $inside -Extra @('-IssuesJson', $sK.Issues)
    $after = Get-TreeSnapshot $sK.Project
    T 'K1 exit 2' ($r.Code -eq 2) $r.Out
    T 'K2 nothing created inside the project' ($before -eq $after -and -not (Test-Path -LiteralPath $inside))
    T 'K3 error explains the isolation rule' ($r.Out -match 'OutDir must be outside every registered project')

    # ========================================================================
    Write-Host 'L. manual candidate files'
    $sL = New-Scenario 'manual'
    $cand = Join-Path $sL.Dir 'candidate.json'
    Write-Json $cand @(
        [ordered]@{ title = 'Manual improvement idea'; evidence = 'token=ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ012345'; body = 'Do the thing carefully.' },
        [ordered]@{ title = 'Second idea'; key = 'custom-key'; evidence = 'plain' }
    )
    $r = Invoke-Intake -Registry $sL.Registry -OutDir $sL.Out -Extra @('-IssuesJson', $sL.Issues, '-Candidates', $cand)
    $reportL = Read-Proposals $sL.Out
    $manual = @(Get-ProposalList $reportL | Where-Object { $_.signal -eq 'manual' })
    T 'L1 exit 0' ($r.Code -eq 0) $r.Out
    T 'L2 both manual candidates became proposals' ($manual.Count -eq 2) "$($manual.Count)"
    T 'L3 default manual key is derived and prefixed' (@($manual | Where-Object { $_.key -match '^intake-manual-[0-9a-f]{6}$' }).Count -eq 1)
    T 'L4 explicit manual key honoured' (@($manual | Where-Object { $_.key -eq 'intake-manual-custom-key' }).Count -eq 1)
    T 'L5 manual evidence redacted' (((@($manual | Where-Object { $_.key -match '^intake-manual-[0-9a-f]{6}$' })[0].evidence)) -notmatch 'ghp_')

    # ========================================================================
    Write-Host 'M. determinism (same input -> identical files)'
    $sM = New-Scenario 'determinism'
    $outM1 = Join-Path $sM.Dir 'out1'
    $outM2 = Join-Path $sM.Dir 'out2'
    $null = Invoke-Intake -Registry $sM.Registry -OutDir $outM1 -Extra @('-IssuesJson', $sM.Issues)
    $null = Invoke-Intake -Registry $sM.Registry -OutDir $outM2 -Extra @('-IssuesJson', $sM.Issues)
    $j1 = Get-Content -LiteralPath (Join-Path $outM1 'proposals.json') -Raw
    $j2 = Get-Content -LiteralPath (Join-Path $outM2 'proposals.json') -Raw
    $m1 = Get-Content -LiteralPath (Join-Path $outM1 'proposals.md') -Raw
    $m2 = Get-Content -LiteralPath (Join-Path $outM2 'proposals.md') -Raw
    T 'M1 proposals.json is byte-identical across runs' ($j1 -eq $j2)
    T 'M2 proposals.md is byte-identical across runs' ($m1 -eq $m2)

    # ========================================================================
    Write-Host 'N. multiple projects: clean project silent, registered-but-missing fails closed'
    $sN = New-Scenario 'multi'
    $beta = Join-Path $sN.Dir 'project-beta'
    $bh = Join-Path $beta '.harness'
    New-Dir $bh
    Write-Json (Join-Path $bh 'tasks.json') ([ordered]@{ version = 1; project = $beta; maxParallel = 5; tasks = @() })
    Write-Text (Join-Path $bh 'journal.jsonl') ''
    Write-Json $sN.Registry ([ordered]@{ version = 1; projects = @([ordered]@{ path = $sN.Project }, [ordered]@{ path = $beta }) })
    $beforeAlpha = Get-TreeSnapshot $sN.Project
    $beforeBeta = Get-TreeSnapshot $beta
    $r = Invoke-Intake -Registry $sN.Registry -OutDir $sN.Out -Extra @('-IssuesJson', $sN.Issues)
    $afterAlpha = Get-TreeSnapshot $sN.Project
    $afterBeta = Get-TreeSnapshot $beta
    $reportN = Read-Proposals $sN.Out
    T 'N1 exit 0' ($r.Code -eq 0) $r.Out
    T 'N2 both project trees unchanged' ($beforeAlpha -eq $afterAlpha -and $beforeBeta -eq $afterBeta)
    T 'N3 clean project contributes no proposal' (@(@(Get-ProposalList $reportN) | Where-Object { $_.projectName -eq 'project-beta' }).Count -eq 0)
    T 'N4 alpha contributes all four' (@(@(Get-ProposalList $reportN) | Where-Object { $_.projectName -eq 'project-alpha' }).Count -eq 4)
    Write-Json $sN.Registry ([ordered]@{ version = 1; projects = @([ordered]@{ path = $sN.Project }, [ordered]@{ path = (Join-Path $sN.Dir 'gone-project') }) })
    $outN2 = Join-Path $sN.Dir 'out-missing'
    $r = Invoke-Intake -Registry $sN.Registry -OutDir $outN2 -Extra @('-IssuesJson', $sN.Issues)
    $reportN2 = Read-Proposals $outN2
    T 'N5 missing registered project exits 1' ($r.Code -eq 1) $r.Out
    T 'N6 missing project reported, not skipped silently' ((@($reportN2.errors) -join ' ') -match 'not a readable directory')

    # ========================================================================
    Write-Host 'O. engine drift semantics'
    $sO = New-Scenario 'drift'
    Write-Text (Join-Path $sO.Harness 'engine-pin') '>=2.0'
    $r = Invoke-Intake -Registry $sO.Registry -OutDir (Join-Path $sO.Dir 'out-min') -Extra @('-IssuesJson', $sO.Issues)
    $repMin = Read-Proposals (Join-Path $sO.Dir 'out-min')
    Write-Text (Join-Path $sO.Harness 'engine-pin') '2.2.5'
    $r = Invoke-Intake -Registry $sO.Registry -OutDir (Join-Path $sO.Dir 'out-exact') -Extra @('-IssuesJson', $sO.Issues)
    $repExact = Read-Proposals (Join-Path $sO.Dir 'out-exact')
    Write-Text (Join-Path $sO.Harness 'engine-pin') '2.2.4'
    $r = Invoke-Intake -Registry $sO.Registry -OutDir (Join-Path $sO.Dir 'out-old') -Extra @('-IssuesJson', $sO.Issues)
    $repOld = Read-Proposals (Join-Path $sO.Dir 'out-old')
    T 'O1 satisfied minimum pin: no drift' ((Get-SignalNames $repMin) -notcontains 'engine-drift')
    T 'O2 matching exact pin: no drift' ((Get-SignalNames $repExact) -notcontains 'engine-drift')
    T 'O3 stale exact pin: drift' ((Get-SignalNames $repOld) -contains 'engine-drift')

    # ========================================================================
    Write-Host 'P. usage errors'
    $sP = New-Scenario 'usage'
    $r = Invoke-Intake -Registry $sP.Registry -OutDir ''
    T 'P1 missing -OutDir exits 2' ($r.Code -eq 2) $r.Out
    $r = Invoke-Intake -Registry $sP.Registry -OutDir $sP.Out -Extra @('-IssuesJson', $sP.Issues, '-Limit', '0')
    T 'P2 non-positive -Limit exits 2' ($r.Code -eq 2) $r.Out
    # ========================================================================
    Write-Host 'Q. -Apply: failing harness add emits no stale board id/link'
    $sQ = New-Scenario 'apply-board-fail'
    $ghQ = New-GhStub -Dir $sQ.StubDir
    $boardQ = New-BoardFixture (Join-Path $sQ.Dir 'board') @()
    $harnessQ = New-HarnessStub -Dir (Join-Path $sQ.Dir 'harness-stub') -ExitCode 1
    $boardBeforeQ = Get-TreeSnapshot $boardQ
    $r = Invoke-Intake -Registry $sQ.Registry -OutDir $sQ.Out -Extra @('-Gh', $ghQ, '-Apply', '-ApprovedBy', 'tester', '-BoardProject', $boardQ, '-Harness', $harnessQ)
    $acksQ = @(Get-Content -LiteralPath (Join-Path $sQ.Out 'ack.txt') | Where-Object { $_ })
    $receiptQ = Get-Content -LiteralPath (Join-Path $sQ.Out 'apply-receipt.json') -Raw | ConvertFrom-Json
    $ghCallsQ = Read-CallLog (Join-Path $sQ.StubDir 'gh-calls.log')
    $createsQ = @($ghCallsQ | Where-Object { (@($_.args) -join ' ') -match '^issue create' })
    $firstQ = @($receiptQ.results)[0]
    T 'Q1 exit 1' ($r.Code -eq 1) $r.Out
    T 'Q2 failed add ack says uncreated, never a board id' ($acksQ[0] -match '^ACK \S+ board=uncreated status=failed-board-add$') $acksQ[0]
    T 'Q3 remaining proposals are not attempted' (@($acksQ | Where-Object { $_ -match 'status=not-attempted$' }).Count -eq 3)
    T 'Q4 receipt has no boardId and labels the board uncreated' ($null -eq $firstQ.boardId -and $firstQ.boardStatus -eq 'uncreated')
    T 'Q5 receipt records the failure detail' ($firstQ.failure -match 'harness add failed')
    T 'Q6 no cross-link comment after a failed add' (@($ghCallsQ | Where-Object { (@($_.args) -join ' ') -match '^issue comment' }).Count -eq 0)
    T 'Q7 the created issue body carries no board link' ($createsQ.Count -eq 1 -and @($createsQ | Where-Object { $t = @($_.args); $body = $t[$t.IndexOf('--body') + 1]; $body -match 'Board task:' }).Count -eq 0)
    T 'Q8 board tree unchanged (no direct board write)' ($boardBeforeQ -eq (Get-TreeSnapshot $boardQ))

    # ========================================================================
    Write-Host 'R. -Apply requires a non-blank approval'
    $sR = New-Scenario 'blank-approval'
    $ghR = New-GhStub -Dir $sR.StubDir
    $boardR = New-BoardFixture (Join-Path $sR.Dir 'board') @()
    $harnessR = New-HarnessStub -Dir (Join-Path $sR.Dir 'harness-stub')
    $r = Invoke-Intake -Registry $sR.Registry -OutDir $sR.Out -Extra @('-Gh', $ghR, '-Apply', '-ApprovedBy', ' ', '-BoardProject', $boardR, '-Harness', $harnessR)
    T 'R1 whitespace-only approval exits 2' ($r.Code -eq 2) $r.Out
    T 'R2 zero writes (no OutDir)' (-not (Test-Path -LiteralPath $sR.Out))
    T 'R3 no gh call' (-not (Test-Path (Join-Path $sR.StubDir 'gh-calls.log')))
    T 'R4 no harness call' (-not (Test-Path (Join-Path (Join-Path $sR.Dir 'harness-stub') 'harness-calls.log')))

    # ========================================================================
    Write-Host 'S. manual candidate free text is fully redacted (proposals + issue body)'
    $sS = New-Scenario 'manual-redaction'
    $secrets = 'token=ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ012345 ses_abc123def456 req_xyz789user user_abc123def456 path=C:\Users\SomeUser\AppData\Local\Basalt-Ada\api-key.txt'
    $candS = Join-Path $sS.Dir 'candidate.json'
    Write-Json $candS ([ordered]@{ title = 'Redaction check'; body = "Please fix: $secrets"; evidence = "evidence: $secrets" })
    $outS = Join-Path $sS.Dir 'out-dry'
    $r = Invoke-Intake -Registry $sS.Registry -OutDir $outS -Extra @('-IssuesJson', $sS.Issues, '-Candidates', $candS)
    $rawS = Get-Content -LiteralPath (Join-Path $outS 'proposals.json') -Raw
    $reportS = Read-Proposals $outS
    $manualS = @(Get-ProposalList $reportS | Where-Object { $_.signal -eq 'manual' })[0]
    T 'S1 exit 0' ($r.Code -eq 0) $r.Out
    T 'S2 no secret shape survives in proposals.json' (Test-NoSecrets $rawS)
    T 'S3 manual action and body are redacted' ($manualS.action -match '<redacted>' -and $manualS.body -match '<redacted>')
    $ghS = New-GhStub -Dir $sS.StubDir
    $boardS = New-BoardFixture (Join-Path $sS.Dir 'board') @()
    $harnessS = New-HarnessStub -Dir (Join-Path $sS.Dir 'harness-stub')
    $outS2 = Join-Path $sS.Dir 'out-apply'
    $r = Invoke-Intake -Registry $sS.Registry -OutDir $outS2 -Extra @('-Gh', $ghS, '-Apply', '-ApprovedBy', 'tester', '-BoardProject', $boardS, '-Harness', $harnessS, '-Candidates', $candS)
    $callsS = Read-CallLog (Join-Path $sS.StubDir 'gh-calls.log')
    $createsS = @($callsS | Where-Object { (@($_.args) -join ' ') -match '^issue create' })
    $allBodies = (@($createsS | ForEach-Object { $t = @($_.args); $t[$t.IndexOf('--body') + 1] }) -join "`n")
    $manualCreate = @($createsS | Where-Object { $t = @($_.args); $t[$t.IndexOf('--title') + 1] -match 'Redaction check' })
    T 'S4 apply filed every proposal' ($createsS.Count -eq 5) "$($createsS.Count)"
    T 'S5 no secret shape survives in any captured issue body' (Test-NoSecrets $allBodies)
    T 'S6 captured manual issue body is redacted' ($manualCreate.Count -eq 1 -and (@($manualCreate | ForEach-Object { $t = @($_.args); $t[$t.IndexOf('--body') + 1] }) -join ' ') -match '<redacted>')
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    Write-Host ("Failed: " + ($script:Failures -join ', '))
    exit 1
}
exit 0
