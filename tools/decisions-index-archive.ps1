#Requires -Version 7.0
<#
.SYNOPSIS
    Index + verbatim archive compaction for .harness/DECISIONS.md (T511, #667).

.DESCRIPTION
    DRY-RUN BY DEFAULT; nothing is written without -Apply.

    Owner-binding decision marker convention (case-insensitive, matched anywhere
    in an entry): 'owner-approved', 'owner approval', 'owner directive',
    'owner decision', 'owner-binding' or 'binding: owner'. All owner-binding
    entries stay in full in the live file regardless of age; they are NEVER
    archived away.

    The live .harness/DECISIONS.md is rewritten as:
      1. a header carrying a pointer to .harness/archive/DECISIONS-<year>.md,
      2. a compact index of ALL entries (ID, title, live vs archive location),
      3. the most recent -KeepRecent entries (default 15) plus all owner-binding
         entries in full, in original order.

    Older entry text is appended VERBATIM (byte-exact, original order within
    each year) to .harness/archive/DECISIONS-<year>.md ("undated" when no date).
    The archive is append-only: existing archive bytes are never rewritten or
    deleted; an entry already present in its year archive is not appended twice.

    Losslessness is verified before any write: kept + archived entry text must
    reconstruct the original entry concatenation exactly (UTF-8 SHA-256). If
    verification fails, the tool refuses (exit 1) and writes nothing.

    docs/DECISIONS.md is a separate owner-facing pointer log. It is NOT merged
    with .harness/DECISIONS.md; duplicate D-ids across the two files are allowed
    (the context-budget linter warns on cross-file duplicates but does not fail).

.EXAMPLE
    pwsh tools/decisions-index-archive.ps1 -Root .

.EXAMPLE
    pwsh tools/decisions-index-archive.ps1 -Root . -Apply -KeepRecent 20

.NOTES
    Compatibility: PowerShell 7 (pwsh) only (T397/#489).
    Exit codes: 0 = ok / dry-run / no-op, 1 = refused or violated invariant,
    2 = usage/IO error.
#>
[CmdletBinding()]
param(
    [string]$Root = '.',
    [string]$DecisionsPath,
    [string]$ArchiveDir,
    [switch]$Apply,
    [int]$KeepRecent = 15,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$OwnerMarkerPattern = '(?i)\b(owner-approved|owner approval|owner directive|owner decision|owner-binding)\b|(?i)binding\s*:\s*owner\b'
$CompactedMarker = '<!-- decisions-index-archive: compacted'

function Get-Sha256 {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return (($sha.ComputeHash($Utf8NoBom.GetBytes([string]$Text)) | ForEach-Object { $_.ToString('X2') }) -join '') }
    finally { $sha.Dispose() }
}

function Test-EntryStart {
    param([string]$Line)
    return (($Line -match '^##\s') -or ($Line -match '^\[\d{4}-\d{2}-\d{2}\]'))
}

function Get-EntryMeta {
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
        if ($m.Success) { $id = $m.Value.ToUpperInvariant(); $title = $rest.Substring($m.Index + $m.Length) }
        else { $title = $rest }
    }
    $title = ($title -replace '\s+', ' ').Trim().Trim('-', ':', '.', ',', ';', ' ')
    if (-not $title) { $title = ($s -replace '\s+', ' ').Trim() }
    if ($title.Length -gt 90) { $title = $title.Substring(0, 87) + '...' }
    if (-not $id) { $id = $(if ($date) { "($date)" } else { '(no-id)' }) }
    return [pscustomobject]@{ Id = $id; Date = $date; Title = $title }
}

function Split-DecisionEntries {
    param([string]$Text)
    $lines = @([regex]::Split($Text, '(?<=\n)') | Where-Object { $_ -ne '' })
    $preamble = ''
    $raw = @()
    $cur = $null
    foreach ($line in $lines) {
        if (Test-EntryStart -Line $line) {
            if ($null -ne $cur) { $raw += ,$cur }
            $cur = @{ StartLine = $line.TrimEnd("`r", "`n"); Lines = @($line) }
        }
        elseif ($null -eq $cur) { $preamble += $line }
        else { $cur.Lines += $line }
    }
    if ($null -ne $cur) { $raw += ,$cur }
    $entries = @()
    for ($i = 0; $i -lt $raw.Count; $i++) {
        $e = $raw[$i]
        $meta = Get-EntryMeta -StartLine $e.StartLine
        $text = ($e.Lines -join '')
        $entries += [pscustomobject]@{
            Index          = $i
            Text           = $text
            Id             = $meta.Id
            Date           = $meta.Date
            Title          = $meta.Title
            OwnerBinding   = ([regex]::IsMatch($text, $OwnerMarkerPattern))
            Year           = $(if ($meta.Date) { $meta.Date.Substring(0, 4) } else { 'undated' })
            ArchiveRelPath = ".harness/archive/DECISIONS-$($(if ($meta.Date) { $meta.Date.Substring(0, 4) } else { 'undated' })).md"
        }
    }
    return [pscustomobject]@{ Preamble = $preamble; Entries = $entries }
}

if ($KeepRecent -lt 0) { Write-Error '-KeepRecent must be non-negative'; exit 2 }
if (-not (Test-Path -LiteralPath $Root)) { Write-Error "root path not found: $Root"; exit 2 }
$RootFull = (Get-Item -LiteralPath $Root).FullName
$HarnessDir = Join-Path $RootFull '.harness'
if (-not $DecisionsPath) { $DecisionsPath = Join-Path $HarnessDir 'DECISIONS.md' }
if (-not $ArchiveDir) { $ArchiveDir = Join-Path $HarnessDir 'archive' }
$ArchiveFull = [System.IO.Path]::GetFullPath($ArchiveDir)
if (-not (Test-Path -LiteralPath $DecisionsPath -PathType Leaf)) { Write-Error "decisions file not found: $DecisionsPath"; exit 2 }
$DecFull = [System.IO.Path]::GetFullPath($DecisionsPath)

$original = [System.IO.File]::ReadAllText($DecFull, [System.Text.Encoding]::UTF8)
$parsed = Split-DecisionEntries -Text $original
$entries = @($parsed.Entries)
if (-not $entries.Count) {
    $res = [pscustomobject]@{ Status = 'no-op'; Entries = 0; Kept = 0; Archived = 0; OwnerBinding = 0; Archives = @(); Applied = $false }
    if ($Json) { $res | ConvertTo-Json -Depth 4 } else { Write-Output 'No decision entries to index/archive.' }
    exit 0
}

# Idempotence: an already compacted live file has index + pointer; do not rewrite.
if ($original.Contains($CompactedMarker)) {
    $res = [pscustomobject]@{ Status = 'no-op'; Entries = $entries.Count; Kept = 0; Archived = 0; OwnerBinding = 0; Archives = @(); Applied = $false }
    if ($Json) { $res | ConvertTo-Json -Depth 4 } else { Write-Output "Already indexed/archived ($($entries.Count) entries); no-op." }
    exit 0
}

$recentStart = [Math]::Max(0, $entries.Count - $KeepRecent)
$keep = @{}
for ($i = $recentStart; $i -lt $entries.Count; $i++) { $keep[$i] = $true }
for ($i = 0; $i -lt $entries.Count; $i++) { if ($entries[$i].OwnerBinding) { $keep[$i] = $true } }
$older = @()
$kept = @()
for ($i = 0; $i -lt $entries.Count; $i++) {
    if ($keep.ContainsKey($i)) { $kept += $entries[$i] } else { $older += $entries[$i] }
}

# Losslessness guard BEFORE any write.
$origHash = Get-Sha256 (($entries | ForEach-Object { $_.Text }) -join '')
$reconHash = Get-Sha256 ((@($kept) + @($older) | Sort-Object Index | ForEach-Object { $_.Text }) -join '')
if (($kept.Count + $older.Count) -ne $entries.Count -or $origHash -ne $reconHash) {
    Write-Error 'refusing to apply: lossless reconstruction check failed'
    exit 1
}

$archiveYears = @($older | ForEach-Object { $_.Year } | Sort-Object -Unique)
$pointerTargets = @($older | ForEach-Object { $_.ArchiveRelPath } | Sort-Object -Unique)
if (-not $pointerTargets.Count) { $pointerTargets = @('.harness/archive/DECISIONS-<year>.md (none yet)') }

$sb = [System.Text.StringBuilder]::new()
[void]$sb.AppendLine('# Decisions (indexed live log)')
[void]$sb.AppendLine("$CompactedMarker; append-only archive -->")
[void]$sb.AppendLine("> Older full decision texts archived VERBATIM to: $($pointerTargets -join ', '). Append-only: archives are never rewritten.")
[void]$sb.AppendLine("> Owner-binding marker convention: $OwnerMarkerPattern (owner-binding entries always kept in full).")
[void]$sb.AppendLine("> docs/DECISIONS.md is a separate owner-facing pointer log and is NOT merged with .harness/DECISIONS.md.")
[void]$sb.AppendLine('')
[void]$sb.AppendLine('## Index')
[void]$sb.AppendLine('')
[void]$sb.AppendLine('| ID | Title | Location |')
[void]$sb.AppendLine('|-----|-------|----------|')
$keepIndex = @{}
foreach ($e in $kept) { $keepIndex[$e.Index] = $true }
foreach ($e in $entries) {
    $loc = $(if ($keepIndex.ContainsKey($e.Index)) { 'live' } else { $e.ArchiveRelPath })
    $safeTitle = ($e.Title -replace '\|', '\|')
    [void]$sb.AppendLine("| $($e.Id) | $safeTitle | $loc |")
}
[void]$sb.AppendLine('')
[void]$sb.AppendLine('## Recent and owner-binding entries (full text)')
[void]$sb.AppendLine('')
foreach ($e in $kept) { [void]$sb.Append($e.Text) }
$rendered = $sb.ToString()

# Verify kept entries survived verbatim in rendered live text.
foreach ($e in $kept) {
    if (-not $rendered.Contains($e.Text)) {
        Write-Error "refusing to apply: kept entry $($e.Id) not reproduced verbatim"
        exit 1
    }
}

$applied = $false
if ($Apply -and $older.Count) {
    if (-not (Test-Path -LiteralPath $ArchiveFull)) { New-Item -ItemType Directory -Force -Path $ArchiveFull | Out-Null }
    $planned = [ordered]@{}
    foreach ($e in $older) {
        $yPath = Join-Path $ArchiveFull ("DECISIONS-$($e.Year).md")
        $existing = if (Test-Path -LiteralPath $yPath -PathType Leaf) { [System.IO.File]::ReadAllText($yPath, [System.Text.Encoding]::UTF8) } else { '' }
        if ($existing.Contains($e.Text)) { continue }  # append-only idempotence
        if (-not $planned.Contains($yPath)) { $planned[$yPath] = [System.Text.StringBuilder]::new() }
        [void]$planned[$yPath].Append($e.Text)
    }
    # Verify archive append reconstruction before writing anything.
    foreach ($yPath in $planned.Keys) {
        $existing = if (Test-Path -LiteralPath $yPath -PathType Leaf) { [System.IO.File]::ReadAllText($yPath, [System.Text.Encoding]::UTF8) } else { '' }
        $after = $existing + $planned[$yPath].ToString()
        foreach ($e in @($older | Where-Object { $_.Year -eq [System.IO.Path]::GetFileNameWithoutExtension($yPath).Replace('DECISIONS-', '') })) {
            if (-not $after.Contains($e.Text)) { Write-Error "refusing to apply: archive $yPath missing verbatim entry $($e.Id)"; exit 1 }
        }
    }
    foreach ($yPath in $planned.Keys) {
        [System.IO.File]::AppendAllText($yPath, $planned[$yPath].ToString(), $Utf8NoBom)
    }
    [System.IO.File]::WriteAllText($DecFull, $rendered, $Utf8NoBom)
    $journalPath = Join-Path $HarnessDir 'journal.jsonl'
    if (Test-Path -LiteralPath $journalPath -PathType Leaf) {
        $entry = [ordered]@{
            at     = (Get-Date).ToUniversalTime().ToString('o')
            cmd    = 'archive'
            task   = ''
            detail = ("file=DECISIONS entries=$($older.Count) bytes=$($Utf8NoBom.GetByteCount(($older | ForEach-Object { $_.Text }) -join '')) archive='.harness/archive/DECISIONS-<year>.md'")
        }
        Add-Content -Path $journalPath -Value ($entry | ConvertTo-Json -Compress -Depth 5) -Encoding utf8
    }
    $applied = $true
}
elseif ($Apply -and -not $older.Count) {
    # Nothing to archive: still render the index without touching archives.
    [System.IO.File]::WriteAllText($DecFull, $rendered, $Utf8NoBom)
    $applied = $true
}

$res = [pscustomobject]@{
    Status       = $(if ($applied) { 'applied' } else { 'dry-run' })
    Entries      = $entries.Count
    Kept         = $kept.Count
    Archived     = $older.Count
    OwnerBinding = @($entries | Where-Object { $_.OwnerBinding }).Count
    Archives     = @($pointerTargets)
    Applied      = $applied
}
if ($Json) { $res | ConvertTo-Json -Depth 4 }
else {
    Write-Output "Decisions index/archive [$($res.Status)]: $($res.Entries) entries, $($res.Kept) kept ($($res.OwnerBinding) owner-binding), $($res.Archived) archived verbatim."
    foreach ($t in $pointerTargets) { Write-Output "  pointer: $t" }
    if (-not $Apply) { Write-Output '  (dry-run; pass -Apply to write)' }
}
exit 0
