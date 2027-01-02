#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic regression tests for tools/pdg-backfill-audit.ps1 (T1091 / #1067).

.DESCRIPTION
    Covers:
      A. registry inventory semantics on a temp fixture registry
         (exists / missing / .harness / pdg artefacts / per-project probe)
      B. factory tree figures computed live from this repo, asserted against the
         current sanctioned state (post-T1077 baseline refresh, #1053: shipped
         baseline == config rebuild, 14/21/0 violations) and against the
         historical record in docs/reports/2026-12-30-pdg-backfill-audit.md
         (the dated report cites its audit-time figures; those literals are
         pinned here so the record cannot be silently rewritten)
      C. recorded T1091 evidence snapshot consistency with the report
      D. structure-hash derivation pin on a content-controlled fixture tree
         (T1230/#1358: the live structure-only hash depends on manifest
         content, so derivation is pinned with a fixture instead of a literal
         that breaks on every manifest edit)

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

# Direct pdg-build probe for the section-D fixture (same CLI shape as the
# audit tool's internal probe: baseline + pinned-id config + fixed stamp).
function Invoke-PdgBuildJson {
    param([string]$Root, [string]$ConfigPath, [string]$Stamp)
    $pdgBuildPath = ''
    $p1 = Join-Path $repoRoot 'tools\pdg-build.ps1'
    if (Test-Path -LiteralPath $p1 -PathType Leaf) { $pdgBuildPath = $p1 }
    else {
        $p2 = Join-Path $repoRoot 'modules\factory-tools\tools\pdg-build.ps1'
        if (Test-Path -LiteralPath $p2 -PathType Leaf) { $pdgBuildPath = $p2 }
    }
    if (-not $pdgBuildPath) { throw 'pdg-build.ps1 not found' }
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('pdg-fx-' + [guid]::NewGuid().ToString('N') + '.json')
    $cliArgs = @('-NoProfile', '-File', $pdgBuildPath, 'baseline', '-RepoRoot', $Root, '-BaselineOut', $tmp, '-Now', $Stamp, '-Json')
    if ($ConfigPath) { $cliArgs += @('-ConfigPath', $ConfigPath) }
    $null = & $hostExe @cliArgs 2>$null
    $code = $LASTEXITCODE
    $graph = $null
    if (Test-Path -LiteralPath $tmp -PathType Leaf) {
        $graph = (Get-Content -LiteralPath $tmp -Raw -Encoding UTF8) | ConvertFrom-Json
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }
    return [pscustomobject]@{ ok = ($code -eq 0); exitCode = $code; graph = $graph }
}

function Get-PdgGraphSha {
    param($Graph)
    if ($null -ne $Graph -and $Graph.metadata -and $Graph.metadata.PSObject.Properties['bodySha256']) {
        return [string]$Graph.metadata.bodySha256
    }
    return ''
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
Write-Host "B. repo figures match sanctioned state + dated report record"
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

    # T1077 (#1053) refreshed the shipped baseline to match the 9-module tree
    # rebuild (14 packages / 21 edges, 0 violations): the pre-refresh figures
    # (13/19, AC0D0A68...) are historical and live only in the dated report.
    # T1232 (#1361) rebaselined factory-core to 2.3.0 after PR #1355 bumped the
    # manifest without refreshing the pinned artefacts; the pre-refresh hash
    # 818D0733... is historical and lives only in the dated report.
    $sb = $fac.shippedBaseline
    Assert-Eq -Name 'B3 shipped baseline packages' -Actual $sb.packages -Expected 14
    Assert-Eq -Name 'B4 shipped baseline edges' -Actual $sb.edges -Expected 21
    Assert-Eq -Name 'B5 shipped baseline violations' -Actual $sb.violations -Expected 0
    Assert-Eq -Name 'B6 shipped baseline cycles' -Actual $sb.cycles -Expected 1
    Assert-Eq -Name 'B7 shipped baseline bodySha256' -Actual $sb.bodySha256 -Expected 'A2E70C7AB4CE2381E99E12E2901914E209C7B5D0558095D5923EE315D464F2DD'

    $cr = $fac.configRebuild
    Assert-Eq -Name 'B8 config rebuild packages' -Actual $cr.packages -Expected 14
    Assert-Eq -Name 'B9 config rebuild edges' -Actual $cr.edges -Expected 21
    Assert-Eq -Name 'B10 config rebuild violations' -Actual $cr.violations -Expected 0
    Assert-Eq -Name 'B11 config rebuild cycles' -Actual $cr.cycles -Expected 1
    Assert-Eq -Name 'B12 config rebuild bodySha256' -Actual $cr.bodySha256 -Expected 'A2E70C7AB4CE2381E99E12E2901914E209C7B5D0558095D5923EE315D464F2DD'
    # T1077 resolved the factory-monitor->factory-tools layer inversion by
    # pinning factory-monitor to layer 4; the rebuild must now be clean.
    $inv = @($cr.violationDetails | Where-Object { $_.kind -eq 'layer-inversion' -and $_.edge -eq 'factory-monitor->factory-tools' })
    Assert-True -Name 'B13 T1077 layer-4 config clears factory-monitor inversion' -Condition ($inv.Count -eq 0)

    $so = $fac.structureOnly
    Assert-Eq -Name 'B14 structure-only packages' -Actual $so.packages -Expected 9
    Assert-Eq -Name 'B15 structure-only edges' -Actual $so.edges -Expected 7
    Assert-Eq -Name 'B16 structure-only violations' -Actual $so.violations -Expected 0
    Assert-Eq -Name 'B17 structure-only cycles' -Actual $so.cycles -Expected 0
    # T1230 (#1358): the structure-only body hash is derived from live manifest
    # content (versions, requires), so pinning it as a literal broke this suite on
    # every manifest edit (T1193/#1355 was the second such red). Structure shape
    # is pinned by the counts above (B14-B17); the hash itself is asserted for
    # well-formed shape here, determinism across two independent audit runs at
    # B18b/B18c, and end-to-end derivation against a content-controlled fixture
    # in section D. Audit-time literals live in the dated report (B23) and the
    # T1091 evidence snapshot (C12-C14).
    Assert-True -Name 'B18 structure-only bodySha256 well-formed sha256' -Condition ($so.bodySha256 -match '^[A-F0-9]{64}$') -Detail ("actual='$($so.bodySha256)'")
    $rj2 = Invoke-AuditJson @('-RepoRoot', $repoRoot, '-RegistryPath', $emptyRegistry, '-Now', '2026-01-01T00:00:00Z', '-SkipProjectProbe', '-Json')
    Assert-Eq -Name 'B18b structure-only hash deterministic across audit runs' -Actual $rj2.factory.structureOnly.bodySha256 -Expected $so.bodySha256
    Assert-Eq -Name 'B18c config-rebuild hash deterministic across audit runs' -Actual $rj2.factory.configRebuild.bodySha256 -Expected $cr.bodySha256
    Assert-Eq -Name 'B19 structure-only pinned id' -Actual $so.pinnedId -Expected 'oc-factory-whip'

    Assert-True -Name 'B20 report exists' -Condition (Test-Path -LiteralPath $reportPath -PathType Leaf) -Detail $reportPath
    $report = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8
    # The dated report is a historical record: it cites the audit-time figures
    # (pre-T1077 refresh), not the current live hashes. Pin those literals so
    # the record stays intact; C12-C13 cross-check the T1091 evidence snapshot.
    Assert-True -Name 'B21 report cites audit-time shipped baseline hash' -Condition $report.Contains('AC0D0A682AF012C224DAFCDDDFC8CBCA3B0E58AD5C5FEE0E6E7A6A5285182574')
    Assert-True -Name 'B22 report cites audit-time config rebuild hash' -Condition $report.Contains('25D3DF99DCC613241159BF1CE9910CEFD338390B2D5E41E940785D3582025D4D')
    Assert-True -Name 'B23 report cites audit-time structure-only hash' -Condition $report.Contains('D519CE6CF18047C16EEE65DF59D42E23C52363C49C061521D7F7A4BCDB297CB3')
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

# ---------------------------------------------------------------------------
Write-Host "D. structure-hash derivation fixture (T1230)"
# ---------------------------------------------------------------------------
# Fail-closed pin of the body-hash derivation with content the test controls
# (#1358): a two-module fixture tree + pinned graph id + fixed stamp must always
# hash to the literal below. Live-manifest edits cannot move it (that was the
# T1193/#1355 breakage), while any change to pdg-build's body construction or
# hashing will. D3/D4 prove the hash is a pure function of manifest content (a
# version bump changes it; reverting the bump restores the literal), so the pin
# really covers derivation rather than a frozen constant.
$fxDerivationLiteral = 'AA61CCD68E7C57EF58AABDAF302785399B6F1C20ADEB8A810F768E41E85EC5F9'
$fxStamp = '2026-01-01T00:00:00Z'
$tmp3 = Join-Path ([System.IO.Path]::GetTempPath()) ('pdg-audit-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $tmp3 | Out-Null
try {
    $fxRepo = Join-Path $tmp3 'repo'
    $fxAlphaManifest = Join-Path $fxRepo 'modules\fx-alpha\manifest.json'
    $fxBetaManifest = Join-Path $fxRepo 'modules\fx-beta\manifest.json'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $fxAlphaManifest) | Out-Null
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $fxBetaManifest) | Out-Null
    $fxPin = Join-Path $tmp3 'fx-pin.json'
    Write-TextFile -Path $fxPin -Text '{"schema":1,"id":"fx-fixture"}'
    Write-TextFile -Path $fxAlphaManifest -Text '{"name":"fx-alpha","version":"1.0.0","schema":1,"kind":"core","requires":[]}'
    Write-TextFile -Path $fxBetaManifest -Text '{"name":"fx-beta","version":"1.0.0","schema":1,"kind":"core","requires":["fx-alpha@>=1.0"]}'

    $p1 = Invoke-PdgBuildJson -Root $fxRepo -ConfigPath $fxPin -Stamp $fxStamp
    $g1 = $p1.graph
    Assert-True -Name 'D1 fixture probe ok (2 packages / 1 edge)' -Condition ($p1.ok -and (@($g1.packages).Count -eq 2) -and (@($g1.edges).Count -eq 1)) -Detail ("exit=$($p1.exitCode)")
    Assert-Eq -Name 'D2 fixture bodySha256 matches pinned derivation literal' -Actual (Get-PdgGraphSha -Graph $g1) -Expected $fxDerivationLiteral

    # Regression guard (#1358): manifest content changes must move the hash
    # (content-sensitive derivation), so the literal pin above is meaningful.
    Write-TextFile -Path $fxAlphaManifest -Text '{"name":"fx-alpha","version":"1.0.1","schema":1,"kind":"core","requires":[]}'
    $p2 = Invoke-PdgBuildJson -Root $fxRepo -ConfigPath $fxPin -Stamp $fxStamp
    $fxShaBumped = Get-PdgGraphSha -Graph $p2.graph
    Assert-True -Name 'D3 version bump changes body hash (content-sensitive)' -Condition ($fxShaBumped -ne $fxDerivationLiteral -and $fxShaBumped -ne '') -Detail ("bumped='$fxShaBumped'")

    Write-TextFile -Path $fxAlphaManifest -Text '{"name":"fx-alpha","version":"1.0.0","schema":1,"kind":"core","requires":[]}'
    $p3 = Invoke-PdgBuildJson -Root $fxRepo -ConfigPath $fxPin -Stamp $fxStamp
    Assert-Eq -Name 'D4 reverting the bump restores the pinned hash (deterministic)' -Actual (Get-PdgGraphSha -Graph $p3.graph) -Expected $fxDerivationLiteral
}
finally {
    Remove-Item -LiteralPath $tmp3 -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
