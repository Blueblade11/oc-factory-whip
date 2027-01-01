#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic regression tests for T1194 (merge-readiness G5/G6/G7 hardening).

.DESCRIPTION
    Stubs `gh` via a temp PATH shim (no network, no GitHub writes) and invokes
    modules/factory-tools/tools/merge-readiness.ps1 in a child process against
    fixture admission records. Asserts fail-closed behavior vs branch protection
    on main (strict: true, required check `selftest`,
    required_conversation_resolution: true, enforce_admins: true) and G7.

    Run: pwsh -NoProfile -File .harness/evidence/T1194/merge-readiness-g6-g7-tests.ps1
    Exit 0 = all pass, 1 = failures.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$script:Pass = 0
$script:Fail = 0
$script:FailNames = @()
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; $script:FailNames += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$tool = Join-Path $repoRoot 'modules\factory-tools\tools\merge-readiness.ps1'
if (-not (Test-Path -LiteralPath $tool)) { Write-Host "tool not found: $tool"; exit 1 }

$work = Join-Path $env:TEMP ('t1194-mr-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# Admission ACCEPT fixture (required local gate; unrelated to the gates under test).
$proj = Join-Path $work 'proj'
$admDir = Join-Path $proj '.harness\evidence\admission\T1-ref'
New-Item -ItemType Directory -Force -Path $admDir | Out-Null
(@{ verdict = 'ACCEPT'; task = 'T1'; ref = 'ref'; reasons = @(); generatedAt = '2026-12-31T00:00:00Z' } |
    ConvertTo-Json -Depth 5) | Set-Content -LiteralPath (Join-Path $admDir 'record.json') -Encoding UTF8

$hostExe = (Get-Process -Id $PID).Path

function New-StubDir {
    param([string]$Name)
    $dir = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $stubPs1 = @'
param([Parameter(ValueFromRemainingArguments=$true)][string[]]$ArgsIn)
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
Add-Content -LiteralPath (Join-Path $dir 'calls.log') -Value ($ArgsIn -join ' ') -Encoding UTF8
$joined = $ArgsIn -join ' '
if ($joined -match 'graphql') {
    $rf = Join-Path $dir 'graphql.json'; $ef = Join-Path $dir 'graphql.exit'
} else {
    $rf = Join-Path $dir 'protection.json'; $ef = Join-Path $dir 'protection.exit'
}
if (Test-Path -LiteralPath $rf) { Get-Content -LiteralPath $rf -Raw | Write-Output }
$ec = 0
if (Test-Path -LiteralPath $ef) { $ec = [int]((Get-Content -LiteralPath $ef -Raw).Trim()) }
exit $ec
'@
    Set-Content -LiteralPath (Join-Path $dir 'gh_stub.ps1') -Value $stubPs1 -Encoding UTF8
    $cmd = "@echo off`r`n`"$hostExe`" -NoProfile -ExecutionPolicy Bypass -File `"%~dp0gh_stub.ps1`" %*`r`nexit /b %errorlevel%`r`n"
    Set-Content -LiteralPath (Join-Path $dir 'gh.cmd') -Value $cmd -Encoding ASCII
    return $dir
}

function New-GraphqlJson {
    param([hashtable]$S = @{})
    $base = if ($S.ContainsKey('Base')) { $S.Base } else { 'main' }
    $mergeable = if ($S.ContainsKey('Mergeable')) { $S.Mergeable } else { 'MERGEABLE' }
    $mergeState = if ($S.ContainsKey('MergeState')) { $S.MergeState } else { 'CLEAN' }
    $state = if ($S.ContainsKey('State')) { $S.State } else { 'OPEN' }
    $headOid = if ($S.ContainsKey('HeadOid')) { $S.HeadOid } else { '1111111111111111111111111111111111111111' }
    $commitOid = if ($S.ContainsKey('CommitOid')) { $S.CommitOid } else { $headOid }
    $reviewDecision = if ($S.ContainsKey('ReviewDecision')) { $S.ReviewDecision } else { 'APPROVED' }
    $files = if ($S.ContainsKey('Files')) { @($S.Files) } else { @('docs/a.md') }
    $filesTotal = if ($S.ContainsKey('FilesTotal')) { [int]$S.FilesTotal } else { $files.Count }
    $threadsTotal = if ($S.ContainsKey('ThreadsTotal')) { [int]$S.ThreadsTotal } else { 0 }
    $unresolved = if ($S.ContainsKey('Unresolved')) { [int]$S.Unresolved } else { 0 }
    $noRollup = ($S.ContainsKey('NoRollup') -and [bool]$S.NoRollup)

    $threadsShown = if ($S.ContainsKey('ThreadsShown')) { [int]$S.ThreadsShown } else { $threadsTotal }
    $filesNodes = @($files | ForEach-Object { [ordered]@{ path = [string]$_ } })
    $threadNodes = @()
    for ($i = 0; $i -lt $threadsShown; $i++) {
        $threadNodes += [ordered]@{ isResolved = ($i -ge $unresolved) }
    }

    $commit = [ordered]@{ oid = [string]$commitOid; statusCheckRollup = $null }
    if (-not $noRollup) {
        $ctxNodes = if ($S.ContainsKey('Contexts')) { @($S.Contexts) } else {
            @([ordered]@{ __typename = 'CheckRun'; name = 'selftest'; status = 'COMPLETED'; conclusion = 'SUCCESS' })
        }
        $ctxTotal = if ($S.ContainsKey('ContextsTotal')) { [int]$S.ContextsTotal } else { $ctxNodes.Count }
        $rollupState = if ($S.ContainsKey('RollupState')) { $S.RollupState } else { 'SUCCESS' }
        $commit.statusCheckRollup = [ordered]@{
            state    = $rollupState
            contexts = [ordered]@{ totalCount = $ctxTotal; nodes = @($ctxNodes) }
        }
    }

    $pr = [ordered]@{
        baseRefName      = $base
        headRefOid       = $headOid
        mergeable        = $mergeable
        mergeStateStatus = $mergeState
        reviewDecision   = $reviewDecision
        state            = $state
        files            = [ordered]@{ totalCount = $filesTotal; nodes = $filesNodes }
        reviewThreads    = [ordered]@{ totalCount = $threadsTotal; nodes = $threadNodes }
        commits          = [ordered]@{ nodes = @([ordered]@{ commit = $commit }) }
    }
    $root = [ordered]@{ data = [ordered]@{ repository = [ordered]@{ pullRequest = $pr } } }
    return ($root | ConvertTo-Json -Depth 30 -Compress)
}

function New-ProtectionJson {
    param([hashtable]$S = @{})
    $strict = if ($S.ContainsKey('Strict')) { [bool]$S.Strict } else { $true }
    $ctxs = if ($S.ContainsKey('Contexts')) { @($S.Contexts) } else { @('selftest') }
    $conv = if ($S.ContainsKey('Conversation')) { [bool]$S.Conversation } else { $true }
    $enf = if ($S.ContainsKey('EnforceAdmins')) { [bool]$S.EnforceAdmins } else { $true }
    $prOn = if ($S.ContainsKey('RequirePr')) { [bool]$S.RequirePr } else { $true }
    $restr = if ($S.ContainsKey('Restrictions')) { [bool]$S.Restrictions } else { $false }
    $ctxChecks = @($ctxs | ForEach-Object { [ordered]@{ context = [string]$_; app_id = $null } })
    $prot = [ordered]@{
        required_status_checks            = [ordered]@{ strict = $strict; contexts = @($ctxs); checks = $ctxChecks }
        enforce_admins                    = [ordered]@{ enabled = $enf }
        required_pull_request_reviews     = $(if ($prOn) { [ordered]@{ required_approving_review_count = 0 } } else { $null })
        restrictions                      = $(if ($restr) { @([ordered]@{}) } else { $null })
        required_conversation_resolution  = [ordered]@{ enabled = $conv }
    }
    return ($prot | ConvertTo-Json -Depth 10 -Compress)
}

function Invoke-Mr {
    param(
        [string]$Name,
        [hashtable]$Scenario = @{},
        [hashtable]$Prot = @{},
        [int]$GraphqlExit = 0,
        [int]$ProtExit = 0,
        [string[]]$ExtraArgs = @(),
        [string]$ExpectedFiles = 'docs/a.md',
        [switch]$OmitExpectedBase
    )
    $stub = New-StubDir $Name
    Set-Content -LiteralPath (Join-Path $stub 'graphql.json') -Value (New-GraphqlJson $Scenario) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $stub 'protection.json') -Value (New-ProtectionJson $Prot) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $stub 'graphql.exit') -Value "$GraphqlExit" -Encoding ASCII
    Set-Content -LiteralPath (Join-Path $stub 'protection.exit') -Value "$ProtExit" -Encoding ASCII

    $toolArgs = @('-Pr', '7', '-Project', $proj, '-AdmissionTask', 'T1', '-AdmissionRef', 'ref',
        '-SkipContextBudget', '-SkipDocsLint')
    if ($ExpectedFiles) { $toolArgs += @('-ExpectedFiles', $ExpectedFiles) }
    if (-not $OmitExpectedBase) { $toolArgs += @('-ExpectedBase', 'main') }
    if ($ExtraArgs.Count -gt 0) { $toolArgs += $ExtraArgs }

    $oldPath = $env:PATH
    $oldEap = $ErrorActionPreference
    $env:PATH = "$stub;$oldPath"
    $ErrorActionPreference = 'Continue'
    $outText = ''
    $code = -1
    try {
        $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $tool @toolArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
        $outText = [string]$out
    }
    finally {
        $env:PATH = $oldPath
        $ErrorActionPreference = $oldEap
    }
    return [pscustomobject]@{ Exit = $code; Out = $outText; Stub = $stub }
}

function Test-Case {
    param([string]$Name, [bool]$ExpectPass, [hashtable]$Scenario = @{}, [hashtable]$Prot = @{},
        [int]$GraphqlExit = 0, [int]$ProtExit = 0, [string]$ExpectedFiles = 'docs/a.md',
        [switch]$OmitExpectedBase, [string]$ExpectOut = '')
    $r = Invoke-Mr -Name $Name -Scenario $Scenario -Prot $Prot -GraphqlExit $GraphqlExit -ProtExit $ProtExit -ExpectedFiles $ExpectedFiles -OmitExpectedBase:$OmitExpectedBase
    $okExit = ($ExpectPass -and $r.Exit -eq 0) -or ((-not $ExpectPass) -and $r.Exit -ne 0)
    Assert "$Name exit (expect $(if ($ExpectPass) { '0' } else { 'non-zero' }))" $okExit "exit=$($r.Exit) out=$($r.Out)"
    if ($ExpectOut) {
        Assert "$Name output contains '$ExpectOut'" ($r.Out -match [regex]::Escape($ExpectOut)) "out=$($r.Out)"
    }
}

Write-Host "merge-readiness-g6-g7-tests.ps1 (T1194)"

# --- Positive baseline
Test-Case -Name 'happy' -ExpectPass $true -ExpectOut 'merge-readiness: all mechanical gates PASS'
Test-Case -Name 'happy-statuscontext' -ExpectPass $true -Scenario @{
    Contexts = @([ordered]@{ __typename = 'StatusContext'; context = 'selftest'; state = 'SUCCESS' })
}
Test-Case -Name 'happy-expectedbase-default-main' -ExpectPass $true -OmitExpectedBase

# --- G5 mergeable/clean (no bypass)
Test-Case -Name 'g5-blocked' -ExpectPass $false -Scenario @{ MergeState = 'BLOCKED' } -ExpectOut 'FAIL  G5 clean'
Test-Case -Name 'g5-behind' -ExpectPass $false -Scenario @{ MergeState = 'BEHIND' } -ExpectOut 'FAIL  G5 clean'
Test-Case -Name 'g5-dirty' -ExpectPass $false -Scenario @{ MergeState = 'DIRTY' } -ExpectOut 'FAIL  G5 clean'
Test-Case -Name 'g5-unstable' -ExpectPass $false -Scenario @{ MergeState = 'UNSTABLE' } -ExpectOut 'FAIL  G5 clean'
Test-Case -Name 'g5-unknown' -ExpectPass $false -Scenario @{ MergeState = 'UNKNOWN' } -ExpectOut 'FAIL  G5 clean'
Test-Case -Name 'g5-not-mergeable' -ExpectPass $false -Scenario @{ Mergeable = 'CONFLICTING' } -ExpectOut 'FAIL  G5 mergeable'
Test-Case -Name 'g5-closed' -ExpectPass $false -Scenario @{ State = 'CLOSED' } -ExpectOut 'FAIL  G5 open'
Test-Case -Name 'g5-base-default-main-mismatch' -ExpectPass $false -OmitExpectedBase -Scenario @{ Base = 'feature-x' } -ExpectOut 'FAIL  G5 base'

# --- G6 exact-head selftest success (fail closed)
Test-Case -Name 'g6-no-rollup' -ExpectPass $false -Scenario @{ NoRollup = $true } -ExpectOut 'FAIL  G6'
Test-Case -Name 'g6-rollup-null-state' -ExpectPass $false -Scenario @{ RollupState = $null } -ExpectOut 'FAIL  G6 checks green'
Test-Case -Name 'g6-rollup-pending' -ExpectPass $false -Scenario @{ RollupState = 'PENDING' } -ExpectOut 'FAIL  G6 checks green'
Test-Case -Name 'g6-rollup-skipped' -ExpectPass $false -Scenario @{ RollupState = 'SKIPPED' } -ExpectOut 'FAIL  G6 checks green'
Test-Case -Name 'g6-selftest-missing' -ExpectPass $false -Scenario @{
    Contexts = @([ordered]@{ __typename = 'CheckRun'; name = 'other'; status = 'COMPLETED'; conclusion = 'SUCCESS' })
} -ExpectOut 'FAIL  G6 selftest'
Test-Case -Name 'g6-selftest-failure' -ExpectPass $false -Scenario @{
    Contexts = @([ordered]@{ __typename = 'CheckRun'; name = 'selftest'; status = 'COMPLETED'; conclusion = 'FAILURE' })
} -ExpectOut 'FAIL  G6 selftest'
Test-Case -Name 'g6-selftest-skipped' -ExpectPass $false -Scenario @{
    Contexts = @([ordered]@{ __typename = 'CheckRun'; name = 'selftest'; status = 'COMPLETED'; conclusion = 'SKIPPED' })
} -ExpectOut 'FAIL  G6 selftest'
Test-Case -Name 'g6-selftest-inprogress' -ExpectPass $false -Scenario @{
    Contexts = @([ordered]@{ __typename = 'CheckRun'; name = 'selftest'; status = 'IN_PROGRESS'; conclusion = $null })
} -ExpectOut 'FAIL  G6 selftest'
Test-Case -Name 'g6-selftest-statuscontext-failure' -ExpectPass $false -Scenario @{
    Contexts = @([ordered]@{ __typename = 'StatusContext'; context = 'selftest'; state = 'FAILURE' })
} -ExpectOut 'FAIL  G6 selftest'
Test-Case -Name 'g6-head-mismatch' -ExpectPass $false -Scenario @{
    HeadOid = '1111111111111111111111111111111111111111'; CommitOid = '2222222222222222222222222222222222222222'
} -ExpectOut 'FAIL  G6 head'
Test-Case -Name 'g6-contexts-truncated-no-selftest' -ExpectPass $false -Scenario @{
    Contexts = @([ordered]@{ __typename = 'CheckRun'; name = 'other'; status = 'COMPLETED'; conclusion = 'SUCCESS' })
    ContextsTotal = 20
} -ExpectOut 'FAIL  G6 selftest'

# --- G6 branch protection readback (strict, selftest, conversation resolution, enforce_admins)
Test-Case -Name 'g6-protection-read-failed' -ExpectPass $false -ProtExit 1 -ExpectOut 'FAIL  G6 protection'
Test-Case -Name 'g6-protection-strict-false' -ExpectPass $false -Prot @{ Strict = $false } -ExpectOut 'FAIL  G6 protection'
Test-Case -Name 'g6-protection-selftest-missing' -ExpectPass $false -Prot @{ Contexts = @('other') } -ExpectOut 'FAIL  G6 protection'
Test-Case -Name 'g6-protection-conversation-false' -ExpectPass $false -Prot @{ Conversation = $false } -ExpectOut 'FAIL  G6 protection'
Test-Case -Name 'g6-protection-enforce-admins-false' -ExpectPass $false -Prot @{ EnforceAdmins = $false } -ExpectOut 'FAIL  G6 protection'
Test-Case -Name 'g6-protection-require-pr-false' -ExpectPass $false -Prot @{ RequirePr = $false } -ExpectOut 'FAIL  G6 protection'
Test-Case -Name 'g6-protection-restrictions-present' -ExpectPass $false -Prot @{ Restrictions = $true } -ExpectOut 'FAIL  G6 protection'

# --- G4 threads (including truncation)
Test-Case -Name 'g4-unresolved-thread' -ExpectPass $false -Scenario @{ ThreadsTotal = 1; Unresolved = 1 } -ExpectOut 'FAIL  G4 threads resolved'
Test-Case -Name 'g4-threads-truncated' -ExpectPass $false -Scenario @{ ThreadsTotal = 101; ThreadsShown = 100; Unresolved = 0 } -ExpectOut 'FAIL  G4 threads resolved'

# --- G7 human-approval path whitelist
# Current design (T1084, main): G7 emits a per-path gate `G7 path <path>` (or the
# fail-closed `G7 path list` gate on truncation), not a single aggregate `G7 scope`
# gate. Assertions target the per-path FAIL lines.
Test-Case -Name 'g7-github-workflow' -ExpectPass $false -Scenario @{ Files = @('.github/workflows/ci.yml') } -ExpectedFiles '.github/workflows/ci.yml' -ExpectOut 'FAIL  G7 path .github/workflows/ci.yml - human-approval-required'
Test-Case -Name 'g7-bootstrap' -ExpectPass $false -Scenario @{ Files = @('tools/bootstrap.ps1') } -ExpectedFiles 'tools/bootstrap.ps1' -ExpectOut 'FAIL  G7 path tools/bootstrap.ps1 - human-approval-required'
Test-Case -Name 'g7-agents' -ExpectPass $false -Scenario @{ Files = @('agents/x.md') } -ExpectedFiles 'agents/x.md' -ExpectOut 'FAIL  G7 path agents/x.md - human-approval-required'
Test-Case -Name 'g7-config-template' -ExpectPass $false -Scenario @{ Files = @('config/opencode.json.template') } -ExpectedFiles 'config/opencode.json.template' -ExpectOut 'FAIL  G7 path config/opencode.json.template - human-approval-required'
Test-Case -Name 'g7-files-truncated' -ExpectPass $false -Scenario @{
    Files = @(1..100 | ForEach-Object { "docs/f$_.md" }); FilesTotal = 101
} -ExpectedFiles (@(1..100 | ForEach-Object { "docs/f$_.md" }) -join ',') -ExpectOut 'FAIL  G7 path list - PR file list truncated at 100'

# --- G3 containment (unchanged behavior + fail closed on truncation)
Test-Case -Name 'g3-outside-scope' -ExpectPass $false -Scenario @{ Files = @('docs/a.md', 'docs/b.md') } -ExpectedFiles 'docs/a.md' -ExpectOut 'FAIL  G3 scope'
Test-Case -Name 'g3-files-truncated' -ExpectPass $false -Scenario @{
    Files = @(1..100 | ForEach-Object { "docs/f$_.md" }); FilesTotal = 101
} -ExpectedFiles (@(1..100 | ForEach-Object { "docs/f$_.md" }) -join ',') -ExpectOut 'FAIL  G3 scope'

# --- query failure fail-closed
Test-Case -Name 'query-failed' -ExpectPass $false -GraphqlExit 1 -ExpectOut 'FAIL  query'

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    Write-Host ("Failed: " + ($script:FailNames -join '; '))
    exit 1
}
exit 0
