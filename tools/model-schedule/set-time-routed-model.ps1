<#
.SYNOPSIS
    Time-routed model switcher: rewrites ONLY `agents.time-routed.model` in an
    OpenCode config between the DeepSeek Flash model (off-peak) and the
    fallback model (DeepSeek peak hours, UTC).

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

    Mapping (owner-approved, D-029):
        off-peak / holiday-exempt  ->  agents.time-routed.model =
                                      opencode-go/deepseek-v4.1-flash
        peak window                ->  agents.time-routed.model =
                                      opencode-go/hy4-flash

    TR005 boundary mode (-AtBoundary, issue #192, decision D-035): the
    daily evaluation runs at 4 boundary triggers per weekday (UTC 00:59 /
    04:01 / 05:59 / 10:01 Mon-Fri: 1 min before each peak start, 1 min
    after each peak end), replacing the earlier every-5-minute polling
    proposal. -AtBoundary finds the NEAREST peak-window boundary (start or
    end instant) within a 60-second tolerance of the real UTC clock and
    evaluates the schedule AT that boundary instant: the two pre-peak runs
    match a START boundary (start-inclusive -> PEAK -> hy4-flash) and the
    two post-peak runs match an END boundary (end-exclusive -> off-peak ->
    deepseek-v4.1-flash). Covered CN holidays still override at evaluation
    time. No boundary within tolerance => fail closed (exit 1, no write).
    -AsOfUtc is rejected together with -AtBoundary (ambiguous evaluation
    time).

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
    Agent whose `model` field is managed. Default: time-routed.

.PARAMETER OffPeakModel
    Model used when DeepSeek is OFF-peak (or a covered holiday). Default:
    opencode-go/deepseek-v4.1-flash.

.PARAMETER PeakModel
    Model used during a DeepSeek PEAK window. Default: opencode-go/hy4-flash.

.PARAMETER AsOfUtc
    Evaluate the schedule at this UTC instant instead of "now" (accepts
    ISO-8601 like '2026-12-16T02:30:00Z'; naive input is interpreted AS UTC).
    For deterministic offline tests and scheduled diagnostics only.
    Cannot be combined with -AtBoundary (ambiguous evaluation time).

.PARAMETER AtBoundary
    TR005 boundary-aware mode: find the nearest peak-window boundary
    (start or end instant) within 60 seconds of the real UTC clock and
    evaluate the schedule AT that boundary instant. The 4 daily triggers
    (UTC 00:59/04:01/05:59/10:01 on Mon-Fri) invoke the script this way:
    pre-peak runs select the peak model (start-inclusive), post-peak runs
    select the off-peak model (end-exclusive); holiday exemption applies at
    evaluation time. Fails closed (exit 1, no write) when no boundary is
    within tolerance. Compatible with -Status/-ProbeOnly (read-only) and
    -Force/-Quiet as usual.

.PARAMETER BoundaryClockUtc
    Test hook for -AtBoundary: the reference UTC clock used for boundary
    MATCHING (default: real UTC now). The decision is still evaluated at the
    matched boundary instant. Only meaningful with -AtBoundary; rejected
    without it. For deterministic offline tests (see
    set-time-routed-model-tests.ps1).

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

.EXAMPLE
    # Boundary-mode run (what the 4 TR005 scheduled triggers invoke):
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\model-schedule\set-time-routed-model.ps1 -AtBoundary -Quiet

.OUTPUTS
    Exit codes: 0 = ok / no-op (also read-only -Status/-ProbeOnly);
                1 = error (no write);
                2 = off-peak model applied this run;
                3 = peak model applied this run.

.NOTES
    TR001 (issue #180) - decision record D-029 in .harness\DECISIONS.md.
    TR005 (issue #192) - boundary mode + 4-trigger schedule; decision D-035.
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
    [string]$OffPeakModel = 'opencode-go/deepseek-v4.1-flash',
    [string]$PeakModel = 'opencode-go/hy4-flash',
    [string]$AsOfUtc,
    [switch]$AtBoundary,
    [string]$BoundaryClockUtc,
    [string]$BackupDir,
    [switch]$Status,
    [switch]$ProbeOnly,
    [switch]$Force,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$ReadOnly = [bool]$Status -or [bool]$ProbeOnly
$WeekdayNames = @('Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun')
# TR005: a scheduled trigger fires at 1 minute offset from a peak boundary,
# so a boundary counts as "the" boundary only within this many seconds of the
# reference clock (covers task-scheduler latency; late runs fail closed).
$BoundaryToleranceSec = 60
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

# --------------------------------------------------------- boundary mode ----

function Find-NearestPeakBoundary {
    # TR005: the closest peak-window boundary (start or end instant) to
    # $NowUtc, scanning -2..+2 days around it. Windows never cross midnight
    # (validated above), so every boundary is a single UTC instant on a day
    # whose weekday is listed in the window's `days`. Holidays do NOT skip
    # boundaries here: the scheduled trigger fires at the wall-clock instant
    # regardless, and the holiday exemption is applied at EVALUATION time
    # (matching gate.py evaluate()). Returns @{ At; Kind ('start'|'end');
    # Delta (seconds, absolute); Window } for the nearest candidate, or $null
    # when the scan finds no window day at all; the caller applies the
    # tolerance and fails closed.
    param([datetime]$NowUtc, [array]$Windows)
    $best = $null
    for ($offset = -2; $offset -le 2; $offset++) {
        $day = $NowUtc.Date.AddDays($offset)
        $weekday = Get-WeekdayName $day
        foreach ($window in $Windows) {
            if ($window.Days -notcontains $weekday) { continue }
            $candidates = @(
                @{ At = $day.AddSeconds($window.StartSec); Kind = 'start'; Window = $window }
                @{ At = $day.AddSeconds($window.EndSec); Kind = 'end'; Window = $window }
            )
            foreach ($candidate in $candidates) {
                $delta = [math]::Abs(($candidate.At - $NowUtc).TotalSeconds)
                $candidate.Delta = $delta
                if ($null -eq $best) { $best = $candidate }
                elseif ($delta -lt $best.Delta) { $best = $candidate }
            }
        }
    }
    return $best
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
    $GateConfigPath = Join-Path (Split-Path -Parent $scriptDir) 'deepseek-gate\gate-config.json'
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

# TR005 parameter sanity: -AsOfUtc (evaluate at the injected instant) and
# -AtBoundary (evaluate at the matched boundary) are mutually exclusive -
# together they are ambiguous. -BoundaryClockUtc only shifts the boundary-
# matching clock and is meaningless without -AtBoundary.
if ($AtBoundary -and $AsOfUtc) {
    Fail '-AsOfUtc cannot be combined with -AtBoundary: ambiguous evaluation time (injected instant vs matched boundary). Use one mode only.'
}
if ($BoundaryClockUtc -and -not $AtBoundary) {
    Fail '-BoundaryClockUtc is only meaningful with -AtBoundary.'
}

if ($AsOfUtc) {
    $momentDto = [datetimeoffset]::MinValue
    $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
    if (-not [datetimeoffset]::TryParse($AsOfUtc, $InvariantCulture, $styles, [ref]$momentDto)) {
        Fail "-AsOfUtc is not a valid UTC datetime: '$AsOfUtc' (expected e.g. 2026-12-16T02:30:00Z)"
    }
    $momentUtc = $momentDto.UtcDateTime
}
else {
    $momentUtc = [datetime]::UtcNow
}

# TR005 boundary mode: match the nearest configured peak-window boundary to
# the reference clock (real UTC now, or -BoundaryClockUtc for tests) and
# evaluate the schedule AT that boundary instant. Pre-peak triggers land on
# a start boundary (start-inclusive -> peak), post-peak triggers on an end
# boundary (end-exclusive -> off-peak). Fail closed outside tolerance.
$boundaryInfo = $null
$matchClock = $null
if ($AtBoundary) {
    if ($BoundaryClockUtc) {
        $clockDto = [datetimeoffset]::MinValue
        $clockStyles = [System.Globalization.DateTimeStyles]::AssumeUniversal
        if (-not [datetimeoffset]::TryParse($BoundaryClockUtc, $InvariantCulture, $clockStyles, [ref]$clockDto)) {
            Fail "-BoundaryClockUtc is not a valid UTC datetime: '$BoundaryClockUtc' (expected e.g. 2026-12-18T00:59:00Z)"
        }
        $matchClock = $clockDto.UtcDateTime
    }
    else {
        $matchClock = [datetime]::UtcNow
    }
    $boundaryInfo = Find-NearestPeakBoundary -NowUtc $matchClock -Windows $windows
    if ($null -eq $boundaryInfo) {
        Fail "-AtBoundary: no peak-window boundary found in the +/-2-day scan from $($matchClock.ToString('yyyy-MM-dd HH:mm:ss', $InvariantCulture)) UTC; refusing to evaluate (fail closed, no write)."
    }
    if ($boundaryInfo.Delta -gt $BoundaryToleranceSec) {
        Fail ("-AtBoundary: nearest boundary ({0} boundary {1}-{2} UTC at {3} UTC) is {4}s from {5} UTC - outside the {6}s tolerance; refusing to evaluate (fail closed, no write)." -f `
            $boundaryInfo.Kind, $boundaryInfo.Window.StartText, $boundaryInfo.Window.EndText, `
            $boundaryInfo.At.ToString('yyyy-MM-dd HH:mm:ss', $InvariantCulture), [int]$boundaryInfo.Delta, `
            $matchClock.ToString('yyyy-MM-dd HH:mm:ss', $InvariantCulture), $BoundaryToleranceSec)
    }
    $momentUtc = $boundaryInfo.At
}

$weekdayName = Get-WeekdayName $momentUtc
$clockSec = ($momentUtc.Hour * 3600) + ($momentUtc.Minute * 60) + $momentUtc.Second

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
    if ($AtBoundary) {
        Write-Output "[model-schedule] boundary : matched $($boundaryInfo.Kind) boundary (window $($boundaryInfo.Window.StartText)-$($boundaryInfo.Window.EndText), $($boundaryInfo.Window.Days -join ',')) at $($boundaryInfo.At.ToString('yyyy-MM-dd HH:mm:ss', $InvariantCulture)) UTC; real now $($matchClock.ToString('yyyy-MM-dd HH:mm:ss', $InvariantCulture)) UTC ($([int]$boundaryInfo.Delta)s away)"
    }
    Write-Output "[model-schedule] schedule : $GateConfigPath (holidayExempt=$holidayExempt; holidays: $holidaysPath)"
    Write-Output "[model-schedule] decision : $decisionLabel ($($decisionCode): $decisionDetail)"
    Write-Output "[model-schedule] target   : agents.$AgentId.model = $targetModel"
    if (Test-Path -LiteralPath $ConfigPath -PathType Leaf) {
        try {
            $roRead = Read-JsonText $ConfigPath
            $roParsed = $roRead.Text | ConvertFrom-Json
            $current = $null
            $ap = $roParsed.PSObject.Properties['agents']
            if ($ap) {
                $agp = $ap.Value.PSObject.Properties[$AgentId]
                if ($agp) {
                    $mp = $agp.Value.PSObject.Properties['model']
                    if ($mp) { $current = [string]$mp.Value }
                }
            }
            if ($null -eq $current) {
                Write-Output "[model-schedule] current  : agents.$AgentId.model not set"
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

# Current value of agents.<AgentId>.model ($null when absent).
$current = $null
$agentsProp = $parsed.PSObject.Properties['agents']
if ($agentsProp) {
    $agentProp = $agentsProp.Value.PSObject.Properties[$AgentId]
    if ($agentProp) {
        $modelProp = $agentProp.Value.PSObject.Properties['model']
        if ($modelProp) { $current = [string]$modelProp.Value }
    }
}

if ($AtBoundary) {
    Write-Info ("boundary : matched {0} boundary (window {1}-{2}, {3}) at {4} UTC; real now {5} UTC ({6}s away); evaluating at the boundary instant" -f `
        $boundaryInfo.Kind, $boundaryInfo.Window.StartText, $boundaryInfo.Window.EndText, `
        ($boundaryInfo.Window.Days -join ','), $boundaryInfo.At.ToString('yyyy-MM-dd HH:mm:ss', $InvariantCulture), `
        $matchClock.ToString('yyyy-MM-dd HH:mm:ss', $InvariantCulture), [int]$boundaryInfo.Delta)
}
Write-Info ("as-of {0} UTC ({1}) => {2} ({3}); target agents.{4}.model = {5}" -f `
    $momentUtc.ToString('yyyy-MM-dd HH:mm:ss', $InvariantCulture), $weekdayName, $decisionLabel, $decisionDetail, $AgentId, $targetModel)

if ($current -eq $targetModel) {
    Write-Info ("no change needed (agents.{0}.model = {1})" -f $AgentId, $current)
    exit 0
}

if ($null -ne $current -and $current -ne $OffPeakModel -and $current -ne $PeakModel) {
    if (-not $Force) {
        Fail "agents.$AgentId.model is currently '$current' - neither the off-peak ('$OffPeakModel') nor the peak ('$PeakModel') value. Refusing to overwrite an apparent operator pin. Re-run with -Force to override."
    }
    Write-Info "FORCE: overwriting operator value '$current' with '$targetModel'."
}

# Locate the agent block; targeted edit of the model string only.
$block = Find-AgentBlock $originalText $AgentId
if (-not $block) {
    Fail "could not locate agents.$AgentId object in $ConfigPath - refusing to write (add the agent block first)."
}
$blockText = $originalText.Substring($block.Open, $block.Close - $block.Open + 1)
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
$newText = $originalText.Substring(0, $block.Open) + $newBlock + $originalText.Substring($block.Close + 1)

# Post-edit validation + structural guard: parse, remove agents.<id>.model from
# BOTH versions, require identical JSON. Fails closed on any mismatch.
try { $newParsed = $newText | ConvertFrom-Json }
catch { Fail "edited config failed JSON validation - refusing to write." }
try {
    $guardA = $originalText | ConvertFrom-Json
    $guardB = $newParsed
    $ap = $guardA.PSObject.Properties['agents']
    if ($ap -and $ap.Value.PSObject.Properties[$AgentId]) {
        $ap.Value.PSObject.Properties[$AgentId].Value.PSObject.Properties.Remove('model')
    }
    $bp = $guardB.PSObject.Properties['agents']
    if ($bp -and $bp.Value.PSObject.Properties[$AgentId]) {
        $bp.Value.PSObject.Properties[$AgentId].Value.PSObject.Properties.Remove('model')
    }
    $jsonA = $guardA | ConvertTo-Json -Depth 100
    $jsonB = $guardB | ConvertTo-Json -Depth 100
    if ($jsonA -cne $jsonB) {
        Fail "structural guard mismatch - something besides agents.$AgentId.model would change. Refusing to write."
    }
}
catch {
    Fail "structural guard could not run ($($_.Exception.Message)). Refusing to write."
}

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
Write-Info "$action agents.$AgentId.model: '$current' -> '$targetModel' (backup: $backupFile)"
exit $(if ($decisionCode -eq 'peak_window') { 3 } else { 2 })