#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic, read-only drift check for AGENTS.md-referenced tools in a deployed tools directory (T505 / #633).

.DESCRIPTION
    Parses tools/*.ps1 references from an AGENTS.md file and compares them with:
      - the deployed tools directory (a copy of the repo's tools/ directory)
      - the repo source tools tree (modules/factory-tools/tools, or legacy tools/)

    Findings:
      missing-in-deployed (FAIL, exit 1)   AGENTS.md-referenced tool absent from deployed dir
      hash-drift (FAIL, exit 1, -VerifyHashes) deployed file bytes differ from repo source
      unexpected-in-deployed (WARN)        deployed file not referenced by AGENTS.md
      no-repo-source (WARN)                deployed file has no counterpart in the repo source tree
      missing-in-repo-source (WARN)        AGENTS.md reference has no repo source file

    No host path is assumed: -DeployedToolsDir must be passed explicitly or supplied via
    the DEPLOYED_TOOLS_DIR (or OPENCODE_DEPLOYED_TOOLS_DIR) environment variable.
    Read-only: never writes to the deployed directory or to the repository.

.PARAMETER RepoRoot
    Repository root. Auto-detected from this script's location when omitted.

.PARAMETER DeployedToolsDir
    Deployed tools directory to inspect. Falls back to $env:DEPLOYED_TOOLS_DIR, then
    $env:OPENCODE_DEPLOYED_TOOLS_DIR; fails closed (exit 2) when neither is set.

.PARAMETER AgentsPath
    AGENTS.md file whose tools/*.ps1 references define the required set.
    Default: <RepoRoot>/config/AGENTS.md, or <RepoRoot>/AGENTS.md if absent.

.PARAMETER VerifyHashes
    Also compare raw bytes (SHA-256) of deployed files against repo sources.

.PARAMETER Json
    Emit machine-readable JSON only (otherwise human findings + a SUMMARY line).

.OUTPUTS
    Exit 0 = clean (no FAIL findings; WARN allowed), 1 = drift, 2 = usage/IO error.
    Compatibility: Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot,
    [string]$DeployedToolsDir,
    [string]$AgentsPath,
    [switch]$VerifyHashes,
    [switch]$Json
)
$ErrorActionPreference = 'Stop'

$script:ToolName = 'deployed-tools-drift-check'

function Write-DriftError {
    param([string]$Message)
    Write-Output "[$script:ToolName][ERROR] $Message"
}

function Sort-OrdinalKeys {
    param([System.Collections.IEnumerable]$Keys)
    $arr = @($Keys)
    [Array]::Sort($arr, [StringComparer]::OrdinalIgnoreCase)
    return @($arr)
}

function Resolve-DriftRepoRoot {
    param([string]$Start)
    if ($Start) { return [System.IO.Path]::GetFullPath($Start) }
    $cur = $PSScriptRoot
    for ($i = 0; $i -lt 6; $i++) {
        if (Test-Path -LiteralPath (Join-Path $cur 'config\AGENTS.md') -PathType Leaf) { return $cur }
        if (Test-Path -LiteralPath (Join-Path $cur 'AGENTS.md') -PathType Leaf) { return $cur }
        $parent = Split-Path -Parent $cur
        if (-not $parent -or $parent -eq $cur) { break }
        $cur = $parent
    }
    return (Split-Path -Parent $PSScriptRoot)
}

function Get-RepoToolsSourceDir {
    param([string]$Root)
    $moduleTools = Join-Path $Root 'modules\factory-tools\tools'
    if (Test-Path -LiteralPath $moduleTools -PathType Container) { return $moduleTools }
    $legacyTools = Join-Path $Root 'tools'
    if (Test-Path -LiteralPath $legacyTools -PathType Container) { return $legacyTools }
    return $null
}

function Get-RelativePs1Map {
    # Returns a case-insensitive map: 'tools/<relative path>' -> full file path.
    param([string]$BaseDir)
    $map = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    if (-not (Test-Path -LiteralPath $BaseDir -PathType Container)) { return $map }
    $prefix = $BaseDir.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    foreach ($f in @(Get-ChildItem -LiteralPath $BaseDir -Filter '*.ps1' -File -Recurse)) {
        $rel = $f.FullName.Substring($prefix.Length) -replace '\\', '/'
        $map['tools/' + $rel] = $f.FullName
    }
    return $map
}

function Get-RepoSourceFile {
    # Resolve a 'tools/<rel>' key against the canonical module source tree first,
    # then the legacy root tools/ directory.
    param([string]$Root, [string]$Rel)
    $tail = $Rel -replace '^tools/', ''
    $tail = $tail -replace '/', [System.IO.Path]::DirectorySeparatorChar
    $candidates = @(
        (Join-Path $Root ('modules\factory-tools\tools\' + $tail)),
        (Join-Path $Root ('tools\' + $tail))
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

function Get-RawSha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
        $digest = $sha.ComputeHash($bytes)
        return (($digest | ForEach-Object { $_.ToString('X2') }) -join '')
    }
    finally { $sha.Dispose() }
}

function New-DriftFinding {
    param([string]$Severity, [string]$Kind, [string]$Path, [string]$Message)
    return [ordered]@{ severity = $Severity; kind = $Kind; path = $Path; message = $Message }
}

try {
    # ---------------------------------------------------------------- usage / inputs
    if (-not $DeployedToolsDir) {
        $DeployedToolsDir = [Environment]::GetEnvironmentVariable('DEPLOYED_TOOLS_DIR')
        if ([string]::IsNullOrWhiteSpace($DeployedToolsDir)) {
            $DeployedToolsDir = [Environment]::GetEnvironmentVariable('OPENCODE_DEPLOYED_TOOLS_DIR')
        }
    }
    if ([string]::IsNullOrWhiteSpace($DeployedToolsDir)) {
        Write-DriftError '-DeployedToolsDir is not set and env vars DEPLOYED_TOOLS_DIR / OPENCODE_DEPLOYED_TOOLS_DIR are unset. Pass -DeployedToolsDir <path> or set DEPLOYED_TOOLS_DIR; no host path is assumed.'
        exit 2
    }
    $DeployedToolsDir = [System.IO.Path]::GetFullPath($DeployedToolsDir)
    if (-not (Test-Path -LiteralPath $DeployedToolsDir -PathType Container)) {
        Write-DriftError "deployed tools directory not found: $DeployedToolsDir"
        exit 2
    }

    $RepoRoot = Resolve-DriftRepoRoot -Start $RepoRoot
    if (-not (Test-Path -LiteralPath $RepoRoot -PathType Container)) {
        Write-DriftError "repo root not found: $RepoRoot"
        exit 2
    }
    if (-not $AgentsPath) {
        $AgentsPath = Join-Path $RepoRoot 'config\AGENTS.md'
        if (-not (Test-Path -LiteralPath $AgentsPath -PathType Leaf)) {
            $AgentsPath = Join-Path $RepoRoot 'AGENTS.md'
        }
    }
    $AgentsPath = [System.IO.Path]::GetFullPath($AgentsPath)
    if (-not (Test-Path -LiteralPath $AgentsPath -PathType Leaf)) {
        Write-DriftError "AGENTS.md not found: $AgentsPath"
        exit 2
    }
    $repoToolsDir = Get-RepoToolsSourceDir -Root $RepoRoot
    if (-not $repoToolsDir) {
        Write-DriftError "repo tools source directory not found under $RepoRoot"
        exit 2
    }

    # ---------------------------------------------------------------- sets
    $agentsText = [System.IO.File]::ReadAllText($AgentsPath)
    $refSet = [System.Collections.Generic.Dictionary[string, bool]]::new([StringComparer]::OrdinalIgnoreCase)
    $refPattern = '(?<![A-Za-z0-9._\-])tools[\\/]([A-Za-z0-9._\-]+(?:[\\/][A-Za-z0-9._\-]+)*\.ps1)'
    foreach ($m in [regex]::Matches($agentsText, $refPattern)) {
        $rel = 'tools/' + ($m.Groups[1].Value -replace '\\', '/')
        if (-not $refSet.ContainsKey($rel)) { $refSet[$rel] = $true }
    }

    $deployedMap = Get-RelativePs1Map -BaseDir $DeployedToolsDir
    $repoMap = Get-RelativePs1Map -BaseDir $repoToolsDir
    # Also accept legacy root tools/ as a valid repo source for tools not yet
    # declared in modules/factory-tools/manifest.json (module tree wins on conflict).
    $legacyToolsDir = Join-Path $RepoRoot 'tools'
    if ($legacyToolsDir -ne $repoToolsDir -and (Test-Path -LiteralPath $legacyToolsDir -PathType Container)) {
        foreach ($kv in (Get-RelativePs1Map -BaseDir $legacyToolsDir).GetEnumerator()) {
            if (-not $repoMap.ContainsKey($kv.Key)) { $repoMap[$kv.Key] = $kv.Value }
        }
    }

    $referenced = @(Sort-OrdinalKeys -Keys $refSet.Keys)
    $deployed = @(Sort-OrdinalKeys -Keys $deployedMap.Keys)
    $repoSource = @(Sort-OrdinalKeys -Keys $repoMap.Keys)

    $findings = [System.Collections.Generic.List[object]]::new()
    $missingInDeployed = @()
    $unexpectedInDeployed = @()
    $orphanInDeployed = @()
    $missingInRepo = @()
    $hashDrift = @()

    foreach ($rel in $referenced) {
        if (-not $deployedMap.ContainsKey($rel)) {
            $missingInDeployed += $rel
            $findings.Add((New-DriftFinding 'FAIL' 'missing-in-deployed' $rel 'referenced by AGENTS.md but absent from deployed tools directory'))
        }
        if (-not $repoMap.ContainsKey($rel)) {
            $missingInRepo += $rel
            $findings.Add((New-DriftFinding 'WARN' 'missing-in-repo-source' $rel 'referenced by AGENTS.md but absent from repo source tree'))
        }
    }

    foreach ($rel in $deployed) {
        $noRepoSource = (-not $repoMap.ContainsKey($rel))
        $notReferenced = (-not $refSet.ContainsKey($rel))
        if ($notReferenced) {
            $unexpectedInDeployed += $rel
            $reason = if ($noRepoSource) { 'no repo source' } else { 'not referenced by AGENTS.md' }
            $findings.Add((New-DriftFinding 'WARN' 'unexpected-in-deployed' $rel $reason))
        }
        elseif ($noRepoSource) {
            $orphanInDeployed += $rel
            $findings.Add((New-DriftFinding 'WARN' 'no-repo-source' $rel 'deployed file has no counterpart in repo source tree'))
        }
        if ($noRepoSource -and $notReferenced) { $orphanInDeployed += $rel }
    }

    if ($VerifyHashes) {
        foreach ($rel in $deployed) {
            $repoFile = Get-RepoSourceFile -Root $RepoRoot -Rel $rel
            if (-not $repoFile) { continue }
            $deployedHash = Get-RawSha256 -Path $deployedMap[$rel]
            $repoHash = Get-RawSha256 -Path $repoFile
            if ($deployedHash -ne $repoHash) {
                $hashDrift += [ordered]@{ path = $rel; deployed_sha256 = $deployedHash; repo_sha256 = $repoHash }
                $findings.Add((New-DriftFinding 'FAIL' 'hash-drift' $rel ("deployed bytes differ from repo source ($deployedHash vs $repoHash)")))
            }
        }
    }

    $failCount = @($findings | Where-Object { $_.severity -eq 'FAIL' }).Count
    $warnCount = @($findings | Where-Object { $_.severity -eq 'WARN' }).Count
    $verdict = if ($failCount -gt 0) { 'FAIL' } elseif ($warnCount -gt 0) { 'WARN' } else { 'PASS' }
    $exitCode = if ($failCount -gt 0) { 1 } else { 0 }

    $counts = [ordered]@{
        referenced        = $referenced.Count
        deployed          = $deployed.Count
        repo_source       = $repoSource.Count
        missing_in_deployed    = $missingInDeployed.Count
        unexpected_in_deployed = $unexpectedInDeployed.Count
        orphan_in_deployed     = $orphanInDeployed.Count
        missing_in_repo_source = $missingInRepo.Count
        hash_drift             = $hashDrift.Count
        fail              = $failCount
        warn              = $warnCount
    }

    if ($Json) {
        $payload = [ordered]@{
            tool             = $script:ToolName
            verdict          = $verdict
            exit_code        = $exitCode
            repo_root        = $RepoRoot
            deployed_tools_dir = $DeployedToolsDir
            agents_path      = $AgentsPath
            verify_hashes    = [bool]$VerifyHashes
            counts           = $counts
            referenced       = $referenced
            deployed         = $deployed
            repo_source      = $repoSource
            missing_in_deployed    = $missingInDeployed
            unexpected_in_deployed = $unexpectedInDeployed
            orphan_in_deployed     = $orphanInDeployed
            missing_in_repo_source = $missingInRepo
            hash_drift       = @($hashDrift)
            findings         = @($findings)
        }
        Write-Output ($payload | ConvertTo-Json -Depth 8)
    }
    else {
        Write-Output ("[$script:ToolName] $verdict deployed=$DeployedToolsDir agents=$AgentsPath referenced=$($counts.referenced) deployed_count=$($counts.deployed) missing=$($counts.missing_in_deployed) unexpected=$($counts.unexpected_in_deployed) hash_drift=$($counts.hash_drift)")
        foreach ($f in $findings) {
            Write-Output ("  {0} [{1}] {2} ({3})" -f $f.severity, $f.kind, $f.path, $f.message)
        }
        Write-Output ("SUMMARY verdict={0} missing={1} unexpected={2} hash_drift={3} referenced={4} deployed={5}" -f $verdict, $counts.missing_in_deployed, $counts.unexpected_in_deployed, $counts.hash_drift, $counts.referenced, $counts.deployed)
    }
    exit $exitCode
}
catch {
    Write-DriftError $_.Exception.Message
    exit 2
}
