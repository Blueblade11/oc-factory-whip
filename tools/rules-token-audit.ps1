#Requires -Version 5.1
<#
.SYNOPSIS
    Daily zero-token audit of always-loaded harness instruction context (T523 / #682).

.DESCRIPTION
    Deterministic, shell-only measurement of the instruction files that are
    carried into every orchestrator turn:

      - live user AGENTS.md      $env:USERPROFILE\.config\opencode\AGENTS.md
      - repo canonical AGENTS.md <Project>\config\AGENTS.md (+ module mirror)
      - harness-rules skill      <Project>\skills\harness-rules\SKILL.md index
      - per-event chunks         <Project>\skills\harness-rules\events\*.md
      - referenced on-demand docs (sizes only; not part of the always-loaded total)

    Writes a dated markdown report (plus an embedded machine-readable snapshot)
    under <Project>\.harness\evidence\token-audit\<yyyy-MM-dd>.md. Each run
    compares against the most recent earlier dated report in that directory:

      - flags total/artifact growth above -GrowthThresholdPct (default 10%)
      - flags size threshold breaches (context-budget AGENTS.md 8000 bytes,
        skill index, event chunk, and total always-loaded tokens)
      - names the sections that grew (markdown heading / bold-lead sections)
      - lists offload candidates: long always-loaded sections matching the
        T522 / #680 deterministic trigger table ("when X -> load Y")

    Read-only with respect to live config and repository sources. Files it may
    create: the dated report under the output directory, plus (T1020 / #992,
    when flags are raised and -DryRun is not set) one durable open advisory
    per flag in the T1140 advisory ledger
    (<Project>\.harness\state\advisory-ledger.json via tools\advisory-ledger.ps1,
    deduped by tool + payload hash; consumers resolve it with
    -Verb resolve -ActionRef "<issue-or-task-id>" or -NoActionReason "<reason>",
    and tools\advisory-action-guard.ps1 flags overdue open entries).
    -DryRun writes nothing at all. It never calls a model, the network, gh, or
    automation APIs. Any proposed rules change is a repo PR with G7 owner review.

.PARAMETER Project
    Repository root to audit (default: parent of this script's tools/ dir).

.PARAMETER LiveAgents
    Path to the live user AGENTS.md (default:
    $env:USERPROFILE\.config\opencode\AGENTS.md). Skipped when absent.
    Override mainly for hermetic tests / non-default hosts.

.PARAMETER OutDir
    Override report directory (default: <Project>\.harness\evidence\token-audit).
    Relative paths are resolved against -Project.

.PARAMETER Date
    Audit date in yyyy-MM-dd (UTC). Default: today UTC shifted by -Offset.

.PARAMETER Offset
    Integer day offset applied to today's UTC date when -Date is not given
    (default 0; e.g. -Offset -1 produces yesterday's dated report). Useful for
    backfills and deterministic trend checks. -Date takes precedence.

.PARAMETER DryRun
    Measure and print the verdict only; writes no report, creates no
    directory and records no advisory ledger entries. Never modifies live
    config either way.

.PARAMETER Json
    Print the machine-readable snapshot JSON to stdout instead of the summary
    line. The dated report is still written unless -DryRun is also set.

.PARAMETER GrowthThresholdPct
    Growth percentage that triggers a flag (default 10).

.PARAMETER MaxAgentsBytes
    Byte threshold for AGENTS.md files (default 8000, matching
    tools/context-budget-lint.ps1).

.PARAMETER MaxSkillIndexBytes
    Byte threshold for the harness-rules SKILL.md index (default 6000).

.PARAMETER MaxAlwaysLoadedTokens
    Approximate-token threshold for the always-loaded total (default 4000).

.PARAMETER MaxEventChunkTokens
    Approximate-token threshold for any single events/*.md chunk (default 1200).

.PARAMETER OffloadMinChars
    Minimum section size (characters) considered an offload candidate
    (default 240).

.PARAMETER MinSectionGrowthChars
    Minimum character growth before a section-growth flag is emitted
    (default 100).

.EXAMPLE
    pwsh -NoProfile -File tools\rules-token-audit.ps1
    pwsh -NoProfile -File tools\rules-token-audit.ps1 -DryRun
    pwsh -NoProfile -File tools\rules-token-audit.ps1 -Project D:\repo -OutDir D:\tmp\audit -Date 2026-12-26 -Json

.OUTPUTS
    Exit 0 = no flags (BASELINE or OK), 1 = growth/threshold flag raised,
    2 = usage or IO error (including an advisory-ledger record failure).

.NOTES
    Token estimate = round(chars / 4), the heuristic cited by the T522
    baseline report and docs/workflow/harness-token-hygiene.md.
    Windows PowerShell 5.1 and PowerShell 7 compatible.
#>
[CmdletBinding()]
param(
    [string]$Project = (Split-Path -Parent $PSScriptRoot),
    [string]$LiveAgents = '',
    [string]$OutDir = '',
    [string]$Date = '',
    [int]$Offset = 0,
    [switch]$DryRun,
    [switch]$Json,
    [int]$GrowthThresholdPct = 10,
    [int]$MaxAgentsBytes = 8000,
    [int]$MaxSkillIndexBytes = 6000,
    [int]$MaxAlwaysLoadedTokens = 4000,
    [int]$MaxEventChunkTokens = 1200,
    [int]$OffloadMinChars = 240,
    [int]$MinSectionGrowthChars = 100
)

$ErrorActionPreference = 'Stop'

function Get-FlagPayloadHash {
    # Canonical SHA-256 hex of a flag identity (kind + message): stable across
    # runs so the advisory ledger dedupes one open entry per unique flag.
    param([string]$Kind, [string]$Message)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes("$Kind`n$Message")
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($bytes) } finally { $sha.Dispose() }
    return ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
}

# ---------------------------------------------------------------------------
# Paths / date validation
# ---------------------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($Project)) {
    Write-Output 'ERROR: -Project is required'
    exit 2
}
try { $projectFull = [System.IO.Path]::GetFullPath($Project) }
catch { Write-Output "ERROR: invalid -Project path: $Project"; exit 2 }
if (-not (Test-Path -LiteralPath $projectFull -PathType Container)) {
    Write-Output "ERROR: project root not found: $projectFull"
    exit 2
}

if ([string]::IsNullOrWhiteSpace($OutDir)) {
    $OutDir = Join-Path $projectFull '.harness\evidence\token-audit'
}
elseif (-not [System.IO.Path]::IsPathRooted($OutDir)) {
    $OutDir = Join-Path $projectFull $OutDir
}
try { $outFull = [System.IO.Path]::GetFullPath($OutDir) }
catch { Write-Output "ERROR: invalid -OutDir path: $OutDir"; exit 2 }

if ([string]::IsNullOrWhiteSpace($LiveAgents)) {
    $LiveAgents = Join-Path $env:USERPROFILE '.config\opencode\AGENTS.md'
}
try { $liveFull = [System.IO.Path]::GetFullPath($LiveAgents) }
catch { Write-Output "ERROR: invalid -LiveAgents path: $LiveAgents"; exit 2 }

if (-not [string]::IsNullOrWhiteSpace($Date)) {
    $parsedDate = [datetime]::MinValue
    $okDate = [datetime]::TryParseExact(
        $Date, 'yyyy-MM-dd',
        [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::None,
        [ref]$parsedDate)
    if (-not $okDate) { Write-Output "ERROR: -Date must be yyyy-MM-dd (got '$Date')"; exit 2 }
    $auditDate = $parsedDate.ToString('yyyy-MM-dd')
}
else {
    $auditDate = (Get-Date).ToUniversalTime().Date.AddDays($Offset).ToString('yyyy-MM-dd')
}

$generatedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Get-TokenEstimate {
    param([int]$Chars)
    return [int][math]::Round($Chars / 4.0)
}

function Get-DisplayPath {
    param([string]$Path, [string]$ProjectRoot)
    $full = [System.IO.Path]::GetFullPath($Path)
    $rootNorm = $ProjectRoot.TrimEnd('\', '/')
    if ($full.StartsWith($rootNorm, [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $full.Substring($rootNorm.Length).TrimStart('\', '/')
        return ($rel -replace '\\', '/')
    }
    return $full
}

function Add-SectionRecord {
    param($List, [hashtable]$Seen, [string]$Title, [string]$SecText)
    if ($SecText.Trim().Length -eq 0) { return }
    $t = $Title
    $key = $t.ToLowerInvariant()
    if ($Seen.ContainsKey($key)) {
        $Seen[$key] = [int]$Seen[$key] + 1
        $t = "$t (" + $Seen[$key] + ")"
    }
    else {
        $Seen[$key] = 1
    }
    $chars = $SecText.Length
    [void]$List.Add([ordered]@{
        title  = $t
        chars  = $chars
        tokens = (Get-TokenEstimate -Chars $chars)
        text   = $SecText
    })
}

function Get-MarkdownSections {
    <#
        Splits markdown into sections started by ATX headings (# .. ######) and
        bold-lead lines (**Label:**). Each section includes its lead line.
    #>
    param([string]$Text)
    $result = New-Object System.Collections.ArrayList
    $seen = @{}
    $currentTitle = '(preamble)'
    $buf = New-Object System.Text.StringBuilder
    $lines = $Text -split "`n"
    foreach ($rawLine in $lines) {
        $line = $rawLine.TrimEnd("`r")
        $newTitle = $null
        if ($line -match '^\s{0,3}#{1,6}\s+(.+?)\s*#*\s*$') {
            $newTitle = $Matches[1].Trim()
        }
        elseif ($line -match '^\s{0,3}\*\*([^*]+)\*\*') {
            $newTitle = $Matches[1].Trim()
            $newTitle = $newTitle.TrimEnd(':').Trim()
        }
        if ($null -ne $newTitle) {
            Add-SectionRecord -List $result -Seen $seen -Title $currentTitle -SecText $buf.ToString()
            [void]$buf.Clear()
            $currentTitle = $newTitle
            [void]$buf.AppendLine($line)
            continue
        }
        [void]$buf.AppendLine($line)
    }
    Add-SectionRecord -List $result -Seen $seen -Title $currentTitle -SecText $buf.ToString()
    return @($result)
}

function Measure-Artifact {
    param(
        [string]$Id,
        [string]$Label,
        [string]$Path,
        [string]$Group,
        [string]$Kind,
        [int]$ThresholdBytes = 0,
        [int]$ThresholdTokens = 0,
        [string]$ProjectRoot
    )
    $exists = Test-Path -LiteralPath $Path -PathType Leaf
    $snapshotSections = @()
    $bytes = 0; $chars = 0; $lines = 0; $tokens = 0
    if ($exists) {
        $text = [System.IO.File]::ReadAllText($Path)
        $bytes = (Get-Item -LiteralPath $Path).Length
        $chars = $text.Length
        if ($chars -eq 0) { $lines = 0 } else { $lines = @($text -split "`n").Count }
        $tokens = Get-TokenEstimate -Chars $chars
        $rawSections = @(Get-MarkdownSections -Text $text)
        $snapshotSections = @($rawSections | ForEach-Object {
            [ordered]@{ title = $_.title; chars = $_.chars; tokens = $_.tokens }
        })
    }
    return [ordered]@{
        id              = $Id
        label           = $Label
        path            = $Path
        display_path    = (Get-DisplayPath -Path $Path -ProjectRoot $ProjectRoot)
        group           = $Group
        kind            = $Kind
        exists          = $exists
        bytes           = [long]$bytes
        chars           = [long]$chars
        lines           = [int]$lines
        tokens          = [long]$tokens
        threshold_bytes = [int]$ThresholdBytes
        threshold_tokens = [int]$ThresholdTokens
        sections        = $snapshotSections
    }
}

function Get-PreviousReport {
    param([string]$Directory, [string]$CurrentDate)
    if (-not (Test-Path -LiteralPath $Directory -PathType Container)) { return $null }
    $candidates = @(Get-ChildItem -LiteralPath $Directory -File -Filter '*.md' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d{4}-\d{2}-\d{2}\.md$' } |
        Sort-Object Name -Descending)
    $startMarker = '<!-- token-audit-data-start -->'
    $endMarker = '<!-- token-audit-data-end -->'
    foreach ($f in $candidates) {
        $fileDate = $f.Name.Substring(0, 10)
        if ($fileDate -ge $CurrentDate) { continue }
        $txt = [System.IO.File]::ReadAllText($f.FullName)
        $s = $txt.IndexOf($startMarker)
        $e = $txt.IndexOf($endMarker)
        if ($s -lt 0 -or $e -le $s) { continue }
        $inner = $txt.Substring($s + $startMarker.Length, $e - $s - $startMarker.Length)
        $m = [regex]::Match($inner, '(?s)```json\s*(.*?)\s*```')
        if (-not $m.Success) { continue }
        try {
            $snap = $m.Groups[1].Value | ConvertFrom-Json
            return [pscustomobject]@{ Date = $fileDate; Path = $f.FullName; Snapshot = $snap }
        }
        catch { continue }
    }
    return $null
}

function Get-ArtifactById {
    param($Artifacts, [string]$Id)
    foreach ($a in @($Artifacts)) {
        if ($null -ne $a -and [string]$a.id -eq $Id) { return $a }
    }
    return $null
}

function Get-SectionMetricsMap {
    param($Artifact)
    $map = @{}
    if ($null -ne $Artifact -and $null -ne $Artifact.sections) {
        foreach ($s in @($Artifact.sections)) {
            $title = [string]$s.title
            $map[$title] = @{
                tokens = [long]$s.tokens
                chars  = [long]$s.chars
            }
        }
    }
    return $map
}

# ---------------------------------------------------------------------------
# T522 / #680 deterministic trigger table (when X -> load Y)
# ---------------------------------------------------------------------------
$triggerTable = @(
    @{ Event = 'dispatch / model routing / 429'; Pattern = 'dispatch|model routing|model selection|429|quota|worker-model-select|dispatch-gate'; Target = 'skills/harness-rules/events/dispatch-model-routing.md; docs/workflow/worker-model-allocation.md' },
    @{ Event = 'stop-all'; Pattern = 'stop-all|session\.interrupt'; Target = 'skills/harness-rules/events/stop-all.md' },
    @{ Event = 'merge / G1-G8 / gates'; Pattern = 'G1-G8|G1.{0,3}G8|merge-admission|merge-readiness|merge API'; Target = 'skills/harness-rules/events/merge-github.md; docs/workflow/autonomous-merge-policy.md' },
    @{ Event = 'G7 / owner decision'; Pattern = 'G7|owner decision|owner review'; Target = 'skills/harness-rules/events/g7-owner-decisions.md; docs/workflow/owner-decisions.md' },
    @{ Event = 'issue / PR filing'; Pattern = 'issue target|PR filing|upstream-pr-identity|issue-first|file issues'; Target = 'skills/harness-rules/events/issue-targets.md; docs/workflow/github-identity.md' },
    @{ Event = 'deploy / restore / profile restart'; Pattern = 'deploy|restore|profile restart|basalt_config|config/profile'; Target = 'skills/harness-rules/events/deploy-restore.md; environment-reference skill' },
    @{ Event = 'Godot / GUI tool checks'; Pattern = 'godot|headless|--editor'; Target = 'active host overlay skill (headless-godot-policy); docs/workflow/harness-token-hygiene.md' },
    @{ Event = 'human authorization / ledger'; Pattern = 'human-auth|human auth|authorization ledger'; Target = 'human-auth skill; docs/workflow/human-auth.md' },
    @{ Event = 'token audit / context budget'; Pattern = 'token audit|token-efficiency|token cost|token-audit|context budget'; Target = 'docs/workflow/harness-token-hygiene.md; docs/workflow/context-budget.md' },
    @{ Event = 'credentials / diagnostics'; Pattern = 'credential|api-key|secret-redaction|diagnostic'; Target = 'skills/harness-rules/events/credential-safe-diagnostics.md; docs/workflow/credential-safe-diagnostics.md' },
    @{ Event = 'Defender / new project'; Pattern = 'defender|new project|onboarding'; Target = 'docs/workflow/windows-defender-guidance.md; docs/workflow/project-onboarding.md' },
    @{ Event = 'shift-left'; Pattern = 'shift-left'; Target = 'skills/harness-rules/events/shift-left.md' }
)

# Referenced on-demand docs (measured for size only; not always-loaded).
$onDemandDocRels = @(
    'docs/workflow/worker-model-allocation.md',
    'docs/workflow/autonomous-merge-policy.md',
    'docs/workflow/owner-decisions.md',
    'docs/workflow/github-identity.md',
    'docs/workflow/credential-safe-diagnostics.md',
    'docs/workflow/harness-token-hygiene.md',
    'docs/workflow/context-budget.md',
    'docs/workflow/cost-practices.md',
    'docs/workflow/human-auth.md',
    'docs/workflow/windows-defender-guidance.md',
    'docs/workflow/project-onboarding.md',
    'docs/workflow/worker-model-allocation.md',
    'BACKUP_AND_RECOVERY.md',
    'orchestration/harness/README.md'
)

# ---------------------------------------------------------------------------
# Measure artifacts
# ---------------------------------------------------------------------------
$artifacts = New-Object System.Collections.ArrayList

$repoAgents = Join-Path $projectFull 'config\AGENTS.md'
$repoAgentsMirror = Join-Path $projectFull 'modules\factory-config\config\AGENTS.md'
$skillIndex = Join-Path $projectFull 'skills\harness-rules\SKILL.md'
$eventsDir = Join-Path $projectFull 'skills\harness-rules\events'

[void]$artifacts.Add((Measure-Artifact -Id 'live-agents' -Label 'Live user AGENTS.md' -Path $liveFull -Group 'always-loaded' -Kind 'agents' -ThresholdBytes $MaxAgentsBytes -ProjectRoot $projectFull))
[void]$artifacts.Add((Measure-Artifact -Id 'repo-agents' -Label 'Repo canonical config/AGENTS.md' -Path $repoAgents -Group 'always-loaded' -Kind 'agents' -ThresholdBytes $MaxAgentsBytes -ProjectRoot $projectFull))
[void]$artifacts.Add((Measure-Artifact -Id 'harness-rules-skill' -Label 'harness-rules SKILL.md index' -Path $skillIndex -Group 'always-loaded' -Kind 'skill-index' -ThresholdBytes $MaxSkillIndexBytes -ProjectRoot $projectFull))
[void]$artifacts.Add((Measure-Artifact -Id 'repo-agents-mirror' -Label 'Module mirror config/AGENTS.md' -Path $repoAgentsMirror -Group 'mirror' -Kind 'agents' -ProjectRoot $projectFull))

if (Test-Path -LiteralPath $eventsDir -PathType Container) {
    $chunkFiles = @(Get-ChildItem -LiteralPath $eventsDir -File -Filter '*.md' -ErrorAction SilentlyContinue | Sort-Object Name)
    foreach ($cf in $chunkFiles) {
        $chunkId = 'event-chunk-' + [System.IO.Path]::GetFileNameWithoutExtension($cf.Name)
        [void]$artifacts.Add((Measure-Artifact -Id $chunkId -Label ('events/' + $cf.Name) -Path $cf.FullName -Group 'on-demand-chunk' -Kind 'event-chunk' -ThresholdTokens $MaxEventChunkTokens -ProjectRoot $projectFull))
    }
}

$docSeen = @{}
foreach ($rel in $onDemandDocRels) {
    if ($docSeen.ContainsKey($rel.ToLowerInvariant())) { continue }
    $docSeen[$rel.ToLowerInvariant()] = $true
    $docFull = Join-Path $projectFull ($rel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
    $docId = 'doc-' + (($rel -replace '^docs/workflow/', '') -replace '[\\/\.]', '-')
    [void]$artifacts.Add((Measure-Artifact -Id $docId -Label $rel -Path $docFull -Group 'on-demand-doc' -Kind 'doc' -ProjectRoot $projectFull))
}

# Totals
$alwaysLoaded = @($artifacts | Where-Object { $_.group -eq 'always-loaded' })
$alwaysLoadedTokens = 0; $alwaysLoadedBytes = 0
foreach ($a in $alwaysLoaded) { $alwaysLoadedTokens += [long]$a.tokens; $alwaysLoadedBytes += [long]$a.bytes }
$residentTokens = 0
foreach ($a in @($alwaysLoaded | Where-Object { $_.kind -eq 'agents' })) { $residentTokens += [long]$a.tokens }
$skillIndexTokens = 0
foreach ($a in @($alwaysLoaded | Where-Object { $_.kind -eq 'skill-index' })) { $skillIndexTokens += [long]$a.tokens }
$eventChunkTokens = 0
foreach ($a in @($artifacts | Where-Object { $_.group -eq 'on-demand-chunk' })) { $eventChunkTokens += [long]$a.tokens }
$onDemandDocTokens = 0
foreach ($a in @($artifacts | Where-Object { $_.group -eq 'on-demand-doc' -and $_.exists })) { $onDemandDocTokens += [long]$a.tokens }

$totals = [ordered]@{
    always_loaded_tokens    = [long]$alwaysLoadedTokens
    always_loaded_bytes     = [long]$alwaysLoadedBytes
    resident_agents_tokens  = [long]$residentTokens
    skill_index_tokens      = [long]$skillIndexTokens
    event_chunks_tokens     = [long]$eventChunkTokens
    on_demand_docs_tokens   = [long]$onDemandDocTokens
}

# ---------------------------------------------------------------------------
# Previous report + trend
# ---------------------------------------------------------------------------
$prev = Get-PreviousReport -Directory $outFull -CurrentDate $auditDate
$sectionChanges = New-Object System.Collections.ArrayList
$flags = New-Object System.Collections.ArrayList

if ($null -ne $prev) {
    foreach ($art in $alwaysLoaded) {
        $prevArt = Get-ArtifactById -Artifacts $prev.Snapshot.artifacts -Id $art.id
        $prevMap = Get-SectionMetricsMap -Artifact $prevArt
        foreach ($s in @($art.sections)) {
            $title = [string]$s.title
            $curTokens = [long]$s.tokens
            $curChars = [long]$s.chars
            $had = $prevMap.ContainsKey($title)
            $prevTokens = 0; $prevChars = 0
            if ($had) { $prevTokens = [long]$prevMap[$title].tokens; $prevChars = [long]$prevMap[$title].chars }
            $pct = $null
            if ($had -and $prevTokens -gt 0) {
                $pct = [math]::Round((($curTokens - $prevTokens) / [double]$prevTokens) * 100, 1)
            }
            [void]$sectionChanges.Add([ordered]@{
                artifact     = $art.id
                section      = $title
                chars        = $curChars
                tokens       = $curTokens
                prev_chars   = $prevChars
                prev_tokens  = $prevTokens
                delta_chars  = ($curChars - $prevChars)
                delta_tokens = ($curTokens - $prevTokens)
                pct          = $pct
                had_previous = $had
            })
        }
    }

    # Total growth flag (names the sections that grew)
    $prevTotal = [long]$prev.Snapshot.totals.always_loaded_tokens
    $curTotal = [long]$totals.always_loaded_tokens
    if ($prevTotal -gt 0) {
        $pctTotal = [math]::Round((($curTotal - $prevTotal) / [double]$prevTotal) * 100, 1)
        if ($pctTotal -gt $GrowthThresholdPct) {
            $drivers = @($sectionChanges | Where-Object { $_.delta_tokens -gt 0 } | Sort-Object { $_.delta_tokens } -Descending | Select-Object -First 3)
            $driverParts = @()
            foreach ($d in $drivers) { $driverParts += ($d.artifact + ' / ' + $d.section + ' (+' + $d.delta_tokens + ' tokens)') }
            $driverText = if ($driverParts.Count -gt 0) { $driverParts -join '; ' } else { 'no positive section growth recorded' }
            [void]$flags.Add([ordered]@{
                kind    = 'growth'
                scope   = 'total'
                message = "always-loaded grew $pctTotal% ($prevTotal -> $curTotal tokens, +$($curTotal - $prevTotal)); grew most: $driverText"
            })
        }
    }

    # Per-artifact growth flags
    foreach ($art in $alwaysLoaded) {
        $prevArt = Get-ArtifactById -Artifacts $prev.Snapshot.artifacts -Id $art.id
        if ($null -eq $prevArt) { continue }
        $prevTok = [long]$prevArt.tokens
        $curTok = [long]$art.tokens
        if ($prevTok -gt 0) {
            $pctArt = [math]::Round((($curTok - $prevTok) / [double]$prevTok) * 100, 1)
            if ($pctArt -gt $GrowthThresholdPct) {
                $artDrivers = @($sectionChanges | Where-Object { $_.artifact -eq $art.id -and $_.delta_tokens -gt 0 } | Sort-Object { $_.delta_tokens } -Descending | Select-Object -First 3)
                $artDriverParts = @()
                foreach ($d in $artDrivers) { $artDriverParts += ('"' + $d.section + '" (+' + $d.delta_tokens + ' tokens)') }
                $artDriverText = if ($artDriverParts.Count -gt 0) { $artDriverParts -join '; ' } else { 'no positive section growth recorded' }
                [void]$flags.Add([ordered]@{
                    kind    = 'artifact-growth'
                    scope   = $art.id
                    message = "$($art.id) grew $pctArt% ($prevTok -> $curTok tokens); grew most: $artDriverText"
                })
            }
        }
        elseif ($curTok -gt 0) {
            [void]$flags.Add([ordered]@{
                kind    = 'artifact-added'
                scope   = $art.id
                message = "$($art.id) is new since the previous report (+$curTok tokens)"
            })
        }
    }

    # Section growth / newly added sections
    foreach ($sc in $sectionChanges) {
        if ($sc.had_previous) {
            if ($null -ne $sc.pct -and $sc.pct -gt $GrowthThresholdPct -and $sc.delta_chars -ge $MinSectionGrowthChars) {
                [void]$flags.Add([ordered]@{
                    kind    = 'section-growth'
                    scope   = $sc.artifact
                    message = "$($sc.artifact) section `"$($sc.section)`" grew $($sc.pct)% ($($sc.prev_tokens) -> $($sc.tokens) tokens, +$($sc.delta_chars) chars)"
                })
            }
        }
        else {
            if ($sc.chars -ge $MinSectionGrowthChars) {
                [void]$flags.Add([ordered]@{
                    kind    = 'section-added'
                    scope   = $sc.artifact
                    message = "$($sc.artifact) section `"$($sc.section)`" is newly added (+$($sc.tokens) tokens, $($sc.chars) chars)"
                })
            }
        }
    }
}

# Threshold breach flags
foreach ($art in $artifacts) {
    if (-not $art.exists) { continue }
    if ($art.threshold_bytes -gt 0 -and $art.bytes -gt $art.threshold_bytes) {
        [void]$flags.Add([ordered]@{
            kind    = 'threshold'
            scope   = $art.id
            message = "$($art.id) is $($art.bytes) bytes > threshold $($art.threshold_bytes) bytes"
        })
    }
    if ($art.threshold_tokens -gt 0 -and $art.tokens -gt $art.threshold_tokens) {
        [void]$flags.Add([ordered]@{
            kind    = 'threshold'
            scope   = $art.id
            message = "$($art.id) is $($art.tokens) tokens > threshold $($art.threshold_tokens) tokens"
        })
    }
}
if ($totals.always_loaded_tokens -gt $MaxAlwaysLoadedTokens) {
    [void]$flags.Add([ordered]@{
        kind    = 'threshold'
        scope   = 'total'
        message = "always-loaded total is $($totals.always_loaded_tokens) tokens > threshold $MaxAlwaysLoadedTokens tokens"
    })
}

# ---------------------------------------------------------------------------
# Offload candidates per T522 trigger table
# ---------------------------------------------------------------------------
$candidates = New-Object System.Collections.ArrayList
foreach ($art in $alwaysLoaded) {
    if (-not $art.exists) { continue }
    if ($art.kind -ne 'agents') { continue }
    $txt = [System.IO.File]::ReadAllText($art.path)
    $secs = @(Get-MarkdownSections -Text $txt)
    $prevArt = $null
    if ($null -ne $prev) { $prevArt = Get-ArtifactById -Artifacts $prev.Snapshot.artifacts -Id $art.id }
    $prevMap = Get-SectionMetricsMap -Artifact $prevArt
    foreach ($sec in $secs) {
        $title = [string]$sec.title
        if ($title -match '(?i)hard invariant') { continue }
        if ($title -match '(?i)trigger') { continue }
        if ($title -match '(?i)^(loop|minimal loop)$') { continue }
        if ($sec.chars -lt $OffloadMinChars) { continue }
        $events = New-Object System.Collections.ArrayList
        $targets = New-Object System.Collections.ArrayList
        foreach ($tr in $triggerTable) {
            if ($sec.text -match $tr.Pattern) {
                if (-not $events.Contains($tr.Event)) { [void]$events.Add($tr.Event) }
                if (-not $targets.Contains($tr.Target)) { [void]$targets.Add($tr.Target) }
            }
        }
        if ($events.Count -eq 0) { continue }
        $newOrGrown = $false
        $deltaTokens = 0
        if ($null -ne $prev) {
            if (-not $prevMap.ContainsKey($title)) {
                $newOrGrown = $true
                $deltaTokens = [long]$sec.tokens
            }
            else {
                $deltaTokens = [long]$sec.tokens - [long]$prevMap[$title].tokens
                if ($deltaTokens -gt 0) { $newOrGrown = $true }
            }
        }
        [void]$candidates.Add([ordered]@{
            artifact     = $art.id
            file         = $art.display_path
            section      = $title
            chars        = [long]$sec.chars
            tokens       = [long]$sec.tokens
            events       = ($events -join ', ')
            target       = ($targets -join '; ')
            new_or_grown = $newOrGrown
            delta_tokens = $deltaTokens
        })
    }
}
$sortedCandidates = @($candidates | Sort-Object { $_.tokens } -Descending)

# ---------------------------------------------------------------------------
# Verdict + snapshot
# ---------------------------------------------------------------------------
$verdict = 'OK'
if ($flags.Count -gt 0) { $verdict = 'FLAGGED' }
elseif ($null -eq $prev) { $verdict = 'BASELINE' }

$snapshot = [ordered]@{
    schema      = 1
    date        = $auditDate
    generated_at = $generatedAt
    project     = $projectFull
    method      = 'chars/4 rounded'
    verdict     = $verdict
    thresholds  = [ordered]@{
        growth_pct              = $GrowthThresholdPct
        max_agents_bytes        = $MaxAgentsBytes
        max_skill_index_bytes   = $MaxSkillIndexBytes
        max_always_loaded_tokens = $MaxAlwaysLoadedTokens
        max_event_chunk_tokens  = $MaxEventChunkTokens
        offload_min_chars       = $OffloadMinChars
        min_section_growth_chars = $MinSectionGrowthChars
    }
    previous_report = if ($null -ne $prev) { $prev.Path } else { $null }
    totals      = $totals
    artifacts   = @($artifacts)
    flags       = @($flags)
    offload_candidates = @($sortedCandidates)
    section_changes = @($sectionChanges)
}

# ---------------------------------------------------------------------------
# Render markdown report
# ---------------------------------------------------------------------------
$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine("# Always-loaded instruction token audit - $auditDate")
[void]$md.AppendLine('')
[void]$md.AppendLine("Generated: $generatedAt (UTC) - Project: ``$projectFull``")
[void]$md.AppendLine('Method: token estimate = round(chars / 4) (same heuristic as T522 baseline). Read-only: no live-config writes, no model calls, no network.')
[void]$md.AppendLine('')
[void]$md.AppendLine("## Verdict: **$verdict**")
[void]$md.AppendLine('')
if ($null -ne $prev) {
    [void]$md.AppendLine("Trend vs previous report ``$($prev.Date)`` (``$($prev.Path)``).")
} else {
    [void]$md.AppendLine('No previous dated report found in the output directory: this run establishes the baseline.')
}
[void]$md.AppendLine("Flags: **$($flags.Count)**; offload candidates: **$($sortedCandidates.Count)**.")
[void]$md.AppendLine('')

[void]$md.AppendLine('## Totals')
[void]$md.AppendLine('')
[void]$md.AppendLine('| Metric | Tokens | Bytes | Previous | Delta |')
[void]$md.AppendLine('|---|---:|---:|---:|---|')
$prevTotals = $null
if ($null -ne $prev) { $prevTotals = $prev.Snapshot.totals }

function Add-TotalRow {
    param($Builder, [string]$Label, [long]$Value, [string]$BytesCell, [long]$PrevValue, [bool]$HasPrev)
    $prevCell = '-'; $deltaCell = '-'
    if ($HasPrev) {
        $prevCell = "$PrevValue"
        $d = $Value - $PrevValue
        if ($PrevValue -gt 0) {
            $p = [math]::Round(($d / [double]$PrevValue) * 100, 1)
            $deltaCell = "$('{0:+0.0;-0.0;0.0}' -f $p)% ($('{0:+0;-0;0}' -f $d))"
        } else {
            $deltaCell = "$('{0:+0;-0;0}' -f $d)"
        }
    }
    [void]$Builder.AppendLine("| $Label | $Value | $BytesCell | $prevCell | $deltaCell |")
}

$hasPrevTotals = ($null -ne $prevTotals)
Add-TotalRow -Builder $md -Label 'Always-loaded total' -Value $totals.always_loaded_tokens -BytesCell "$($totals.always_loaded_bytes)" -PrevValue $(if($hasPrevTotals){[long]$prevTotals.always_loaded_tokens}else{0}) -HasPrev $hasPrevTotals
Add-TotalRow -Builder $md -Label 'Resident AGENTS.md files' -Value $totals.resident_agents_tokens -BytesCell '' -PrevValue $(if($hasPrevTotals){[long]$prevTotals.resident_agents_tokens}else{0}) -HasPrev $hasPrevTotals
Add-TotalRow -Builder $md -Label 'harness-rules SKILL.md index' -Value $totals.skill_index_tokens -BytesCell '' -PrevValue $(if($hasPrevTotals){[long]$prevTotals.skill_index_tokens}else{0}) -HasPrev $hasPrevTotals
Add-TotalRow -Builder $md -Label 'Event chunks (on-demand)' -Value $totals.event_chunks_tokens -BytesCell '' -PrevValue $(if($hasPrevTotals){[long]$prevTotals.event_chunks_tokens}else{0}) -HasPrev $hasPrevTotals
Add-TotalRow -Builder $md -Label 'Referenced docs (on-demand)' -Value $totals.on_demand_docs_tokens -BytesCell '' -PrevValue $(if($hasPrevTotals){[long]$prevTotals.on_demand_docs_tokens}else{0}) -HasPrev $hasPrevTotals
[void]$md.AppendLine('')

[void]$md.AppendLine('## Always-loaded artifacts')
[void]$md.AppendLine('')
[void]$md.AppendLine('| Artifact | Group | Path | Bytes | Chars | Tokens | Prev | Delta | Status |')
[void]$md.AppendLine('|---|---|---|---:|---:|---:|---:|---|---|')
foreach ($art in $artifacts) {
    if ($art.group -ne 'always-loaded' -and $art.group -ne 'mirror') { continue }
    $prevCell = '-'; $deltaCell = '-'; $status = 'OK'
    if (-not $art.exists) { $status = 'MISSING' }
    elseif ($null -ne $prev) {
        $pa = Get-ArtifactById -Artifacts $prev.Snapshot.artifacts -Id $art.id
        if ($null -ne $pa) {
            $prevCell = "$([long]$pa.tokens)"
            $d = [long]$art.tokens - [long]$pa.tokens
            if ([long]$pa.tokens -gt 0) {
                $p = [math]::Round(($d / [double]$pa.tokens) * 100, 1)
                $deltaCell = "$('{0:+0.0;-0.0;0.0}' -f $p)% ($('{0:+0;-0;0}' -f $d))"
                if ($p -gt $GrowthThresholdPct) { $status = 'GROWTH' }
            } else {
                $deltaCell = "$('{0:+0;-0;0}' -f $d)"
            }
        } else { $status = 'NEW' }
    } else { $status = 'BASELINE' }
    if ($art.exists) {
        if ($art.threshold_bytes -gt 0 -and $art.bytes -gt $art.threshold_bytes) { $status = 'THRESHOLD' }
        if ($art.threshold_tokens -gt 0 -and $art.tokens -gt $art.threshold_tokens) { $status = 'THRESHOLD' }
    }
    [void]$md.AppendLine("| $($art.id) | $($art.group) | $($art.display_path) | $($art.bytes) | $($art.chars) | $($art.tokens) | $prevCell | $deltaCell | $status |")
}
[void]$md.AppendLine('')

[void]$md.AppendLine('## Event-triggered chunks (skills/harness-rules/events/*.md)')
[void]$md.AppendLine('')
$chunks = @($artifacts | Where-Object { $_.group -eq 'on-demand-chunk' })
if ($chunks.Count -eq 0) {
    [void]$md.AppendLine('No event chunks found.')
} else {
    [void]$md.AppendLine('| Chunk | Bytes | Chars | Tokens | Threshold | Status |')
    [void]$md.AppendLine('|---|---:|---:|---:|---:|---|')
    foreach ($c in $chunks) {
        $cStatus = 'OK'
        if (-not $c.exists) { $cStatus = 'MISSING' }
        elseif ($c.threshold_tokens -gt 0 -and $c.tokens -gt $c.threshold_tokens) { $cStatus = 'THRESHOLD' }
        [void]$md.AppendLine("| $($c.label) | $($c.bytes) | $($c.chars) | $($c.tokens) | $($c.threshold_tokens) | $cStatus |")
    }
    [void]$md.AppendLine("| **Total (all chunks, on-demand)** |  |  | **$($totals.event_chunks_tokens)** |  |  |")
}
[void]$md.AppendLine('')

[void]$md.AppendLine('## Referenced on-demand docs (not always-loaded)')
[void]$md.AppendLine('')
$docs = @($artifacts | Where-Object { $_.group -eq 'on-demand-doc' })
if ($docs.Count -eq 0) {
    [void]$md.AppendLine('No referenced docs found.')
} else {
    [void]$md.AppendLine('| Doc | Bytes | Tokens | Status |')
    [void]$md.AppendLine('|---|---:|---:|---|')
    foreach ($d in $docs) {
        $dStatus = if ($d.exists) { 'OK' } else { 'MISSING' }
        $dB = if ($d.exists) { "$($d.bytes)" } else { '-' }
        $dT = if ($d.exists) { "$($d.tokens)" } else { '-' }
        [void]$md.AppendLine("| $($d.label) | $dB | $dT | $dStatus |")
    }
    [void]$md.AppendLine("| **Total (existing docs)** |  | **$($totals.on_demand_docs_tokens)** |  |")
}
[void]$md.AppendLine('')

[void]$md.AppendLine('## Flags')
[void]$md.AppendLine('')
if ($flags.Count -eq 0) {
    [void]$md.AppendLine('- none (no growth above threshold, no threshold breach)')
} else {
    foreach ($f in $flags) {
        [void]$md.AppendLine("- [$($f.kind)] $($f.message)")
    }
}
[void]$md.AppendLine('')

[void]$md.AppendLine('## Offload candidates (T522 / #680 trigger table)')
[void]$md.AppendLine('')
if ($sortedCandidates.Count -eq 0) {
    [void]$md.AppendLine('- none (no long always-loaded section matched an event trigger)')
} else {
    [void]$md.AppendLine('Long always-loaded sections that match an event trigger belong in the named on-demand chunk/doc. Advisory only: any rules change is a repo PR with G7 owner review; never edit live config.')
    [void]$md.AppendLine('')
    foreach ($c in $sortedCandidates) {
        $deltaNote = ''
        if ($null -ne $prev) {
            if ($c.new_or_grown) { $deltaNote = "new/grown (+$($c.delta_tokens) tokens)" }
            else { $deltaNote = 'unchanged' }
        }
        [void]$md.AppendLine("- **$($c.file)** section `"$($c.section)`" ($($c.tokens) tokens, $deltaNote) -> $($c.events): load ``$($c.target)``")
    }
}
[void]$md.AppendLine('')
[void]$md.AppendLine('Thresholds: growth > ' + $GrowthThresholdPct + '%; AGENTS.md > ' + $MaxAgentsBytes + ' bytes; SKILL.md > ' + $MaxSkillIndexBytes + ' bytes; always-loaded total > ' + $MaxAlwaysLoadedTokens + ' tokens; event chunk > ' + $MaxEventChunkTokens + ' tokens.')
[void]$md.AppendLine('')
[void]$md.AppendLine('<!-- token-audit-data-start -->')
[void]$md.AppendLine('```json')
[void]$md.AppendLine(($snapshot | ConvertTo-Json -Depth 12))
[void]$md.AppendLine('```')
[void]$md.AppendLine('<!-- token-audit-data-end -->')

$reportText = $md.ToString()
$reportPath = Join-Path $outFull ($auditDate + '.md')

if (-not $DryRun) {
    if (-not (Test-Path -LiteralPath $outFull -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $outFull | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($reportPath, $reportText, $utf8NoBom)
}

# --- Durable advisory -> actionable records (T1020/#992) ---------------------
# Every raised flag becomes one open entry in the T1140 advisory ledger so it
# is never silently unconsumed; the ledger dedupes by (tool, payload_hash) and
# tools/advisory-action-guard.ps1 fails overdue open entries. -DryRun is
# side-effect-free (CI runs the audit with -DryRun).
$advisoryResults = @()
$advisoryFailures = 0
if (-not $DryRun -and $flags.Count -gt 0) {
    $ledgerScript = Join-Path $PSScriptRoot 'advisory-ledger.ps1'
    if (-not (Test-Path -LiteralPath $ledgerScript -PathType Leaf)) {
        Write-Output "ERROR: advisory-ledger.ps1 not found at $ledgerScript; raised flags cannot be recorded"
        exit 2
    }
    foreach ($f in $flags) {
        $payloadHash = Get-FlagPayloadHash -Kind ([string]$f.kind) -Message ([string]$f.message)
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $raw = (& $ledgerScript -Verb record -Root $projectFull -Tool 'rules-token-audit' -PayloadHash $payloadHash -TtlHours 24 -Json 2>&1 | Out-String)
            $code = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = $prevEap }
        $parsed = $null
        try { $parsed = ($raw | ConvertFrom-Json) } catch { $parsed = $null }
        if ($code -ne 0 -or $null -eq $parsed -or [string]::IsNullOrWhiteSpace([string]$parsed.id)) {
            $advisoryFailures++
            $errText = "ERROR: advisory-ledger record failed (exit=$code) for flag [$($f.kind)] $($f.message)"
            if ($Json) { Write-Host $errText } else { Write-Output $errText }
            continue
        }
        $advisoryResults += [pscustomobject]@{ id = [string]$parsed.id; verdict = [string]$parsed.verdict }
    }
}

if ($Json) {
    Write-Output ($snapshot | ConvertTo-Json -Depth 12)
}
else {
    $line = "[$verdict] rules-token-audit ${auditDate}: always-loaded=$($totals.always_loaded_tokens) tokens; flags=$($flags.Count); offload-candidates=$($sortedCandidates.Count)"
    if ($DryRun) { $line += ' (dry-run: no report written)' }
    else { $line += " -> $reportPath" }
    Write-Output $line
    foreach ($f in $flags) { Write-Output "  [$($f.kind)] $($f.message)" }
    foreach ($a in $advisoryResults) { Write-Output "  advisory: $($a.id) ($($a.verdict))" }
}

if ($advisoryFailures -gt 0) { exit 2 }
if ($flags.Count -gt 0) { exit 1 }
exit 0
