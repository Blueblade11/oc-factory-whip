# profile-render.ps1 - pure, profile-first renderer for Factory inference profiles
# (T072 phase 1; T340/#417 FU-02 provider-neutral defaults).
#
# Consumed by tools/bootstrap.ps1 (-Profile mode) and by tests/profiles/profile-render-tests.ps1.
# Dot-source only: this file defines functions and performs NO work when loaded.
# When executed as a script, it renders from -RenderProfile and FAILS CLOSED with a
# "no host profile" message if no host profile is supplied - it never emits
# host-specific defaults.
#
# Contract (docs/investigation/oc-factory-restructure-investigation/A1-profile-schema.md,
# A2-golden-config-baseline.md):
#   * A profile (config/profile.schema.json) is the single source of inference identity.
#     Shipped defaults never name a provider, model, endpoint, port, key path or user path;
#     host identity enters only via a host profile, live user config, or an installed adapter.
#   * Rendering composes a portable base ($schema/default_agent by default) with the
#     profile-derived sections (model, providers, agents, declared optional.*) and
#     MERGES them into an existing config - never a blind replace. Profile-owned entries
#     override; entries the profile does not own are preserved verbatim (A2 merge rule).
#   * {{VAR}} resolution order (first match wins, A1 section 3.1): profile vars ->
#     render-time overrides -> explicit legacy placeholder aliases. An unresolved token
#     is a render error.
#   * apiKey values must be {file:...} or {env:...} references; inline secrets are rejected.
#   * schema != 1 is refused (fail closed; suggests the migrate step).
#   * The legacy 4-placeholder template path is kept working via Convert-TemplateToConfig
#     with caller-supplied values only (no default endpoint).
#
# Compatibility: Windows PowerShell 5.1 and PowerShell 7 (no ternary, no ??, no
# -AsHashtable, no pwsh-only cmdlets; deterministic output).

[CmdletBinding()]
param(
    # Script-mode only: host profile path (required when executed directly).
    [string]$RenderProfile,
    # Script-mode only: optional existing config file to merge onto.
    [string]$RenderBaseConfigPath,
    # Script-mode only: write canonical JSON here instead of stdout.
    [string]$RenderOutPath,
    # Script-mode only: extra {{VAR}} overrides.
    [hashtable]$RenderVar = @{},
    # Script-mode only: legacy placeholder aliases.
    [hashtable]$RenderLegacyAliases = @{},
    # Script-mode only: worker cooldown registry for the pin cooldown gate
    # (T1147 / #1274). Empty => canonical <repo>/orchestration/state/
    # worker-model-cooldown.json. Tests pass a fixture registry.
    [string]$CooldownRegistryPath = ''
)

# --- cooldown gate (T1147 / #1274) ------------------------------------------
# Dot-source the shared cooldown helper; a missing helper fails closed on the
# script-mode write path (the renderer cannot prove its pinned targets are
# cooldown-safe). Dot-source-only consumers (library use) are unaffected.
$script:CooldownGateLoadError = ''
try {
    $cooldownHelperPath = Join-Path $PSScriptRoot 'model-pin-cooldown.ps1'
    if (-not (Test-Path -LiteralPath $cooldownHelperPath -PathType Leaf)) { throw "cooldown helper not found: $cooldownHelperPath" }
    . $cooldownHelperPath
}
catch { $script:CooldownGateLoadError = $_.Exception.Message }

# ---------------------------------------------------------------------------
# Object helpers - one shape for JSON objects regardless of how they were built
# (PSCustomObject from ConvertFrom-Json, Hashtable/OrderedDictionary from code).
# ---------------------------------------------------------------------------

function Get-ObjectMember {
    # Returns the member value of an object (dictionary or PSCustomObject), or $null.
    # The comma idiom keeps single-element arrays (and empty arrays) intact through
    # PowerShell's pipeline unrolling.
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return ,$Object[$Name] }
        return $null
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($prop) { return ,$prop.Value }
    return $null
}

function Test-ObjectMember {
    # True when the member exists (even when its value is $null).
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $false }
    if ($Object -is [System.Collections.IDictionary]) { return $Object.Contains($Name) }
    return ($null -ne $Object.PSObject.Properties[$Name])
}

function Get-ObjectMemberNames {
    # Ordered member names of an object (dictionary or PSCustomObject).
    # Deliberately NOT comma-wrapped: callers consume it via foreach/@(), which
    # handle the scalar-when-single-name and nothing-when-empty cases correctly.
    param($Object)
    if ($null -eq $Object) { return @() }
    if ($Object -is [System.Collections.IDictionary]) {
        $names = @()
        foreach ($k in $Object.Keys) { $names += [string]$k }
        return $names
    }
    return @($Object.PSObject.Properties | ForEach-Object { $_.Name })
}

function Get-ValueKind {
    # Classify a deserialized JSON value: null | bool | number | string | datetime | array | object.
    param($Value)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { return 'bool' }
    if ($Value -is [string]) { return 'string' }
    # Edition difference: PowerShell 7's ConvertFrom-Json turns ISO-8601 strings into
    # [DateTime] (Windows PowerShell 5.1 keeps the string). Classify it separately so
    # the renderer can normalize it back to JSON text instead of recursing into it.
    if ($Value -is [datetime]) { return 'datetime' }
    if (($Value -is [int]) -or ($Value -is [long]) -or ($Value -is [double]) -or
        ($Value -is [decimal]) -or ($Value -is [single]) -or ($Value -is [int16]) -or
        ($Value -is [byte]) -or ($Value -is [sbyte]) -or ($Value -is [uint16]) -or
        ($Value -is [uint32]) -or ($Value -is [uint64])) { return 'number' }
    if ($Value -is [System.Collections.IDictionary]) { return 'object' }
    if ($Value -is [System.Collections.IEnumerable]) { return 'array' }
    return 'object'
}

# ---------------------------------------------------------------------------
# Deterministic JSON serializer - the golden baseline and every render go
# through this identical writer, so "exact text equality" is edition-safe and
# independent of object insertion order.
# ---------------------------------------------------------------------------

function Format-DateTimeJsonString {
    # JSON text form of a [DateTime] produced by PowerShell 7's ConvertFrom-Json.
    param([datetime]$Value)
    $utc = $Value
    if ($utc.Kind -eq [System.DateTimeKind]::Local) { $utc = $utc.ToUniversalTime() }
    return $utc.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Format-JsonString {
    # JSON string literal with a stable escape policy (UTF-8 kept literal).
    param([string]$Value)
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Value.ToCharArray()) {
        $code = [int]$ch
        if ($ch -eq '"') { [void]$sb.Append('\"') }
        elseif ($ch -eq '\') { [void]$sb.Append('\\') }
        elseif ($ch -eq "`b") { [void]$sb.Append('\b') }
        elseif ($ch -eq "`f") { [void]$sb.Append('\f') }
        elseif ($ch -eq "`n") { [void]$sb.Append('\n') }
        elseif ($ch -eq "`r") { [void]$sb.Append('\r') }
        elseif ($ch -eq "`t") { [void]$sb.Append('\t') }
        elseif ($code -lt 32) { [void]$sb.Append(('\u{0:x4}' -f $code)) }
        else { [void]$sb.Append($ch) }
    }
    return '"' + $sb.ToString() + '"'
}

function Format-JsonNumber {
    # Culture-invariant number text; identical for [int] and [long] so PS 5.1/7
    # JSON parser type differences cannot change the output.
    param($Value)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if (($Value -is [double]) -or ($Value -is [single])) {
        return ([double]$Value).ToString('R', $inv)
    }
    return $Value.ToString($null, $inv)
}

function Format-CanonicalJsonValue {
    # Recursive canonical writer: object keys sorted ordinally, 2-space indent,
    # arrays keep their order. Returns the value's JSON text.
    param($Value, [int]$Level)
    $kind = Get-ValueKind $Value
    if ($kind -eq 'null') { return 'null' }
    if ($kind -eq 'bool') { if ($Value) { return 'true' } else { return 'false' } }
    if ($kind -eq 'number') { return (Format-JsonNumber $Value) }
    if ($kind -eq 'string') { return (Format-JsonString ([string]$Value)) }
    if ($kind -eq 'datetime') { return (Format-JsonString (Format-DateTimeJsonString $Value)) }
    $pad = ' ' * ($Level * 2)
    $padIn = ' ' * (($Level + 1) * 2)
    if ($kind -eq 'array') {
        $items = @($Value)
        if ($items.Count -eq 0) { return '[]' }
        $parts = @()
        foreach ($item in $items) {
            $parts += ($padIn + (Format-CanonicalJsonValue $item ($Level + 1)))
        }
        return "[`n" + ($parts -join ",`n") + "`n$pad]"
    }
    $names = @(Get-ObjectMemberNames $Value)
    if ($names.Count -eq 0) { return '{}' }
    [Array]::Sort($names, [System.StringComparer]::Ordinal)
    $parts = @()
    foreach ($n in $names) {
        $parts += ($padIn + (Format-JsonString $n) + ': ' + (Format-CanonicalJsonValue (Get-ObjectMember $Value $n) ($Level + 1)))
    }
    return "{`n" + ($parts -join ",`n") + "`n$pad}"
}

function ConvertTo-CanonicalJson {
    # Canonical JSON text (no trailing newline).
    param($InputObject)
    return (Format-CanonicalJsonValue $InputObject 0)
}

function Compare-JsonValue {
    # Deep structural comparison. Returns an array of human-readable differences
    # (empty array = equal). Number text is compared canonically so [int] vs
    # [long] across PS editions is not a difference.
    param($Left, $Right, [string]$Path = '$')
    $diffs = @()
    if ((Get-ValueKind $Left) -eq 'datetime') { $Left = Format-DateTimeJsonString $Left }
    if ((Get-ValueKind $Right) -eq 'datetime') { $Right = Format-DateTimeJsonString $Right }
    $lk = Get-ValueKind $Left
    $rk = Get-ValueKind $Right
    if ($lk -ne $rk) { return @("${Path}: kind $lk vs $rk") }
    if ($lk -eq 'null') { return @() }
    if ($lk -eq 'bool') {
        if ([bool]$Left -ne [bool]$Right) { return @("${Path}: $Left vs $Right") }
        return @()
    }
    if ($lk -eq 'number') {
        if ((Format-JsonNumber $Left) -ne (Format-JsonNumber $Right)) { return @("${Path}: $Left vs $Right") }
        return @()
    }
    if ($lk -eq 'string') {
        if ($Left -cne $Right) { return @("${Path}: '$Left' vs '$Right'") }
        return @()
    }
    if ($lk -eq 'array') {
        $li = @($Left)
        $ri = @($Right)
        if ($li.Count -ne $ri.Count) { $diffs += "${Path}: array length $($li.Count) vs $($ri.Count)" }
        $n = [Math]::Min($li.Count, $ri.Count)
        for ($i = 0; $i -lt $n; $i++) {
            $diffs += @(Compare-JsonValue $li[$i] $ri[$i] "${Path}[$i]")
        }
        return $diffs
    }
    foreach ($n in (Get-ObjectMemberNames $Left)) {
        if (-not (Test-ObjectMember $Right $n)) { $diffs += "${Path}.${n}: only in left" }
        else { $diffs += @(Compare-JsonValue (Get-ObjectMember $Left $n) (Get-ObjectMember $Right $n) "${Path}.${n}") }
    }
    foreach ($n in (Get-ObjectMemberNames $Right)) {
        if (-not (Test-ObjectMember $Left $n)) { $diffs += "${Path}.${n}: only in right" }
    }
    return $diffs
}

function Copy-JsonValue {
    # Structural copy so callers never mutate their inputs through shared containers.
    # Also the edition normalizer: [DateTime] (PS 7 ConvertFrom-Json) becomes JSON text.
    param($Value)
    $kind = Get-ValueKind $Value
    if ($kind -eq 'datetime') { return (Format-DateTimeJsonString $Value) }
    if ($kind -eq 'array') {
        $items = @($Value)
        $out = [object[]]::new($items.Count)
        for ($i = 0; $i -lt $items.Count; $i++) { $out[$i] = Copy-JsonValue $items[$i] }
        return ,$out
    }
    if ($kind -eq 'object') {
        $out = [ordered]@{}
        foreach ($n in (Get-ObjectMemberNames $Value)) { $out[$n] = Copy-JsonValue (Get-ObjectMember $Value $n) }
        return $out
    }
    return $Value
}

# ---------------------------------------------------------------------------
# Parsing - always into the normalized common shape (see Copy-JsonValue).
# ---------------------------------------------------------------------------

function ConvertFrom-JsonText {
    # Parse JSON text; normalizes the PS 7 [DateTime] conversion so PS 5.1 and 7 agree.
    param([string]$Text)
    return (Copy-JsonValue ($Text | ConvertFrom-Json))
}

function Read-JsonDocument {
    # Read + parse a JSON file into the normalized common shape.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "file not found: $Path" }
    return (ConvertFrom-JsonText (Get-Content -LiteralPath $Path -Raw))
}

# ---------------------------------------------------------------------------
# Profile loading / validation (dependency-free JSON-schema subset, fail closed
# with field-level errors).
# ---------------------------------------------------------------------------

function Read-ProfileDocument {
    # Parse a profile file into the common object shape.
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "profile not found: $Path" }
    $raw = Get-Content -LiteralPath $Path -Raw
    try { return (ConvertFrom-JsonText $raw) }
    catch { throw "profile is not valid JSON (${Path}): $($_.Exception.Message)" }
}

function Test-ProfileDocument {
    # Validate a parsed profile against config/profile.schema.json semantics.
    # Returns an array of field-level error strings (empty = valid).
    param($Document)
    $errors = @()
    if ((Get-ValueKind $Document) -ne 'object') { return @('profile: document must be a JSON object') }

    # schema: required, integer 1 (fail closed on unknown versions).
    if (-not (Test-ObjectMember $Document 'schema')) { $errors += 'schema: required field missing' }
    else {
        $s = Get-ObjectMember $Document 'schema'
        if (-not (($s -is [int]) -or ($s -is [long]))) { $errors += 'schema: must be the integer 1' }
        elseif ([long]$s -ne 1) { $errors += "schema: unsupported profile schema $s (expected 1 - run the profile migrate step)" }
    }

    # model: required, "<providerKey>/<modelId>" or "@none".
    if (-not (Test-ObjectMember $Document 'model')) { $errors += 'model: required field missing' }
    else {
        $m = Get-ObjectMember $Document 'model'
        if (-not ($m -is [string])) { $errors += 'model: must be a string' }
        elseif (-not ($m -match '^(@none|[^/]+/[^/]+)$')) { $errors += 'model: must be <providerKey>/<modelId> or @none' }
    }

    # providers: required object; arbitrary provider keys; strict provider shape.
    if (-not (Test-ObjectMember $Document 'providers')) { $errors += 'providers: required field missing' }
    elseif ((Get-ValueKind (Get-ObjectMember $Document 'providers')) -ne 'object') { $errors += 'providers: must be an object mapping provider keys to provider configs' }
    else {
        $providers = Get-ObjectMember $Document 'providers'
        foreach ($pk in (Get-ObjectMemberNames $providers)) {
            $prov = Get-ObjectMember $providers $pk
            if ((Get-ValueKind $prov) -ne 'object') { $errors += "providers.$pk`: must be an object"; continue }
            foreach ($pn in (Get-ObjectMemberNames $prov)) {
                if (@('name', 'package', 'settings', 'models') -notcontains $pn) {
                    $errors += "providers.$pk.$pn`: unknown field (allowed: name, package, settings, models)"
                }
            }
            if ((Test-ObjectMember $prov 'name') -and -not ((Get-ObjectMember $prov 'name') -is [string])) { $errors += "providers.$pk.name: must be a string" }
            if ((Test-ObjectMember $prov 'package') -and -not ((Get-ObjectMember $prov 'package') -is [string])) { $errors += "providers.$pk.package: must be a string" }
            if (Test-ObjectMember $prov 'settings') {
                $settings = Get-ObjectMember $prov 'settings'
                if ((Get-ValueKind $settings) -ne 'object') { $errors += "providers.$pk.settings: must be an object" }
                elseif (Test-ObjectMember $settings 'apiKey') {
                    $ak = Get-ObjectMember $settings 'apiKey'
                    if (-not ($ak -is [string])) { $errors += "providers.$pk.settings.apiKey: must be a string" }
                    elseif (-not ($ak -match '^(\{file:.+\}|\{env:[A-Za-z_][A-Za-z0-9_]*\})$')) {
                        $errors += "providers.$pk.settings.apiKey: must be a {file:...} or {env:...} reference - never an inline secret"
                    }
                }
            }
            if (Test-ObjectMember $prov 'models') {
                $models = Get-ObjectMember $prov 'models'
                if ((Get-ValueKind $models) -ne 'object') { $errors += "providers.$pk.models: must be an object" }
                else {
                    foreach ($mn in (Get-ObjectMemberNames $models)) {
                        $md = Get-ObjectMember $models $mn
                        if ((Get-ValueKind $md) -ne 'object') { $errors += "providers.$pk.models.$mn`: must be an object"; continue }
                        if ((Test-ObjectMember $md 'modelID') -and -not ((Get-ObjectMember $md 'modelID') -is [string])) { $errors += "providers.$pk.models.$mn.modelID: must be a string" }
                        if (Test-ObjectMember $md 'limit') {
                            $lim = Get-ObjectMember $md 'limit'
                            if ((Get-ValueKind $lim) -ne 'object') { $errors += "providers.$pk.models.$mn.limit: must be an object" }
                            else {
                                foreach ($lk in @('context', 'output')) {
                                    if (Test-ObjectMember $lim $lk) {
                                        $lv = Get-ObjectMember $lim $lk
                                        if (-not ((($lv -is [int]) -or ($lv -is [long])) -and ([long]$lv -ge 1))) { $errors += "providers.$pk.models.$mn.limit.$lk`: must be an integer >= 1" }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    # agents: optional per-agent overrides (model and/or steps only).
    if (Test-ObjectMember $Document 'agents') {
        $agents = Get-ObjectMember $Document 'agents'
        if ((Get-ValueKind $agents) -ne 'object') { $errors += 'agents: must be an object' }
        else {
            foreach ($an in (Get-ObjectMemberNames $agents)) {
                $ao = Get-ObjectMember $agents $an
                if ((Get-ValueKind $ao) -ne 'object') { $errors += "agents.$an`: must be an object"; continue }
                foreach ($on in (Get-ObjectMemberNames $ao)) {
                    if (@('model', 'steps') -notcontains $on) { $errors += "agents.$an.$on`: unknown field (allowed: model, steps)" }
                }
                if ((Test-ObjectMember $ao 'model') -and -not ((Get-ObjectMember $ao 'model') -is [string])) { $errors += "agents.$an.model: must be a string" }
                if (Test-ObjectMember $ao 'steps') {
                    $st = Get-ObjectMember $ao 'steps'
                    if (-not ((($st -is [int]) -or ($st -is [long])) -and ([long]$st -ge 1))) { $errors += "agents.$an.steps: must be an integer >= 1" }
                }
            }
        }
    }

    # optional: portable OpenCode sections, emitted only when declared.
    if (Test-ObjectMember $Document 'optional') {
        $opt = Get-ObjectMember $Document 'optional'
        if ((Get-ValueKind $opt) -ne 'object') { $errors += 'optional: must be an object' }
        else {
            $sectionTypes = @{ mcp = 'object'; plugins = 'array'; permissions = 'array'; compaction = 'object'; experimental = 'object'; policies = 'array' }
            foreach ($on in (Get-ObjectMemberNames $opt)) {
                if (-not $sectionTypes.ContainsKey($on)) {
                    $errors += "optional.$on`: unknown section (allowed: mcp, plugins, permissions, compaction, experimental, policies)"
                    continue
                }
                if ((Get-ValueKind (Get-ObjectMember $opt $on)) -ne $sectionTypes[$on]) { $errors += "optional.$on`: must be a JSON $($sectionTypes[$on])" }
            }
        }
    }

    # vars: optional map of string values substituted into {{VAR}} tokens.
    if (Test-ObjectMember $Document 'vars') {
        $vars = Get-ObjectMember $Document 'vars'
        if ((Get-ValueKind $vars) -ne 'object') { $errors += 'vars: must be an object of string values' }
        else {
            foreach ($vn in (Get-ObjectMemberNames $vars)) {
                if (-not ((Get-ObjectMember $vars $vn) -is [string])) { $errors += "vars.$vn`: must be a string" }
            }
        }
    }

    if ((Test-ObjectMember $Document 'name') -and -not ((Get-ObjectMember $Document 'name') -is [string])) { $errors += 'name: must be a string' }
    if (Test-ObjectMember $Document 'extends') {
        if (-not ((Get-ObjectMember $Document 'extends') -is [string])) { $errors += 'extends: must be a string (parent profile path or @inherit)' }
    }
    foreach ($tn in (Get-ObjectMemberNames $Document)) {
        if (@('schema', 'name', 'extends', 'providers', 'model', 'agents', 'optional', 'vars') -notcontains $tn) {
            $errors += "profile: unknown top-level field '$tn'"
        }
    }
    return $errors
}

function Assert-ProfileDocument {
    # Throw a field-level error when the profile is invalid (fail closed).
    param($Document, [string]$Path = '')
    $errors = @(Test-ProfileDocument -Document $Document)
    if ($errors.Count -gt 0) {
        throw ("profile validation failed ({0}):`n  - {1}" -f $Path, ($errors -join "`n  - "))
    }
}

# ---------------------------------------------------------------------------
# {{VAR}} resolution (A1 section 3.1: profile vars -> overrides -> legacy aliases).
# ---------------------------------------------------------------------------

function Expand-ProfileToken {
    # Substitute every {{NAME}} token in one string; unresolved token = error.
    param(
        [string]$Text,
        [hashtable]$Vars,
        [hashtable]$Overrides,
        [hashtable]$LegacyAliases,
        [string]$Path
    )
    $pattern = '\{\{([A-Za-z_][A-Za-z0-9_]*)\}\}'
    $result = $Text
    foreach ($match in [regex]::Matches($Text, $pattern)) {
        $name = $match.Groups[1].Value
        $value = $null
        $found = $false
        if ($Vars.Contains($name)) { $value = $Vars[$name]; $found = $true }
        elseif ($Overrides.Contains($name)) { $value = [string]$Overrides[$name]; $found = $true }
        elseif ($LegacyAliases.Contains($name) -and $LegacyAliases[$name]) { $value = [string]$LegacyAliases[$name]; $found = $true }
        if (-not $found) {
            throw "profile render: unresolved variable {{$name}} at $Path (provide it via profile vars, -ProfileVar or the legacy bootstrap parameters)."
        }
        $result = $result.Replace($match.Value, [string]$value)
    }
    return $result
}

function Resolve-ProfileValue {
    # Recursively substitute {{VAR}} tokens in every string of a profile section.
    param($Value, [hashtable]$Vars, [hashtable]$Overrides, [hashtable]$LegacyAliases, [string]$Path)
    $kind = Get-ValueKind $Value
    if ($kind -eq 'string') {
        return (Expand-ProfileToken -Text ([string]$Value) -Vars $Vars -Overrides $Overrides -LegacyAliases $LegacyAliases -Path $Path)
    }
    if ($kind -eq 'array') {
        $items = @($Value)
        $out = [object[]]::new($items.Count)
        for ($i = 0; $i -lt $items.Count; $i++) {
            $out[$i] = Resolve-ProfileValue -Value $items[$i] -Vars $Vars -Overrides $Overrides -LegacyAliases $LegacyAliases -Path "${Path}[$i]"
        }
        return ,$out
    }
    if ($kind -eq 'object') {
        $out = [ordered]@{}
        foreach ($n in (Get-ObjectMemberNames $Value)) {
            $out[$n] = Resolve-ProfileValue -Value (Get-ObjectMember $Value $n) -Vars $Vars -Overrides $Overrides -LegacyAliases $LegacyAliases -Path "${Path}.${n}"
        }
        return $out
    }
    return $Value
}

function Resolve-ProfileDocument {
    # Resolve all tokens in a validated profile (vars map itself is not resolved).
    param($Document, [hashtable]$Overrides = @{}, [hashtable]$LegacyAliases = @{})
    $vars = @{}
    $rawVars = Get-ObjectMember $Document 'vars'
    if ($rawVars) {
        foreach ($n in (Get-ObjectMemberNames $rawVars)) { $vars[$n] = [string](Get-ObjectMember $rawVars $n) }
    }
    $resolved = [ordered]@{}
    foreach ($n in (Get-ObjectMemberNames $Document)) {
        if ($n -eq 'vars') { continue }
        $resolved[$n] = Resolve-ProfileValue -Value (Get-ObjectMember $Document $n) -Vars $vars -Overrides $Overrides -LegacyAliases $LegacyAliases -Path $n
    }
    return $resolved
}

# ---------------------------------------------------------------------------
# Merge (A2 rule): profile-owned entries override, existing-only entries are
# preserved verbatim; objects merge recursively, arrays/scalars replace.
# ---------------------------------------------------------------------------

function Merge-ConfigDocument {
    # Returns the merged document. An explicit JSON null in the incoming document
    # removes the existing key (merge-patch semantics).
    param($Existing, $Incoming)
    $ik = Get-ValueKind $Incoming
    if ($ik -eq 'null') { return $null }
    $ek = Get-ValueKind $Existing
    if (($ik -eq 'object') -and ($ek -eq 'object')) {
        $out = [ordered]@{}
        foreach ($n in (Get-ObjectMemberNames $Existing)) { $out[$n] = Copy-JsonValue (Get-ObjectMember $Existing $n) }
        foreach ($n in (Get-ObjectMemberNames $Incoming)) {
            $iv = Get-ObjectMember $Incoming $n
            if ((Get-ValueKind $iv) -eq 'null') {
                if ($out.Contains($n)) { $out.Remove($n) }
                continue
            }
            if ($out.Contains($n)) { $out[$n] = Merge-ConfigDocument $out[$n] $iv }
            else { $out[$n] = Copy-JsonValue $iv }
        }
        return $out
    }
    return ,(Copy-JsonValue $Incoming)
}

# ---------------------------------------------------------------------------
# Composition: portable base + profile-derived sections.
# ---------------------------------------------------------------------------

function New-PortableBaseConfig {
    # Portable minimum: constants only. Callers with a richer base pass -BaseConfig.
    $base = [ordered]@{}
    $base['$schema'] = 'https://opencode.ai/config.json'
    $base['default_agent'] = 'orchestrator'
    return $base
}

function New-ConfigFromProfile {
    # Render a profile into a config object, merged onto -BaseConfig (or the
    # portable minimum when omitted). Pure: no file IO besides reading the profile.
    param(
        [string]$ProfilePath,
        $BaseConfig = $null,
        [hashtable]$Overrides = @{},
        [hashtable]$LegacyAliases = @{}
    )
    $doc = Read-ProfileDocument -Path $ProfilePath
    Assert-ProfileDocument -Document $doc -Path $ProfilePath
    if (Test-ObjectMember $doc 'extends') {
        throw "profile render: 'extends' is not supported by this renderer yet (phase 1) - compose the profile explicitly instead of silent inheritance."
    }
    if (($null -ne $BaseConfig) -and ((Get-ValueKind $BaseConfig) -ne 'object')) {
        throw 'profile render: the base config to merge into must be a JSON object.'
    }
    $profile = Resolve-ProfileDocument -Document $doc -Overrides $Overrides -LegacyAliases $LegacyAliases

    # Portable base provides defaults; an existing config keeps its own values
    # (merge preservation) and only gains the defaults it is missing.
    if ($null -ne $BaseConfig) { $config = Merge-ConfigDocument (New-PortableBaseConfig) $BaseConfig }
    else { $config = New-PortableBaseConfig }

    # model: profile-owned; "@none" removes it (control-plane-only install).
    $model = Get-ObjectMember $profile 'model'
    if ($model -eq '@none') {
        if ((Get-ValueKind $config) -eq 'object' -and $config.Contains('model')) { $config.Remove('model') }
    }
    else { $config = Merge-ConfigDocument $config ([ordered]@{ model = $model }) }

    # providers: entries merge (provider keys the profile does not name are preserved).
    $providers = Get-ObjectMember $profile 'providers'
    if ((Get-ObjectMemberNames $providers).Count -gt 0) {
        $config = Merge-ConfigDocument $config ([ordered]@{ providers = $providers })
    }

    # agents: per-agent overrides merge; agent fields the profile does not declare stay.
    $agents = Get-ObjectMember $profile 'agents'
    if ($agents -and (Get-ObjectMemberNames $agents).Count -gt 0) {
        $config = Merge-ConfigDocument $config ([ordered]@{ agents = $agents })
    }

    # optional.*: emit only the sections the profile declares (mcp, plugins,
    # permissions, compaction, experimental, policies).
    $optional = Get-ObjectMember $profile 'optional'
    if ($optional) {
        $sectionKeys = @('mcp', 'plugins', 'permissions', 'compaction', 'experimental', 'policies')
        foreach ($k in $sectionKeys) {
            if (Test-ObjectMember $optional $k) {
                $one = [ordered]@{}
                $one[$k] = Get-ObjectMember $optional $k
                $config = Merge-ConfigDocument $config $one
            }
        }
    }
    return $config
}

function New-ProfileFirstConfig {
    # Profile-first entry point: requires an explicit host profile and fails closed
    # otherwise. Never invents provider/model/endpoint/key defaults.
    param(
        [string]$ProfilePath,
        $BaseConfig = $null,
        [hashtable]$Overrides = @{},
        [hashtable]$LegacyAliases = @{}
    )
    $noProfileMessage = 'profile render: no host profile provided - pass a host profile path (-ProfilePath / -RenderProfile). Host identity enters only via a host profile, live user config, or an explicitly installed adapter; shipped defaults are provider-neutral.'
    if ([string]::IsNullOrWhiteSpace($ProfilePath)) { throw $noProfileMessage }
    if (-not (Test-Path -LiteralPath $ProfilePath)) {
        throw "profile render: no host profile found at $ProfilePath - pass a valid host profile path. $noProfileMessage"
    }
    return (New-ConfigFromProfile -ProfilePath $ProfilePath -BaseConfig $BaseConfig -Overrides $Overrides -LegacyAliases $LegacyAliases)
}

# ---------------------------------------------------------------------------
# Legacy template path - the pre-profile 4-placeholder contract, kept working
# during migration. Extracted verbatim from tools/bootstrap.ps1 so tests can
# exercise it without running the full bootstrap.
# ---------------------------------------------------------------------------

function Convert-TemplateToConfig {
    # Reads the portable template, applies ONLY caller-supplied values and
    # returns the parsed config object (caller serializes). No default endpoint,
    # provider key or key path is shipped (T340/#417 FU-02).
    param(
        [string]$TemplatePath,
        [string]$InferenceBaseUrl = '',
        [string]$ApiKeyFile,
        [string]$PythonwPath,
        [string]$UvxPath,
        [scriptblock]$Warn
    )
    $warnFn = {
        param([string]$m)
        if ($Warn) { & $Warn $m } else { Write-Warning $m }
    }
    if (-not (Test-Path -LiteralPath $TemplatePath)) { throw "template not found: $TemplatePath" }
    $cfg = (Get-Content -LiteralPath $TemplatePath -Raw) | ConvertFrom-Json

    # Backward compatibility for legacy templates carrying the base-URL placeholder:
    # discover the provider key from the template itself (or from its model pin),
    # never hardcode a host provider name.
    $providerKey = $null
    $providers = Get-ObjectMember $cfg 'providers'
    if ($providers -and ((Get-ValueKind $providers) -eq 'object')) {
        foreach ($pk in (Get-ObjectMemberNames $providers)) {
            $prov = Get-ObjectMember $providers $pk
            $settings = $null
            if ($prov) { $settings = Get-ObjectMember $prov 'settings' }
            if ($settings -and ((Get-ObjectMember $settings 'baseURL') -match '\{\{INFERENCE_BASE_URL\}\}')) {
                $providerKey = $pk
                break
            }
        }
        if (-not $providerKey) {
            $modelText = [string](Get-ObjectMember $cfg 'model')
            if ($modelText -match '^([^/]+)/') { $providerKey = $Matches[1] }
        }
    }
    $providerSettings = $null
    if ($providerKey) {
        $prov = Get-ObjectMember $providers $providerKey
        if ($prov) { $providerSettings = Get-ObjectMember $prov 'settings' }
    }

    if ($providerSettings) {
        if ($InferenceBaseUrl) { $providerSettings.baseURL = $InferenceBaseUrl }

        if ($ApiKeyFile) {
            $providerSettings.apiKey = '{file:' + $ApiKeyFile + '}'
        }
        else {
            # No API key file: omit the setting entirely rather than ship a broken placeholder.
            $null = $providerSettings.PSObject.Properties.Remove('apiKey')
            & $warnFn ("no API key file (-ApiKeyFile / `$env:OPENCODE_API_KEY_FILE): omitted providers.{0}.settings.apiKey - set it manually before first use." -f $providerKey)
        }
    }

    $mcp = Get-ObjectMember $cfg 'mcp'
    $godot = $null
    if ($mcp) { $servers = Get-ObjectMember $mcp 'servers'; if ($servers) { $godot = Get-ObjectMember $servers 'godot-ai' } }
    if ($godot -and (Test-ObjectMember $godot 'command')) {
        if ($PythonwPath -and $UvxPath) {
            $srv = $cfg.mcp.servers.'godot-ai'
            $srv.command = @($srv.command | ForEach-Object {
                if ($_ -eq '{{PYTHONW_PATH}}') { $PythonwPath }
                elseif ($_ -eq '{{UVX_PATH}}') { $UvxPath }
                else { $_ }
            })
        }
        else {
            if ($PythonwPath -or $UvxPath) {
                & $warnFn 'optional MCP section needs BOTH -PythonwPath and -UvxPath; got only one - omitting the mcp section.'
            }
            $null = $cfg.PSObject.Properties.Remove('mcp')
        }
    }
    return $cfg
}

# ---------------------------------------------------------------------------
# Script-mode entry point (profile-first; fail closed without a host profile).
# Dot-sourcing never executes this block.
# ---------------------------------------------------------------------------

if ($MyInvocation.InvocationName -ne '.') {
    if ([string]::IsNullOrWhiteSpace($RenderProfile)) {
        throw 'profile render: no host profile provided - pass -RenderProfile <host-profile.json>. Host identity enters only via a host profile, live user config, or an explicitly installed adapter; shipped defaults are provider-neutral.'
    }
    # Cooldown gate (T1147 / #1274): never render a config that pins a
    # cooling/exhausted model (the dispatch pin guard would reject it later).
    # Skip = WARN + exit 0 (deliberate no-op; nothing is written). Unreadable
    # registry or missing helper refuses the render (fail closed, throw).
    if ($script:CooldownGateLoadError) { throw "profile render: cooldown gate unavailable - refusing to render: $($script:CooldownGateLoadError)" }
    $profilePins = @()
    try {
        $profileDoc = Read-JsonDocument -Path $RenderProfile
        $topModel = Get-ObjectMember $profileDoc 'model'
        if (($topModel -is [string]) -and $topModel -and ($topModel -ne '@none') -and $topModel.Contains('/')) { $profilePins += [string]$topModel }
        $profileAgents = Get-ObjectMember $profileDoc 'agents'
        if ($profileAgents -and ((Get-ValueKind $profileAgents) -eq 'object')) {
            # Shape-aware iteration: Read-JsonDocument yields ordered dictionaries,
            # whose .PSObject.Properties are metadata (Keys/Values/Count), not entries.
            foreach ($agentName in (Get-ObjectMemberNames $profileAgents)) {
                $agentModel = Get-ObjectMember (Get-ObjectMember $profileAgents $agentName) 'model'
                if (($agentModel -is [string]) -and $agentModel -and ($agentModel -ne '@none') -and $agentModel.Contains('/')) { $profilePins += [string]$agentModel }
            }
        }
    }
    catch {
        # Profile unreadable/unparseable: the renderer fails closed on it a
        # few lines below; do not double-report here.
    }
    foreach ($pin in $profilePins) {
        $pinGate = Invoke-PinCooldownGate -Model $pin -RegistryPath $CooldownRegistryPath -ToolName 'profile-render'
        if ($pinGate.Action -eq 'refuse') { throw $pinGate.Message }
        if ($pinGate.Action -eq 'skip') {
            Write-Warning "[profile-render] WARN: $($pinGate.Message)"
            exit 0
        }
    }
    $baseDoc = $null
    if ($RenderBaseConfigPath) { $baseDoc = Read-JsonDocument -Path $RenderBaseConfigPath }
    $renderedDoc = New-ProfileFirstConfig -ProfilePath $RenderProfile -BaseConfig $baseDoc `
        -Overrides $RenderVar -LegacyAliases $RenderLegacyAliases
    $renderedText = ConvertTo-CanonicalJson -InputObject $renderedDoc
    if ($RenderOutPath) {
        $parent = Split-Path -Parent $RenderOutPath
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Force -Path $parent | Out-Null
        }
        Set-Content -LiteralPath $RenderOutPath -Value $renderedText -Encoding UTF8
    }
    else {
        Write-Output $renderedText
    }
}
