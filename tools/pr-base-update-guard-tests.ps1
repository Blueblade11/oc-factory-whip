#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for T1190 pr-base-update-guard.ps1.

.DESCRIPTION
    Proves, with no network and injectable -PrJson / -GhExe:
      * at most ONE update-branch is permitted per pass (13 BEHIND PRs -> one)
      * refusal when ANY open PR has head CI IN_PROGRESS/PENDING
      * the exact expected_head_sha of the chosen PR is emitted / passed
      * explicit -Pr selection, NO_ACTION, malformed input fail-closed
      * injectable -GhExe list + -Execute single update-branch call
      * pass ledger quota (one permit per PassId)
#>
$ErrorActionPreference = 'Stop'
$script:pass = 0
$script:fail = 0

function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" }
}

$guardPath = Join-Path $PSScriptRoot 'pr-base-update-guard.ps1'

function Invoke-Guard {
    param([string[]]$GArgs)
    $ps = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = @()
    $code = 1
    try {
        $out = @(& $ps -NoProfile -ExecutionPolicy Bypass -File $guardPath @GArgs 2>&1)
        if ($null -ne $LASTEXITCODE) { $code = [int]$LASTEXITCODE }
    }
    finally { $ErrorActionPreference = $old }
    $text = (@($out) | ForEach-Object { [string]$_ }) -join "`n"
    return [pscustomobject]@{ Code = $code; Out = $text }
}

function Get-Result {
    param($Run)
    if (-not $Run -or -not $Run.Out) { return $null }
    try { return ($Run.Out | ConvertFrom-Json) } catch { return $null }
}

function Write-Fixture {
    param([string]$Path, $Obj)
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, ($Obj | ConvertTo-Json -Depth 10), $enc)
}

$okChecks = @(
    @{ __typename = 'CheckRun'; status = 'COMPLETED'; conclusion = 'SUCCESS' }
)
$skippedChecks = @(
    @{ __typename = 'CheckRun'; status = 'COMPLETED'; conclusion = 'SKIPPED' },
    @{ __typename = 'StatusContext'; state = 'SUCCESS' }
)

function New-PrFixture {
    param(
        [int]$Number,
        [string]$State = 'OPEN',
        [string]$Sha = '',
        [string]$MergeState = 'BEHIND',
        $Rollup = $null,
        [bool]$NeedsUpdate = $false
    )
    if (-not $Sha) { $Sha = ('{0:x40}' -f $Number) }
    if ($null -eq $Rollup) { $Rollup = @(@{ __typename = 'CheckRun'; status = 'COMPLETED'; conclusion = 'SUCCESS' }) }
    $o = [ordered]@{
        number           = $Number
        state            = $State
        headRefOid       = $Sha
        mergeStateStatus = $MergeState
        statusCheckRollup = $Rollup
    }
    if ($NeedsUpdate) { $o['needsUpdate'] = $true }
    return $o
}

$tmp = Join-Path $env:TEMP ("prbug-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null

# Hermetic fake gh (injectable -GhExe). No network; records every invocation.
$stubPath = Join-Path $tmp 'fake-gh.ps1'
$stubText = @'
$Rest = @($args)
$log = $env:FAKE_GH_LOG
if ($log) { [System.IO.File]::AppendAllText($log, (($Rest -join ' ') + "`n")) }
if ($Rest.Length -ge 2 -and $Rest[0] -eq 'pr' -and $Rest[1] -eq 'list') {
    if ($env:FAKE_GH_LIST_FAIL -eq '1') { Write-Error 'simulated gh list failure' -ErrorAction Continue; exit 1 }
    if ($env:FAKE_GH_LIST_JSON) { [System.IO.File]::ReadAllText($env:FAKE_GH_LIST_JSON) }
    exit 0
}
if ($Rest.Length -ge 2 -and $Rest[0] -eq 'pr' -and $Rest[1] -eq 'update-branch') {
    if ($env:FAKE_GH_UPDATE_EXIT) {
        $c = 1
        try { $c = [int]$env:FAKE_GH_UPDATE_EXIT } catch { $c = 1 }
        if ($c -ne 0) { Write-Error 'simulated update-branch failure' -ErrorAction Continue; exit $c }
    }
    Write-Output 'Updated pull request'
    exit 0
}
exit 9
'@
[System.IO.File]::WriteAllText($stubPath, $stubText, (New-Object System.Text.UTF8Encoding($false)))

$prevLog = $env:FAKE_GH_LOG
$prevListJson = $env:FAKE_GH_LIST_JSON
$prevListFail = $env:FAKE_GH_LIST_FAIL
$prevUpdateExit = $env:FAKE_GH_UPDATE_EXIT
$ghLog = Join-Path $tmp 'gh.log'
$env:FAKE_GH_LOG = $ghLog
$env:FAKE_GH_LIST_JSON = ''
$env:FAKE_GH_LIST_FAIL = ''
$env:FAKE_GH_UPDATE_EXIT = ''

try {
    # --- (1) 13 BEHIND PRs, green CI: at most ONE update permitted, exact sha -------------
    $prs13 = @()
    for ($n = 101; $n -le 113; $n++) {
        $rollup = $okChecks
        if ($n -eq 104) { $rollup = @(@{ state = 'SUCCESS' }) }
        if ($n -eq 105) { $rollup = @() }
        if ($n -eq 106) { $rollup = $skippedChecks }
        $prs13 += (New-PrFixture -Number $n -Sha ("A1B2C3D4E5F60718293A4B5C6D7E8F90123{0:d4}" -f $n) -MergeState 'BEHIND' -Rollup $rollup)
    }
    $f13 = Join-Path $tmp 'prs13.json'
    Write-Fixture -Path $f13 -Obj $prs13

    $r1 = Invoke-Guard @('-PrJson', $f13)
    $j1 = Get-Result $r1
    Assert '13 BEHIND PRs: exit 0 ALLOW' ($r1.Code -eq 0 -and $j1 -and $j1.verdict -eq 'ALLOW') ("code=$($r1.Code) out=$($r1.Out)")
    Assert '13 BEHIND PRs: permits exactly ONE update' ($j1 -and $j1.permitted_updates -eq 1 -and $j1.permit -eq $true -and $j1.action -eq 'update-branch')
    Assert 'deterministic lowest-numbered PR chosen (101)' ($j1 -and $j1.chosen_pr -eq 101)
    $expectSha101 = 'A1B2C3D4E5F60718293A4B5C6D7E8F90123' + '0101'
    Assert 'emits exact expected_head_sha (case preserved)' ($j1 -and $j1.expected_head_sha -ceq $expectSha101) ("got=$($j1.expected_head_sha)")
    Assert 'command uses exact expected_head_sha' ($j1 -and (@($j1.command) -join ' ') -ceq ("pr update-branch 101 --expected-head-sha " + $expectSha101)) ("got=$((@($j1.command)) -join ' ')")
    Assert '12 candidates deferred (never cascaded)' ($j1 -and @($j1.deferred_prs).Count -eq 12 -and (@($j1.deferred_prs) -contains 102) -and (@($j1.deferred_prs) -contains 113))
    Assert 'all 13 open PRs reported' ($j1 -and @($j1.open_prs).Count -eq 13)
    Assert 'plan mode does not execute' ($j1 -and $j1.executed -eq $false -and $j1.execute_exit_code -eq $null)

    # --- (2) explicit -Pr picks that PR and its exact sha ---------------------------------
    $r2 = Invoke-Guard @('-PrJson', $f13, '-Pr', '107')
    $j2 = Get-Result $r2
    $expectSha107 = 'A1B2C3D4E5F60718293A4B5C6D7E8F90123' + '0107'
    Assert 'explicit -Pr 107 allowed' ($r2.Code -eq 0 -and $j2 -and $j2.verdict -eq 'ALLOW' -and $j2.chosen_pr -eq 107) ("code=$($r2.Code) out=$($r2.Out)")
    Assert 'explicit -Pr emits exact sha for 107' ($j2 -and $j2.expected_head_sha -ceq $expectSha107)
    Assert 'explicit -Pr still permits only one update' ($j2 -and $j2.permitted_updates -eq 1)

    # --- (3) open PR with head CI IN_PROGRESS refuses the whole pass ----------------------
    $prsPend = @(
        (New-PrFixture -Number 201 -Sha 'bbbb000000000000000000000000000000000201' -MergeState 'BEHIND'),
        (New-PrFixture -Number 202 -Sha 'bbbb000000000000000000000000000000000202' -MergeState 'BEHIND' -Rollup @(
            @{ __typename = 'CheckRun'; status = 'COMPLETED'; conclusion = 'SUCCESS' },
            @{ __typename = 'CheckRun'; status = 'IN_PROGRESS'; conclusion = $null }
        ))
    )
    $fPend = Join-Path $tmp 'prs-inprogress.json'
    Write-Fixture -Path $fPend -Obj $prsPend
    $r3 = Invoke-Guard @('-PrJson', $fPend)
    $j3 = Get-Result $r3
    Assert 'IN_PROGRESS on any open PR: exit 4 REFUSE' ($r3.Code -eq 4 -and $j3 -and $j3.verdict -eq 'REFUSE' -and $j3.reason -eq 'ci_in_progress') ("code=$($r3.Code) out=$($r3.Out)")
    Assert 'IN_PROGRESS refusal permits zero updates' ($j3 -and $j3.permit -eq $false -and $j3.permitted_updates -eq 0 -and $j3.action -eq 'none' -and $null -eq $j3.chosen_pr -and $j3.expected_head_sha -eq '')
    Assert 'IN_PROGRESS blocker names PR 202' ($j3 -and @($j3.ci_blockers).Count -eq 1 -and $j3.ci_blockers[0].pr -eq 202 -and (@($j3.ci_blockers[0].states) -contains 'IN_PROGRESS'))
    Assert 'IN_PROGRESS refusal blocks even explicit -Pr' ((Invoke-Guard @('-PrJson', $fPend, '-Pr', '201')).Code -eq 4)

    # --- (4) GraphQL rollup object state PENDING refuses ----------------------------------
    $prsGql = @(
        (New-PrFixture -Number 301 -Sha 'cccc000000000000000000000000000000000301' -MergeState 'BEHIND' -Rollup @{ state = 'PENDING' })
    )
    $fGql = Join-Path $tmp 'prs-pending.json'
    Write-Fixture -Path $fGql -Obj $prsGql
    $r4 = Invoke-Guard @('-PrJson', $fGql)
    $j4 = Get-Result $r4
    Assert 'GraphQL rollup state PENDING: exit 4 REFUSE' ($r4.Code -eq 4 -and $j4 -and $j4.reason -eq 'ci_in_progress' -and $j4.ci_blockers[0].pr -eq 301) ("code=$($r4.Code) out=$($r4.Out)")

    # --- (5) StatusContext state=PENDING on non-target open PR refuses --------------------
    $prsCtx = @(
        (New-PrFixture -Number 401 -Sha 'dddd000000000000000000000000000000000401' -MergeState 'BEHIND'),
        (New-PrFixture -Number 402 -Sha 'dddd000000000000000000000000000000000402' -MergeState 'CLEAN' -Rollup @(
            @{ __typename = 'StatusContext'; state = 'SUCCESS' },
            @{ __typename = 'StatusContext'; state = 'PENDING' }
        ))
    )
    $fCtx = Join-Path $tmp 'prs-ctx-pending.json'
    Write-Fixture -Path $fCtx -Obj $prsCtx
    $r5 = Invoke-Guard @('-PrJson', $fCtx)
    $j5 = Get-Result $r5
    Assert 'StatusContext PENDING on clean non-target PR: exit 4 REFUSE' ($r5.Code -eq 4 -and $j5 -and $j5.reason -eq 'ci_in_progress' -and $j5.ci_blockers[0].pr -eq 402) ("code=$($r5.Code) out=$($r5.Out)")

    # --- (6) closed/merged PRs with pending CI do not block -------------------------------
    $prsClosed = @(
        (New-PrFixture -Number 501 -Sha 'eeee000000000000000000000000000000000501' -MergeState 'BEHIND'),
        (New-PrFixture -Number 502 -State 'CLOSED' -Sha 'eeee000000000000000000000000000000000502' -MergeState 'BEHIND' -Rollup @{ state = 'PENDING' }),
        (New-PrFixture -Number 503 -State 'MERGED' -Sha 'eeee000000000000000000000000000000000503' -MergeState 'BEHIND' -Rollup @(@{ status = 'IN_PROGRESS' }))
    )
    $fClosed = Join-Path $tmp 'prs-closed.json'
    Write-Fixture -Path $fClosed -Obj $prsClosed
    $r6 = Invoke-Guard @('-PrJson', $fClosed)
    $j6 = Get-Result $r6
    Assert 'non-open PRs ignored by CI gate and selection' ($r6.Code -eq 0 -and $j6 -and $j6.verdict -eq 'ALLOW' -and $j6.chosen_pr -eq 501 -and @($j6.open_prs).Count -eq 1) ("code=$($r6.Code) out=$($r6.Out)")

    # --- (7) nothing BEHIND -> NO_ACTION --------------------------------------------------
    $prsClean = @(
        (New-PrFixture -Number 601 -Sha 'ffff000000000000000000000000000000000601' -MergeState 'CLEAN'),
        (New-PrFixture -Number 602 -Sha 'ffff000000000000000000000000000000000602' -MergeState 'BLOCKED')
    )
    $fClean = Join-Path $tmp 'prs-clean.json'
    Write-Fixture -Path $fClean -Obj $prsClean
    $r7 = Invoke-Guard @('-PrJson', $fClean)
    $j7 = Get-Result $r7
    Assert 'no BEHIND PR: exit 0 NO_ACTION' ($r7.Code -eq 0 -and $j7 -and $j7.verdict -eq 'NO_ACTION' -and $j7.reason -eq 'no_update_needed') ("code=$($r7.Code) out=$($r7.Out)")
    Assert 'NO_ACTION permits zero updates' ($j7 -and $j7.permit -eq $false -and $j7.permitted_updates -eq 0 -and $null -eq $j7.chosen_pr -and $j7.expected_head_sha -eq '')

    # --- (8) needsUpdate=true counts as candidate -----------------------------------------
    $prsNeeds = @(
        (New-PrFixture -Number 650 -Sha 'aaaa000000000000000000000000000000000650' -MergeState 'UNKNOWN' -NeedsUpdate $true)
    )
    $fNeeds = Join-Path $tmp 'prs-needs.json'
    Write-Fixture -Path $fNeeds -Obj $prsNeeds
    $r8 = Invoke-Guard @('-PrJson', $fNeeds)
    $j8 = Get-Result $r8
    Assert 'needsUpdate=true candidate allowed with exact sha' ($r8.Code -eq 0 -and $j8 -and $j8.verdict -eq 'ALLOW' -and $j8.chosen_pr -eq 650 -and $j8.expected_head_sha -ceq 'aaaa000000000000000000000000000000000650')

    # --- (9) explicit -Pr not open -> exit 5 REFUSE ---------------------------------------
    $r9 = Invoke-Guard @('-PrJson', $fClean, '-Pr', '999')
    $j9 = Get-Result $r9
    Assert 'explicit -Pr missing from open list: exit 5 REFUSE' ($r9.Code -eq 5 -and $j9 -and $j9.verdict -eq 'REFUSE' -and $j9.reason -eq 'target_not_open' -and $j9.permitted_updates -eq 0) ("code=$($r9.Code) out=$($r9.Out)")

    # --- (10) chosen PR without head sha -> exit 5 REFUSE ---------------------------------
    $prsNoSha = @(
        [ordered]@{ number = 701; state = 'OPEN'; mergeStateStatus = 'BEHIND'; statusCheckRollup = @() }
    )
    $fNoSha = Join-Path $tmp 'prs-nosha.json'
    Write-Fixture -Path $fNoSha -Obj $prsNoSha
    $r10 = Invoke-Guard @('-PrJson', $fNoSha)
    $j10 = Get-Result $r10
    Assert 'missing head sha: exit 5 REFUSE fail-closed' ($r10.Code -eq 5 -and $j10 -and $j10.verdict -eq 'REFUSE' -and $j10.reason -eq 'missing_expected_head_sha' -and $j10.permitted_updates -eq 0) ("code=$($r10.Code) out=$($r10.Out)")

    # --- (11) malformed / missing input fail-closed exit 2 --------------------------------
    Assert 'missing -PrJson file: exit 2' ((Invoke-Guard @('-PrJson', (Join-Path $tmp 'nope.json'))).Code -eq 2)
    $fBad = Join-Path $tmp 'bad.json'
    [System.IO.File]::WriteAllText($fBad, '{not valid json', (New-Object System.Text.UTF8Encoding($false)))
    Assert 'invalid JSON: exit 2' ((Invoke-Guard @('-PrJson', $fBad)).Code -eq 2)
    $fNoNum = Join-Path $tmp 'nonum.json'
    Write-Fixture -Path $fNoNum -Obj @(@{ state = 'OPEN'; mergeStateStatus = 'BEHIND'; headRefOid = 'abcd0000' })
    Assert 'PR entry missing number: exit 2' ((Invoke-Guard @('-PrJson', $fNoNum)).Code -eq 2)

    # --- (12) object wrapper { prs: [...] } accepted --------------------------------------
    $fWrap = Join-Path $tmp 'prs-wrap.json'
    Write-Fixture -Path $fWrap -Obj @{ prs = @(
            (New-PrFixture -Number 801 -Sha '1234000000000000000000000000000000000801' -MergeState 'behind')
        ) }
    $r12 = Invoke-Guard @('-PrJson', $fWrap)
    $j12 = Get-Result $r12
    Assert 'wrapper object {prs:[...]} + lowercase mergeStateStatus accepted' ($r12.Code -eq 0 -and $j12 -and $j12.verdict -eq 'ALLOW' -and $j12.chosen_pr -eq 801 -and $j12.expected_head_sha -ceq '1234000000000000000000000000000000000801') ("code=$($r12.Code) out=$($r12.Out)")

    # --- (13) -GhExe injection for the PR list --------------------------------------------
    $fList = Join-Path $tmp 'prs-ghlist.json'
    Write-Fixture -Path $fList -Obj @(
        (New-PrFixture -Number 901 -Sha '9999000000000000000000000000000000000901' -MergeState 'BEHIND'),
        (New-PrFixture -Number 902 -Sha '9999000000000000000000000000000000000902' -MergeState 'BEHIND')
    )
    if (Test-Path -LiteralPath $ghLog) { Remove-Item -LiteralPath $ghLog -Force }
    $env:FAKE_GH_LIST_JSON = $fList
    $r13 = Invoke-Guard @('-GhExe', $stubPath)
    $j13 = Get-Result $r13
    Assert '-GhExe list path: exit 0 ALLOW, lowest BEHIND chosen' ($r13.Code -eq 0 -and $j13 -and $j13.verdict -eq 'ALLOW' -and $j13.chosen_pr -eq 901 -and $j13.expected_head_sha -ceq '9999000000000000000000000000000000000901') ("code=$($r13.Code) out=$($r13.Out)")
    $logLines13 = @()
    if (Test-Path -LiteralPath $ghLog) { $logLines13 = @(Get-Content -LiteralPath $ghLog | Where-Object { $_ }) }
    Assert '-GhExe list called once with expected gh pr list args' ($logLines13.Count -eq 1 -and $logLines13[0] -like 'pr list --state open --limit 200 --json *') ("log=$($logLines13 -join '; ')")

    # --- (14) -Execute invokes update-branch exactly once with exact sha ------------------
    if (Test-Path -LiteralPath $ghLog) { Remove-Item -LiteralPath $ghLog -Force }
    $env:FAKE_GH_UPDATE_EXIT = ''
    $r14 = Invoke-Guard @('-GhExe', $stubPath, '-Execute')
    $j14 = Get-Result $r14
    Assert '-Execute: exit 0, executed=true' ($r14.Code -eq 0 -and $j14 -and $j14.verdict -eq 'ALLOW' -and $j14.executed -eq $true -and $j14.execute_exit_code -eq 0) ("code=$($r14.Code) out=$($r14.Out)")
    $logLines14 = @(Get-Content -LiteralPath $ghLog | Where-Object { $_ })
    $updates14 = @($logLines14 | Where-Object { $_ -like 'pr update-branch*' })
    Assert '-Execute issues exactly ONE update-branch' ($updates14.Count -eq 1) ("log=$($logLines14 -join '; ')")
    Assert '-Execute passes exact expected_head_sha to gh' ($updates14.Count -eq 1 -and $updates14[0] -ceq 'pr update-branch 901 --expected-head-sha 9999000000000000000000000000000000000901') ("got=$($updates14 -join '; ')")

    # --- (15) -Execute with -Repo appends --repo ------------------------------------------
    if (Test-Path -LiteralPath $ghLog) { Remove-Item -LiteralPath $ghLog -Force }
    $r15 = Invoke-Guard @('-GhExe', $stubPath, '-Execute', '-Repo', 'Blueblade11/oc-factory-whip')
    $j15 = Get-Result $r15
    $logLines15 = @(Get-Content -LiteralPath $ghLog | Where-Object { $_ })
    $updates15 = @($logLines15 | Where-Object { $_ -like 'pr update-branch*' })
    Assert '-Repo propagates to gh update-branch' ($r15.Code -eq 0 -and $updates15.Count -eq 1 -and $updates15[0] -ceq 'pr update-branch 901 --expected-head-sha 9999000000000000000000000000000000000901 --repo Blueblade11/oc-factory-whip') ("got=$($updates15 -join '; ')")
    Assert '-Repo propagates to gh pr list' (@($logLines15 | Where-Object { $_ -like 'pr list*' }).Count -eq 1 -and (@($logLines15 | Where-Object { $_ -like 'pr list*' })[0] -like '*--repo Blueblade11/oc-factory-whip*'))

    # --- (16) -Execute failure: exit 7, no ledger consumption -----------------------------
    if (Test-Path -LiteralPath $ghLog) { Remove-Item -LiteralPath $ghLog -Force }
    $ledgerFail = Join-Path $tmp 'pass-fail.json'
    $env:FAKE_GH_UPDATE_EXIT = '1'
    $r16 = Invoke-Guard @('-GhExe', $stubPath, '-Execute', '-PassStatePath', $ledgerFail, '-PassId', 'pf1')
    $j16 = Get-Result $r16
    Assert '-Execute gh failure: exit 7, verdict ERROR' ($r16.Code -eq 7 -and $j16 -and $j16.verdict -eq 'ERROR' -and $j16.reason -eq 'execute_failed' -and $j16.executed -eq $true -and $j16.execute_exit_code -eq 1) ("code=$($r16.Code) out=$($r16.Out)")
    Assert '-Execute gh failure permits zero updates' ($j16 -and $j16.permit -eq $false -and $j16.permitted_updates -eq 0)
    Assert '-Execute gh failure leaves pass ledger untouched' (-not (Test-Path -LiteralPath $ledgerFail))
    $env:FAKE_GH_UPDATE_EXIT = ''

    # --- (17) pass ledger: one update-branch permit per pass ------------------------------
    $ledger = Join-Path $tmp 'pass-ledger.json'
    $r17a = Invoke-Guard @('-PrJson', $f13, '-PassStatePath', $ledger, '-PassId', 'pass-A')
    $j17a = Get-Result $r17a
    Assert 'ledger first call pass-A: ALLOW exit 0' ($r17a.Code -eq 0 -and $j17a -and $j17a.verdict -eq 'ALLOW' -and $j17a.pass_id -eq 'pass-A') ("code=$($r17a.Code) out=$($r17a.Out)")
    $lr1 = Get-Content -LiteralPath $ledger -Raw | ConvertFrom-Json
    Assert 'ledger records one entry for pass-A' (@($lr1.passes).Count -eq 1 -and $lr1.passes[0].passId -eq 'pass-A' -and $lr1.passes[0].pr -eq 101 -and $lr1.passes[0].expected_head_sha -ceq $expectSha101)

    $r17b = Invoke-Guard @('-PrJson', $f13, '-PassStatePath', $ledger, '-PassId', 'pass-A')
    $j17b = Get-Result $r17b
    Assert 'ledger second call same pass: exit 6 REFUSE quota' ($r17b.Code -eq 6 -and $j17b -and $j17b.verdict -eq 'REFUSE' -and $j17b.reason -eq 'pass_quota_exhausted' -and $j17b.permitted_updates -eq 0 -and $j17b.permit -eq $false) ("code=$($r17b.Code) out=$($r17b.Out)")
    $lr2 = Get-Content -LiteralPath $ledger -Raw | ConvertFrom-Json
    Assert 'refusal does not add a ledger entry' (@($lr2.passes).Count -eq 1)

    $r17c = Invoke-Guard @('-PrJson', $f13, '-PassStatePath', $ledger, '-PassId', 'pass-B')
    $j17c = Get-Result $r17c
    Assert 'ledger new pass-B allowed' ($r17c.Code -eq 0 -and $j17c -and $j17c.verdict -eq 'ALLOW')
    $lr3 = Get-Content -LiteralPath $ledger -Raw | ConvertFrom-Json
    Assert 'ledger records two distinct passes' (@($lr3.passes).Count -eq 2 -and (@($lr3.passes | ForEach-Object { $_.passId }) -contains 'pass-A') -and (@($lr3.passes | ForEach-Object { $_.passId }) -contains 'pass-B'))

    # --- (18) -Execute + ledger: second call same pass makes NO gh call -------------------
    $ledger2 = Join-Path $tmp 'pass-ledger-exec.json'
    if (Test-Path -LiteralPath $ghLog) { Remove-Item -LiteralPath $ghLog -Force }
    $r18a = Invoke-Guard @('-GhExe', $stubPath, '-Execute', '-PassStatePath', $ledger2, '-PassId', 'exec-pass')
    $j18a = Get-Result $r18a
    $r18b = Invoke-Guard @('-GhExe', $stubPath, '-Execute', '-PassStatePath', $ledger2, '-PassId', 'exec-pass')
    $j18b = Get-Result $r18b
    $logLines18 = @(Get-Content -LiteralPath $ghLog | Where-Object { $_ })
    $updates18 = @($logLines18 | Where-Object { $_ -like 'pr update-branch*' })
    Assert 'executed pass consumes quota (first ALLOW, second REFUSE exit 6)' ($r18a.Code -eq 0 -and $j18a.executed -eq $true -and $r18b.Code -eq 6 -and $j18b.reason -eq 'pass_quota_exhausted') ("a=$($r18a.Code) b=$($r18b.Code) out=$($r18b.Out)")
    Assert 'refused second call makes no update-branch gh call' ($updates18.Count -eq 1) ("log=$($logLines18 -join '; ')")

    # --- (19) gh pr list failure -> exit 3 fail-closed ------------------------------------
    $env:FAKE_GH_LIST_FAIL = '1'
    $r19 = Invoke-Guard @('-GhExe', $stubPath)
    $j19 = Get-Result $r19
    $env:FAKE_GH_LIST_FAIL = ''
    Assert 'gh list failure: exit 3 REFUSE' ($r19.Code -eq 3 -and $j19 -and $j19.verdict -eq 'REFUSE' -and $j19.reason -eq 'gh_list_failed' -and $j19.permitted_updates -eq 0) ("code=$($r19.Code) out=$($r19.Out)")

    # --- (20) no pass state path: repeated calls each get their own single permit ---------
    $r20a = Invoke-Guard @('-PrJson', $f13)
    $r20b = Invoke-Guard @('-PrJson', $f13)
    Assert 'stateless calls each permit at most one update' ($r20a.Code -eq 0 -and $r20b.Code -eq 0 -and (Get-Result $r20a).permitted_updates -eq 1 -and (Get-Result $r20b).permitted_updates -eq 1)
}
finally {
    $env:FAKE_GH_LOG = $prevLog
    $env:FAKE_GH_LIST_JSON = $prevListJson
    $env:FAKE_GH_LIST_FAIL = $prevListFail
    $env:FAKE_GH_UPDATE_EXIT = $prevUpdateExit
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host ("pr-base-update-guard-tests: pass={0} fail={1}" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
