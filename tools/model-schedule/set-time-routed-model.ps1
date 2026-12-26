<#
.SYNOPSIS
    Time-routed model switcher: rewrites the top-level `model` (default-on,
    T912/#830) and `agents.<id>.model` targets in an OpenCode config between
    the DeepSeek Flash model (off-peak) and the fallback model (DeepSeek peak
    hours, UTC).

.DESCRIPTION
    Board task TR001 (issue #180, decision D-029). The schedule is read at
    RUNTIME from the deepseek-gate config -- the single source of truth:

        tools/deepseek-gate/gate-config.json   (peakWindowsUtc, holidaysPath,
                                                holidayExempt)
        <holidaysPath resolved against the gate-config dir>   (CN holidays)

    Semantics mirror tools/deepseek-gate/gate.py exactly (load_config /
    load_holidays / evaluate), reimplemented in PowerShell so this tool works
    on Windows PowerShell 5.1 and pwsh 7 with no Python dependency:

      * Peak windows are start-INCLUSIVE, end-EXCLUSIVE (04:00:00 sharp is
        OFF-peak), Mon-Fri only per the config's `days` lists.
      * Covered CN holidays are OFF-peak ALL DAY (holiday exemption overrides
        peak windows) when `holidayExempt` is true. Holiday coverage is
        STRICT-direction: dates outside a covered year are never holidays.
      * Everything else (including full weekends) is off-peak.

    Mapping (owner directive 2026-12-26, T903/#812; extended T912/#830):
        off-peak / holiday-exempt  ->  top-level `model` AND agents.<id>.model =
                                      commandcode/deepseek/deepseek-v4.1-flash
        peak window                ->  top-level `model` AND agents.<id>.model =
                                      commandcode/z-ai/glm-5.3-flash

    By default the top-level `model` is flipped alongside the agent targets;
    pass -NoGlobalModel to manage only the agent pins (escape hatch).

    Nothing else in the config is touched (precedent: tools\perry-fallback.ps1
    / D-019):
      - brace-aware, string-aware TARGETED text edit of the single `model`
        string inside the agents.<id> block; formatting preserved;
      - post-edit JSON validation + STRUCTURAL GUARD: both versions are
        parsed, `agents.<id>.model` removed from each, and the remaining JSON
        must be byte-identical -- any other difference fails closed;
      - timestamped backup before every write, ATOMIC write (temp file +
        Move-Item in the same directory);
      - idempotent: desired value already in place -> no write, no backup;
      - operator-change protection: if the current value is neither managed
        model, the script REFUSES (exit 1) unless -Force;
      - fail closed: corrupt/missing config or gate files, invalid schedule
        data, missing agents block, structural-guard mismatch => no write,
        non-zero exit.

.PARAMETER ConfigPath
    OpenCode config file. Default: %USERPROFILE%\.config\opencode\opencode.json.
    Point at a temp copy for offline testing (see set-time-routed-model-tests.ps1).

.PARAMETER GateConfigPath
    DeepSeek gate config holding the schedule. Default: the repo's
    tools\deepseek-gate\gate-config.json (resolved relative to this script).

.PARAMETER AgentId
    Agent whose `model` field is managed (legacy single-agent form). Default: time-routed.

.PARAMETER AgentIds
    Multi-agent form (T908/#826): list of agent ids, entries may be comma-separated
    (e.g. -AgentIds 'time-routed','orchestrator','build','implementer'). Overrides
    -AgentId. Each target agent gets its own operator-pin guard and structural
    guard; nothing is written unless every target succeeds (single backup + one
    atomic write for the whole set).

.PARAMETER OffPeakModel
    Model used when the gate is OFF-peak (or a covered holiday). Default:
    commandcode/deepseek/deepseek-v4.1-flash (off-peak DeepSeek takeover,
    owner directive 2026-12-26, T903/#812).

.PARAMETER PeakModel
    Model used during a DeepSeek PEAK window. Default: commandcode/z-ai/glm-5.3-flash.

.PARAMETER AsOfUtc
    Evaluate the schedule at this UTC instant instead of "now" (accepts
    ISO-8601 like '2026-12-16T02:30:00Z'; naive input is interpreted AS UTC).
    For deterministic offline tests and scheduled diagnostics only.

.PARAMETER AtBoundary
    Boundary-triggered mode. When set, the run is accepted only if -Now/-AsOfUtc
    (the evaluation instant) is within -BoundaryToleranceSec of a configured peak
    window start or end boundary (seconds-of-day, UTC). Outside that tolerance the
    script fails closed (exit 1, no write). Use for scheduled post-peak/pre-peak
    triggers so mid-window or random invocations cannot flip the pin.

.PARAMETER BoundaryToleranceSec
    Maximum allowed distance (seconds) from a configured peak window boundary when
    -AtBoundary is set. Default: 120. This covers the scheduled boundary+60s trigger
    offset plus a jitter margin; it does NOT change the peak/off-peak decision or
    the model mapping.

.PARAMETER BackupDir
    Backup location. Default: <config dir>\backups\model-schedule\<UTC stamp>\.

.PARAMETER Status
    Read-only diagnostic: print the UTC decision (peak/off-peak/holiday,
    target model, current value). NEVER writes, never backs up. Exit 0.

.PARAMETER ProbeOnly
    Alias of -Status (kept for parity with perry-fallback.ps1 tooling).

.PARAMETER Force
    Write even if the current agents.<id>.model is neither managed model
    (operator change present).

.PARAMETER Quiet
    Suppress progress output (suitable for scheduled-task runs).

.EXAMPLE
    # Diagnose (read-only, no writes):
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\model-schedule\set-time-routed-model.ps1 -Status

.EXAMPLE
    # One-shot enforce (what a scheduled task would run):
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\model-schedule\set-time-routed-model.ps1 -Quiet

.OUTPUTS
    Exit codes: 0 = ok / no-op (also read-only -Status/-ProbeOnly);
                1 = error (no write);
                2 = off-peak model applied this run;
                3 = peak model applied this run.

.NOTES
    TR001 (issue #180) - decision record D-029 in .harness\DECISIONS.md.
    Related: D-019 (perry-fallback targeted-edit precedent), D-015 (live
    config rewrite precedent). This script never logs secrets and never
    touches Basalt-Ada; it only reads the gate config/holiday calendar and
    writes the single OpenCode config field.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $env:USERPROFILE '.config\opencode\opencode.json'),
    [string]$GateConfigPath = '',
    [string]$AgentId = 'time-routed',
    [string[]]$AgentIds = @(),
    [string]$OffPeakModel = 'commandcode/deepseek/deepseek-v4.1-flash',
    [string]$PeakModel = 'commandcode/z-ai/glm-5.3-flash',
    [string]$AsOfUtc,
    [string]$Now,
    [switch]$AtBoundary,
    [int]$BoundaryToleranceSec = 120,
    [string]$BackupDir,
    [switch]$Status,
    [switch]$ProbeOnly,
    [switch]$Force,
    [switch]$NoGlobalModel,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$ReadOnly = [bool]$Status -or [bool]$ProbeOnly
# Multi-agent support (T908/#826): -AgentIds accepts a list (entries may be
# comma-separated). Empty => legacy single -AgentId behaviour.
$agentTargets = @()
if ($AgentIds -and $AgentIds.Count -gt 0) {
    $agentTargets = @($AgentIds | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
if ($agentTargets.Count -eq 0) { $agentTargets = @($AgentId) }
# Top-level `model` field is schedule-managed by default (owner decision
# 2026-12-26, T912/#830) so the orchestrator's own session model follows the
# same off-peak/peak window as the agent pins. Escape hatch: -NoGlobalModel.
$manageGlobalModel = -not [bool]$NoGlobalModel
$WeekdayNames = @('Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun')
$TimeRe = '^([01]\d|2[0-3]):[0-5]\d$'
$DateRe = '^\d{4}-\d{2}-\d{2}$'
$YearRe = '^\d{4}$'
$InvariantCulture = [System.Globalization.CultureInfo]::InvariantCulture

function Write-Info {
    param([string]$Message)
    if (-not $Quiet) { Write-Host "[model-schedule] $Message" }
}

function Fail {
    param([string]$Message)
    Write-Host "[model-schedule] ERROR: $Message"
    exit 1
}

function Convert-HhmmToSeconds {
    # 'HH:MM' -> seconds since midnight. Regex-validated by caller.
    param([string]$Value)
    $parts = $Value.Split(':')
    return ([int]$parts[0]) * 3600 + ([int]$parts[1]) * 60
}

function Get-WeekdayName {
    # gate.py uses WEEKDAY_NAMES[day.weekday()] with Monday=0; .NET DayOfWeek
    # has Monday=1/Sunday=0, hence the +6 mod 7 mapping.
    param([datetime]$UtcDate)
    return $WeekdayNames[((([int]$UtcDate.DayOfWeek) + 6) % 7)]
}

function Test-HolidayDate {
    # $Holidays: hashtable year('yyyy') -> hashtable('yyyy-MM-dd' -> $true).
    param([hashtable]$Holidays, [datetime]$UtcDate)
    $year = $UtcDate.ToString('yyyy', $InvariantCulture)
    $day = $UtcDate.ToString('yyyy-MM-dd', $InvariantCulture)
    $byYear = $Holidays[$year]
    return ($null -ne $byYear -and $byYear.ContainsKey($day))
}

function Find-MatchingBrace {
    # $Text[$OpenIndex] must be '{'. String/escape aware. Returns index of the
    # matching '}' or -1. (Mirrors tools\perry-fallback.ps1.)
    param([string]$Text, [int]$OpenIndex)
    $depth = 0; $inStr = $false; $esc = $false
    for ($i = $OpenIndex; $i -lt $Text.Length; $i++) {
        $c = $Text[$i]
        if ($inStr) {
            if ($esc) { $esc = $false }
            elseif ($c -eq '\') { $esc = $true }
            elseif ($c -eq '"') { $inStr = $false }
            continue
        }
        if ($c -eq '"') { $inStr = $true; continue }
        if ($c -eq '{') { $depth++ }
        elseif ($c -eq '}') {
            $depth--
            if ($depth -eq 0) { return $i }
        }
    }
    return -1
}

function Find-AgentBlock {
    # Locates the brace-delimited object of agents.<AgentId>. Returns
    # @{ Open = <index of '{'>; Close = <index of matching '}'> } or $null.
    param([string]$Text, [string]$AgentId)
    $am = [regex]::Match($Text, '"agents"\s*:\s*\{')
    if (-not $am.Success) { return $null }
    $agentsOpen = $Text.IndexOf('{', $am.Index + $am.Length - 1)
    $agentsClose = Find-MatchingBrace $Text $agentsOpen
    if ($agentsClose -lt 0) { return $null }
    $inner = $Text.Substring($agentsOpen + 1, $agentsClose - $agentsOpen - 1)
    $km = [regex]::Match($inner, ('"' + [regex]::Escape($AgentId) + '"\s*:\s*\{'))
    if (-not $km.Success) { return $null }
    $open = $agentsOpen + 1 + $km.Index + $km.Length - 1
    $close = Find-MatchingBrace $Text $open
    if ($close -lt 0) { return $null }
    return @{ Open = $open; Close = $close }
}

function Find-RootModelMatch {
    # Locates the top-level "model": "..." property (depth 1 inside the root
    # JSON object). Returns @{ Index; Length; Value } or $null. String/escape
    # aware so nested "model" keys inside agents/providers are ignored.
    param([string]$Text)
    $depth = 0; $inStr = $false; $esc = $false; $rootOpen = -1
    for ($i = 0; $i -lt $Text.Length; $i++) {
        $c = $Text[$i]
        if ($inStr) {
            if ($esc) { $esc = $false }
            elseif ($c -eq '\') { $esc = $true }
            elseif ($c -eq '"') { $inStr = $false }
            continue
        }
        if ($c -eq '"') {
            # At depth 1 (directly inside root) a JSON key may appear here.
            if ($depth -eq 1) {
                $rest = $Text.Substring($i)
                $m = [regex]::Match($rest, '^"model"\s*:\s*"((?:[^"\\]|\\.)*)"')
                if ($m.Success) {
                    return @{ Index = $i; Length = $m.Length; Value = $m.Groups[1].Value }
                }
            }
            $inStr = $true; continue
        }
        if ($c -eq '{') { if ($rootOpen -lt 0) { $rootOpen = $i }; $depth++ }
        elseif ($c -eq '}') { $depth-- }
        elseif ($c -eq '[') { $depth++ }
        elseif ($c -eq ']') { $depth-- }
    }
    return $null
}

function Read-JsonText {
    # Reads a file as UTF-8 text, stripping a leading BOM. Returns @{ Text; HasBom }.
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($hasBom) { $text = $text.Substring(1) }
    return @{ Text = $text; HasBom = $hasBom }
}

function Get-PropertyNames($Object) {
    return @($Object.PSObject.Properties | ForEach-Object { $_.Name })
}

function Resolve-GateRelativePath {
    # Mirrors gate.py resolve_path: absolute values pass through (normalized),
    # relative values resolve against the gate-config directory.
    param([string]$BaseDir, [string]$Value)
    if ([System.IO.Path]::IsPathRooted($Value)) {
        return [System.IO.Path]::GetFullPath($Value)
    }
    return [System.IO.Path]::GetFullPath((Join-Path $BaseDir $Value))
}

# ---------------------------------------------------------------- schedule --

# Resolve the default gate-config path at RUNTIME, not in a parameter default:
# Windows PowerShell 5.1 leaves $PSScriptRoot empty while parameter defaults
# are evaluated when the script is invoked via `powershell.exe -File ...`
# (pwsh 7 populates it). Derive the script directory from the invocation path.
if ([string]::IsNullOrEmpty($GateConfigPath)) {
    $scriptDir = $null
    if ($MyInvocation.MyCommand -and $MyInvocation.MyCommand.Path) {
        $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    }
    elseif (-not [string]::IsNullOrEmpty($PSScriptRoot)) {
        $scriptDir = $PSScriptRoot
    }
    if ([string]::IsNullOrEmpty($scriptDir)) {
        Fail 'cannot resolve the script directory for the default gate config; pass -GateConfigPath explicitly'
    }
    # The deepseek gate is an OPTIONAL adapter: its config lives beside the gate in
    # the legacy tools layout, the live adapter install, or the repo module tree.
    # Resolve the install root by the orchestration/ marker, then try each layout.
    $installRoot = $scriptDir
    while ($installRoot -and -not (Test-Path -LiteralPath (Join-Path $installRoot 'orchestration'))) { $installRoot = Split-Path -Parent $installRoot }
    $gateCandidates = @(
        (Join-Path (Split-Path -Parent $scriptDir) 'deepseek-gate\gate-config.json')
    )
    if ($installRoot) {
        $gateCandidates += @(
            (Join-Path $installRoot 'factory\adapters\deepseek-gate\gate-config.json'),
            (Join-Path $installRoot 'modules\factory-adapters\adapters\deepseek-gate\gate-config.json')
        )
    }
    $GateConfigPath = $gateCandidates[0]
    foreach ($candidate in $gateCandidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $GateConfigPath = $candidate; break }
    }
}

if (-not (Test-Path -LiteralPath $GateConfigPath -PathType Leaf)) {
    Fail "gate config not found: $GateConfigPath (the schedule has a single source; refusing to guess)"
}

$gateRead = Read-JsonText $GateConfigPath
try { $gateObj = $gateRead.Text | ConvertFrom-Json }
catch { Fail "gate config is not valid JSON - refusing to evaluate: $($_.Exception.Message)" }
if ($null -eq $gateObj -or $gateObj -isnot [pscustomobject]) {
    Fail "gate config must parse to a JSON object: $GateConfigPath"
}

# Required keys consumed by this tool (fail closed on missing/wrong types).
foreach ($key in @('holidayExempt', 'peakWindowsUtc', 'holidaysPath')) {
    if (-not $gateObj.PSObject.Properties[$key]) {
        Fail "gate config missing required key '$key': $GateConfigPath"
    }
}
$holidayExempt = $gateObj.holidayExempt
if ($holidayExempt -isnot [bool]) { Fail "gate config 'holidayExempt' must be a boolean" }
$holidaysPathRaw = $gateObj.holidaysPath
if ($holidaysPathRaw -isnot [string] -or -not $holidaysPathRaw.Trim()) {
    Fail "gate config 'holidaysPath' must be a non-empty string"
}
$rawWindows = $gateObj.peakWindowsUtc
if ($rawWindows -isnot [array]) { Fail "gate config 'peakWindowsUtc' must be an array" }

$windows = @()
foreach ($rawWindow in $rawWindows) {
    if ($rawWindow -isnot [pscustomobject]) { Fail "peakWindowsUtc entries must be JSON objects" }
    $names = Get-PropertyNames $rawWindow
    $missing = @('days', 'startUtc', 'endUtc') | Where-Object { $names -notcontains $_ }
    if ($missing.Count -gt 0) { Fail "peak window missing key(s): $($missing -join ', ')" }
    $unknown = @($names | Where-Object { $_ -notin @('days', 'startUtc', 'endUtc') })
    if ($unknown.Count -gt 0) { Fail "peak window has unknown key(s): $($unknown -join ', ')" }

    $rawDays = $rawWindow.days
    if ($rawDays -isnot [array] -or $rawDays.Count -eq 0) { Fail "peak window 'days' must be a non-empty array" }
    $days = @()
    foreach ($rawDay in $rawDays) {
        if ($rawDay -isnot [string] -or $rawDay -notin $WeekdayNames) {
            Fail "peak window day must be one of: $($WeekdayNames -join ', ')"
        }
        if ($days -contains $rawDay) { Fail "peak window 'days' contains duplicate day '$rawDay'" }
        $days += $rawDay
    }
    $startText = $rawWindow.startUtc
    $endText = $rawWindow.endUtc
    if ($startText -isnot [string] -or $startText -notmatch $TimeRe) { Fail "peak window 'startUtc' must match HH:MM (24h)" }
    if ($endText -isnot [string] -or $endText -notmatch $TimeRe) { Fail "peak window 'endUtc' must match HH:MM (24h)" }
    $startSec = Convert-HhmmToSeconds $startText
    $endSec = Convert-HhmmToSeconds $endText
    if ($startSec -eq $endSec) { Fail "peak window startUtc and endUtc must differ" }
    if ($startSec -gt $endSec) { Fail "peak windows must not cross midnight (split into two entries): $startText-$endText" }

    $windows += @{ Days = $days; StartText = $startText; EndText = $endText; StartSec = $startSec; EndSec = $endSec }
}

$gateDir = Split-Path -Parent (Resolve-Path -LiteralPath $GateConfigPath).Path
$holidaysPath = Resolve-GateRelativePath $gateDir $holidaysPathRaw
if (-not (Test-Path -LiteralPath $holidaysPath -PathType Leaf)) {
    Fail "holiday calendar not found: $holidaysPath (resolved from '$holidaysPathRaw' in $GateConfigPath)"
}

$holRead = Read-JsonText $holidaysPath
try { $holObj = $holRead.Text | ConvertFrom-Json }
catch { Fail "holiday calendar is not valid JSON - refusing to evaluate: $($_.Exception.Message)" }
if ($holObj -isnot [pscustomobject]) { Fail "holiday calendar must parse to a JSON object: $holidaysPath" }
$holNames = Get-PropertyNames $holObj
$holMissing = @('coverage', 'sources') | Where-Object { $holNames -notcontains $_ }
if ($holMissing.Count -gt 0) { Fail "holiday calendar missing key(s): $($holMissing -join ', ')" }
$holUnknown = @($holNames | Where-Object { $_ -notin @('coverage', 'sources') })
if ($holUnknown.Count -gt 0) { Fail "holiday calendar has unknown key(s): $($holUnknown -join ', ')" }
if ($holObj.coverage -isnot [pscustomobject]) { Fail "holiday calendar 'coverage' must be an object" }
if ($holObj.sources -isnot [pscustomobject]) { Fail "holiday calendar 'sources' must be an object" }

$holidays = @{}
foreach ($yearProp in $holObj.coverage.PSObject.Properties) {
    $year = $yearProp.Name
    if ($year -notmatch $YearRe) { Fail "holiday calendar coverage year '$year' must be a 4-digit year string" }
    $rawDates = $yearProp.Value
    if ($rawDates -isnot [array]) { Fail "holiday calendar coverage['$year'] must be an array of YYYY-MM-DD strings" }
    $daySet = @{}
    foreach ($rawDate in $rawDates) {
        if ($rawDate -isnot [string] -or $rawDate -notmatch $DateRe) {
            Fail "holiday calendar coverage['$year'] entry is not a YYYY-MM-DD string"
        }
        $parsed = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($rawDate, 'yyyy-MM-dd', $InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            Fail "holiday calendar coverage['$year'] entry '$rawDate' is not a real calendar date"
        }
        $daySet[$rawDate] = $true
    }
    $holidays[$year] = $daySet
}

# ------------------------------------------------------------------- clock --

$effectiveNow = $AsOfUtc
if (-not [string]::IsNullOrEmpty($Now)) {
    if (-not [string]::IsNullOrEmpty($AsOfUtc) -and $AsOfUtc -ne $Now) {
        Fail "-Now and -AsOfUtc were both provided with different values ('$Now' vs '$AsOfUtc'); pass one."
    }
    $effectiveNow = $Now
}
if (-not [string]::IsNullOrEmpty($effectiveNow)) {
    $momentDto = [datetimeoffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
    if (-not [datetimeoffset]::TryParse($effectiveNow, $InvariantCulture, $styles, [ref]$momentDto)) {
        Fail "-Now/-AsOfUtc is not a valid UTC datetime: '$effectiveNow' (expected e.g. 2026-12-16T02:30:00Z)"
    }
    $momentUtc = $momentDto.UtcDateTime
}
else {
    $momentUtc = [datetime]::UtcNow
}

$weekdayName = Get-WeekdayName $momentUtc
$clockSec = ($momentUtc.Hour * 3600) + ($momentUtc.Minute * 60) + $momentUtc.Second

# ---- boundary proximity gate (fail-closed) ---------------------------------
# When -AtBoundary is set, the invocation is a scheduled boundary trigger and
# must be within BoundaryToleranceSec of a configured peak-window boundary
# (start or end, seconds-of-day UTC). This prevents mid-window/random runs from
# flipping the pin while tolerating the scheduled boundary+60s offset plus
# scheduler jitter. Default tolerance 120s = 60s trigger offset + 60s jitter
# margin (fixes the observed 10:01:00Z post-peak failure where a strict 60s gate
# rejected the boundary+60s trigger on any jitter).
if ($AtBoundary) {
    if ($BoundaryToleranceSec -lt 0) {
        Fail "-BoundaryToleranceSec must be a non-negative integer (got $BoundaryToleranceSec)"
    }
    $boundarySecs = @()
    foreach ($w in $windows) {
        $boundarySecs += [int]$w.StartSec
        $boundarySecs += [int]$w.EndSec
    }
    $minDist = [int]::MaxValue
    foreach ($bSec in $boundarySecs) {
        $d = [Math]::Abs($clockSec - [int]$bSec)
        $wrap = 86400 - $d
        if ($wrap -lt $d) { $d = $wrap }
        if ($d -lt $minDist) { $minDist = $d }
    }
    if ($minDist -gt $BoundaryToleranceSec) {
        Fail ("-AtBoundary: evaluation instant {0} UTC is {1}s from the nearest configured peak-window boundary (tolerance {2}s). Refusing to act outside the boundary window (fail-closed)." -f `
            $momentUtc.ToString('yyyy-MM-dd HH:mm:ss', $InvariantCulture), $minDist, $BoundaryToleranceSec)
    }
    Write-Info ("boundary check OK: {0}s from nearest boundary (tolerance {1}s)" -f $minDist, $BoundaryToleranceSec)
}

# Evaluation order mirrors gate.py evaluate(): holiday exemption first, then
# peak windows (start-inclusive, end-exclusive), then off-peak.
$decisionCode = 'off_peak'
$decisionDetail = 'outside every configured peak window'
$matchedWindow = $null
if ($holidayExempt -and (Test-HolidayDate $holidays $momentUtc)) {
    $decisionCode = 'holiday_exempt'
    $decisionDetail = "CN holiday exemption overrides peak windows ($($momentUtc.ToString('yyyy-MM-dd', $InvariantCulture)))"
}
else {
    foreach ($window in $windows) {
        if ($window.Days -contains $weekdayName -and $clockSec -ge $window.StartSec -and $clockSec -lt $window.EndSec) {
            $decisionCode = 'peak_window'
            $matchedWindow = $window
            $decisionDetail = "inside peak window $($window.StartText)-$($window.EndText) UTC ($($window.Days -join ','))"
            break
        }
    }
}
$decisionLabel = $(if ($decisionCode -eq 'peak_window') { 'PEAK' } else { 'OFF-PEAK' })
$targetModel = $(if ($decisionCode -eq 'peak_window') { $PeakModel } else { $OffPeakModel })

# ------------------------------------------------------- read-only modes ----

if ($ReadOnly) {
    Write-Output "[model-schedule] as-of   : $($momentUtc.ToString('yyyy-MM-dd HH:mm:ss', $InvariantCulture)) UTC ($weekdayName)"
    Write-Output "[model-schedule] schedule : $GateConfigPath (holidayExempt=$holidayExempt; holidays: $holidaysPath)"
    Write-Output "[model-schedule] decision : $decisionLabel ($($decisionCode): $decisionDetail)"
    if ($manageGlobalModel) {
        Write-Output "[model-schedule] target   : model (top-level) = $targetModel"
        if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
            try {
                $roReadG = Read-JsonText $ConfigPath
                $roParsedG = $roReadG.Text | ConvertFrom-Json
                $currentG = $null
                $mgp = $roParsedG.PSObject.Properties['model']
                if ($mgp -and $mgp.Value -is [string]) { $currentG = [string]$mgp.Value }
                if ($null -eq $currentG) {
                    Write-Output "[model-schedule] current  : model (top-level) not set"
                }
                elseif ($currentG -eq $targetModel) {
                    Write-Output "[model-schedule] current  : $currentG (already desired; a write run would be a no-op)"
                }
                else {
                    Write-Output "[model-schedule] current  : $currentG (a write run would change it to $targetModel)"
                }
            }
            catch {
                Write-Output "[model-schedule] current  : UNREADABLE/INVALID config ($ConfigPath) - read-only mode, no write planned: $($_.Exception.Message)"
            }
        }
        else {
            Write-Output "[model-schedule] current  : config not found ($ConfigPath) - read-only mode, nothing to report"
        }
    }
    foreach ($aid in $agentTargets) {
        Write-Output "[model-schedule] target   : agents.$aid.model = $targetModel"
        if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
            try {
                $roRead = Read-JsonText $ConfigPath
                $roParsed = $roRead.Text | ConvertFrom-Json
                $current = $null
                $ap = $roParsed.PSObject.Properties['agents']
                if ($ap) {
                    $agp = $ap.Value.PSObject.Properties[$aid]
                    if ($agp) {
                        $mp = $agp.Value.PSObject.Properties['model']
                        if ($mp) { $current = [string]$mp.Value }
                    }
                }
                if ($null -eq $current) {
                    Write-Output "[model-schedule] current  : agents.$aid.model not set"
                }
                elseif ($current -eq $targetModel) {
                    Write-Output "[model-schedule] current  : $current (already desired; a write run would be a no-op)"
                }
                else {
                    Write-Output "[model-schedule] current  : $current (a write run would change it to $targetModel)"
                }
            }
            catch {
                Write-Output "[model-schedule] current  : UNREADABLE/INVALID config ($ConfigPath) - read-only mode, no write planned: $($_.Exception.Message)"
            }
        }
        else {
            Write-Output "[model-schedule] current  : config not found ($ConfigPath) - read-only mode, nothing to report"
        }
    }
    exit 0
}

# ------------------------------------------------------------- write path --

if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
    Fail "config not found: $ConfigPath"
}

$read = Read-JsonText $ConfigPath
$originalText = $read.Text
$hasBom = $read.HasBom
try { $parsed = $originalText | ConvertFrom-Json }
catch { Fail "config is not valid JSON - refusing to write: $($_.Exception.Message)" }

Write-Info ("as-of {0} UTC ({1}) => {2} ({3}); target model = {4} for agents: {5}" -f `
    $momentUtc.ToString('yyyy-MM-dd HH:mm:ss', $InvariantCulture), $weekdayName, $decisionLabel, $decisionDetail, $targetModel, ($agentTargets -join ', '))

# Per-target pass: compute the new text in memory (each step keeps a structural
# guard proving ONLY the intended model field changed between consecutive versions).
# Nothing is written until every target succeeded (fail-closed).
$workingText = $originalText
$changes = New-Object System.Collections.Generic.List[object]

# Top-level model (default-on, T912/#830): same guard/structural rules as agent pins.
if ($manageGlobalModel) {
    $currentG = $null
    try { $stepParsedG = $workingText | ConvertFrom-Json }
    catch { Fail "config is not valid JSON - refusing to write: $($_.Exception.Message)" }
    $mgp = $stepParsedG.PSObject.Properties['model']
    if ($mgp -and $mgp.Value -is [string]) { $currentG = [string]$mgp.Value }

    if ($currentG -eq $targetModel) {
        Write-Info ("no change needed (model (top-level) = {0})" -f $currentG)
    }
    else {
        if ($null -ne $currentG -and $currentG -ne $OffPeakModel -and $currentG -ne $PeakModel) {
            if (-not $Force) {
                Fail "model (top-level) is currently '$currentG' - neither the off-peak ('$OffPeakModel') nor the peak ('$PeakModel') value. Refusing to overwrite an apparent operator pin. Re-run with -Force to override."
            }
            Write-Info "FORCE: overwriting operator value '$currentG' with '$targetModel' for model (top-level)."
        }
        $rootMatch = Find-RootModelMatch $workingText
        $newValueG = $targetModel.Replace('\', '\\').Replace('"', '\"')
        if ($rootMatch) {
            $newTextG = $workingText.Substring(0, $rootMatch.Index) + '"model": "' + $newValueG + '"' + $workingText.Substring($rootMatch.Index + $rootMatch.Length)
        }
        else {
            # No top-level model key: insert one right after the root opening brace.
            $rootObjMatch = [regex]::Match($workingText, '^\s*\{')
            if (-not $rootObjMatch.Success) { Fail "could not locate root JSON object in $ConfigPath - refusing to write." }
            $insertAt = $rootObjMatch.Index + $rootObjMatch.Length
            $newTextG = $workingText.Substring(0, $insertAt) + "`n`t`"model`": `"$newValueG`"," + $workingText.Substring($insertAt)
        }
        try { $newParsedG = $newTextG | ConvertFrom-Json }
        catch { Fail "edited config failed JSON validation (top-level model) - refusing to write." }
        try {
            $guardA = $workingText | ConvertFrom-Json
            $guardB = $newParsedG
            $null = $guardA.PSObject.Properties.Remove('model')
            $null = $guardB.PSObject.Properties.Remove('model')
            $jsonA = $guardA | ConvertTo-Json -Depth 100
            $jsonB = $guardB | ConvertTo-Json -Depth 100
            if ($jsonA -cne $jsonB) {
                Fail "structural guard mismatch - something besides model (top-level) would change. Refusing to write."
            }
        }
        catch {
            Fail "structural guard could not run for top-level model ($($_.Exception.Message)). Refusing to write."
        }
        $changes.Add([pscustomobject]@{ AgentId = '(top-level)'; From = $currentG; To = $targetModel })
        $workingText = $newTextG
    }
}

foreach ($aid in $agentTargets) {
    $current = $null
    $stepParsed = $null
    try { $stepParsed = $workingText | ConvertFrom-Json }
    catch { Fail "config is not valid JSON - refusing to write: $($_.Exception.Message)" }
    $agentsProp = $stepParsed.PSObject.Properties['agents']
    if ($agentsProp) {
        $agentProp = $agentsProp.Value.PSObject.Properties[$aid]
        if ($agentProp) {
            $modelProp = $agentProp.Value.PSObject.Properties['model']
            if ($modelProp) { $current = [string]$modelProp.Value }
        }
    }

    if ($current -eq $targetModel) {
        Write-Info ("no change needed (agents.{0}.model = {1})" -f $aid, $current)
        continue
    }

    if ($null -ne $current -and $current -ne $OffPeakModel -and $current -ne $PeakModel) {
        if (-not $Force) {
            Fail "agents.$aid.model is currently '$current' - neither the off-peak ('$OffPeakModel') nor the peak ('$PeakModel') value. Refusing to overwrite an apparent operator pin. Re-run with -Force to override."
        }
        Write-Info "FORCE: overwriting operator value '$current' with '$targetModel' for agents.$aid."
    }

    # Locate the agent block; targeted edit of the model string only.
    $block = Find-AgentBlock $workingText $aid
    if (-not $block) {
        Fail "could not locate agents.$aid object in $ConfigPath - refusing to write (add the agent block first)."
    }
    $blockText = $workingText.Substring($block.Open, $block.Close - $block.Open + 1)
    $modelRx = '"model"\s*:\s*"(?:[^"\\]|\\.)*"'
    $mm = [regex]::Match($blockText, $modelRx)
    $newValue = $targetModel.Replace('\', '\\').Replace('"', '\"')
    if ($mm.Success) {
        $newBlock = $blockText.Substring(0, $mm.Index) + '"model": "' + $newValue + '"' + $blockText.Substring($mm.Index + $mm.Length)
    }
    else {
        # No model key yet: insert one right after the block's opening brace.
        $newBlock = '{ "model": "' + $newValue + '",' + $blockText.Substring(1)
    }
    $newText = $workingText.Substring(0, $block.Open) + $newBlock + $workingText.Substring($block.Close + 1)

    # Post-edit validation + structural guard: parse, remove agents.<id>.model from
    # BOTH versions, require identical JSON. Fails closed on any mismatch.
    try { $newParsed = $newText | ConvertFrom-Json }
    catch { Fail "edited config failed JSON validation - refusing to write." }
    try {
        $guardA = $workingText | ConvertFrom-Json
        $guardB = $newParsed
        $ap = $guardA.PSObject.Properties['agents']
        if ($ap -and $ap.Value.PSObject.Properties[$aid]) {
            $ap.Value.PSObject.Properties[$aid].Value.PSObject.Properties.Remove('model')
        }
        $bp = $guardB.PSObject.Properties['agents']
        if ($bp -and $bp.Value.PSObject.Properties[$aid]) {
            $bp.Value.PSObject.Properties[$aid].Value.PSObject.Properties.Remove('model')
        }
        $jsonA = $guardA | ConvertTo-Json -Depth 100
        $jsonB = $guardB | ConvertTo-Json -Depth 100
        if ($jsonA -cne $jsonB) {
            Fail "structural guard mismatch - something besides agents.$aid.model would change. Refusing to write."
        }
    }
    catch {
        Fail "structural guard could not run ($($_.Exception.Message)). Refusing to write."
    }

    $changes.Add([pscustomobject]@{ AgentId = $aid; From = $current; To = $targetModel })
    $workingText = $newText
}

if ($changes.Count -eq 0) {
    Write-Info "no change needed for any target agent; nothing written."
    exit 0
}
$newText = $workingText

# Backup (only when a write is actually about to happen).
if (-not $BackupDir) {
    $BackupDir = Join-Path (Split-Path -Parent $ConfigPath) 'backups\model-schedule'
}
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss-fff')
$backupPath = Join-Path $BackupDir $stamp
New-Item -ItemType Directory -Force -Path $backupPath | Out-Null
$backupFile = Join-Path $backupPath 'opencode.json'
Copy-Item -LiteralPath $ConfigPath -Destination $backupFile

# Atomic write (temp file in the same directory, then move over the target).
$tmp = "$ConfigPath.model-schedule-$pid.tmp"
$enc = New-Object System.Text.UTF8Encoding($hasBom)
try {
    [System.IO.File]::WriteAllText($tmp, $newText, $enc)
    Move-Item -LiteralPath $tmp -Destination $ConfigPath -Force
}
catch {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    Fail "atomic write failed: $($_.Exception.Message)"
}

$action = $(if ($decisionCode -eq 'peak_window') { 'PEAK-APPLIED' } else { 'OFF-PEAK-APPLIED' })
foreach ($ch in $changes) {
    Write-Info "$action agents.$($ch.AgentId).model: '$($ch.From)' -> '$($ch.To)' (backup: $backupFile)"
}
exit $(if ($decisionCode -eq 'peak_window') { 3 } else { 2 })