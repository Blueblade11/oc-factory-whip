#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/deny-path-commit-guard.ps1 (T1163 / #1305).

.DESCRIPTION
    Covers:
      A  fail-closed core: an edit-denied path without an Owner-Approved
         trailer fails; a valid trailer passes; non-denied paths pass;
         malformed trailers (no date, impossible calendar date, date without
         evidence, empty value) fail; the trailer key match is
         case-insensitive
      B  glob deny resources and live config sync: the guard reads the deny
         list from opencode.json at runtime; non-edit denies are ignored
      C  range grandfathering: legacy denied-path commits outside the audited
         range pass; a bare rev audits full history and fails; multi-commit
         ranges flag exactly the offending commit
      D  merge commits contribute no paths and do not crash the audit
      E  CLI contract: -Json payload, exit 0/1/2, fail-closed on missing or
         invalid config, missing repo root, and unresolved default range
      F  real-repo smoke: the current branch range (origin/main...HEAD) and
         the default mode are clean on this repository
      G  deny-list evasion resistance: the deny list is the union of the head
         and base configs, so a PR that clears permissions while editing a
         denied path still fails; an empty resolved union fails closed (2)

    Fixtures are temp git repos under TEMP that are removed afterwards. The
    real repository is only read (smoke tests). Never writes to the repository.

    Run with either edition:
      pwsh -NoProfile -File tools/deny-path-commit-guard-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure, 2 = usage/IO error.
#>
[CmdletBinding()]
param([string]$GuardPath = '')

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($GuardPath)) { $GuardPath = Join-Path $scriptDir 'deny-path-commit-guard.ps1' }
if (-not (Test-Path -LiteralPath $GuardPath -PathType Leaf)) {
    Write-Host "deny-path-commit-guard-tests: FAIL - guard not found: $GuardPath"
    exit 2
}

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$hostExe = (Get-Process -Id $PID).Path
function Invoke-Guard {
    param([Parameter(Mandatory = $true)][string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = (& $hostExe -NoProfile -File $GuardPath @Arguments 2>&1 | Out-String -Width 4096)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Code = $code; Output = [string]$out }
}

$utf8 = New-Object System.Text.UTF8Encoding($false)
function New-FixtureRepo {
    param([Parameter(Mandatory = $true)][string]$Path)
    New-Item -ItemType Directory -Path $Path -Force | Out-Null
    & git -C $Path init 2>&1 | Out-Null
    & git -C $Path symbolic-ref HEAD refs/heads/main 2>&1 | Out-Null
    & git -C $Path config user.name 'deny-path-test' | Out-Null
    & git -C $Path config user.email 'deny-path-test@example.invalid' | Out-Null
    & git -C $Path config core.autocrlf false | Out-Null
    & git -C $Path config commit.gpgsign false | Out-Null
}

$fixtureConfig = @'
{
  "permissions": [
    { "action": "shell", "resource": "rm -rf *", "effect": "deny" },
    { "action": "read", "resource": "docs/readme.md", "effect": "deny" },
    { "action": "edit", "resource": "opencode.json", "effect": "deny" },
    { "action": "edit", "resource": "tools/check.ps1", "effect": "deny" },
    { "action": "edit", "resource": "docs/locked/*", "effect": "deny" }
  ]
}
'@

function Set-FixtureConfig {
    param([Parameter(Mandatory = $true)][string]$Repo, [string]$Text = '')
    if ([string]::IsNullOrWhiteSpace($Text)) { $Text = $script:FixtureConfigText }
    [System.IO.File]::WriteAllText((Join-Path $Repo 'opencode.json'), $Text, $script:Utf8Fixture)
}
$script:Utf8Fixture = $utf8
$script:FixtureConfigText = $fixtureConfig

function Set-FixtureFile {
    param(
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][string]$RelPath,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $full = Join-Path $Repo ($RelPath -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    $dir = Split-Path -Parent $full
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($full, $Content, $utf8)
}

function New-FixtureCommit {
    param(
        [Parameter(Mandatory = $true)][string]$Repo,
        [Parameter(Mandatory = $true)][object]$Files,
        [Parameter(Mandatory = $true)][string]$Message
    )
    foreach ($k in $Files.Keys) { Set-FixtureFile -Repo $Repo -RelPath ([string]$k) -Content ([string]$Files[$k]) }
    $addArgs = @('add', '--') + @($Files.Keys)
    & git -C $Repo @addArgs 2>&1 | Out-Null
    & git -C $Repo commit --no-verify -m $Message 2>&1 | Out-Null
    return ((& git -C $Repo rev-parse HEAD | Out-String).Trim())
}

function Invoke-FixtureGit {
    param([Parameter(Mandatory = $true)][string]$Repo, [Parameter(Mandatory = $true)][string[]]$Arguments)
    & git -C $Repo @Arguments 2>&1 | Out-Null
}

$work = Join-Path $env:TEMP ('deny-path-commit-guard-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

try {
    $repo = Join-Path $work 'repo'
    New-FixtureRepo -Path $repo
    Set-FixtureConfig -Repo $repo

    Write-Host 'A. fail-closed core'
    $aDenied = New-FixtureCommit -Repo $repo -Files @{ 'tools/check.ps1' = "# touched by test`n" } -Message 'touch denied path without trailer'
    $a1 = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $aDenied)
    Assert 'A1 denied path without trailer fails closed' ($a1.Code -eq 1 -and $a1.Output -match 'FAIL' -and $a1.Output -match 'Owner-Approved' -and $a1.Output -match 'tools/check\.ps1') ("code=" + $a1.Code + " out=" + $a1.Output)
    Assert 'A1b failure output is actionable (trailer format + doc pointer)' (($a1.Output -match 'YYYY-MM-DD') -and ($a1.Output -match 'edit-deny-policy\.md'))
    $aApproved = New-FixtureCommit -Repo $repo -Files @{ 'tools/check.ps1' = "# touched with trailer`n" } -Message "touch denied path with trailer`n`nOwner-Approved: 2026-12-31 T1163 hermetic fixture evidence"
    $a2 = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $aApproved)
    Assert 'A2 denied path with valid trailer passes' ($a2.Code -eq 0 -and $a2.Output -match 'OK') ("code=" + $a2.Code + " out=" + $a2.Output)
    $aClean = New-FixtureCommit -Repo $repo -Files @{ 'docs/notes.md' = "plain notes`n" } -Message 'touch non-denied path'
    $a3 = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $aClean)
    Assert 'A3 non-denied path passes without trailer' ($a3.Code -eq 0) ("code=" + $a3.Code + " out=" + $a3.Output)

    $aNoDate = New-FixtureCommit -Repo $repo -Files @{ 'tools/check.ps1' = "# v2`n" } -Message "trailer without date`n`nOwner-Approved: approved by owner"
    $a4 = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $aNoDate)
    Assert 'A4 trailer without date fails closed' ($a4.Code -eq 1 -and $a4.Output -match 'malformed') ("code=" + $a4.Code + " out=" + $a4.Output)
    $aDateOnly = New-FixtureCommit -Repo $repo -Files @{ 'tools/check.ps1' = "# v3`n" } -Message "trailer date only`n`nOwner-Approved: 2026-12-31"
    $a5 = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $aDateOnly)
    Assert 'A5 trailer date without evidence fails closed' ($a5.Code -eq 1 -and $a5.Output -match 'malformed') ("code=" + $a5.Code + " out=" + $a5.Output)
    $aEmpty = New-FixtureCommit -Repo $repo -Files @{ 'tools/check.ps1' = "# v4`n" } -Message "empty trailer`n`nOwner-Approved:"
    $a6 = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $aEmpty)
    Assert 'A6 empty trailer value fails closed' ($a6.Code -eq 1 -and $a6.Output -match 'malformed') ("code=" + $a6.Code + " out=" + $a6.Output)
    $aLower = New-FixtureCommit -Repo $repo -Files @{ 'docs/notes.md' = "more notes`n" } -Message 'plain follow-up commit'
    $a7 = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $aLower)
    Assert 'A7 non-denied follow-up commit passes' ($a7.Code -eq 0) ("code=" + $a7.Code)

    # Case-insensitive trailer key is accepted.
    $repo2 = Join-Path $work 'repo-case'
    New-FixtureRepo -Path $repo2
    Set-FixtureConfig -Repo $repo2
    $c1 = New-FixtureCommit -Repo $repo2 -Files @{ 'seed.md' = "seed`n" } -Message 'seed'
    $c2 = New-FixtureCommit -Repo $repo2 -Files @{ 'tools/check.ps1' = "# case`n" } -Message "lowercase key trailer`n`nowner-approved: 2026-12-31 evidence text"
    $a7b = Invoke-Guard -Arguments @('-RepoRoot', $repo2, '-Base', $c1, '-Head', $c2)
    Assert 'A8 lowercase owner-approved key is accepted' ($a7b.Code -eq 0) ("code=" + $a7b.Code + " out=" + $a7b.Output)

    # Trailer dates must be real calendar dates (regex-only \d{4}-\d{2}-\d{2} is not enough).
    $aBadDate = New-FixtureCommit -Repo $repo -Files @{ 'tools/check.ps1' = "# v5`n" } -Message "impossible date trailer`n`nOwner-Approved: 2026-99-99 evidence text"
    $a9 = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $aBadDate)
    Assert 'A9 impossible calendar date (2026-99-99) fails closed' ($a9.Code -eq 1 -and $a9.Output -match 'malformed') ("code=" + $a9.Code + " out=" + $a9.Output)
    $aLeap = New-FixtureCommit -Repo $repo -Files @{ 'tools/check.ps1' = "# v6`n" } -Message "leap day trailer`n`nOwner-Approved: 2024-02-29 evidence text"
    $a10 = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $aLeap)
    Assert 'A10 valid leap day (2024-02-29) passes' ($a10.Code -eq 0) ("code=" + $a10.Code + " out=" + $a10.Output)

    Write-Host 'B. glob deny resources and config sync'
    $b1 = New-FixtureCommit -Repo $repo -Files @{ 'docs/locked/secret.md' = "locked`n" } -Message 'touch glob-denied path'
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $b1)
    Assert 'B1 glob deny (docs/locked/*) matches child path' ($r.Code -eq 1 -and $r.Output -match 'docs/locked/secret\.md') ("code=" + $r.Code + " out=" + $r.Output)
    $b2 = New-FixtureCommit -Repo $repo -Files @{ 'docs/locked.txt' = "sibling`n" } -Message 'touch path outside glob'
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $b2)
    Assert 'B2 path outside the glob passes' ($r.Code -eq 0) ("code=" + $r.Code + " out=" + $r.Output)

    $syncConfig = @'
{
  "permissions": [
    { "action": "edit", "resource": "opencode.json", "effect": "deny" },
    { "action": "edit", "resource": "tools/check.ps1", "effect": "deny" },
    { "action": "edit", "resource": "src/secrets/*", "effect": "deny" }
  ]
}
'@
    Set-FixtureConfig -Repo $repo -Text $syncConfig
    $b3 = New-FixtureCommit -Repo $repo -Files @{ 'src/secrets/token.txt' = "x" } -Message 'touch new config deny path'
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $b3)
    Assert 'B3 guard reads the live deny list from opencode.json' ($r.Code -eq 1 -and $r.Output -match 'src/secrets/token\.txt') ("code=" + $r.Code + " out=" + $r.Output)
    $b4 = New-FixtureCommit -Repo $repo -Files @{ 'src/app.txt' = "code" } -Message 'touch non-denied new path'
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo, '-Head', $b4)
    Assert 'B4 non-denied path under the same prefix passes' ($r.Code -eq 0) ("code=" + $r.Code)

    $repo3 = Join-Path $work 'repo-nonedit'
    New-FixtureRepo -Path $repo3
    Set-FixtureConfig -Repo $repo3
    $n1 = New-FixtureCommit -Repo $repo3 -Files @{ 'docs/readme.md' = "readme`n" } -Message 'touch read-denied path only'
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo3, '-Head', $n1)
    Assert 'B5 non-edit deny entries are not enforced by this guard' ($r.Code -eq 0) ("code=" + $r.Code + " out=" + $r.Output)

    Write-Host 'C. range grandfathering'
    $repo4 = Join-Path $work 'repo-legacy'
    New-FixtureRepo -Path $repo4
    Set-FixtureConfig -Repo $repo4
    $legacy = New-FixtureCommit -Repo $repo4 -Files @{ 'tools/check.ps1' = "# legacy edit, no trailer`n" } -Message 'legacy denied-path commit'
    $mid = New-FixtureCommit -Repo $repo4 -Files @{ 'docs/after.md' = "after`n" } -Message 'post-legacy clean commit'
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo4, '-Base', $legacy, '-Head', $mid)
    Assert 'C1 legacy denied commit outside the range is grandfathered' ($r.Code -eq 0) ("code=" + $r.Code + " out=" + $r.Output)
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo4, '-Range', $mid)
    Assert 'C2 bare rev audits full history and flags the legacy commit' ($r.Code -eq 1) ("code=" + $r.Code + " out=" + $r.Output)
    $base5 = New-FixtureCommit -Repo $repo4 -Files @{ 'docs/range-base.md' = "base" } -Message 'range base'
    $bad5 = New-FixtureCommit -Repo $repo4 -Files @{ 'tools/check.ps1' = "# range edit`n" } -Message 'range denied commit RANGE_DENIED_SUBJECT'
    $tip5 = New-FixtureCommit -Repo $repo4 -Files @{ 'docs/range-tip.md' = "tip" } -Message 'range clean tip'
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo4, '-Base', $base5, '-Head', $tip5, '-Json')
    $parsed = $null
    try { $parsed = $r.Output | ConvertFrom-Json } catch { }
    Assert 'C3 multi-commit range flags exactly the offending commit' ($r.Code -eq 1 -and $null -ne $parsed -and @($parsed.violations).Count -eq 1 -and $parsed.violations[0].sha -eq $bad5) ("code=" + $r.Code)
    Assert 'C3b violation records the denied paths and trailer state' ($null -ne $parsed -and (@($parsed.violations[0].paths) -contains 'tools/check.ps1') -and $parsed.violations[0].trailer -eq 'missing')

    Write-Host 'D. merge commits'
    $repo6 = Join-Path $work 'repo-merge'
    New-FixtureRepo -Path $repo6
    Set-FixtureConfig -Repo $repo6
    $mBase = New-FixtureCommit -Repo $repo6 -Files @{ 'shared.txt' = "base`n" } -Message 'merge base'
    Invoke-FixtureGit -Repo $repo6 -Arguments @('checkout', '-b', 'side')
    $mSide = New-FixtureCommit -Repo $repo6 -Files @{ 'side.txt' = "side`n" } -Message 'side clean commit'
    Invoke-FixtureGit -Repo $repo6 -Arguments @('checkout', 'main')
    Invoke-FixtureGit -Repo $repo6 -Arguments @('merge', '--no-ff', '-m', 'merge side', 'side')
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo6, '-Base', $mBase, '-Head', 'HEAD')
    Assert 'D1 merge commit contributes no paths and audit stays clean' ($r.Code -eq 0) ("code=" + $r.Code + " out=" + $r.Output)

    Write-Host 'E. CLI contract'
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo6, '-Base', $mBase, '-Head', $mSide, '-Json')
    $parsed = $null
    try { $parsed = $r.Output | ConvertFrom-Json } catch { }
    Assert 'E1 -Json clean payload ok=true with empty violations' ($r.Code -eq 0 -and $null -ne $parsed -and $parsed.ok -eq $true -and @($parsed.violations).Count -eq 0) ("code=" + $r.Code)
    $r = Invoke-Guard -Arguments @('-RepoRoot', (Join-Path $work 'missing-repo'))
    Assert 'E2 missing repo root exits 2' ($r.Code -eq 2) ("code=" + $r.Code + " out=" + $r.Output)
    $repo7 = Join-Path $work 'repo-noconfig'
    New-FixtureRepo -Path $repo7
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo7, '-Range', 'HEAD')
    Assert 'E3 missing opencode.json fails closed (exit 2)' ($r.Code -eq 2 -and $r.Output -match 'config not found') ("code=" + $r.Code + " out=" + $r.Output)
    $repo8 = Join-Path $work 'repo-badjson'
    New-FixtureRepo -Path $repo8
    [System.IO.File]::WriteAllText((Join-Path $repo8 'opencode.json'), '{ not json', $utf8)
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo8, '-Range', 'HEAD')
    Assert 'E4 invalid JSON config fails closed (exit 2)' ($r.Code -eq 2 -and $r.Output -match 'not valid JSON') ("code=" + $r.Code + " out=" + $r.Output)
    $r = Invoke-Guard -Arguments @('-RepoRoot', $repo4)
    Assert 'E5 unresolved default range fails closed (exit 2)' ($r.Code -eq 2 -and $r.Output -match 'no audit range') ("code=" + $r.Code + " out=" + $r.Output)

    Write-Host 'G. deny-list evasion resistance (base-union + empty-union fail-closed)'
    # Evasion: the base side carries edit-deny rules; the PR commit clears
    # permissions in opencode.json AND edits tools/check.ps1 in the same
    # commit. The union of base + head deny lists must still flag it.
    $repoEvade = Join-Path $work 'repo-evasion'
    New-FixtureRepo -Path $repoEvade
    $evadeBase = New-FixtureCommit -Repo $repoEvade -Files @{ 'opencode.json' = $script:FixtureConfigText; 'seed.md' = "seed`n" } -Message 'base: edit-deny rules committed'
    Set-FixtureConfig -Repo $repoEvade -Text '{ "permissions": [] }'
    $evadeHead = New-FixtureCommit -Repo $repoEvade -Files @{ 'opencode.json' = '{ "permissions": [] }'; 'tools/check.ps1' = "# evasion edit`n" } -Message 'evade: clear permissions and edit tools/check.ps1'
    $g1 = Invoke-Guard -Arguments @('-RepoRoot', $repoEvade, '-Base', $evadeBase, '-Head', $evadeHead, '-Json')
    $parsed = $null
    try { $parsed = $g1.Output | ConvertFrom-Json } catch { }
    Assert 'G1 clearing permissions in-PR does not un-deny the path (base union enforced)' ($g1.Code -eq 1 -and $null -ne $parsed -and (@($parsed.violations[0].paths) -contains 'tools/check.ps1')) ("code=" + $g1.Code + " out=" + $g1.Output)
    Assert 'G1b the base deny list is reported in the union' ($null -ne $parsed -and (@($parsed.denied_resources) -contains 'tools/check.ps1') -and (@($parsed.base_denied) -contains 'tools/check.ps1')) ("code=" + $g1.Code)
    $g1c = Invoke-Guard -Arguments @('-RepoRoot', $repoEvade, '-Range', ($evadeBase + '...' + $evadeHead))
    Assert 'G1c same evasion flagged via a...b range (merge-base union)' ($g1c.Code -eq 1 -and $g1c.Output -match 'tools/check\.ps1') ("code=" + $g1c.Code + " out=" + $g1c.Output)

    # Empty resolved union (no edit-deny entries in head OR base config) fails
    # closed with exit 2 instead of silently auditing nothing.
    $repoEmpty = Join-Path $work 'repo-empty-union'
    New-FixtureRepo -Path $repoEmpty
    $eBase = New-FixtureCommit -Repo $repoEmpty -Files @{ 'opencode.json' = '{ "permissions": [ { "action": "shell", "resource": "rm -rf *", "effect": "deny" } ] }'; 'seed.md' = "seed`n" } -Message 'base: no edit-deny entries'
    Set-FixtureConfig -Repo $repoEmpty -Text '{ "permissions": [] }'
    $eHead = New-FixtureCommit -Repo $repoEmpty -Files @{ 'docs/notes.md' = "note`n" } -Message 'head: edit-deny entries absent everywhere'
    $g2 = Invoke-Guard -Arguments @('-RepoRoot', $repoEmpty, '-Base', $eBase, '-Head', $eHead)
    Assert 'G2 empty deny-list union fails closed (exit 2)' ($g2.Code -eq 2 -and $g2.Output -match 'union is empty') ("code=" + $g2.Code + " out=" + $g2.Output)
    $g3 = Invoke-Guard -Arguments @('-RepoRoot', $repoEmpty, '-Head', $eHead)
    Assert 'G3 empty union also fails closed in head-only mode' ($g3.Code -eq 2 -and $g3.Output -match 'union is empty') ("code=" + $g3.Code + " out=" + $g3.Output)

    Write-Host 'F. real-repo smoke'
    $originCheck = & git -C $repoRoot rev-parse --verify --quiet origin/main 2>&1
    if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace([string]$originCheck)) {
        $r = Invoke-Guard -Arguments @('-RepoRoot', $repoRoot, '-Range', 'origin/main...HEAD')
        Assert 'F1 real repo PR range audits clean' ($r.Code -eq 0) ("code=" + $r.Code + " out=" + $r.Output)
        $r = Invoke-Guard -Arguments @('-RepoRoot', $repoRoot)
        Assert 'F2 real repo default mode (origin/main...HEAD) audits clean' ($r.Code -eq 0 -and $r.Output -match 'origin/main\.\.\.HEAD') ("code=" + $r.Code + " out=" + $r.Output)
    }
    else {
        Write-Host '  SKIP  F1/F2 origin/main not available in this checkout'
    }
}
finally {
    if (Test-Path -LiteralPath $work) {
        try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

Write-Host ''
Write-Host ("deny-path-commit-guard-tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0