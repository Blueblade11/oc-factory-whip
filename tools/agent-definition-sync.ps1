#Requires -Version 5.1
<#
.SYNOPSIS
    Read-only drift check for agent definitions: canonical repo artifacts vs the
    live deployed mirror (T417 / issue #524).

.DESCRIPTION
    The canonical rule set is version-controlled in this repository:

        <RepoRoot>/config/AGENTS.md           resident prompt (portable shipped default)
        <RepoRoot>/skills/harness-rules/SKILL.md   full rule reference loaded on demand

    The live deployment is a host mirror:

        <LiveRoot>/AGENTS.md
        <LiveRoot>/skills/harness-rules/SKILL.md

    This tool compares the two and reports drift. It is strictly read-only: it
    never copies, writes or overwrites any file (no auto-overwrite of live config).

    Checks
      resident-cap         live AGENTS.md size <= -MaxResidentBytes (0 disables)
      shipped-portability  shipped AGENTS.md carries no host pins
                           (drive paths, local server URL, provider/model ids)
      rule-markers         each canonical rule marker is present in BOTH rule sets
                           canonical = shipped AGENTS + shipped harness-rules skill
                           live      = live AGENTS    + live harness-rules skill
      agents-diff          normalized line diff live vs shipped AGENTS.md; a
                           live-only line is drift unless it is host-specific or
                           its tokens are covered by the canonical rule set
      skill-parity         normalized line parity shipped vs live harness-rules
                           skill (a line present on one side only is drift, except
                           host-specific live additions)

    Host-specific values (home directory, local server URL, API-key path, repo
    root, remaining drive paths, provider/model ids) are normalized to
    placeholders before comparison, so a legitimate host overlay is not drift.

    The rule-marker list is the "rules must never be silently lost" baseline: it
    is intentionally a small, explicit list of invariants that must exist in the
    canonical set AND in the live prompt/skill. Extend it when a rule becomes
    canonical; never remove an entry to make the check pass.

    Exit codes: 0 = no errors (warnings/infos allowed), 1 = drift/finding,
                2 = usage or IO error.

.EXAMPLE
    pwsh -NoProfile -File tools/agent-definition-sync.ps1 -Check

.EXAMPLE
    pwsh -NoProfile -File tools/agent-definition-sync.ps1 -Check -Json

.EXAMPLE
    pwsh -NoProfile -File tools/agent-definition-sync.ps1 -Check `
        -RepoRoot D:\oc-factory-whip -LiveRoot "$env:USERPROFILE\.config\opencode"

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7. Read-only.
#>
[CmdletBinding()]
param(
    # Accepted for CLI compatibility with the documented invocation; checking is
    # the tool's only action, so it runs with or without this switch.
    [switch]$Check,
    [string]$RepoRoot,
    [string]$LiveRoot,
    [int]$MaxResidentBytes = 6000,
    [double]$CoverageThreshold = 0.6,
    [int]$MaxDiffLines = 10,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Rule markers: invariants that must exist in the canonical rule set and in
# the live rule set. Advisory markers are reported as warnings while the
# canonical set is still being completed (see docs/workflow/agent-definition-sync.md).
# ---------------------------------------------------------------------------
$script:RuleMarkers = @(
    @{ Id = 'R-SERVER-SAFETY';      Pattern = 'never terminate\s+basalt-ada|never stop, disable|never stop/disable'; Advisory = $false },
    @{ Id = 'R-STOP-ALL';           Pattern = 'stop-all';                                                           Advisory = $false },
    @{ Id = 'R-SHIFT-LEFT';         Pattern = 'shift-left';                                                         Advisory = $false },
    @{ Id = 'R-DISPATCH-GATE';      Pattern = 'dispatch-gate';                                                      Advisory = $false },
    @{ Id = 'R-MODEL-SELECT';       Pattern = 'worker-model-select';                                                Advisory = $false },
    @{ Id = 'R-VERIFY-INDEPENDENT'; Pattern = 'independent\s+`?verifier|never fixes code|no self-verify';            Advisory = $false },
    @{ Id = 'R-MERGE-GATES';        Pattern = 'g1-g8|g1\s*.\s*g8';                                                  Advisory = $false },
    @{ Id = 'R-MERGE-ADMISSION';    Pattern = 'merge-admission';                                                    Advisory = $true  },
    @{ Id = 'R-PR-MERGE-API';       Pattern = 'pr merge api|merge api only|pulls/\{?n\}?/merge';                     Advisory = $false },
    @{ Id = 'R-OWNER-DECISIONS';    Pattern = 'owner decision';                                                     Advisory = $false },
    @{ Id = 'R-HARNESS-RULES';      Pattern = 'harness-rules';                                                      Advisory = $false },
    @{ Id = 'R-WORKTREE-ISOLATION'; Pattern = 'worktree';                                                           Advisory = $false },
    @{ Id = 'R-ISSUE-FIRST';        Pattern = 'issue[ -]first';                                                     Advisory = $false },
    @{ Id = 'R-CREDENTIAL-SAFE';    Pattern = 'credential';                                                         Advisory = $false },
    @{ Id = 'R-BOARD-STATE';        Pattern = 'tasks\.json';                                                        Advisory = $false },
    @{ Id = 'R-VERIFICATION-STAGES'; Pattern = 'stages 1-6|stage[s]? 1.6|verification stage';                       Advisory = $false }
)

$script:StopWords = @(
    'the', 'and', 'or', 'a', 'an', 'to', 'of', 'in', 'on', 'for', 'is', 'are',
    'be', 'it', 'its', 'this', 'that', 'with', 'as', 'at', 'by', 'from', 'not',
    'no', 'never', 'every', 'any', 'all', 'only', 'via', 'per', 'into', 'when',
    'then', 'than', 'must', 'may', 'can', 'should', 'will', 'has', 'have', 'had',
    'was', 'were', 'one', 'two', 'use', 'used', 'using', 'run', 'runs', 'also',
    'each', 'other', 'more', 'most', 'such', 'which', 'who', 'what', 'where',
    'why', 'how', 'if', 'else', 'but', 'so', 'do', 'does', 'did', 'been', 'being',
    'they', 'them', 'their', 'you', 'your', 'we', 'our', 'he', 'she', 'his',
    'her', 'out', 'up', 'down', 'over', 'under', 'again', 'once', 'here',
    'there', 'both', 'few', 'same', 'too', 'very', 'just', 'now', 'new'
)

$script:Findings = New-Object System.Collections.ArrayList
$script:MarkerResults = New-Object System.Collections.ArrayList
$script:AgentsStats = [ordered]@{}
$script:SkillStats = [ordered]@{}

# ---------------------------------------------------------------------------
# Output / findings helpers
# ---------------------------------------------------------------------------
function Add-Finding {
    param(
        [string]$Code,
        [ValidateSet('error', 'warning', 'info')][string]$Severity,
        [string]$Message,
        [string[]]$Details = @()
    )
    $finding = [ordered]@{
        code     = $Code
        severity = $Severity
        message  = $Message
        details  = @($Details)
    }
    [void]$script:Findings.Add($finding)
    if (-not $Json) {
        $tag = $Severity.ToUpperInvariant()
        Write-Output ("  [{0}] {1}: {2}" -f $tag, $Code, $Message)
        foreach ($d in $Details) { Write-Output ("         {0}" -f $d) }
    }
}

function Write-Pass {
    param([string]$Code, [string]$Message)
    if (-not $Json) { Write-Output ("  [PASS] {0}: {1}" -f $Code, $Message) }
}

function Write-Section {
    param([string]$Title)
    if (-not $Json) { Write-Output ''; Write-Output $Title }
}

function Read-TextFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    return [System.IO.File]::ReadAllText($Path)
}

function Get-FileLength {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return -1 }
    return (Get-Item -LiteralPath $Path).Length
}

function Get-ShortLine {
    param([string]$Line, [int]$Max = 160)
    if ($null -eq $Line) { return '' }
    if ($Line.Length -le $Max) { return $Line }
    return $Line.Substring(0, $Max) + '...'
}

# ---------------------------------------------------------------------------
# Normalization
# ---------------------------------------------------------------------------
function New-HostNormalizerMap {
    param([string]$Repo, [string]$Live)
    $map = New-Object System.Collections.Specialized.OrderedDictionary
    $userHome = $env:USERPROFILE
    if ($Live) {
        $map[[regex]::Escape($Live)] = '<OPENCODE_ROOT>'
        $map[[regex]::Escape(($Live -replace '\\', '/'))] = '<OPENCODE_ROOT>'
    }
    if ($userHome) {
        $keyPath = Join-Path $userHome 'AppData\Local\Basalt-Ada\api-key.txt'
        $map[[regex]::Escape($keyPath)] = '<API_KEY_FILE>'
        $map[[regex]::Escape(($keyPath -replace '\\', '/'))] = '<API_KEY_FILE>'
    }
    if ($Repo) {
        $map[[regex]::Escape($Repo)] = '<REPO_ROOT>'
        $map[[regex]::Escape(($Repo -replace '\\', '/'))] = '<REPO_ROOT>'
    }
    if ($userHome) {
        $map[[regex]::Escape($userHome)] = '<HOME>'
        $map[[regex]::Escape(($userHome -replace '\\', '/'))] = '<HOME>'
    }
    return $map
}

function ConvertTo-NormalizedLine {
    param([string]$Line, $Map)
    $s = $Line.Trim()
    if (-not $s) { return $null }
    foreach ($k in $Map.Keys) {
        $s = [regex]::Replace($s, $k, $Map[$k], [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    }
    $s = $s -replace 'https?://(127\.0\.0\.1|localhost)(:\d+)?', '<LOCAL_SERVER>'
    $s = $s -replace '[A-Za-z]:[\\/][^\s"''`,;)\]]+', '<PATH>'
    $s = $s -replace '\\', '/'
    $s = $s -replace '\s+', ' '
    return $s.ToLowerInvariant()
}

function Get-NormalizedLines {
    param([string]$Text, $Map)
    $lines = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    if ($null -eq $Text) { return $lines }
    foreach ($raw in ($Text -split "`r?`n")) {
        $n = ConvertTo-NormalizedLine -Line $raw -Map $Map
        if ($n -and $seen.Add($n)) { $lines.Add($n) }
    }
    return $lines
}

function New-LineSet {
    param($Lines)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($l in $Lines) { [void]$set.Add([string]$l) }
    return $set
}

function Get-SignificantTokens {
    param([string]$Text)
    $tokens = New-Object System.Collections.Generic.List[string]
    $clean = $Text -replace '<[a-z0-9_]+>', ' '
    foreach ($m in [regex]::Matches($clean.ToLowerInvariant(), '[a-z0-9][a-z0-9_.\-/]*')) {
        $t = $m.Value
        if ($t.Length -gt 2 -and ($script:StopWords -notcontains $t)) { $tokens.Add($t) }
    }
    return $tokens
}

function New-CorpusTokenSet {
    param([string[]]$Texts)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($t in $Texts) {
        if ($null -eq $t) { continue }
        foreach ($tok in (Get-SignificantTokens $t)) { [void]$set.Add($tok) }
    }
    return $set
}

function Get-TokenCoverage {
    param([string]$Line, $CorpusTokens)
    $tokens = @(Get-SignificantTokens $Line)
    if ($tokens.Count -eq 0) { return 1.0 }
    $hit = 0
    foreach ($t in $tokens) { if ($CorpusTokens.Contains($t)) { $hit++ } }
    return ($hit / $tokens.Count)
}

function Test-HostSpecificLine {
    param([string]$NormalizedLine)
    if ($NormalizedLine -match '<(opencode_root|api_key_file|local_server|repo_root|home|path)>') { return $true }
    if ($NormalizedLine -match '\b(basalt|opencode-go|llama-local)/[a-z0-9.\-]+') { return $true }
    return $false
}

# ---------------------------------------------------------------------------
# Resolve paths
# ---------------------------------------------------------------------------
$scriptDir = $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = (Resolve-Path (Join-Path $scriptDir '..')).Path
}
if (-not (Test-Path -LiteralPath $RepoRoot -PathType Container)) {
    Write-Output "agent-definition-sync: ERROR: repo root not found: $RepoRoot"
    exit 2
}
$RepoRoot = (Resolve-Path -LiteralPath $RepoRoot).Path

if ([string]::IsNullOrWhiteSpace($LiveRoot)) {
    if ([string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        Write-Output 'agent-definition-sync: ERROR: USERPROFILE is not set and -LiveRoot was not given'
        exit 2
    }
    $LiveRoot = Join-Path $env:USERPROFILE '.config\opencode'
}
if (-not (Test-Path -LiteralPath $LiveRoot -PathType Container)) {
    Write-Output "agent-definition-sync: ERROR: live root not found: $LiveRoot (pass -LiveRoot)"
    exit 2
}
$LiveRoot = (Resolve-Path -LiteralPath $LiveRoot).Path

$shippedAgentsPath = Join-Path $RepoRoot 'config\AGENTS.md'
$liveAgentsPath = Join-Path $LiveRoot 'AGENTS.md'
$shippedSkillPath = Join-Path $RepoRoot 'skills\harness-rules\SKILL.md'
$liveSkillPath = Join-Path $LiveRoot 'skills\harness-rules\SKILL.md'

if (-not (Test-Path -LiteralPath $shippedAgentsPath -PathType Leaf)) {
    Write-Output "agent-definition-sync: ERROR: shipped AGENTS.md not found: $shippedAgentsPath"
    exit 2
}
if (-not (Test-Path -LiteralPath $liveAgentsPath -PathType Leaf)) {
    Write-Output "agent-definition-sync: ERROR: live AGENTS.md not found: $liveAgentsPath (pass -LiveRoot)"
    exit 2
}

$shippedAgentsText = Read-TextFile $shippedAgentsPath
$liveAgentsText = Read-TextFile $liveAgentsPath
$shippedSkillText = Read-TextFile $shippedSkillPath
$liveSkillText = Read-TextFile $liveSkillPath

$normalizer = New-HostNormalizerMap -Repo $RepoRoot -Live $LiveRoot

if (-not $Json) {
    Write-Output 'agent-definition-sync: READ-ONLY drift check (canonical repo vs live mirror)'
    Write-Output ("  repo root : {0}" -f $RepoRoot)
    Write-Output ("  live root : {0}" -f $LiveRoot)
    Write-Output ("  shipped AGENTS : {0} ({1} bytes)" -f $shippedAgentsPath, (Get-FileLength $shippedAgentsPath))
    Write-Output ("  live AGENTS    : {0} ({1} bytes)" -f $liveAgentsPath, (Get-FileLength $liveAgentsPath))
    Write-Output ("  shipped skill  : {0}" -f $(if ($null -ne $shippedSkillText) { $shippedSkillPath } else { '(missing)' }))
    Write-Output ("  live skill     : {0}" -f $(if ($null -ne $liveSkillText) { $liveSkillPath } else { '(missing)' }))
}

# ---------------------------------------------------------------------------
# C1 - resident prompt size cap (live)
# ---------------------------------------------------------------------------
Write-Section 'Resident prompt'
$liveAgentsBytes = Get-FileLength $liveAgentsPath
if ($MaxResidentBytes -gt 0 -and $liveAgentsBytes -gt $MaxResidentBytes) {
    Add-Finding -Code 'RESIDENT-CAP' -Severity 'error' `
        -Message ("live AGENTS.md is {0} bytes > cap {1}" -f $liveAgentsBytes, $MaxResidentBytes) `
        -Details @('Trim the resident prompt only after moving the rules to the harness-rules skill / docs (see docs/workflow/agent-definition-sync.md).')
}
else {
    Write-Pass -Code 'resident-cap' -Message ("live AGENTS.md {0} bytes <= cap {1}" -f $liveAgentsBytes, $MaxResidentBytes)
}

# ---------------------------------------------------------------------------
# C2 - shipped AGENTS.md portability (no host pins)
# ---------------------------------------------------------------------------
$shippedLines = @(Get-NormalizedLines -Text $shippedAgentsText -Map $normalizer)
$liveLines = @(Get-NormalizedLines -Text $liveAgentsText -Map $normalizer)
$shippedSkillLines = @(Get-NormalizedLines -Text $shippedSkillText -Map $normalizer)
$liveSkillLines = @(Get-NormalizedLines -Text $liveSkillText -Map $normalizer)

$hostPinPatterns = @(
    '[A-Za-z]:[\\/]',
    'https?://(127\.0\.0\.1|localhost)',
    '\b(basalt|opencode-go|llama-local)/[A-Za-z0-9.\-]+'
)
$hostPins = New-Object System.Collections.Generic.List[string]
foreach ($raw in ($shippedAgentsText -split "`r?`n")) {
    foreach ($p in $hostPinPatterns) {
        if ([regex]::IsMatch($raw, $p, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)) {
            $hostPins.Add((Get-ShortLine $raw.Trim()))
            break
        }
    }
}
if ($hostPins.Count -gt 0) {
    Add-Finding -Code 'SHIPPED-HOST-PIN' -Severity 'error' `
        -Message ("shipped config/AGENTS.md contains {0} host-specific line(s); it must stay portable" -f $hostPins.Count) `
        -Details @($hostPins | Select-Object -First $MaxDiffLines)
}
else {
    Write-Pass -Code 'shipped-portability' -Message 'config/AGENTS.md is host-neutral (no drive paths, local URLs or model ids)'
}

# ---------------------------------------------------------------------------
# C3 - rule markers: canonical set vs live set
# ---------------------------------------------------------------------------
Write-Section 'Rule markers (canonical AGENTS+skill vs live AGENTS+skill)'
$canonicalText = ($shippedAgentsText + "`n" + $shippedSkillText)
$liveText = ($liveAgentsText + "`n" + $liveSkillText)
foreach ($marker in $script:RuleMarkers) {
    $inCanonical = [regex]::IsMatch($canonicalText, $marker.Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $inLive = [regex]::IsMatch($liveText, $marker.Pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    [void]$script:MarkerResults.Add([ordered]@{
        id        = $marker.Id
        canonical = $inCanonical
        live      = $inLive
        advisory  = [bool]$marker.Advisory
    })
    if (-not $inLive) {
        Add-Finding -Code 'MARKER-MISSING-LIVE' -Severity 'error' `
            -Message ("{0}: rule is absent from live AGENTS.md AND live harness-rules skill (silent rule loss)" -f $marker.Id) `
            -Details @(("pattern: {0}" -f $marker.Pattern))
    }
    elseif (-not $inCanonical) {
        $sev = $(if ($marker.Advisory) { 'warning' } else { 'error' })
        Add-Finding -Code 'MARKER-MISSING-CANONICAL' -Severity $sev `
            -Message ("{0}: rule exists live but not in the canonical rule set (repo AGENTS.md / harness-rules skill)" -f $marker.Id) `
            -Details @(("pattern: {0}" -f $marker.Pattern))
    }
    else {
        Write-Pass -Code $marker.Id -Message 'present in canonical and live rule sets'
    }
}

# ---------------------------------------------------------------------------
# C4 - normalized AGENTS.md diff
# ---------------------------------------------------------------------------
Write-Section 'Resident AGENTS.md diff (normalized, informational + live drift)'
$shippedSet = New-LineSet $shippedLines
$liveSet = New-LineSet $liveLines
$agentsOnlyShipped = New-Object System.Collections.Generic.List[string]
foreach ($l in $shippedLines) { if (-not $liveSet.Contains($l)) { $agentsOnlyShipped.Add($l) } }
$agentsOnlyLive = New-Object System.Collections.Generic.List[string]
foreach ($l in $liveLines) { if (-not $shippedSet.Contains($l)) { $agentsOnlyLive.Add($l) } }
$common = $shippedLines.Count - $agentsOnlyShipped.Count

$corpusTokens = New-CorpusTokenSet -Texts @(($shippedLines -join "`n"), ($shippedSkillLines -join "`n"))
$hostOnly = 0
$coveredOnly = 0
$driftOnly = New-Object System.Collections.Generic.List[string]
foreach ($l in $agentsOnlyLive) {
    if (Test-HostSpecificLine $l) { $hostOnly++ }
    else {
        $cov = Get-TokenCoverage -Line $l -CorpusTokens $corpusTokens
        if ($cov -ge $CoverageThreshold) { $coveredOnly++ }
        else { $driftOnly.Add($l) }
    }
}
$script:AgentsStats = [ordered]@{
    common       = $common
    liveOnly     = $agentsOnlyLive.Count
    hostOnly     = $hostOnly
    coveredOnly  = $coveredOnly
    drift        = $driftOnly.Count
    shippedOnly  = $agentsOnlyShipped.Count
}
if ($driftOnly.Count -gt 0) {
    Add-Finding -Code 'AGENTS-LIVE-ONLY' -Severity 'error' `
        -Message ("{0} live-only line(s) are neither host-specific nor covered by the canonical rule set" -f $driftOnly.Count) `
        -Details @($driftOnly | Select-Object -First $MaxDiffLines | ForEach-Object { Get-ShortLine $_ })
}
else {
    Write-Pass -Code 'agents-live-coverage' -Message ("all {0} live-only line(s) are host-specific or covered by canonical rules" -f $agentsOnlyLive.Count)
}
if ($agentsOnlyShipped.Count -gt 0) {
    Add-Finding -Code 'AGENTS-SHIPPED-ONLY' -Severity 'warning' `
        -Message ("{0} canonical line(s) are not resident in live AGENTS.md (allowed if the rule lives in the on-demand skill)" -f $agentsOnlyShipped.Count) `
        -Details @($agentsOnlyShipped | Select-Object -First $MaxDiffLines | ForEach-Object { Get-ShortLine $_ })
}
if (-not $Json) {
    Write-Output ("  [INFO] normalized diff: common={0} live-only={1} (host={2}, covered={3}, drift={4}) shipped-only={5}" -f `
        $common, $agentsOnlyLive.Count, $hostOnly, $coveredOnly, $driftOnly.Count, $agentsOnlyShipped.Count)
}

# ---------------------------------------------------------------------------
# C5 - harness-rules skill parity
# ---------------------------------------------------------------------------
Write-Section 'harness-rules skill (canonical repo vs live)'
$script:SkillStats = [ordered]@{ common = 0; liveOnly = 0; shippedOnly = 0; hostOnly = 0 }
if ($null -eq $shippedSkillText) {
    Add-Finding -Code 'SKILL-SHIPPED-MISSING' -Severity 'error' `
        -Message ("canonical harness-rules skill is not versioned in the repo: {0}" -f $shippedSkillPath) `
        -Details @('The skill holds the rules trimmed from the resident prompt; without a repo copy they are not version-controlled.')
}
else {
    Write-Pass -Code 'skill-shipped-present' -Message 'canonical harness-rules skill exists in the repo'
}
if ($null -eq $liveSkillText) {
    Add-Finding -Code 'SKILL-LIVE-MISSING' -Severity 'error' `
        -Message ("live harness-rules skill is missing: {0}" -f $liveSkillPath) `
        -Details @('Deploy the canonical skill; the resident AGENTS.md points at it as the on-demand full rule reference.')
}
else {
    Write-Pass -Code 'skill-live-present' -Message 'live harness-rules skill exists'
}
if ($null -ne $shippedSkillText -and $null -ne $liveSkillText) {
    $skillShippedSet = New-LineSet $shippedSkillLines
    $skillLiveSet = New-LineSet $liveSkillLines
    $skillOnlyShipped = New-Object System.Collections.Generic.List[string]
    foreach ($l in $shippedSkillLines) { if (-not $skillLiveSet.Contains($l)) { $skillOnlyShipped.Add($l) } }
    $skillOnlyLive = New-Object System.Collections.Generic.List[string]
    foreach ($l in $liveSkillLines) { if (-not $skillShippedSet.Contains($l)) { $skillOnlyLive.Add($l) } }
    $skillCommon = $shippedSkillLines.Count - $skillOnlyShipped.Count
    $skillHostOnly = 0
    $skillDriftLive = New-Object System.Collections.Generic.List[string]
    foreach ($l in $skillOnlyLive) {
        if (Test-HostSpecificLine $l) { $skillHostOnly++ } else { $skillDriftLive.Add($l) }
    }
    $script:SkillStats = [ordered]@{
        common      = $skillCommon
        liveOnly    = $skillOnlyLive.Count
        hostOnly    = $skillHostOnly
        shippedOnly = $skillOnlyShipped.Count
    }
    if ($skillOnlyShipped.Count -gt 0) {
        Add-Finding -Code 'SKILL-CANON-ONLY' -Severity 'error' `
            -Message ("{0} canonical skill line(s) are missing from the live skill (canonical rule not deployed)" -f $skillOnlyShipped.Count) `
            -Details @($skillOnlyShipped | Select-Object -First $MaxDiffLines | ForEach-Object { Get-ShortLine $_ })
    }
    if ($skillDriftLive.Count -gt 0) {
        Add-Finding -Code 'SKILL-LIVE-ONLY' -Severity 'error' `
            -Message ("{0} live-only skill line(s) are not version-controlled (sync them back to the repo)" -f $skillDriftLive.Count) `
            -Details @($skillDriftLive | Select-Object -First $MaxDiffLines | ForEach-Object { Get-ShortLine $_ })
    }
    if ($skillOnlyShipped.Count -eq 0 -and $skillDriftLive.Count -eq 0) {
        Write-Pass -Code 'skill-parity' -Message ("skill line parity: common={0} host-only-live={1}" -f $skillCommon, $skillHostOnly)
    }
    elseif (-not $Json) {
        Write-Output ("  [INFO] skill diff: common={0} live-only={1} (host={2}) shipped-only={3}" -f $skillCommon, $skillOnlyLive.Count, $skillHostOnly, $skillOnlyShipped.Count)
    }
}

# ---------------------------------------------------------------------------
# Summary / exit
# ---------------------------------------------------------------------------
$errors = @($script:Findings | Where-Object { $_.severity -eq 'error' }).Count
$warnings = @($script:Findings | Where-Object { $_.severity -eq 'warning' }).Count
$infos = @($script:Findings | Where-Object { $_.severity -eq 'info' }).Count
$exitCode = $(if ($errors -gt 0) { 1 } else { 0 })

if ($Json) {
    $report = [ordered]@{
        tool        = 'agent-definition-sync'
        readOnly    = $true
        ok          = ($errors -eq 0)
        exitCode    = $exitCode
        errors      = $errors
        warnings    = $warnings
        infos       = $infos
        paths       = [ordered]@{
            repoRoot     = $RepoRoot
            liveRoot     = $LiveRoot
            shippedAgents = $shippedAgentsPath
            liveAgents    = $liveAgentsPath
            shippedSkill  = $shippedSkillPath
            liveSkill     = $liveSkillPath
        }
        agents      = $script:AgentsStats
        skill       = $script:SkillStats
        markers     = @($script:MarkerResults)
        findings    = @($script:Findings)
    }
    $report | ConvertTo-Json -Depth 8
}
else {
    Write-Output ''
    Write-Output ("SUMMARY: {0} error(s), {1} warning(s), {2} info -> {3} (exit {4})" -f `
        $errors, $warnings, $infos, $(if ($errors -gt 0) { 'DRIFT' } else { 'IN SYNC' }), $exitCode)
    if ($errors -eq 0) {
        Write-Output 'Read-only check: no file was modified. Resolve warnings by syncing canonical -> live (never the reverse).'
    }
    else {
        Write-Output 'Read-only check: no file was modified. Fix drift by editing the canonical repo artifact first, then deploying the mirror.'
    }
}
exit $exitCode
