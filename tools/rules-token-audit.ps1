#Requires -Version 5.1
<#
.SYNOPSIS
    Daily zero-token measurement of always-loaded instruction context (T523 / #682).

.DESCRIPTION
    Deterministic, read-only audit of the files that occupy the always-loaded
    (and on-trigger skill) context budget:
      - live resident AGENTS.md ($env:USERPROFILE\.config\opencode\AGENTS.md)
      - repo canonical config/AGENTS.md
      - live + repo harness-rules SKILL.md index
      - repo (and live, when present) skills/harness-rules/events/*.md chunks
      - other always-referenced docs: orchestration/harness/README.md,
        .harness/DECISIONS.md, .harness/PROJECT.md, .harness/PROJECT_STATE.md

    Token estimates use the decoded UTF-8 character count / 4 (same method as
    the T522 / #680 baseline and the prior daily audit reports). The script
    writes a dated report under <Project>/.harness/evidence/token-audit/<date>.md
    with the trend versus the latest earlier dated report, flags for >10% growth
    or threshold breach (each naming the section that grew), and offload
    candidates.

    It makes NO model calls, NO network calls and NO live-config writes: live
    files are read-only inputs, and the dated report is the only file written
    (-DryRun writes nothing and creates no directories).

.PARAMETER Project
    Project / repository root. Default: the parent directory of the tools/
    directory containing this script (the repo checkout).

.PARAMETER OutDir
    Report directory. Relative paths resolve against -Project. Default:
    <Project>/.harness/evidence/token-audit.

.PARAMETER LiveAgentsPath
    Live resident AGENTS.md. Default: <USERPROFILE>/.config/opencode/AGENTS.md.

.PARAMETER LiveSkillDir
    Live harness-rules skill directory. Default:
    <USERPROFILE>/.config/opencode/skills/harness-rules.

.PARAMETER Date
    Report date (yyyy-MM-dd, UTC). Default: current UTC date.

.PARAMETER DryRun
    Compute and print the report to stdout; write no files, create no dirs.

.PARAMETER FailOnFlags
    Exit 1 when any growth or threshold flag is present. Default exits 0 once
    the audit completes (flags are recorded in the report).

.PARAMETER GrowthPct
    Growth flag threshold in percent versus the previous report (default 10).

.OUTPUTS
    Exit 0 = audit completed; 1 = -FailOnFlags and at least one flag;
    2 = usage/IO error.
#>
[CmdletBinding()]
param(
    [string]$Project = '',
    [string]$OutDir = '',
    [string]$LiveAgentsPath = '',
    [string]$LiveSkillDir = '',
    [string]$Date = '',
    [switch]$DryRun,
    [switch]$FailOnFlags,
    [double]$GrowthPct = 10,
    [int]$ResidentMaxTokens = 1500,
    [int]$SkillMaxTokens = 1000,
    [int]$EventChunkMaxTokens = 800,
    [int]$DecisionsMaxTokens = 16384,
    [int]$ProjectStateMaxTokens = 3072,
    [int]$DocMaxTokens = 10240
)
$ErrorActionPreference = 'Stop'

$script:ToolName = 'rules-token-audit'
$script:Inv = [System.Globalization.CultureInfo]::InvariantCulture

function Format-Number {
    param([long]$Value)
    return [string]::Format($script:Inv, '{0:N0}', $Value)
}

function Format-Delta {
    param([long]$Value)
    return [string]::Format($script:Inv, '{0:+#,##0;-#,##0;0}', $Value)
}

function Format-Pct {
    param([double]$Value)
    return [string]::Format($script:Inv, '{0:+0.0;-0.0;0.0}', $Value)
}

function Get-TextMetrics {
    param([string]$Path)
    $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    $chars = [long]$text.Length
    $tokens = [int][Math]::Round(($chars / 4.0), [MidpointRounding]::AwayFromZero)
    $normalized = $text.Replace("`r`n", "`n").Replace("`r", "`n")
    $lines = 0
    if ($normalized.Length -gt 0) {
        $lines = ([regex]::Matches($normalized, "`n")).Count + 1
        if ($normalized.EndsWith("`n")) { $lines = $lines - 1 }
    }
    return [pscustomobject]@{ Chars = $chars; Tokens = $tokens; Lines = $lines }
}

function Convert-LegacyLabelToId {
    # Maps the free-text row labels of the pre-T523 daily reports
    # (.harness/evidence/token-audit/2026-12-25.md, 2026-12-26.md) to section ids
    # so the first scripted run still produces a meaningful trend.
    param([string]$Label)
    $l = $Label.Trim()
    if ($l -match '^LIVE/AGENTS\.md') { return 'live-agents' }
    if ($l -match '^LIVE/skills/harness-rules/SKILL\.md') { return 'live-skill' }
    if ($l -match 'config/AGENTS\.md') { return 'repo-agents' }
    if ($l -match 'skills/harness-rules/SKILL\.md') { return 'repo-skill' }
    if ($l -match 'skills/harness-rules/events/([A-Za-z0-9_-]+)\.md') {
        return ('event:' + $Matches[1].ToLowerInvariant())
    }
    if ($l -match '\.harness/DECISIONS\.md') { return 'decisions' }
    if ($l -match 'orchestration/harness/README\.md') { return 'harness-readme' }
    if ($l -match '\.harness/PROJECT_STATE\.md') { return 'project-state' }
    if ($l -match '\.harness/PROJECT\.md') { return 'project-brief' }
    return $null
}

function Read-PreviousReport {
    # Latest dated report strictly earlier than CurrentDate. Same-date reruns
    # never compare against themselves (idempotent daily re-run).
    param([string]$Dir, [string]$CurrentDate)
    if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { return $null }
    $files = @(Get-ChildItem -LiteralPath $Dir -File -Filter '*.md' |
        Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}\.md$' -and $_.Name.Substring(0, 10) -lt $CurrentDate } |
        Sort-Object Name)
    if ($files.Count -eq 0) { return $null }
    $pick = $files[$files.Count - 1]
    $text = [System.IO.File]::ReadAllText($pick.FullName, [System.Text.Encoding]::UTF8)
    $pickDate = $pick.Name.Substring(0, 10)
    $map = @{}

    # Preferred: machine-readable marker emitted by this script.
    $m = [regex]::Match($text, '(?s)<!--\s*token-audit-data\s+(\{.*?\})\s*-->')
    if ($m.Success) {
        try {
            $obj = $m.Groups[1].Value | ConvertFrom-Json
            foreach ($s in @($obj.sections)) {
                if ($s -and $s.id) { $map[[string]$s.id] = [int]$s.tokens }
            }
            if ($map.Count -gt 0) {
                return [pscustomobject]@{
                    File   = $pick.Name
                    Date   = $pickDate
                    Format = 'structured'
                    Tokens = $map
                }
            }
        }
        catch { }
    }

    # Fallback: legacy markdown table rows + "Per-event chunks" prose line.
    foreach ($line in ($text -split "`r?`n")) {
        $row = [regex]::Match($line, '^\|\s*(.+?)\s*\|\s*([\d,]+)\s*\|\s*([\d,]+)\s*\|\s*~?\s*([\d,]+)\s*\|\s*$')
        if ($row.Success) {
            $id = Convert-LegacyLabelToId -Label $row.Groups[1].Value
            if ($id) { $map[$id] = [int](($row.Groups[4].Value -replace ',', '')) }
        }
        $ev = [regex]::Match($line, '(?i)\b([a-z0-9-]+)\s+([\d,]+)\s+chars\s*/\s*~?\s*([\d,]+)\s*tok')
        if ($ev.Success) {
            $id2 = 'event:' + $ev.Groups[1].Value.ToLowerInvariant()
            if (-not $map.ContainsKey($id2)) { $map[$id2] = [int](($ev.Groups[3].Value -replace ',', '')) }
        }
    }
    if ($map.Count -eq 0) { return $null }
    return [pscustomobject]@{
        File   = $pick.Name
        Date   = $pickDate
        Format = 'legacy'
        Tokens = $map
    }
}

try {
    # ---------------------------------------------------------------- arguments
    if (-not $Project) { $Project = Split-Path -Parent $PSScriptRoot }
    if (-not (Test-Path -LiteralPath $Project -PathType Container)) {
        Write-Output "$($script:ToolName): ERROR: project root not found: $Project"
        exit 2
    }
    $Project = (Resolve-Path -LiteralPath $Project).ProviderPath

    $thresholds = @(
        @{ Name = 'ResidentMaxTokens'; Value = $ResidentMaxTokens },
        @{ Name = 'SkillMaxTokens'; Value = $SkillMaxTokens },
        @{ Name = 'EventChunkMaxTokens'; Value = $EventChunkMaxTokens },
        @{ Name = 'DecisionsMaxTokens'; Value = $DecisionsMaxTokens },
        @{ Name = 'ProjectStateMaxTokens'; Value = $ProjectStateMaxTokens },
        @{ Name = 'DocMaxTokens'; Value = $DocMaxTokens }
    )
    foreach ($t in $thresholds) {
        if ($t.Value -lt 1) {
            Write-Output "$($script:ToolName): ERROR: -$($t.Name) must be a positive token count (got $($t.Value))"
            exit 2
        }
    }
    if ($GrowthPct -lt 0) {
        Write-Output "$($script:ToolName): ERROR: -GrowthPct must be >= 0 (got $GrowthPct)"
        exit 2
    }

    if (-not $OutDir) {
        $OutDir = Join-Path (Join-Path $Project '.harness\evidence') 'token-audit'
    }
    elseif (-not [System.IO.Path]::IsPathRooted($OutDir)) {
        $OutDir = Join-Path $Project $OutDir
    }
    $OutDir = [System.IO.Path]::GetFullPath($OutDir)

    if (-not $Date) { $Date = [DateTime]::UtcNow.ToString('yyyy-MM-dd', $script:Inv) }
    if ($Date -notmatch '^\d{4}-\d{2}-\d{2}$') {
        Write-Output "$($script:ToolName): ERROR: -Date must be yyyy-MM-dd (got '$Date')"
        exit 2
    }
    try {
        $null = [DateTime]::ParseExact($Date, 'yyyy-MM-dd', $script:Inv)
    }
    catch {
        Write-Output "$($script:ToolName): ERROR: -Date is not a valid calendar date: '$Date'"
        exit 2
    }

    if (-not $LiveAgentsPath -or -not $LiveSkillDir) {
        $homeDir = $env:USERPROFILE
        if (-not $homeDir) { $homeDir = $env:HOME }
        if ($homeDir) {
            if (-not $LiveAgentsPath) { $LiveAgentsPath = Join-Path (Join-Path $homeDir '.config') 'opencode\AGENTS.md' }
            if (-not $LiveSkillDir) { $LiveSkillDir = Join-Path (Join-Path $homeDir '.config\opencode\skills') 'harness-rules' }
        }
    }

    # ---------------------------------------------------------------- measure
    $sections = New-Object System.Collections.Generic.List[object]
    $skipped = New-Object System.Collections.Generic.List[string]

    function Add-MeasuredSection {
        param(
            [string]$Id,
            [string]$Label,
            [string]$DisplayPath,
            [string]$FullPath,
            [string]$Role,
            [int]$Threshold
        )
        if ([string]::IsNullOrWhiteSpace($FullPath) -or -not (Test-Path -LiteralPath $FullPath -PathType Leaf)) {
            if ($Label -eq $DisplayPath) { $skipped.Add($Label) | Out-Null }
            else { $skipped.Add("$Label ($DisplayPath)") | Out-Null }
            return
        }
        $m = Get-TextMetrics -Path $FullPath
        $sections.Add([pscustomobject]@{
                Id        = $Id
                Label     = $Label
                Path      = $DisplayPath
                FullPath  = $FullPath
                Role      = $Role
                Lines     = $m.Lines
                Chars     = $m.Chars
                Tokens    = $m.Tokens
                Threshold = $Threshold
            }) | Out-Null
    }

    # Always-loaded / resident instruction surfaces
    Add-MeasuredSection -Id 'live-agents' -Label 'Live AGENTS.md' -DisplayPath $LiveAgentsPath `
        -FullPath $LiveAgentsPath -Role 'resident (live)' -Threshold $ResidentMaxTokens
    Add-MeasuredSection -Id 'repo-agents' -Label 'config/AGENTS.md' -DisplayPath 'config/AGENTS.md' `
        -FullPath (Join-Path (Join-Path $Project 'config') 'AGENTS.md') -Role 'resident (canonical repo)' -Threshold $ResidentMaxTokens

    # harness-rules skill index (loaded only when its trigger fires)
    Add-MeasuredSection -Id 'live-skill' -Label 'Live harness-rules SKILL.md' `
        -DisplayPath (Join-Path $LiveSkillDir 'SKILL.md') `
        -FullPath (Join-Path $LiveSkillDir 'SKILL.md') -Role 'skill index (live)' -Threshold $SkillMaxTokens
    Add-MeasuredSection -Id 'repo-skill' -Label 'skills/harness-rules/SKILL.md' -DisplayPath 'skills/harness-rules/SKILL.md' `
        -FullPath (Join-Path (Join-Path (Join-Path $Project 'skills') 'harness-rules') 'SKILL.md') -Role 'skill index (repo)' -Threshold $SkillMaxTokens

    # Per-event chunks under skills/harness-rules/events/ (repo canonical)
    $repoEventsDir = Join-Path (Join-Path (Join-Path $Project 'skills') 'harness-rules') 'events'
    if (Test-Path -LiteralPath $repoEventsDir -PathType Container) {
        foreach ($f in @(Get-ChildItem -LiteralPath $repoEventsDir -File -Filter '*.md' | Sort-Object Name)) {
            $name = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
            Add-MeasuredSection -Id ('event:' + $name) -Label ('events/' + $f.Name) `
                -DisplayPath ('skills/harness-rules/events/' + $f.Name) -FullPath $f.FullName `
                -Role 'event chunk (repo)' -Threshold $EventChunkMaxTokens
        }
    }
    # Live per-event chunks when deployed (absent until the T902 split is deployed)
    $liveEventsDir = Join-Path $LiveSkillDir 'events'
    if (Test-Path -LiteralPath $liveEventsDir -PathType Container) {
        foreach ($f in @(Get-ChildItem -LiteralPath $liveEventsDir -File -Filter '*.md' | Sort-Object Name)) {
            $name = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
            Add-MeasuredSection -Id ('live-event:' + $name) -Label ('live events/' + $f.Name) `
                -DisplayPath $f.FullName -FullPath $f.FullName `
                -Role 'event chunk (live)' -Threshold $EventChunkMaxTokens
        }
    }

    # Other always-referenced docs / state
    Add-MeasuredSection -Id 'harness-readme' -Label 'orchestration/harness/README.md' `
        -DisplayPath 'orchestration/harness/README.md' `
        -FullPath (Join-Path (Join-Path $Project 'orchestration') 'harness\README.md') `
        -Role 'protocol doc' -Threshold $DocMaxTokens
    Add-MeasuredSection -Id 'decisions' -Label '.harness/DECISIONS.md' -DisplayPath '.harness/DECISIONS.md' `
        -FullPath (Join-Path (Join-Path $Project '.harness') 'DECISIONS.md') `
        -Role 'state log (tail read)' -Threshold $DecisionsMaxTokens
    Add-MeasuredSection -Id 'project-brief' -Label '.harness/PROJECT.md' -DisplayPath '.harness/PROJECT.md' `
        -FullPath (Join-Path (Join-Path $Project '.harness') 'PROJECT.md') `
        -Role 'project brief' -Threshold $DocMaxTokens
    Add-MeasuredSection -Id 'project-state' -Label '.harness/PROJECT_STATE.md' -DisplayPath '.harness/PROJECT_STATE.md' `
        -FullPath (Join-Path (Join-Path $Project '.harness') 'PROJECT_STATE.md') `
        -Role 'rendered state (do not inline)' -Threshold $ProjectStateMaxTokens

    # ---------------------------------------------------------------- trend + flags
    $previous = Read-PreviousReport -Dir $OutDir -CurrentDate $Date
    $prevMap = @{}
    if ($previous) { $prevMap = $previous.Tokens }

    $growthFlags = New-Object System.Collections.Generic.List[object]
    $thresholdFlags = New-Object System.Collections.Generic.List[object]
    $growthIds = @{}

    foreach ($s in $sections) {
        if ($s.Tokens -gt $s.Threshold) { $thresholdFlags.Add($s) | Out-Null }
        if ($previous -and $prevMap.ContainsKey($s.Id)) {
            $prevTok = [int]$prevMap[$s.Id]
            if ($prevTok -gt 0 -and $s.Tokens -gt $prevTok) {
                $pct = (($s.Tokens - $prevTok) / [double]$prevTok) * 100.0
                if ($pct -gt $GrowthPct) {
                    $growthFlags.Add([pscustomobject]@{
                            Section = $s
                            Prev    = $prevTok
                            Delta   = [long]($s.Tokens - $prevTok)
                            Pct     = $pct
                        }) | Out-Null
                    $growthIds[$s.Id] = $true
                }
            }
        }
    }

    $sectionIds = @{}
    foreach ($s in $sections) { $sectionIds[$s.Id] = $true }
    $removedIds = @()
    if ($previous) {
        $removedIds = @($prevMap.Keys | Where-Object { -not $sectionIds.ContainsKey($_) } | Sort-Object)
    }

    $totalTokens = 0
    $totalChars = [long]0
    $totalLines = 0
    foreach ($s in $sections) {
        $totalTokens += $s.Tokens
        $totalChars += $s.Chars
        $totalLines += $s.Lines
    }

    # ---------------------------------------------------------------- offload candidates
    function Get-SectionById {
        param([string]$Id)
        foreach ($s in $sections) { if ($s.Id -eq $Id) { return $s } }
        return $null
    }

    $candidates = New-Object System.Collections.Generic.List[string]
    $liveAgents = Get-SectionById 'live-agents'
    $repoAgents = Get-SectionById 'repo-agents'
    $liveSkill = Get-SectionById 'live-skill'
    $repoSkill = Get-SectionById 'repo-skill'

    $liveAgentsFlag = $growthIds.ContainsKey('live-agents') -or ($liveAgents -and $liveAgents.Tokens -gt $liveAgents.Threshold)
    if ($liveAgents -and ($liveAgentsFlag -or ($repoAgents -and $liveAgents.Tokens -gt ($repoAgents.Tokens * 1.1)))) {
        $text = "- **live-agents** (``$($liveAgents.Path)``, ~$(Format-Number $liveAgents.Tokens) tokens): deploy the lean canonical core"
        if ($repoAgents) {
            $cut = 0.0
            if ($liveAgents.Tokens -gt 0) { $cut = (($liveAgents.Tokens - $repoAgents.Tokens) / [double]$liveAgents.Tokens) * 100.0 }
            $text += " (``config/AGENTS.md``, ~$(Format-Number $repoAgents.Tokens) tokens, $(Format-Pct (-$cut))%)"
        }
        $text += " after owner G7 review, and offload event-specific chains into ``skills/harness-rules/events/*.md`` (trigger table: ``docs/workflow/harness-token-hygiene.md``)."
        $candidates.Add($text) | Out-Null
    }

    $liveSkillFlag = $growthIds.ContainsKey('live-skill') -or ($liveSkill -and $liveSkill.Tokens -gt $liveSkill.Threshold)
    if ($liveSkill -and ($liveSkillFlag -or ($repoSkill -and $liveSkill.Tokens -gt ($repoSkill.Tokens * 1.1)))) {
        $text = "- **live-skill** (``$($liveSkill.Path)``, ~$(Format-Number $liveSkill.Tokens) tokens): deploy the T902 event-split ``harness-rules`` index"
        if ($repoSkill) {
            $cut = 0.0
            if ($liveSkill.Tokens -gt 0) { $cut = (($liveSkill.Tokens - $repoSkill.Tokens) / [double]$liveSkill.Tokens) * 100.0 }
            $text += " (``skills/harness-rules/SKILL.md``, ~$(Format-Number $repoSkill.Tokens) tokens, $(Format-Pct (-$cut))%)"
        }
        $text += " + ``events/*.md`` chunks to the live skill after owner G7/deploy approval; keep chunks on demand."
        $candidates.Add($text) | Out-Null
    }

    if ($repoSkill -and ($growthIds.ContainsKey('repo-skill') -or $repoSkill.Tokens -gt $repoSkill.Threshold)) {
        $candidates.Add("- **repo-skill** (``skills/harness-rules/SKILL.md``, ~$(Format-Number $repoSkill.Tokens) tokens): trim the index; move event-specific text into the matching ``skills/harness-rules/events/*.md`` chunk.") | Out-Null
    }

    foreach ($s in $sections) {
        if ($s.Id -like 'event:*' -or $s.Id -like 'live-event:*') {
            if ($growthIds.ContainsKey($s.Id) -or $s.Tokens -gt $s.Threshold) {
                $candidates.Add("- **$($s.Id)** (``$($s.Path)``, ~$(Format-Number $s.Tokens) tokens): trim this event chunk; move edge-case detail into its linked workflow doc and keep only the trigger-time checklist.") | Out-Null
            }
        }
    }

    $decisions = Get-SectionById 'decisions'
    if ($decisions -and ($growthIds.ContainsKey('decisions') -or $decisions.Tokens -gt $decisions.Threshold)) {
        $candidates.Add("- **decisions** (``.harness/DECISIONS.md``, ~$(Format-Number $decisions.Tokens) tokens): compact losslessly with ``pwsh tools/context-budget-compact.ps1 -Root $Project -Apply`` (keep recent 15); read only the tail, archive older entries under ``.harness/archive/``.") | Out-Null
    }

    $projectState = Get-SectionById 'project-state'
    if ($projectState -and ($growthIds.ContainsKey('project-state') -or $projectState.Tokens -gt $projectState.Threshold)) {
        $candidates.Add("- **project-state** (``.harness/PROJECT_STATE.md``, ~$(Format-Number $projectState.Tokens) tokens): do not inline it; use compact ``harness.ps1 report`` summaries and evidence file paths.") | Out-Null
    }

    $projectBrief = Get-SectionById 'project-brief'
    if ($projectBrief -and ($growthIds.ContainsKey('project-brief') -or $projectBrief.Tokens -gt $projectBrief.Threshold)) {
        $candidates.Add("- **project-brief** (``.harness/PROJECT.md``, ~$(Format-Number $projectBrief.Tokens) tokens): trim to mission, constraints and pointers; move history into docs.") | Out-Null
    }

    $harnessReadme = Get-SectionById 'harness-readme'
    if ($harnessReadme -and ($growthIds.ContainsKey('harness-readme') -or $harnessReadme.Tokens -gt $harnessReadme.Threshold)) {
        $candidates.Add("- **harness-readme** (``orchestration/harness/README.md``, ~$(Format-Number $harnessReadme.Tokens) tokens): keep protocol gates concise; full chains belong in event chunks / workflow docs.") | Out-Null
    }

    foreach ($g in $growthFlags) {
        $id = $g.Section.Id
        if ($id -in @('live-agents', 'live-skill', 'repo-skill', 'decisions', 'project-state', 'project-brief', 'harness-readme')) { continue }
        if ($id -like 'event:*' -or $id -like 'live-event:*') { continue }
        $candidates.Add("- **$id** (``$($g.Section.Path)``, ~$(Format-Number $g.Section.Tokens) tokens): review the new content and offload event-specific paragraphs to the matching skill chunk or workflow doc.") | Out-Null
    }

    $hasEventChunks = @($sections | Where-Object { $_.Id -like 'event:*' -or $_.Id -like 'live-event:*' }).Count -gt 0

    # ---------------------------------------------------------------- report body
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add("# Daily Harness-Rules Token Audit - $Date") | Out-Null
    $lines.Add('') | Out-Null
    $lines.Add('Method: decoded UTF-8 char count / 4 = approx tokens (same method as T522 / #680). Zero model calls; read-only measurement, NO live-config writes; the dated report is the only write (-DryRun writes nothing). Generated by `tools/rules-token-audit.ps1`.') | Out-Null
    $lines.Add('') | Out-Null

    $dataObj = [ordered]@{
        date        = $Date
        totalTokens = $totalTokens
        previous    = if ($previous) { $previous.File } else { $null }
        sections    = @($sections | ForEach-Object { [ordered]@{ id = $_.Id; tokens = $_.Tokens } })
    }
    $lines.Add('<!-- token-audit-data ' + ($dataObj | ConvertTo-Json -Compress -Depth 6) + ' -->') | Out-Null
    $lines.Add('') | Out-Null

    $lines.Add('## Per-section measurement') | Out-Null
    $lines.Add('') | Out-Null
    $lines.Add('| Section | Role | Path | Lines | Chars | Approx tokens | Threshold | Status |') | Out-Null
    $lines.Add('|---|---|---|---:|---:|---:|---:|---|') | Out-Null
    if ($sections.Count -eq 0) {
        $lines.Add('| *(no measured files found)* | - | - | 0 | 0 | 0 | - | - |') | Out-Null
    }
    foreach ($s in $sections) {
        $statusParts = @()
        if ($growthIds.ContainsKey($s.Id)) { $statusParts += 'GROWTH' }
        if ($s.Tokens -gt $s.Threshold) { $statusParts += 'THRESHOLD' }
        $status = if ($statusParts.Count -gt 0) { $statusParts -join '+' } else { 'OK' }
        $row = '| ' + $s.Id + ' | ' + $s.Role + ' | `' + $s.Path + '` | ' + (Format-Number $s.Lines) + ' | ' + (Format-Number $s.Chars) + ' | ~' + (Format-Number $s.Tokens) + ' | ' + (Format-Number $s.Threshold) + ' | ' + $status + ' |'
        $lines.Add($row) | Out-Null
    }
    $totalRow = '| **TOTAL** | all measured | - | ' + (Format-Number $totalLines) + ' | ' + (Format-Number $totalChars) + ' | ~' + (Format-Number $totalTokens) + ' | - | - |'
    $lines.Add($totalRow) | Out-Null
    $lines.Add('') | Out-Null
    if ($skipped.Count -gt 0) {
        $lines.Add('Skipped (absent): ' + ($skipped -join ', ')) | Out-Null
        $lines.Add('') | Out-Null
    }

    $lines.Add('## Trend vs previous report') | Out-Null
    $lines.Add('') | Out-Null
    if (-not $previous) {
        $lines.Add('Previous report: none (first measurement; baseline established).') | Out-Null
        $lines.Add('') | Out-Null
    }
    else {
        $lines.Add("Previous report: ``$($previous.File)`` (date $($previous.Date), $($previous.Format) format).") | Out-Null
        $lines.Add('') | Out-Null
        $lines.Add('| Section | Previous tokens | Current tokens | Delta tokens | Delta % | Flag |') | Out-Null
        $lines.Add('|---|---:|---:|---:|---:|---|') | Out-Null
        foreach ($s in $sections) {
            if ($prevMap.ContainsKey($s.Id)) {
                $prevTok = [long]$prevMap[$s.Id]
                $delta = [long]$s.Tokens - $prevTok
                $pctText = '-'
                if ($prevTok -gt 0) { $pctText = (Format-Pct ((($s.Tokens - $prevTok) / [double]$prevTok) * 100.0)) + '%' }
                $flag = '-'
                if ($growthIds.ContainsKey($s.Id)) { $flag = 'FLAG (>' + $GrowthPct.ToString('0.##', $script:Inv) + '%)' }
                elseif ($delta -gt 0) { $flag = 'grew' }
                elseif ($delta -lt 0) { $flag = 'shrank' }
                $row = '| ' + $s.Id + ' | ~' + (Format-Number $prevTok) + ' | ~' + (Format-Number $s.Tokens) + ' | ' + (Format-Delta $delta) + ' | ' + $pctText + ' | ' + $flag + ' |'
                $lines.Add($row) | Out-Null
            }
            else {
                $row = '| ' + $s.Id + ' | - | ~' + (Format-Number $s.Tokens) + ' | - | - | new |'
                $lines.Add($row) | Out-Null
            }
        }
        $lines.Add('') | Out-Null
        if ($removedIds.Count -gt 0) {
            $lines.Add('Removed since previous report: ' + ($removedIds -join ', ')) | Out-Null
            $lines.Add('') | Out-Null
        }
    }

    $gText = $GrowthPct.ToString('0.##', $script:Inv)
    $lines.Add("## Flags (>$gText% growth / threshold breach)") | Out-Null
    $lines.Add('') | Out-Null
    if ($growthFlags.Count -eq 0 -and $thresholdFlags.Count -eq 0) {
        $lines.Add('- None.') | Out-Null
    }
    else {
        foreach ($g in $growthFlags) {
            $sec = $g.Section
            $lines.Add("- **GROWTH** ``$($sec.Id)`` ($($sec.Label), $($sec.Role)): ~$(Format-Number $g.Prev) -> ~$(Format-Number $sec.Tokens) tokens ($(Format-Delta $g.Delta), $(Format-Pct $g.Pct)%) exceeds the $gText% growth threshold.") | Out-Null
        }
        foreach ($t in $thresholdFlags) {
            $lines.Add("- **THRESHOLD** ``$($t.Id)`` ($($t.Label), $($t.Role)): ~$(Format-Number $t.Tokens) tokens > $(Format-Number $t.Threshold) token threshold.") | Out-Null
        }
    }
    $lines.Add('') | Out-Null

    $lines.Add('## Offload candidates') | Out-Null
    $lines.Add('') | Out-Null
    if ($candidates.Count -eq 0) {
        $lines.Add('- None today (no growth/threshold flags and live mirrors within 10% of canonical).') | Out-Null
    }
    else {
        foreach ($c in $candidates) { $lines.Add($c) | Out-Null }
    }
    if ($hasEventChunks) {
        $lines.Add('') | Out-Null
        $lines.Add('Note: per-event chunks under `skills/harness-rules/events/` are loaded only for their trigger (trigger table in `skills/harness-rules/SKILL.md`); keep them on demand and out of resident AGENTS.md.') | Out-Null
    }
    $lines.Add('') | Out-Null

    $flagCount = $growthFlags.Count + $thresholdFlags.Count
    $lines.Add('## Recommendation') | Out-Null
    $lines.Add('') | Out-Null
    $lines.Add("$flagCount flag(s), $($candidates.Count) offload candidate(s) this run. This audit is deterministic, read-only and uses zero model tokens; any rules change must be a repo PR and G7 paths (``config/AGENTS.md``, ``agents/**``, ``config/opencode.json.template``, ``.github/**``, bootstrap/backup/restore/doctor) need explicit owner review before any live deploy.") | Out-Null

    # ---------------------------------------------------------------- output
    $flagSummaryParts = @()
    if ($growthFlags.Count -gt 0) { $flagSummaryParts += ('GROWTH:' + (($growthFlags | ForEach-Object { $_.Section.Id }) -join ',')) }
    if ($thresholdFlags.Count -gt 0) { $flagSummaryParts += ('THRESHOLD:' + (($thresholdFlags | ForEach-Object { $_.Id }) -join ',')) }
    $flagSummary = if ($flagSummaryParts.Count -gt 0) { $flagSummaryParts -join ';' } else { 'none' }

    if ($DryRun) {
        Write-Output "[DRY-RUN] $($script:ToolName): no files written; report for ${Date}:"
        foreach ($line in $lines) { Write-Output $line }
    }
    else {
        if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
        }
        $reportPath = Join-Path $OutDir ($Date + '.md')
        $reportText = ($lines -join "`n") + "`n"
        [System.IO.File]::WriteAllText($reportPath, $reportText, (New-Object System.Text.UTF8Encoding($false)))
        Write-Output "$($script:ToolName): $Date total=~$(Format-Number $totalTokens) tokens; growth=$($growthFlags.Count) threshold=$($thresholdFlags.Count) flags=$flagSummary; report=$reportPath"
    }

    if ($FailOnFlags -and $flagCount -gt 0) { exit 1 }
    exit 0
}
catch {
    Write-Output "$($script:ToolName): ERROR: $($_.Exception.Message)"
    exit 2
}
