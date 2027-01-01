#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/min-tests-guard.ps1 (T1009 / #980; T1035 / #1005).

.DESCRIPTION
    Covers below-floor fail-closed, at/above-floor pass, recorded justifications,
    missing / invalid counts and floors, scope floors, check.ps1 -List
    auto-discovery with quarantine subtraction, quarantine fail-closed,
    base-ref floor-decrease refusal, duplicate justifications, and issue-ref
    verification with an offline fixture seam. All fixtures live in a fresh
    TEMP directory (including a tiny git repo) and are removed afterwards.

    Run: pwsh -NoProfile -File tools/min-tests-guard-tests.ps1
    Exit 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$guard = Join-Path $PSScriptRoot 'min-tests-guard.ps1'
if (-not (Test-Path -LiteralPath $guard -PathType Leaf)) { Write-Error "missing $guard"; exit 2 }
$gitExe = (Get-Command git -ErrorAction Stop).Source

$hostExe = (Get-Process -Id $PID).Path
$pass = 0
$fail = 0
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Invoke-Guard {
    param([string[]]$GuardArgs = @())
    if (-not ($GuardArgs -contains '-IssueStatesFixture') -and -not ($GuardArgs -contains '-Offline')) {
        $GuardArgs = @($GuardArgs) + @('-IssueStatesFixture', $script:issueFx)
    }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = ''
    $code = -1
    try {
        $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard @GuardArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    $j = $null
    try { $j = $out | ConvertFrom-Json } catch { }
    return [pscustomobject]@{ Code = $code; Out = $out; Json = $j }
}
function Write-Json {
    param([string]$Path, [object]$Value)
    $enc = New-Object System.Text.UTF8Encoding($true)
    [System.IO.File]::WriteAllText($Path, ($Value | ConvertTo-Json -Compress -Depth 5), $enc)
}
function Write-Text {
    param([string]$Path, [string]$Value)
    [System.IO.File]::WriteAllText($Path, $Value, (New-Object System.Text.UTF8Encoding($true)))
}
function Invoke-Git {
    param([string[]]$GitArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & $gitExe @GitArgs 2>&1 | Out-String
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    if ($code -ne 0) { throw "git $($GitArgs -join ' ') failed: $out" }
    return $out
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('mtg-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
try {
    $root = Join-Path $work 'repo'
    $tools = Join-Path $root 'tools'
    New-Item -ItemType Directory -Force -Path $tools | Out-Null
    $cfg = Join-Path $tools 'min-tests.json'
    $just = Join-Path $tools 'min-tests-justification.json'
    $issueFx = Join-Path $work 'issue-states.json'
    Write-Json $issueFx @{ '980' = 'OPEN'; '1005' = 'OPEN'; '703' = 'CLOSED' }
    Write-Json $cfg @{ schema = 1; floor = 10; justification_file = 'tools/min-tests-justification.json'; scopes = @{ dispatch = 4 } }
    $canonicalCheck = @(
        '$script:QuarantinedSuites = @('
        "    'tools/foo-tests.ps1'"
        ')'
        "Write-Host 'tools/a-tests.ps1'"
        "Write-Host 'tools/b-tests.ps1'"
        "Write-Host 'tools/foo-tests.ps1'"
        "Write-Host 'tools/c-tests.ps1'"
        "Write-Host 'check: 4 suite(s) selected'"
        'exit 0'
    ) -join "`n"
    Write-Text (Join-Path $tools 'check.ps1') $canonicalCheck
    Write-Text (Join-Path $tools 'removed-tests.ps1') "# removed suite stub (dropped relative to base)`nexit 0`n"
    [void](Invoke-Git @('-C', $root, 'init', '-q'))
    [void](Invoke-Git @('-C', $root, 'config', 'user.email', 'guard@test.local'))
    [void](Invoke-Git @('-C', $root, 'config', 'user.name', 'guard-test'))
    [void](Invoke-Git @('-C', $root, 'add', 'tools/min-tests.json', 'tools/check.ps1', 'tools/removed-tests.ps1'))
    [void](Invoke-Git @('-C', $root, 'commit', '-q', '-m', 'base'))
    [void](Invoke-Git @('-C', $root, 'update-ref', 'refs/remotes/origin/main', 'HEAD'))
    Remove-Item -LiteralPath (Join-Path $tools 'removed-tests.ps1') -Force

    # Real dropped suite: tools/foo-tests.ps1 is quarantined in tools/check.ps1.
    $goodJust = @{ schema = 1; entries = @(
        @{ suite = 'tools/foo-tests.ps1'; issue = '#980'; reason = 'quarantined for env dependency' }
    ) }
    $badJust = @{ schema = 1; entries = @(
        @{ suite = 'tools/dispatch-queue-tests.ps1'; reason = 'no issue link' }
    ) }

    # T1 / T2: at and above floor.
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $root, '-Count', '10', '-Json')
    Assert 'T1 at floor passes' ($r.Code -eq 0 -and $r.Json.verdict -eq 'PASS' -and [int]$r.Json.count -eq 10) $r.Out
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $root, '-Count', '12', '-Json')
    Assert 'T2 above floor passes' ($r.Code -eq 0 -and $r.Json.verdict -eq 'PASS') $r.Out

    # T3: below floor, no justification -> fail closed.
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $root, '-Count', '9', '-Json')
    Assert 'T3 below floor without justification fails' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL' -and [int]$r.Json.drop -eq 1) $r.Out

    # T4 / T5: recorded justification with verified issue link required.
    Write-Json $just $goodJust
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $root, '-Count', '9', '-Json')
    Assert 'T4 below floor with valid justification passes' ($r.Code -eq 0 -and $r.Json.verdict -eq 'PASS') $r.Out
    Write-Json $just $badJust
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $root, '-Count', '9', '-Json')
    Assert 'T5 justification without issue link fails' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
    Remove-Item -LiteralPath $just -Force

    # T6 / T7 / T8: missing count, missing count file, parseable count file.
    $emptyRoot = Join-Path $work 'empty'
    New-Item -ItemType Directory -Force -Path $emptyRoot | Out-Null
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $emptyRoot, '-CountFile', (Join-Path $work 'nope.txt'), '-Json')
    Assert 'T6 missing count file fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $emptyRoot, '-Json')
    Assert 'T6b missing check.ps1 for discovery fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
    $countFile = Join-Path $work 'summary.log'
    [System.IO.File]::WriteAllText($countFile, "check: 10 suite(s) selected`n", (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $emptyRoot, '-CountFile', $countFile, '-Json')
    Assert 'T7 count file at floor passes' ($r.Code -eq 0 -and [int]$r.Json.count -eq 10) $r.Out
    [System.IO.File]::WriteAllText($countFile, "no numbers here`n", (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $emptyRoot, '-CountFile', $countFile, '-Json')
    Assert 'T7b unparseable count file fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out

    # T8 / T9: invalid count and invalid floor.
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $root, '-Count', 'abc', '-Json')
    Assert 'T8 non-integer count fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $root, '-Count', '-1', '-Json')
    Assert 'T8b negative count fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
    $badCfg = Join-Path $work 'bad-config.json'
    Write-Json $badCfg @{ schema = 1; floor = 0 }
    $r = Invoke-Guard @('-Config', $badCfg, '-Root', $root, '-Count', '10', '-Json')
    Assert 'T9 invalid floor fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
    $r = Invoke-Guard @('-Config', (Join-Path $work 'missing-config.json'), '-Root', $root, '-Count', '10', '-Json')
    Assert 'T9b missing config fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out

    # T10: per-scope floors, fail closed on undeclared scope.
    $r = Invoke-Guard @('-Config', $cfg, '-Scope', 'dispatch', '-Count', '3', '-Root', $root, '-Json')
    Assert 'T10 below scope floor fails' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL' -and $r.Json.scope -eq 'dispatch') $r.Out
    $r = Invoke-Guard @('-Config', $cfg, '-Scope', 'dispatch', '-Count', '4', '-Json')
    Assert 'T10b at scope floor passes' ($r.Code -eq 0 -and $r.Json.verdict -eq 'PASS') $r.Out
    $r = Invoke-Guard @('-Config', $cfg, '-Scope', 'unknown', '-Count', '10', '-Json')
    Assert 'T10c undeclared scope fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out

    # T11: auto-discovery via check.ps1 -List with quarantine subtraction.
    $fakeCheck = Join-Path $tools 'check.ps1'
    $r = Invoke-Guard @('-Config', $cfg, '-Root', $root, '-Json')
    # discovered 4 - quarantined 1 = 3 active vs floor 10 -> FAIL
    Assert 'T11 auto-discovery subtracts quarantine' ($r.Code -eq 1 -and [int]$r.Json.count -eq 3) $r.Out
    $autoCfg = Join-Path $work 'auto-config.json'
    Write-Json $autoCfg @{ schema = 1; floor = 3; justification_file = 'tools/min-tests-justification.json'; scopes = @{} }
    $r = Invoke-Guard @('-Config', $autoCfg, '-Root', $root, '-Json')
    Assert 'T11b auto-discovery at floor passes' ($r.Code -eq 0 -and [int]$r.Json.count -eq 3) $r.Out
    $autoJustCfg = Join-Path $work 'auto-just-config.json'
    Write-Json $autoJustCfg @{ schema = 1; floor = 4; justification_file = 'tools/min-tests-justification.json'; scopes = @{} }
    Write-Json $just $goodJust
    $r = Invoke-Guard @('-Config', $autoJustCfg, '-Root', $root, '-Json')
    Assert 'T11c auto-discovery below floor with justification passes' ($r.Code -eq 0 -and $r.Json.justification -eq $just) $r.Out

    # T12: quarantine parsing fails closed on missing / reformatted declarations.
    $listLines = @(
        "Write-Host 'tools/a-tests.ps1'"
        "Write-Host 'tools/b-tests.ps1'"
        "Write-Host 'tools/foo-tests.ps1'"
        "Write-Host 'tools/c-tests.ps1'"
        "Write-Host 'check: 4 suite(s) selected'"
        'exit 0'
    )
    $quarantineVariants = @(
        @{ name = 'T12a +=-only quarantine'; line = '$script:QuarantinedSuites += ''tools/foo-tests.ps1''' }
        @{ name = 'T12b missing quarantine declaration'; line = '# no quarantine declaration' }
        @{ name = 'T12c bare quarantine variable'; line = '$QuarantinedSuites = @(''tools/foo-tests.ps1'')' }
        @{ name = 'T12d non-literal quarantine entry'; line = '$script:QuarantinedSuites = @($env:MTG_QUARANTINE)' }
    )
    foreach ($v in $quarantineVariants) {
        Write-Text $fakeCheck ((@($v.line) + $listLines) -join "`n")
        $r = Invoke-Guard @('-Config', $autoCfg, '-Root', $root, '-Json')
        Assert "$($v.name) fails closed" ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL' -and "$($r.Json.reason)" -match 'quarantine') $r.Out
    }
    Write-Text $fakeCheck $canonicalCheck

    # T12e: canonical single-line declaration with multiple string literals parses cleanly.
    Remove-Item -LiteralPath $just -Force -ErrorAction SilentlyContinue
    Write-Text $fakeCheck ((@('$script:QuarantinedSuites = @(''tools/foo-tests.ps1'', ''tools/c-tests.ps1'')') + $listLines) -join "`n")
    $r = Invoke-Guard @('-Config', $autoCfg, '-Root', $root, '-Json')
    Assert 'T12e canonical multi-entry declaration parses' ($r.Code -eq 1 -and [int]$r.Json.count -eq 2 -and "$($r.Json.reason)" -notmatch 'quarantine') $r.Out
    Write-Text $fakeCheck $canonicalCheck

    # T13: floor lowered vs origin/main without justification -> fail closed.
    Write-Json $cfg @{ schema = 1; floor = 8; justification_file = 'tools/min-tests-justification.json'; scopes = @{ dispatch = 4 } }
    Remove-Item -LiteralPath $just -Force -ErrorAction SilentlyContinue
    $r = Invoke-Guard @('-Root', $root, '-Count', '10', '-Json')
    Assert 'T13 floor lowered without justification fails' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL' -and [bool]$r.Json.floor_lowered -and [int]$r.Json.base_floor -eq 10) $r.Out
    $r = Invoke-Guard @('-Root', $root, '-BaseRef', 'HEAD', '-Count', '10', '-Json')
    Assert 'T13b -BaseRef override compares against chosen ref' ($r.Code -eq 1 -and [bool]$r.Json.floor_lowered -and [int]$r.Json.base_floor -eq 10) $r.Out
    $r = Invoke-Guard @('-Root', $root, '-BaseRef', 'refs/heads/no-such-base', '-Count', '10', '-Json')
    Assert 'T13c unresolvable base ref fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL' -and "$($r.Json.reason)" -match 'base ref') $r.Out

    # T14: floor lowered with valid justification entry -> pass.
    Write-Json $just @{ schema = 1; entries = @(
        @{ suite = 'tools/min-tests.json'; issue = '#1005'; reason = 'consolidated suites under T1035' }
    ) }
    $r = Invoke-Guard @('-Root', $root, '-Count', '10', '-Json')
    Assert 'T14 floor lowered with valid justification passes' ($r.Code -eq 0 -and $r.Json.verdict -eq 'PASS' -and [bool]$r.Json.floor_lowered -and $r.Json.justification -eq $just) $r.Out

    # Restore base floor for justification-schema probes.
    Write-Json $cfg @{ schema = 1; floor = 10; justification_file = 'tools/min-tests-justification.json'; scopes = @{ dispatch = 4 } }
    Remove-Item -LiteralPath $just -Force -ErrorAction SilentlyContinue

    # T15: duplicate (suite, reason) justification entries -> fail closed.
    Write-Json $just @{ schema = 1; entries = @(
        @{ suite = 'tools/dispatch-queue-tests.ps1'; issue = '#980'; reason = 'merged into harness-tests.ps1' }
        @{ suite = 'tools/dispatch-queue-tests.ps1'; issue = '#980'; reason = 'merged into harness-tests.ps1' }
    ) }
    $r = Invoke-Guard @('-Root', $root, '-Count', '9', '-Json')
    Assert 'T15 duplicate (suite, reason) justification fails' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out

    # T16: unverifiable issue reference -> fail closed (offline fixture seam + explicit escape hatch).
    Write-Json $just @{ schema = 1; entries = @(
        @{ suite = 'tools/foo-tests.ps1'; issue = '#999999'; reason = 'quarantined for env dependency' }
    ) }
    $r = Invoke-Guard @('-Root', $root, '-Count', '9', '-Json')
    Assert 'T16 unverifiable issue ref fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
    $r = Invoke-Guard @('-Root', $root, '-Count', '9', '-Offline', '-Json')
    Assert 'T16b -Offline without fixture fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
    $r = Invoke-Guard @('-Root', $root, '-Count', '9', '-Offline', '-AllowUnverifiedIssueRef', '-Json')
    Assert 'T16c allow-unverified without documented reason fails closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
    $r = Invoke-Guard @('-Root', $root, '-Count', '9', '-Offline', '-AllowUnverifiedIssueRef', '-AllowUnverifiedIssueRefReason', 'issue tracker unreachable during local run', '-Json')
    Assert 'T16d allow-unverified with documented reason passes and records it' ($r.Code -eq 0 -and $r.Json.verdict -eq 'PASS' -and [bool]$r.Json.unverified_issue_ref -and $r.Json.unverified_issue_ref_reason -eq 'issue tracker unreachable during local run') $r.Out

    # T17 (P15): repeated suite name with different reasons cannot justify multiple drops.
    Write-Json $just @{ schema = 1; entries = @(
        @{ suite = 'tools/foo-tests.ps1'; issue = '#980'; reason = 'reason variant one' }
        @{ suite = 'tools/foo-tests.ps1'; issue = '#1005'; reason = 'reason variant two' }
    ) }
    $r = Invoke-Guard @('-Root', $root, '-Count', '8', '-Json')
    Assert 'T17 repeated suite with different reasons fails (P15)' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL' -and "$($r.Json.reason)" -match 'below declared floor') $r.Out

    # T17b (P15): more suite entries than the actual drop fails.
    Write-Json $just @{ schema = 1; entries = @(
        @{ suite = 'tools/foo-tests.ps1'; issue = '#980'; reason = 'quarantined for env dependency' }
        @{ suite = 'tools/removed-tests.ps1'; issue = '#1005'; reason = 'deleted after consolidation' }
    ) }
    $r = Invoke-Guard @('-Root', $root, '-Count', '9', '-Json')
    Assert 'T17b suite entries exceeding drop fails (P15)' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
    $r = Invoke-Guard @('-Root', $root, '-Count', '8', '-Json')
    Assert 'T17c two real dropped suites matching drop=2 passes' ($r.Code -eq 0 -and $r.Json.verdict -eq 'PASS') $r.Out

    # T18 (P11): justification suite name must be a suite that actually dropped.
    Write-Json $just @{ schema = 1; entries = @(
        @{ suite = 'tools/nonexistent-tests.ps1'; issue = '#980'; reason = 'not a real suite' }
    ) }
    $r = Invoke-Guard @('-Root', $root, '-Count', '9', '-Json')
    Assert 'T18 nonexistent justification suite fails (P11)' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
    Write-Json $just @{ schema = 1; entries = @(
        @{ suite = 'tools/removed-tests.ps1'; issue = '#980'; reason = 'deleted after consolidation' }
    ) }
    $r = Invoke-Guard @('-Root', $root, '-Count', '9', '-Json')
    Assert 'T18b deleted-at-base suite justification passes (P11)' ($r.Code -eq 0 -and $r.Json.verdict -eq 'PASS') $r.Out

    # T19 (P3/P3b): empty/whitespace -BaseRef must not skip the base-floor comparison.
    Write-Json $cfg @{ schema = 1; floor = 8; justification_file = 'tools/min-tests-justification.json'; scopes = @{ dispatch = 4 } }
    Remove-Item -LiteralPath $just -Force -ErrorAction SilentlyContinue
    $r = Invoke-Guard @('-Root', $root, '-BaseRef', '', '-Count', '10', '-Json')
    Assert 'T19 empty -BaseRef falls back to base comparison (P3)' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL' -and [bool]$r.Json.floor_lowered -and [int]$r.Json.base_floor -eq 10 -and $r.Json.base_ref -eq 'origin/main') $r.Out
    $r = Invoke-Guard @('-Root', $root, '-BaseRef', '   ', '-Count', '10', '-Json')
    Assert 'T19b whitespace -BaseRef falls back to base comparison (P3b)' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL' -and [bool]$r.Json.floor_lowered -and [int]$r.Json.base_floor -eq 10) $r.Out

    # T20 (P4): config without justification_file property must not throw on the no-drop path.
    Write-Json $cfg @{ schema = 1; floor = 10; scopes = @{ dispatch = 4 } }
    $r = Invoke-Guard @('-Root', $root, '-Count', '10', '-Json')
    Assert 'T20 config without justification_file at floor passes (P4)' ($r.Code -eq 0 -and $r.Json.verdict -eq 'PASS') $r.Out
    $r = Invoke-Guard @('-Root', $root, '-Count', '9', '-Json')
    Assert 'T20b config without justification_file below floor fails closed (P4)' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL') $r.Out
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
