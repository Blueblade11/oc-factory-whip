#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic regression tests for tools/pdg-backfill-audit.ps1 (T1091 / #1067).

.DESCRIPTION
    Covers:
      A. registry inventory semantics on a temp fixture registry
         (exists / missing / .harness / pdg artefacts / per-project probe)
      B. factory tree figures computed live from this repo and asserted against
         the figures cited in docs/reports/2026-12-30-pdg-backfill-audit.md
         (fails whenever the report drifts from reproducible state)
      C. recorded T1091 evidence snapshot consistency with the report

    Read-only: temp fixture registry/dirs only; probes write temp baseline files.
    Exit codes: 0 = all pass, 1 = failure.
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
if (-not $repoRoot) { $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path }
$auditTool = Join-Path $repoRoot 'tools\pdg-backfill-audit.ps1'
if (-not (Test-Path -LiteralPath $auditTool -PathType Leaf)) { throw "tool not found: $auditTool" }
$reportPath = Join-Path $repoRoot 'docs\reports\2026-12-30-pdg-backfill-audit.md'
$evidencePath = Join-Path $repoRoot '.harness\evidence\T1091\audit.json'
$snapshotPath = Join-Path $repoRoot '.harness\evidence\T1091\projects.snapshot.json'
$hostExe = (Get-Process -Id $PID).Path

$script:pass = 0
$script:fail = 0
function Assert-True {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Assert-Eq {
    param([string]$Name, $Actual, $Expected)
    $ok = ([string]$Actual -eq [string]$Expected)
    Assert-True -Name $Name -Condition $ok -Detail ("expected='$Expected' actual='$Actual'")
}

function Write-TextFile {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, ($Text -replace "`r`n", "`n"), $enc)
}

function Invoke-AuditJson {
    param([string[]]$AuditArgs)
    $out = & $hostExe -NoProfile -File $auditTool @AuditArgs 2>$null
    $code = $LASTEXITCODE
    if ($code -ne 0) { throw ("pdg-backfill-audit exited " + $code) }
    $text = ($out | Out-String)
    return ($text | ConvertFrom-Json)
}

Write-Host "== pdg-backfill-audit tests (T1091) =="

# ---------------------------------------------------------------------------
Write-Host "A. registry inventory on fixture registry"
# ---------------------------------------------------------------------------
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pdg-audit-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmp | Out-Null
try {
    $projA = Join-Path $tmp 'proj-a'
    New-Item -ItemType Directory -Force -Path (Join-Path $projA '.harness') | Out-Null
    Write-TextFile -Path (Join-Path $projA '.harness\pdg.config.json') -Text '{"schema":1}'
    Write-TextFile -Path (Join-Path $projA 'modules\alpha\manifest.json') -Text '{"name":"alpha","version":"1.0.0","schema":1,"kind":"core","requires":[],"files":[]}'

    $projB = Join-Path $tmp 'proj-b'
    New-Item -ItemType Directory -Force -Path (Join-Path $projB '.harness') | Out-Null

    $projC = Join-Path $tmp 'proj-c'
    New-Item -ItemType Directory -Force -Path $projC | Out-Null

    $projMissing = Join-Path $tmp 'proj-missing'

    $registryObj = [ordered]@{
        version = 1
        projects = @(
            [ordered]@{ path = $projA },
            [ordered]@{ path = $projB },
            [ordered]@{ path = $projC },
            [ordered]@{ path = $projMissing }
        )
    }
    $fixtureRegistry = Join-Path $tmp 'registry.json'
    Write-TextFile -Path $fixtureRegistry -Text ($registryObj | ConvertTo-Json -Depth 6)

    $aj = Invoke-AuditJson @('-RepoRoot', $repoRoot, '-RegistryPath', $fixtureRegistry, '-Now', '2026-01-01T00:00:00Z', '-Json')
    $reg = $aj.registry
    Assert-Eq -Name 'A1 registry entries' -Actual $reg.entries -Expected 4
    Assert-Eq -Name 'A2 exists on disk' -Actual $reg.existsOnDisk -Expected 3
    Assert-Eq -Name 'A3 missing on disk' -Actual $reg.missingOnDisk -Expected 1
    Assert-Eq -Name 'A4 with .harness' -Actual $reg.withHarness -Expected 2
    Assert-Eq -Name 'A5 existing without .harness' -Actual $reg.withoutHarness -Expected 1
    Assert-Eq -Name 'A6 with PDG artefacts' -Actual $reg.withPdgArtefacts -Expected 1
    $rows = @($reg.projects)
    Assert-Eq -Name 'A7 project row count' -Actual $rows.Count -Expected 4
    Assert-True -Name 'A8 proj-a harness+config detected' -Condition ($rows[0].exists -and $rows[0].harness -and $rows[0].pdgConfig -and (-not $rows[0].pdgJson) -and (-not $rows[0].pdgLock))
    Assert-True -Name 'A9 proj-a probe sees 1 package 0 edges' -Condition ($rows[0].probe.ok -and $rows[0].probe.packages -eq 1 -and $rows[0].probe.edges -eq 0)
    Assert-True -Name 'A10 proj-b probe empty' -Condition ($rows[1].probe.ok -and $rows[1].probe.packages -eq 0 -and $rows[1].probe.edges -eq 0)
    Assert-True -Name 'A11 proj-c no harness, probe empty' -Condition ($rows[2].exists -and (-not $rows[2].harness) -and $rows[2].probe.ok -and $rows[2].probe.packages -eq 0)
    Assert-True -Name 'A12 missing project has null probe' -Condition ((-not $rows[3].exists) -and ($null -eq $rows[3].probe))
}
finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------
Write-Host "B. repo figures match report (regression)"
# ---------------------------------------------------------------------------
$tmp2 = Join-Path ([System.IO.Path]::GetTempPath()) ('pdg-audit-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmp2 | Out-Null
try {
    $emptyRegistry = Join-Path $tmp2 'empty-registry.json'
    Write-TextFile -Path $emptyRegistry -Text '{"version":1,"projects":[]}'
    $rj = Invoke-AuditJson @('-RepoRoot', $repoRoot, '-RegistryPath', $emptyRegistry, '-Now', '2026-01-01T00:00:00Z', '-SkipProjectProbe', '-Json')
    $fac = $rj.factory
    Assert-Eq -Name 'B1 module manifest count' -Actual $fac.moduleManifestCount -Expected 9
    Assert-True -Name 'B2 factory-modules verify PASS 9 modules' -Condition ($fac.modulesVerify.ok -and ($fac.modulesVerify.summary -match 'PASS: 9 module\(s\) verified'))

    $sb = $fac.shippedBaseline
    Assert-Eq -Name 'B3 shipped baseline packages' -Actual $sb.packages -Expected 13
    Assert-Eq -Name 'B4 shipped baseline edges' -Actual $sb.edges -Expected 19
    Assert-Eq -Name 'B5 shipped baseline violations' -Actual $sb.violations -Expected 0
    Assert-Eq -Name 'B6 shipped baseline cycles' -Actual $sb.cycles -Expected 1
    Assert-Eq -Name 'B7 shipped baseline bodySha256' -Actual $sb.bodySha256 -Expected 'AC0D0A682AF012C224DAFCDDDFC8CBCA3B0E58AD5C5FEE0E6E7A6A5285182574'

    $cr = $fac.configRebuild
    Assert-Eq -Name 'B8 config rebuild packages' -Actual $cr.packages -Expected 14
    Assert-Eq -Name 'B9 config rebuild edges' -Actual $cr.edges -Expected 21
    Assert-Eq -Name 'B10 config rebuild violations' -Actual $cr.violations -Expected 1
    Assert-Eq -Name 'B11 config rebuild cycles' -Actual $cr.cycles -Expected 1
    Assert-Eq -Name 'B12 config rebuild bodySha256' -Actual $cr.bodySha256 -Expected '25D3DF99DCC613241159BF1CE9910CEFD338390B2D5E41E940785D3582025D4D'
    $v = @($cr.violationDetails)[0]
    Assert-True -Name 'B13 config rebuild violation is factory-monitor layer inversion' -Condition ($v.kind -eq 'layer-inversion' -and $v.edge -eq 'factory-monitor->factory-tools' -and $v.detail -match 'factory-monitor\(3\) -> factory-tools\(3\)')

    $so = $fac.structureOnly
    Assert-Eq -Name 'B14 structure-only packages' -Actual $so.packages -Expected 9
    Assert-Eq -Name 'B15 structure-only edges' -Actual $so.edges -Expected 7
    Assert-Eq -Name 'B16 structure-only violations' -Actual $so.violations -Expected 0
    Assert-Eq -Name 'B17 structure-only cycles' -Actual $so.cycles -Expected 0
    Assert-Eq -Name 'B18 structure-only bodySha256' -Actual $so.bodySha256 -Expected 'D519CE6CF18047C16EEE65DF59D42E23C52363C49C061521D7F7A4BCDB297CB3'
    Assert-Eq -Name 'B19 structure-only pinned id' -Actual $so.pinnedId -Expected 'oc-factory-whip'

    Assert-True -Name 'B20 report exists' -Condition (Test-Path -LiteralPath $reportPath -PathType Leaf) -Detail $reportPath
    $report = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8
    Assert-True -Name 'B21 report cites shipped baseline hash' -Condition $report.Contains($sb.bodySha256)
    Assert-True -Name 'B22 report cites config rebuild hash' -Condition $report.Contains($cr.bodySha256)
    Assert-True -Name 'B23 report cites structure-only hash' -Condition $report.Contains($so.bodySha256)
    Assert-True -Name 'B24 report cites baseline counts' -Condition $report.Contains('13 packages / 19 edges')
    Assert-True -Name 'B25 report cites config rebuild counts' -Condition $report.Contains('14 packages / 21 edges')
    Assert-True -Name 'B26 report cites structure-only counts' -Condition $report.Contains('9 packages / 7 edges')
    Assert-True -Name 'B27 report cites violation detail' -Condition $report.Contains('factory-monitor(3) -> factory-tools(3)')
    Assert-True -Name 'B28 report cites verify summary' -Condition $report.Contains('PASS: 9 module(s) verified')
    Assert-True -Name 'B29 report cites module manifest count' -Condition $report.Contains('9 `modules/*/manifest.json`')
}
finally {
    Remove-Item -LiteralPath $tmp2 -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------
Write-Host "C. evidence snapshot consistency"
# ---------------------------------------------------------------------------
Assert-True -Name 'C1 evidence audit.json exists' -Condition (Test-Path -LiteralPath $evidencePath -PathType Leaf) -Detail $evidencePath
Assert-True -Name 'C2 registry snapshot exists' -Condition (Test-Path -LiteralPath $snapshotPath -PathType Leaf) -Detail $snapshotPath
if ((Test-Path -LiteralPath $evidencePath -PathType Leaf) -and (Test-Path -LiteralPath $reportPath -PathType Leaf)) {
    $evText = Get-Content -LiteralPath $evidencePath -Raw -Encoding UTF8
    $ev = $evText | ConvertFrom-Json
    $report = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8
    $probeTimeStr = ''
    $ptMatch = [regex]::Match($evText, '"probeTime"\s*:\s*"([^"]+)"')
    if ($ptMatch.Success) { $probeTimeStr = $ptMatch.Groups[1].Value }
    Assert-Eq -Name 'C3 evidence probe time' -Actual $probeTimeStr -Expected '2026-12-31T15:35:24Z'
    Assert-Eq -Name 'C4 evidence base revision' -Actual $ev.baseRevision -Expected 'd046c73b'
    Assert-True -Name 'C5 report cites probe time' -Condition $report.Contains($probeTimeStr)
    Assert-True -Name 'C6 report cites base revision' -Condition $report.Contains([string]$ev.baseRevision)
    $registryLine = ("**Registry: {0} registered projects, {1} exist on disk, {2} missing on disk**" -f $ev.registry.entries, $ev.registry.existsOnDisk, $ev.registry.missingOnDisk)
    Assert-True -Name 'C7 report cites registry summary' -Condition $report.Contains($registryLine) -Detail $registryLine
    $harnessLine = ("{0} have ``.harness/``, {1} without ``.harness/``" -f $ev.registry.withHarness, $ev.registry.withoutHarness)
    Assert-True -Name 'C8 report cites harness summary' -Condition $report.Contains($harnessLine) -Detail $harnessLine
    $artefactLine = ("**{0} of {1} registered projects** have PDG artefacts" -f $ev.registry.withPdgArtefacts, $ev.registry.entries)
    Assert-True -Name 'C9 report cites PDG artefact summary' -Condition $report.Contains($artefactLine) -Detail $artefactLine
    Assert-True -Name 'C10 report cites 12-project probe result' -Condition ($report.Contains('0 packages / 0 edges / 0 violations /') -and $report.Contains('0 cycles for all 12 registered projects'))
    if (Test-Path -LiteralPath $snapshotPath -PathType Leaf) {
        $snap = Get-Content -LiteralPath $snapshotPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Assert-Eq -Name 'C11 snapshot entry count matches evidence' -Actual @($snap.projects).Count -Expected $ev.registry.entries
    }
    Assert-Eq -Name 'C12 evidence baseline hash matches report' -Actual $report.Contains([string]$ev.factory.shippedBaseline.bodySha256) -Expected $true
    Assert-Eq -Name 'C13 evidence config hash matches report' -Actual $report.Contains([string]$ev.factory.configRebuild.bodySha256) -Expected $true
    Assert-Eq -Name 'C14 evidence structure hash matches report' -Actual $report.Contains([string]$ev.factory.structureOnly.bodySha256) -Expected $true
}

Write-Host ""
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
