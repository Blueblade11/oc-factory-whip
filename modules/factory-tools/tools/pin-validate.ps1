#Requires -Version 5.1
<#
.SYNOPSIS
    Pre-dispatch model-pin validation (T464 / issue #589, Class 1).

.DESCRIPTION
    Fail-closed validation of a worker model pin before dispatch:
      - registry lookup in docs/registries/worker-models (infinite-quota-registry.json
        + cheaper-models-audit.json);
      - deprecation / disabled-state check where the registry records it
        (deprecated/disabled/removed eligibility_status or flags);
      - (optional) cooldown-state check.

    A pin that is absent from every registry (e.g. the deprecated
    subq-savant-1.4-free / disabled subq-savant-1.5) is REJECTED, so a known-bad
    pin is never dispatched. Local (basalt/*, llama-local/*) pins are always
    valid (they are not registry-tracked).

    Two modes:
      * single pin : -Model <provider/model>  -> JSON verdict + exit code
        (0 = valid, 1 = invalid).
      * chain      : -Chain <a,b,...>        -> filters the chain, advancing to
        the next valid pin; emits valid_chain + dropped + selected_model.
        Exit 0 if at least one valid pin remains, 1 otherwise.

    Dot-sourceable: defines Test-ModelPin (and helpers) for callers such as
    worker-model-select.ps1.

    Read-only: never mutates the registry or cooldown state.
#>
[CmdletBinding()]
param(
    [string]$Model = '',
    [Alias('Chain')]
    [string[]]$Pins = @(),
    [string]$RegistryDir = 'docs/registries/worker-models',
    [string]$CooldownStatePath = '',
    [string]$Now = $null,
    [switch]$SkipCooldown,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

function Get-PinUtcNow {
    if ($Now) { return [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) }
    return [DateTime]::UtcNow
}

function Resolve-PinRegistryDir {
    param([string]$Dir)
    if ([System.IO.Path]::IsPathRooted($Dir)) { return $Dir }
    $cwdCandidate = Join-Path (Get-Location).Path $Dir
    if (Test-Path -LiteralPath $cwdCandidate) { return $cwdCandidate }
    # module layout fallback
    $scriptRoot = Split-Path -Parent $PSScriptRoot
    $repoRoot = $scriptRoot
    if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
        $repoRoot = Split-Path -Parent (Split-Path -Parent $scriptRoot)
    }
    $repoCandidate = Join-Path $repoRoot $Dir
    if (Test-Path -LiteralPath $repoCandidate) { return $repoCandidate }
    return $cwdCandidate
}

function Test-PinDeprecatedOrDisabled {
    # Returns $true when the registry entry records a deprecated/disabled/removed
    # state. Checks the fields the registry (may) carry; absent fields => not.
    param($Entry)
    if ($null -eq $Entry) { return $false }
    # eligibility_status markers
    $es = ''
    if ($Entry.PSObject.Properties['eligibility_status']) { $es = [string]$Entry.eligibility_status }
    foreach ($bad in @('disabled', 'deprecated', 'removed', 'workspace-disabled', 'workspace_disabled')) {
        if ($es -ieq $bad) { return $true }
    }
    foreach ($fld in @('deprecated', 'disabled', 'removed', 'workspace_access_disabled')) {
        if ($Entry.PSObject.Properties[$fld]) {
            $v = $Entry.$fld
            if ($v -is [bool]) { if ($v) { return $true } }
            elseif ($null -ne $v) {
                $s = [string]$v
                if ($s -match '^(true|1|yes|disabled|deprecated|removed)$') { return $true }
            }
        }
    }
    # caveats text
    if ($Entry.PSObject.Properties['caveats']) {
        $cav = @($Entry.caveats) -join ' '
        if ($cav -match 'deprecat|disabled|removed|workspace access') { return $true }
    }
    if ($Entry.PSObject.Properties['evidence']) {
        $ev = [string]$Entry.evidence
        if ($ev -match 'deprecat|disabled|removed|workspace access') { return $true }
    }
    return $false
}

function Test-ModelPin {
    # Validates a single model pin. Returns an [ordered] verdict hashtable.
    param(
        [Parameter(Mandatory = $true)][string]$Pin,
        [string]$RegistryDir = 'docs/registries/worker-models',
        [string]$CooldownStatePath = '',
        [DateTime]$NowUtc = [DateTime]::UtcNow,
        [switch]$SkipCooldown
    )
    $rd = Resolve-PinRegistryDir $RegistryDir
    $pin = $Pin.Trim()
    $result = [ordered]@{
        model   = $pin
        valid   = $false
        reason  = ''
        source  = ''
        registry_status = $null
        cooldown_active = $false
        checked_at = $NowUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    }

    if ([string]::IsNullOrWhiteSpace($pin)) {
        $result.reason = 'empty pin'
        return $result
    }
    if ($pin -notmatch '/') {
        $result.reason = 'pin must be provider/model'
        return $result
    }
    $provider = $pin.Split('/')[0]
    $modelId = $pin.Substring($provider.Length + 1)

    # Local providers are not registry-tracked -> always valid.
    if ($provider -in @('basalt', 'llama-local')) {
        $result.valid = $true
        $result.reason = 'local provider (not registry-tracked)'
        $result.source = 'local'
        return $result
    }

    if ($provider -ne 'opencode-go') {
        # Unknown provider: no registry to check -> valid (registry does not track it).
        $result.valid = $true
        $result.reason = 'provider not registry-tracked'
        $result.source = 'unknown-provider'
        return $result
    }

    # opencode-go: look up in infinite-quota registry first.
    $infPath = Join-Path $rd 'infinite-quota-registry.json'
    $cheapPath = Join-Path $rd 'cheaper-models-audit.json'
    $foundEntry = $null
    $foundIn = ''
    if (Test-Path -LiteralPath $infPath) {
        try {
            $inf = (Get-Content -LiteralPath $infPath -Raw) | ConvertFrom-Json
            if ($inf -and $inf.entries) {
                foreach ($e in $inf.entries) {
                    if ([string]$e.model_id -eq $modelId -and [string]$e.provider -eq 'opencode-go') {
                        $foundEntry = $e
                        $foundIn = 'infinite-quota-registry'
                        break
                    }
                }
            }
        } catch {
            # corrupt registry => fail closed for this pin
            $result.reason = "registry unreadable: $($_.Exception.Message)"
            return $result
        }
    }
    # cheaper audit (paid models)
    $inCheap = $false
    if (-not $foundEntry -and (Test-Path -LiteralPath $cheapPath)) {
        try {
            $cheap = (Get-Content -LiteralPath $cheapPath -Raw) | ConvertFrom-Json
            if ($cheap -and $cheap.top_three) {
                foreach ($t in $cheap.top_three) {
                    if ([string]$t.model_id -eq $modelId -and [string]$t.provider -eq 'opencode-go') {
                        $inCheap = $true
                        $foundIn = 'cheaper-models-audit'
                        break
                    }
                }
            }
        } catch {
            $result.reason = "registry unreadable: $($_.Exception.Message)"
            return $result
        }
    }

    if (-not $foundEntry -and -not $inCheap) {
        $result.valid = $false
        $result.reason = 'pin not found in any registry (deprecated/removed/disabled or never recorded)'
        $result.source = 'registry-miss'
        return $result
    }

    if ($foundEntry) {
        $result.registry_status = [string]$foundEntry.eligibility_status
        if (Test-PinDeprecatedOrDisabled $foundEntry) {
            $result.valid = $false
            $result.reason = 'registry marks pin deprecated/disabled/removed'
            $result.source = $foundIn
            return $result
        }
        $result.source = $foundIn
    } else {
        $result.source = $foundIn
        $result.registry_status = 'paid-audit'
    }

    # cooldown check
    if (-not $SkipCooldown -and $CooldownStatePath) {
        $cdPath = $CooldownStatePath
        if (-not [System.IO.Path]::IsPathRooted($cdPath)) {
            $cdPath = Join-Path (Get-Location).Path $cdPath
            if (-not (Test-Path -LiteralPath $cdPath)) {
                # try repo root
            }
        }
        if (Test-Path -LiteralPath $cdPath) {
            try {
                $cdRaw = [System.IO.File]::ReadAllText($cdPath)
                if (-not [string]::IsNullOrWhiteSpace($cdRaw)) {
                    $cdObj = $cdRaw | ConvertFrom-Json
                    if ($cdObj.models) {
                        $prop = $cdObj.models.PSObject.Properties[$pin]
                        if ($prop) {
                            $until = $null
                            try {
                                $until = [DateTime]::Parse([string]$prop.Value.cool_off_until, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                            } catch { $until = $null }
                            if ($until -and $until -gt $NowUtc) {
                                $result.cooldown_active = $true
                                $result.valid = $false
                                $result.reason = "pin cooling off until $($until.ToString('yyyy-MM-ddTHH:mm:ssZ'))"
                                return $result
                            }
                        }
                    }
                }
            } catch {
                # corrupt cooldown => ignore (do not block)
            }
        }
    }

    $result.valid = $true
    if (-not $result.reason) { $result.reason = 'pin present in registry and not deprecated/disabled' }
    return $result
}

# ---- CLI (only when invoked directly, not dot-sourced) ----
if ($MyInvocation.InvocationName -eq '.') { return }

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
if (-not $RegistryDir) { $RegistryDir = 'docs/registries/worker-models' }
$nowUtc = Get-PinUtcNow
if (-not $CooldownStatePath) { $CooldownStatePath = '' }

# single pin mode
if ($Model) {
    $v = Test-ModelPin -Pin $Model -RegistryDir $RegistryDir -CooldownStatePath $CooldownStatePath -NowUtc $nowUtc -SkipCooldown:$SkipCooldown
    $v.checked_at = $nowUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $jsonOut = $v | ConvertTo-Json -Depth 10
    Write-Output $jsonOut
    if ($v.valid) { exit 0 } else { exit 1 }
}

# chain mode
if ($Pins -and $Pins.Count -gt 0) {
    # Chain may arrive as a single comma string.
    $pinList = @()
    foreach ($c in $Pins) {
        foreach ($p in ($c -split ',')) {
            $t2 = $p.Trim()
            if ($t2) { $pinList += $t2 }
        }
    }
    $validChain = @()
    $dropped = @()
    foreach ($p in $pinList) {
        $v = Test-ModelPin -Pin $p -RegistryDir $RegistryDir -CooldownStatePath $CooldownStatePath -NowUtc $nowUtc -SkipCooldown:$SkipCooldown
        if ($v.valid) { $validChain += $p }
        else {
            $dropped += [ordered]@{ model = $p; reason = $v.reason }
        }
    }
    $selected = $null
    if ($validChain.Count -gt 0) { $selected = $validChain[0] }
    $out = [ordered]@{
        input_chain   = $pinList
        valid_chain   = $validChain
        dropped       = $dropped
        selected_model = $selected
        all_invalid   = ($validChain.Count -eq 0)
        checked_at     = $nowUtc.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    Write-Output ($out | ConvertTo-Json -Depth 10)
    if ($validChain.Count -gt 0) { exit 0 } else { exit 1 }
}

# no input: usage error
Write-Error 'pin-validate: provide -Model <pin> or -Chain <pins>'
exit 2