<#
.SYNOPSIS
    DeepSeek UTC peak-price gate for DISPATCH decisions (#304): reusable,
    dot-sourceable, fail-closed.

.DESCRIPTION
    The DeepSeek price gate used to be advisory for dispatch. The HTTP proxy
    (tools/deepseek-gate/proxy.py on 127.0.0.1:8791) can answer 402 at peak, but
    no dispatched model went through it: plan/time-routed/escalation all use
    `opencode-go/deepseek-v4.1-flash`, which goes through the opencode-go
    service and bypasses the local proxy entirely. This script is the
    dispatch-layer enforcement. It is dot-sourced by
    tools/worker-model-select.ps1 (DeepSeek is omitted from EVERY emitted chain
    during peak) and can be run standalone as a hard pre-dispatch check for a
    manual/direct DeepSeek pin.

    Single source of truth (read at RUNTIME, nothing hard-coded here):
        tools/deepseek-gate/gate-config.json   (peakWindowsUtc, holidaysPath,
                                                holidayExempt, exemptProviders)
        <holidaysPath resolved against the gate-config dir>   (CN holidays)

    Semantics mirror tools/deepseek-gate/gate.py and
    modules/factory-tools/tools/model-schedule/set-time-routed-model.ps1:

      * Peak windows are start-INCLUSIVE, end-EXCLUSIVE (04:00:00 sharp is
        OFF-peak), only on the weekdays listed in each window's `days`.
      * Covered CN holidays are OFF-peak ALL DAY (holiday exemption overrides
        peak windows) when `holidayExempt` is true. Holiday coverage is
        STRICT-direction: dates outside a covered year are never holidays.
      * Everything else (including full weekends) is off-peak.

    Fail CLOSED: corrupt/missing gate config or holiday calendar, invalid
    schedule data, or an unparseable evaluation instant => DeepSeek is BLOCKED
    (`gate_error`), never silently allowed. `enabled:false` in the gate config
    only disables the HTTP proxy; this dispatch gate keeps enforcing the
    owner's no-DeepSeek-at-peak rule (same as set-time-routed-model.ps1).

    Dot-sourceable: the functions below are exported and the CLI block runs only
    when the script is executed directly.

    Provider exemption (#998): vercel-routed DeepSeek (config-driven
    `exemptProviders` in gate-config.json; shipped as ["vercel"], with NO
    implicit default) is exempt from the peak gate because it bills through
    Vercel AI Gateway, not the DeepSeek API peak window. Other DeepSeek routes
    (commandcode, opencode-go, direct deepseek/*) remain subject to the peak
    gate. Exempt-provider config is fail-closed: a missing or malformed
    `exemptProviders` key => gate_error (blocked), never a silent default.

    Functions:
      Test-DeepSeekModelId           - is this provider/model id a DeepSeek model?
      Get-DeepSeekModelProvider      - extract the provider segment (lowercased)
      Test-DeepSeekProviderExempt    - is this DeepSeek model routed via an exempt provider?
      Resolve-DeepSeekGateConfigPath - locate gate-config.json in repo/install layouts
      Get-DeepSeekGateSchedule       - load + validate config/holidays (throws on any problem)
      Get-DeepSeekGateDecision       - evaluate a UTC instant against a schedule
      Get-DeepSeekGateDecisionSafe   - never throws; any error => blocked gate_error

.PARAMETER GateConfigPath
    DeepSeek gate config. Default: resolved from the script location (repo
    tools/deepseek-gate, live factory/adapters/deepseek-gate, or the module tree).

.PARAMETER AsOfUtc
    Evaluate the schedule at this UTC instant (ISO-8601 like
    '2026-12-16T02:30:00Z'; naive input is interpreted AS UTC). For deterministic
    tests and diagnostics.

.PARAMETER Now
    Alias of -AsOfUtc (parity with worker-model-select.ps1 -Now).

.PARAMETER Model
    Optional provider/model id(s) to check, e.g.
    opencode-go/deepseek-v4.1-flash. When given, the check reports blocked only
    if a DeepSeek model is requested AND DeepSeek is blocked by the schedule;
    non-DeepSeek models always pass (the gate governs DeepSeek only).

.EXAMPLE
    # Standalone schedule check (is DeepSeek allowed right now?):
    pwsh modules/factory-tools/tools/model-schedule/deepseek-peak-gate.ps1

.EXAMPLE
    # Hard pre-dispatch check for a manual/direct DeepSeek pin:
    pwsh modules/factory-tools/tools/model-schedule/deepseek-peak-gate.ps1 -Model opencode-go/deepseek-v4.1-flash
    if ($LASTEXITCODE -ne 0) { throw 'DeepSeek is blocked during peak pricing hours' }

.OUTPUTS
    JSON decision on stdout. Exit codes: 0 = DeepSeek allowed (off-peak,
    holiday exemption or provider_exempt); 3 = DeepSeek blocked (peak window or
    fail-closed gate error).

.NOTES
    Issue #304. The HTTP proxy remains the enforcement for direct
    api.deepseek.com traffic; this gate covers the opencode-go dispatch paths
    the proxy cannot see. This script never starts/stops/restarts any server
    and never touches Basalt-Ada.
#>
[CmdletBinding()]
param(
    [string]$GateConfigPath = '',
    [string]$AsOfUtc,
    [string]$Now,
    [string[]]$Model = @()
)

$ErrorActionPreference = 'Stop'

# Captured at load time: the selector dot-sources this file, so $PSScriptRoot
# inside functions called later must not be relied on. All shared state is
# $script:-scoped with a DeepSeek prefix so dot-sourcing cannot clobber the
# caller's variables.
$script:DeepSeekPeakGateDir = $PSScriptRoot
$script:DeepSeekWeekdayNames = @('Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun')
$script:DeepSeekTimeRe = '^([01]\d|2[0-3]):[0-5]\d$'
$script:DeepSeekDateRe = '^\d{4}-\d{2}-\d{2}$'
$script:DeepSeekYearRe = '^\d{4}$'
# Provider segment or model segment that names DeepSeek, e.g.
#   opencode-go/deepseek-v4.1-flash, deepseek/deepseek-chat, deepseek-reasoner
$script:DeepSeekModelRe = '(^|[/])deepseek([/.\-]|$)'
$script:DeepSeekInvariant = [System.Globalization.CultureInfo]::InvariantCulture

# ---------------------------------------------------------------- primitives --

function Convert-HhmmToSeconds {
    # 'HH:MM' -> seconds since midnight. Regex-validated by the caller.
    param([string]$Value)
    $parts = $Value.Split(':')
    return ([int]$parts[0]) * 3600 + ([int]$parts[1]) * 60
}

function Get-WeekdayName {
    # gate.py uses WEEKDAY_NAMES[day.weekday()] with Monday=0; .NET DayOfWeek
    # has Monday=1/Sunday=0, hence the +6 mod 7 mapping.
    param([datetime]$UtcDate)
    return $script:DeepSeekWeekdayNames[((([int]$UtcDate.DayOfWeek) + 6) % 7)]
}

function ConvertTo-UtcInstant {
    # Normalize any DateTime to a UTC instant using UTC fields only:
    # Utc stays, Local converts, Unspecified is documented to be AS UTC.
    param([datetime]$Value)
    if ($Value.Kind -eq [System.DateTimeKind]::Utc) { return $Value }
    if ($Value.Kind -eq [System.DateTimeKind]::Local) { return $Value.ToUniversalTime() }
    return [datetime]::SpecifyKind($Value, [System.DateTimeKind]::Utc)
}

function Test-HolidayDate {
    # $Holidays: hashtable year('yyyy') -> hashtable('yyyy-MM-dd' -> $true).
    param([hashtable]$Holidays, [datetime]$UtcDate)
    $year = $UtcDate.ToString('yyyy', $script:DeepSeekInvariant)
    $day = $UtcDate.ToString('yyyy-MM-dd', $script:DeepSeekInvariant)
    $byYear = $Holidays[$year]
    return ($null -ne $byYear -and $byYear.ContainsKey($day))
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

function Resolve-GateRelativePath {
    # Mirrors gate.py resolve_path: absolute values pass through (normalized),
    # relative values resolve against the gate-config directory.
    param([string]$BaseDir, [string]$Value)
    if ([System.IO.Path]::IsPathRooted($Value)) {
        return [System.IO.Path]::GetFullPath($Value)
    }
    return [System.IO.Path]::GetFullPath((Join-Path $BaseDir $Value))
}

function Get-PropertyNames($Object) {
    return @($Object.PSObject.Properties | ForEach-Object { $_.Name })
}

# ------------------------------------------------------------- model identity --

function Test-DeepSeekModelId {
    <# True when a provider/model id names a DeepSeek model. #>
    param([string]$ModelId)
    if ([string]::IsNullOrWhiteSpace($ModelId)) { return $false }
    return ($ModelId -match $script:DeepSeekModelRe)
}

function Get-DeepSeekModelProvider {
    <#
        Return the provider segment (lowercased) for a provider/model id.
        Examples:
          vercel/deepseek/deepseek-v4.1-flash-1214 -> vercel
          opencode-go/deepseek-v4.1-flash          -> opencode-go
          deepseek/deepseek-chat                    -> deepseek
          deepseek-v4.1-flash                       -> '' (no provider segment)
    #>
    param([string]$ModelId)
    if ([string]::IsNullOrWhiteSpace($ModelId)) { return '' }
    $trimmed = $ModelId.Trim()
    $slash = $trimmed.IndexOf('/')
    if ($slash -lt 1) { return '' }
    return $trimmed.Substring(0, $slash).Trim().ToLowerInvariant()
}

function Test-DeepSeekProviderExempt {
    <#
        True when the model's provider is in the configured exempt-provider list.
        Comparison is case-insensitive on the provider segment. Non-DeepSeek or
        provider-less ids return $false (exemption is meaningless/unsafe there).
    #>
    param([string]$ModelId, [string[]]$ExemptProviders = @())
    if (-not (Test-DeepSeekModelId $ModelId)) { return $false }
    $provider = Get-DeepSeekModelProvider $ModelId
    if ([string]::IsNullOrEmpty($provider)) { return $false }
    foreach ($p in @($ExemptProviders)) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and $provider -eq $p.Trim().ToLowerInvariant()) { return $true }
    }
    return $false
}

# ------------------------------------------------------------- path discovery --

function Resolve-DeepSeekGateConfigPath {
    <#
        Locate gate-config.json across the layouts this repo runs in. Returns
        the first EXISTING candidate; when none exists returns the preferred
        candidate so error messages name a concrete expected path (the caller
        then fails closed on the missing file).
    #>
    param([string]$ScriptDir = '', [string]$InstallRoot = '')
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($InstallRoot) {
        # source checkout / live install
        $candidates.Add((Join-Path $InstallRoot 'tools\deepseek-gate\gate-config.json'))
        # live adapter install (factory/adapters/<adapter>)
        $candidates.Add((Join-Path $InstallRoot 'factory\adapters\deepseek-gate\gate-config.json'))
        # module source tree
        $candidates.Add((Join-Path $InstallRoot 'modules\factory-adapters\adapters\deepseek-gate\gate-config.json'))
    }
    if ($ScriptDir) {
        # legacy tools/model-schedule beside tools/deepseek-gate
        $candidates.Add((Join-Path (Split-Path -Parent $ScriptDir) 'deepseek-gate\gate-config.json'))
    }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    if ($candidates.Count -gt 0) { return $candidates[0] }
    return ''
}

# ---------------------------------------------------------------- schedule ----

function Get-DeepSeekGateSchedule {
    <#
        Load and validate the DeepSeek gate config + CN holiday calendar.
        Mirrors gate.py load_config/load_holidays and
        set-time-routed-model.ps1 exactly. Throws on ANY problem: callers must
        fail closed (block DeepSeek), never guess.
    #>
    param([Parameter(Mandatory = $true)][string]$GateConfigPath)
    if ([string]::IsNullOrWhiteSpace($GateConfigPath)) {
        throw 'gate config path is empty'
    }
    if (-not (Test-Path -LiteralPath $GateConfigPath -PathType Leaf)) {
        throw "gate config not found: $GateConfigPath (the schedule has a single source; refusing to guess)"
    }

    $gateRead = Read-JsonText $GateConfigPath
    try { $gateObj = $gateRead.Text | ConvertFrom-Json }
    catch { throw "gate config is not valid JSON - refusing to evaluate: $($_.Exception.Message)" }
    if ($null -eq $gateObj -or $gateObj -isnot [pscustomobject]) {
        throw "gate config must parse to a JSON object: $GateConfigPath"
    }

    # Required keys consumed by this gate (fail closed on missing/wrong types).
    foreach ($key in @('holidayExempt', 'peakWindowsUtc', 'holidaysPath', 'exemptProviders')) {
        if (-not $gateObj.PSObject.Properties[$key]) {
            throw "gate config missing required key '$key': $GateConfigPath"
        }
    }
    $holidayExempt = $gateObj.holidayExempt
    if ($holidayExempt -isnot [bool]) { throw "gate config 'holidayExempt' must be a boolean" }
    $holidaysPathRaw = $gateObj.holidaysPath
    if ($holidaysPathRaw -isnot [string] -or -not $holidaysPathRaw.Trim()) {
        throw "gate config 'holidaysPath' must be a non-empty string"
    }
    $rawExemptProviders = $gateObj.exemptProviders
    if ($rawExemptProviders -isnot [array]) { throw "gate config 'exemptProviders' must be an array of provider names" }
    $exemptProviders = @()
    foreach ($rawProvider in $rawExemptProviders) {
        if ($rawProvider -isnot [string] -or -not $rawProvider.Trim()) {
            throw "gate config 'exemptProviders' entries must be non-empty strings"
        }
        $normalizedProvider = $rawProvider.Trim().ToLowerInvariant()
        if ($exemptProviders -contains $normalizedProvider) {
            throw "gate config 'exemptProviders' contains duplicate provider '$normalizedProvider'"
        }
        $exemptProviders += $normalizedProvider
    }
    $rawWindows = $gateObj.peakWindowsUtc
    if ($rawWindows -isnot [array]) { throw "gate config 'peakWindowsUtc' must be an array" }

    $windows = @()
    foreach ($rawWindow in $rawWindows) {
        if ($rawWindow -isnot [pscustomobject]) { throw 'peakWindowsUtc entries must be JSON objects' }
        $names = Get-PropertyNames $rawWindow
        $missing = @('days', 'startUtc', 'endUtc') | Where-Object { $names -notcontains $_ }
        if ($missing.Count -gt 0) { throw "peak window missing key(s): $($missing -join ', ')" }
        $unknown = @($names | Where-Object { $_ -notin @('days', 'startUtc', 'endUtc') })
        if ($unknown.Count -gt 0) { throw "peak window has unknown key(s): $($unknown -join ', ')" }

        $rawDays = $rawWindow.days
        if ($rawDays -isnot [array] -or $rawDays.Count -eq 0) { throw "peak window 'days' must be a non-empty array" }
        $days = @()
        foreach ($rawDay in $rawDays) {
            if ($rawDay -isnot [string] -or $rawDay -notin $script:DeepSeekWeekdayNames) {
                throw "peak window day must be one of: $($script:DeepSeekWeekdayNames -join ', ')"
            }
            if ($days -contains $rawDay) { throw "peak window 'days' contains duplicate day '$rawDay'" }
            $days += $rawDay
        }
        $startText = $rawWindow.startUtc
        $endText = $rawWindow.endUtc
        if ($startText -isnot [string] -or $startText -notmatch $script:DeepSeekTimeRe) { throw "peak window 'startUtc' must match HH:MM (24h)" }
        if ($endText -isnot [string] -or $endText -notmatch $script:DeepSeekTimeRe) { throw "peak window 'endUtc' must match HH:MM (24h)" }
        $startSec = Convert-HhmmToSeconds $startText
        $endSec = Convert-HhmmToSeconds $endText
        if ($startSec -eq $endSec) { throw "peak window startUtc and endUtc must differ" }
        if ($startSec -gt $endSec) { throw "peak windows must not cross midnight (split into two entries): $startText-$endText" }

        $windows += @{ Days = $days; StartText = $startText; EndText = $endText; StartSec = $startSec; EndSec = $endSec }
    }

    $gateDir = Split-Path -Parent (Resolve-Path -LiteralPath $GateConfigPath).Path
    $holidaysPath = Resolve-GateRelativePath $gateDir $holidaysPathRaw
    if (-not (Test-Path -LiteralPath $holidaysPath -PathType Leaf)) {
        throw "holiday calendar not found: $holidaysPath (resolved from '$holidaysPathRaw' in $GateConfigPath)"
    }

    $holRead = Read-JsonText $holidaysPath
    try { $holObj = $holRead.Text | ConvertFrom-Json }
    catch { throw "holiday calendar is not valid JSON - refusing to evaluate: $($_.Exception.Message)" }
    if ($holObj -isnot [pscustomobject]) { throw "holiday calendar must parse to a JSON object: $holidaysPath" }
    $holNames = Get-PropertyNames $holObj
    $holMissing = @('coverage', 'sources') | Where-Object { $holNames -notcontains $_ }
    if ($holMissing.Count -gt 0) { throw "holiday calendar missing key(s): $($holMissing -join ', ')" }
    $holUnknown = @($holNames | Where-Object { $_ -notin @('coverage', 'sources') })
    if ($holUnknown.Count -gt 0) { throw "holiday calendar has unknown key(s): $($holUnknown -join ', ')" }
    if ($holObj.coverage -isnot [pscustomobject]) { throw "holiday calendar 'coverage' must be an object" }
    if ($holObj.sources -isnot [pscustomobject]) { throw "holiday calendar 'sources' must be an object" }

    $holidays = @{}
    foreach ($yearProp in $holObj.coverage.PSObject.Properties) {
        $year = $yearProp.Name
        if ($year -notmatch $script:DeepSeekYearRe) { throw "holiday calendar coverage year '$year' must be a 4-digit year string" }
        $rawDates = $yearProp.Value
        if ($rawDates -isnot [array]) { throw "holiday calendar coverage['$year'] must be an array of YYYY-MM-DD strings" }
        $daySet = @{}
        foreach ($rawDate in $rawDates) {
            if ($rawDate -isnot [string] -or $rawDate -notmatch $script:DeepSeekDateRe) {
                throw "holiday calendar coverage['$year'] entry is not a YYYY-MM-DD string"
            }
            $parsed = [datetime]::MinValue
            if (-not [datetime]::TryParseExact($rawDate, 'yyyy-MM-dd', $script:DeepSeekInvariant, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
                throw "holiday calendar coverage['$year'] entry '$rawDate' is not a real calendar date"
            }
            $daySet[$rawDate] = $true
        }
        $holidays[$year] = $daySet
    }

    return [pscustomobject]@{
        GateConfigPath  = (Resolve-Path -LiteralPath $GateConfigPath).Path
        HolidaysPath    = $holidaysPath
        HolidayExempt   = $holidayExempt
        ExemptProviders = @($exemptProviders)
        Windows         = @($windows)
        Holidays        = $holidays
    }
}

# --------------------------------------------------------------- evaluation --

function New-DeepSeekGateErrorDecision {
    # Fail-closed decision: the schedule could not be evaluated -> BLOCK.
    param(
        [string]$Message,
        [string]$GateConfigPath = '',
        [datetime]$UtcInstant = [datetime]::UtcNow
    )
    $moment = ConvertTo-UtcInstant $UtcInstant
    return [pscustomobject]@{
        Allowed         = $false
        ReasonCode      = 'gate_error'
        Detail          = "DeepSeek peak gate cannot evaluate the schedule (fail-closed: DeepSeek blocked): $Message"
        Weekday         = $null
        DateUtc         = $moment.ToString('yyyy-MM-dd', $script:DeepSeekInvariant)
        MatchedWindow   = $null
        GateConfigPath  = $GateConfigPath
        HolidaysPath    = $null
        HolidayExempt   = $null
        ExemptProviders = @()
        EvaluatedAtUtc  = $moment.ToString('yyyy-MM-ddTHH:mm:ssZ', $script:DeepSeekInvariant)
    }
}

function Get-DeepSeekGateDecision {
    <#
        Decide whether DeepSeek requests at $UtcInstant may proceed. Evaluation
        order mirrors gate.py evaluate(): holiday exemption first, then peak
        windows (start-inclusive, end-exclusive), then off-peak.
    #>
    param(
        [Parameter(Mandatory = $true)]$Schedule,
        [Parameter(Mandatory = $true)][datetime]$UtcInstant
    )
    $moment = ConvertTo-UtcInstant $UtcInstant
    $weekdayName = Get-WeekdayName $moment
    $clockSec = ($moment.Hour * 3600) + ($moment.Minute * 60) + $moment.Second
    $common = @{
        Weekday         = $weekdayName
        DateUtc         = $moment.ToString('yyyy-MM-dd', $script:DeepSeekInvariant)
        GateConfigPath  = $Schedule.GateConfigPath
        HolidaysPath    = $Schedule.HolidaysPath
        HolidayExempt   = $Schedule.HolidayExempt
        ExemptProviders = @($Schedule.ExemptProviders)
        EvaluatedAtUtc  = $moment.ToString('yyyy-MM-ddTHH:mm:ssZ', $script:DeepSeekInvariant)
    }

    if ($Schedule.HolidayExempt -and (Test-HolidayDate $Schedule.Holidays $moment)) {
        return [pscustomobject]($common + @{
            Allowed       = $true
            ReasonCode    = 'holiday_exempt'
            Detail        = "CN holiday exemption overrides peak windows ($($common.DateUtc))"
            MatchedWindow = $null
        })
    }

    foreach ($window in $Schedule.Windows) {
        if ($window.Days -contains $weekdayName -and $clockSec -ge $window.StartSec -and $clockSec -lt $window.EndSec) {
            return [pscustomobject]($common + @{
                Allowed       = $false
                ReasonCode    = 'peak_window'
                Detail        = "inside peak window $($window.StartText)-$($window.EndText) UTC ($($window.Days -join ','))"
                MatchedWindow = @{ startUtc = $window.StartText; endUtc = $window.EndText; days = @($window.Days) }
            })
        }
    }

    return [pscustomobject]($common + @{
        Allowed       = $true
        ReasonCode    = 'off_peak'
        Detail        = 'outside every configured peak window'
        MatchedWindow = $null
    })
}

function Get-DeepSeekGateDecisionSafe {
    <#
        Never throws: any failure loading or evaluating the schedule returns a
        BLOCKED gate_error decision (fail closed).
    #>
    param(
        [string]$GateConfigPath,
        [datetime]$UtcInstant = [datetime]::UtcNow
    )
    try {
        $schedule = Get-DeepSeekGateSchedule -GateConfigPath $GateConfigPath
        return Get-DeepSeekGateDecision -Schedule $schedule -UtcInstant $UtcInstant
    }
    catch {
        return New-DeepSeekGateErrorDecision -Message $_.Exception.Message -GateConfigPath $GateConfigPath -UtcInstant $UtcInstant
    }
}

# --- CLI (skipped when dot-sourced) -------------------------------------------

if ($MyInvocation.InvocationName -ne '.') {
    $scriptDir = $script:DeepSeekPeakGateDir
    if ([string]::IsNullOrEmpty($scriptDir) -and $MyInvocation.MyCommand -and $MyInvocation.MyCommand.Path) {
        $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    }
    $installRoot = $scriptDir
    while ($installRoot -and -not (Test-Path -LiteralPath (Join-Path $installRoot 'orchestration'))) {
        $installRoot = Split-Path -Parent $installRoot
    }

    if ([string]::IsNullOrEmpty($GateConfigPath)) {
        $GateConfigPath = Resolve-DeepSeekGateConfigPath -ScriptDir $scriptDir -InstallRoot $installRoot
    }

    $effectiveNow = $AsOfUtc
    if (-not [string]::IsNullOrEmpty($Now)) {
        if (-not [string]::IsNullOrEmpty($AsOfUtc) -and $AsOfUtc -ne $Now) {
            $decision = New-DeepSeekGateErrorDecision -Message "-Now and -AsOfUtc were both provided with different values ('$Now' vs '$AsOfUtc'); pass one." -GateConfigPath $GateConfigPath
        }
        $effectiveNow = $Now
    }
    if (-not $decision) {
        if ([string]::IsNullOrEmpty($effectiveNow)) {
            $momentUtc = [datetime]::UtcNow
        }
        else {
            $momentDto = [datetimeoffset]::MinValue
            $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal
            if (-not [datetimeoffset]::TryParse($effectiveNow, $script:DeepSeekInvariant, $styles, [ref]$momentDto)) {
                $decision = New-DeepSeekGateErrorDecision -Message "-Now/-AsOfUtc is not a valid UTC datetime: '$effectiveNow' (expected e.g. 2026-12-16T02:30:00Z)" -GateConfigPath $GateConfigPath
            }
            else {
                $momentUtc = $momentDto.UtcDateTime
            }
        }
    }
    if (-not $decision) {
        $decision = Get-DeepSeekGateDecisionSafe -GateConfigPath $GateConfigPath -UtcInstant $momentUtc
    }

    # The gate governs DeepSeek only: non-DeepSeek models always pass.
    # Provider exemption (#998): vercel-routed DeepSeek (config-driven
    # exemptProviders, shipped as ["vercel"]) is exempt from the peak gate
    # because it bills through Vercel AI Gateway, not DeepSeek API peak pricing.
    # Fail-closed: exemptProviders is validated when loading the schedule; a bad
    # config yields gate_error (blocked) before this point.
    $deepseekModels = @($Model | Where-Object { Test-DeepSeekModelId $_ })
    $exemptProviders = @($decision.ExemptProviders)
    $exemptDeepseekModels = @()
    $nonExemptDeepseekModels = @()
    foreach ($m in $deepseekModels) {
        if (Test-DeepSeekProviderExempt -ModelId $m -ExemptProviders $exemptProviders) {
            $exemptDeepseekModels += $m
        } else {
            $nonExemptDeepseekModels += $m
        }
    }

    $allowed = [bool]$decision.Allowed
    $reasonCode = $decision.ReasonCode
    $reason = $decision.Detail
    if (@($Model).Count -gt 0 -and $deepseekModels.Count -eq 0) {
        # No DeepSeek models requested: gate does not apply.
        $allowed = $true
    }
    elseif ($deepseekModels.Count -gt 0 -and $nonExemptDeepseekModels.Count -eq 0) {
        # Every requested DeepSeek model is routed through an exempt provider.
        # Exempt from peak pricing gate regardless of schedule window.
        $allowed = $true
        $reasonCode = 'provider_exempt'
        $reason = "DeepSeek model(s) routed through exempt provider(s) ($(@($exemptProviders) -join ', ')); peak gate does not apply"
    }
    elseif ($deepseekModels.Count -gt 0 -and $exemptDeepseekModels.Count -gt 0 -and $nonExemptDeepseekModels.Count -gt 0) {
        # Mixed: exempt + non-exempt DeepSeek. Non-exempt models are still
        # subject to the schedule; block when the schedule blocks.
        if (-not [bool]$decision.Allowed) {
            $allowed = $false
            $reasonCode = $decision.ReasonCode
            $reason = "mixed DeepSeek models: exempt provider(s) allowed ($($exemptDeepseekModels -join ', ')) but non-exempt model(s) are blocked by schedule ($($nonExemptDeepseekModels -join ', ')): $($decision.Detail)"
        } else {
            $allowed = $true
        }
    }
    # else: only non-exempt DeepSeek models requested -> follow schedule decision.

    $payload = [ordered]@{
        allowed                    = $allowed
        reason_code                = $reasonCode
        reason                     = $reason
        evaluated_at_utc           = $decision.EvaluatedAtUtc
        gate_config_path           = $decision.GateConfigPath
        holidays_path              = $decision.HolidaysPath
        holiday_exempt             = $decision.HolidayExempt
        exempt_providers           = @($exemptProviders)
        weekday                    = $decision.Weekday
        matched_window             = $decision.MatchedWindow
        requested_models           = @($Model)
        deepseek_models            = @($deepseekModels)
        exempt_deepseek_models     = @($exemptDeepseekModels)
        non_exempt_deepseek_models = @($nonExemptDeepseekModels)
    }
    Write-Output ($payload | ConvertTo-Json -Depth 8)
    if ($allowed) { exit 0 }
    exit 3
}
