#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic, read-only PDG backfill audit of registered projects (T444 / T1091).

.DESCRIPTION
    Reproduces every registry and probe figure in
    docs/reports/2026-12-30-pdg-backfill-audit.md from live machine state plus
    the shipped PDG builder/baseline. Read-only: probes call
    tools/pdg-build.ps1 baseline with an explicit temp -BaselineOut, which
    writes only that temp file. No project repository, registry, baseline or
    lock is modified.

    Collected figures:
      - registry summary and per-project inventory (on disk, .harness,
        pdg.json / pdg.lock.json / pdg.config.json, modules/ presence, probe)
      - factory tree: module manifest count, factory-modules verify result
      - shipped baseline: packages / edges / bodySha256 / violations / cycles
      - config rebuild with orchestration/harness/pdg.factory.config.json
      - structure-only probe with the graph id pinned (checkout-path independent)

    Determinism: pass -Now <iso8601> to pin metadata.generatedAt on every
    probe (bodySha256 excludes metadata). Without a config the builder falls
    back to the checkout directory name as the graph id (and that id is part
    of bodySha256), so the structureOnly block pins id to the factory config
    id and is reproducible from any checkout path.

.PARAMETER RepoRoot
    Repository root. Auto-detected from this script's location when omitted.

.PARAMETER RegistryPath
    Projects registry JSON. Default:
    %USERPROFILE%\.config\opencode\orchestration\state\projects.json

.PARAMETER Now
    Probe timestamp (ISO-8601 UTC). Defaults to the current UTC time.

.PARAMETER OutFile
    Optional path to write the audit JSON (UTF-8 no BOM, LF).

.PARAMETER BaseRef
    Git ref recorded as the base revision (default: origin/main; falls back
    to HEAD when the ref cannot be resolved).

.PARAMETER SkipProjectProbe
    Skip the per-registry-project pdg-build baseline probe (inventory only).

.PARAMETER Json
    Emit machine-readable JSON to stdout instead of the human summary.

.OUTPUTS
    Exit codes: 0 = ok, 2 = usage / IO error.
    Windows PowerShell 5.1 and PowerShell 7 compatible.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$RegistryPath = '',
    [string]$Now = '',
    [string]$OutFile = '',
    [string]$BaseRef = 'origin/main',
    [switch]$SkipProjectProbe,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $probe = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
    while ($probe) {
        if (Test-Path -LiteralPath (Join-Path $probe 'modules\factory-tools\manifest.json') -PathType Leaf) { break }
        $parent = Split-Path -Parent $probe
        if (-not $parent -or $parent -eq $probe) { break }
        $probe = $parent
    }
    $RepoRoot = $probe
}
$RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)
if ([string]::IsNullOrWhiteSpace($RegistryPath)) {
    $RegistryPath = Join-Path $env:USERPROFILE '.config\opencode\orchestration\state\projects.json'
}
$RegistryPath = [System.IO.Path]::GetFullPath($RegistryPath)

$probeTime = $Now
if ([string]::IsNullOrWhiteSpace($probeTime)) {
    $probeTime = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

$hostExe = (Get-Process -Id $PID).Path

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
    }
    catch {
        return $null
    }
}

function Get-ShortRevision {
    param([string]$Root, [string]$Ref)
    if ($Ref) {
        $r = (& git -C $Root rev-parse --short=8 $Ref 2>$null)
        if ($LASTEXITCODE -eq 0 -and $r) { return ([string]$r).Trim() }
    }
    $r = (& git -C $Root rev-parse --short=8 HEAD 2>$null)
    if ($LASTEXITCODE -eq 0 -and $r) { return ([string]$r).Trim() }
    return ''
}

function Get-PdgBuildPath {
    param([string]$Root)
    $p = Join-Path $Root 'tools\pdg-build.ps1'
    if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    $p = Join-Path $Root 'modules\factory-tools\tools\pdg-build.ps1'
    if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    return ''
}

function Invoke-PdgProbe {
    param(
        [string]$PdgBuildPath,
        [string]$Root,
        [string]$ConfigPath,
        [string]$Stamp
    )
    if (-not $PdgBuildPath) {
        return [ordered]@{ ok = $false; error = 'pdg-build.ps1 not found'; packages = 0; edges = 0; violations = 0; cycles = 0; id = ''; bodySha256 = '' }
    }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pdg-audit-' + [guid]::NewGuid().ToString('N') + '.json')
    $cliArgs = @('-NoProfile', '-File', $PdgBuildPath, 'baseline', '-RepoRoot', $Root, '-BaselineOut', $tmp, '-Now', $Stamp, '-Json')
    if ($ConfigPath) { $cliArgs += @('-ConfigPath', $ConfigPath) }
    $null = & $hostExe @cliArgs 2>$null
    $code = $LASTEXITCODE
    $graph = Read-JsonFile -Path $tmp
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    if ($null -eq $graph) {
        return [ordered]@{ ok = $false; error = ('probe failed (exit ' + $code + ')'); packages = 0; edges = 0; violations = 0; cycles = 0; id = ''; bodySha256 = '' }
    }
    $violations = @()
    foreach ($v in @($graph.metrics.violations)) {
        if ($null -eq $v) { continue }
        $violations += [ordered]@{
            kind = [string]$v.kind
            edge = [string]$v.edge
            detail = [string]$v.detail
        }
    }
    $cycles = @()
    foreach ($c in @($graph.metrics.cycles)) {
        if ($null -eq $c) { continue }
        $cycles += [ordered]@{
            severity = [string]$c.severity
            edgeClasses = [string](@($c.edgeClasses) -join ' ')
            packages = [string](@($c.packages) -join ' ')
        }
    }
    $sha = ''
    if ($graph.metadata -and $graph.metadata.PSObject.Properties['bodySha256']) {
        $sha = [string]$graph.metadata.bodySha256
    }
    return [ordered]@{
        ok = ($code -eq 0)
        id = [string]$graph.id
        packages = @($graph.packages).Count
        edges = @($graph.edges).Count
        violations = $violations.Count
        cycles = $cycles.Count
        bodySha256 = $sha
        violationDetails = $violations
        cycleDetails = $cycles
    }
}

# --- registry inventory -----------------------------------------------------
$registry = Read-JsonFile -Path $RegistryPath
$registryRows = @()
$registryExists = 0
$registryMissing = 0
$registryWithHarness = 0
$registryWithoutHarness = 0
$registryWithArtefacts = 0

$pdgBuildPath = Get-PdgBuildPath -Root $RepoRoot

if ($registry -and $registry.PSObject.Properties['projects']) {
    $idx = 0
    foreach ($item in @($registry.projects)) {
        $idx++
        $path = [string]$item.path
        $exists = $false
        if ($path) { $exists = Test-Path -LiteralPath $path -PathType Container }
        $harness = $false
        $pdgJson = $false
        $pdgLock = $false
        $pdgConfig = $false
        $modulesDir = $false
        if ($exists) {
            $harness = Test-Path -LiteralPath (Join-Path $path '.harness') -PathType Container
            if ($harness) {
                $pdgJson = Test-Path -LiteralPath (Join-Path $path '.harness\pdg.json') -PathType Leaf
                $pdgLock = Test-Path -LiteralPath (Join-Path $path '.harness\pdg.lock.json') -PathType Leaf
                $pdgConfig = Test-Path -LiteralPath (Join-Path $path '.harness\pdg.config.json') -PathType Leaf
            }
            $modulesDir = Test-Path -LiteralPath (Join-Path $path 'modules') -PathType Container
        }
        $hasArtefact = ($pdgJson -or $pdgLock -or $pdgConfig)
        if ($exists) {
            $registryExists++
            if ($harness) { $registryWithHarness++ } else { $registryWithoutHarness++ }
        }
        else {
            $registryMissing++
        }
        if ($hasArtefact) { $registryWithArtefacts++ }

        $probeResult = $null
        if ($exists -and -not $SkipProjectProbe) {
            $probeResult = Invoke-PdgProbe -PdgBuildPath $pdgBuildPath -Root $path -ConfigPath '' -Stamp $probeTime
        }

        $row = [ordered]@{
            index = $idx
            path = $path
            exists = $exists
            harness = $harness
            pdgJson = $pdgJson
            pdgLock = $pdgLock
            pdgConfig = $pdgConfig
            modulesDir = $modulesDir
            probe = $probeResult
        }
        $registryRows += $row
    }
}

$registryBlock = [ordered]@{
    path = $RegistryPath
    entries = @($registryRows).Count
    existsOnDisk = $registryExists
    missingOnDisk = $registryMissing
    withHarness = $registryWithHarness
    withoutHarness = $registryWithoutHarness
    withPdgArtefacts = $registryWithArtefacts
    probeSkipped = [bool]$SkipProjectProbe
    projects = @($registryRows)
}

# --- factory tree figures ---------------------------------------------------
$moduleNames = @()
$modulesRoot = Join-Path $RepoRoot 'modules'
if (Test-Path -LiteralPath $modulesRoot -PathType Container) {
    foreach ($dir in @(Get-ChildItem -LiteralPath $modulesRoot -Directory | Sort-Object Name)) {
        $mp = Join-Path $dir.FullName 'manifest.json'
        if (Test-Path -LiteralPath $mp -PathType Leaf) { $moduleNames += [string]$dir.Name }
    }
}

$verifyScript = Join-Path $RepoRoot 'tools\factory-modules.ps1'
$verifyBlock = [ordered]@{ ok = $false; exitCode = 2; summary = 'factory-modules.ps1 not found' }
if (Test-Path -LiteralPath $verifyScript -PathType Leaf) {
    $verifyOut = (& $hostExe -NoProfile -File $verifyScript verify 2>&1 | Out-String)
    $verifyCode = $LASTEXITCODE
    $verifyLines = @($verifyOut -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
    $summary = ''
    if ($verifyLines.Count -gt 0) { $summary = [string]$verifyLines[$verifyLines.Count - 1] }
    $verifyBlock = [ordered]@{
        ok = ($verifyCode -eq 0)
        exitCode = $verifyCode
        summary = $summary.Trim()
    }
}

$shippedBaseline = $null
$baselinePath = Join-Path $RepoRoot 'orchestration\harness\pdg.baseline.json'
$baselineLockPath = Join-Path $RepoRoot 'orchestration\harness\pdg.baseline.lock.json'
$baselineGraph = Read-JsonFile -Path $baselinePath
if ($baselineGraph) {
    $bSha = ''
    if ($baselineGraph.metadata -and $baselineGraph.metadata.PSObject.Properties['bodySha256']) { $bSha = [string]$baselineGraph.metadata.bodySha256 }
    $lock = Read-JsonFile -Path $baselineLockPath
    $lockSha = ''
    if ($lock -and $lock.PSObject.Properties['bodySha256']) { $lockSha = [string]$lock.bodySha256 }
    $shippedBaseline = [ordered]@{
        packages = @($baselineGraph.packages).Count
        edges = @($baselineGraph.edges).Count
        violations = @($baselineGraph.metrics.violations).Count
        cycles = @($baselineGraph.metrics.cycles).Count
        bodySha256 = $bSha
        lockBodySha256 = $lockSha
    }
}

$factoryConfigPath = Join-Path $RepoRoot 'orchestration\harness\pdg.factory.config.json'
if (-not (Test-Path -LiteralPath $factoryConfigPath -PathType Leaf)) { $factoryConfigPath = '' }

$configRebuild = $null
if ($factoryConfigPath) {
    $configRebuild = Invoke-PdgProbe -PdgBuildPath $pdgBuildPath -Root $RepoRoot -ConfigPath $factoryConfigPath -Stamp $probeTime
}

# Structure-only probe with a pinned graph id so bodySha256 is independent of
# the checkout directory name (default probe id = repo dir basename).
$canonicalId = [System.IO.Path]::GetFileName($RepoRoot.TrimEnd('\', '/'))
if ($factoryConfigPath) {
    $factoryCfg = Read-JsonFile -Path $factoryConfigPath
    if ($factoryCfg -and $factoryCfg.PSObject.Properties['id'] -and -not [string]::IsNullOrWhiteSpace([string]$factoryCfg.id)) {
        $canonicalId = [string]$factoryCfg.id
    }
}
$pinConfigPath = Join-Path ([System.IO.Path]::GetTempPath()) ('pdg-audit-pin-' + [guid]::NewGuid().ToString('N') + '.json')
try {
    $pinText = '{"schema":1,"id":"' + $canonicalId + '"}'
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($pinConfigPath, $pinText, $utf8NoBom)
    $structureOnly = Invoke-PdgProbe -PdgBuildPath $pdgBuildPath -Root $RepoRoot -ConfigPath $pinConfigPath -Stamp $probeTime
    $structureOnly['pinnedId'] = $canonicalId
}
finally {
    Remove-Item -LiteralPath $pinConfigPath -Force -ErrorAction SilentlyContinue
}

$result = [ordered]@{
    schema = 1
    tool = 'pdg-backfill-audit.ps1'
    probeTime = $probeTime
    baseRevision = Get-ShortRevision -Root $RepoRoot -Ref $BaseRef
    repoRoot = $RepoRoot
    registry = $registryBlock
    factory = [ordered]@{
        moduleManifestCount = $moduleNames.Count
        moduleNames = @($moduleNames)
        modulesVerify = $verifyBlock
        shippedBaseline = $shippedBaseline
        configRebuild = $configRebuild
        structureOnly = $structureOnly
        factoryConfigPresent = [bool]($factoryConfigPath -ne '')
    }
}

$jsonText = ($result | ConvertTo-Json -Depth 12)

if ($OutFile) {
    $outFull = [System.IO.Path]::GetFullPath($OutFile)
    $outDir = Split-Path -Parent $outFull
    if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
    $lfText = ($jsonText -replace "`r`n", "`n") + "`n"
    [System.IO.File]::WriteAllText($outFull, $lfText, (New-Object System.Text.UTF8Encoding($false)))
}

if ($Json) {
    [Console]::Out.WriteLine($jsonText)
    exit 0
}

$reg = $result.registry
$fac = $result.factory
Write-Output ("pdg-backfill-audit: probeTime={0} base={1}" -f $result.probeTime, $result.baseRevision)
Write-Output ("registry: entries={0} exists={1} missing={2} withHarness={3} withoutHarness={4} withPdgArtefacts={5}" -f $reg.entries, $reg.existsOnDisk, $reg.missingOnDisk, $reg.withHarness, $reg.withoutHarness, $reg.withPdgArtefacts)
if (-not $reg.probeSkipped) {
    $zero = 0
    foreach ($row in @($reg.projects)) {
        if ($row.exists -and $row.probe -and $row.probe.ok -and $row.probe.packages -eq 0 -and $row.probe.edges -eq 0 -and $row.probe.violations -eq 0 -and $row.probe.cycles -eq 0) { $zero++ }
    }
    Write-Output ("registry probes: emptyGraphs={0} of {1} existing" -f $zero, $reg.existsOnDisk)
}
Write-Output ("factory: moduleManifests={0} verify={1} ({2})" -f $fac.moduleManifestCount, $fac.modulesVerify.ok, $fac.modulesVerify.summary)
if ($fac.shippedBaseline) {
    $sb = $fac.shippedBaseline
    Write-Output ("shippedBaseline: packages={0} edges={1} violations={2} cycles={3} bodySha256={4}" -f $sb.packages, $sb.edges, $sb.violations, $sb.cycles, $sb.bodySha256)
}
if ($fac.configRebuild -and $fac.configRebuild.ok) {
    $cr = $fac.configRebuild
    Write-Output ("configRebuild: packages={0} edges={1} violations={2} cycles={3} bodySha256={4}" -f $cr.packages, $cr.edges, $cr.violations, $cr.cycles, $cr.bodySha256)
}
if ($fac.structureOnly -and $fac.structureOnly.ok) {
    $so = $fac.structureOnly
    Write-Output ("structureOnly: packages={0} edges={1} violations={2} cycles={3} bodySha256={4} pinnedId={5}" -f $so.packages, $so.edges, $so.violations, $so.cycles, $so.bodySha256, $so.pinnedId)
}
exit 0
