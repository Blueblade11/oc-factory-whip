#Requires -Version 5.1
<#
.SYNOPSIS
    Validate a dispatch model ref against configured OpenCode providers.

.DESCRIPTION
    Fail-closed validation of `<provider>/<model>[#variant]` against the
    `providers` map of opencode.json (T1116 / #1099):
      - provider key must exist in opencode.json `providers`;
      - model key must exist in that provider's `models` map;
      - trailing `#variant` is stripped before lookup (variant itself is not
        validated here; dispatch-model-string.ps1 owns syntax);
      - a missing, empty or malformed config fails closed (exit 1).

    Exit codes: 0 = resolvable, 1 = unresolvable (reason in JSON output).

    Config path resolution: -ConfigPath, then $env:OPENCODE_FACTORY_MODEL_CONFIG,
    then <home>/.config/opencode/opencode.json.

    Dot-sourceable: defines Resolve-ModelRefConfigPath, Read-ModelRefConfig and
    Test-ModelRefAgainstConfig for callers such as worker-model-select.ps1.
#>
[CmdletBinding()]
param(
    [Alias('Ref')]
    [AllowNull()][AllowEmptyString()]
    [string]$Model = '',
    [string]$ConfigPath = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

function Resolve-ModelRefConfigPath {
    param([AllowNull()][AllowEmptyString()][string]$Path = '')
    if (-not [string]::IsNullOrWhiteSpace($Path)) { return $Path }
    if (-not [string]::IsNullOrWhiteSpace($env:OPENCODE_FACTORY_MODEL_CONFIG)) {
        return ([string]$env:OPENCODE_FACTORY_MODEL_CONFIG)
    }
    $homeDir = $HOME
    if ([string]::IsNullOrWhiteSpace($homeDir)) { $homeDir = [Environment]::GetFolderPath('UserProfile') }
    return (Join-Path $homeDir '.config/opencode/opencode.json')
}

function Read-ModelRefConfig {
    # Parse opencode.json providers map. Ok=false on ANY read/parse/shape
    # failure (callers fail closed).
    param([AllowNull()][AllowEmptyString()][string]$Path = '')
    $result = [ordered]@{
        Ok         = $false
        Error      = ''
        Providers  = $null
        ConfigPath = [string]$Path
    }
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $result.Error = 'opencode config path is empty'
        return [pscustomobject]$result
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        $result.Error = "opencode config not found: $Path"
        return [pscustomobject]$result
    }
    $raw = $null
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
    } catch {
        $result.Error = "opencode config unreadable: $($_.Exception.Message)"
        return [pscustomobject]$result
    }
    if ([string]::IsNullOrWhiteSpace($raw)) {
        $result.Error = "opencode config is empty: $Path"
        return [pscustomobject]$result
    }
    $obj = $null
    try {
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $result.Error = "opencode config is malformed JSON: $($_.Exception.Message)"
        return [pscustomobject]$result
    }
    if ($null -eq $obj) {
        $result.Error = 'opencode config is malformed: empty document'
        return [pscustomobject]$result
    }
    $provProp = $obj.PSObject.Properties['providers']
    if ($null -eq $provProp -or $null -eq $provProp.Value) {
        $result.Error = 'opencode config is malformed: missing providers map'
        return [pscustomobject]$result
    }
    $providers = $provProp.Value
    if ($providers -is [System.Array] -or $providers -is [string] -or $providers.GetType().IsPrimitive) {
        $result.Error = 'opencode config is malformed: providers is not a map'
        return [pscustomobject]$result
    }
    if (@($providers.PSObject.Properties).Count -eq 0) {
        $result.Error = 'opencode config is malformed: providers map is empty'
        return [pscustomobject]$result
    }
    $result.Ok = $true
    $result.Providers = $providers
    return [pscustomobject]$result
}

function Test-ModelRefAgainstConfig {
    # Validate <provider>/<model>[#variant] against a parsed config object.
    param(
        [AllowNull()][AllowEmptyString()][string]$Model = '',
        [object]$Config = $null
    )
    $ref = if ($null -eq $Model) { '' } else { ([string]$Model).Trim() }
    $result = [ordered]@{
        valid       = $false
        ref         = $ref
        provider    = ''
        model       = ''
        variant     = ''
        reason      = ''
        config_path = if ($null -ne $Config -and $Config.PSObject.Properties['ConfigPath']) { [string]$Config.ConfigPath } else { '' }
    }
    if ($null -eq $Config -or -not [bool]$Config.Ok) {
        $err = if ($null -ne $Config -and $Config.Error) { [string]$Config.Error } else { 'opencode config unavailable' }
        $result.reason = "config unusable (fail closed): $err"
        return [pscustomobject]$result
    }
    if ([string]::IsNullOrWhiteSpace($ref)) {
        $result.reason = 'model ref is empty'
        return [pscustomobject]$result
    }
    if ($ref -match '\s') {
        $result.reason = 'model ref contains whitespace'
        return [pscustomobject]$result
    }
    # Strip optional trailing #variant (only one allowed).
    $base = $ref
    $hashCount = ([regex]::Matches($ref, '#')).Count
    if ($hashCount -gt 1) {
        $result.reason = "model ref '$ref' contains more than one #"
        return [pscustomobject]$result
    }
    if ($hashCount -eq 1) {
        $idx = $ref.LastIndexOf('#')
        $base = $ref.Substring(0, $idx)
        $result.variant = $ref.Substring($idx + 1)
        if ([string]::IsNullOrWhiteSpace($base)) {
            $result.reason = "model ref '$ref' has no provider/model before #variant"
            return [pscustomobject]$result
        }
    }
    if ($base -notmatch '^([^/]+)/(.+)$') {
        $result.reason = "model ref '$ref' is not <provider>/<model>"
        return [pscustomobject]$result
    }
    $provider = $Matches[1]
    $modelKey = $Matches[2]
    $result.provider = $provider
    $result.model = $modelKey

    # Owner ruling (#756): umbrella opencode provider is rejected outright,
    # even if it were present in a config providers map.
    if ($provider -ieq 'opencode') {
        $result.reason = "provider 'opencode' is rejected (#756 owner directive)"
        return [pscustomobject]$result
    }

    $providers = $Config.Providers
    $provProp = $null
    if ($null -ne $providers) { $provProp = $providers.PSObject.Properties[$provider] }
    if ($null -eq $provProp -or $null -eq $provProp.Value) {
        $result.reason = "provider '$provider' is not configured in opencode.json providers"
        return [pscustomobject]$result
    }
    $provObj = $provProp.Value
    $modelsProp = $null
    if ($null -ne $provObj -and $provObj.PSObject.Properties) { $modelsProp = $provObj.PSObject.Properties['models'] }
    if ($null -eq $modelsProp -or $null -eq $modelsProp.Value) {
        $result.reason = "provider '$provider' has no models map in opencode.json"
        return [pscustomobject]$result
    }
    $models = $modelsProp.Value
    if ($models -is [System.Array] -or $models -is [string] -or $models.GetType().IsPrimitive) {
        $result.reason = "opencode config is malformed: provider '$provider' models is not a map"
        return [pscustomobject]$result
    }
    $modelProp = $models.PSObject.Properties[$modelKey]
    if ($null -eq $modelProp) {
        $result.reason = "model '$modelKey' is not configured under provider '$provider' in opencode.json"
        return [pscustomobject]$result
    }
    $result.valid = $true
    $result.reason = 'resolvable in opencode.json providers'
    return [pscustomobject]$result
}

# ---- CLI (only when invoked directly, not dot-sourced) ----
if ($MyInvocation.InvocationName -eq '.') { return }

$resolvedConfigPath = Resolve-ModelRefConfigPath -Path $ConfigPath
$config = Read-ModelRefConfig -Path $resolvedConfigPath
$verdict = Test-ModelRefAgainstConfig -Model $Model -Config $config
Write-Output ($verdict | ConvertTo-Json -Depth 6)
if ($verdict.valid) { exit 0 } else { exit 1 }
