# factory-project-tests.ps1 - tests for the Factory project layer CLI (T069, phase 4).
#
# Hermetic: every project / global-root / registry fixture lives under $env:TEMP
# and is removed at the end. No network, no live config, no servers, no
# scheduled tasks. CLI cases run factory.ps1 in a child process (same host
# edition), so the test needs no global Factory install.
#
# Covers: linked install (default) / vendored install / vendored engine runnable
# without a global install / uninstall (linked + vendored, project layer only,
# project files + .harness/ preserved, global untouched) / byte-identical
# preservation of pre-existing project files and opencode.json / refusal of an
# existing .factory without -Force / .bak on -Force / registry add, idempotency,
# removal, corruption refusal / dry-run side-effect freedom / profile precedence
# (project > global > built-in) / isolation (no writes outside .factory +
# registry) / missing project usage error / recorded-path safety.
#
# Run with either edition:
#   pwsh tools/factory-project-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools/factory-project-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$hostExe = (Get-Process -Id $PID).Path
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'modules'))) {
    # module source layout: <repo>/modules/factory-tools/tools -> <repo>
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
$factoryTool = Join-Path $PSScriptRoot 'factory.ps1'
$factoryShim = Join-Path $repoRoot 'tools\factory.ps1'
$testsShim = Join-Path $repoRoot 'tools\factory-project-tests.ps1'
$coreManifest = Join-Path $repoRoot 'modules\factory-core\manifest.json'
if (-not (Test-Path -LiteralPath $factoryTool)) { throw "factory.ps1 not found: $factoryTool" }

$script:Pass = 0
$script:Fail = 0
$script:Failures = @()
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else {
        $script:Fail++; $script:Failures += $Name
        Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red
    }
}

# Canonicalize TEMP: bare CI runners expose an 8.3 short path
# (C:\Users\RUNNER~1\AppData\Local\Temp) while .NET/Get-Item resolve it to the
# long form, so fixture paths must be canonical before they are compared with
# paths recorded by child processes.
$work = [System.IO.Path]::GetFullPath((Join-Path $env:TEMP ('factory-project-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# ---------------------------------------------------------------- fixtures

function New-TestProject {
    # A project with pre-existing content that Factory operations must preserve.
    param([string]$Name)
    $p = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $p 'src') | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $p '.harness') | Out-Null
    Set-Content -LiteralPath (Join-Path $p 'notes.txt') -Value 'project notes - must survive Factory operations' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $p 'src\main.ps1') -Value 'Write-Output "project source"' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $p 'opencode.json') -Value '{ "model": "fixture/one", "custom": { "keep": true } }' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $p '.harness\tasks.json') -Value '{ "version": 1, "tasks": [] }' -Encoding UTF8
    return $p
}

function New-TestGlobal {
    param([string]$Name)
    $g = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $g | Out-Null
    return $g
}

function New-TestRegistryPath {
    param([string]$Name)
    return (Join-Path $work ("$Name-projects.json"))
}

# ---------------------------------------------------------------- helpers

function Invoke-ScriptFile {
    param([string]$Path, [string[]]$Arguments)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $Path @Arguments 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $out }
}

function Invoke-FactoryCli {
    param([string[]]$Arguments)
    return (Invoke-ScriptFile -Path $factoryTool -Arguments $Arguments)
}

function Get-TreeSnapshot {
    # rel path -> sha256 for every file under $Root (empty table when absent).
    param([string]$Root)
    $snap = @{}
    if (-not (Test-Path -LiteralPath $Root)) { return $snap }
    $rootFull = (Get-Item -LiteralPath $Root).FullName.TrimEnd('\', '/')
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -File -Recurse -Force)) {
        $rel = $f.FullName.Substring($rootFull.Length).TrimStart('\', '/')
        $snap[$rel] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
    }
    return $snap
}

function Compare-TreeSnapshot {
    # Changed (added / removed / modified) rel paths between two snapshots.
    param($Before, $After)
    $changed = @()
    foreach ($k in @($Before.Keys)) {
        if (-not $After.ContainsKey($k)) { $changed += $k }
        elseif ($After[$k] -ne $Before[$k]) { $changed += $k }
    }
    foreach ($k in @($After.Keys)) { if (-not $Before.ContainsKey($k)) { $changed += $k } }
    return @($changed | Sort-Object -Unique)
}

function Get-ProjectFileSnapshot {
    # Project snapshot without the Factory layer (source files + .harness + config).
    param([string]$ProjectPath)
    $all = Get-TreeSnapshot -Root $ProjectPath
    $out = @{}
    foreach ($k in @($all.Keys)) {
        if (-not $k.StartsWith('.factory\', [System.StringComparison]::OrdinalIgnoreCase)) { $out[$k] = $all[$k] }
    }
    return $out
}

function Get-FactoryLayerSnapshot {
    # The project layer without factory.json (its createdAt changes every install).
    param([string]$ProjectPath)
    $all = Get-TreeSnapshot -Root (Join-Path $ProjectPath '.factory')
    $out = @{}
    foreach ($k in @($all.Keys)) { if ($k -ne 'factory.json') { $out[$k] = $all[$k] } }
    return $out
}

function Get-RegistryPaths {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    $doc = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    return @($doc.projects | Where-Object { $_ } | ForEach-Object { [string]$_.path })
}

function Read-FactoryJson {
    param([string]$ProjectPath)
    return (Get-Content -LiteralPath (Join-Path $ProjectPath '.factory\factory.json') -Raw | ConvertFrom-Json)
}

try {
    # ========================================================================
    Write-Host 'A. exported helpers: registry resolution + profile precedence'
    . $factoryTool
    Assert 'A1 dot-sourcing exports helpers without running the CLI' ($null -ne (Get-Command Merge-ProjectProfile -ErrorAction SilentlyContinue))
    Assert 'A2 default registry resolves under the global root' ((Resolve-FactoryRegistryPath -GlobalRoot 'C:\fake\global') -eq (Join-Path 'C:\fake\global' 'orchestration\state\projects.json')) "got=$(Resolve-FactoryRegistryPath -GlobalRoot 'C:\fake\global')"
    Assert 'A3 explicit -Registry wins over the global root' ((Resolve-FactoryRegistryPath -Registry 'D:\regs\projects.json' -GlobalRoot 'C:\fake\global') -eq 'D:\regs\projects.json')

    $defaults = [ordered]@{ model = 'builtin/m'; temperature = 1 }
    $globalProfile = [ordered]@{
        model     = 'global/m'
        providers = [ordered]@{ primary = [ordered]@{ settings = [ordered]@{ baseURL = 'http://global'; timeout = 5 } } }
    }
    $projectProfile = [ordered]@{
        model     = '@inherit'
        providers = [ordered]@{ primary = [ordered]@{ settings = [ordered]@{ baseURL = 'http://project' } } }
        extra     = 'project-only'
    }
    $merged = Merge-ProjectProfile -Project $projectProfile -Global $globalProfile -Defaults $defaults
    Assert 'A4 project overrides a declared key' ($merged['providers']['primary']['settings']['baseURL'] -eq 'http://project')
    Assert 'A5 undeclared keys inherit from the global layer' ($merged['providers']['primary']['settings']['timeout'] -eq 5)
    Assert 'A6 @inherit keeps the inherited value' ($merged['model'] -eq 'global/m')
    Assert 'A7 built-in defaults are inherited through the layers' ($merged['temperature'] -eq 1)
    Assert 'A8 project-only keys are added' ($merged['extra'] -eq 'project-only')
    $removed = Merge-ProjectProfile -Project ([ordered]@{ model = $null }) -Global ([ordered]@{ model = 'global/m' })
    Assert 'A9 null removes an inherited key' (-not $removed.Contains('model'))

    # ========================================================================
    Write-Host 'B. linked install (default mode)'
    $projB = New-TestProject 'b-linked'
    $regB = New-TestRegistryPath 'b'
    $globB = New-TestGlobal 'b-global'
    $preProjectB = Get-ProjectFileSnapshot $projB
    $preGlobalB = Get-TreeSnapshot $globB
    $r = Invoke-FactoryCli @('install', '-Project', $projB, '-Registry', $regB, '-GlobalRoot', $globB)
    Assert 'B1 linked install exits 0' ($r.ExitCode -eq 0) $r.Output
    Assert 'B2 factory.json written' (Test-Path -LiteralPath (Join-Path $projB '.factory\factory.json'))
    $fjB = Read-FactoryJson $projB
    Assert 'B3 mode is linked (default)' ($fjB.mode -eq 'linked')
    Assert 'B4 no vendored engine in linked mode' (-not (Test-Path -LiteralPath (Join-Path $projB '.factory\engine')))
    $coreVersionB = (Get-Content -LiteralPath $coreManifest -Raw | ConvertFrom-Json).version
    Assert 'B5 engine pin records the factory-core version' ($fjB.engine.version -eq $coreVersionB) "pin=$($fjB.engine.version) core=$coreVersionB"
    Assert 'B6 engine pin records a manifest sha256' ([string]$fjB.engine.manifestSha256 -match '^[0-9A-F]{64}$')
    Assert 'B7 installed-global marker false when no global engine exists' ($fjB.engine.installedGlobal -eq $false)
    Assert 'B8 profile scaffold parses and inherits' ((Test-Path -LiteralPath (Join-Path $projB '.factory\profile.json')) -and ((Get-Content -LiteralPath (Join-Path $projB '.factory\profile.json') -Raw | ConvertFrom-Json).model -eq '@inherit'))
    Assert 'B9 AGENTS.md written' ((Get-Content -LiteralPath (Join-Path $projB '.factory\AGENTS.md') -Raw) -match 'Factory project layer')
    Assert 'B10 registry contains exactly the project' ((@(Get-RegistryPaths $regB)).Count -eq 1 -and (@(Get-RegistryPaths $regB))[0] -eq $projB)
    $postProjectB = Get-ProjectFileSnapshot $projB
    $changedB = Compare-TreeSnapshot $preProjectB $postProjectB
    Assert 'B11 pre-existing project files byte-identical' ($changedB.Count -eq 0) ($changedB -join ', ')
    Assert 'B12 global root untouched' ((Compare-TreeSnapshot $preGlobalB (Get-TreeSnapshot $globB)).Count -eq 0)
    $fjBFiles = @($fjB.files | ForEach-Object { [string]$_.path })
    Assert 'B13 factory.json records the layer files' (($fjBFiles -contains 'profile.json') -and ($fjBFiles -contains 'AGENTS.md'))

    # ========================================================================
    Write-Host 'C. linked install sees an existing global engine'
    $projC = New-TestProject 'c-global'
    $regC = New-TestRegistryPath 'c'
    $globC = New-TestGlobal 'c-global'
    $fakeHarness = Join-Path $globC 'orchestration\harness\harness.ps1'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $fakeHarness) | Out-Null
    Set-Content -LiteralPath $fakeHarness -Value ('$script:EngineVersion = ' + "'9.9.9'") -Encoding UTF8
    $r = Invoke-FactoryCli @('install', '-Project', $projC, '-Registry', $regC, '-GlobalRoot', $globC)
    Assert 'C1 install exits 0 with a global engine present' ($r.ExitCode -eq 0) $r.Output
    $fjC = Read-FactoryJson $projC
    Assert 'C2 installed-global marker true' ($fjC.engine.installedGlobal -eq $true)
    Assert 'C3 installed global engine version recorded' ($fjC.engine.installedGlobalVersion -eq '9.9.9')

    # ========================================================================
    Write-Host 'D. vendored install (self-contained)'
    $projD = New-TestProject 'd-vendored'
    $regD = New-TestRegistryPath 'd'
    $globD = New-TestGlobal 'd-global'
    $r = Invoke-FactoryCli @('install', '-Project', $projD, '-Mode', 'vendored', '-Registry', $regD, '-GlobalRoot', $globD)
    Assert 'D1 vendored install exits 0' ($r.ExitCode -eq 0) $r.Output
    $fjD = Read-FactoryJson $projD
    Assert 'D2 mode is vendored' ($fjD.mode -eq 'vendored')
    $engineHarness = Join-Path $projD '.factory\engine\orchestration\harness\harness.ps1'
    Assert 'D3 engine harness copied at the manifest dest layout' (Test-Path -LiteralPath $engineHarness)
    Assert 'D4 engine templates copied' (Test-Path -LiteralPath (Join-Path $projD '.factory\engine\orchestration\harness\templates\PROJECT.md'))
    Assert 'D5 engine state .gitignore copied' (Test-Path -LiteralPath (Join-Path $projD '.factory\engine\orchestration\state\.gitignore'))
    $manifestCountD = @((Get-Content -LiteralPath $coreManifest -Raw | ConvertFrom-Json).files).Count
    $recordedEngineD = @($fjD.files | Where-Object { ([string]$_.path).StartsWith('engine/orchestration/harness/') })
    Assert 'D6 every manifest engine file recorded' ($recordedEngineD.Count -ge $manifestCountD) "recorded=$($recordedEngineD.Count) manifest=$manifestCountD"
    $harnessRecordD = @($fjD.files | Where-Object { [string]$_.path -eq 'engine/orchestration/harness/harness.ps1' })[0]
    $manifestHarnessD = @((Get-Content -LiteralPath $coreManifest -Raw | ConvertFrom-Json).files | Where-Object { $_.dest -eq 'orchestration/harness/harness.ps1' })[0]
    Assert 'D7 copied harness hash matches the manifest sha256' ([string]$harnessRecordD.sha256 -eq [string]$manifestHarnessD.sha256) "recorded=$($harnessRecordD.sha256) manifest=$($manifestHarnessD.sha256)"

    # The vendored engine must run with NO global Factory install: only the
    # project copy is used (the global root fixture is empty).
    $runDirD = Join-Path $work 'd-vendored-run'
    New-Item -ItemType Directory -Force -Path $runDirD | Out-Null
    $initOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $engineHarness init -Project $runDirD 2>&1 | Out-String
    $initCode = $LASTEXITCODE
    Assert 'D8 vendored engine init runs standalone' ($initCode -eq 0) "exit=$initCode out=$initOut"
    $listOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $engineHarness list -Project $runDirD 2>&1 | Out-String
    $listCode = $LASTEXITCODE
    Assert 'D9 vendored engine list runs standalone' ($listCode -eq 0) "exit=$listCode out=$listOut"

    # ========================================================================
    Write-Host 'E. existing layer: refusal, then -Force with .bak'
    $beforeRefuse = Get-TreeSnapshot (Join-Path $projB '.factory')
    $r = Invoke-FactoryCli @('install', '-Project', $projB, '-Registry', $regB, '-GlobalRoot', $globB)
    Assert 'E1 reinstall without -Force refused (exit 1)' ($r.ExitCode -eq 1) $r.Output
    Assert 'E2 refused run leaves the layer untouched' ((Compare-TreeSnapshot $beforeRefuse (Get-TreeSnapshot (Join-Path $projB '.factory'))).Count -eq 0)
    $agentsB = Join-Path $projB '.factory\AGENTS.md'
    Add-Content -LiteralPath $agentsB -Value 'local modification'
    $modifiedAgentsB = Get-Content -LiteralPath $agentsB -Raw
    $r = Invoke-FactoryCli @('install', '-Project', $projB, '-Registry', $regB, '-GlobalRoot', $globB, '-Force')
    Assert 'E3 -Force reinstall exits 0' ($r.ExitCode -eq 0) $r.Output
    Assert 'E4 differing file preserved as .bak' (Test-Path -LiteralPath "$agentsB.bak")
    Assert 'E5 .bak holds the modified content' ((Get-Content -LiteralPath "$agentsB.bak" -Raw) -eq $modifiedAgentsB)
    Assert 'E6 AGENTS.md regenerated' ((Get-Content -LiteralPath $agentsB -Raw) -ne $modifiedAgentsB)
    $fjE = Read-FactoryJson $projB
    Assert 'E7 factory.json records the .bak' (@($fjE.files | Where-Object { [string]$_.path -eq 'AGENTS.md.bak' }).Count -eq 1)
    Assert 'E8 registry registration is idempotent' ((@(Get-RegistryPaths $regB)).Count -eq 1)

    # ========================================================================
    Write-Host 'F. corrupt registry is refused fail-closed'
    $projF = New-TestProject 'f-corrupt'
    $regF = New-TestRegistryPath 'f'
    Set-Content -LiteralPath $regF -Value '{ "version": 1, "projects": [ ' -Encoding UTF8
    $corruptText = Get-Content -LiteralPath $regF -Raw
    $r = Invoke-FactoryCli @('install', '-Project', $projF, '-Registry', $regF)
    Assert 'F1 install with a corrupt registry refused (exit 1)' ($r.ExitCode -eq 1) $r.Output
    Assert 'F2 registry bytes unchanged' ((Get-Content -LiteralPath $regF -Raw) -eq $corruptText)
    Assert 'F3 no project layer written' (-not (Test-Path -LiteralPath (Join-Path $projF '.factory')))

    $projF2 = New-TestProject 'f-corrupt-uninstall'
    $regF2 = New-TestRegistryPath 'f2'
    $null = Invoke-FactoryCli @('install', '-Project', $projF2, '-Registry', $regF2)
    Set-Content -LiteralPath $regF2 -Value 'not json at all' -Encoding UTF8
    $r = Invoke-FactoryCli @('uninstall', '-Project', $projF2, '-Registry', $regF2)
    Assert 'F4 uninstall with a corrupt registry refused (exit 1)' ($r.ExitCode -eq 1) $r.Output
    Assert 'F5 layer kept after the refusal' (Test-Path -LiteralPath (Join-Path $projF2 '.factory\factory.json'))

    # ========================================================================
    Write-Host 'G. registry preserves existing entries'
    $projG = New-TestProject 'g-registry'
    $regG = New-TestRegistryPath 'g'
    $otherPath = Join-Path $work 'g-other-project'
    (@{ version = 1; projects = @(@{ path = $otherPath; registeredAt = '2026-01-01T00:00:00Z' }) } | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath $regG -Encoding UTF8
    $r = Invoke-FactoryCli @('install', '-Project', $projG, '-Registry', $regG)
    $pathsG = @(Get-RegistryPaths $regG)
    Assert 'G1 both entries present after install' ($pathsG.Count -eq 2) ($pathsG -join ', ')
    Assert 'G2 existing entry preserved' ($pathsG -contains $otherPath)
    $r = Invoke-FactoryCli @('uninstall', '-Project', $projG, '-Registry', $regG)
    $pathsG2 = @(Get-RegistryPaths $regG)
    Assert 'G3 uninstall removes only the project entry' ($pathsG2.Count -eq 1 -and $pathsG2[0] -eq $otherPath) ($pathsG2 -join ', ')

    # ========================================================================
    Write-Host 'H. uninstall (linked): project layer only'
    $projH = New-TestProject 'h-uninstall'
    $regH = New-TestRegistryPath 'h'
    $globH = New-TestGlobal 'h-global'
    $null = Invoke-FactoryCli @('install', '-Project', $projH, '-Registry', $regH, '-GlobalRoot', $globH)
    $preProjectH = Get-ProjectFileSnapshot $projH
    $preGlobalH = Get-TreeSnapshot $globH
    $opencodeH = Get-FileHash -LiteralPath (Join-Path $projH 'opencode.json') -Algorithm SHA256
    $r = Invoke-FactoryCli @('uninstall', '-Project', $projH, '-Registry', $regH)
    Assert 'H1 uninstall exits 0' ($r.ExitCode -eq 0) $r.Output
    Assert 'H2 .factory removed' (-not (Test-Path -LiteralPath (Join-Path $projH '.factory')))
    Assert 'H3 project files preserved byte-identically' ((Compare-TreeSnapshot $preProjectH (Get-ProjectFileSnapshot $projH)).Count -eq 0)
    Assert 'H4 .harness preserved' (Test-Path -LiteralPath (Join-Path $projH '.harness\tasks.json'))
    Assert 'H5 opencode.json byte-identical' ((Get-FileHash -LiteralPath (Join-Path $projH 'opencode.json') -Algorithm SHA256).Hash -eq $opencodeH.Hash)
    Assert 'H6 global root untouched' ((Compare-TreeSnapshot $preGlobalH (Get-TreeSnapshot $globH)).Count -eq 0)
    Assert 'H7 registry entry removed (file still valid)' ((@(Get-RegistryPaths $regH)).Count -eq 0)

    # ========================================================================
    Write-Host 'I. uninstall (vendored) removes the engine copy'
    $projI = New-TestProject 'i-vendored-uninstall'
    $regI = New-TestRegistryPath 'i'
    $globI = New-TestGlobal 'i-global'
    $null = Invoke-FactoryCli @('install', '-Project', $projI, '-Mode', 'vendored', '-Registry', $regI, '-GlobalRoot', $globI)
    $r = Invoke-FactoryCli @('uninstall', '-Project', $projI, '-Registry', $regI)
    Assert 'I1 vendored uninstall exits 0' ($r.ExitCode -eq 0) $r.Output
    Assert 'I2 vendored engine copy removed with the layer' (-not (Test-Path -LiteralPath (Join-Path $projI '.factory')))
    Assert 'I3 registry entry removed' ((@(Get-RegistryPaths $regI)).Count -eq 0)

    # ========================================================================
    Write-Host 'J. uninstall refuses locally modified files (unless -Force)'
    $projJ = New-TestProject 'j-modified'
    $regJ = New-TestRegistryPath 'j'
    $null = Invoke-FactoryCli @('install', '-Project', $projJ, '-Registry', $regJ)
    Add-Content -LiteralPath (Join-Path $projJ '.factory\profile.json') -Value 'local edit'
    $r = Invoke-FactoryCli @('uninstall', '-Project', $projJ, '-Registry', $regJ)
    Assert 'J1 modified file refused (exit 1)' ($r.ExitCode -eq 1) $r.Output
    Assert 'J2 layer kept after the refusal' (Test-Path -LiteralPath (Join-Path $projJ '.factory\profile.json'))
    Assert 'J3 registry entry kept after the refusal' ((@(Get-RegistryPaths $regJ)).Count -eq 1)
    $r = Invoke-FactoryCli @('uninstall', '-Project', $projJ, '-Registry', $regJ, '-Force')
    Assert 'J4 -Force uninstall exits 0' ($r.ExitCode -eq 0) $r.Output
    Assert 'J5 layer removed with -Force' (-not (Test-Path -LiteralPath (Join-Path $projJ '.factory')))

    # ========================================================================
    Write-Host 'K. uninstall of a missing layer is a clean no-op'
    $projK = New-TestProject 'k-missing'
    $regK = New-TestRegistryPath 'k'
    $r = Invoke-FactoryCli @('uninstall', '-Project', $projK, '-Registry', $regK)
    Assert 'K1 exit 0' ($r.ExitCode -eq 0) $r.Output
    Assert 'K2 clean message' ($r.Output -match 'nothing to uninstall')
    Assert 'K3 no registry created' (-not (Test-Path -LiteralPath $regK))

    # ========================================================================
    Write-Host 'L. dry-run writes nothing'
    $projL = New-TestProject 'l-dryrun'
    $regL = New-TestRegistryPath 'l'
    $globL = New-TestGlobal 'l-global'
    $preL = Get-TreeSnapshot $projL
    $r = Invoke-FactoryCli @('install', '-Project', $projL, '-Registry', $regL, '-GlobalRoot', $globL, '-DryRun')
    Assert 'L1 install dry-run exits 0' ($r.ExitCode -eq 0) $r.Output
    Assert 'L2 install dry-run planned writes' ($r.Output -match 'DRYRUN write')
    Assert 'L3 install dry-run wrote nothing' ((Compare-TreeSnapshot $preL (Get-TreeSnapshot $projL)).Count -eq 0)
    Assert 'L4 install dry-run left the registry absent' (-not (Test-Path -LiteralPath $regL))
    $null = Invoke-FactoryCli @('install', '-Project', $projL, '-Registry', $regL, '-GlobalRoot', $globL)
    $layerL = Get-FactoryLayerSnapshot $projL
    $r = Invoke-FactoryCli @('uninstall', '-Project', $projL, '-Registry', $regL, '-DryRun')
    Assert 'L5 uninstall dry-run exits 0' ($r.ExitCode -eq 0) $r.Output
    Assert 'L6 uninstall dry-run planned removals' ($r.Output -match 'DRYRUN remove')
    Assert 'L7 uninstall dry-run removed nothing' ((Compare-TreeSnapshot $layerL (Get-FactoryLayerSnapshot $projL)).Count -eq 0)
    Assert 'L8 uninstall dry-run kept the registry entry' ((@(Get-RegistryPaths $regL)).Count -eq 1)

    # ========================================================================
    Write-Host 'M. usage errors'
    $regM = New-TestRegistryPath 'm'
    $r = Invoke-FactoryCli @('install', '-Project', (Join-Path $work 'does-not-exist'), '-Registry', $regM)
    Assert 'M1 install with a missing project dir: exit 2' ($r.ExitCode -eq 2) "exit=$($r.ExitCode)"
    $r = Invoke-FactoryCli @('uninstall', '-Project', (Join-Path $work 'does-not-exist'), '-Registry', $regM)
    Assert 'M2 uninstall with a missing project dir: exit 2' ($r.ExitCode -eq 2) "exit=$($r.ExitCode)"
    $r = Invoke-FactoryCli @('install', '-Registry', $regM)
    Assert 'M3 install without -Project: exit 2' ($r.ExitCode -eq 2) "exit=$($r.ExitCode)"
    $projM = New-TestProject 'm-usage'
    $r = Invoke-FactoryCli @('install', '-Project', $projM, '-Mode', 'bogus', '-Registry', $regM)
    Assert 'M4 invalid -Mode: exit 2' ($r.ExitCode -eq 2) "exit=$($r.ExitCode)"
    $r = Invoke-FactoryCli @('bogus-verb')
    Assert 'M5 unknown verb: exit 2' ($r.ExitCode -eq 2) "exit=$($r.ExitCode)"

    # ========================================================================
    Write-Host 'N. compatibility shims forward'
    $modHelp = Invoke-ScriptFile -Path $factoryTool -Arguments @('help')
    $shimHelp = Invoke-ScriptFile -Path $factoryShim -Arguments @('help')
    Assert 'N1 tools/factory.ps1 help exits 0' ($shimHelp.ExitCode -eq 0) $shimHelp.Output
    Assert 'N2 shim output identical to the module path' ($shimHelp.Output -eq $modHelp.Output)
    Assert 'N3 tools/factory-project-tests.ps1 exists' (Test-Path -LiteralPath $testsShim)
    # The child's parameter-binding error is expected: native stderr becomes a
    # terminating error under EA Stop on Windows PowerShell 5.1, so relax it here.
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $r = Invoke-ScriptFile -Path $testsShim -Arguments @('-NoSuchParameter')
    $ErrorActionPreference = $prevEap
    Assert 'N4 tests shim forwards a binding error as non-zero' ($r.ExitCode -ne 0) "exit=$($r.ExitCode)"

    # ========================================================================
    Write-Host 'O. -NoRegister skips the registry'
    $projO = New-TestProject 'o-noregister'
    $regO = New-TestRegistryPath 'o'
    $r = Invoke-FactoryCli @('install', '-Project', $projO, '-Registry', $regO, '-NoRegister')
    Assert 'O1 install -NoRegister exits 0' ($r.ExitCode -eq 0) $r.Output
    Assert 'O2 registry not created' (-not (Test-Path -LiteralPath $regO))
    $r = Invoke-FactoryCli @('uninstall', '-Project', $projO, '-Registry', $regO, '-NoRegister')
    Assert 'O3 uninstall -NoRegister exits 0' ($r.ExitCode -eq 0) $r.Output
    Assert 'O4 layer removed without touching the registry' ((-not (Test-Path -LiteralPath (Join-Path $projO '.factory'))) -and (-not (Test-Path -LiteralPath $regO)))

    # ========================================================================
    Write-Host 'P. file-based precedence: installed scaffold over a global profile'
    $projP = New-TestProject 'p-precedence'
    $regP = New-TestRegistryPath 'p'
    $null = Invoke-FactoryCli @('install', '-Project', $projP, '-Registry', $regP)
    $projectDoc = Get-Content -LiteralPath (Join-Path $projP '.factory\profile.json') -Raw | ConvertFrom-Json
    $globalDoc = '{ "model": "global/model", "providers": { "primary": { "settings": { "baseURL": "http://global" } } } }' | ConvertFrom-Json
    $mergedP = Merge-ProjectProfile -Project $projectDoc -Global $globalDoc
    Assert 'P1 scaffold @inherit keeps the global model' ($mergedP['model'] -eq 'global/model')
    Assert 'P2 scaffold providers {} inherits the global providers' ($mergedP['providers']['primary']['settings']['baseURL'] -eq 'http://global')

    # ========================================================================
    Write-Host 'Q. a global change never clobbers project state/config'
    $projQ = New-TestProject 'q-global-isolation'
    $regQ = New-TestRegistryPath 'q'
    $globQ = New-TestGlobal 'q-global'
    $null = Invoke-FactoryCli @('install', '-Project', $projQ, '-Registry', $regQ, '-GlobalRoot', $globQ)
    $layerQ = Get-FactoryLayerSnapshot $projQ
    # Simulate a global module update: rewrite global content.
    Set-Content -LiteralPath (Join-Path $globQ 'AGENTS.md') -Value 'updated global instructions' -Encoding UTF8
    $globalHarnessQ = Join-Path $globQ 'orchestration\harness\harness.ps1'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $globalHarnessQ) | Out-Null
    Set-Content -LiteralPath $globalHarnessQ -Value ('$script:EngineVersion = ' + "'8.8.8'") -Encoding UTF8
    $globalSnapQ = Get-TreeSnapshot $globQ
    $r = Invoke-FactoryCli @('install', '-Project', $projQ, '-Registry', $regQ, '-GlobalRoot', $globQ, '-Force')
    Assert 'Q1 reinstall after a global change exits 0' ($r.ExitCode -eq 0) $r.Output
    Assert 'Q2 project config byte-identical (only factory.json may change)' ((Compare-TreeSnapshot $layerQ (Get-FactoryLayerSnapshot $projQ)).Count -eq 0) ((Compare-TreeSnapshot $layerQ (Get-FactoryLayerSnapshot $projQ)) -join ', ')
    Assert 'Q3 the install never writes the global root' ((Compare-TreeSnapshot $globalSnapQ (Get-TreeSnapshot $globQ)).Count -eq 0)
    $fjQ = Read-FactoryJson $projQ
    Assert 'Q4 factory.json re-reads the global marker (read-only)' (($fjQ.engine.installedGlobal -eq $true) -and ($fjQ.engine.installedGlobalVersion -eq '8.8.8'))

    # ========================================================================
    Write-Host 'R. mode switch: previous layer files stay recorded for uninstall'
    $projR = New-TestProject 'r-mode-switch'
    $regR = New-TestRegistryPath 'r'
    $null = Invoke-FactoryCli @('install', '-Project', $projR, '-Mode', 'vendored', '-Registry', $regR)
    $r = Invoke-FactoryCli @('install', '-Project', $projR, '-Mode', 'linked', '-Registry', $regR, '-Force')
    Assert 'R1 switch to linked with -Force exits 0' ($r.ExitCode -eq 0) $r.Output
    $fjR = Read-FactoryJson $projR
    Assert 'R2 previous engine files carried into the manifest' (@($fjR.files | Where-Object { ([string]$_.path).StartsWith('engine/') }).Count -gt 0)
    $r = Invoke-FactoryCli @('uninstall', '-Project', $projR, '-Registry', $regR)
    Assert 'R3 uninstall removes the whole layer including carried files' (($r.ExitCode -eq 0) -and (-not (Test-Path -LiteralPath (Join-Path $projR '.factory')))) $r.Output

    # ========================================================================
    Write-Host 'S. recorded paths are validated before deletion'
    $projS = New-TestProject 's-unsafe'
    $regS = New-TestRegistryPath 's'
    $null = Invoke-FactoryCli @('install', '-Project', $projS, '-Registry', $regS)
    $fjSPath = Join-Path $projS '.factory\factory.json'
    $fjS = Get-Content -LiteralPath $fjSPath -Raw | ConvertFrom-Json
    $entryS = @($fjS.files)[0]
    $entryS.path = '..\..\evil.txt'
    ($fjS | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $fjSPath -Encoding UTF8
    $r = Invoke-FactoryCli @('uninstall', '-Project', $projS, '-Registry', $regS)
    Assert 'S1 traversal path refused (exit 1)' ($r.ExitCode -eq 1) $r.Output
    Assert 'S2 refusal message is explicit' ($r.Output -match 'not a safe relative path')
    Assert 'S3 layer kept after the refusal' (Test-Path -LiteralPath (Join-Path $projS '.factory\AGENTS.md'))
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    Write-Host ("Failed: " + ($script:Failures -join ', '))
    exit 1
}
exit 0
