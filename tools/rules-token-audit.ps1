#Requires -Version 5.1
<#
.SYNOPSIS
  Zero-model-token audit of always-loaded harness instruction context (T523 / #682).

.DESCRIPTION
  Measures live/repo AGENTS.md and harness-rules skill (index + events/*.md) sizes,
  estimates tokens (chars/4 heuristic), writes a dated Markdown report + JSON sidecar
  under .harness/evidence/token-audit/, compares against the previous report, flags
  >ThresholdPct growth or MaxAlwaysLoadedTokens breach, and lists offload candidates.

  READ-ONLY: no model calls, no live-config writes, no automation create/delete.

.PARAMETER ProjectRoot
  Repo root (default: parent of this script's directory).

.PARAMETER OutDir
  Report directory (default: <ProjectRoot>\.harness\evidence\token-audit).

.PARAMETER DryRun
  Compute and print the report; do not write files.

.PARAMETER Date
  Report date (yyyy-MM-dd). Default: today (UTC).

.PARAMETER ThresholdPct
  Growth percent that triggers a regression flag (default: 10).

.PARAMETER MaxAlwaysLoadedTokens
  Absolute token ceiling for the always-loaded set (live AGENTS.md). 0 disables.

.PARAMETER OffloadCandidateTokens
  Sections >= this est. token count are listed as offload candidates (default: 800).

.PARAMETER LiveAgentsPath
  Path to deployed always-loaded AGENTS.md.

.PARAMETER RepoAgentsPath
  Path to repo canonical AGENTS.md.

.PARAMETER RepoSkillRoot
  Path to repo harness-rules skill root.

.PARAMETER LiveSkillRoot
  Path to live harness-rules skill root.
#>
[CmdletBinding()]
param(
  [string]$ProjectRoot = '',
  [string]$OutDir = '',
  [switch]$DryRun,
  [string]$Date = '',
  [int]$ThresholdPct = 10,
  [int]$MaxAlwaysLoadedTokens = 4000,
  [int]$OffloadCandidateTokens = 800,
  [string]$LiveAgentsPath = 'C:\Users\Blu\.config\opencode\AGENTS.md',
  [string]$RepoAgentsPath = '',
  [string]$RepoSkillRoot = '',
  [string]$LiveSkillRoot = 'C:\Users\Blu\.config\opencode\skills\harness-rules'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Resolve-Abs([string]$Path) {
  if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
  return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

if ([string]::IsNullOrWhiteSpace($ProjectRoot)) {
  $ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
} else {
  $ProjectRoot = Resolve-Abs $ProjectRoot
}
if ([string]::IsNullOrWhiteSpace($OutDir)) { $OutDir = Join-Path $ProjectRoot '.harness/evidence/token-audit' }
else { $OutDir = Resolve-Abs $OutDir }
if ([string]::IsNullOrWhiteSpace($RepoAgentsPath)) { $RepoAgentsPath = Join-Path $ProjectRoot 'config/AGENTS.md' }
else { $RepoAgentsPath = Resolve-Abs $RepoAgentsPath }
if ([string]::IsNullOrWhiteSpace($RepoSkillRoot)) { $RepoSkillRoot = Join-Path $ProjectRoot 'skills/harness-rules' }
else { $RepoSkillRoot = Resolve-Abs $RepoSkillRoot }
$LiveAgentsPath = Resolve-Abs $LiveAgentsPath
$LiveSkillRoot = Resolve-Abs $LiveSkillRoot
if ([string]::IsNullOrWhiteSpace($Date)) { $Date = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd') }

function Get-TokenEstimate([int]$CharCount) {
  if ($CharCount -le 0) { return 0 }
  return [int][Math]::Ceiling($CharCount / 4.0)
}

function Get-FileMetric([string]$Path, [string]$Label, [string]$Category) {
  $exists = Test-Path -LiteralPath $Path -PathType Leaf
  $bytes = 0; $chars = 0; $lines = 0; $sha256 = ''
  if ($exists) {
    $item = Get-Item -LiteralPath $Path
    $bytes = [int]$item.Length
    $text = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    if ($null -eq $text) { $text = '' }
    $chars = $text.Length
    # Normalize line count: 0 for empty, else count lines
    if ($chars -eq 0) { $lines = 0 } else { $lines = @(Get-Content -LiteralPath $Path).Count }
    $sha256 = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
  }
  return [pscustomobject]@{
    label     = $Label
    category  = $Category
    path      = $Path
    exists    = $exists
    bytes     = $bytes
    chars     = $chars
    lines     = $lines
    estTokens = Get-TokenEstimate -CharCount $chars
    sha256    = $sha256
  }
}

function Get-DirMdMetrics([string]$Root, [string]$LabelPrefix, [string]$Category) {
  if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return }
  $files = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.md' | Sort-Object FullName)
  foreach ($f in $files) {
    $rel = $f.FullName.Substring($Root.Length).TrimStart('\','/')
    Get-FileMetric -Path $f.FullName -Label "$LabelPrefix/$rel" -Category $Category
  }
}

$metrics = @()
# Always-loaded (deployed)
$metrics += Get-FileMetric -Path $LiveAgentsPath -Label 'live/AGENTS.md' -Category 'always-loaded'
# Repo canonical / reference
$metrics += Get-FileMetric -Path $RepoAgentsPath -Label 'repo/config/AGENTS.md' -Category 'repo-canonical'
# Harness-rules skill (repo split = canonical)
$metrics += Get-FileMetric -Path (Join-Path $RepoSkillRoot 'SKILL.md') -Label 'repo/harness-rules/SKILL.md' -Category 'repo-skill-index'
$metrics += @(Get-DirMdMetrics -Root (Join-Path $RepoSkillRoot 'events') -LabelPrefix 'repo/harness-rules/events' -Category 'repo-skill-event')
# Harness-rules skill (live deployed copy)
$metrics += Get-FileMetric -Path (Join-Path $LiveSkillRoot 'SKILL.md') -Label 'live/harness-rules/SKILL.md' -Category 'live-skill-index'
$metrics += @(Get-DirMdMetrics -Root (Join-Path $LiveSkillRoot 'events') -LabelPrefix 'live/harness-rules/events' -Category 'live-skill-event')

function Sum-Tokens([object[]]$Items) {
  $arr = @($Items | Where-Object { $null -ne $_ })
  if ($arr.Count -eq 0) { return 0 }
  $m = $arr | Measure-Object -Property estTokens -Sum
  if ($null -eq $m -or $null -eq $m.Sum) { return 0 }
  return [int]$m.Sum
}

# Totals
$alwaysLoadedTokens = Sum-Tokens ($metrics | Where-Object { $_.category -eq 'always-loaded' -and $_.exists })
$repoSkillTokens = Sum-Tokens ($metrics | Where-Object { $_.category -like 'repo-skill-*' -and $_.exists })
$liveSkillTokens = Sum-Tokens ($metrics | Where-Object { $_.category -like 'live-skill-*' -and $_.exists })
$repoCanonicalTokens = Sum-Tokens ($metrics | Where-Object { $_.category -eq 'repo-canonical' -and $_.exists })
$grandTokens = Sum-Tokens ($metrics | Where-Object { $_.exists })

# Previous report (JSON sidecar)
$prev = $null
$prevPath = ''
if (Test-Path -LiteralPath $OutDir -PathType Container) {
  $prevJson = Get-ChildItem -LiteralPath $OutDir -File -Filter '*.json' |
    Where-Object { $_.BaseName -lt $Date -and $_.BaseName -match '^\d{4}-\d{2}-\d{2}$' } |
    Sort-Object Name -Descending | Select-Object -First 1
  if ($prevJson) {
    $prevPath = $prevJson.FullName
    try { $prev = Get-Content -LiteralPath $prevJson.FullName -Raw | ConvertFrom-Json } catch { $prev = $null }
  }
}

function Get-PrevToken([object]$PrevObj, [string]$Label) {
  if ($null -eq $PrevObj) { return $null }
  $prevMetrics = $null
  if ($PrevObj.PSObject.Properties['metrics']) { $prevMetrics = $PrevObj.metrics }
  if ($null -eq $prevMetrics) { return $null }
  $m = @($prevMetrics | Where-Object { $_.label -eq $Label })
  if ($m.Count -eq 0) { return $null }
  if ($null -eq $m[0].PSObject.Properties['estTokens']) { return $null }
  return [int]$m[0].estTokens
}

# Flags
$flags = @()
# initialize trend fields for all metrics (including missing) for StrictMode-safe access
foreach ($m in $metrics) {
  $m | Add-Member -NotePropertyName prevTokens -NotePropertyValue $null -Force
  $m | Add-Member -NotePropertyName deltaTokens -NotePropertyValue $null -Force
  $m | Add-Member -NotePropertyName deltaPct -NotePropertyValue $null -Force
}
foreach ($m in $metrics | Where-Object { $_.exists }) {
  $prevTok = Get-PrevToken -PrevObj $prev -Label $m.label
  if ($null -ne $prevTok -and $prevTok -gt 0) {
    $pct = [math]::Round((($m.estTokens - $prevTok) / $prevTok) * 100, 1)
    $m.prevTokens = $prevTok
    $m.deltaTokens = ($m.estTokens - $prevTok)
    $m.deltaPct = $pct
    if ($pct -gt $ThresholdPct) {
      $flags += ("GROWTH +{0}% ({1} -> {2} est. tokens): {3}" -f $pct, $prevTok, $m.estTokens, $m.label)
    }
  }
}
if ($MaxAlwaysLoadedTokens -gt 0 -and $alwaysLoadedTokens -gt $MaxAlwaysLoadedTokens) {
  $flags += ("THRESHOLD BREACH: always-loaded set = {0} est. tokens > MaxAlwaysLoadedTokens {1} (section: live/AGENTS.md)" -f $alwaysLoadedTokens, $MaxAlwaysLoadedTokens)
}

# Offload candidates
$candidates = @()
foreach ($m in $metrics | Where-Object { $_.exists -and $_.estTokens -ge $OffloadCandidateTokens }) {
  $reason = 'large section'
  if ($m.category -eq 'always-loaded') { $reason = 'always-loaded; consider moving event-specific detail to on-demand skill/doc' }
  elseif ($m.category -eq 'live-skill-index') { $reason = 'live skill index large; prefer split index + events/*.md chunks' }
  elseif ($m.category -eq 'repo-skill-index') { $reason = 'skill index large; keep index lean, move detail to events/*.md' }
  elseif ($m.category -eq 'repo-canonical') { $reason = 'repo canonical AGENTS.md large; keep lean, offload event chains' }
  $candidates += [pscustomobject]@{ label = $m.label; estTokens = $m.estTokens; reason = $reason }
}

# Build report
$sb = [System.Text.StringBuilder]::new()
[void]$sb.AppendLine("# Harness rules token-cost audit (T523 / #682)")
[void]$sb.AppendLine("")
[void]$sb.AppendLine("- Date (UTC): $Date")
[void]$sb.AppendLine("- Method: deterministic char/4 token estimate (ceil). No model calls. Read-only measurement.")
[void]$sb.AppendLine("- ThresholdPct: $ThresholdPct%")
[void]$sb.AppendLine("- MaxAlwaysLoadedTokens: $MaxAlwaysLoadedTokens")
[void]$sb.AppendLine("- OffloadCandidateTokens: $OffloadCandidateTokens")
[void]$sb.AppendLine("- Previous report: $(if ($prevPath) { (Split-Path $prevPath -Leaf) } else { '(none)' })")
[void]$sb.AppendLine("")
[void]$sb.AppendLine("## Totals")
[void]$sb.AppendLine("")
[void]$sb.AppendLine("| Set | Est. tokens |")
[void]$sb.AppendLine("|---|---:|")
[void]$sb.AppendLine("| Always-loaded (live AGENTS.md) | $alwaysLoadedTokens |")
[void]$sb.AppendLine("| Repo canonical AGENTS.md | $repoCanonicalTokens |")
[void]$sb.AppendLine("| Repo harness-rules (index + events) | $repoSkillTokens |")
[void]$sb.AppendLine("| Live harness-rules (index + events) | $liveSkillTokens |")
[void]$sb.AppendLine("| Grand measured total | $grandTokens |")
[void]$sb.AppendLine("")
[void]$sb.AppendLine("## Sections")
[void]$sb.AppendLine("")
[void]$sb.AppendLine("| Label | Category | Exists | Bytes | Chars | Lines | Est. tokens | Prev | Delta | Delta % |")
[void]$sb.AppendLine("|---|---|:---:|---:|---:|---:|---:|---:|---:|---:|")
foreach ($m in $metrics) {
  $existsStr = if ($m.exists) { 'yes' } else { 'no' }
  $prevStr = if ($null -ne $m.prevTokens) { [string]$m.prevTokens } else { '-' }
  $deltaStr = if ($null -ne $m.deltaTokens) { '{0:+#;-#;0}' -f [int]$m.deltaTokens } else { '-' }
  $pctStr = if ($null -ne $m.deltaPct) { ('{0:+0.0;-0.0;0.0}%' -f [double]$m.deltaPct) } else { '-' }
  [void]$sb.AppendLine("| $($m.label) | $($m.category) | $existsStr | $($m.bytes) | $($m.chars) | $($m.lines) | $($m.estTokens) | $prevStr | $deltaStr | $pctStr |")
}
[void]$sb.AppendLine("")
[void]$sb.AppendLine("## Regression flags")
[void]$sb.AppendLine("")
if ($flags.Count -eq 0) {
  [void]$sb.AppendLine("- None.")
} else {
  foreach ($f in $flags) { [void]$sb.AppendLine("- $f") }
}
[void]$sb.AppendLine("")
[void]$sb.AppendLine("## Offload candidates")
[void]$sb.AppendLine("")
if ($candidates.Count -eq 0) {
  [void]$sb.AppendLine("- None (no section >= $OffloadCandidateTokens est. tokens).")
} else {
  [void]$sb.AppendLine("| Label | Est. tokens | Reason |")
  [void]$sb.AppendLine("|---|---:|---|")
  foreach ($c in $candidates) { [void]$sb.AppendLine("| $($c.label) | $($c.estTokens) | $($c.reason) |") }
}
[void]$sb.AppendLine("")
[void]$sb.AppendLine("## Notes")
[void]$sb.AppendLine("")
[void]$sb.AppendLine("- Live AGENTS.md is the deployed always-loaded instruction file; repo config/AGENTS.md is the canonical source.")
[void]$sb.AppendLine("- Harness-rules skill is on-demand (loaded when trigger table matches); measured here for cost trend.")
[void]$sb.AppendLine("- Any proposed rules change must go through issue/PR with G7 owner review. This audit never edits live config.")
[void]$sb.AppendLine("- Cross-ref: #680 (T522 offload), #682 (T523 daily audit).")

$report = $sb.ToString()

$sidecar = [ordered]@{
  date                    = $Date
  method                  = 'chars/4 ceil'
  thresholdPct            = $ThresholdPct
  maxAlwaysLoadedTokens   = $MaxAlwaysLoadedTokens
  offloadCandidateTokens  = $OffloadCandidateTokens
  previousReport          = if ($prevPath) { Split-Path $prevPath -Leaf } else { $null }
  totals                  = [ordered]@{
    alwaysLoadedTokens  = $alwaysLoadedTokens
    repoCanonicalTokens = $repoCanonicalTokens
    repoSkillTokens     = $repoSkillTokens
    liveSkillTokens     = $liveSkillTokens
    grandTokens         = $grandTokens
  }
  flags                   = @($flags)
  candidates              = @($candidates | ForEach-Object { [ordered]@{ label = $_.label; estTokens = $_.estTokens; reason = $_.reason } })
  metrics                 = @($metrics | ForEach-Object {
    [ordered]@{
      label       = $_.label
      category    = $_.category
      path        = $_.path
      exists      = $_.exists
      bytes       = $_.bytes
      chars       = $_.chars
      lines       = $_.lines
      estTokens   = $_.estTokens
      sha256      = $_.sha256
      prevTokens  = $_.prevTokens
      deltaTokens = $_.deltaTokens
      deltaPct    = $_.deltaPct
    }
  })
}

$result = [pscustomobject]@{
  date       = $Date
  outDir     = $OutDir
  dryRun     = [bool]$DryRun
  reportPath = (Join-Path $OutDir "$Date.md")
  jsonPath   = (Join-Path $OutDir "$Date.json")
  flags      = @($flags)
  totals     = $sidecar.totals
  metrics    = $metrics
}

if ($DryRun) {
  Write-Host "DRY-RUN: would write $($result.reportPath)"
  Write-Host "DRY-RUN: would write $($result.jsonPath)"
  Write-Host ""
  Write-Host $report
} else {
  if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) {
    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
  }
  $report | Set-Content -LiteralPath $result.reportPath -Encoding UTF8
  ($sidecar | ConvertTo-Json -Depth 8) | Set-Content -LiteralPath $result.jsonPath -Encoding UTF8
  Write-Host "WROTE: $($result.reportPath)"
  Write-Host "WROTE: $($result.jsonPath)"
}

# Summary for cron/log capture
Write-Output "SUMMARY: date=$Date alwaysLoaded=$alwaysLoadedTokens repoSkill=$repoSkillTokens flags=$($flags.Count) candidates=$($candidates.Count) prev=$(if ($prevPath) { Split-Path $prevPath -LeafBase } else { 'none' })"

# Exit non-zero only on script error (flags are reported, not fatal). This keeps cron green while surfacing flags in report.
exit 0








