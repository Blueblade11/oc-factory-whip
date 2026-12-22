<#
.SYNOPSIS
    Read-only audit of OpenCode config layers + harness project-scope state (T318 / issue #374).

.DESCRIPTION
    Reports precedence and drift across the global, project and workspace OpenCode
    config layers plus harness project-scope state (.harness). Read-only: never
    modifies any input. Supports -Json -OutputPath for a machine report and accepts
    explicit fixture paths so tests never touch live config.

    Exit codes: 0 no finding at/above -FailOn; 1 findings; 2 usage/IO error.
#>
[CmdletBinding()]
param(
    [Alias('GlobalConfigPath','GlobalConfig','Global')]
    [string]$GlobalPath,
    [Alias('ProjectConfigPath','ProjectConfig','Project')]
    [string]$ProjectPath,
    [Alias('WorkspaceConfigPath','WorkspaceConfig','Workspace')]
    [string]$WorkspacePath,
    [Alias('HarnessPath','HarnessDir','Harness')]
    [string]$HarnessRoot,
    [Alias('ProjectsRegistryPath','Registry')]
    [string]$RegistryPath,
    [Alias('TemplateA','Template1','TemplatePath','ConfigTemplate')]
    [string]$ConfigTemplatePath,
    [Alias('TemplateB','Template2','ModuleTemplate')]
    [string]$ModuleTemplatePath,
    [Alias('ModuleManifestPath')]
    [string]$ManifestPath,
    [Alias('DocsPath')]
    [string]$DocsRoot,
    [Alias('FailOnSeverity')]
    [ValidateSet('none','warn','error')]
    [string]$FailOn = 'error',
    [switch]$SkipHarness,
    [switch]$SkipDocs,
    [switch]$Portable,
    [switch]$HarnessOnly,
    [switch]$Json,
    [Alias('OutPath','ReportPath')]
    [string]$OutputPath
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Resolve repository root from script location (module copy).
# ---------------------------------------------------------------------------
$script:ModuleDir = $PSScriptRoot
$script:RepoRoot = $null
try {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
} catch {
    $script:RepoRoot = (Get-Location).Path
}

# Portable / harness-only: do not default to live machine paths.
$script:PortableMode = $Portable -or $HarnessOnly

if ([string]::IsNullOrWhiteSpace($GlobalPath) -and -not $script:PortableMode) {
    $GlobalPath = Join-Path $env:USERPROFILE '.config\opencode\opencode.json'
}
if ([string]::IsNullOrWhiteSpace($ProjectPath) -and -not $script:PortableMode) {
    $ProjectPath = Join-Path $script:RepoRoot 'opencode.json'
}
if ([string]::IsNullOrWhiteSpace($WorkspacePath) -and -not $script:PortableMode) {
    $WorkspacePath = Join-Path $script:RepoRoot '.opencode\opencode.jsonc'
    if (-not (Test-Path -LiteralPath $WorkspacePath)) {
        $WorkspacePath = Join-Path $script:RepoRoot '.opencode\opencode.json'
    }
}
if ([string]::IsNullOrWhiteSpace($HarnessRoot)) {
    $HarnessRoot = Join-Path $script:RepoRoot '.harness'
}
if ([string]::IsNullOrWhiteSpace($RegistryPath) -and -not $script:PortableMode) {
    $RegistryPath = Join-Path $env:USERPROFILE '.config\opencode\orchestration\state\projects.json'
}
if ([string]::IsNullOrWhiteSpace($ConfigTemplatePath)) {
    $ConfigTemplatePath = Join-Path $script:RepoRoot 'config\opencode.json.template'
}
if ([string]::IsNullOrWhiteSpace($ModuleTemplatePath)) {
    $ModuleTemplatePath = Join-Path $script:RepoRoot 'modules\factory-config\template\opencode.json.template'
}
if ([string]::IsNullOrWhiteSpace($ManifestPath)) {
    $ManifestPath = Join-Path $script:RepoRoot 'modules\factory-tools\manifest.json'
}
if ([string]::IsNullOrWhiteSpace($DocsRoot)) {
    $DocsRoot = Join-Path $script:RepoRoot 'docs'
}

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
function Get-Sha256File {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try {
            $hash = $sha.ComputeHash($fs)
        } finally { $fs.Close() }
    } finally { $sha.Dispose() }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '').ToUpperInvariant()
}

function Get-Sha256Text {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash = $sha.ComputeHash($bytes)
    } finally { $sha.Dispose() }
    return (($hash | ForEach-Object { $_.ToString('x2') }) -join '').ToUpperInvariant()
}

function Get-LfNormalizedSha256File {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $ms = New-Object System.IO.MemoryStream
    try {
        for ($i = 0; $i -lt $bytes.Length; $i++) {
            if ($bytes[$i] -eq 13 -and ($i + 1) -lt $bytes.Length -and $bytes[$i + 1] -eq 10) { continue }
            $ms.WriteByte($bytes[$i])
        }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $digest = $sha.ComputeHash($ms.ToArray()) } finally { $sha.Dispose() }
    } finally { $ms.Dispose() }
    return (($digest | ForEach-Object { $_.ToString('X2') }) -join '')
}

function Convert-JsoncToText {
    param([string]$Text)
    # Strip // and /* */ comments (best-effort, string-aware enough for config).
    $sb = New-Object System.Text.StringBuilder
    $i = 0
    $n = $Text.Length
    $inStr = $false
    while ($i -lt $n) {
        $c = $Text[$i]
        if ($inStr) {
            [void]$sb.Append($c)
            if ($c -eq '\') { if ($i + 1 -lt $n) { [void]$sb.Append($Text[$i+1]); $i += 2; continue } }
            if ($c -eq '"') { $inStr = $false }
            $i++
            continue
        }
        if ($c -eq '"') { $inStr = $true; [void]$sb.Append($c); $i++; continue }
        if ($c -eq '/' -and $i + 1 -lt $n) {
            $n2 = $Text[$i+1]
            if ($n2 -eq '/') {
                # skip to newline
                while ($i -lt $n -and $Text[$i] -ne "`n") { $i++ }
                continue
            }
            if ($n2 -eq '*') {
                $i += 2
                while ($i + 1 -lt $n -and -not ($Text[$i] -eq '*' -and $Text[$i+1] -eq '/')) { $i++ }
                $i += 2
                continue
            }
        }
        [void]$sb.Append($c)
        $i++
    }
    return $sb.ToString()
}

function ConvertTo-NormalizedObject {
    param($Value)
    # Normalize PSCustomObject/hashtable into ordered hashtable recursively (edition-safe).
    if ($null -eq $Value) { return $null }
    if ($Value -is [bool]) { return $Value }
    if ($Value -is [string]) { return $Value }
    if ($Value -is [datetime]) { return $Value.ToString('yyyy-MM-ddTHH:mm:ssZ') }
    if ($Value -is [System.Collections.IDictionary]) {
        $out = [ordered]@{}
        foreach ($k in $Value.Keys) { $out[[string]$k] = ConvertTo-NormalizedObject $Value[$k] }
        return $out
    }
    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        $arr = @()
        foreach ($item in $Value) { $arr += ,(ConvertTo-NormalizedObject $item) }
        return $arr
    }
    # PSCustomObject
    if ($Value.PSObject -and $Value.PSObject.Properties.Count -gt 0) {
        $out = [ordered]@{}
        foreach ($p in $Value.PSObject.Properties) { $out[$p.Name] = ConvertTo-NormalizedObject $p.Value }
        return $out
    }
    return $Value
}

function Read-JsonLayer {
    param([string]$Path, [string]$Label)
    $result = [ordered]@{
        Label = $Label
        Path = $Path
        Exists = $false
        Valid = $false
        Data = $null
        Error = $null
        Sha256 = $null
        Size = 0
    }
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $result.Error = 'path not provided'
        return $result
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        $result.Error = 'file not found'
        return $result
    }
    $result.Exists = $true
    try {
        $result.Sha256 = Get-Sha256File -Path $Path
        $result.Size = (Get-Item -LiteralPath $Path).Length
    } catch { }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        if ($Path -like '*.jsonc') { $raw = Convert-JsoncToText -Text $raw }
        $parsed = $raw | ConvertFrom-Json
        $result.Data = ConvertTo-NormalizedObject $parsed
        $result.Valid = $true
    } catch {
        $result.Error = $_.Exception.Message
    }
    return $result
}

function Get-TopLevelKeys {
    param($Data)
    if ($null -eq $Data) { return @() }
    if ($Data -is [System.Collections.IDictionary]) { return @($Data.Keys) }
    return @()
}

function Get-PermissionEntries {
    param($Data)
    if ($null -eq $Data) { return @() }
    if ($Data -is [System.Collections.IDictionary]) {
        if ($Data.Contains('permissions')) {
            $p = $Data['permissions']
            if ($p -is [System.Collections.IEnumerable] -and $p -isnot [string]) { return @($p) }
        }
    }
    return @()
}

function Get-NormalizedTuple {
    param($Entry)
    $action = ''
    $resource = ''
    $effect = ''
    if ($Entry -is [System.Collections.IDictionary]) {
        if ($Entry.Contains('action')) { $action = [string]$Entry['action'] }
        if ($Entry.Contains('resource')) { $resource = [string]$Entry['resource'] }
        if ($Entry.Contains('effect')) { $effect = [string]$Entry['effect'] }
    } else {
        if ($Entry.PSObject.Properties['action']) { $action = [string]$Entry.action }
        if ($Entry.PSObject.Properties['resource']) { $resource = [string]$Entry.resource }
        if ($Entry.PSObject.Properties['effect']) { $effect = [string]$Entry.effect }
    }
    return "$action|$resource|$effect"
}

function Get-TupleKey {
    param($Entry)
    $action = ''
    $resource = ''
    if ($Entry -is [System.Collections.IDictionary]) {
        if ($Entry.Contains('action')) { $action = [string]$Entry['action'] }
        if ($Entry.Contains('resource')) { $resource = [string]$Entry['resource'] }
    } else {
        if ($Entry.PSObject.Properties['action']) { $action = [string]$Entry.action }
        if ($Entry.PSObject.Properties['resource']) { $resource = [string]$Entry.resource }
    }
    return "$action|$resource"
}

function Get-TupleEffect {
    param($Entry)
    if ($Entry -is [System.Collections.IDictionary]) {
        if ($Entry.Contains('effect')) { return [string]$Entry['effect'] }
    } else {
        if ($Entry.PSObject.Properties['effect']) { return [string]$Entry.effect }
    }
    return ''
}

function Get-McpServers {
    param($Data)
    if ($null -eq $Data) { return $null }
    $mcp = $null
    if ($Data -is [System.Collections.IDictionary]) {
        if ($Data.Contains('mcp')) { $mcp = $Data['mcp'] }
    } else {
        if ($Data.PSObject.Properties['mcp']) { $mcp = $Data.mcp }
    }
    if ($null -eq $mcp) { return $null }
    if ($mcp -is [System.Collections.IDictionary]) {
        if ($mcp.Contains('servers')) { return $mcp['servers'] }
        return $mcp
    }
    if ($mcp.PSObject.Properties['servers']) { return $mcp.servers }
    return $mcp
}

function Get-CanonicalJson {
    param($Value)
    return ($Value | ConvertTo-Json -Depth 50 -Compress)
}

# Severity ranking
function Get-SeverityRank {
    param([string]$Sev)
    switch ($Sev.ToLowerInvariant()) {
        'info' { return 1 }
        'warn' { return 2 }
        'error' { return 3 }
        default { return 0 }
    }
}

$findings = New-Object System.Collections.ArrayList

function Add-Finding {
    param(
        [string]$Id,
        [string]$Severity,
        [string]$Check,
        [string]$Message,
        [string[]]$Evidence = @()
    )
    $f = [ordered]@{
        id = $Id
        severity = $Severity
        check = $Check
        message = $Message
        evidence = @($Evidence)
    }
    [void]$findings.Add($f)
}

# Try to load secret-redaction helper (best effort)
$redactionHelper = Join-Path $script:ModuleDir 'secret-redaction.ps1'
$hasRedaction = $false
if (Test-Path -LiteralPath $redactionHelper) {
    try { . $redactionHelper; $hasRedaction = $true } catch { $hasRedaction = $false }
}

function Redact-Text {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $out = $Text
    # Normalize paths
    if ($script:RepoRoot) { $out = $out.Replace($script:RepoRoot, '<repo>') }
    if ($GlobalPath) {
        $gdir = Split-Path -Parent $GlobalPath
        if ($gdir) { $out = $out.Replace($gdir, '<global>') }
    }
    if ($ProjectPath) {
        $pdir = Split-Path -Parent $ProjectPath
        if ($pdir) { $out = $out.Replace($pdir, '<project>') }
    }
    if ($WorkspacePath) {
        $wdir = Split-Path -Parent (Split-Path -Parent $WorkspacePath)
        # best effort: replace user profile
    }
    if ($env:USERPROFILE) { $out = $out.Replace($env:USERPROFILE, '<home>') }
    # apiKey values -> {file:<redacted>}
    $out = [regex]::Replace($out, '\{file:[^}]*\}', '{file:<redacted>}')
    # URLs
    $out = [regex]::Replace($out, 'https?://[^\s"''<>]+', '<url>')
    if ($hasRedaction) {
        try { $out = Redact-SecretText -Text $out } catch { }
    }
    return $out
}

# ---------------------------------------------------------------------------
# Read layers
# ---------------------------------------------------------------------------
$layers = [ordered]@{}
$globalLayer = $null
$projectLayer = $null
$workspaceLayer = $null

if (-not [string]::IsNullOrWhiteSpace($GlobalPath)) {
    $globalLayer = Read-JsonLayer -Path $GlobalPath -Label 'global'
    $layers['global'] = $globalLayer
}
if (-not [string]::IsNullOrWhiteSpace($ProjectPath)) {
    $projectLayer = Read-JsonLayer -Path $ProjectPath -Label 'project'
    $layers['project'] = $projectLayer
}
if (-not [string]::IsNullOrWhiteSpace($WorkspacePath)) {
    $workspaceLayer = Read-JsonLayer -Path $WorkspacePath -Label 'workspace'
    $layers['workspace'] = $workspaceLayer
}

# SCA001 for config layers (missing/invalid) unless portable skip?
foreach ($kv in $layers.GetEnumerator()) {
    $L = $kv.Value
    if (-not $L.Exists) {
        # missing file
        if (-not ($script:PortableMode -and [string]::IsNullOrWhiteSpace($L.Path))) {
            # Only treat as error if path was explicitly provided or default
            Add-Finding -Id 'SCA001' -Severity 'error' -Check 'layer missing/unreadable/invalid JSON' -Message "$($L.Label) layer missing or unreadable: $($L.Path)" -Evidence @($L.Path)
        }
    } elseif (-not $L.Valid) {
        Add-Finding -Id 'SCA001' -Severity 'error' -Check 'layer missing/unreadable/invalid JSON' -Message "$($L.Label) layer invalid JSON: $($L.Error)" -Evidence @($L.Path)
    }
}

# ---------------------------------------------------------------------------
# Permission analysis
# ---------------------------------------------------------------------------
$layerOrder = @('global','project','workspace')
$layerDataMap = [ordered]@{}
if ($globalLayer) { $layerDataMap['global'] = $globalLayer }
if ($projectLayer) { $layerDataMap['project'] = $projectLayer }
if ($workspaceLayer) { $layerDataMap['workspace'] = $workspaceLayer }

# Per-layer permission tuples
$layerPerms = [ordered]@{}  # layer -> array of entries
$layerPermKeys = [ordered]@{} # layer -> array of keys
foreach ($ln in $layerOrder) {
    if (-not $layerDataMap.Contains($ln)) { continue }
    $L = $layerDataMap[$ln]
    if (-not $L.Valid) { continue }
    $entries = @(Get-PermissionEntries -Data $L.Data)
    $layerPerms[$ln] = $entries
    $keys = @()
    foreach ($e in $entries) { $keys += (Get-TupleKey -Entry $e) }
    $layerPermKeys[$ln] = $keys
    # SCA002 duplicates within layer
    $seen = @{}
    $dups = @()
    foreach ($k in $keys) {
        if ($seen.Contains($k)) {
            if (-not ($dups -contains $k)) { $dups += $k }
        } else {
            $seen[$k] = $true
        }
    }
    if ($dups.Count -gt 0) {
        Add-Finding -Id 'SCA002' -Severity 'warn' -Check 'duplicate action|resource tuple inside one layer' -Message "Duplicate permission tuples in $ln layer" -Evidence @($dups)
    }
}

# SCA003: same action|resource with different effect across layers
$allKeys = @()
foreach ($ln in $layerOrder) {
    if ($layerPermKeys.Contains($ln)) {
        foreach ($k in $layerPermKeys[$ln]) {
            if (-not ($allKeys -contains $k)) { $allKeys += $k }
        }
    }
}
$conflictKeys = @()
foreach ($k in $allKeys) {
    $effects = @()
    foreach ($ln in $layerOrder) {
        if (-not $layerPermKeys.Contains($ln)) { continue }
        # find entries with this key
        $ents = @($layerPerms[$ln] | Where-Object { (Get-TupleKey -Entry $_) -eq $k })
        foreach ($e in $ents) {
            $eff = Get-TupleEffect -Entry $e
            if (-not ($effects -contains "$ln=$eff")) { $effects += "$ln=$eff" }
        }
    }
    # distinct effects across layers?
    $effValues = @()
    foreach ($ln in $layerOrder) {
        if (-not $layerPermKeys.Contains($ln)) { continue }
        $ents = @($layerPerms[$ln] | Where-Object { (Get-TupleKey -Entry $_) -eq $k })
        foreach ($e in $ents) {
            $ev = Get-TupleEffect -Entry $e
            if (-not ($effValues -contains $ev)) { $effValues += $ev }
        }
    }
    if ($effValues.Count -gt 1) {
        if (-not ($conflictKeys -contains $k)) { $conflictKeys += $k }
    }
}
if ($conflictKeys.Count -gt 0) {
    Add-Finding -Id 'SCA003' -Severity 'error' -Check 'same action|resource with different effect across layers' -Message 'Permission effect conflicts across layers' -Evidence @($conflictKeys)
}

# SCA004: global ask rules shadowed/lost under replace model
# Determine effective layer under replace: nearest declaring layer with permissions non-empty
$effectiveReplaceLayer = $null
foreach ($ln in @('workspace','project','global')) {
    if ($layerPermKeys.Contains($ln) -and $layerPermKeys[$ln].Count -gt 0) {
        $effectiveReplaceLayer = $ln
        break
    }
}
$shadowed = @()
if ($globalLayer -and $globalLayer.Valid -and $effectiveReplaceLayer -and $effectiveReplaceLayer -ne 'global') {
    # global ask tuples not present in effective layer
    $globalEntries = @($layerPerms['global'])
    # effective entries in the replacing layer
    $effEntries = @($layerPerms[$effectiveReplaceLayer])
    foreach ($e in $globalEntries) {
        $eff = Get-TupleEffect -Entry $e
        if ($eff -ne 'ask') { continue }
        $k = Get-TupleKey -Entry $e
        # is the identical ask present in the effective layer?
        $found = $false
        foreach ($ee in $effEntries) {
            if ((Get-TupleKey -Entry $ee) -eq $k -and (Get-TupleEffect -Entry $ee) -eq 'ask') { $found = $true }
        }
        if (-not $found) {
            if (-not ($shadowed -contains $k)) { $shadowed += $k }
        }
    }
}
if ($shadowed.Count -gt 0) {
    Add-Finding -Id 'SCA004' -Severity 'error' -Check 'global ask rule shadowed/lost under replace model' -Message 'Global ask rules lost under replace model' -Evidence @($shadowed)
}

# SCA005: array-merge semantics unverified (warn) if overlaps exist and no doc authority
$hasOverlap = $false
if ($layerPermKeys.Contains('global') -and ($layerPermKeys.Contains('project') -or $layerPermKeys.Contains('workspace'))) {
    foreach ($k in $layerPermKeys['global']) {
        foreach ($ln in @('project','workspace')) {
            if ($layerPermKeys.Contains($ln) -and ($layerPermKeys[$ln] -contains $k)) { $hasOverlap = $true }
        }
    }
}
$docAuthority = $false
if (Test-Path -LiteralPath $DocsRoot) {
    try {
        $docFiles = Get-ChildItem -LiteralPath $DocsRoot -Recurse -File -ErrorAction SilentlyContinue
        foreach ($df in $docFiles) {
            try {
                $txt = [System.IO.File]::ReadAllText($df.FullName)
                if ($txt -match 'array-merge' -or $txt -match 'merge semantics' -or $txt -match 'replace model') { $docAuthority = $true }
            } catch { }
        }
    } catch { }
}
if ($hasOverlap -and -not $docAuthority -and -not $SkipDocs) {
    Add-Finding -Id 'SCA005' -Severity 'warn' -Check 'array-merge semantics unverified' -Message 'No documented authority for array-merge semantics' -Evidence @()
}

# SCA009: top-level key overridden with different value across layers
$topKeys = @()
foreach ($ln in $layerOrder) {
    if (-not $layerDataMap.Contains($ln)) { continue }
    $L = $layerDataMap[$ln]
    if (-not $L.Valid) { continue }
    foreach ($k in (Get-TopLevelKeys -Data $L.Data)) {
        if (-not ($topKeys -contains $k)) { $topKeys += $k }
    }
}
$overridden = @()
foreach ($k in $topKeys) {
    $vals = @()
    $layersWith = @()
    foreach ($ln in $layerOrder) {
        if (-not $layerDataMap.Contains($ln)) { continue }
        $L = $layerDataMap[$ln]
        if (-not $L.Valid) { continue }
        if ($L.Data -is [System.Collections.IDictionary] -and $L.Data.Contains($k)) {
            $layersWith += $ln
            $vals += (Get-CanonicalJson $L.Data[$k])
        }
    }
    if ($layersWith.Count -ge 2) {
        # check distinct
        $distinct = @()
        foreach ($v in $vals) { if (-not ($distinct -contains $v)) { $distinct += $v } }
        if ($distinct.Count -gt 1) {
            $overridden += $k
        }
    }
}
if ($overridden.Count -gt 0) {
    Add-Finding -Id 'SCA009' -Severity 'info' -Check 'top-level key overridden with different value across layers' -Message 'Top-level keys differ across layers' -Evidence @($overridden)
}

# SCA010: project layer declares model/providers
if ($projectLayer -and $projectLayer.Valid -and $projectLayer.Data -is [System.Collections.IDictionary]) {
    if ($projectLayer.Data.Contains('model')) {
        Add-Finding -Id 'SCA010' -Severity 'warn' -Check 'project layer declares model/providers' -Message 'Project layer declares model (should inherit, D-002)' -Evidence @('model')
    }
    if ($projectLayer.Data.Contains('providers')) {
        Add-Finding -Id 'SCA010' -Severity 'warn' -Check 'project layer declares model/providers' -Message 'Project layer declares providers (should inherit)' -Evidence @('providers')
    }
}

# SCA008: MCP server declared in >1 layer with differing version/command/disabled
$mcpLayers = [ordered]@{}
foreach ($ln in $layerOrder) {
    if (-not $layerDataMap.Contains($ln)) { continue }
    $L = $layerDataMap[$ln]
    if (-not $L.Valid) { continue }
    $srv = Get-McpServers -Data $L.Data
    if ($null -ne $srv) { $mcpLayers[$ln] = $srv }
}
# collect server names
$mcpNames = @()
foreach ($ln in $mcpLayers.Keys) {
    $srv = $mcpLayers[$ln]
    if ($srv -is [System.Collections.IDictionary]) {
        foreach ($name in $srv.Keys) {
            if (-not ($mcpNames -contains $name)) { $mcpNames += $name }
        }
    }
}
$mcpDrift = @()
foreach ($name in $mcpNames) {
    $reps = @()
    foreach ($ln in $mcpLayers.Keys) {
        $srv = $mcpLayers[$ln]
        if ($srv -is [System.Collections.IDictionary] -and $srv.Contains($name)) {
            $reps += "$ln=$(Get-CanonicalJson $srv[$name])"
        }
    }
    if ($reps.Count -ge 2) {
        # check distinct
        $distinct = @()
        foreach ($r in $reps) { if (-not ($distinct -contains $r)) { $distinct += $r } }
        if ($distinct.Count -gt 1) {
            $mcpDrift += $name
        }
    }
}
if ($mcpDrift.Count -gt 0) {
    Add-Finding -Id 'SCA008' -Severity 'warn' -Check 'MCP server declared in >1 layer with differing content' -Message 'MCP server drift across layers' -Evidence @($mcpDrift)
}

# ---------------------------------------------------------------------------
# Template copies (SCA006)
# ---------------------------------------------------------------------------
if ((Test-Path -LiteralPath $ConfigTemplatePath) -and (Test-Path -LiteralPath $ModuleTemplatePath)) {
    try {
        $a = [System.IO.File]::ReadAllBytes($ConfigTemplatePath)
        $b = [System.IO.File]::ReadAllBytes($ModuleTemplatePath)
        if ($a.Length -ne $b.Length) {
            Add-Finding -Id 'SCA006' -Severity 'error' -Check 'template copy mismatch' -Message 'Template copies differ in size' -Evidence @($ConfigTemplatePath, $ModuleTemplatePath)
        } else {
            $same = $true
            for ($i=0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { $same = $false; break } }
            if (-not $same) {
                Add-Finding -Id 'SCA006' -Severity 'error' -Check 'template copy mismatch' -Message 'Template copies differ in content' -Evidence @($ConfigTemplatePath, $ModuleTemplatePath)
            }
        }
    } catch {
        Add-Finding -Id 'SCA006' -Severity 'error' -Check 'template copy mismatch' -Message "Could not compare template copies: $($_.Exception.Message)" -Evidence @()
    }
} elseif ((Test-Path -LiteralPath $ConfigTemplatePath) -xor (Test-Path -LiteralPath $ModuleTemplatePath)) {
    Add-Finding -Id 'SCA006' -Severity 'error' -Check 'template copy mismatch' -Message 'One template copy missing' -Evidence @($ConfigTemplatePath, $ModuleTemplatePath)
}

# ---------------------------------------------------------------------------
# Manifest hash check (SCA007)
# ---------------------------------------------------------------------------
if (Test-Path -LiteralPath $ManifestPath) {
    try {
        $manifestRaw = [System.IO.File]::ReadAllText($ManifestPath)
        $manifest = $manifestRaw | ConvertFrom-Json
        $manifestDir = Split-Path -Parent $ManifestPath
        # module root is parent of 'modules'? manifest src relative to module root (modules/factory-tools)
        $moduleRoot = Split-Path -Parent $manifestDir  # modules
        # Actually src paths are relative to the module dir (factory-tools). Resolve relative to manifestDir's parent? manifest is in factory-tools root.
        $baseForSrc = $manifestDir  # modules/factory-tools
        $mismatched = @()
        foreach ($entry in $manifest.files) {
            $src = $entry.src
            $expected = $entry.sha256
            $full = Join-Path $baseForSrc $src
            if (-not (Test-Path -LiteralPath $full)) {
                $mismatched += "$src (missing)"
                continue
            }
            $actual = Get-LfNormalizedSha256File -Path $full
            if ($actual -ne $expected.ToUpperInvariant()) {
                $mismatched += "$src (hash mismatch)"
            }
        }
        if ($mismatched.Count -gt 0) {
            Add-Finding -Id 'SCA007' -Severity 'error' -Check 'module-manifest hash mismatch after normalization' -Message 'Manifest hash mismatch' -Evidence @($mismatched)
        }
    } catch {
        Add-Finding -Id 'SCA001' -Severity 'error' -Check 'layer missing/unreadable/invalid JSON' -Message "Manifest unreadable: $($_.Exception.Message)" -Evidence @($ManifestPath)
    }
} else {
    if (-not $script:PortableMode) {
        Add-Finding -Id 'SCA001' -Severity 'error' -Check 'layer missing/unreadable/invalid JSON' -Message "Manifest missing: $ManifestPath" -Evidence @($ManifestPath)
    }
}

# ---------------------------------------------------------------------------
# Harness scope (SCA011, SCA012) unless SkipHarness
# ---------------------------------------------------------------------------
if (-not $SkipHarness) {
    # SCA011: engine-pin vs .factory/factory.json
    $enginePinPath = Join-Path $HarnessRoot 'engine-pin'
    $projectRoot = Split-Path -Parent $HarnessRoot
    $factoryJsonPath = Join-Path $projectRoot '.factory\factory.json'
    if ((Test-Path -LiteralPath $enginePinPath) -and (Test-Path -LiteralPath $factoryJsonPath)) {
        try {
            $pin = ([System.IO.File]::ReadAllText($enginePinPath)).Trim()
            $fj = [System.IO.File]::ReadAllText($factoryJsonPath) | ConvertFrom-Json
            $fv = $null
            if ($fj.PSObject.Properties['engineVersion']) { $fv = [string]$fj.engineVersion }
            elseif ($fj.PSObject.Properties['engine']) { $fv = [string]$fj.engine }
            elseif ($fj.PSObject.Properties['version']) { $fv = [string]$fj.version }
            if ($fv -and $pin -and ($pin -ne $fv)) {
                Add-Finding -Id 'SCA011' -Severity 'warn' -Check 'engine-pin vs factory.json version mismatch' -Message "Engine version mismatch: pin=$pin factory=$fv" -Evidence @($enginePinPath, $factoryJsonPath)
            }
        } catch { }
    }
    # SCA012: registry entries missing paths
    if (-not [string]::IsNullOrWhiteSpace($RegistryPath) -and (Test-Path -LiteralPath $RegistryPath)) {
        try {
            $regRaw = [System.IO.File]::ReadAllText($RegistryPath)
            $reg = $regRaw | ConvertFrom-Json
            $entries = @()
            if ($reg.PSObject.Properties['projects']) { $entries = @($reg.projects) }
            elseif ($reg -is [System.Collections.IEnumerable]) { $entries = @($reg) }
            $missing = @()
            foreach ($e in $entries) {
                $p = $null
                if ($e -is [System.Collections.IDictionary]) { if ($e.Contains('path')) { $p = [string]$e['path'] } }
                else { if ($e.PSObject.Properties['path']) { $p = [string]$e.path } }
                if ($p -and -not (Test-Path -LiteralPath $p)) { $missing += $p }
            }
            if ($missing.Count -gt 0) {
                Add-Finding -Id 'SCA012' -Severity 'warn' -Check 'registry entry points at missing directory' -Message 'Registry entries point at missing directories' -Evidence @($missing)
            }
        } catch {
            Add-Finding -Id 'SCA001' -Severity 'error' -Check 'layer missing/unreadable/invalid JSON' -Message "Registry unreadable: $($_.Exception.Message)" -Evidence @($RegistryPath)
        }
    } elseif (-not [string]::IsNullOrWhiteSpace($RegistryPath) -and -not (Test-Path -LiteralPath $RegistryPath) -and -not $script:PortableMode) {
        # missing registry only counts in non-portable mode
        Add-Finding -Id 'SCA001' -Severity 'error' -Check 'layer missing/unreadable/invalid JSON' -Message "Registry missing: $RegistryPath" -Evidence @($RegistryPath)
    }
}

# ---------------------------------------------------------------------------
# Docs claims (SCA013) unless SkipDocs
# ---------------------------------------------------------------------------
if (-not $SkipDocs -and (Test-Path -LiteralPath $DocsRoot)) {
    $stale = @()
    try {
        $docFiles = Get-ChildItem -LiteralPath $DocsRoot -Recurse -File -ErrorAction SilentlyContinue
        foreach ($df in $docFiles) {
            try {
                $txt = [System.IO.File]::ReadAllText($df.FullName)
                if ($txt -match 'basalt/qwen4-local') { $stale += "$($df.FullName): basalt/qwen4-local claim" }
                if ($txt -match 'kimi-k3\.1-pro') { $stale += "$($df.FullName): kimi-k3.1-pro claim" }
            } catch { }
        }
    } catch { }
    if ($stale.Count -gt 0) {
        Add-Finding -Id 'SCA013' -Severity 'info' -Check 'docs claim differs from actual template' -Message 'Stale docs claims detected' -Evidence @($stale)
    }
}

# ---------------------------------------------------------------------------
# Sort findings by ID
# ---------------------------------------------------------------------------
$sorted = @($findings | Sort-Object -Property id)

# ---------------------------------------------------------------------------
# Build report text
# ---------------------------------------------------------------------------
$inputs = @()
foreach ($kv in $layers.GetEnumerator()) {
    $L = $kv.Value
    $inputs += [ordered]@{
        label = $L.Label
        path = Redact-Text $L.Path
        sha256 = $L.Sha256
        size = $L.Size
        exists = $L.Exists
        valid = $L.Valid
    }
}
# add template + manifest inputs
$extraInputs = @(
    @{ label='config-template'; path=$ConfigTemplatePath },
    @{ label='module-template'; path=$ModuleTemplatePath },
    @{ label='manifest'; path=$ManifestPath }
)
foreach ($ei in $extraInputs) {
    $p = $ei.path
    $inputs += [ordered]@{
        label = $ei.label
        path = Redact-Text $p
        sha256 = (Get-Sha256File -Path $p)
        size = $(if (Test-Path -LiteralPath $p) { (Get-Item -LiteralPath $p).Length } else { 0 })
        exists = (Test-Path -LiteralPath $p)
        valid = (Test-Path -LiteralPath $p)
    }
}

# Redact findings evidence
foreach ($f in $sorted) {
    $newEv = @()
    foreach ($e in $f.evidence) {
        if ($e -is [string]) { $newEv += (Redact-Text $e) }
        else { $newEv += $e }
    }
    $f.evidence = @($newEv)
    $f.message = Redact-Text $f.message
}

# Markdown report
$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine('# Scope/Config Audit Report')
[void]$md.AppendLine('')
[void]$md.AppendLine('## Inputs')
foreach ($inp in $inputs) {
    [void]$md.AppendLine("- $($inp.label): $($inp.path) (sha256=$($inp.sha256), size=$($inp.size), exists=$($inp.exists), valid=$($inp.valid))")
}
[void]$md.AppendLine('')
[void]$md.AppendLine('## Findings')
if ($sorted.Count -eq 0) {
    [void]$md.AppendLine('None.')
} else {
    foreach ($f in $sorted) {
        [void]$md.AppendLine("- [$($f.id)] ($($f.severity)) $($f.check): $($f.message)")
        if ($f.evidence.Count -gt 0) {
            foreach ($e in $f.evidence) { [void]$md.AppendLine("  - evidence: $e") }
        }
    }
}
$mdText = $md.ToString()

# JSON report
$jsonObj = [ordered]@{
    schema = 1
    generatedAt = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    inputs = $inputs
    findings = $sorted
}
$jsonText = $jsonObj | ConvertTo-Json -Depth 50

# Choose output
if ($Json) {
    $reportText = $jsonText
} else {
    $reportText = $mdText
}

# SCA014: redaction self-check
$leak = $false
$leakEvidence = @()
if ($reportText -match 'C:\\Users\\') { $leak = $true; $leakEvidence += 'home path pattern C:\Users\' }
if ($reportText -match '\{file:[^<][^}]*\}') { $leak = $true; $leakEvidence += 'unredacted {file:...}' }
if ($leak) {
    Add-Finding -Id 'SCA014' -Severity 'error' -Check 'output would leak secret/path' -Message 'Redaction self-check failed' -Evidence @($leakEvidence)
    # rebuild sorted/findings? Append and re-sort
    $sorted = @($findings | Sort-Object -Property id)
}

# Print
Write-Output $reportText

# Write OutputPath
if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
    try {
        $parent = Split-Path -Parent $OutputPath
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }
        [System.IO.File]::WriteAllText($OutputPath, $reportText)
    } catch {
        Write-Error "failed to write output: $($_.Exception.Message)"
        exit 2
    }
}

# Exit code
$threshold = $FailOn
$fail = $false
foreach ($f in $sorted) {
    if ((Get-SeverityRank $f.severity) -ge (Get-SeverityRank $threshold) -and $threshold -ne 'none') {
        $fail = $true
        break
    }
}
if ($fail) { exit 1 } else { exit 0 }
