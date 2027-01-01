<#
.SYNOPSIS
    Hermetic tests for tools/pdg-build.ps1 (T445 / #537).
.DESCRIPTION
    Covers canonicalization determinism, hash lock, immutability refusal on
    existing graph, edge-class exemption, and manifest-driven discovery.
    Runs on Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = $null
$cur = $PSScriptRoot
while ($cur -and $cur -ne (Split-Path -Parent $cur)) {
    if (Test-Path -LiteralPath (Join-Path $cur 'modules\factory-tools\manifest.json')) { $repoRoot = $cur; break }
    if (Test-Path -LiteralPath (Join-Path $cur '.git')) { $repoRoot = $cur; break }
    $cur = Split-Path -Parent $cur
}
if (-not $repoRoot) { $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path }
$tool = Join-Path $repoRoot 'modules\factory-tools\tools\pdg-build.ps1'
if (-not (Test-Path -LiteralPath $tool)) { throw "tool not found: $tool" }

$script:pass = 0
$script:fail = 0
function Assert-True {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Assert-Eq {
    param([string]$Name, $Actual, $Expected)
    $ok = [string]$Actual -eq [string]$Expected
    Assert-True -Name $Name -Condition $ok -Detail ("expected='$Expected' actual='$Actual'")
}

function New-TempDir {
    $d = Join-Path ([System.IO.Path]::GetTempPath()) ("pdg-test-" + [System.Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    return $d
}
function Write-JsonFile {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $enc = New-Object System.Text.UTF8Encoding($false)
    $t = $Content -replace "`r`n", "`n"
    [System.IO.File]::WriteAllText($Path, $t, $enc)
}

function New-MiniRepo {
    param([string]$Root)
    Write-JsonFile -Path (Join-Path $Root 'modules\alpha\manifest.json') -Content '{"name":"alpha","version":"1.0.0","schema":1,"kind":"core","requires":[],"files":[]}'
    Write-JsonFile -Path (Join-Path $Root 'modules\beta\manifest.json') -Content '{"name":"beta","version":"1.0.0","schema":1,"kind":"tools","requires":["alpha@>=1.0"],"files":[]}'
}

# Preserve the repo root across dot-sourcing: pdg-build.ps1 declares a
# $RepoRoot parameter, which would otherwise clobber $repoRoot in this scope.
$driftGuardRepoRoot = $repoRoot
. $tool

Write-Host "== pdg-build tests =="

# 1) manifest-driven discovery
$tmp = New-TempDir
try {
    New-MiniRepo -Root $tmp
    $config = [pscustomobject]@{
        schema = 1
        id = 'test-repo'
        layers = @(
            [pscustomobject]@{ id = 0; label = 'Foundations'; rationale = 'base' },
            [pscustomobject]@{ id = 1; label = 'Top'; rationale = 'top' }
        )
        packages = @()
        edges = @()
    }
    $built = Build-PdgGraph -RepoRoot $tmp -Config $config -Now '2026-01-01T00:00:00Z'
    $names = @($built.Graph.packages | ForEach-Object { [string]$_.name })
    Assert-True -Name 'manifest discovery finds alpha' -Condition ($names -contains 'alpha')
    Assert-True -Name 'manifest discovery finds beta' -Condition ($names -contains 'beta')
    Assert-Eq -Name 'manifest discovery package count' -Actual $names.Count -Expected 2
    $edge = @($built.Graph.edges | Where-Object { $_.from -eq 'beta' -and $_.to -eq 'alpha' -and $_.type -eq 'runtime' })
    Assert-Eq -Name 'manifest requires becomes runtime edge' -Actual $edge.Count -Expected 1
    Assert-True -Name 'declared edge is marked declared' -Condition ([bool]$edge[0].declared)
    Assert-Eq -Name 'edge evidence points to manifest requires' -Actual $edge[0].evidence[0] -Expected 'modules/beta/manifest.json#requires'
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

# 2) canonicalization determinism
$tmp = New-TempDir
try {
    New-MiniRepo -Root $tmp
    $config = [pscustomobject]@{ schema = 1; id = 'test-repo'; layers = @(); packages = @(); edges = @() }
    $a = Build-PdgGraph -RepoRoot $tmp -Config $config -Now '2026-01-01T00:00:00Z'
    $b = Build-PdgGraph -RepoRoot $tmp -Config $config -Now '2026-01-01T00:00:00Z'
    $jsonA = ConvertTo-PdgCanonicalJson -Object $a.Graph -Depth 10
    $jsonB = ConvertTo-PdgCanonicalJson -Object $b.Graph -Depth 10
    Assert-Eq -Name 'canonical json is deterministic' -Actual $jsonA -Expected $jsonB
    Assert-Eq -Name 'body hash is deterministic' -Actual $a.BodySha256 -Expected $b.BodySha256
    Assert-True -Name 'body hash is sha256 hex' -Condition ([bool]($a.BodySha256 -match '^[A-F0-9]{64}$'))
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

# 3) hash lock
$tmp = New-TempDir
try {
    New-MiniRepo -Root $tmp
    $config = [pscustomobject]@{ schema = 1; id = 'test-repo'; layers = @(); packages = @(); edges = @() }
    $built = Build-PdgGraph -RepoRoot $tmp -Config $config -Now '2026-01-01T00:00:00Z'
    $lock = New-PdgLock -BodySha256 $built.BodySha256 -BaselineSha256 '' -LockedAt $built.Timestamp
    Assert-Eq -Name 'lock bodySha256 matches graph metadata' -Actual $lock.bodySha256 -Expected $built.Graph.metadata.bodySha256
    Assert-Eq -Name 'lock schema is 1' -Actual $lock.schema -Expected 1
    Assert-Eq -Name 'lock baselineSha256 empty when none' -Actual $lock.baselineSha256 -Expected ''
    $recomputed = Get-PdgStringSha256 -Text $built.BodyJson
    Assert-Eq -Name 'recomputed body hash matches' -Actual $recomputed -Expected $built.BodySha256
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

# 4) immutability refusal on existing graph
$tmp = New-TempDir
try {
    New-MiniRepo -Root $tmp
    $outDir = Join-Path $tmp '.harness'
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $rc1 = Invoke-PdgBuildCli -Command 'build' -RepoRoot $tmp -OutDir $outDir -Now '2026-01-01T00:00:00Z'
    Assert-Eq -Name 'first build exits 0' -Actual $rc1 -Expected 0
    Assert-True -Name 'graph written' -Condition (Test-Path -LiteralPath (Join-Path $outDir 'pdg.json'))
    Assert-True -Name 'lock written' -Condition (Test-Path -LiteralPath (Join-Path $outDir 'pdg.lock.json'))
    Assert-True -Name 'journal written' -Condition (Test-Path -LiteralPath (Join-Path $outDir 'pdg-journal.jsonl'))
    $graphBefore = Get-Content -LiteralPath (Join-Path $outDir 'pdg.json') -Raw
    $rc2 = Invoke-PdgBuildCli -Command 'build' -RepoRoot $tmp -OutDir $outDir -Now '2026-01-02T00:00:00Z'
    Assert-Eq -Name 'second build refuses with exit 1' -Actual $rc2 -Expected 1
    $graphAfter = Get-Content -LiteralPath (Join-Path $outDir 'pdg.json') -Raw
    Assert-Eq -Name 'existing graph not rewritten' -Actual $graphAfter -Expected $graphBefore
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

# 5) edge-class exemption
$tmp = New-TempDir
try {
    New-MiniRepo -Root $tmp
    $config = [pscustomobject]@{
        schema = 1
        id = 'test-repo'
        layers = @(
            [pscustomobject]@{ id = 0; label = 'L0'; rationale = '' },
            [pscustomobject]@{ id = 1; label = 'L1'; rationale = '' }
        )
        packages = @(
            [pscustomobject]@{ name = 'alpha'; kind='module'; layer = 1; path='modules/alpha'; manifest='modules/alpha/manifest.json'; version='1.0.0'; layerOverride = $true },
            [pscustomobject]@{ name = 'beta';  kind='module'; layer = 0; path='modules/beta';  manifest='modules/beta/manifest.json';  version='1.0.0'; layerOverride = $true }
        )
        edges = @(
            [pscustomobject]@{ from='beta'; to='alpha'; type='control'; declared=$false; evidence=@('test'); layerExempt=$true; exemptReason='control-plane exemption'; uncertain=$false },
            [pscustomobject]@{ from='beta'; to='alpha'; type='runtime'; declared=$false; evidence=@('test-rt'); layerExempt=$false; exemptReason=$null; uncertain=$false }
        )
    }
    $built = Build-PdgGraph -RepoRoot $tmp -Config $config -Now '2026-01-01T00:00:00Z'
    $control = @($built.Graph.edges | Where-Object { $_.from -eq 'beta' -and $_.to -eq 'alpha' -and $_.type -eq 'control' })[0]
    $runtime = @($built.Graph.edges | Where-Object { $_.from -eq 'beta' -and $_.to -eq 'alpha' -and $_.type -eq 'runtime' })[0]
    Assert-True -Name 'exempt control edge is layerExempt' -Condition ([bool]$control.layerExempt)
    Assert-True -Name 'exempt control edge is layerLegal (exempt)' -Condition ([bool]$control.layerLegal)
    Assert-True -Name 'runtime upward edge is not exempt' -Condition (-not [bool]$runtime.layerExempt)
    Assert-True -Name 'runtime upward edge is not layerLegal' -Condition (-not [bool]$runtime.layerLegal)
    $violations = @($built.Graph.metrics.violations | Where-Object { $_.kind -eq 'layer-inversion' -and $_.edge -eq 'beta->alpha' })
    Assert-Eq -Name 'runtime inversion reported as violation' -Actual $violations.Count -Expected 1
    $controlViolations = @($built.Graph.metrics.violations | Where-Object { $_.edge -eq 'beta->alpha' -and $_.detail -like '*control*' })
    Assert-Eq -Name 'exempt control edge does not create violation' -Actual $controlViolations.Count -Expected 0
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

# 6) baseline command writes file and refuses overwrite without force
$tmp = New-TempDir
try {
    New-MiniRepo -Root $tmp
    $out = Join-Path $tmp 'baseline.json'
    $lockOut = Join-Path $tmp 'baseline.lock.json'
    $rc = Invoke-PdgBuildCli -Command 'baseline' -RepoRoot $tmp -BaselineOut $out -LockOut $lockOut -Now '2026-01-01T00:00:00Z'
    Assert-Eq -Name 'baseline command exits 0' -Actual $rc -Expected 0
    Assert-True -Name 'baseline file written' -Condition (Test-Path -LiteralPath $out)
    Assert-True -Name 'baseline lock written' -Condition (Test-Path -LiteralPath $lockOut)
    $rc2 = Invoke-PdgBuildCli -Command 'baseline' -RepoRoot $tmp -BaselineOut $out -LockOut $lockOut -Now '2026-01-01T00:00:00Z'
    Assert-Eq -Name 'baseline refuses overwrite without force' -Actual $rc2 -Expected 1
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

# 7) baseline command resolves <OutDir>/pdg.config.json (config-only package)
$tmp = New-TempDir
try {
    $outDir = Join-Path $tmp '.harness'
    $cfg = [ordered]@{
        schema = 1
        id = 'config-only'
        layers = @([ordered]@{ id = 0; label = 'L0'; rationale = '' })
        packages = @([ordered]@{ name = 'solo'; kind = 'package'; layer = 0; path = 'solo'; manifest = ''; version = '1.0.0' })
        edges = @()
    }
    Write-JsonFile -Path (Join-Path $outDir 'pdg.config.json') -Content ($cfg | ConvertTo-Json -Depth 8)
    $out = Join-Path $tmp 'baseline.json'
    $rc = Invoke-PdgBuildCli -Command 'baseline' -RepoRoot $tmp -BaselineOut $out -Now '2026-01-01T00:00:00Z'
    Assert-Eq -Name 'config-only baseline exits 0' -Actual $rc -Expected 0
    $graph = (Get-Content -LiteralPath $out -Raw) | ConvertFrom-Json
    $names = @($graph.packages | ForEach-Object { [string]$_.name })
    Assert-Eq -Name 'config-only baseline package count' -Actual $names.Count -Expected 1
    Assert-True -Name 'config-only package present' -Condition ($names -contains 'solo')
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

# 8) factory baseline drift guard (T1077 / #1053): the checked-in 9-module
#    baseline + lock must match a rebuild from the factory config with zero
#    layer-inversion violations.
$factoryConfigPath = Join-Path $driftGuardRepoRoot 'orchestration\harness\pdg.factory.config.json'
$factoryBaselinePath = Join-Path $driftGuardRepoRoot 'orchestration\harness\pdg.baseline.json'
$factoryLockPath = Join-Path $driftGuardRepoRoot 'orchestration\harness\pdg.baseline.lock.json'
Assert-True -Name 'factory config exists' -Condition (Test-Path -LiteralPath $factoryConfigPath)
Assert-True -Name 'factory baseline exists' -Condition (Test-Path -LiteralPath $factoryBaselinePath)
Assert-True -Name 'factory baseline lock exists' -Condition (Test-Path -LiteralPath $factoryLockPath)
if ((Test-Path -LiteralPath $factoryConfigPath) -and (Test-Path -LiteralPath $factoryBaselinePath) -and (Test-Path -LiteralPath $factoryLockPath)) {
    $factoryConfig = Read-PdgJsonFile $factoryConfigPath
    $factoryBaseline = Read-PdgJsonFile $factoryBaselinePath
    $factoryLock = Read-PdgJsonFile $factoryLockPath
    $genRaw = $factoryBaseline.metadata.generatedAt
    if ($genRaw -is [datetime]) { $baselineStamp = $genRaw.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) }
    else { $baselineStamp = [string]$genRaw }
    $lockRaw = $factoryLock.lockedAt
    if ($lockRaw -is [datetime]) { $lockStamp = $lockRaw.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture) }
    else { $lockStamp = [string]$lockRaw }
    $rebuilt = Build-PdgGraph -RepoRoot $driftGuardRepoRoot -Config $factoryConfig -Now $baselineStamp
    Assert-Eq -Name 'baseline bodySha256 matches factory rebuild' -Actual $factoryBaseline.metadata.bodySha256 -Expected $rebuilt.BodySha256
    Assert-Eq -Name 'lock bodySha256 matches baseline bodySha256' -Actual $factoryLock.bodySha256 -Expected $factoryBaseline.metadata.bodySha256
    Assert-Eq -Name 'lock baselineSha256 matches baseline bodySha256' -Actual $factoryLock.baselineSha256 -Expected $factoryBaseline.metadata.bodySha256
    Assert-Eq -Name 'lock lockedAt matches baseline generatedAt' -Actual $lockStamp -Expected $baselineStamp
    Assert-Eq -Name 'baseline has 14 packages' -Actual @($factoryBaseline.packages).Count -Expected 14
    Assert-Eq -Name 'baseline has 21 edges' -Actual @($factoryBaseline.edges).Count -Expected 21
    Assert-Eq -Name 'baseline has 9 module packages' -Actual @($factoryBaseline.packages | Where-Object { $_.kind -eq 'module' }).Count -Expected 9
    Assert-Eq -Name 'baseline has zero violations' -Actual @($factoryBaseline.metrics.violations).Count -Expected 0
    Assert-Eq -Name 'baseline keeps one platform cycle' -Actual @($factoryBaseline.metrics.cycles).Count -Expected 1
    Assert-Eq -Name 'baseline cycle severity is platform' -Actual @($factoryBaseline.metrics.cycles)[0].severity -Expected 'platform'

    $monitorPkg = @($factoryBaseline.packages | Where-Object { $_.name -eq 'factory-monitor' })
    Assert-Eq -Name 'factory-monitor package present' -Actual $monitorPkg.Count -Expected 1
    if ($monitorPkg.Count -eq 1) {
        Assert-Eq -Name 'factory-monitor layer is 4' -Actual $monitorPkg[0].layer -Expected 4
        Assert-True -Name 'factory-monitor layer is overridden' -Condition ([bool]$monitorPkg[0].layerOverride)
    }
    $monitorEdges = @($factoryBaseline.edges | Where-Object { $_.from -eq 'factory-monitor' -and $_.to -eq 'factory-tools' -and $_.type -eq 'runtime' })
    Assert-Eq -Name 'factory-monitor -> factory-tools runtime edge present' -Actual $monitorEdges.Count -Expected 1
    if ($monitorEdges.Count -eq 1) {
        Assert-True -Name 'factory-monitor -> factory-tools edge is layer legal' -Condition ([bool]$monitorEdges[0].layerLegal)
    }

    # Every module manifest must be represented with its current version (no stale config overrides).
    $manifestDirs = @(Get-ChildItem -LiteralPath (Join-Path $driftGuardRepoRoot 'modules') -Directory | Sort-Object Name)
    foreach ($dir in $manifestDirs) {
        $manifestPath = Join-Path $dir.FullName 'manifest.json'
        if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { continue }
        $manifest = Read-PdgJsonFile $manifestPath
        $pkg = @($factoryBaseline.packages | Where-Object { $_.name -eq [string]$manifest.name })
        Assert-Eq -Name ("baseline includes module {0}" -f $manifest.name) -Actual $pkg.Count -Expected 1
        if ($pkg.Count -eq 1) {
            Assert-Eq -Name ("baseline version matches manifest for {0}" -f $manifest.name) -Actual $pkg[0].version -Expected ([string]$manifest.version)
        }
    }
}

Write-Host ""
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
