#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic agent model-pin override guard (T1115 / #1098, D-254).

.DESCRIPTION
    Scans an OpenCode config (opencode.json) for `agents.<name>.model` pins and
    cross-checks every pin against an owner-approved allow-list registry
    (docs/registries/agent-model-pins-allowlist.json). Per-agent model pins in
    opencode.json silently override dispatch-time model selection, so any pin
    that is not owner-approved is a violation.

    Cooldown-aware (T1147 / #1274): every pin is also checked against the
    worker cooldown registry (orchestration/state/worker-model-cooldown.json).
    A pin naming a model with an ACTIVE hard cooldown (models.<pin>.
    cool_off_until in the future) or a selection-blocking soft backoff
    (soft_backoffs.<pin>.soft_backoff_until in the future, blocks_selection
    default true) is a violation even when allow-listed: the pin would steer
    dispatch back onto a cooling/exhausted model (the #1274 429-loop vector).
    Registry ABSENT => no cooldown recorded anywhere => no cooldown violation
    (fresh checkouts have no runtime state). Registry present but UNREADABLE
    (malformed JSON / non-object root / read error) => fail closed: FAIL with
    exit 1 and -Fix refuses to write.

    Deterministic, 0-inference, read-only by default:
      * exit 0 = PASS (no pins, or every pin is allow-listed and not cooling)
      * exit 1 = FAIL (any non-allow-listed pin; any pin on a cooling/exhausted
                       model; malformed JSON; duplicate keys; non-string model;
                       allow-list registry missing/malformed; cooldown registry
                       unreadable; cooldown helper missing)
      * exit 2 = usage / argument error

    -Fix mode removes offending model keys from the config (non-allow-listed
    pins AND pins on cooling models - removal defers to the cooldown-aware
    dispatch-time selector), with a timestamped backup under
    <config dir>\backups\check-agent-model-pins\opencode.json.<stamp>.bak,
    an atomic temp+move write and a read-back validation (parse + re-scan).
    -Fix refuses to touch a config that fails closed (malformed/duplicate keys,
    unreadable cooldown registry) and exits 1 with the errors. -Fix is
    idempotent: a clean config is never written and no backup is created.

    Never touches a server or basalt config; never writes unless -Fix is given.

.PARAMETER ConfigPath
    opencode.json to scan. Default: <home>/.config/opencode/opencode.json.
    Tests always pass a temp fixture copy.

.PARAMETER RegistryPath
    Allow-list registry JSON. Default: <repo>\docs\registries\agent-model-pins-allowlist.json
    (repo root = parent of the tools directory holding this script).

.PARAMETER CooldownRegistryPath
    Worker cooldown registry JSON (T1147 / #1274). Default:
    <repo>\orchestration\state\worker-model-cooldown.json (gitignored runtime
    state; absent in fresh checkouts => no cooldown state recorded => PASS).
    Tests always pass a temp fixture registry. Also accepted as
    --CooldownRegistryPath.

.PARAMETER Fix
    Remove offending agents.*.model keys: non-allow-listed pins AND pins on
    cooling/exhausted models (backup first, atomic write, read-back
    validation). Also accepted as --Fix.

.PARAMETER Json
    Emit machine-readable JSON on stdout; the human summary goes to stderr.

.PARAMETER Help
    Print usage and exit 2.

.OUTPUTS
    Exit codes: 0 = PASS, 1 = FAIL, 2 = usage error.
#>

$ErrorActionPreference = 'Stop'

function Show-Usage {
    $text = @(
        'Usage: check-agent-model-pins.ps1 [-ConfigPath <opencode.json>] [-RegistryPath <allowlist.json>] [-CooldownRegistryPath <cooldown.json>] [-Fix] [-Json]'
        '  Deterministic 0-inference guard (T1115 / #1098; cooldown-aware T1147 / #1274). Exit 0 = PASS, 1 = FAIL, 2 = usage error.'
        '  Fails when any agents.*.model pin is non-allow-listed OR names a model with an active cooldown/quota exhaustion.'
        '  -Fix removes offending agents.*.model keys after a timestamped backup + read-back validation.'
    ) -join "`n"
    [Console]::Error.WriteLine($text)
}

function Write-UsageError {
    param([string]$Message)
    $obj = [ordered]@{
        verdict      = 'USAGE'
        configPath   = ''
        registryPath = ''
        cooldown     = $null
        pinCount     = 0
        pins         = @()
        violations   = @()
        errors       = @($Message)
        fixed        = $false
        backupPath   = ''
        reason       = $Message
    }
    $json = ($obj | ConvertTo-Json -Depth 6 -Compress)
    [Console]::Error.WriteLine("[USAGE] check-agent-model-pins: $Message")
    [Console]::Error.WriteLine("GUARD_JSON=$json")
    Show-Usage
    exit 2
}

# -------------------------------------------------------------------------
# Manual argument parsing: deterministic exit 2 on both Windows PowerShell 5.1
# and PowerShell 7 for any bad/unknown switch.
# -------------------------------------------------------------------------
$ConfigPath = ''
$RegistryPath = ''
$CooldownRegistryPath = ''
$FixMode = $false
$AsJson = $false
$i = 0
while ($i -lt $args.Count) {
    $arg = [string]$args[$i]
    $name = $arg
    $inlineValue = $null
    $eq = $arg.IndexOf('=')
    if ($arg.StartsWith('-') -and $eq -gt 1) {
        $name = $arg.Substring(0, $eq)
        $inlineValue = $arg.Substring($eq + 1)
    }
    switch ($name) {
        '-ConfigPath' {
            if ($null -ne $inlineValue) { $ConfigPath = $inlineValue; $i++ }
            else {
                if (($i + 1) -ge $args.Count) { Write-UsageError '-ConfigPath requires a value' }
                $ConfigPath = [string]$args[$i + 1]
                $i += 2
            }
        }
        '-RegistryPath' {
            if ($null -ne $inlineValue) { $RegistryPath = $inlineValue; $i++ }
            else {
                if (($i + 1) -ge $args.Count) { Write-UsageError '-RegistryPath requires a value' }
                $RegistryPath = [string]$args[$i + 1]
                $i += 2
            }
        }
        { $_ -in '-CooldownRegistryPath', '--CooldownRegistryPath' } {
            if ($null -ne $inlineValue) { $CooldownRegistryPath = $inlineValue; $i++ }
            else {
                if (($i + 1) -ge $args.Count) { Write-UsageError "$name requires a value" }
                $CooldownRegistryPath = [string]$args[$i + 1]
                $i += 2
            }
        }
        '-Fix' { $FixMode = $true; $i++ }
        '--Fix' { $FixMode = $true; $i++ }
        '-Json' { $AsJson = $true; $i++ }
        '-Help' { Write-UsageError 'help requested' }
        '--help' { Write-UsageError 'help requested' }
        default { Write-UsageError "unknown or malformed argument '$arg'" }
    }
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$configPathGiven = -not [string]::IsNullOrWhiteSpace($ConfigPath)
if (-not $configPathGiven) {
    $homeDir = $HOME
    if ([string]::IsNullOrEmpty($homeDir)) { $homeDir = [Environment]::GetFolderPath('UserProfile') }
    $ConfigPath = Join-Path $homeDir '.config/opencode/opencode.json'
}
if ([string]::IsNullOrWhiteSpace($RegistryPath)) {
    $RegistryPath = Join-Path $repoRoot 'docs/registries/agent-model-pins-allowlist.json'
}
if ([string]::IsNullOrWhiteSpace($CooldownRegistryPath)) {
    $CooldownRegistryPath = Join-Path $repoRoot 'orchestration/state/worker-model-cooldown.json'
}

# -------------------------------------------------------------------------
# Cooldown helper (T1147 / #1274): dot-source the canonical module copy.
# Missing helper = fail closed (the guard cannot prove pins are cooldown-safe).
# One fixed "now" for the whole run keeps the evaluation deterministic.
# -------------------------------------------------------------------------
$cooldownHelperPath = Join-Path $repoRoot 'modules/factory-tools/tools/model-pin-cooldown.ps1'
$cooldownHelperError = ''
try {
    if (-not (Test-Path -LiteralPath $cooldownHelperPath -PathType Leaf)) {
        throw "cooldown helper not found: $cooldownHelperPath"
    }
    . $cooldownHelperPath
}
catch {
    $cooldownHelperError = $_.Exception.Message
}
$script:GuardNowUtc = [datetime]::UtcNow

# -------------------------------------------------------------------------
# JSON text scanner: detects duplicate keys (ConvertFrom-Json collapses them
# silently) and gives exact member spans for surgical -Fix removal.
# -------------------------------------------------------------------------
function Get-StringSpan {
    # Index of the closing quote (inclusive) for the JSON string starting at
    # $QuoteIndex; escape aware. Returns $null when unterminated.
    param([string]$Text, [int]$QuoteIndex)
    $j = $QuoteIndex + 1
    while ($j -lt $Text.Length) {
        $c = $Text[$j]
        if ($c -eq '\') { $j += 2; continue }
        if ($c -eq '"') { return @{ Start = $QuoteIndex; End = $j } }
        $j++
    }
    return $null
}

function ConvertFrom-JsonStringLiteral {
    param([string]$Raw)
    if ($Raw.IndexOf('\') -lt 0) { return $Raw }
    $sb = New-Object System.Text.StringBuilder
    $p = 0
    while ($p -lt $Raw.Length) {
        $ch = $Raw[$p]
        if ($ch -eq '\' -and ($p + 1) -lt $Raw.Length) {
            $n = [string]$Raw[$p + 1]
            switch ($n) {
                '"' { [void]$sb.Append('"'); $p += 2 }
                '\' { [void]$sb.Append('\'); $p += 2 }
                '/' { [void]$sb.Append('/'); $p += 2 }
                'b' { [void]$sb.Append([char]8); $p += 2 }
                'f' { [void]$sb.Append([char]12); $p += 2 }
                'n' { [void]$sb.Append([char]10); $p += 2 }
                'r' { [void]$sb.Append([char]13); $p += 2 }
                't' { [void]$sb.Append([char]9); $p += 2 }
                'u' {
                    if (($p + 6) -le $Raw.Length) {
                        $hex = $Raw.Substring($p + 2, 4)
                        $code = 0
                        $okHex = [int]::TryParse($hex, [System.Globalization.NumberStyles]::HexNumber, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$code)
                        if ($okHex) { [void]$sb.Append([char]$code); $p += 6 }
                        else { [void]$sb.Append($n); $p += 2 }
                    }
                    else { [void]$sb.Append($n); $p += 2 }
                }
                default { [void]$sb.Append($n); $p += 2 }
            }
        }
        else { [void]$sb.Append($ch); $p++ }
    }
    return $sb.ToString()
}

function Skip-JsonWs {
    param([string]$Text, [int]$Index)
    $k = $Index
    while ($k -lt $Text.Length -and [char]::IsWhiteSpace($Text[$k])) { $k++ }
    return $k
}

function Get-JsonValueEnd {
    # Index just past the JSON value starting at $Start. -1 when unterminated.
    param([string]$Text, [int]$Start)
    if ($Start -ge $Text.Length) { return -1 }
    $c = $Text[$Start]
    if ($c -eq '"') {
        $span = Get-StringSpan $Text $Start
        if ($null -eq $span) { return -1 }
        return $span.End + 1
    }
    if ($c -eq '{' -or $c -eq '[') {
        $depth = 0
        $k = $Start
        while ($k -lt $Text.Length) {
            $ch = $Text[$k]
            if ($ch -eq '"') {
                $span = Get-StringSpan $Text $k
                if ($null -eq $span) { return -1 }
                $k = $span.End + 1
                continue
            }
            if ($ch -eq '{' -or $ch -eq '[') { $depth++ }
            elseif ($ch -eq '}' -or $ch -eq ']') {
                $depth--
                if ($depth -eq 0) { return $k + 1 }
            }
            $k++
        }
        return -1
    }
    $k = $Start
    while ($k -lt $Text.Length) {
        $ch = $Text[$k]
        if ([char]::IsWhiteSpace($ch) -or $ch -eq ',' -or $ch -eq '}' -or $ch -eq ']') { break }
        $k++
    }
    return $k
}

function Get-DirectMembers {
    # All direct members of the JSON object starting at $OpenIndex (the '{').
    # Returns ordered hashtables: Key; KeyStart; KeyEnd; ValueStart; ValueEnd;
    # IsString; StringValue. Duplicate keys are all returned (no collapsing).
    param([string]$Text, [int]$OpenIndex)
    $members = New-Object System.Collections.Generic.List[object]
    $k = $OpenIndex + 1
    while ($true) {
        $k = Skip-JsonWs $Text $k
        if ($k -ge $Text.Length) { break }
        if ($Text[$k] -eq '}') { break }
        if ($Text[$k] -eq ',') { $k++; continue }
        if ($Text[$k] -ne '"') { throw "malformed JSON object member at index $k" }
        $kspan = Get-StringSpan $Text $k
        if ($null -eq $kspan) { throw "unterminated JSON string key at index $k" }
        $key = ConvertFrom-JsonStringLiteral $Text.Substring($kspan.Start + 1, $kspan.End - $kspan.Start - 1)
        $colon = Skip-JsonWs $Text ($kspan.End + 1)
        if ($colon -ge $Text.Length -or $Text[$colon] -ne ':') { throw "malformed JSON member '$key' (missing ':')" }
        $vs = Skip-JsonWs $Text ($colon + 1)
        if ($vs -ge $Text.Length) { throw "malformed JSON member '$key' (missing value)" }
        $isString = ($Text[$vs] -eq '"')
        $ve = Get-JsonValueEnd $Text $vs
        if ($ve -lt 0) { throw "unterminated JSON value for member '$key'" }
        $stringValue = $null
        if ($isString) { $stringValue = ConvertFrom-JsonStringLiteral $Text.Substring($vs + 1, ($ve - 1) - ($vs + 1)) }
        $members.Add([ordered]@{
            Key         = $key
            KeyStart    = $kspan.Start
            KeyEnd      = ($kspan.End + 1)
            ValueStart  = $vs
            ValueEnd    = $ve
            IsString    = $isString
            StringValue = $stringValue
        })
        $k = $ve
    }
    return @($members.ToArray())
}

function Get-RootOpenIndex {
    param([string]$Text)
    $k = Skip-JsonWs $Text 0
    if ($k -ge $Text.Length -or $Text[$k] -ne '{') { throw 'config root is not a JSON object' }
    return $k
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

# -------------------------------------------------------------------------
# Registry (allow-list) loading. Missing or malformed registry fails closed.
# -------------------------------------------------------------------------
function Read-AllowListRegistry {
    # Returns @{ Allowed = @(@{agent;model}); Errors = @(); Loaded = [bool] }
    $result = @{ Allowed = @(); Errors = @(); Loaded = $false }
    if (-not (Test-Path -LiteralPath $RegistryPath -PathType Leaf)) {
        $result.Errors += "allow-list registry not found: $RegistryPath"
        return $result
    }
    $parsed = $null
    try {
        $raw = [System.IO.File]::ReadAllText($RegistryPath)
        $raw = $raw.TrimStart([char]0xFEFF)
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $result.Errors += "allow-list registry malformed JSON: $($_.Exception.Message)"
        return $result
    }
    if ($null -eq $parsed -or $parsed -isnot [pscustomobject]) {
        $result.Errors += 'allow-list registry root is not a JSON object'
        return $result
    }
    $entriesProp = $parsed.PSObject.Properties['entries']
    if ($null -eq $entriesProp -or $null -eq $entriesProp.Value) {
        $result.Errors += "allow-list registry has no 'entries' array: $RegistryPath"
        return $result
    }
    $allowed = New-Object System.Collections.Generic.List[object]
    $idx = 0
    foreach ($e in @($entriesProp.Value)) {
        $idx++
        if ($null -eq $e -or $e -isnot [pscustomobject]) {
            $result.Errors += "allow-list registry entry #$idx is not an object"
            continue
        }
        $agentVal = $null
        $modelVal = $null
        $reasonVal = $null
        $dateVal = $null
        $ap = $e.PSObject.Properties['agent']; if ($null -ne $ap) { $agentVal = $ap.Value }
        $mp = $e.PSObject.Properties['model']; if ($null -ne $mp) { $modelVal = $mp.Value }
        $rp = $e.PSObject.Properties['reason']; if ($null -ne $rp) { $reasonVal = $rp.Value }
        $dp = $e.PSObject.Properties['owner_date']; if ($null -ne $dp) { $dateVal = $dp.Value }
        if ($agentVal -isnot [string] -or [string]::IsNullOrWhiteSpace($agentVal)) {
            $result.Errors += "allow-list registry entry #$idx has missing/invalid 'agent'"
            continue
        }
        if ($modelVal -isnot [string] -or [string]::IsNullOrWhiteSpace($modelVal)) {
            $result.Errors += "allow-list registry entry #$idx ($($agentVal)) has missing/invalid 'model'"
            continue
        }
        if ($reasonVal -isnot [string] -or [string]::IsNullOrWhiteSpace($reasonVal)) {
            $result.Errors += "allow-list registry entry #$idx ($($agentVal)) has missing/invalid 'reason'"
            continue
        }
        if ($dateVal -isnot [string] -or [string]::IsNullOrWhiteSpace($dateVal)) {
            $result.Errors += "allow-list registry entry #$idx ($($agentVal)) has missing/invalid 'owner_date'"
            continue
        }
        $allowed.Add(@{ Agent = $agentVal.Trim(); Model = $modelVal.Trim() })
    }
    $result.Allowed = @($allowed.ToArray())
    $result.Loaded = ($result.Errors.Count -eq 0)
    return $result
}

# -------------------------------------------------------------------------
# Config scan: collect agents.<name>.model pins and structural errors.
# -------------------------------------------------------------------------
function Get-ConfigPins {
    # Returns @{ Pins = @(@{agent;model;keyStart;valueEnd}); Errors = @() }
    param([string]$Text)
    $pins = New-Object System.Collections.Generic.List[object]
    $errors = New-Object System.Collections.Generic.List[string]

    $rootOpen = Get-RootOpenIndex $Text
    $rootMembers = @(Get-DirectMembers -Text $Text -OpenIndex $rootOpen)

    # duplicate top-level key detection (any key, not just agents)
    $seenTop = @{}
    foreach ($m in $rootMembers) {
        $k = [string]$m.Key
        if ($seenTop.ContainsKey($k)) { $errors.Add("duplicate top-level key '$k'") | Out-Null }
        else { $seenTop[$k] = $true }
    }

    $agentsMembers = @($rootMembers | Where-Object { $_.Key -ceq 'agents' })
    if ($agentsMembers.Count -eq 0) { return @{ Pins = @(); Errors = @($errors.ToArray()) } }
    if ($agentsMembers.Count -gt 1) {
        $errors.Add("duplicate top-level agents key ($($agentsMembers.Count) occurrences)") | Out-Null
        return @{ Pins = @(); Errors = @($errors.ToArray()) }
    }
    $agentsOpen = [int]$agentsMembers[0].ValueStart
    if ($agentsOpen -ge $Text.Length -or $Text[$agentsOpen] -ne '{') {
        $errors.Add('agents is not a JSON object') | Out-Null
        return @{ Pins = @(); Errors = @($errors.ToArray()) }
    }
    $agentEntries = @(Get-DirectMembers -Text $Text -OpenIndex $agentsOpen)

    $seenAgents = @{}
    foreach ($entry in $agentEntries) {
        $agentName = [string]$entry.Key
        if ($seenAgents.ContainsKey($agentName)) {
            $errors.Add("duplicate agents.$agentName key") | Out-Null
            continue
        }
        $seenAgents[$agentName] = $true
        $agentOpen = [int]$entry.ValueStart
        if ($agentOpen -ge $Text.Length -or $Text[$agentOpen] -ne '{') {
            $errors.Add("agents.$agentName is not a JSON object") | Out-Null
            continue
        }
        $props = @(Get-DirectMembers -Text $Text -OpenIndex $agentOpen)
        $modelHits = @($props | Where-Object { $_.Key -ceq 'model' })
        if ($modelHits.Count -eq 0) { continue }
        if ($modelHits.Count -gt 1) {
            $errors.Add("duplicate agents.$agentName.model key ($($modelHits.Count) occurrences)") | Out-Null
            continue
        }
        $hit = $modelHits[0]
        if (-not [bool]$hit.IsString) {
            $errors.Add("agents.$agentName.model is not a JSON string") | Out-Null
            continue
        }
        $pins.Add(@{
            Agent     = $agentName
            Model     = [string]$hit.StringValue
            KeyStart  = [int]$hit.KeyStart
            KeyEnd    = [int]$hit.KeyEnd
            ValueEnd  = [int]$hit.ValueEnd
        })
    }
    return @{ Pins = @($pins.ToArray()); Errors = @($errors.ToArray()) }
}

function Test-PinAllowListed {
    param([string]$AgentName, [string]$ModelValue, $Registry)
    foreach ($entry in @($Registry.Allowed)) {
        if (([string]$entry.Agent) -ieq $AgentName.Trim() -and ([string]$entry.Model) -ieq $ModelValue.Trim()) { return $true }
    }
    return $false
}

function Get-PinCooldownStateSafe {
    # Cooldown state of one pin against the registry, normalized for the guard.
    # Returns @{ States; Status; Active; Kind; Until; Reason }.
    # A missing helper or an unreadable registry is reported, never swallowed
    # (T1147 / #1274 fail-closed).
    param([string]$ModelValue)
    if ($cooldownHelperError) {
        return [pscustomobject]@{
            Status = 'helper-missing'
            Active = $false
            Kind   = ''
            Until  = $null
            Reason = $cooldownHelperError
        }
    }
    $state = Get-ModelPinCooldownState -Pin $ModelValue -RegistryPath $CooldownRegistryPath -Now $script:GuardNowUtc
    return [pscustomobject]@{
        Status = [string]$state.Status
        Active = [bool]$state.Active
        Kind   = [string]$state.Kind
        Until  = $state.Until
        Reason = [string]$state.Reason
    }
}

function Test-PinOffending {
    # A pin must be removed by -Fix when it is non-allow-listed OR names a
    # model with an active cooldown/quota exhaustion (removal defers to the
    # cooldown-aware dispatch-time selector).
    param([string]$AgentName, [string]$ModelValue, $Registry)
    if (-not (Test-PinAllowListed -AgentName $AgentName -ModelValue $ModelValue -Registry $Registry)) { return $true }
    $cd = Get-PinCooldownStateSafe -ModelValue $ModelValue
    return [bool]$cd.Active
}

function Remove-PinMember {
    # Surgically removes the JSON member spanning KeyStart..ValueEnd from $Text,
    # handling the neighbouring comma, and returns the new text.
    param([string]$Text, [int]$KeyStart, [int]$ValueEnd)
    $start = $KeyStart
    $end = $ValueEnd
    $after = Skip-JsonWs $Text $end
    if ($after -lt $Text.Length -and $Text[$after] -eq ',') {
        $end = $after + 1
    }
    else {
        # last member: remove the separating comma before the key (if any)
        $before = $start - 1
        while ($before -ge 0 -and [char]::IsWhiteSpace($Text[$before])) { $before-- }
        if ($before -ge 0 -and $Text[$before] -eq ',') { $start = $before }
    }
    return ($Text.Substring(0, $start) + $Text.Substring($end))
}

# -------------------------------------------------------------------------
# Main evaluation
# -------------------------------------------------------------------------
$registry = Read-AllowListRegistry
$configExists = Test-Path -LiteralPath $ConfigPath -PathType Leaf
$errors = New-Object System.Collections.Generic.List[string]
$pins = @()
$rawText = ''
$hasBom = $false

foreach ($re in @($registry.Errors)) { $errors.Add([string]$re) | Out-Null }
if ($cooldownHelperError) { $errors.Add("cooldown helper unavailable: $cooldownHelperError") | Out-Null }

if ($configExists) {
    try {
        $read = Read-JsonText $ConfigPath
        $rawText = $read.Text
        $hasBom = [bool]$read.HasBom
        $parsed = $null
        try { $parsed = $rawText | ConvertFrom-Json -ErrorAction Stop }
        catch { throw "malformed JSON: $($_.Exception.Message)" }
        if ($null -eq $parsed -or $parsed -isnot [pscustomobject]) { throw 'config root is not a JSON object' }
        $scan = Get-ConfigPins -Text $rawText
        $pins = @($scan.Pins)
        foreach ($se in @($scan.Errors)) { $errors.Add([string]$se) | Out-Null }
    }
    catch {
        $errors.Add($_.Exception.Message) | Out-Null
    }
}
elseif ($configPathGiven) {
    # An explicitly supplied config that does not exist is a caller error /
    # fail-closed condition: the guard cannot prove there are no pins.
    $errors.Add("config not found: $ConfigPath") | Out-Null
}
# Default config absent (no opencode.json): no agents => no pins => PASS.

$pinsReport = New-Object System.Collections.Generic.List[object]
$violations = New-Object System.Collections.Generic.List[object]
$cooldownReports = New-Object System.Collections.Generic.List[object]
$cooldownRegistryStatus = 'ok'
if ($cooldownHelperError) { $cooldownRegistryStatus = 'helper-missing' }
elseif (-not (Test-Path -LiteralPath $CooldownRegistryPath -PathType Leaf)) { $cooldownRegistryStatus = 'absent' }
$cooldownErrorAdded = $false
foreach ($pin in $pins) {
    $allowed = Test-PinAllowListed -AgentName $pin.Agent -ModelValue $pin.Model -Registry $registry
    $cd = Get-PinCooldownStateSafe -ModelValue $pin.Model
    if ($cd.Status -eq 'unreadable' -or $cd.Status -eq 'helper-missing') {
        if (-not $cooldownErrorAdded) {
            $errors.Add("cooldown registry check failed ($($cd.Status)): $($cd.Reason)") | Out-Null
            $cooldownErrorAdded = $true
        }
        if ($cd.Status -eq 'unreadable') { $cooldownRegistryStatus = 'unreadable' }
    }
    $untilIso = if ($cd.Until) { $cd.Until.ToString('yyyy-MM-ddTHH:mm:ssZ') } else { '' }
    $cooldownReports.Add([ordered]@{
        agent  = $pin.Agent
        model  = $pin.Model
        status = $cd.Status
        active = [bool]$cd.Active
        kind   = $cd.Kind
        until  = $untilIso
        reason = $cd.Reason
    }) | Out-Null
    $pinsReport.Add([ordered]@{
        agent       = $pin.Agent
        model       = $pin.Model
        allowListed = [bool]$allowed
    }) | Out-Null
    if (-not $allowed -or $cd.Active) {
        $violations.Add([ordered]@{
            agent          = $pin.Agent
            model          = $pin.Model
            allowListed    = [bool]$allowed
            cooldownActive = [bool]$cd.Active
            cooldownKind   = $cd.Kind
            cooldownUntil  = $untilIso
            cooldownReason = $cd.Reason
        }) | Out-Null
    }
}

$fixed = $false
$backupPath = ''
$fixError = ''
if ($FixMode -and $errors.Count -eq 0 -and $violations.Count -gt 0) {
    $backupDir = Join-Path (Split-Path -Parent $ConfigPath) 'backups\check-agent-model-pins'
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss')
    $backupName = "opencode.json.$stamp.bak"
    try {
        if (-not (Test-Path -LiteralPath $backupDir)) { New-Item -ItemType Directory -Path $backupDir -Force | Out-Null }
        $candidate = Join-Path $backupDir $backupName
        $suffix = 1
        while (Test-Path -LiteralPath $candidate) {
            $suffix++
            $candidate = Join-Path $backupDir ("opencode.json.$stamp-$suffix.bak")
        }
        $backupPath = $candidate
        $originalBytes = [System.IO.File]::ReadAllBytes($ConfigPath)
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllBytes($backupPath, $originalBytes)
        # verify backup read-back matches the original bytes
        $backupBytes = [System.IO.File]::ReadAllBytes($backupPath)
        if ($backupBytes.Length -ne $originalBytes.Length) { throw 'backup length mismatch after write' }
        for ($b = 0; $b -lt [Math]::Min($backupBytes.Length, 4096); $b++) {
            if ($backupBytes[$b] -ne $originalBytes[$b]) { throw 'backup content mismatch after write' }
        }

        # Surgical multi-pass removal: rescan and remove the first offending pin
        # until none remain (offsets stay valid per pass).
        $newText = $rawText
        $safety = 0
        while ($true) {
            $safety++
            if ($safety -gt 100) { throw 'fix loop safety bound exceeded' }
            $scanNow = Get-ConfigPins -Text $newText
            if (@($scanNow.Errors).Count -gt 0) { throw "re-scan errors: $(@($scanNow.Errors) -join '; ')" }
            $offending = $null
            foreach ($p in @($scanNow.Pins)) {
                if (Test-PinOffending -AgentName $p.Agent -ModelValue $p.Model -Registry $registry) {
                    $offending = $p
                    break
                }
            }
            if ($null -eq $offending) { break }
            $newText = Remove-PinMember -Text $newText -KeyStart ([int]$offending.KeyStart) -ValueEnd ([int]$offending.ValueEnd)
        }

        $temp = "$ConfigPath.tmp.$PID"
        try {
            $bytesToWrite = if ($hasBom) { (New-Object System.Text.UTF8Encoding($true)).GetBytes($newText) }
                else { $utf8NoBom.GetBytes($newText) }
            [System.IO.File]::WriteAllBytes($temp, $bytesToWrite)
            # read-back validation of the temp file: valid JSON + zero violations
            $tempRead = Read-JsonText $temp
            $tempParsed = $null
            try { $tempParsed = $tempRead.Text | ConvertFrom-Json -ErrorAction Stop }
            catch { throw "post-edit read-back failed: $($_.Exception.Message)" }
            if ($null -eq $tempParsed -or $tempParsed -isnot [pscustomobject]) { throw 'post-edit read-back: root is not a JSON object' }
            $tempScan = Get-ConfigPins -Text $tempRead.Text
            if (@($tempScan.Errors).Count -gt 0) { throw "post-edit read-back errors: $(@($tempScan.Errors) -join '; ')" }
            foreach ($p in @($tempScan.Pins)) {
                if (Test-PinOffending -AgentName $p.Agent -ModelValue $p.Model -Registry $registry) {
                    throw "post-edit read-back: offending pin still present (agents.$($p.Agent).model)"
                }
            }
            Move-Item -LiteralPath $temp -Destination $ConfigPath -Force
        }
        finally {
            if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue }
        }

        # post-move read-back on the real config; restore from backup on failure
        $finalRead = Read-JsonText $ConfigPath
        $finalOk = $false
        try {
            $finalParsed = $finalRead.Text | ConvertFrom-Json -ErrorAction Stop
            $finalScan = Get-ConfigPins -Text $finalRead.Text
            $finalOk = ($null -ne $finalParsed) -and (@($finalScan.Errors).Count -eq 0)
            if ($finalOk) {
                foreach ($p in @($finalScan.Pins)) {
                    if (Test-PinOffending -AgentName $p.Agent -ModelValue $p.Model -Registry $registry) { $finalOk = $false }
                }
            }
        }
        catch { $finalOk = $false }
        if (-not $finalOk) {
            Copy-Item -LiteralPath $backupPath -Destination $ConfigPath -Force
            throw "post-move read-back failed; config restored from backup $backupPath"
        }
        $fixed = $true
        $pins = @()
        $pinsReport = New-Object System.Collections.Generic.List[object]
        $violations = New-Object System.Collections.Generic.List[object]
        $cooldownReports = New-Object System.Collections.Generic.List[object]
        # refresh pins from the fixed config for the report
        $fixedScan = Get-ConfigPins -Text $finalRead.Text
        foreach ($pin in @($fixedScan.Pins)) {
            $allowed = Test-PinAllowListed -AgentName $pin.Agent -ModelValue $pin.Model -Registry $registry
            $cd = Get-PinCooldownStateSafe -ModelValue $pin.Model
            $untilIso = if ($cd.Until) { $cd.Until.ToString('yyyy-MM-ddTHH:mm:ssZ') } else { '' }
            $cooldownReports.Add([ordered]@{
                agent  = $pin.Agent
                model  = $pin.Model
                status = $cd.Status
                active = [bool]$cd.Active
                kind   = $cd.Kind
                until  = $untilIso
                reason = $cd.Reason
            }) | Out-Null
            $pinsReport.Add([ordered]@{
                agent       = $pin.Agent
                model       = $pin.Model
                allowListed = [bool]$allowed
            }) | Out-Null
        }
    }
    catch {
        $fixError = $_.Exception.Message
        $errors.Add("fix failed: $fixError") | Out-Null
    }
}

$verdict = if ($errors.Count -eq 0 -and $violations.Count -eq 0) { 'PASS' } else { 'FAIL' }
$exitCode = if ($verdict -eq 'PASS') { 0 } else { 1 }
$coolingCount = @($violations | Where-Object { $_.cooldownActive }).Count
$reason = ''
if ($errors.Count -gt 0) {
    $reason = ($errors.ToArray()) -join '; '
}
elseif ($violations.Count -gt 0) {
    $allowParts = @()
    $cooldownParts = @()
    foreach ($v in $violations) {
        $label = "agents.$($v.agent).model='$($v.model)'"
        if (-not $v.allowListed) { $allowParts += $label }
        if ($v.cooldownActive) { $cooldownParts += "$label ($($v.cooldownKind) cooldown until $($v.cooldownUntil))" }
    }
    $reasonParts = @()
    if ($allowParts.Count -gt 0) {
        $reasonParts += "non-allow-listed agent model pin(s): $($allowParts -join ', '); remediation: run tools/check-agent-model-pins.ps1 -Fix (removes offending pins after backup) or obtain owner approval and add the entry to docs/registries/agent-model-pins-allowlist.json"
    }
    if ($cooldownParts.Count -gt 0) {
        $reasonParts += "agent model pin(s) name a cooling/exhausted model: $($cooldownParts -join ', '); remediation: run tools/check-agent-model-pins.ps1 -Fix (removes the pins so dispatch-time selection picks a non-cooled model) or wait for the cooldown to expire"
    }
    $reason = $reasonParts -join '; '
}
elseif ($fixed) {
    $reason = "removed offending pins (non-allow-listed and/or cooling); backup at $backupPath"
}
elseif (-not $configExists) {
    $reason = 'config not found (no agent model pins to check)'
}
else {
    $reason = "all $($pinsReport.Count) agent model pin(s) allow-listed and not cooling"
}

$result = [ordered]@{
    verdict      = $verdict
    configPath   = $ConfigPath
    registryPath = $RegistryPath
    cooldown     = [ordered]@{
        registryPath = $CooldownRegistryPath
        status       = $cooldownRegistryStatus
        activeCount  = $coolingCount
        pins         = @($cooldownReports.ToArray())
    }
    pinCount     = $pinsReport.Count
    pins         = @($pinsReport.ToArray())
    violations   = @($violations.ToArray())
    errors       = @($errors.ToArray())
    fixed        = [bool]$fixed
    backupPath   = $backupPath
    reason       = $reason
}
$json = $result | ConvertTo-Json -Depth 6 -Compress
$human = "[$verdict] check-agent-model-pins: pins=$($pinsReport.Count) violations=$($violations.Count) cooling=$coolingCount fixed=$($fixed) cooldown=$cooldownRegistryStatus reason=$reason"

if ($AsJson) {
    [Console]::Error.WriteLine($human)
    $enc = New-Object System.Text.UTF8Encoding($false)
    $bytes = $enc.GetBytes($json)
    $stream = [System.Console]::OpenStandardOutput()
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
}
else {
    Write-Output $human
    if ($violations.Count -gt 0) {
        foreach ($v in $violations) {
            $detail = ''
            if (-not $v.allowListed) { $detail += ' [non-allow-listed]' }
            if ($v.cooldownActive) { $detail += " [cooldown: $($v.cooldownKind) until $($v.cooldownUntil)]" }
            Write-Output "  VIOLATION agents.$($v.agent).model = $($v.model)$detail"
        }
    }
    if ($errors.Count -gt 0) {
        foreach ($e in $errors) { Write-Output "  ERROR $e" }
    }
    Write-Output "GUARD_JSON=$json"
}
exit $exitCode
