#Requires -Version 5.1
<#
.SYNOPSIS
    Lossless context compaction for .harness/DECISIONS.md (T312, issue #355).

.DESCRIPTION
    DRY-RUN BY DEFAULT: nothing is written without -Apply.

    The decision log is split into top-level entries. An entry starts at a
    top-level heading ('## ...') or at a dated one-liner ('[YYYY-MM-DD] ...');
    everything before the first entry is the header/preamble. The file mixes
    formats on purpose (## D-..., ## D0xx - title, ## date - title, trailing
    one-liners), so parsing is by line shape, never by a single template.

    Compaction keeps in the live file:
      * a header stating the archive path(s),
      * a compact index of ALL entries (id + one-line title + where it lives),
      * the most recent -KeepRecent entries (default 15) in full.

    Older entry text is moved VERBATIM, in original order, to
    .harness/archive/DECISIONS-<year>.md (appended when the file exists; the
    year comes from the entry date, or "undated" when it has none).

    Losslessness is verified before anything is written: the moved + kept text
    must reconstruct the original entries byte-for-byte (size accounting and
    SHA-256), and the rendered live/archive text is re-parsed and compared
    entry by entry. If any check fails the tool REFUSES to apply (exit 1) and
    leaves every file untouched.

    The archive is the canonical older text: entries are moved, never deleted.
    Re-running on an already compacted file is a no-op.

    docs/DECISIONS.md is intentionally NOT compacted by this tool: it is the
    owner-facing pointer log (the canonical log lives under .harness/), and the
    owner decision on whether it should become a pointer is outstanding. The
    linter still checks it for duplicate entry ids.

    Exit codes: 0 = ok / no-op / dry-run, 1 = refused or violated invariant,
    2 = usage/IO error.

.EXAMPLE
    pwsh tools/context-budget-compact.ps1 -Root .

.EXAMPLE
    pwsh tools/context-budget-compact.ps1 -Root . -Apply -KeepRecent 20

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [string]$Root = '.',
    [switch]$Apply,
    [int]$KeepRecent = 15,
    [switch]$Json,
    # TEST ONLY: injects a simulated loss into the rendered live text so the
    # refusal guard can be exercised. Never writes (the guard trips first).
    [switch]$TestInjectLoss
)

$ErrorActionPreference = 'Stop'

# --- helpers ---------------------------------------------------------------------

function Split-LinesKeepEndings {
    # Split on newlines keeping each line's terminator; joining with '' is exact.
    param([string]$Text)
    return @([regex]::Split($Text, '(?<=\n)') | Where-Object { $_ -ne '' })
}

function Test-EntryStartLine {
    param([string]$Line)
    if ($Line -match '^##\s') { return $true }
    if ($Line -match '^\[\d{4}-\d{2}-\d{2}\]') { return $true }
    return $false
}

function Get-EntryMeta {
    # id / date / one-line title derived from the entry's start line only, so
    # the index is a pure function of the entry text (idempotence).
    param([string]$StartLine)
    $s = $StartLine.TrimEnd("`r", "`n")
    $id = ''
    $date = ''
    $title = $s
    if ($s -match '^##+\s+(.*)$') {
        $body = $Matches[1]
        $m = [regex]::Match($body, '(?i)\bD-?\d+')
        if ($m.Success) { $id = $m.Value.ToUpperInvariant(); $body = $body -replace [regex]::Escape($m.Value), '' }
        $d = [regex]::Match($body, '\d{4}-\d{2}-\d{2}')
        if ($d.Success) { $date = $d.Value; $body = $body -replace [regex]::Escape($d.Value), '' }
        $title = $body
    }
    elseif ($s -match '^\[(\d{4}-\d{2}-\d{2})\]\s*(.*)$') {
        $date = $Matches[1]
        $rest = $Matches[2]
        $m = [regex]::Match($rest, '(?i)\bD-?\d+')
        if ($m.Success) {
            $id = $m.Value.ToUpperInvariant()
            $title = $rest.Substring($m.Index + $m.Length)
        }
        else { $title = $rest }
    }
    $title = ($title -replace '\s+', ' ').Trim()
    $title = $title.Trim('-', ':', '.', ',', ';', ' ')
    if (-not $title) { $title = ($s -replace '\s+', ' ').Trim() }
    if ($title.Length -gt 90) { $title = $title.Substring(0, 87) + '...' }
    if (-not $id) {
        if ($date) { $id = "($date)" } else { $id = '(no-id)' }
    }
    return [pscustomobject]@{ Id = $id; Date = $date; Title = $title }
}

function Split-DecisionEntries {
    # -> @{ Preamble = text before the first entry; Entries = @( @{ Index; Text;
    #      StartLine; Id; Date; Title } ) }
    param([string]$Text)
    $lines = Split-LinesKeepEndings -Text $Text
    $preamble = ''
    $raw = @()
    $cur = $null
    foreach ($line in $lines) {
        if (Test-EntryStartLine -Line $line) {
            if ($null -ne $cur) { $raw += $cur }
            $cur = @{ StartLine = $line.TrimEnd("`r", "`n"); Lines = @($line) }
        }
        elseif ($null -eq $cur) { $preamble += $line }
        else { $cur.Lines += $line }
    }
    if ($null -ne $cur) { $raw += $cur }
    $entries = @()
    for ($i = 0; $i -lt $raw.Count; $i++) {
        $e = $raw[$i]
        $meta = Get-EntryMeta -StartLine $e.StartLine
        $entries += [pscustomobject]@{
            Index = $i
            Text  = ($e.Lines -join '')
            Id    = $meta.Id
            Date  = $meta.Date
            Title = $meta.Title
        }
    }
    return [pscustomobject]@{ Preamble = $preamble; Entries = $entries }
}

function Get-TextSha256 {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
        return ([System.BitConverter]::ToString($hash) -replace '-', '')
    }
    finally { $sha.Dispose() }
}

function Get-TextByteCount {
    param([string]$Text)
    return [System.Text.Encoding]::UTF8.GetByteCount($Text)
}

function Get-RelativePath {
    param([string]$Path, [string]$RootFull)
    $full = [System.IO.Path]::GetFullPath($Path)
    $rootNorm = $RootFull.TrimEnd('\', '/')
    $rel = $full
    if ($full.StartsWith($rootNorm, [System.StringComparison]::OrdinalIgnoreCase)) { $rel = $full.Substring($rootNorm.Length) }
    return (($rel -replace '^[\\/]+', '') -replace '\\', '/')
}

function Test-FileHasUtf8Bom {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        if ($fs.Length -lt 3) { return $false }
        $b = New-Object byte[] 3
        $null = $fs.Read($b, 0, 3)
        return ($b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
    }
    finally { $fs.Dispose() }
}

function Write-TextFileAtomic {
    param([string]$Path, [string]$Text, [bool]$WithBom = $false)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $enc = New-Object System.Text.UTF8Encoding($WithBom)
    $tmp = "$Path.tmp-$PID"
    [System.IO.File]::WriteAllText($tmp, $Text, $enc)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

# --- resolve root / target -------------------------------------------------------

if ($KeepRecent -lt 1) {
    Write-Host "context-budget-compact: ERROR: -KeepRecent must be >= 1 (got $KeepRecent)"
    exit 2
}
$rootFull = $null
try { $rootFull = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).ProviderPath }
catch { Write-Host "context-budget-compact: ERROR: root not found: $Root"; exit 2 }
if (-not (Test-Path -LiteralPath $rootFull -PathType Container)) {
    Write-Host "context-budget-compact: ERROR: root is not a directory: $rootFull"
    exit 2
}
$harnessDir = Join-Path $rootFull '.harness'
$decPath = Join-Path $harnessDir 'DECISIONS.md'
$archiveDir = Join-Path $harnessDir 'archive'

if (-not (Test-Path -LiteralPath $decPath -PathType Leaf)) {
    if ($Json) {
        Write-Output ([ordered]@{ target = '.harness/DECISIONS.md'; skipped = $true; reason = 'not found'; changed = $false; applied = $false; lossless = $true } | ConvertTo-Json -Depth 6)
    }
    else { Write-Host 'context-budget-compact: SKIP .harness/DECISIONS.md (not found)' }
    exit 0
}

$raw = $null
try { $raw = [System.IO.File]::ReadAllText($decPath) }
catch { Write-Host "context-budget-compact: ERROR: cannot read '$decPath': $($_.Exception.Message)"; exit 2 }

$nl = "`n"
if ($raw -match "`r`n") { $nl = "`r`n" }

$parsed = Split-DecisionEntries -Text $raw
$entries = @($parsed.Entries)
$total = $entries.Count

if ($total -le $KeepRecent) {
    if ($Json) {
        Write-Output ([ordered]@{ target = '.harness/DECISIONS.md'; entries_total = $total; keep_recent = $KeepRecent; changed = $false; applied = $false; lossless = $true; noop = $true } | ConvertTo-Json -Depth 6)
    }
    else { Write-Host "context-budget-compact: no-op ($total entries <= keep $KeepRecent)" }
    exit 0
}

$moveCount = $total - $KeepRecent
$moved = @($entries[0..($moveCount - 1)])
$kept = @($entries[$moveCount..($total - 1)])

$origText = (($entries | ForEach-Object { $_.Text }) -join '')
$movedText = (($moved | ForEach-Object { $_.Text }) -join '')
$keptText = (($kept | ForEach-Object { $_.Text }) -join '')

# --- archive grouping (one file per entry year) ----------------------------------

$byFile = [ordered]@{}
foreach ($e in $moved) {
    $year = 'undated'
    if ($e.Date) { $year = $e.Date.Substring(0, 4) }
    $ap = Join-Path $archiveDir "DECISIONS-$year.md"
    if (-not $byFile.Contains($ap)) { $byFile[$ap] = New-Object System.Collections.Generic.List[object] }
    $byFile[$ap].Add($e)
}

$oldArchive = @{}
foreach ($ap in $byFile.Keys) {
    if (Test-Path -LiteralPath $ap -PathType Leaf) { $oldArchive[$ap] = [System.IO.File]::ReadAllText($ap) }
    else { $oldArchive[$ap] = '' }
}

# --- render intended archive contents + verify -----------------------------------

$lossless = $true
$lossDetail = New-Object System.Collections.Generic.List[string]
$newArchive = @{}
foreach ($ap in $byFile.Keys) {
    $old = $oldArchive[$ap]
    $mt = (($byFile[$ap] | ForEach-Object { $_.Text }) -join '')
    $mc = $byFile[$ap].Count
    if ($old.Length -gt 0 -and $old.EndsWith($mt, [System.StringComparison]::Ordinal)) {
        # A previous run appended but did not finish: the archive already ends
        # with exactly this text. Do not append twice; verify the tail instead.
        $newArchive[$ap] = $old
        $parsedOld = @((Split-DecisionEntries -Text $old).Entries | Select-Object -Last $mc)
        if ($parsedOld.Count -ne $mc) { $lossless = $false; $lossDetail.Add("archive recovery: $ap has fewer entries than expected") }
        else {
            for ($i = 0; $i -lt $mc; $i++) {
                if ($parsedOld[$i].Text -cne $byFile[$ap][$i].Text) { $lossless = $false; $lossDetail.Add("archive recovery mismatch at $ap entry $i") }
            }
        }
    }
    else {
        $sep = ''
        if ($old.Length -gt 0 -and -not $old.EndsWith("`n")) { $sep = $nl }
        $eff = $old + $sep
        $new = $eff + $mt
        $newArchive[$ap] = $new
        $k = @((Split-DecisionEntries -Text $eff).Entries).Count
        $parsedNew = @((Split-DecisionEntries -Text $new).Entries)
        if ($parsedNew.Count -ne ($k + $mc)) {
            $lossless = $false
            $lossDetail.Add("archive parse-back count mismatch in $ap ($($parsedNew.Count) != $($k + $mc))")
        }
        else {
            for ($i = 0; $i -lt $mc; $i++) {
                if ($parsedNew[$k + $i].Text -cne $byFile[$ap][$i].Text) { $lossless = $false; $lossDetail.Add("archive parse-back mismatch in $ap at moved entry $i") }
            }
        }
    }
}

# --- index over ALL entries (existing archive files + this run) ------------------

$allArchiveContent = @{}
if (Test-Path -LiteralPath $archiveDir -PathType Container) {
    foreach ($f in @(Get-ChildItem -LiteralPath $archiveDir -File -Filter 'DECISIONS-*.md' -ErrorAction Stop | Sort-Object FullName)) {
        $allArchiveContent[$f.FullName] = [System.IO.File]::ReadAllText($f.FullName)
    }
}
foreach ($ap in $newArchive.Keys) { $allArchiveContent[$ap] = $newArchive[$ap] }

$indexEntries = @()
foreach ($ap in @($allArchiveContent.Keys | Sort-Object)) {
    $loc = Get-RelativePath -Path $ap -RootFull $rootFull
    foreach ($e in @((Split-DecisionEntries -Text $allArchiveContent[$ap]).Entries)) {
        $indexEntries += [pscustomobject]@{ Id = $e.Id; Date = $e.Date; Title = $e.Title; Location = $loc; Text = $e.Text }
    }
}
foreach ($e in $kept) {
    $indexEntries += [pscustomobject]@{ Id = $e.Id; Date = $e.Date; Title = $e.Title; Location = 'live'; Text = $e.Text }
}
$sortedIndex = @($indexEntries | Sort-Object -Property @{ Expression = { '{0}|{1}|{2}|{3}' -f $_.Date, $_.Id, $_.Title, (Get-TextSha256 $_.Text) } })

# --- render the intended live file ----------------------------------------------

$headerLines = @()
$headerLines += '<!-- context-budget-compact: generated header and index; entry text is verbatim -->'
$headerLines += '# Decision Log (compacted)'
$headerLines += ''
$headerLines += 'Append-only: older entries were moved VERBATIM (never deleted) to the archive:'
foreach ($ap in @($byFile.Keys | ForEach-Object { Get-RelativePath -Path $_ -RootFull $rootFull })) { $headerLines += "  $ap" }
$headerLines += ''
$headerLines += 'Decision index (all entries; location = live or archive file):'
foreach ($ie in $sortedIndex) { $headerLines += ('  - {0}  {1}  [{2}]' -f $ie.Id, $ie.Title, $ie.Location) }
$headerLines += ''
$headerLines += 'Recent entries are kept in full below.'
$headerLines += ''
$liveNew = (($headerLines -join $nl) + $nl) + $keptText

# TEST ONLY seam: corrupt the rendered text so the guard below must trip.
if ($TestInjectLoss -and $liveNew.Length -gt 0) { $liveNew = $liveNew.Substring(0, $liveNew.Length - 1) }

# --- verification: reconstruction, hash/size accounting, parse-back --------------

$recon = $movedText + $keptText
if ($recon -cne $origText) { $lossless = $false; $lossDetail.Add('moved + kept text differs from the original entries') }
$sizeOrig = Get-TextByteCount -Text $origText
$sizeRecon = Get-TextByteCount -Text $recon
if ($sizeOrig -ne $sizeRecon) { $lossless = $false; $lossDetail.Add("size accounting mismatch ($sizeRecon != $sizeOrig bytes)") }
$hashOrig = Get-TextSha256 -Text $origText
$hashRecon = Get-TextSha256 -Text $recon
if ($hashOrig -ne $hashRecon) { $lossless = $false; $lossDetail.Add("sha256 mismatch ($hashRecon != $hashOrig)") }

$liveParsed = @((Split-DecisionEntries -Text $liveNew).Entries)
if ($liveParsed.Count -ne $kept.Count) {
    $lossless = $false
    $lossDetail.Add("live parse-back count mismatch ($($liveParsed.Count) != $($kept.Count))")
}
else {
    for ($i = 0; $i -lt $kept.Count; $i++) {
        if ($liveParsed[$i].Text -cne $kept[$i].Text) { $lossless = $false; $lossDetail.Add("live parse-back mismatch at kept entry $i"); break }
    }
}

# --- report / apply --------------------------------------------------------------

$archiveChanged = @($byFile.Keys | Where-Object { $newArchive[$_] -cne $oldArchive[$_] })
$liveChanged = ($liveNew -cne $raw)
$changed = ($archiveChanged.Count -gt 0) -or $liveChanged
$applied = $false

if (-not $lossless) {
    Write-Host 'context-budget-compact: REFUSED - lossless reconstruction check failed; nothing was written.' -ForegroundColor Red
    foreach ($d in $lossDetail) { Write-Host "  - $d" }
    Write-Host ("  original: {0} bytes sha256 {1}" -f $sizeOrig, $hashOrig)
    Write-Host ("  rebuilt:  {0} bytes sha256 {1}" -f $sizeRecon, $hashRecon)
    exit 1
}

if (-not $changed) {
    if ($Json) {
        Write-Output ([ordered]@{ target = '.harness/DECISIONS.md'; entries_total = $total; keep_recent = $KeepRecent; entries_kept = $kept.Count; entries_archived = 0; archive_files = @(); lossless = $true; changed = $false; applied = $false; noop = $true } | ConvertTo-Json -Depth 6)
    }
    else { Write-Host 'context-budget-compact: no-op (already compacted)' }
    exit 0
}

$archiveRel = @($byFile.Keys | ForEach-Object { Get-RelativePath -Path $_ -RootFull $rootFull })

if (-not $Apply) {
    if (-not $Json) {
        Write-Host 'context-budget-compact: DRY-RUN (pass -Apply to write)'
        Write-Host ("  entries: {0} total; keep {1}; move {2}" -f $total, $kept.Count, $moved.Count)
        foreach ($ap in $byFile.Keys) {
            $rel = Get-RelativePath -Path $ap -RootFull $rootFull
            $delta = $newArchive[$ap].Length - $oldArchive[$ap].Length
            Write-Host ("  archive: {0} (+{1} entries, +{2} bytes)" -f $rel, $byFile[$ap].Count, $delta)
        }
        Write-Host ("  live:    .harness/DECISIONS.md {0} -> {1} bytes" -f (Get-TextByteCount -Text $raw), (Get-TextByteCount -Text $liveNew))
        Write-Host ("  lossless check: PASS (sha256 {0}, {1} bytes)" -f $hashOrig, $sizeOrig)
    }
    if ($Json) {
        Write-Output ([ordered]@{ target = '.harness/DECISIONS.md'; entries_total = $total; keep_recent = $KeepRecent; entries_kept = $kept.Count; entries_archived = $moved.Count; archive_files = $archiveRel; lossless = $true; changed = $true; applied = $false; noop = $false } | ConvertTo-Json -Depth 6)
    }
    exit 0
}

# -Apply: archives first (append-only canonical text), live file last.
try {
    foreach ($ap in $archiveChanged) {
        $withBom = Test-FileHasUtf8Bom -Path $ap
        Write-TextFileAtomic -Path $ap -Text $newArchive[$ap] -WithBom $withBom
    }
    Write-TextFileAtomic -Path $decPath -Text $liveNew -WithBom (Test-FileHasUtf8Bom -Path $decPath)
}
catch {
    Write-Host "context-budget-compact: ERROR while writing: $($_.Exception.Message)" -ForegroundColor Red
    exit 2
}
$applied = $true

if ($Json) {
    Write-Output ([ordered]@{ target = '.harness/DECISIONS.md'; entries_total = $total; keep_recent = $KeepRecent; entries_kept = $kept.Count; entries_archived = $moved.Count; archive_files = $archiveRel; lossless = $true; changed = $true; applied = $true; noop = $false } | ConvertTo-Json -Depth 6)
}
else {
    Write-Host 'context-budget-compact: APPLIED'
    Write-Host ("  entries: {0} total; kept {1}; archived {2}" -f $total, $kept.Count, $moved.Count)
    foreach ($ap in $byFile.Keys) { Write-Host ("  archive: {0} (+{1} entries)" -f (Get-RelativePath -Path $ap -RootFull $rootFull), $byFile[$ap].Count) }
    Write-Host ("  live:    .harness/DECISIONS.md now {0} bytes" -f (Get-TextByteCount -Text $liveNew))
    Write-Host ("  lossless check: PASS (sha256 {0}, {1} bytes)" -f $hashOrig, $sizeOrig)
}
exit 0
