<#
.SYNOPSIS
    Static boundary check: factory-agents / factory-core carry no inference identity.

.DESCRIPTION
    Enforces the component-boundary rule from
    docs/investigation/oc-factory-restructure-investigation/02-component-boundaries.md (section4)
    and A4-coupling-checklist.md (section3, section9):

      * no `model:` frontmatter key in agent definitions;
      * no inference-identity identifier in agent or core text.

    Host-agnostic by design: the shipped identifier defaults are generic and
    name no provider, model, endpoint host, port, key path or user path.
    Host-specific identifiers enter only through a host profile at run time:

      {
        "schema": 1,
        "identifierRules": [
          { "label": "<report label>", "pattern": "<.NET regex>" }
        ]
      }

    Profile rules EXTEND the generic defaults (generic rules first, then the
    profile rules in file order). Host profile resolution (first match wins):
      * -HostProfilePath <file>              explicit; the file must exist
      * $env:OPENCODE_BOUNDARY_HOST_PROFILE  explicit; the file must exist
      * <home>/.config/opencode/adapters/boundary-host-profile.json
        (optional: not installed = generic defaults only)
    -NoHostProfile skips host profile discovery entirely (it cannot be
    combined with an explicit -HostProfilePath).
    An installed profile that is unreadable, malformed, has unknown keys,
    wrong value types or an invalid regex fails closed (exit 2): it is never
    silently half-applied.

    Default targets under -Root:
      * agents/*.md (top-level Markdown only) when agents/ exists;
      * modules/factory-agents/** and modules/factory-core/** text files when the
        phase-3 module directories exist.
    The default -Root is discovered from the SCRIPT location (module checkout,
    live install or legacy checkout), never from the current directory; when no
    root can be resolved the check fails closed (exit 2) unless -Root is given.

    File handling rule: only files with a known text extension are scanned
    (Markdown, text, PowerShell, JSON, YAML, TOML, INI, XML and common source
    extensions). Everything else is treated as binary/unsupported and skipped.
    Files under a .git/ directory are ignored. Module manifest.json files are
    installer metadata and are skipped too (tools/factory-modules.ps1 verifies
    them; their src paths name agent roles, which are role names, not
    inference-identity claims). A skipped file is never a failure.

    Fail-closed: a missing root, a missing explicit target path, an unusable
    host profile or an unreadable file is an IO error (exit 2), not a silent
    pass.

    -Paths <relative paths...> replaces the default target set (each path must
    exist; directories are scanned recursively for text files).

    Exit codes: 0 = clean, 1 = violations found, 2 = usage/IO error.

    Dot-sourceable: functions are exported, the CLI block only runs when the
    script is executed directly (tools/doctor.ps1 dot-sources it and calls
    Invoke-BoundaryCheck).

.EXAMPLE
    pwsh tools/boundary-check.ps1

.EXAMPLE
    pwsh tools/boundary-check.ps1 -Root . -Paths modules/factory-agents/agents/orchestrator.md

.EXAMPLE
    # Host identity from an explicitly installed profile (a host supplies its
    # own provider/model/endpoint rules this way; the shipped defaults stay generic):
    pwsh tools/boundary-check.ps1 -HostProfilePath ~/.config/opencode/adapters/boundary-host-profile.json
#>
[CmdletBinding()]
param(
    [string]$Root,
    [string[]]$Paths,
    [string]$HostProfilePath,
    [switch]$NoHostProfile
)

# Captured at load time: doctor dot-sources this file, so $PSScriptRoot inside
# functions called later must not be relied on for the tools directory.
$script:BoundaryToolsDir = $PSScriptRoot

function Get-BoundaryIdentifierRules {
    # Generic, host-agnostic identifier rules; the order is the report order.
    # Nothing here names a provider, model, endpoint host, port, key path or
    # user path: host-specific rules are supplied at run time by a host
    # profile (Import-BoundaryHostProfile), never by a shipped default.
    return @(
        [pscustomobject]@{ Label = 'api-key';      Pattern = '(?i)api-key' },
        [pscustomobject]@{ Label = 'loopback';     Pattern = '127\.0\.0\.1' },
        [pscustomobject]@{ Label = 'private-ipv4'; Pattern = '\b(?:10\.\d{1,3}\.\d{1,3}\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3})\b' }
    )
}

function Resolve-BoundaryHostProfilePath {
    # Host profile resolution: explicit parameter, environment override, then
    # the optional adapter beside the OpenCode config. Explicit sources are
    # required (missing -> fail closed); the beside-config file is optional.
    # -NoHostProfile disables every source (generic defaults only).
    param([string]$ExplicitPath, [bool]$NoHostProfile)
    if ($NoHostProfile) { return @{ Path = $null; Required = $false } }
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) { return @{ Path = $ExplicitPath; Required = $true } }
    if (-not [string]::IsNullOrWhiteSpace($env:OPENCODE_BOUNDARY_HOST_PROFILE)) {
        return @{ Path = $env:OPENCODE_BOUNDARY_HOST_PROFILE; Required = $true }
    }
    $homeDir = $HOME
    if ([string]::IsNullOrWhiteSpace($homeDir)) { $homeDir = [Environment]::GetFolderPath('UserProfile') }
    if ([string]::IsNullOrWhiteSpace($homeDir)) { return @{ Path = $null; Required = $false } }
    return @{ Path = (Join-Path $homeDir '.config\opencode\adapters\boundary-host-profile.json'); Required = $false }
}

function Import-BoundaryHostProfile {
    # Reads and validates a host profile JSON:
    #   { "schema": 1, "identifierRules": [ { "label": "...", "pattern": "..." } ] }
    # Returns @{ Path = <file>; Rules = @( @{ Label; Pattern } ) } or $null when
    # the (optional) adapter is not installed. Throws on an unreadable,
    # malformed or invalid profile: an installed profile is never silently
    # half-applied (the caller fails closed).
    param([string]$Path, [bool]$Required)

    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        if ($Required) { throw "host profile not found: $Path" }
        return $null
    }
    try { $raw = [System.IO.File]::ReadAllText($Path) }
    catch { throw "cannot read host profile '$Path': $($_.Exception.Message)" }
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "host profile is empty: $Path" }
    $raw = $raw.TrimStart([char]0xFEFF)
    # A JSON array document unrolls to its first element through the pipeline
    # (both editions), so reject it by its first character before parsing.
    if ($raw.TrimStart().StartsWith('[')) { throw "host profile must be a JSON object: $Path" }
    try { $doc = $raw | ConvertFrom-Json }
    catch { throw "host profile is not valid JSON ($Path): $($_.Exception.Message)" }
    if ($null -eq $doc -or $doc -isnot [pscustomobject]) { throw "host profile must be a JSON object: $Path" }

    $allowedKeys = @('schema', 'identifierRules')
    foreach ($prop in $doc.PSObject.Properties) {
        if ($allowedKeys -notcontains $prop.Name) {
            throw "host profile has unknown key '$($prop.Name)' (allowed: $($allowedKeys -join ', ')): $Path"
        }
    }
    if ($null -ne $doc.PSObject.Properties['schema']) {
        $schema = [string]$doc.schema
        if ($schema -ne '1') { throw "host profile schema '$schema' is not supported (expected 1): $Path" }
    }
    if ($null -eq $doc.PSObject.Properties['identifierRules']) {
        throw "host profile must define 'identifierRules': $Path"
    }
    $ruleList = @($doc.identifierRules)
    if ($ruleList.Count -eq 0) { throw "host profile 'identifierRules' must contain at least one rule: $Path" }
    $rules = @()
    foreach ($rule in $ruleList) {
        if ($null -eq $rule -or $rule -isnot [pscustomobject]) {
            throw "host profile identifier rules must be JSON objects: $Path"
        }
        foreach ($prop in $rule.PSObject.Properties) {
            if (@('label', 'pattern') -notcontains $prop.Name) {
                throw "host profile rule has unknown key '$($prop.Name)' (allowed: label, pattern): $Path"
            }
        }
        $label = $rule.label
        $pattern = $rule.pattern
        if ($null -eq $label -or $label -isnot [string] -or [string]::IsNullOrWhiteSpace($label)) {
            throw "host profile rule 'label' must be a non-empty string: $Path"
        }
        if ($null -eq $pattern -or $pattern -isnot [string] -or [string]::IsNullOrWhiteSpace($pattern)) {
            throw "host profile rule 'pattern' must be a non-empty string: $Path"
        }
        try { $null = [regex]$pattern }
        catch { throw "host profile rule '$label' has an invalid regex pattern: $($_.Exception.Message)" }
        $rules += [pscustomobject]@{ Label = $label; Pattern = $pattern }
    }
    return @{ Path = $Path; Rules = $rules }
}

function Get-BoundaryTextExtensions {
    # Documented text-file allowlist; anything else is treated as binary/unsupported.
    return @(
        '.md', '.markdown', '.txt',
        '.ps1', '.psm1', '.psd1',
        '.json', '.jsonc', '.yaml', '.yml', '.toml', '.ini', '.cfg', '.xml',
        '.js', '.mjs', '.cjs', '.ts', '.tsx', '.jsx',
        '.py', '.sh', '.bash', '.cmd', '.bat',
        '.gitignore', '.gitattributes'
    )
}

function Test-BoundaryTextFile {
    param([string]$Path)
    $ext = [System.IO.Path]::GetExtension($Path)
    if (-not $ext) { return $false }
    return ((Get-BoundaryTextExtensions) -contains $ext.ToLowerInvariant())
}

function Test-BoundaryIgnoredPath {
    # Documented ignore rule: anything inside a .git/ directory.
    param([string]$RelativePath)
    $segs = @($RelativePath -split '[\\/]')
    return ($segs -contains '.git')
}

function Get-BoundaryRelativePath {
    param([string]$Path, [string]$RootFull)
    $full = [System.IO.Path]::GetFullPath($Path)
    if ($full.StartsWith($RootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $full.Substring($RootFull.Length) -replace '^[\\/]+', ''
        if (-not $rel) { return '.' }
        return ($rel -replace '\\', '/')
    }
    return ($full -replace '\\', '/')
}

function Get-BoundaryFilesFromTarget {
    # Enumerate the scannable text files of one target path.
    # Returns @{ Files = @(); Skipped = @(); Error = $null|string }.
    param(
        [string]$TargetPath,
        [string]$RootFull,
        [bool]$Recurse,
        [bool]$MarkdownOnly
    )
    $files = @()
    $skipped = @()
    if (Test-Path -LiteralPath $TargetPath -PathType Container) {
        try { $items = @(Get-ChildItem -LiteralPath $TargetPath -File -Recurse:$Recurse -ErrorAction Stop) }
        catch { return @{ Files = @(); Skipped = @(); Error = "cannot enumerate $TargetPath : $($_.Exception.Message)" } }
        foreach ($it in $items) {
            $rel = Get-BoundaryRelativePath -Path $it.FullName -RootFull $RootFull
            if (Test-BoundaryIgnoredPath -RelativePath $rel) { $skipped += $rel; continue }
            # Module manifest.json is installer metadata, not instruction/code content:
            # it is verified by tools/factory-modules.ps1 instead. (Its src paths name
            # agent roles - role names, not inference-identity claims.)
            if ($rel -match '(^|/)modules/[^/]+/manifest\.json$') { $skipped += $rel; continue }
            if ($MarkdownOnly -and ($it.Extension.ToLowerInvariant() -ne '.md')) { $skipped += $rel; continue }
            if (-not (Test-BoundaryTextFile -Path $it.FullName)) { $skipped += $rel; continue }
            $files += $it.FullName
        }
    }
    elseif (Test-Path -LiteralPath $TargetPath -PathType Leaf) {
        $rel = Get-BoundaryRelativePath -Path $TargetPath -RootFull $RootFull
        if ((Test-BoundaryIgnoredPath -RelativePath $rel) -or (-not (Test-BoundaryTextFile -Path $TargetPath))) {
            $skipped += $rel
        }
        else {
            $files += ([System.IO.Path]::GetFullPath($TargetPath))
        }
    }
    else {
        return @{ Files = @(); Skipped = @(); Error = "target path not found: $TargetPath" }
    }
    return @{ Files = $files; Skipped = $skipped; Error = $null }
}

function Find-BoundaryFindings {
    # Scan one text file; returns finding objects @{ Path; Line; Pattern }.
    # -Rules is the identifier rule set (generic defaults when omitted).
    # Throws on an unreadable file (the caller turns that into an IO error).
    [CmdletBinding()]
    param([string]$Path, [string]$DisplayPath, [object[]]$Rules)

    $lines = @()
    try { $lines = [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8) }
    catch { throw "cannot read ${DisplayPath}: $($_.Exception.Message)" }

    if ($null -eq $Rules) { $Rules = @(Get-BoundaryIdentifierRules) }
    $modelRule = '^\s*model\s*:'
    $out = @()
    for ($i = 0; $i -lt $lines.Length; $i++) {
        $line = $lines[$i]
        $lineNo = $i + 1
        if ($line -match $modelRule) {
            $out += [pscustomobject]@{ Path = $DisplayPath; Line = $lineNo; Pattern = 'model:' }
        }
        foreach ($rule in $Rules) {
            if ([regex]::IsMatch($line, $rule.Pattern)) {
                $out += [pscustomobject]@{ Path = $DisplayPath; Line = $lineNo; Pattern = $rule.Label }
            }
        }
    }
    return $out
}

function Resolve-BoundaryDefaultRoot {
    # Discover the repo/install root from the SCRIPT location (never the cwd) by
    # walking ancestors for a layout marker:
    #   module checkout : <root>/modules/factory-tools/tools -> <root> (modules/ + orchestration/)
    #   live install    : <root>/tools                       -> <root> (orchestration/)
    #   legacy checkout : <root>/tools                       -> <root> (agents/ + orchestration/)
    param([string]$StartDir)
    if (-not $StartDir) { return $null }
    $candidate = [System.IO.Path]::GetFullPath($StartDir)
    while ($candidate) {
        $hasModules = Test-Path -LiteralPath (Join-Path $candidate 'modules') -PathType Container
        $hasOrchestration = Test-Path -LiteralPath (Join-Path $candidate 'orchestration') -PathType Container
        $hasAgents = Test-Path -LiteralPath (Join-Path $candidate 'agents') -PathType Container
        if (($hasModules -and $hasOrchestration) -or $hasOrchestration -or $hasAgents) { return $candidate }
        $parent = Split-Path -Parent $candidate
        if (-not $parent -or $parent -eq $candidate) { break }
        $candidate = $parent
    }
    return $null
}

function Invoke-BoundaryCheck {
    # Run the boundary check. Returns an object:
    #   ExitCode     0 clean / 1 violations / 2 usage or IO error
    #   Root         resolved root path
    #   HostProfile  host profile file used for extra identifier rules ($null = generic defaults only)
    #   ScannedFiles relative paths of scanned files (sorted, unique)
    #   SkippedFiles relative paths skipped as binary/unsupported/ignored
    #   Findings     @{ Path; Line; Pattern }
    #   Errors       human-readable IO/usage errors
    [CmdletBinding()]
    param(
        [string]$Root,
        [string[]]$Paths,
        [string]$HostProfilePath,
        [switch]$NoHostProfile
    )

    $errors = @()
    $findings = @()
    $scanned = @()
    $skipped = @()
    $rules = @(Get-BoundaryIdentifierRules)
    $hostProfile = $null

    # Host profile: the only source of host-specific identifier rules.
    # Explicit sources (-HostProfilePath / env) must exist; the beside-config
    # adapter is optional. A malformed profile fails closed (exit 2).
    if ($NoHostProfile -and -not [string]::IsNullOrWhiteSpace($HostProfilePath)) {
        $errors += '-NoHostProfile cannot be combined with -HostProfilePath'
    }
    else {
        $profileInfo = Resolve-BoundaryHostProfilePath -ExplicitPath $HostProfilePath -NoHostProfile ([bool]$NoHostProfile)
        try {
            $loadedProfile = Import-BoundaryHostProfile -Path $profileInfo.Path -Required $profileInfo.Required
            if ($null -ne $loadedProfile) {
                $hostProfile = $loadedProfile.Path
                foreach ($rule in @($loadedProfile.Rules)) { $rules += $rule }
            }
        }
        catch { $errors += $_.Exception.Message }
    }

    if (-not $Root) {
        # Default root: discovered from the script location, so the check behaves
        # identically from the old shim path, the module path and any cwd.
        $Root = Resolve-BoundaryDefaultRoot -StartDir $script:BoundaryToolsDir
        if (-not $Root) {
            $errors += "could not resolve a repo/install root from the script location ($script:BoundaryToolsDir) - pass -Root explicitly"
        }
    }

    $rootFull = $null
    try { $rootFull = [System.IO.Path]::GetFullPath($Root) }
    catch { $errors += "invalid root path '$Root': $($_.Exception.Message)" }
    if ($errors.Count -eq 0) {
        if (-not (Test-Path -LiteralPath $rootFull -PathType Container)) {
            $errors += "root path not found or not a directory: $rootFull"
        }
    }

    $targets = @()
    if ($errors.Count -eq 0) {
        if ($Paths -and @($Paths).Count -gt 0) {
            foreach ($p in @($Paths)) {
                $tp = $p
                if (-not [System.IO.Path]::IsPathRooted($tp)) { $tp = Join-Path $rootFull $tp }
                if (-not (Test-Path -LiteralPath $tp)) {
                    $errors += "target path not found: $p (under $rootFull)"
                }
                else {
                    $targets += [pscustomobject]@{ Path = $tp; Recurse = $true; MarkdownOnly = $false }
                }
            }
        }
        else {
            $agentsDir = Join-Path $rootFull 'agents'
            if (Test-Path -LiteralPath $agentsDir -PathType Container) {
                $targets += [pscustomobject]@{ Path = $agentsDir; Recurse = $false; MarkdownOnly = $true }
            }
            foreach ($m in @('modules/factory-agents', 'modules/factory-core')) {
                $mp = Join-Path $rootFull $m
                if (Test-Path -LiteralPath $mp -PathType Container) {
                    $targets += [pscustomobject]@{ Path = $mp; Recurse = $true; MarkdownOnly = $false }
                }
            }
            if ($targets.Count -eq 0) {
                $errors += "no boundary target found under $rootFull (expected agents/ or modules/factory-agents, modules/factory-core)"
            }
        }
    }

    if ($errors.Count -eq 0) {
        $fileMap = @{}
        foreach ($t in $targets) {
            $res = Get-BoundaryFilesFromTarget -TargetPath $t.Path -RootFull $rootFull -Recurse $t.Recurse -MarkdownOnly $t.MarkdownOnly
            if ($res.Error) { $errors += $res.Error; continue }
            foreach ($s in @($res.Skipped)) { $skipped += $s }
            foreach ($f in @($res.Files)) {
                $full = [System.IO.Path]::GetFullPath($f)
                if (-not $fileMap.ContainsKey($full)) { $fileMap[$full] = $true }
            }
        }
        foreach ($f in @($fileMap.Keys | Sort-Object)) {
            $rel = Get-BoundaryRelativePath -Path $f -RootFull $rootFull
            $scanned += $rel
            try { $findings += @(Find-BoundaryFindings -Path $f -DisplayPath $rel -Rules $rules) }
            catch { $errors += $_.Exception.Message }
        }
    }

    $exitCode = 0
    if ($errors.Count -gt 0) { $exitCode = 2 }
    elseif ($findings.Count -gt 0) { $exitCode = 1 }

    return [pscustomobject]@{
        ExitCode     = $exitCode
        Root         = $rootFull
        HostProfile  = $hostProfile
        ScannedFiles = @($scanned)
        SkippedFiles = @($skipped | Sort-Object -Unique)
        Findings     = @($findings)
        Errors       = @($errors)
    }
}

# --- CLI (skipped when dot-sourced) ----------------------------------------------

if ($MyInvocation.InvocationName -ne '.') {
    $result = Invoke-BoundaryCheck -Root $Root -Paths $Paths -HostProfilePath $HostProfilePath -NoHostProfile:$NoHostProfile
    Write-Host '[boundary] factory-agents / factory-core inference-identity check'
    if ($result.Root) { Write-Host ("[boundary] root: {0}" -f $result.Root) }
    if ($result.HostProfile) { Write-Host ("[boundary] host profile: {0}" -f $result.HostProfile) }
    else { Write-Host '[boundary] host profile: none (generic identifier defaults only)' }
    foreach ($e in @($result.Errors)) {
        Write-Host ("[boundary] ERROR: {0}" -f $e) -ForegroundColor Red
    }
    foreach ($f in @($result.Findings)) {
        Write-Host ("{0}:{1}: {2}" -f $f.Path, $f.Line, $f.Pattern)
    }
    if ($result.ExitCode -eq 0) {
        Write-Host ("[boundary] PASS: {0} file(s) scanned; no inference identity found." -f @($result.ScannedFiles).Count)
    }
    elseif ($result.ExitCode -eq 1) {
        $badFiles = @($result.Findings | ForEach-Object { $_.Path } | Sort-Object -Unique)
        Write-Host ("[boundary] FAIL: {0} finding(s) in {1} file(s) ({2} file(s) scanned)." -f @($result.Findings).Count, $badFiles.Count, @($result.ScannedFiles).Count) -ForegroundColor Red
    }
    else {
        Write-Host '[boundary] ERROR: check could not run (usage/IO error).' -ForegroundColor Red
    }
    exit $result.ExitCode
}
