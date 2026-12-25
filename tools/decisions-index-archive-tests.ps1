#Requires -Version 7.0
# Hermetic fixture tests for tools/decisions-index-archive.ps1 (T511, issue #667).
. (Join-Path $PSScriptRoot 't511-test-helpers.ps1')

$tool = Join-Path $PSScriptRoot 'decisions-index-archive.ps1'
$tmp = New-T511TempDir 't511-decisions'
$hDir = Join-Path $tmp '.harness'
New-Item -ItemType Directory -Force -Path $hDir | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)

$sb = [System.Text.StringBuilder]::new()
[void]$sb.AppendLine('# Decisions')
[void]$sb.AppendLine('')
for ($i = 1; $i -le 20; $i++) {
    $year = if ($i -le 4) { '2025' } else { '2026' }
    $month = '{0:D2}' -f (($i % 12) + 1)
    $owner = if ($i -in @(2, 7)) { ' owner-approved by Blueblade11.' } elseif ($i -eq 10) { ' owner directive: preserve verbatim.' } else { '' }
    [void]$sb.AppendLine("## D-$('{0:D3}' -f $i) - $year-$month-15 - Decision $i title")
    [void]$sb.AppendLine("UniqueDecisionBody$('{0:D3}' -f $i) for auditability.$owner")
    [void]$sb.AppendLine('')
}
[void]$sb.AppendLine('## D-021 - Undated decision')
[void]$sb.AppendLine('UniqueDecisionBody021 undated body.')
[void]$sb.AppendLine('')
$originalLive = $sb.ToString()
$livePath = Join-Path $hDir 'DECISIONS.md'
[System.IO.File]::WriteAllText($livePath, $originalLive, $utf8)

# Duplicate D-ids across logs must NOT be merged.
$docsDecPath = Join-Path $tmp 'docs/DECISIONS.md'
New-Item -ItemType Directory -Force -Path (Split-Path $docsDecPath) | Out-Null
$docsOriginal = "# Owner-facing decision pointers`n`n## D-001 - 2025-02-15 - Duplicate id in separate log`nOwnerLogOnlyBody.`n"
[System.IO.File]::WriteAllText($docsDecPath, $docsOriginal, $utf8)
# Minimal journal to verify append-only archive event.
[System.IO.File]::WriteAllText((Join-Path $hDir 'journal.jsonl'), '', $utf8)

# 1. Dry-run writes nothing.
$r1 = Invoke-T511Script $tool @('-Root', $tmp, '-KeepRecent', '3', '-Json')
Assert-T511 'D1 dry-run exits 0' ($r1.Exit -eq 0) $r1.Out
$j1 = $r1.Out | ConvertFrom-Json
Assert-T511 'D2 dry-run reports all entries and archive plan' ($j1.Status -eq 'dry-run' -and $j1.Entries -eq 21 -and $j1.Kept -eq 6 -and $j1.Archived -eq 15 -and $j1.OwnerBinding -eq 3) $r1.Out
Assert-T511 'D3 dry-run did not write archive or rewrite live file' ((-not (Test-Path (Join-Path $hDir 'archive'))) -and ([System.IO.File]::ReadAllText($livePath, [System.Text.Encoding]::UTF8) -eq $originalLive))
Assert-T511 'D4 docs/DECISIONS.md untouched' ([System.IO.File]::ReadAllText($docsDecPath, [System.Text.Encoding]::UTF8) -eq $docsOriginal)

# 2. Apply.
$r2 = Invoke-T511Script $tool @('-Root', $tmp, '-KeepRecent', '3', '-Apply', '-Json')
Assert-T511 'D5 apply exits 0' ($r2.Exit -eq 0) $r2.Out
$j2 = $r2.Out | ConvertFrom-Json
Assert-T511 'D6 applied status with 6 kept (3 recent + 3 owner) and 15 archived' ($j2.Status -eq 'applied' -and $j2.Kept -eq 6 -and $j2.Archived -eq 15) $r2.Out
$live2 = [System.IO.File]::ReadAllText($livePath, [System.Text.Encoding]::UTF8)
Assert-T511 'D7 live file has top archive pointer' ($live2.Contains('> Older full decision texts archived VERBATIM to:') -and $live2.Contains('.harness/archive/DECISIONS-2025.md') -and $live2.Contains('.harness/archive/DECISIONS-2026.md'))
Assert-T511 'D8 live file has index for ALL 21 entries' (([regex]::Matches($live2, '(?m)^\| D-\d+ \|')).Count -eq 21)
Assert-T511 'D9 owner-binding older entries kept in full in live file' ($live2.Contains('UniqueDecisionBody002') -and $live2.Contains('UniqueDecisionBody007') -and $live2.Contains('UniqueDecisionBody010'))
$arch2025 = Join-Path $hDir 'archive/DECISIONS-2025.md'
$arch2026 = Join-Path $hDir 'archive/DECISIONS-2026.md'
$archUndated = Join-Path $hDir 'archive/DECISIONS-undated.md'
Assert-T511 'D10 year-based archive files created' ((Test-Path $arch2025) -and (Test-Path $arch2026))
$archText = [System.IO.File]::ReadAllText($arch2025, [System.Text.Encoding]::UTF8) + [System.IO.File]::ReadAllText($arch2026, [System.Text.Encoding]::UTF8)
if (Test-Path $archUndated) { $archText += [System.IO.File]::ReadAllText($archUndated, [System.Text.Encoding]::UTF8) }
$arch2026Text = [System.IO.File]::ReadAllText($arch2026, [System.Text.Encoding]::UTF8)
Assert-T511 'D11 archived entries preserved verbatim in original order' ($archText.Contains('UniqueDecisionBody001') -and $arch2026Text.Contains('UniqueDecisionBody018') -and $arch2026Text.IndexOf('UniqueDecisionBody003') -lt $arch2026Text.IndexOf('UniqueDecisionBody018'))
Assert-T511 'D12 owner-binding entries never archived away' (-not $archText.Contains('UniqueDecisionBody002') -and -not $archText.Contains('UniqueDecisionBody007') -and -not $archText.Contains('UniqueDecisionBody010'))
$combined = $live2 + $archText
$allBodies = 1..21 | ForEach-Object { "UniqueDecisionBody$('{0:D3}' -f $_)" }
$missingBodies = @($allBodies | Where-Object { -not $combined.Contains($_) })
Assert-T511 'D13 lossless: every entry body survives exactly once across live + archive' ($missingBodies.Count -eq 0) "missing=$($missingBodies -join ',')"
Assert-T511 'D14 archive event journalled' ((Get-Content (Join-Path $hDir 'journal.jsonl') -Raw) -match '"cmd":"archive".*"detail":"file=DECISIONS')
Assert-T511 'D15 docs/DECISIONS.md still untouched (two logs not merged)' ([System.IO.File]::ReadAllText($docsDecPath, [System.Text.Encoding]::UTF8) -eq $docsOriginal)

# 3. Idempotence + append-only (existing archive bytes never rewritten).
$arch2025Before = [System.IO.File]::ReadAllText($arch2025, [System.Text.Encoding]::UTF8)
$liveBefore = [System.IO.File]::ReadAllText($livePath, [System.Text.Encoding]::UTF8)
$r3 = Invoke-T511Script $tool @('-Root', $tmp, '-KeepRecent', '3', '-Apply', '-Json')
$j3 = $r3.Out | ConvertFrom-Json
Assert-T511 'D16 repeat apply is a no-op' ($j3.Status -eq 'no-op' -and $r3.Exit -eq 0) $r3.Out
Assert-T511 'D17 archive bytes unchanged after repeat (append-only)' ([System.IO.File]::ReadAllText($arch2025, [System.Text.Encoding]::UTF8) -eq $arch2025Before -and [System.IO.File]::ReadAllText($livePath, [System.Text.Encoding]::UTF8) -eq $liveBefore)

Finish-T511Suite
