# context-budget-compact-tests.ps1 - hermetic tests for context-budget-compact.ps1
# (T312, issue #355). Temp fixtures only.
#
# Run with either edition:
#   pwsh modules/factory-tools/tools/context-budget-compact-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/context-budget-compact-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$compactScript = Join-Path $PSScriptRoot 'context-budget-compact.ps1'
$lintScript = Join-Path $PSScriptRoot 'context-budget-lint.ps1'
$pass = 0
$fail = 0
function Assert { param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('cbc-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Write-FixtureFile {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}
function Read-Text { param([string]$Path) return [System.IO.File]::ReadAllText($Path) }
function Get-EntryTexts {
    # Same boundary rules as the tool: an entry starts at '## ' or '[date]'.
    param([string]$Text)
    $lines = @([regex]::Split($Text, '(?<=\n)') | Where-Object { $_ -ne '' })
    $entries = @()
    $cur = $null
    foreach ($line in $lines) {
        if (($line -match '^##\s') -or ($line -match '^\[\d{4}-\d{2}-\d{2}\]')) {
            if ($null -ne $cur) { $entries += ($cur -join '') }
            $cur = @($line)
        }
        elseif ($null -ne $cur) { $cur += $line }
    }
    if ($null -ne $cur) { $entries += ($cur -join '') }
    return ,$entries
}
function Invoke-Tool {
    param([string]$Script, [string[]]$ToolArgs)
    # Convert '-Name', value pairs (a bare '-Switch' becomes $true) to a
    # hashtable: named binding via hashtable splatting is honoured uniformly
    # across editions, while array splatting of parameter names is not.
    $h = @{}
    $i = 0
    while ($i -lt $ToolArgs.Count) {
        $name = $ToolArgs[$i]
        if (-not $name.StartsWith('-')) { throw "tool args must be -Name value pairs (got '$name')" }
        $i++
        if (($i -lt $ToolArgs.Count) -and -not $ToolArgs[$i].StartsWith('-')) { $h[$name.Substring(1)] = $ToolArgs[$i]; $i++ }
        else { $h[$name.Substring(1)] = $true }
    }
    $out = & $Script @h *>&1 | Out-String
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $out }
}

# Mixed-format fixture (all 2026 so one archive file): headings with 'D-', a
# heading without the dash, a date-only heading, and trailing one-liners.
function New-MixedContent {
    return @(
        '# Decision Log - fixture',
        '',
        'Append-only. Never delete.',
        '',
        '## D-001 - 2026-12-14 - First decision',
        'Body one.',
        'More body.',
        '',
        '## D002 - 2026-12-16 - Second (no dash)',
        'Body two.',
        '',
        '## 2026-12-15 - Dated entry without id',
        'Body three.',
        '',
        '[2026-12-21] D-101 - One-liner A',
        '[2026-12-21] D-102 - One-liner B'
    ) -join "`n" | ForEach-Object { $_ + "`n" }
}
function New-Fixture {
    param([string]$Name, [string]$Content, [bool]$Crlf = $false)
    $r = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path (Join-Path $r '.harness') | Out-Null
    $text = $Content
    if ($Crlf) { $text = $text -replace "`r?`n", "`r`n" }
    Write-FixtureFile (Join-Path $r '.harness\DECISIONS.md') $text
    return $r
}

try {
    # --- T01: dry-run is the default and writes nothing ---------------------
    $r = New-Fixture 't01' (New-MixedContent)
    $decPath = Join-Path $r '.harness\DECISIONS.md'
    $before = Read-Text $decPath
    $t = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '2')
    Assert 'T01 dry-run exits 0' ($t.Exit -eq 0) "exit=$($t.Exit) out=$($t.Out)"
    Assert 'T01b dry-run announced' ($t.Out -match 'DRY-RUN') $t.Out
    Assert 'T01c dry-run left the file untouched' ((Read-Text $decPath) -eq $before)
    Assert 'T01d dry-run created no archive' (-not (Test-Path -LiteralPath (Join-Path $r '.harness\archive')))

    # --- T02/T03: -Apply compacts, and the round-trip is lossless ------------
    $r = New-Fixture 't02' (New-MixedContent)
    $decPath = Join-Path $r '.harness\DECISIONS.md'
    $origEntries = (Get-EntryTexts (Read-Text $decPath)) -join ''
    $t = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '2', '-Apply')
    $archivePath = Join-Path $r '.harness\archive\DECISIONS-2026.md'
    Assert 'T02 -Apply exits 0' ($t.Exit -eq 0) "exit=$($t.Exit) out=$($t.Out)"
    Assert 'T02b -Apply announced' ($t.Out -match 'APPLIED') $t.Out
    Assert 'T02c archive file created' (Test-Path -LiteralPath $archivePath)
    $live = Read-Text $decPath
    Assert 'T02d live file keeps the generated header' ($live -match 'context-budget-compact: generated header')
    Assert 'T02e live file names the archive path' ($live -match '\.harness/archive/DECISIONS-2026\.md')
    Assert 'T02f live file keeps the most recent entries in full' ($live -match '\[2026-12-21\] D-102 - One-liner B')
    Assert 'T02g live file no longer holds the old heading' (-not $live.Contains('## D-001 - 2026-12-14'))
    Assert 'T02h index lists an archived id' ($live -match 'D-001')
    Assert 'T02i index lists a live id' ($live -match 'D-102.*\[live\]')
    $archive = Read-Text $archivePath
    $liveEntries = (Get-EntryTexts $live) -join ''
    Assert 'T03 archive + live entries reconstruct the original entries' (($archive + $liveEntries) -eq $origEntries) "orig=$($origEntries.Length) got=$(($archive + $liveEntries).Length)"

    # --- T04: idempotent re-run ---------------------------------------------
    $liveBefore = Read-Text $decPath
    $archBefore = Read-Text $archivePath
    $t = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '2', '-Apply')
    Assert 'T04 re-run exits 0' ($t.Exit -eq 0) "exit=$($t.Exit)"
    Assert 'T04b re-run reports no-op' ($t.Out -match 'no-op') $t.Out
    Assert 'T04c re-run left the live file unchanged' ((Read-Text $decPath) -eq $liveBefore)
    Assert 'T04d re-run left the archive unchanged' ((Read-Text $archivePath) -eq $archBefore)

    # --- T05: CRLF line endings preserved ------------------------------------
    $r = New-Fixture 't05' (New-MixedContent) -Crlf $true
    $t = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '2', '-Apply')
    $live = Read-Text (Join-Path $r '.harness\DECISIONS.md')
    $archive = Read-Text (Join-Path $r '.harness\archive\DECISIONS-2026.md')
    Assert 'T05 CRLF preserved in the live file' ($live -match "`r`n" -and $live -notmatch "(?<!`r)`n") 'live file has bare LF'
    Assert 'T05b CRLF preserved in the archive' ($archive -match "`r`n" -and $archive -notmatch "(?<!`r)`n") 'archive has bare LF'

    # --- T06: written UTF-8 without BOM --------------------------------------
    $bytes = [System.IO.File]::ReadAllBytes((Join-Path $r '.harness\DECISIONS.md'))
    $isBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    Assert 'T06 live file written without BOM' (-not $isBom)

    # --- T07: entries split into one archive per year ------------------------
    $content = @(
        '# D', '## D-201 - 2025-01-05 - Old', 'old body', '', '## D-202 - 2026-01-05 - New', 'new body', '', '## D-203 - 2026-02-05 - Newer', 'newer body'
    ) -join "`n" | ForEach-Object { $_ + "`n" }
    $r = New-Fixture 't07' $content
    $t = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '1', '-Apply')
    Assert 'T07 exits 0' ($t.Exit -eq 0) "exit=$($t.Exit)"
    Assert 'T07b 2025 archive exists' (Test-Path -LiteralPath (Join-Path $r '.harness\archive\DECISIONS-2025.md'))
    Assert 'T07c 2026 archive exists' (Test-Path -LiteralPath (Join-Path $r '.harness\archive\DECISIONS-2026.md'))
    $all = (Read-Text (Join-Path $r '.harness\archive\DECISIONS-2025.md')) + (Read-Text (Join-Path $r '.harness\archive\DECISIONS-2026.md')) + ((Get-EntryTexts (Read-Text (Join-Path $r '.harness\DECISIONS.md'))) -join '')
    $expected = (Get-EntryTexts $content) -join ''
    Assert 'T07d all entry text survives the multi-year split' ($all -eq $expected) "len=$($all.Length) vs $($expected.Length)"

    # --- T08: refusal when reconstruction fails (injected loss) -------------
    $r = New-Fixture 't08' (New-MixedContent)
    $decPath = Join-Path $r '.harness\DECISIONS.md'
    $before = Read-Text $decPath
    $t = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '2', '-Apply', '-TestInjectLoss')
    Assert 'T08 exits 1 on a failed reconstruction' ($t.Exit -eq 1) "exit=$($t.Exit) out=$($t.Out)"
    Assert 'T08b refusal announced' ($t.Out -match 'REFUSED') $t.Out
    Assert 'T08c refused run wrote nothing' ((Read-Text $decPath) -eq $before -and -not (Test-Path -LiteralPath (Join-Path $r '.harness\archive')))

    # --- T09: invalid -KeepRecent -> exit 2 ---------------------------------
    $r = New-Fixture 't09' (New-MixedContent)
    $t = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '0')
    Assert 'T09 -KeepRecent 0 exits 2' ($t.Exit -eq 2) "exit=$($t.Exit)"

    # --- T10: missing DECISIONS.md -> skip, exit 0 --------------------------
    $r = Join-Path $work 't10-empty'
    New-Item -ItemType Directory -Force -Path $r | Out-Null
    $t = Invoke-Tool $compactScript @('-Root', $r)
    Assert 'T10 missing target is skipped' ($t.Exit -eq 0 -and $t.Out -match 'SKIP') "exit=$($t.Exit) out=$($t.Out)"

    # --- T11: nothing to do when entries <= KeepRecent ----------------------
    $r = New-Fixture 't11' "## D-001 - a`nbody`n`n## D-002 - b`nbody`n"
    $before = Read-Text (Join-Path $r '.harness\DECISIONS.md')
    $t = Invoke-Tool $compactScript @('-Root', $r)
    Assert 'T11 small file is a no-op' ($t.Exit -eq 0 -and $t.Out -match 'no-op') "out=$($t.Out)"
    Assert 'T11b no-op left the file untouched' ((Read-Text (Join-Path $r '.harness\DECISIONS.md')) -eq $before)

    # --- T12: -Json output ---------------------------------------------------
    $r = New-Fixture 't12' (New-MixedContent)
    $t = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '2', '-Json')
    $j = $null
    try { $j = $t.Out | ConvertFrom-Json } catch { $j = $null }
    Assert 'T12 -Json parses' ($null -ne $j) $t.Out
    Assert 'T12b -Json lossless=true, applied=false on a dry-run' ($null -ne $j -and $j.lossless -eq $true -and $j.applied -eq $false)
    Assert 'T12c -Json counts kept + archived entries' ($null -ne $j -and $j.entries_kept -eq 2 -and $j.entries_archived -eq 3)

    # --- T13: appends to an existing archive --------------------------------
    $r = New-Fixture 't13' (New-MixedContent)
    $archivePath = Join-Path $r '.harness\archive\DECISIONS-2026.md'
    Write-FixtureFile $archivePath "## D-500 - pre-existing`nold text`n"
    $t = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '2', '-Apply')
    $archive = Read-Text $archivePath
    Assert 'T13 existing archive content kept as prefix' ($archive.StartsWith("## D-500 - pre-existing`nold text`n")) 'prefix lost'
    Assert 'T13b moved entries appended after the existing content' ($archive.Contains('## D-001 - 2026-12-14'))

    # --- T14: crash-recovery: archive already has the moved text ------------
    $r = New-Fixture 't14' (New-MixedContent)
    $decPath = Join-Path $r '.harness\DECISIONS.md'
    $all = Get-EntryTexts (Read-Text $decPath)
    $movedText = (($all[0..($all.Count - 3)]) -join '')
    $archivePath = Join-Path $r '.harness\archive\DECISIONS-2026.md'
    Write-FixtureFile $archivePath $movedText
    $t = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '2', '-Apply')
    Assert 'T14 exits 0 when the archive already has the text' ($t.Exit -eq 0) "exit=$($t.Exit) out=$($t.Out)"
    Assert 'T14b archive not appended twice' ((Read-Text $archivePath) -eq $movedText)

    # --- T15: the linter passes on the compacted result ---------------------
    $r = New-Fixture 't15' (New-MixedContent)
    $null = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '2', '-Apply')
    $t = Invoke-Tool $lintScript @('-Root', $r, '-SkipGlobalAgents')
    Assert 'T15 compacted tree passes the linter' ($t.Exit -eq 0) "exit=$($t.Exit) out=$($t.Out)"

    # --- T16: an entry without a date goes to the undated archive -----------
    $content = @(
        '# D', '## D-301 - no date here', 'undated body', '', '## D-302 - 2026-03-01 - dated', 'dated body', '', '## D-303 - 2026-04-01 - newest', 'newest body'
    ) -join "`n" | ForEach-Object { $_ + "`n" }
    $r = New-Fixture 't16' $content
    $t = Invoke-Tool $compactScript @('-Root', $r, '-KeepRecent', '1', '-Apply')
    Assert 'T16 exits 0' ($t.Exit -eq 0) "exit=$($t.Exit) out=$($t.Out)"
    Assert 'T16b undated entry archived to DECISIONS-undated.md' ((Test-Path -LiteralPath (Join-Path $r '.harness\archive\DECISIONS-undated.md')) -and ((Read-Text (Join-Path $r '.harness\archive\DECISIONS-undated.md')) -match 'D-301'))
    Assert 'T16c dated entry archived to its year file' ((Read-Text (Join-Path $r '.harness\archive\DECISIONS-2026.md')) -match 'D-302')
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
