# factory-modules.ps1 - module manifest loader / verifier for the Factory module layout.
#
# The module manifests (modules/<name>/manifest.json) are the source of truth for
# what is installed where. This tool is the single verifier shared by
# tools/bootstrap.ps1 (deploy), tools/doctor.ps1 (drift check) and
# tools/module-layout-tests.ps1.
#
# Commands (CLI):
#   factory-modules.ps1 list   [-ModulesRoot <path>] [-Json]
#   factory-modules.ps1 verify [-ModulesRoot <path>] [-Json]
#
# Exit codes: 0 = ok, 1 = verification failure, 2 = usage/IO error.
#
# Dot-sourceable: functions are exported; the CLI block only runs when the script
# is executed directly (doctor.ps1 dot-sources it, like boundary-check.ps1).
#
# Compatibility: Windows PowerShell 5.1 and PowerShell 7 (no ternary, no ??,
# no -AsHashtable, no GetRelativePath).

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = 'list',
    [string]$ModulesRoot,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

# The canonical module set of this repository (used by doctor's presence check).
$script:FactoryExpectedModules = @(
    'factory-core', 'factory-agents', 'factory-tools', 'factory-config',
    'factory-skills', 'factory-commands', 'factory-adapters', 'factory-themes'
)

$script:FactoryModuleKinds = @('core', 'agents', 'tools', 'config', 'skills', 'commands', 'adapter', 'themes')

# Installed-destination roots each module kind may write to (global LiveDir-relative).
$script:FactoryDestPrefixes = @{
    core     = @('orchestration/harness/')
    agents   = @('agents/')
    tools    = @('tools/')
    config   = @('AGENTS.md', 'orchestration/factory/')
    skills   = @('skills/')
    commands = @('commands/')
    adapter  = @('factory/adapters/')
    themes   = @('themes/')
}

# Compatibility path in the module source tree: the engine and its self-tests
# resolve helpers from the grandparent of the engine dir, which in the module
# layout is modules/. This forwarder directory is not a module (no manifest).
$script:FactoryCompatDirs = @('tools')

# ---------------------------------------------------------------- helpers

function Write-FactoryModuleError {
    param([string]$Message)
    Write-Host "[factory-modules][ERROR] $Message" -ForegroundColor Red
}

function Resolve-FactoryDefaultRoot {
    # Repo/install root from this script's location:
    #   live install    : <root>/tools            -> <root>
    #   module checkout : <repo>/modules/factory-tools/tools -> <repo>
    $root = Split-Path -Parent $PSScriptRoot
    if (-not (Test-Path -LiteralPath (Join-Path $root 'modules'))) {
        $candidate = Split-Path -Parent (Split-Path -Parent $root)
        if (Test-Path -LiteralPath (Join-Path $candidate 'modules')) { $root = $candidate }
    }
    return $root
}

function ConvertTo-FactoryModuleVersion {
    # Loose semver parse: returns @{ Parts = @(major,minor,patch); Raw = ... } or $null.
    param([string]$Version)
    if (-not $Version) { return $null }
    $m = [regex]::Match($Version.Trim(), '^(\d+)(?:\.(\d+))?(?:\.(\d+))?')
    if (-not $m.Success) { return $null }
    $parts = @([int]$m.Groups[1].Value,
               [int]$(if ($m.Groups[2].Success) { $m.Groups[2].Value } else { '0' }),
               [int]$(if ($m.Groups[3].Success) { $m.Groups[3].Value } else { '0' }))
    return @{ Parts = $parts; Raw = $Version }
}

function Compare-FactoryModuleVersion {
    # -1 / 0 / 1 comparison of two parsed versions.
    param($Left, $Right)
    for ($i = 0; $i -lt 3; $i++) {
        if ($Left.Parts[$i] -lt $Right.Parts[$i]) { return -1 }
        if ($Left.Parts[$i] -gt $Right.Parts[$i]) { return 1 }
    }
    return 0
}

function Test-FactoryModuleConstraint {
    # One range token (or a comma-separated conjunction) against a version string.
    # Supported: >= > <= < = == ^ ~  (bare version == exact).
    param([string]$Version, [string]$Range)
    $have = ConvertTo-FactoryModuleVersion $Version
    if (-not $have) { return $false }
    foreach ($tokenRaw in ($Range -split ',')) {
        $token = $tokenRaw.Trim()
        if (-not $token) { continue }
        $m = [regex]::Match($token, '^(>=|<=|==|>|<|=|\^|~)?\s*(\d+(?:\.\d+){0,2})$')
        if (-not $m.Success) { return $false }
        $op = $m.Groups[1].Value
        $req = ConvertTo-FactoryModuleVersion $m.Groups[2].Value
        if (-not $req) { return $false }
        $cmp = Compare-FactoryModuleVersion $have $req
        $ok = $false
        switch ($op) {
            '>=' { $ok = ($cmp -ge 0) }
            '>'  { $ok = ($cmp -gt 0) }
            '<=' { $ok = ($cmp -le 0) }
            '<'  { $ok = ($cmp -lt 0) }
            '^'  { $ok = (($cmp -ge 0) -and ($have.Parts[0] -eq $req.Parts[0])) }
            '~'  { $ok = (($cmp -ge 0) -and ($have.Parts[0] -eq $req.Parts[0]) -and ($have.Parts[1] -eq $req.Parts[1])) }
            default { $ok = ($cmp -eq 0) }
        }
        if (-not $ok) { return $false }
    }
    return $true
}

function Get-FactoryFileSha256 {
    # SHA-256 of a module source file with line endings normalized to LF.
    # Reason: the manifests are committed to git, which stores LF (core.autocrlf
    # converts on checkout), so a raw hash would differ between a CRLF Windows
    # checkout and an LF checkout. Normalizing makes the digest equal to the
    # committed blob's SHA-256 on every platform.
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $ms = New-Object System.IO.MemoryStream
    try {
        $i = 0
        while ($i -lt $bytes.Length) {
            $cr = [Array]::IndexOf($bytes, [byte]13, $i)
            if ($cr -lt 0) { $cr = $bytes.Length }
            if ($cr -gt $i) { $ms.Write($bytes, $i, $cr - $i) }
            if ($cr -lt $bytes.Length -and ($cr + 1) -lt $bytes.Length -and $bytes[$cr + 1] -eq 10) {
                # Skip CR before LF (LF-normalized).
                $i = $cr + 1
            }
            elseif ($cr -lt $bytes.Length) {
                $ms.WriteByte($bytes[$cr])
                $i = $cr + 1
            }
            else {
                $i = $bytes.Length
            }
        }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { $digest = $sha.ComputeHash($ms.ToArray()) } finally { $sha.Dispose() }
    }
    finally { $ms.Dispose() }
    return (($digest | ForEach-Object { $_.ToString('X2') }) -join '')
}

function Test-FactoryRelativeDest {
    # No rooted paths, no traversal, no empty segments; returns the normalized
    # forward-slash path or $null when invalid.
    param([string]$Dest)
    if (-not $Dest -or [System.IO.Path]::IsPathRooted($Dest)) { return $null }
    if ($Dest -match '^[A-Za-z]:') { return $null }
    $segs = @($Dest -split '[\\/]')
    foreach ($s in $segs) {
        if (-not $s -or $s -eq '.' -or $s -eq '..') { return $null }
    }
    return ($segs -join '/')
}

function Get-FactoryModules {
    # Load every modules/<name>/manifest.json under the root. Returns objects:
    #   Name Version Kind Root ManifestPath Manifest Requires Install Files
    # Throws on unreadable/invalid JSON (the verifier converts that to an error).
    param([string]$ModulesRoot)
    $out = @()
    if (-not (Test-Path -LiteralPath $ModulesRoot -PathType Container)) { return @() }
    foreach ($dir in @(Get-ChildItem -LiteralPath $ModulesRoot -Directory | Sort-Object Name)) {
        $manifestPath = Join-Path $dir.FullName 'manifest.json'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { continue }
        $raw = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8
        $manifest = $raw | ConvertFrom-Json
        $files = @()
        if ($manifest.PSObject.Properties['files']) { $files = @($manifest.files) }
        $requires = @()
        if ($manifest.PSObject.Properties['requires']) { $requires = @($manifest.requires) }
        $out += [pscustomobject]@{
            Name         = [string]$manifest.name
            Version      = [string]$manifest.version
            Kind         = [string]$manifest.kind
            Root         = $dir.FullName
            DirName      = $dir.Name
            ManifestPath = $manifestPath
            Manifest     = $manifest
            Requires     = $requires
            Install      = $manifest.install
            Files        = $files
        }
    }
    return @($out)
}

function Resolve-FactoryModuleOrder {
    # Dependency-respecting install order (Kahn). Returns @{ Order = @(names); Errors = @() }.
    param([object[]]$Modules)
    $errors = @()
    $byName = @{}
    foreach ($m in $Modules) { $byName[$m.Name] = $m }
    $resolved = @()
    $remaining = @($byName.Keys | Sort-Object)
    # Canonical preference: core first, then the tools/config layer, then the rest
    # (dependencies still win - a module is only picked when its requires are met).
    $priority = @{ 'factory-core' = 0; 'factory-tools' = 1; 'factory-config' = 2; 'factory-agents' = 3; 'factory-skills' = 4; 'factory-commands' = 5; 'factory-themes' = 6; 'factory-adapters' = 7 }
    while ($remaining.Count -gt 0) {
        $progress = $false
        $candidates = @($remaining | Sort-Object { if ($priority.ContainsKey($_)) { $priority[$_] } else { 99 } }, { $_ })
        foreach ($name in $candidates) {
            $deps = @()
            foreach ($req in @($byName[$name].Requires)) {
                $depName = ([string]$req -split '@')[0]
                if ($depName -eq $name) { $errors += "module '$name' requires itself"; continue }
                if ($byName.ContainsKey($depName)) { $deps += $depName }
            }
            $unmet = @($deps | Where-Object { $resolved -notcontains $_ })
            if ($unmet.Count -eq 0) {
                $resolved += $name
                $remaining = @($remaining | Where-Object { $_ -ne $name })
                $progress = $true
                break
            }
        }
        if (-not $progress) { $errors += "dependency cycle among: $($remaining -join ', ')"; break }
    }
    return @{ Order = $resolved; Errors = $errors }
}

function Invoke-FactoryModuleVerify {
    # Verify the module set at -ModulesRoot. Returns:
    #   Ok      : $true when every check passed
    #   Errors  : @(string)
    #   Modules : @(module objects from Get-FactoryModules)
    # Checks: valid JSON, required fields, kind/schema/install, DAG (requires exist,
    # ranges parse + satisfy, no cycle), files[].src exists + sha256 matches,
    # dest mapping + no traversal, duplicate names/dests, optional expected set.
    param(
        [string]$ModulesRoot,
        [string[]]$ExpectedModules
    )
    $errors = @()
    $modules = @()
    if (-not (Test-Path -LiteralPath $ModulesRoot -PathType Container)) {
        $errors += "modules root not found: $ModulesRoot"
        return [pscustomobject]@{ Ok = $false; Errors = $errors; Modules = @() }
    }

    # Unknown directories: a directory without a manifest is only tolerated when
    # it is a documented compatibility path (modules/tools forwarders).
    foreach ($dir in @(Get-ChildItem -LiteralPath $ModulesRoot -Directory | Sort-Object Name)) {
        if (-not (Test-Path -LiteralPath (Join-Path $dir.FullName 'manifest.json'))) {
            if ($script:FactoryCompatDirs -notcontains $dir.Name) {
                $errors += "modules/$($dir.Name): directory has no manifest.json"
            }
        }
    }

    foreach ($dir in @(Get-ChildItem -LiteralPath $ModulesRoot -Directory | Sort-Object Name)) {
        $manifestPath = Join-Path $dir.FullName 'manifest.json'
        if (-not (Test-Path -LiteralPath $manifestPath)) { continue }
        try {
            $raw = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8
            $manifest = $raw | ConvertFrom-Json
            $files = @()
            if ($manifest.PSObject.Properties['files']) { $files = @($manifest.files) }
            $requires = @()
            if ($manifest.PSObject.Properties['requires']) { $requires = @($manifest.requires) }
            $modules += [pscustomobject]@{
                Name = [string]$manifest.name; Version = [string]$manifest.version
                Kind = [string]$manifest.kind; Root = $dir.FullName; DirName = $dir.Name
                ManifestPath = $manifestPath; Manifest = $manifest
                Requires = $requires; Install = $manifest.install; Files = $files
            }
        }
        catch {
            $errors += "modules/$($dir.Name)/manifest.json: invalid JSON: $($_.Exception.Message)"
        }
    }

    if ($modules.Count -eq 0) { $errors += "no module manifests found under $ModulesRoot" }

    $seenNames = @{}
    foreach ($m in $modules) {
        $label = "modules/$($m.DirName)"
        foreach ($field in 'name', 'version', 'schema', 'kind', 'install', 'requires', 'files') {
            if (-not $m.Manifest.PSObject.Properties[$field]) { $errors += "${label}: required field '$field' missing" }
        }
        if ($m.Name -ne $m.DirName) { $errors += "${label}: manifest name '$($m.Name)' != directory name '$($m.DirName)'" }
        if ($seenNames.ContainsKey($m.Name)) { $errors += "${label}: duplicate module name '$($m.Name)'" } else { $seenNames[$m.Name] = $true }
        if (-not (ConvertTo-FactoryModuleVersion $m.Version)) { $errors += "${label}: version '$($m.Version)' is not semver-like" }
        if ($m.Manifest.PSObject.Properties['schema'] -and ([int]$m.Manifest.schema) -ne 1) { $errors += "${label}: unsupported manifest schema '$($m.Manifest.schema)' (expected 1)" }
        if ($script:FactoryModuleKinds -notcontains $m.Kind) { $errors += "${label}: unknown kind '$($m.Kind)' (expected one of $($script:FactoryModuleKinds -join ', '))" }
        for ($i = 0; $i -lt $m.Files.Count; $i++) {
            $f = $m.Files[$i]
            if (-not $f.PSObject.Properties['src'] -or -not $f.PSObject.Properties['dest'] -or -not $f.PSObject.Properties['sha256']) {
                $errors += "${label}: files[$i] must have src, dest and sha256"; continue
            }
            $full = [System.IO.Path]::GetFullPath((Join-Path $m.Root ([string]$f.src)))
            $rootFull = [System.IO.Path]::GetFullPath($m.Root).TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
            if (-not $full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                $errors += "${label}: files[$i].src '$($f.src)' escapes the module root"
            }
            elseif (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
                $errors += "${label}: files[$i].src '$($f.src)' does not exist"
            }
            else {
                $actual = Get-FactoryFileSha256 -Path $full
                if ($actual -ne ([string]$f.sha256).ToUpperInvariant()) {
                    $errors += "${label}: files[$i] sha256 mismatch for '$($f.src)' (manifest $($f.sha256), actual $actual)"
                }
            }
            if ([string]$f.sha256 -notmatch '^[0-9A-Fa-f]{64}$') { $errors += "${label}: files[$i].sha256 is not a 64-hex SHA-256" }
            $normDest = Test-FactoryRelativeDest ([string]$f.dest)
            if (-not $normDest) { $errors += "${label}: files[$i].dest '$($f.dest)' is not a safe relative path" }
            else {
                $allowed = @()
                if ($script:FactoryDestPrefixes.ContainsKey($m.Kind)) { $allowed = @($script:FactoryDestPrefixes[$m.Kind]) }
                $okPrefix = $false
                foreach ($p in $allowed) {
                    if ($p.EndsWith('/')) { if ($normDest.StartsWith($p)) { $okPrefix = $true } }
                    elseif ($normDest -eq $p) { $okPrefix = $true }
                }
                if (-not $okPrefix) { $errors += "${label}: files[$i].dest '$($f.dest)' is outside the install roots for kind '$($m.Kind)' ($($allowed -join ', '))" }
            }
        }
        if ($m.Install) {
            if (-not $m.Install.PSObject.Properties['target']) { $errors += "${label}: install.target missing" }
            elseif (@('global', 'project', 'either') -notcontains [string]$m.Install.target) { $errors += "${label}: install.target '$($m.Install.target)' invalid (global|project|either)" }
        }
    }

    # duplicate destination detection (across modules)
    $destSeen = @{}
    foreach ($m in $modules) {
        foreach ($f in $m.Files) {
            $normDest = Test-FactoryRelativeDest ([string]$f.dest)
            if (-not $normDest) { continue }
            $key = $normDest.ToLowerInvariant()
            if ($destSeen.ContainsKey($key)) { $errors += "duplicate dest '$normDest' (modules '$($destSeen[$key])' and '$($m.Name)')" }
            else { $destSeen[$key] = $m.Name }
        }
    }

    # dependency graph: exists, parses, satisfies
    $byName = @{}
    foreach ($m in $modules) { $byName[$m.Name] = $m }
    foreach ($m in $modules) {
        foreach ($req in @($m.Requires)) {
            $reqStr = [string]$req
            $at = $reqStr.IndexOf('@')
            if ($at -lt 1) { $errors += "modules/$($m.DirName): requires '$reqStr' is not name@range"; continue }
            $depName = $reqStr.Substring(0, $at)
            $range = $reqStr.Substring($at + 1)
            if (-not $byName.ContainsKey($depName)) { $errors += "modules/$($m.DirName): requires unknown module '$depName'"; continue }
            $depVersion = $byName[$depName].Version
            $probe = ConvertTo-FactoryModuleVersion $depVersion
            if (-not $probe) { $errors += "modules/$($m.DirName): required module '$depName' has unparseable version '$depVersion'"; continue }
            if (-not (Test-FactoryModuleConstraint -Version $depVersion -Range $range)) {
                $errors += "modules/$($m.DirName): requires '$reqStr' but '$depName' is v$depVersion"
            }
        }
    }
    $order = Resolve-FactoryModuleOrder -Modules $modules
    $errors += @($order.Errors)

    if ($ExpectedModules) {
        foreach ($expected in $ExpectedModules) {
            if (-not $byName.ContainsKey($expected)) { $errors += "expected module '$expected' not found" }
        }
        foreach ($m in $modules) {
            if ($ExpectedModules -notcontains $m.Name) { $errors += "unexpected module '$($m.Name)' (not in the Factory module set)" }
        }
    }

    return [pscustomobject]@{
        Ok      = ($errors.Count -eq 0)
        Errors  = @($errors)
        Modules = @($modules)
        Order   = @($order.Order)
    }
}

function Format-FactoryModuleList {
    # Human-readable module list (name, version, kind, requires).
    param([object[]]$Modules)
    $lines = @()
    foreach ($m in @($Modules | Sort-Object Name)) {
        $req = if (@($m.Requires).Count -gt 0) { @($m.Requires) -join ', ' } else { '(none)' }
        $opt = ''
        if ($m.Install -and $m.Install.PSObject.Properties['optional'] -and $m.Install.optional) { $opt = ' [optional]' }
        $lines += ("{0,-16} {1,-8} {2,-9} requires: {3}{4}" -f $m.Name, $m.Version, $m.Kind, $req, $opt)
    }
    return $lines
}

# ---------------------------------------------------------------- CLI

if ($MyInvocation.InvocationName -ne '.') {
    try {
        if (-not $ModulesRoot) { $ModulesRoot = Join-Path (Resolve-FactoryDefaultRoot) 'modules' }
        switch ($Command.ToLowerInvariant()) {
            'list' {
                $mods = Get-FactoryModules -ModulesRoot $ModulesRoot
                if ($Json) {
                    $payload = @{ modules = @($mods | ForEach-Object {
                        @{ name = $_.Name; version = $_.Version; kind = $_.Kind; requires = @($_.Requires) } }) }
                    Write-Output ($payload | ConvertTo-Json -Depth 6)
                }
                else {
                    Write-Host "[factory-modules] $ModulesRoot"
                    Format-FactoryModuleList -Modules $mods | ForEach-Object { Write-Host $_ }
                }
                exit 0
            }
            'verify' {
                $res = Invoke-FactoryModuleVerify -ModulesRoot $ModulesRoot -ExpectedModules $script:FactoryExpectedModules
                if ($Json) {
                    Write-Output (@{
                        ok = $res.Ok
                        modules = @($res.Modules | ForEach-Object { @{ name = $_.Name; version = $_.Version; kind = $_.Kind } })
                        errors = @($res.Errors)
                    } | ConvertTo-Json -Depth 6)
                }
                elseif ($res.Ok) {
                    Write-Host ("[factory-modules] PASS: {0} module(s) verified ({1})" -f @($res.Modules).Count, (@($res.Modules | ForEach-Object { $_.Name }) -join ', '))
                }
                else {
                    Write-Host ("[factory-modules] FAIL: {0} problem(s)" -f @($res.Errors).Count) -ForegroundColor Red
                    foreach ($e in @($res.Errors)) { Write-Host "  $e" }
                }
                if ($res.Ok) { exit 0 } else { exit 1 }
            }
            default {
                Write-FactoryModuleError "unknown command '$Command' (expected list|verify)"
                exit 2
            }
        }
    }
    catch {
        Write-FactoryModuleError $_.Exception.Message
        exit 2
    }
}
