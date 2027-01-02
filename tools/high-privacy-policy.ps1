#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic high-privacy (PII) dispatch policy evaluator (T1108 / #1084; D-247).

.DESCRIPTION
    Reads docs/registries/high-privacy-dispatch.json and answers, fail-closed:
      * is a project on the high-privacy project allowlist (-Project)?
      * may a model be dispatched for high-privacy work at time -Now?
        - on-prem local allowlist models (basalt/qwen4-local) are allowed;
        - obsolete models (basalt/qwen4-workers) are ALWAYS rejected;
        - remote models are allowed ONLY when listed in zdr_allowlist with a
          parseable expires_at that is still in the future; an expired or
          missing expiry is rejected (verify-and-renew, never assume ZDR).

    Read-only: never writes policy, config, cooldown or servers. Provider-agnostic
    code; every model identity lives in the registry content, not here.

    Dot-sourceable: helper functions are exported, the CLI runs only when the
    script is executed directly.

.EXAMPLE
    pwsh tools/high-privacy-policy.ps1 -Project "F:\Opencode Projects\canada-immigration" -Json

.EXAMPLE
    pwsh tools/high-privacy-policy.ps1 -Model "opencode-go/iceman-contributor-free" -Now "2026-12-31T12:00:00Z" -Json
#>
[CmdletBinding()]
param(
    [string]$PolicyPath = '',
    [string]$Project = '',
    [string]$Model = '',
    [string]$Now = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

function Get-HighPrivacyPolicy {
    # Loads and validates the high-privacy registry. Throws on any structural
    # problem so callers fail closed instead of silently allowing dispatch.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'high-privacy policy path is empty' }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "high-privacy policy registry not found: $Path" }
    $raw = [System.IO.File]::ReadAllText($Path).TrimStart([char]0xFEFF)
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "high-privacy policy registry is empty: $Path" }
    try { $doc = $raw | ConvertFrom-Json }
    catch { throw "high-privacy policy registry is not valid JSON ($Path): $($_.Exception.Message)" }
    if ($null -eq $doc -or $doc -isnot [pscustomobject]) { throw "high-privacy policy registry must be a JSON object: $Path" }
    $schemaProp = $doc.PSObject.Properties['schema_version']
    if (-not $schemaProp -or [string]$schemaProp.Value -ne '1.0') {
        throw "high-privacy policy registry schema_version must be '1.0': $Path"
    }
    foreach ($listName in @('local_allowed_models', 'obsolete_models', 'zdr_allowlist')) {
        $prop = $doc.PSObject.Properties[$listName]
        if (-not $prop -or $null -eq $prop.Value) { throw "high-privacy policy registry is missing '$listName': $Path" }
    }
    $projProp = $doc.PSObject.Properties['high_privacy_projects']
    if (-not $projProp -or $null -eq $projProp.Value) { throw "high-privacy policy registry is missing 'high_privacy_projects': $Path" }
    return $doc
}

function Get-HighPrivacyBaseModelId {
    # Strip a '#variant' thinking suffix so allowlist/obsolete matching is base-aware.
    param([string]$ModelId)
    if ([string]::IsNullOrWhiteSpace($ModelId)) { return '' }
    if ($ModelId -match '^(.*)#[^#]+$') { return $Matches[1] }
    return $ModelId
}

function ConvertTo-HighPrivacyUtc {
    # PS5.1/PS7-safe UTC conversion; returns $null on unparseable input.
    param($Value)
    if ($null -eq $Value) { return $null }
    try {
        if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime() }
        if ($Value -is [DateTime]) { return ([DateTimeOffset]$Value).ToUniversalTime() }
        $s = [string]$Value
        if ([string]::IsNullOrWhiteSpace($s)) { return $null }
        return [DateTimeOffset]::Parse($s, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal).ToUniversalTime()
    } catch { return $null }
}

function Get-HighPrivacyProjectEntry {
    # Returns the allowlist entry matching -ProjectInput (name, full path, or
    # path leaf), or $null when the project is not listed as high-privacy.
    param([object]$Policy, [string]$ProjectInput)
    if ($null -eq $Policy -or [string]::IsNullOrWhiteSpace($ProjectInput)) { return $null }
    $needle = $ProjectInput.Trim().TrimEnd('\', '/')
    if ([string]::IsNullOrWhiteSpace($needle)) { return $null }
    $needleSlash = $needle -replace '\\', '/'
    $needleLeaf = ($needleSlash -split '/')[-1]
    $prop = $Policy.PSObject.Properties['high_privacy_projects']
    if (-not $prop -or $null -eq $prop.Value) { return $null }
    foreach ($entry in @($prop.Value)) {
        if ($null -eq $entry) { continue }
        if ($entry -is [string]) {
            $cand = $entry.Trim()
            if (-not $cand) { continue }
            $candSlash = $cand -replace '\\', '/'
            $candLeaf = ($candSlash -split '/')[-1]
            if (($candSlash -ieq $needleSlash) -or ($cand -ieq $needle) -or ($cand -ieq $needleLeaf) -or ($candLeaf -ieq $needleLeaf -and $cand -notmatch '[/\\]')) { return $entry }
        } else {
            $name = ''
            $np = $entry.PSObject.Properties['name']
            if ($np -and $null -ne $np.Value) { $name = ([string]$np.Value).Trim() }
            if ($name -and (($name -ieq $needle) -or ($name -ieq $needleSlash) -or ($name -ieq $needleLeaf))) { return $entry }
            $pp = $entry.PSObject.Properties['paths']
            if ($pp -and $null -ne $pp.Value) {
                foreach ($p in @($pp.Value)) {
                    $ps = ([string]$p).Trim()
                    if (-not $ps) { continue }
                    $psSlash = ($ps -replace '\\', '/').TrimEnd('/')
                    if (($psSlash -ieq $needleSlash) -or ($ps -ieq $needle)) { return $entry }
                }
            }
        }
    }
    return $null
}

function Test-HighPrivacyProject {
    # True when the supplied project matches the high-privacy allowlist.
    param([object]$Policy, [string]$ProjectInput)
    return ($null -ne (Get-HighPrivacyProjectEntry -Policy $Policy -ProjectInput $ProjectInput))
}

function Get-HighPrivacyModelVerdict {
    # Fail-closed allow/deny for one model at one instant.
    # Returns ordered hash: allowed, kind ('local'/'zdr'/'obsolete'/'not_zdr'/
    # 'zdr_expired'/'zdr_expiry_invalid'/'invalid'), reason, model, base_model.
    param([object]$Policy, [string]$ModelId, [DateTimeOffset]$Instant)
    $base = Get-HighPrivacyBaseModelId $ModelId
    $result = [ordered]@{
        allowed    = $false
        kind       = 'invalid'
        reason     = ''
        model      = $ModelId
        base_model = $base
        expires_at = $null
    }
    if ([string]::IsNullOrWhiteSpace($base)) {
        $result.reason = 'empty model id cannot be validated for high-privacy dispatch'
        return $result
    }
    if ($null -eq $Policy) {
        $result.reason = 'high-privacy policy unavailable (fail closed)'
        return $result
    }
    # Obsolete models are rejected for EVERY high-privacy dispatch, even if a
    # future allowlist edit mistakenly lists them.
    $obsoleteProp = $Policy.PSObject.Properties['obsolete_models']
    if ($obsoleteProp -and $null -ne $obsoleteProp.Value) {
        foreach ($o in @($obsoleteProp.Value)) {
            if ($null -eq $o) { continue }
            $om = if ($o -is [string]) { [string]$o } else { [string]$o.PSObject.Properties['model'].Value }
            if (-not $om) { continue }
            if ((Get-HighPrivacyBaseModelId $om) -ieq $base) {
                $result.kind = 'obsolete'
                $result.reason = "model '$base' is obsolete for high-privacy dispatch (D-247)"
                return $result
            }
        }
    }
    $localProp = $Policy.PSObject.Properties['local_allowed_models']
    if ($localProp -and $null -ne $localProp.Value) {
        foreach ($l in @($localProp.Value)) {
            if ($null -eq $l) { continue }
            $lm = if ($l -is [string]) { [string]$l } else { [string]$l.PSObject.Properties['model'].Value }
            if (-not $lm) { continue }
            if ((Get-HighPrivacyBaseModelId $lm) -ieq $base) {
                $result.allowed = $true
                $result.kind = 'local'
                $result.reason = "on-prem local allowlist model '$base' (D-247)"
                return $result
            }
        }
    }
    $zdrProp = $Policy.PSObject.Properties['zdr_allowlist']
    if ($zdrProp -and $null -ne $zdrProp.Value) {
        foreach ($z in @($zdrProp.Value)) {
            if ($null -eq $z) { continue }
            $zm = if ($z -is [string]) { [string]$z } else { [string]$z.PSObject.Properties['model'].Value }
            if (-not $zm) { continue }
            if ((Get-HighPrivacyBaseModelId $zm) -ine $base) { continue }
            $expRaw = $null
            if ($z -isnot [string]) {
                $ep = $z.PSObject.Properties['expires_at']
                if ($ep) { $expRaw = $ep.Value }
            }
            $exp = ConvertTo-HighPrivacyUtc $expRaw
            if ($null -eq $exp) {
                $result.kind = 'zdr_expiry_invalid'
                $result.reason = "ZDR allowlist entry for '$base' has no parseable expires_at (fail closed; verify and renew)"
                return $result
            }
            $result.expires_at = $exp.ToUniversalTime().ToString('o')
            if ($exp -le $Instant) {
                $result.kind = 'zdr_expired'
                $result.reason = "ZDR verification for '$base' expired at $($result.expires_at) (now $($Instant.ToUniversalTime().ToString('o'))); re-verify before high-privacy dispatch"
                return $result
            }
            $result.allowed = $true
            $result.kind = 'zdr'
            $result.reason = "verified-ZDR allowlist model '$base' (expires $($result.expires_at))"
            return $result
        }
    }
    $result.kind = 'not_zdr'
    $result.reason = "model '$base' is not on the high-privacy local/ZDR allowlist (D-247)"
    return $result
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $PolicyPath) {
        $PolicyPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'docs\registries\high-privacy-dispatch.json'
    }
    $instant = if ($Now) { ConvertTo-HighPrivacyUtc $Now } else { [DateTimeOffset]::UtcNow }
    if ($null -eq $instant) { $instant = [DateTimeOffset]::UtcNow }
    try {
        $policy = Get-HighPrivacyPolicy -Path $PolicyPath
    } catch {
        Write-Output "[high-privacy-policy] ERROR: $($_.Exception.Message)"
        exit 2
    }
    $projectListed = $null
    if ($Project) { $projectListed = Test-HighPrivacyProject -Policy $policy -ProjectInput $Project }
    $verdict = $null
    $exitCode = 0
    if ($Model) {
        $verdict = Get-HighPrivacyModelVerdict -Policy $policy -ModelId $Model -Instant $instant
        if (-not $verdict.allowed) { $exitCode = 3 }
    }
    if ($Json) {
        [ordered]@{
            policy_path        = $PolicyPath
            checked_at         = $instant.ToUniversalTime().ToString('o')
            project            = $Project
            project_listed     = $projectListed
            model              = $Model
            model_verdict      = $verdict
            high_privacy_active = $(if ($Project) { [bool]$projectListed } else { $null })
        } | ConvertTo-Json -Depth 8
    } else {
        Write-Output ("[high-privacy-policy] policy={0} project_listed={1}" -f $PolicyPath, $projectListed)
        if ($verdict) {
            Write-Output ("[high-privacy-policy] model={0} allowed={1} kind={2} reason={3}" -f $verdict.model, $verdict.allowed, $verdict.kind, $verdict.reason)
        }
    }
    exit $exitCode
}
