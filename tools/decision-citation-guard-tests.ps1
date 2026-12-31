#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/decision-citation-guard.ps1 (T1133 / #1140).

.DESCRIPTION
    Covers: a valid citation resolves; a missing citation fails closed with
    file:line and the missing ID; historical/archived IDs resolve via the
    archive index dir; explicit-absence prose does not false-positive; the
    -AllowAbsentIds / baseline absent_ids exemption works; exit codes 0/1;
    and bounded output (-MaxFindings truncates).
#>
[CmdletBinding()]
param([string]$GuardPath = '')
$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $GuardPath) { $GuardPath = Join-Path $scriptDir 'decision-citation-guard.ps1' }

$script:Passed = 0
$script:Failed = 0
function Assert([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:Passed++; Write-Output "  PASS  $name" }
    else { $script:Failed++; Write-Output "  FAIL  $name $detail" }
}

$utf8 = New-Object System.Text.UTF8Encoding($false)
$work = Join-Path $env:TEMP ('dcg-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

function New-Fixture {
    param([string]$Name)
    $root = Join-Path $work $Name
    New-Item -ItemType Directory -Path (Join-Path $root 'docs') -Force | Out-Null
    $decisions = @(
        '# Decision Log',
        '',
        '## D-001 - 2026-12-14 - First decision',
        'Body of the first decision.',
        '',
        '## D-249 - Concurrent worker cap x2 (owner, 2026-12-30)',
        'Body of the worker-cap decision.',
        ''
    ) -join "`n"
    [System.IO.File]::WriteAllText((Join-Path $root 'docs/DECISIONS.md'), $decisions, $utf8)
    $prod = Join-Path $root '.harness'
    New-Item -ItemType Directory -Path $prod -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $prod 'DECISIONS.md'), $decisions, $utf8)
    return $root
}

function Write-Note {
    param([string]$Root, [string]$Name, [string]$Text)
    $p = Join-Path $Root $Name
    $dir = Split-Path -Parent $p
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($p, $Text, $utf8)
    return $p
}

try {
    . $GuardPath

    # T1 - a valid citation resolves (pass).
    $t1 = New-Fixture 'valid'
    $null = Write-Note $t1 'docs/note.md' "Per D-001 this is fine, and per D-249 the cap is 2.`n"
    $r1 = Test-DecisionCitations -RepoRoot $t1 -Paths @('docs/note.md')
    Assert 'T1 valid citation resolves' ($r1.Ok -and $r1.Total -eq 0) ((@($r1.Errors)) -join '; ')

    # T2 - a missing citation fails closed with file:line and the missing ID.
    $t2 = New-Fixture 'missing'
    $null = Write-Note $t2 'docs/note.md' "Line one is fine.`nSee D-999 for the ruling.`n"
    $r2 = Test-DecisionCitations -RepoRoot $t2 -Paths @('docs/note.md')
    $e2 = (@($r2.Errors) -join ' | ')
    Assert 'T2 missing citation fails closed' ((-not $r2.Ok) -and $r2.Total -eq 1) $e2
    Assert 'T2 error names file:line' ($e2 -match 'docs[\\/]note\.md:2') $e2
    Assert 'T2 error names missing ID' ($e2 -match 'D-999') $e2

    # T3 - historical (archived) IDs resolve through -IndexDir.
    $t3 = New-Fixture 'historical'
    $arch = Join-Path $t3 '.harness/archive'
    New-Item -ItemType Directory -Path $arch -Force | Out-Null
    $archiveText = "## D-083: Off-peak takeover`n`n[2026-12-26] D-084: routing audit`n## D-085 (2026-12-26) - owner decisions`n"
    [System.IO.File]::WriteAllText((Join-Path $arch 'DECISIONS-2026.md'), $archiveText, $utf8)
    $null = Write-Note $t3 'docs/old.md' "See D-083 and D-084 and D-085.`n"
    $r3 = Test-DecisionCitations -RepoRoot $t3 -Paths @('docs/old.md') -IndexDir @($arch)
    Assert 'T3 archived IDs resolve with -IndexDir' ($r3.Ok -and $r3.Total -eq 0) ((@($r3.Errors)) -join '; ')
    $r3b = Test-DecisionCitations -RepoRoot $t3 -Paths @('docs/old.md')
    Assert 'T3 archived IDs unresolved without -IndexDir' ((-not $r3b.Ok) -and $r3b.Total -eq 3) ((@($r3b.Errors)) -join '; ')

    # T4 - explicit-absence prose must not false-positive.
    $t4 = New-Fixture 'absent-prose'
    $null = Write-Note $t4 'docs/absence.md' "No D-999 entry exists; it was never recorded.`nD-998 does not exist and is not defined.`n"
    $r4 = Test-DecisionCitations -RepoRoot $t4 -Paths @('docs/absence.md')
    Assert 'T4 explicit-absence prose is exempt' ($r4.Ok -and $r4.Total -eq 0) ((@($r4.Errors)) -join '; ')

    # T5 - a real citation on the same page as absence prose still fails.
    $t5 = New-Fixture 'mixed'
    $null = Write-Note $t5 'docs/mixed.md' "No D-999 entry exists.`nHowever D-948 is cited as authoritative.`n"
    $r5 = Test-DecisionCitations -RepoRoot $t5 -Paths @('docs/mixed.md')
    $e5 = (@($r5.Errors) -join ' | ')
    Assert 'T5 absence prose does not mask a real phantom citation' ((-not $r5.Ok) -and $r5.Total -eq 1 -and $e5 -match 'D-948' -and $e5 -notmatch 'D-999') $e5

    # T6 - -AllowAbsentIds exempts a listed id.
    $t6 = New-Fixture 'allow'
    $null = Write-Note $t6 'docs/a.md' "See D-453 for the contract.`n"
    $before6 = Test-DecisionCitations -RepoRoot $t6 -Paths @('docs/a.md')
    $after6 = Test-DecisionCitations -RepoRoot $t6 -Paths @('docs/a.md') -AllowAbsentIds 'D-453'
    Assert 'T6 unlisted id fails before exemption' (-not $before6.Ok) ((@($before6.Errors)) -join '; ')
    Assert 'T6 -AllowAbsentIds exempts the listed id' ($after6.Ok) ((@($after6.Errors)) -join '; ')

    # T7 - baseline known_ids resolve; baseline absent_ids exempt without becoming known.
    $t7 = New-Fixture 'baseline'
    $null = Write-Note $t7 'tools/decision-citation-baseline.json' ('{"schema":1,"known_ids":["D-777"],"absent_ids":["D-453"]}')
    $null = Write-Note $t7 'docs/b.md' "See D-777 and D-453.`n"
    $r7 = Test-DecisionCitations -RepoRoot $t7 -Paths @('docs/b.md')
    Assert 'T7 baseline known_ids and absent_ids resolve' ($r7.Ok -and $r7.Total -eq 0) ((@($r7.Errors)) -join '; ')
    Assert 'T7 absent id is NOT reported as a known decision' (-not ($r7.KnownIds -contains '453')) (($r7.KnownIds) -join ',')
    Assert 'T7 known id IS reported as known' ($r7.KnownIds -contains '777') (($r7.KnownIds) -join ',')

    # T8 - exit codes: 0 pass, 1 fail (child host, real CLI path).
    $hostExe = (Get-Command 'pwsh' -ErrorAction SilentlyContinue).Source
    if (-not $hostExe) { $hostExe = (Get-Command 'powershell.exe' -ErrorAction SilentlyContinue).Source }
    $t8 = New-Fixture 'cli'
    $null = Write-Note $t8 'docs/ok.md' "See D-001.`n"
    $out8a = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $GuardPath -RepoRoot $t8 -Paths 'docs/ok.md' 2>&1
    $code8a = $LASTEXITCODE
    $null = Write-Note $t8 'docs/bad.md' "See D-999.`n"
    $out8b = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $GuardPath -RepoRoot $t8 -Paths 'docs/bad.md' 2>&1
    $code8b = $LASTEXITCODE
    Assert 'T8 CLI exits 0 when all citations resolve' ($code8a -eq 0) ("exit $code8a :: " + ($out8a -join ' '))
    Assert 'T8 CLI exits 1 when a citation is missing' ($code8b -eq 1) ("exit $code8b :: " + ($out8b -join ' '))

    # T9 - bounded output: -MaxFindings truncates errors and reports the remainder.
    $t9 = New-Fixture 'bounded'
    $lines = @()
    for ($i = 1; $i -le 12; $i++) { $lines += ("phantom D-$('{0:D3}' -f (800 + $i)) here") }
    $null = Write-Note $t9 'docs/many.md' (($lines -join "`n") + "`n")
    $r9 = Test-DecisionCitations -RepoRoot $t9 -Paths @('docs/many.md') -MaxFindings 2
    $e9 = (@($r9.Errors) -join ' | ')
    Assert 'T9 -MaxFindings caps emitted findings' ($r9.Findings.Count -eq 2) ("findings=" + $r9.Findings.Count)
    Assert 'T9 -MaxFindings reports total and truncation' ($r9.Total -eq 12 -and $r9.Truncated) ("total=" + $r9.Total)
    Assert 'T9 truncation note names suppressed count' ($e9 -match '10 more') $e9

    # T10 - explicit -AbsencePattern override is honoured.
    $t10 = New-Fixture 'pattern'
    $null = Write-Note $t10 'docs/p.md' "Unverified claim D-946 pending audit.`n"
    $pat = 'unverified\s+claim\s+D-###'
    $r10a = Test-DecisionCitations -RepoRoot $t10 -Paths @('docs/p.md')
    $r10b = Test-DecisionCitations -RepoRoot $t10 -Paths @('docs/p.md') -AbsencePattern $pat
    Assert 'T10 custom AbsencePattern is applied' ((-not $r10a.Ok) -and $r10b.Ok) ((@($r10b.Errors)) -join '; ')

    # T11 - heading lines in a decision log never count as citations.
    $t11 = New-Fixture 'heading'
    $null = Write-Note $t11 'docs/head.md' "## D-555 - Some heading`nBody.`n"
    $r11 = Test-DecisionCitations -RepoRoot $t11 -Paths @('docs/head.md')
    Assert 'T11 a markdown heading is not a citation' ($r11.Ok) ((@($r11.Errors)) -join '; ')

    # T12 - real repo root (this worktree) passes with the shipped baseline.
    $repoRoot = Split-Path -Parent $scriptDir
    if (Test-Path -LiteralPath (Join-Path $repoRoot 'docs/DECISIONS.md') -PathType Leaf) {
        $r12 = Test-DecisionCitations -RepoRoot $repoRoot
        Assert 'T12 current repo root passes' ($r12.Ok) ((@($r12.Errors) | Select-Object -First 3) -join '; ')
    }
    else {
        Assert 'T12 current repo root passes (skipped: no docs/DECISIONS.md)' $true
    }
}
finally {
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Output ""
Write-Output ("decision-citation-guard-tests: {0} passed, {1} failed" -f $script:Passed, $script:Failed)
if ($script:Failed -gt 0) { exit 1 }
exit 0
