#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for merge-readiness.ps1 mechanical G7 changed-path routing
    (T1084 / issue #1060).

.DESCRIPTION
    Stubs gh (temp PATH shim) and temp project/admission/human-auth fixtures;
    no network, no live repo mutation, no GitHub writes. Covers non-G7 merges,
    G7 paths without/with recorded approval, target/owner/status binding,
    module mirror paths, and fail-closed truncation.

    Run with: pwsh -NoProfile -File tools/merge-readiness-tests.ps1
    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$hostExe = (Get-Process -Id $PID).Path
$readiness = Join-Path $PSScriptRoot 'merge-readiness.ps1'
$work = Join-Path $env:TEMP ('merge-readiness-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function New-AdmissionProject {
    param([string]$Name)
    $proj = Join-Path $work $Name
    $admDir = Join-Path $proj '.harness\evidence\admission\T001-ref'
    New-Item -ItemType Directory -Force -Path $admDir | Out-Null
    $rec = [ordered]@{ verdict = 'ACCEPT'; task = 'T001'; ref = 'ref' }
    Set-Content -LiteralPath (Join-Path $admDir 'record.json') -Value ($rec | ConvertTo-Json -Depth 4) -Encoding UTF8
    return $proj
}

function New-GhStub {
    param([string]$Name, [string]$ResponseJson)
    $dir = Join-Path $work ("gh-" + $Name)
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $dir 'response.json'), $ResponseJson, (New-Object System.Text.UTF8Encoding($false)))
    # G6 branch-protection readback fixture (REST call `gh api repos/.../branches/<base>/protection`):
    # fully strict protection on the base branch so the hermetic G6 protection gate passes.
    $protectionJson = '{"required_status_checks":{"strict":true,"contexts":["selftest"],"checks":[]},"required_conversation_resolution":{"enabled":true},"enforce_admins":{"enabled":true},"required_pull_request_reviews":{"required_approving_review_count":0},"restrictions":null}'
    [System.IO.File]::WriteAllText((Join-Path $dir 'protection.json'), $protectionJson, (New-Object System.Text.UTF8Encoding($false)))
    $stubPs1 = @'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$invoked = @($args | Where-Object { $_ }) -join ' '
if ($invoked -match 'protection') {
    Get-Content -LiteralPath (Join-Path $dir 'protection.json') -Raw | Write-Output
}
else {
    Get-Content -LiteralPath (Join-Path $dir 'response.json') -Raw | Write-Output
}
exit 0
'@
    Set-Content -LiteralPath (Join-Path $dir 'gh_stub.ps1') -Value $stubPs1 -Encoding ASCII
    $cmd = "@echo off`r`n`"$hostExe`" -NoProfile -ExecutionPolicy Bypass -File `"%~dp0gh_stub.ps1`" %*`r`nexit /b %errorlevel%`r`n"
    Set-Content -LiteralPath (Join-Path $dir 'gh.cmd') -Value $cmd -Encoding ASCII
    return $dir
}

function New-PrJson {
    param([string[]]$Files)
    $nodes = @()
    foreach ($f in $Files) { $nodes += [ordered]@{ path = $f } }
    # G6 exact-head fixture: the single head commit carries the PR headRefOid and a
    # COMPLETED/SUCCESS `selftest` CheckRun so the hardened G6 gates see a healthy head.
    $headOid = 'abcdef0123456789abcdef0123456789abcdef01'
    $contexts = [ordered]@{ nodes = @([ordered]@{ __typename = 'CheckRun'; name = 'selftest'; status = 'COMPLETED'; conclusion = 'SUCCESS' }) }
    $rollup = [ordered]@{ state = 'SUCCESS'; contexts = $contexts }
    $commit = [ordered]@{ commit = [ordered]@{ oid = $headOid; statusCheckRollup = $rollup } }
    $thread = [ordered]@{ isResolved = $true }
    $pr = [ordered]@{
        baseRefName       = 'main'
        headRefOid        = $headOid
        mergeable         = 'MERGEABLE'
        mergeStateStatus  = 'CLEAN'
        reviewDecision    = 'APPROVED'
        state             = 'OPEN'
        files             = [ordered]@{ nodes = @($nodes) }
        reviewThreads     = [ordered]@{ nodes = @($thread) }
        commits           = [ordered]@{ nodes = @($commit) }
    }
    $doc = [ordered]@{ data = [ordered]@{ repository = [ordered]@{ pullRequest = $pr } } }
    return ($doc | ConvertTo-Json -Depth 12 -Compress)
}

function New-HumanAuthLedger {
    param(
        [string]$Dir,
        [string]$Id = 'HA-TEST-1',
        [string]$Status = 'Approved',
        [string]$Decision = 'approved',
        [string]$By = 'Blueblade11',
        [string]$Target = 'Blueblade11/oc-factory-whip#42',
        [string]$ExpiresAt = '2099-01-01T00:00:00Z'
    )
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    $rec = [ordered]@{
        id           = $Id
        operation    = 'g7.path.approval'
        target       = $Target
        scope        = @('G7 human-approval-required paths')
        scopeHash    = '0000000000000000000000000000000000000000000000000000000000000000'
        consequences = 'Approve G7 path change'
        ttlSeconds   = 900
        requester    = 'Oscar'
        context      = $null
        createdAt    = '2026-12-31T00:00:00Z'
        status       = $Status
        decision     = [ordered]@{ decision = $Decision; by = $By; response = 'approved'; at = '2026-12-31T00:00:00Z' }
        consumedAt   = $null
        verification = $null
        result       = $null
        expiresAt    = $ExpiresAt
    }
    $auth = @{}
    $auth[$Id] = $rec
    $ledger = [ordered]@{ version = 1; updatedAt = '2026-12-31T00:00:00Z'; authorizations = $auth }
    [System.IO.File]::WriteAllText((Join-Path $Dir 'ledger.json'), ($ledger | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
}

function Invoke-Readiness {
    param([string]$StubDir, [string[]]$Arguments)
    $oldPath = $env:PATH
    $env:PATH = "$StubDir;$oldPath"
    # T1376 (#1376): fail-closed refusals (e.g. BOARD-GLOBAL-BUSY) land on the
    # child's stderr; PS 5.1 turns native stderr into a terminating error under
    # $ErrorActionPreference='Stop', so continue locally and capture it via 2>&1.
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $readiness @Arguments 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $env:PATH = $oldPath; $ErrorActionPreference = $oldEap }
    return [pscustomobject]@{ Code = $code; Out = $out }
}

function Get-BaseArgs {
    param([string]$Project)
    return @('-Pr', '42', '-ExpectedBase', 'main', '-Project', $Project, '-AdmissionTask', 'T001', '-AdmissionRef', 'ref', '-SkipContextBudget', '-SkipDocsLint')
}

try {
    Write-Host 'merge-readiness-tests.ps1 (T1084 / issue #1060)'

    # 1. non-G7 merge passes without any approval reference
    Write-Host '[case] non-G7 paths pass unchanged'
    $p1 = New-AdmissionProject 'non-g7'
    $s1 = New-GhStub 'non-g7' (New-PrJson -Files @('docs/a.md', 'modules/factory-tools/tools/merge-readiness.ps1', 'tools/some-tool.ps1'))
    $r1 = Invoke-Readiness -StubDir $s1 -Arguments (Get-BaseArgs $p1)
    Assert 'N1 non-G7 exit 0' ($r1.Code -eq 0) $r1.Out
    Assert 'N2 per-path autonomous verdict printed' ($r1.Out -match 'PASS  G7 path docs/a\.md - autonomous scope') $r1.Out
    Assert 'N3 final PASS line omits G7 from process gates' ($r1.Out -match 'merge-readiness: all mechanical gates PASS \(G1/G2/G8 are process gates') $r1.Out

    # 2. G7 path without recorded approval fails closed
    Write-Host '[case] G7 path without approval fails'
    $p2 = New-AdmissionProject 'g7-no-approval'
    $s2 = New-GhStub 'g7-no-approval' (New-PrJson -Files @('docs/a.md', '.github/workflows/ci.yml'))
    $r2 = Invoke-Readiness -StubDir $s2 -Arguments (Get-BaseArgs $p2)
    Assert 'G1 G7 without approval exit 1' ($r2.Code -eq 1) $r2.Out
    Assert 'G2 G7 per-path FAIL names the path' ($r2.Out -match 'FAIL  G7 path \.github/workflows/ci\.yml - human-approval-required; no recorded owner approval') $r2.Out
    Assert 'G3 non-G7 sibling path still PASS' ($r2.Out -match 'PASS  G7 path docs/a\.md - autonomous scope') $r2.Out
    Assert 'G4 readiness refuses merge' ($r2.Out -match 'merge-readiness: FAIL \(\d+ gate\(s\)\) - do NOT merge') $r2.Out

    # 3. G7 path with recorded approval passes that gate
    Write-Host '[case] G7 path with recorded approval passes'
    $p3 = New-AdmissionProject 'g7-approved'
    $ha3 = Join-Path $work 'ha-approved'
    New-HumanAuthLedger -Dir $ha3 -Id 'HA-TEST-1'
    $s3 = New-GhStub 'g7-approved' (New-PrJson -Files @('.github/workflows/ci.yml', 'tools/bootstrap.ps1'))
    $a3 = (Get-BaseArgs $p3) + @('-G7ApprovalRef', 'HA-TEST-1', '-HumanAuthStateDir', $ha3)
    $r3 = Invoke-Readiness -StubDir $s3 -Arguments $a3
    Assert 'A1 G7 with approval exit 0' ($r3.Code -eq 0) $r3.Out
    Assert 'A2 per-path approved verdict' ($r3.Out -match 'PASS  G7 path \.github/workflows/ci\.yml - human-approval-required; approved ref=HA-TEST-1 by=Blueblade11') $r3.Out
    Assert 'A3 second G7 path also approved' ($r3.Out -match 'PASS  G7 path tools/bootstrap\.ps1 - human-approval-required; approved ref=HA-TEST-1 by=Blueblade11') $r3.Out

    # 4. approval bound to a different PR target fails closed
    Write-Host '[case] approval target mismatch fails'
    $p4 = New-AdmissionProject 'g7-wrong-target'
    $ha4 = Join-Path $work 'ha-wrong-target'
    New-HumanAuthLedger -Dir $ha4 -Id 'HA-TEST-2' -Target 'Blueblade11/oc-factory-whip#999'
    $s4 = New-GhStub 'g7-wrong-target' (New-PrJson -Files @('config/opencode.json.template'))
    $a4 = (Get-BaseArgs $p4) + @('-G7ApprovalRef', 'HA-TEST-2', '-HumanAuthStateDir', $ha4)
    $r4 = Invoke-Readiness -StubDir $s4 -Arguments $a4
    Assert 'T1 target mismatch exit 1' ($r4.Code -eq 1) $r4.Out
    Assert 'T2 target mismatch detail' ($r4.Out -match "target='Blueblade11/oc-factory-whip#999' \(expected 'Blueblade11/oc-factory-whip#42'") $r4.Out

    # 5. rejected ledger record fails closed
    Write-Host '[case] rejected approval record fails'
    $p5 = New-AdmissionProject 'g7-rejected'
    $ha5 = Join-Path $work 'ha-rejected'
    New-HumanAuthLedger -Dir $ha5 -Id 'HA-TEST-3' -Status 'Rejected' -Decision 'rejected'
    $s5 = New-GhStub 'g7-rejected' (New-PrJson -Files @('agents/orchestrator.md'))
    $a5 = (Get-BaseArgs $p5) + @('-G7ApprovalRef', 'HA-TEST-3', '-HumanAuthStateDir', $ha5)
    $r5 = Invoke-Readiness -StubDir $s5 -Arguments $a5
    Assert 'R1 rejected record exit 1' ($r5.Code -eq 1) $r5.Out
    Assert 'R2 rejected record detail' ($r5.Out -match "status=Rejected \(must be Approved/Consumed/Completed") $r5.Out

    # 6. approval ref with missing ledger fails closed
    Write-Host '[case] missing ledger fails closed'
    $p6 = New-AdmissionProject 'g7-missing-ledger'
    $ha6 = Join-Path $work 'ha-missing'
    New-Item -ItemType Directory -Force -Path $ha6 | Out-Null
    $s6 = New-GhStub 'g7-missing-ledger' (New-PrJson -Files @('tools/doctor.ps1'))
    $a6 = (Get-BaseArgs $p6) + @('-G7ApprovalRef', 'HA-TEST-4', '-HumanAuthStateDir', $ha6)
    $r6 = Invoke-Readiness -StubDir $s6 -Arguments $a6
    Assert 'L1 missing ledger exit 1' ($r6.Code -eq 1) $r6.Out
    Assert 'L2 missing ledger detail' ($r6.Out -match 'human-auth ledger not found') $r6.Out

    # 7. module-side mirror paths are G7 protected too
    Write-Host '[case] module mirror paths are G7'
    $p7 = New-AdmissionProject 'g7-mirrors'
    $s7 = New-GhStub 'g7-mirrors' (New-PrJson -Files @('modules/factory-agents/agents/orchestrator.md', 'modules/factory-config/template/opencode.json.template'))
    $r7 = Invoke-Readiness -StubDir $s7 -Arguments (Get-BaseArgs $p7)
    Assert 'M1 module mirror G7 exit 1' ($r7.Code -eq 1) $r7.Out
    Assert 'M2 agents module mirror FAIL' ($r7.Out -match 'FAIL  G7 path modules/factory-agents/agents/orchestrator\.md - human-approval-required') $r7.Out
    Assert 'M3 template module mirror FAIL' ($r7.Out -match 'FAIL  G7 path modules/factory-config/template/opencode\.json\.template - human-approval-required') $r7.Out

    # 8. approval by someone other than the expected owner fails closed
    Write-Host '[case] approval owner mismatch fails'
    $p8 = New-AdmissionProject 'g7-wrong-owner'
    $ha8 = Join-Path $work 'ha-wrong-owner'
    New-HumanAuthLedger -Dir $ha8 -Id 'HA-TEST-5' -By 'randomuser'
    $s8 = New-GhStub 'g7-wrong-owner' (New-PrJson -Files @('tools/backup.ps1'))
    $a8 = (Get-BaseArgs $p8) + @('-G7ApprovalRef', 'HA-TEST-5', '-HumanAuthStateDir', $ha8)
    $r8 = Invoke-Readiness -StubDir $s8 -Arguments $a8
    Assert 'O1 owner mismatch exit 1' ($r8.Code -eq 1) $r8.Out
    Assert 'O2 owner mismatch detail' ($r8.Out -match "approved by 'randomuser' \(expected owner 'Blueblade11'") $r8.Out

    # 9. truncated changed-file list fails closed even when listed paths are non-G7
    Write-Host '[case] truncated file list fails closed'
    $p9 = New-AdmissionProject 'truncated'
    $files9 = @()
    for ($i = 0; $i -lt 100; $i++) { $files9 += ('docs/generated/f{0:D3}.md' -f $i) }
    $s9 = New-GhStub 'truncated' (New-PrJson -Files $files9)
    $r9 = Invoke-Readiness -StubDir $s9 -Arguments (Get-BaseArgs $p9)
    Assert 'X1 truncated list exit 1' ($r9.Code -eq 1) $r9.Out
    Assert 'X2 truncated list fail-closed detail' ($r9.Out -match 'FAIL  G7 path list - PR file list truncated at 100; cannot verify all changed paths') $r9.Out
    # T1198: captured stdout must contain FAIL and trip dual-signal guard
    Assert 'T1198-1 captured stdout contains FAIL' ($r9.Out -cmatch 'FAIL') $r9.Out
    Assert 'T1198-2 dual-signal guard trips on synthetic FAIL' (($r9.Out -cmatch 'FAIL') -or ($r9.Out -cmatch 'do NOT merge')) $r9.Out
    # 10. T1376 (#1376): board-global lock - merge-readiness is mutually exclusive
    #     across sessions with harness.ps1 merge-admission/sync-from-github.
    Write-Host '[case] T1376 board-global lock mutual exclusion'
    $p10 = New-AdmissionProject 'global-lock'
    $s10 = New-GhStub 'global-lock' (New-PrJson -Files @('docs/a.md'))
    $a10 = Get-BaseArgs $p10
    $lockPath10 = Join-Path $p10 '.harness\board-global.lock'
    # another live session holds the board-global lock (FileShare.None open)
    $holder10 = [System.IO.File]::Open($lockPath10, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try {
        $r10a = Invoke-Readiness -StubDir $s10 -Arguments $a10
    }
    finally { $holder10.Dispose() }
    Assert 'GL1 merge-readiness refused while another session holds the lock (exit 1)' ($r10a.Code -eq 1) "code=$($r10a.Code) out=$($r10a.Out)"
    Assert 'GL2 refusal names BOARD-GLOBAL-BUSY' ($r10a.Out -match 'BOARD-GLOBAL-BUSY: cannot merge-readiness') $r10a.Out
    # lock released -> merge-readiness proceeds and releases the lock on exit
    $r10b = Invoke-Readiness -StubDir $s10 -Arguments $a10
    Assert 'GL3 merge-readiness proceeds once the lock is released (exit 0)' ($r10b.Code -eq 0) "code=$($r10b.Code) out=$($r10b.Out)"
    $reopen10 = $null
    try { $reopen10 = [System.IO.File]::Open($lockPath10, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None) } catch { }
    Assert 'GL4 lock released after successful exit (exclusively reopenable)' ($null -ne $reopen10) "$_"
    if ($reopen10) { $reopen10.Dispose() }
    # failing exit path also releases the lock (G7 fail closed, exit 1 from body)
    $s10f = New-GhStub 'global-lock-fail' (New-PrJson -Files @('docs/a.md', '.github/workflows/ci.yml'))
    $r10c = Invoke-Readiness -StubDir $s10f -Arguments $a10
    Assert 'GL5 failing run exits 1 (G7 human-approval path fail closed)' ($r10c.Code -eq 1 -and $r10c.Out -match 'FAIL  G7 path \.github/workflows/ci\.yml - human-approval-required') "code=$($r10c.Code) out=$($r10c.Out)"
    $reopen10b = $null
    try { $reopen10b = [System.IO.File]::Open($lockPath10, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None) } catch { }
    Assert 'GL6 lock released on failing exit path (exclusively reopenable)' ($null -ne $reopen10b) "$_"
    if ($reopen10b) { $reopen10b.Dispose() }
    # no .harness dir -> lock skipped (read-only on arbitrary project paths)
    $p10x = Join-Path $work 'no-harness-lock'
    New-Item -ItemType Directory -Force -Path $p10x | Out-Null
    $s10x = New-GhStub 'no-harness-lock' (New-PrJson -Files @('docs/a.md'))
    $r10x = Invoke-Readiness -StubDir $s10x -Arguments (Get-BaseArgs $p10x)
    Assert 'GL7 absent .harness dir: lock skipped, admission gate fails closed (exit 1, no lock file)' ($r10x.Code -eq 1 -and $r10x.Out -match 'FAIL  Admission record' -and -not (Test-Path -LiteralPath (Join-Path $p10x '.harness'))) "code=$($r10x.Code) out=$($r10x.Out)"
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ("Results: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
