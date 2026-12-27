#Requires -Version 5.1
<#
.SYNOPSIS
    Provider-agnostic role model pool resolver (T532 / #683).

.DESCRIPTION
    Reads the role model pool from a content registry (never from hardcoded
    model defaults in this shipped tool) and selects an eligible model for a
    constrained role ('verifier' or 'explorer') under cool-off / exclusion:
      * free rotation entries first, then local fallback entries, in order;
      * models with an active cool_off_until or named in -ExcludeModel are skipped;
      * any model declared forbidden by the pool content is refused (fail closed);
      * when no candidate remains, escalation is reported (exit 3);
      * chain entries carry '#low'/'#none' thinking-default suffixes where the
        provider exposes the variant (T915 / #832 owner directive 2026-12-26);
        cooldown/exclusion/config matching is base-model-id aware.

    Optionally validates the configured agents.<role>.model in an OpenCode
    config against the same pool (-ConfigPath); an out-of-pool pin fails closed
    (exit 5). Read-only: never edits configs, cooldown state or servers.

    Dot-sourceable: helper functions are exported, the CLI runs only when the
    script is executed directly.

.EXAMPLE
    pwsh tools/role-model-pool.ps1 -Role verifier -Json

.EXAMPLE
    pwsh tools/role-model-pool.ps1 -Role explorer -CooldownStatePath <state.json> -Json
#>
[CmdletBinding()]
param(
    [ValidateSet('verifier', 'explorer')]
    [string]$Role = 'verifier',
    [string]$PoolPath = '',
    [string]$ConfigPath = '',
    [string]$CooldownStatePath = '',
    [string[]]$ExcludeModel = @(),
    [string]$Now = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

function Get-RolePoolDocument {
    # Loads and validates the registry content; no model identities live here.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'role pool path is empty'
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "role pool registry not found: $Path"
    }
    $raw = [System.IO.File]::ReadAllText($Path).TrimStart([char]0xFEFF)
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "role pool registry is empty: $Path" }
    try { $doc = $raw | ConvertFrom-Json }
    catch { throw "role pool registry is not valid JSON ($Path): $($_.Exception.Message)" }
    if ($null -eq $doc -or $doc -isnot [pscustomobject]) { throw "role pool registry must be a JSON object: $Path" }
    $schemaProp = $doc.PSObject.Properties['schema_version']
    if (-not $schemaProp -or [string]$schemaProp.Value -ne '1.0') {
        throw "role pool registry schema_version must be '1.0': $Path"
    }
    $rolesProp = $doc.PSObject.Properties['roles']
    if (-not $rolesProp -or $null -eq $rolesProp.Value -or $rolesProp.Value -isnot [pscustomobject]) {
        throw "role pool registry must define a 'roles' object: $Path"
    }
    return $doc
}

function Get-RoleBaseModelId {
    # T915 (#832): strip a '#variant' thinking suffix (if present) so
    # cooldown/exclusion/config pins keyed on the base provider/model id still
    # match variant-suffixed role chain entries.
    param([string]$ModelId)
    if ([string]::IsNullOrWhiteSpace($ModelId)) { return '' }
    if ($ModelId -match '^(.*)#[^#]+$') { return $Matches[1] }
    return $ModelId
}

function Get-RoleModelPool {
    # Returns @{ Role; FreeRotation; LocalFallback; Chain; Forbidden }.
    # Fails closed if forbidden entries appear in the selectable chain or if
    # either list is empty or contains non-strings / duplicates.
    param([string]$RoleName, [string]$Path)

    $doc = Get-RolePoolDocument -Path $Path
    $roleProp = $doc.roles.PSObject.Properties[$RoleName]
    if (-not $roleProp -or $null -eq $roleProp.Value -or $roleProp.Value -isnot [pscustomobject]) {
        throw "role '$RoleName' is not defined in role pool registry: $Path"
    }
    $entry = $roleProp.Value

    function Read-StringList {
        param($Container, [string]$Key, [string]$Context)
        $prop = $Container.PSObject.Properties[$Key]
        if (-not $prop -or $null -eq $prop.Value) { throw "$Context is missing '$Key'" }
        $items = @($prop.Value)
        if ($items.Count -eq 0) { throw "$Context '$Key' must not be empty" }
        $out = @()
        foreach ($item in $items) {
            if ($item -isnot [string] -or [string]::IsNullOrWhiteSpace($item)) {
                throw "$Context '$Key' entries must be non-empty strings"
            }
            if ($out -contains $item) { throw "$Context '$Key' contains duplicate '$item'" }
            $out += $item
        }
        return $out
    }

    $free = @(Read-StringList $entry 'free_rotation' "role '$RoleName'")
    $local = @(Read-StringList $entry 'local_fallback' "role '$RoleName'")
    $forbiddenProp = $entry.PSObject.Properties['forbidden']
    $forbidden = @()
    if ($forbiddenProp -and $null -ne $forbiddenProp.Value) {
        foreach ($item in @($forbiddenProp.Value)) {
            if ($item -is [string] -and -not [string]::IsNullOrWhiteSpace($item)) { $forbidden += $item }
        }
    }
    $chain = @($free) + @($local)
    $chainBases = @($chain | ForEach-Object { Get-RoleBaseModelId ([string]$_) })
    foreach ($bad in $forbidden) {
        if (($chain -contains $bad) -or ($chainBases -contains (Get-RoleBaseModelId $bad))) {
            throw "pool hygiene violation: forbidden model '$bad' is present in role '$RoleName' chain"
        }
    }
    return [pscustomobject]@{
        Role         = $RoleName
        FreeRotation = $free
        LocalFallback = $local
        Forbidden    = $forbidden
        Chain        = $chain
    }
}

function Get-CoolOffModels {
    # Reads worker-model-cooldown.json shape: { models: { <id>: { cool_off_until } } }.
    # Returns active (not yet expired) cooling model IDs. Corrupt state is
    # ignored with an empty result (advisory, matching the selector contract).
    param([string]$Path, [DateTimeOffset]$Instant)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return @()
    }
    try {
        $raw = [System.IO.File]::ReadAllText($Path).TrimStart([char]0xFEFF)
        $doc = $raw | ConvertFrom-Json
        $modelsProp = $doc.PSObject.Properties['models']
        if (-not $modelsProp -or $null -eq $modelsProp.Value) { return @() }
        $active = @()
        foreach ($p in $modelsProp.Value.PSObject.Properties) {
            $untilProp = $p.Value.PSObject.Properties['cool_off_until']
            if (-not $untilProp) { continue }
            # PS7 ConvertFrom-Json turns ISO-8601 strings into [DateTime];
            # cast directly instead of re-parsing a localized [string].
            $rawUntil = $untilProp.Value
            if ($rawUntil -is [DateTimeOffset]) { $until = $rawUntil }
            elseif ($rawUntil -is [DateTime]) { $until = [DateTimeOffset]$rawUntil }
            else { $until = [DateTimeOffset]::Parse([string]$rawUntil, [System.Globalization.CultureInfo]::InvariantCulture) }
            if ($until -gt $Instant) { $active += [string]$p.Name }
        }
        return $active
    }
    catch { return @() }
}

function Get-RoleCooldownSelection {
    # Deterministic, read-only role-pool selection under cool-off / exclusion.
    param(
        [ValidateSet('verifier', 'explorer')]
        [string]$RoleName,
        [string]$Path,
        [string]$ConfigFile = '',
        [string]$CooldownFile = '',
        [string[]]$Excluded = @(),
        [DateTimeOffset]$Instant
    )

    $pool = Get-RoleModelPool -RoleName $RoleName -Path $Path
    $cooling = @(Get-CoolOffModels -Path $CooldownFile -Instant $Instant)
    $excludedList = @()
    foreach ($m in @($Excluded)) {
        if ($m -is [string]) {
            foreach ($part in ($m -split ',')) {
                $trimmed = $part.Trim("'", '"', ' ')
                if ($trimmed) { $excludedList += $trimmed }
            }
        }
    }
    $blocked = @($cooling) + @($excludedList) + @($pool.Forbidden)
    $blockedSet = @{}
    foreach ($b in $blocked) { if ($b -is [string] -and $b) { $blockedSet[$b] = $true } }
    $allowed = @()
    foreach ($candidate in $pool.Chain) {
        # T915 (#832): match cooldown/exclusion/forbidden keys on the exact
        # candidate or its base provider/model id (variant-suffixed chains).
        $hit = $blockedSet.ContainsKey([string]$candidate)
        if (-not $hit) {
            $base = Get-RoleBaseModelId ([string]$candidate)
            if ($blockedSet.ContainsKey($base)) { $hit = $true }
        }
        if (-not $hit) { $allowed += $candidate }
    }
    $selected = if ($allowed.Count -gt 0) { [string]$allowed[0] } else { $null }

    $configuredModel = $null
    $configuredAllowed = $null
    if (-not [string]::IsNullOrWhiteSpace($ConfigFile)) {
        if (-not (Test-Path -LiteralPath $ConfigFile -PathType Leaf)) {
            throw "config not found: $ConfigFile"
        }
        $cfgText = [System.IO.File]::ReadAllText($ConfigFile).TrimStart([char]0xFEFF)
        try { $cfg = $cfgText | ConvertFrom-Json }
        catch { throw "config is not valid JSON ($ConfigFile): $($_.Exception.Message)" }
        $agentsProp = $cfg.PSObject.Properties['agents']
        $roleProp = if ($agentsProp) { $agentsProp.Value.PSObject.Properties[$RoleName] } else { $null }
        $modelProp = if ($roleProp -and $roleProp.Value) { $roleProp.Value.PSObject.Properties['model'] } else { $null }
        if (-not $modelProp) { throw "config is missing agents.$RoleName.model: $ConfigFile" }
        $configuredModel = [string]$modelProp.Value
        # T915 (#832): config pins may be bare base ids or '#variant' suffixed;
        # compare on base id so either form validates against the pool.
        $configuredBase = Get-RoleBaseModelId $configuredModel
        $chainBases = @($pool.Chain | ForEach-Object { Get-RoleBaseModelId ([string]$_) })
        $forbiddenBases = @($pool.Forbidden | ForEach-Object { Get-RoleBaseModelId ([string]$_) })
        $configuredAllowed = (($pool.Chain -contains $configuredModel) -or ($chainBases -contains $configuredBase)) -and ($forbiddenBases -notcontains $configuredBase)
    }

    return [ordered]@{
        role               = $RoleName
        pool_path          = $Path
        checked_at         = $Instant.ToUniversalTime().ToString('o')
        fallback_chain     = @($pool.Chain)
        free_rotation      = @($pool.FreeRotation)
        local_fallback     = @($pool.LocalFallback)
        forbidden          = @($pool.Forbidden)
        active_cooldown    = @($cooling)
        excluded_models    = @($excludedList)
        allowed_candidates = @($allowed)
        selected_model     = $selected
        escalate           = ($null -eq $selected)
        configured_model   = $configuredModel
        configured_allowed = $configuredAllowed
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    if (-not $PoolPath) {
        $PoolPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'docs\registries\role-model-pool.json'
    }
    $instant = if ($Now) { [DateTimeOffset]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture) } else { [DateTimeOffset]::UtcNow }
    try {
        $result = Get-RoleCooldownSelection -RoleName $Role -Path $PoolPath -ConfigFile $ConfigPath -CooldownFile $CooldownStatePath -Excluded $ExcludeModel -Instant $instant
    }
    catch {
        Write-Output "[role-model-pool] ERROR: $($_.Exception.Message)"
        exit 2
    }
    if ($Json) {
        $result | ConvertTo-Json -Depth 8
    }
    else {
        Write-Output ("[role-model-pool] role={0} selected={1} allowed={2} cooling={3}" -f `
            $result.role, $(if ($result.selected_model) { $result.selected_model } else { '<none>' }), `
            @($result.allowed_candidates).Count, @($result.active_cooldown).Count)
        Write-Output ("[role-model-pool] chain={0}" -f (@($result.fallback_chain) -join ','))
        if ($result.escalate) { Write-Output '[role-model-pool] pool exhausted - escalate to owner' }
        if ($null -ne $result.configured_model) {
            Write-Output ("[role-model-pool] configured={0} allowed={1}" -f $result.configured_model, $result.configured_allowed)
        }
    }
    if ($null -ne $result.configured_allowed -and -not $result.configured_allowed) { exit 5 }
    if ($result.escalate) { exit 3 }
    exit 0
}
