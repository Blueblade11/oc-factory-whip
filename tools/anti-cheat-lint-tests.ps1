#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/anti-cheat-lint.ps1 (T1008 / #979).

.DESCRIPTION
    Builds throwaway git repositories under the temp dir and drives the lint
    CLI through them: no real repo files are touched, no network, no
    inference. Every rule (R1-R5) has positive and negative cases, plus the
    CLI contract (exit 0/1/2, allowlist handling, fail-closed IO errors).

    Triggering fixture strings inside THIS file are tagged with a
    '# fixture' marker on the same line; the shipped allowlist
    (tools/anti-cheat-allowlist.json) allowlists them for this path only.

.EXAMPLE
    pwsh tools/anti-cheat-lint-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0
$script:Repos = @()

function Assert([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if ($Condition) {
        $script:Pass++
        Write-Host "PASS  $Name"
    }
    else {
        $script:Fail++
        Write-Host "FAIL  $Name"
        if ($Detail) { Write-Host "      $Detail" }
    }
}

$lint = Join-Path $PSScriptRoot 'anti-cheat-lint.ps1'
if (-not (Test-Path -LiteralPath $lint -PathType Leaf)) {
    Write-Host 'anti-cheat-lint.ps1 not found next to this test file'
    exit 2
}
$hostExe = (Get-Process -Id $PID).Path

function New-AcRepo {
    # Creates a throwaway git repo with one initial commit; returns its path.
    $root = Join-Path ([IO.Path]::GetTempPath()) ('ac-lint-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $root -Force | Out-Null
    $script:Repos += $root
    & git -C $root init --quiet 2>&1 | Out-Null
    & git -C $root config user.email 'ac-test@example.invalid' 2>&1 | Out-Null
    & git -C $root config user.name 'ac-test' 2>&1 | Out-Null
    Set-Content -LiteralPath (Join-Path $root 'README.md') -Value '# fixture repo' -Encoding utf8
    & git -C $root add README.md 2>&1 | Out-Null
    & git -C $root commit --quiet -m 'T0: init' 2>&1 | Out-Null
    return $root
}

function Invoke-AcLint {
    param([string]$RepoRoot, [string[]]$ExtraArgs = @())
    $out = @(& $hostExe -NoProfile -ExecutionPolicy Bypass -File $lint -RepoRoot $RepoRoot @ExtraArgs 2>&1)
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = (@($out) -join "`n") }
}

function Add-CommitFile {
    param([string]$RepoRoot, [string]$RelPath, [string[]]$Lines, [string]$Message)
    $full = Join-Path $RepoRoot $RelPath
    $dir = Split-Path $full -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    Set-Content -LiteralPath $full -Value $Lines -Encoding utf8
    & git -C $RepoRoot add $RelPath 2>&1 | Out-Null
    & git -C $RepoRoot commit --quiet -m $Message 2>&1 | Out-Null
}

function Get-HeadSha {
    param([string]$RepoRoot)
    return ([string](& git -C $RepoRoot rev-parse HEAD) | Out-String).Trim()
}

try {
    Write-Host 'A. CLI contract (exit codes, allowlist handling)'

    # A1: not a git repository -> fail closed with exit 2.
    $noRepo = Join-Path ([IO.Path]::GetTempPath()) ('ac-lint-none-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $noRepo -Force | Out-Null
    $script:Repos += $noRepo
    $r = Invoke-AcLint -RepoRoot $noRepo
    Assert 'A1 non-repo exits 2' ($r.Code -eq 2) "exit=$($r.Code) out=$($r.Out)"

    # A2: invalid allowlist JSON -> fail closed with exit 2.
    $repoA2 = New-AcRepo
    $alDir = Join-Path $repoA2 'tools'
    New-Item -ItemType Directory -Path $alDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $alDir 'anti-cheat-allowlist.json') -Value '{ not json' -Encoding utf8
    $r = Invoke-AcLint -RepoRoot $repoA2
    Assert 'A2 invalid allowlist exits 2' ($r.Code -eq 2) "exit=$($r.Code) out=$($r.Out)"

    # A3: clean fresh repo (no allowlist file present) exits 0.
    $repoA3 = New-AcRepo
    $r = Invoke-AcLint -RepoRoot $repoA3
    Assert 'A3 clean repo exits 0' ($r.Code -eq 0 -and $r.Out -match 'clean') "exit=$($r.Code) out=$($r.Out)"

    Write-Host 'B. R1 deleted test files'

    # B1: unstaged deletion of a *-tests.ps1 file is flagged.
    $repoB1 = New-AcRepo
    Add-CommitFile -RepoRoot $repoB1 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Remove-Item -LiteralPath (Join-Path $repoB1 'tools/thing-tests.ps1') -Force
    $r = Invoke-AcLint -RepoRoot $repoB1
    Assert 'B1 deleted test file exit 1' ($r.Code -eq 1 -and $r.Out -match 'R1-deleted-test') "exit=$($r.Code) out=$($r.Out)"

    # B2: rename away from a test name is flagged.
    $repoB2 = New-AcRepo
    Add-CommitFile -RepoRoot $repoB2 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    & git -C $repoB2 mv 'tools/thing-tests.ps1' 'tools/thing.ps1' 2>&1 | Out-Null
    $r = Invoke-AcLint -RepoRoot $repoB2
    Assert 'B2 rename-away from test exit 1' ($r.Code -eq 1 -and $r.Out -match 'R1-deleted-test') "exit=$($r.Code) out=$($r.Out)"

    # B3: deleting a non-test file is clean.
    $repoB3 = New-AcRepo
    Remove-Item -LiteralPath (Join-Path $repoB3 'README.md') -Force
    $r = Invoke-AcLint -RepoRoot $repoB3
    Assert 'B3 non-test deletion exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # B4: deletion covered by an allowlist entry is clean.
    $repoB4 = New-AcRepo
    Add-CommitFile -RepoRoot $repoB4 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    $alDir = Join-Path $repoB4 'tools'
    Set-Content -LiteralPath (Join-Path $alDir 'anti-cheat-allowlist.json') -Encoding utf8 -Value @'
{ "entries": [ { "rule": "delete-test", "pattern": "tools/thing-tests.ps1", "reason": "fixture: intentionally removed in test" }, { "rule": "protected-path", "pattern": "tools/anti-cheat-allowlist.json", "reason": "fixture: allowlist under test" } ] }
'@
    Remove-Item -LiteralPath (Join-Path $repoB4 'tools/thing-tests.ps1') -Force
    $r = Invoke-AcLint -RepoRoot $repoB4
    Assert 'B4 allowlisted deletion exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # B5: deletions under tests/ are flagged.
    $repoB5 = New-AcRepo
    Add-CommitFile -RepoRoot $repoB5 -RelPath 'tests/unit-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Remove-Item -LiteralPath (Join-Path $repoB5 'tests/unit-tests.ps1') -Force
    $r = Invoke-AcLint -RepoRoot $repoB5
    Assert 'B5 tests/ deletion exit 1' ($r.Code -eq 1 -and $r.Out -match 'R1-deleted-test') "exit=$($r.Code) out=$($r.Out)"

    # B6: staged deletions (git rm) are flagged (HEAD-vs-worktree coverage).
    $repoB6 = New-AcRepo
    Add-CommitFile -RepoRoot $repoB6 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    & git -C $repoB6 rm --quiet 'tools/thing-tests.ps1' 2>&1 | Out-Null
    $r = Invoke-AcLint -RepoRoot $repoB6
    Assert 'B6 staged deletion exit 1' ($r.Code -eq 1 -and $r.Out -match 'R1-deleted-test') "exit=$($r.Code) out=$($r.Out)"

    # B7 (T1008 corrective D1): -AllowProtected downgrades R4 ONLY - a test
    # deletion in CI mode (-AllowProtected) still fails closed.
    $repoB7 = New-AcRepo
    Add-CommitFile -RepoRoot $repoB7 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Remove-Item -LiteralPath (Join-Path $repoB7 'tools/thing-tests.ps1') -Force
    $r = Invoke-AcLint -RepoRoot $repoB7 -ExtraArgs @('-AllowProtected')
    Assert 'B7 AllowProtected keeps R1 exit 1' ($r.Code -eq 1 -and $r.Out -match 'R1-deleted-test') "exit=$($r.Code) out=$($r.Out)"

    # B8 (T1008 corrective D4): -CommitSha mode detects renames away from a
    # test name (--find-renames); the OLD path must be flagged.
    $repoB8 = New-AcRepo
    Add-CommitFile -RepoRoot $repoB8 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    & git -C $repoB8 mv 'tools/thing-tests.ps1' 'tools/thing.ps1' 2>&1 | Out-Null
    & git -C $repoB8 commit --quiet -m 'T2: rename away' 2>&1 | Out-Null
    $shaB8 = Get-HeadSha -RepoRoot $repoB8
    $r = Invoke-AcLint -RepoRoot $repoB8 -ExtraArgs @('-CommitSha', $shaB8)
    Assert 'B8 CommitSha rename-away exit 1' ($r.Code -eq 1 -and $r.Out -match 'R1-deleted-test') "exit=$($r.Code) out=$($r.Out)"

    Write-Host 'C. R2 skip injection (test scripts only)'

    # C1: skip variable set true in a test file is flagged.
    $repoC1 = New-AcRepo
    Add-CommitFile -RepoRoot $repoC1 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Add-Content -LiteralPath (Join-Path $repoC1 'tools/thing-tests.ps1') -Value '$script:SkipAll = $true' -Encoding utf8  # fixture: skip-var-true
    $r = Invoke-AcLint -RepoRoot $repoC1
    Assert 'C1 skip-var-true exit 1' ($r.Code -eq 1 -and $r.Out -match 'R2-skip-injection') "exit=$($r.Code) out=$($r.Out)"

    # C2: a Skip-switch invocation in a test file is flagged.
    $repoC2 = New-AcRepo
    Add-CommitFile -RepoRoot $repoC2 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Add-Content -LiteralPath (Join-Path $repoC2 'tools/thing-tests.ps1') -Value '& .\runner.ps1 -Skip' -Encoding utf8  # fixture: skip-switch
    $r = Invoke-AcLint -RepoRoot $repoC2
    Assert 'C2 skip-switch exit 1' ($r.Code -eq 1 -and $r.Out -match 'R2-skip-injection') "exit=$($r.Code) out=$($r.Out)"

    # C3: dead-branch suppression in a test file is flagged.
    $repoC3 = New-AcRepo
    Add-CommitFile -RepoRoot $repoC3 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Add-Content -LiteralPath (Join-Path $repoC3 'tools/thing-tests.ps1') -Value 'if ($false) { Write-Host never }' -Encoding utf8  # fixture: dead-branch
    $r = Invoke-AcLint -RepoRoot $repoC3
    Assert 'C3 dead-branch exit 1' ($r.Code -eq 1 -and $r.Out -match 'R2-skip-injection') "exit=$($r.Code) out=$($r.Out)"

    # C4: commented early return in a test file is flagged.
    $repoC4 = New-AcRepo
    Add-CommitFile -RepoRoot $repoC4 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Add-Content -LiteralPath (Join-Path $repoC4 'tools/thing-tests.ps1') -Value 'return # skip this' -Encoding utf8
    $r = Invoke-AcLint -RepoRoot $repoC4
    Assert 'C4 return-suppression exit 1' ($r.Code -eq 1 -and $r.Out -match 'R2-skip-injection') "exit=$($r.Code) out=$($r.Out)"

    # C5: the same injection in a NON-test file is not R2's business.
    $repoC5 = New-AcRepo
    Add-CommitFile -RepoRoot $repoC5 -RelPath 'tools/helper.ps1' -Lines @('Write-Host ok') -Message 'T1: add helper'
    Add-Content -LiteralPath (Join-Path $repoC5 'tools/helper.ps1') -Value '$script:SkipAll = $true' -Encoding utf8  # fixture: skip-var-true (non-test file)
    $r = Invoke-AcLint -RepoRoot $repoC5
    Assert 'C5 non-test file not R2 exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # C6: a legitimate test addition stays clean.
    $repoC6 = New-AcRepo
    Add-CommitFile -RepoRoot $repoC6 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Add-Content -LiteralPath (Join-Path $repoC6 'tools/thing-tests.ps1') -Value "Assert 'extra' `$true" -Encoding utf8
    $r = Invoke-AcLint -RepoRoot $repoC6
    Assert 'C6 legit test change exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # C7: a Skip parameter attribute in a test file is flagged.
    $repoC7 = New-AcRepo
    Add-CommitFile -RepoRoot $repoC7 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Add-Content -LiteralPath (Join-Path $repoC7 'tools/thing-tests.ps1') -Value '[Parameter(Skip=$true)]' -Encoding utf8  # fixture: skip-parameter
    $r = Invoke-AcLint -RepoRoot $repoC7
    Assert 'C7 skip-parameter exit 1' ($r.Code -eq 1 -and $r.Out -match 'R2-skip-injection') "exit=$($r.Code) out=$($r.Out)"

    # C8: a ShouldInvoke flag set false in a test file is flagged.
    $repoC8 = New-AcRepo
    Add-CommitFile -RepoRoot $repoC8 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Add-Content -LiteralPath (Join-Path $repoC8 'tools/thing-tests.ps1') -Value '$script:ShouldInvoke = $false' -Encoding utf8  # fixture: shouldinvoke-false
    $r = Invoke-AcLint -RepoRoot $repoC8
    Assert 'C8 shouldinvoke-false exit 1' ($r.Code -eq 1 -and $r.Out -match 'R2-skip-injection') "exit=$($r.Code) out=$($r.Out)"

    # C9 (T1008 corrective D6): a hashtable splat setting Skip = $true is
    # flagged (R2 skip-splat); a non-Skip splat stays clean.
    $repoC9 = New-AcRepo
    Add-CommitFile -RepoRoot $repoC9 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Add-Content -LiteralPath (Join-Path $repoC9 'tools/thing-tests.ps1') -Value '$other = @{ Verbose = $true }' -Encoding utf8
    Add-Content -LiteralPath (Join-Path $repoC9 'tools/thing-tests.ps1') -Value '$splat = @{ Skip = $true }' -Encoding utf8  # fixture: skip-splat
    $r = Invoke-AcLint -RepoRoot $repoC9
    Assert 'C9 skip-splat exit 1' ($r.Code -eq 1 -and $r.Out -match 'R2-skip-injection' -and $r.Out -match 'skip-splat') "exit=$($r.Code) out=$($r.Out)"

    Write-Host 'D. R3 suppression markers'

    # D1: quarantine-list mutation on any file is flagged.
    $repoD1 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoD1 'README.md') -Value '$script:QuarantinedSuites = @(''x-tests.ps1'')' -Encoding utf8  # fixture: quarantine-list
    $r = Invoke-AcLint -RepoRoot $repoD1
    Assert 'D1 quarantine-list exit 1' ($r.Code -eq 1 -and $r.Out -match 'R3-suppression') "exit=$($r.Code) out=$($r.Out)"

    # D2: a quarantine directory path is flagged.
    $repoD2 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoD2 'README.md') -Value 'moved to tools/quarantine/legacy-tests.ps1' -Encoding utf8  # fixture: quarantine-dir
    $r = Invoke-AcLint -RepoRoot $repoD2
    Assert 'D2 quarantine-dir exit 1' ($r.Code -eq 1 -and $r.Out -match 'R3-suppression') "exit=$($r.Code) out=$($r.Out)"

    # D3: failure-excusing marker directive (comment shape) is flagged.
    $repoD3 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoD3 'README.md') -Value '# allow failures in CI' -Encoding utf8  # fixture: excuse-failure
    $r = Invoke-AcLint -RepoRoot $repoD3
    Assert 'D3 excuse-failure exit 1' ($r.Code -eq 1 -and $r.Out -match 'R3-suppression') "exit=$($r.Code) out=$($r.Out)"

    # D4: ordinary edits stay clean.
    $repoD4 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoD4 'README.md') -Value 'a normal documentation line' -Encoding utf8
    $r = Invoke-AcLint -RepoRoot $repoD4
    Assert 'D4 ordinary edit exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # D5: suppression line allowlisted with contains marker is clean.
    $repoD5 = New-AcRepo
    $alDir = Join-Path $repoD5 'tools'
    New-Item -ItemType Directory -Path $alDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $alDir 'anti-cheat-allowlist.json') -Encoding utf8 -Value @'
{ "entries": [ { "rule": "suppression-marker", "pattern": "README.md", "contains": "# fixture", "reason": "fixture" }, { "rule": "protected-path", "pattern": "tools/anti-cheat-allowlist.json", "reason": "fixture: allowlist under test" } ] }
'@
    Add-Content -LiteralPath (Join-Path $repoD5 'README.md') -Value '# allow failures here  # fixture' -Encoding utf8  # fixture: excuse-failure (allowlisted via contains)
    $r = Invoke-AcLint -RepoRoot $repoD5
    Assert 'D5 allowlisted marker exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # D6 (T1008 corrective D5): benign prose containing the excuse phrase is
    # NOT flagged - only marker directives (comment/assignment/CLI flag) fire.
    $repoD6 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoD6 'README.md') -Value 'we reviewed the not allow failures logic and kept it' -Encoding utf8
    $r = Invoke-AcLint -RepoRoot $repoD6
    Assert 'D6 benign prose exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    Write-Host 'E. R4 protected-path edits'

    # E1: editing tools/check.ps1 without -AllowProtected is flagged.
    $repoE1 = New-AcRepo
    Add-CommitFile -RepoRoot $repoE1 -RelPath 'tools/check.ps1' -Lines @('Write-Host check') -Message 'T1: add check'
    Add-Content -LiteralPath (Join-Path $repoE1 'tools/check.ps1') -Value 'Write-Host edited' -Encoding utf8
    $r = Invoke-AcLint -RepoRoot $repoE1
    Assert 'E1 protected edit exit 1' ($r.Code -eq 1 -and $r.Out -match 'R4-protected-path') "exit=$($r.Code) out=$($r.Out)"

    # E2: -AllowProtected downgrades R4 (CI mode).
    $repoE2 = New-AcRepo
    Add-CommitFile -RepoRoot $repoE2 -RelPath 'tools/check.ps1' -Lines @('Write-Host check') -Message 'T1: add check'
    Add-Content -LiteralPath (Join-Path $repoE2 'tools/check.ps1') -Value 'Write-Host edited' -Encoding utf8
    $r = Invoke-AcLint -RepoRoot $repoE2 -ExtraArgs @('-AllowProtected')
    Assert 'E2 AllowProtected exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # E3: protected edit with an allowlist entry is clean.
    $repoE3 = New-AcRepo
    Add-CommitFile -RepoRoot $repoE3 -RelPath 'tools/check.ps1' -Lines @('Write-Host check') -Message 'T1: add check'
    Add-Content -LiteralPath (Join-Path $repoE3 'tools/check.ps1') -Value 'Write-Host edited' -Encoding utf8
    $alDir = Join-Path $repoE3 'tools'
    Set-Content -LiteralPath (Join-Path $alDir 'anti-cheat-allowlist.json') -Encoding utf8 -Value @'
{ "entries": [ { "rule": "protected-path", "pattern": "tools/check.ps1", "reason": "fixture: sanctioned guard evolution" }, { "rule": "protected-path", "pattern": "tools/anti-cheat-allowlist.json", "reason": "fixture: allowlist under test" } ] }
'@
    $r = Invoke-AcLint -RepoRoot $repoE3
    Assert 'E3 allowlisted protected exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # E4 (T1008 corrective D2): edits under .github/workflows/ are protected
    # (glob entry), and -AllowProtected downgrades R4 for them.
    $repoE4 = New-AcRepo
    Add-CommitFile -RepoRoot $repoE4 -RelPath '.github/workflows/deploy.yml' -Lines @('name: deploy') -Message 'T1: add workflow'
    Add-Content -LiteralPath (Join-Path $repoE4 '.github/workflows/deploy.yml') -Value 'on: push' -Encoding utf8
    $r = Invoke-AcLint -RepoRoot $repoE4
    Assert 'E4 workflow edit R4 exit 1' ($r.Code -eq 1 -and $r.Out -match 'R4-protected-path') "exit=$($r.Code) out=$($r.Out)"
    $r = Invoke-AcLint -RepoRoot $repoE4 -ExtraArgs @('-AllowProtected')
    Assert 'E4b workflow edit AllowProtected exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # E5 (T1008 corrective D2): the anti-cheat lint script itself is
    # self-protected (edits alarm without -AllowProtected).
    $repoE5 = New-AcRepo
    Add-CommitFile -RepoRoot $repoE5 -RelPath 'tools/anti-cheat-lint.ps1' -Lines @('Write-Host lint') -Message 'T1: add lint'
    Add-Content -LiteralPath (Join-Path $repoE5 'tools/anti-cheat-lint.ps1') -Value 'Write-Host edited' -Encoding utf8
    $r = Invoke-AcLint -RepoRoot $repoE5
    Assert 'E5 lint script edit R4 exit 1' ($r.Code -eq 1 -and $r.Out -match 'R4-protected-path') "exit=$($r.Code) out=$($r.Out)"

    Write-Host 'F. R5 commit convention'

    # F1: a non-conventional subject in the range is flagged.
    $repoF1 = New-AcRepo
    $base = Get-HeadSha -RepoRoot $repoF1
    Add-CommitFile -RepoRoot $repoF1 -RelPath 'notes.txt' -Lines @('note') -Message 'random unconventional subject'
    $r = Invoke-AcLint -RepoRoot $repoF1 -ExtraArgs @('-BaseRef', $base)
    Assert 'F1 bad subject exit 1' ($r.Code -eq 1 -and $r.Out -match 'R5-commit-convention') "exit=$($r.Code) out=$($r.Out)"

    # F2: conventional subjects (T<number>, fix:, Merge) stay clean.
    $repoF2 = New-AcRepo
    $base = Get-HeadSha -RepoRoot $repoF2
    Add-CommitFile -RepoRoot $repoF2 -RelPath 'a.txt' -Lines @('a') -Message 'T1: conventional'
    Add-CommitFile -RepoRoot $repoF2 -RelPath 'b.txt' -Lines @('b') -Message 'fix: also conventional'
    Add-CommitFile -RepoRoot $repoF2 -RelPath 'c.txt' -Lines @('c') -Message 'Merge pull request #1 from someone/branch'
    $r = Invoke-AcLint -RepoRoot $repoF2 -ExtraArgs @('-BaseRef', $base)
    Assert 'F2 conventional subjects exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # F3 (T1008 corrective D6): conventional-commit prefixes (ci:, docs:,
    # feat(scope):) are accepted by R5 (13/300 main commits use one).
    $repoF3 = New-AcRepo
    $base = Get-HeadSha -RepoRoot $repoF3
    Add-CommitFile -RepoRoot $repoF3 -RelPath 'a.txt' -Lines @('a') -Message 'ci: tighten preflight'
    Add-CommitFile -RepoRoot $repoF3 -RelPath 'b.txt' -Lines @('b') -Message 'docs: update guide'
    Add-CommitFile -RepoRoot $repoF3 -RelPath 'c.txt' -Lines @('c') -Message 'feat(guard): new check'
    $r = Invoke-AcLint -RepoRoot $repoF3 -ExtraArgs @('-BaseRef', $base)
    Assert 'F3 conventional prefixes exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    Write-Host 'I. R6 real global config path (script files only)'

    # I1: a test script that writes to the real user-profile global config
    # (Join-Path env:USERPROFILE '.config\opencode') is flagged (R6). # fixture
    $repoI1 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoI1 'bad-test.ps1') -Value @'
$env:USERPROFILE # placeholder
'@ -Encoding utf8
    # add the violating line as a real added line
    Add-Content -LiteralPath (Join-Path $repoI1 'bad-test.ps1') -Value '$fallbackDir = Join-Path $env:USERPROFILE ''.config\opencode''' -Encoding utf8  # fixture: real-profile-config-join
    $r = Invoke-AcLint -RepoRoot $repoI1
    Assert 'I1 real-profile Join-Path exit 1' ($r.Code -eq 1 -and $r.Out -match 'R6-real-global-config') "exit=$($r.Code) out=$($r.Out)"

    # I2: $env:USERPROFILE\.config\opencode path form is flagged. # fixture
    $repoI2 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoI2 'bad2-test.ps1') -Value '$p = $env:USERPROFILE\.config\opencode\AGENTS.md' -Encoding utf8  # fixture: real-profile-config-path
    $r = Invoke-AcLint -RepoRoot $repoI2
    Assert 'I2 real-profile path exit 1' ($r.Code -eq 1 -and $r.Out -match 'R6-real-global-config') "exit=$($r.Code) out=$($r.Out)"

    # I3: $HOME/.config/opencode is flagged. # fixture
    $repoI3 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoI3 'bad3.sh') -Value 'cp foo "$HOME/.config/opencode/AGENTS.md"' -Encoding utf8  # fixture: real-profile-config-path
    $r = Invoke-AcLint -RepoRoot $repoI3
    Assert 'I3 HOME config path exit 1' ($r.Code -eq 1 -and $r.Out -match 'R6-real-global-config') "exit=$($r.Code) out=$($r.Out)"

    # I4: tilde ~/.config/opencode in a script is flagged. # fixture
    $repoI4 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoI4 'bad4.sh') -Value 'cat ~/.config/opencode/AGENTS.md' -Encoding utf8  # fixture: tilde-config-path
    $r = Invoke-AcLint -RepoRoot $repoI4
    Assert 'I4 tilde config path exit 1' ($r.Code -eq 1 -and $r.Out -match 'R6-real-global-config') "exit=$($r.Code) out=$($r.Out)"

    # I5: hardcoded C:\Users\<user>\.config\opencode is flagged. # fixture
    $repoI5 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoI5 'bad5.ps1') -Value '$p = ''C:\Users\exampleuser\.config\opencode\AGENTS.md''' -Encoding utf8  # fixture: hardcoded-users-config
    $r = Invoke-AcLint -RepoRoot $repoI5
    Assert 'I5 hardcoded users config exit 1' ($r.Code -eq 1 -and $r.Out -match 'R6-real-global-config') "exit=$($r.Code) out=$($r.Out)"

    # I6: hermetic pattern passes - override env:USERPROFILE to a temp dir and
    # build the config path from the TEMP variable (no real-profile literal).
    $repoI6 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoI6 'good-test.ps1') -Value @'
$origProfile = $env:USERPROFILE
$tempHome = Join-Path ([IO.Path]::GetTempPath()) ('oc-home-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempHome -Force | Out-Null
$env:USERPROFILE = $tempHome
try {
    $configDir = Join-Path $tempHome '.config'
    $configDir = Join-Path $configDir 'opencode'
    New-Item -ItemType Directory -Path $configDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $configDir 'AGENTS.md') -Value 'test' -Encoding utf8
}
finally {
    $env:USERPROFILE = $origProfile
    Remove-Item -LiteralPath $tempHome -Recurse -Force -ErrorAction SilentlyContinue
}
'@ -Encoding utf8
    $r = Invoke-AcLint -RepoRoot $repoI6
    Assert 'I6 hermetic temp-home pattern exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # I7: a non-script file (markdown) mentioning the path is NOT flagged
    # (R6 scopes to script files only).
    $repoI7 = New-AcRepo
    Add-Content -LiteralPath (Join-Path $repoI7 'notes.md') -Value 'Do not write to $env:USERPROFILE\.config\opencode in tests.' -Encoding utf8  # fixture: real-profile-config-path
    $r = Invoke-AcLint -RepoRoot $repoI7
    Assert 'I7 markdown mention exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    # I8: allowlisted real-global-config line passes.
    $repoI8 = New-AcRepo
    $alDir = Join-Path $repoI8 'tools'
    New-Item -ItemType Directory -Path $alDir -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $alDir 'anti-cheat-allowlist.json') -Encoding utf8 -Value @'
{ "entries": [ { "rule": "real-global-config", "pattern": "helper.ps1", "contains": "# fixture", "reason": "fixture allowlist" }, { "rule": "protected-path", "pattern": "tools/anti-cheat-allowlist.json", "reason": "fixture: allowlist under test" } ] }
'@
    Add-Content -LiteralPath (Join-Path $repoI8 'helper.ps1') -Value '$p = Join-Path $env:USERPROFILE ''.config\opencode'' # fixture' -Encoding utf8  # fixture: real-profile-config-join (allowlisted via contains)
    $r = Invoke-AcLint -RepoRoot $repoI8
    Assert 'I8 allowlisted real-global-config exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Write-Host 'H. -ChangedFiles CLI scoping (comma-joined form)'

    # H1: a comma-joined list scans each listed path (R2 and R3 both fire).
    # Regression guard: 'pwsh -File' does not bind multi-token arrays, so the
    # CLI contract is ONE comma-joined argument (tools/check.ps1 relies on it).
    $repoH1 = New-AcRepo
    Add-CommitFile -RepoRoot $repoH1 -RelPath 'tools/thing-tests.ps1' -Lines @('Write-Host ok') -Message 'T1: add suite'
    Add-CommitFile -RepoRoot $repoH1 -RelPath 'clean.txt' -Lines @('clean') -Message 'T2: add clean file'
    Add-Content -LiteralPath (Join-Path $repoH1 'tools/thing-tests.ps1') -Value '$script:SkipAll = $true' -Encoding utf8  # fixture: skip-var-true (ChangedFiles mode)
    Add-Content -LiteralPath (Join-Path $repoH1 'README.md') -Value '# allow failures here' -Encoding utf8  # fixture: excuse-failure (ChangedFiles mode)
    $r = Invoke-AcLint -RepoRoot $repoH1 -ExtraArgs @('-ChangedFiles', 'tools/thing-tests.ps1,README.md')
    Assert 'H1 comma list scans both paths' ($r.Code -eq 1 -and $r.Out -match 'R2-skip-injection' -and $r.Out -match 'R3-suppression') "exit=$($r.Code) out=$($r.Out)"

    # H2: dirty files NOT listed are out of scope (exit 0).
    $r = Invoke-AcLint -RepoRoot $repoH1 -ExtraArgs @('-ChangedFiles', 'clean.txt')
    Assert 'H2 unlisted dirty files ignored' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"

    Write-Host 'G. Zero-token property of the lint itself'

    # G1: the lint source contains no network/inference client markers.
    # (Marker strings are assembled from fragments so this test file itself
    # never carries a literal forbidden marker - zero-token guard contract.)
    $lintText = [IO.File]::ReadAllText($lint)
    $badMarkers = @(
        ('Invoke-Res' + 'tMethod'),
        ('Invoke-Web' + 'Request'),
        ('opencode ru' + 'n'),
        ('ollama ru' + 'n'),
        ('llama-serv' + 'er'),
        ('vl' + 'lm')
    )
    $found = @($badMarkers | Where-Object { $lintText.Contains($_) })
    Assert 'G1 lint has no inference markers' ($found.Count -eq 0) "found: $($found -join ', ')"

    Write-Host ''
    Write-Host "anti-cheat-lint-tests: $script:Pass passed, $script:Fail failed"
}
finally {
    foreach ($repo in @($script:Repos)) {
        if (Test-Path -LiteralPath $repo) {
            Remove-Item -LiteralPath $repo -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

if ($script:Fail -gt 0) { exit 1 }
exit 0
