# module-layout-tests.ps1 - tests for the Factory 7-module layout (T068, epic #151).
#
# Hermetic where possible: manifest failure cases are built in TEMP fixture trees;
# the clean-repo checks read the real modules/ tree. Also covers the compatibility
# shims (old paths forward), bootstrap -DryRun side-effect freedom and the
# module-aware doctor check.
#
# Run with either edition:
#   pwsh tools/module-layout-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools/module-layout-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    # module source layout: <repo>/modules/factory-tools/tools -> <repo>
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
$repoModulesRoot = Join-Path $repoRoot 'modules'
$modulesHelper = Join-Path $PSScriptRoot 'factory-modules.ps1'
$modulesTool = $modulesHelper
$doctor = Join-Path $PSScriptRoot 'doctor.ps1'
$bootstrap = Join-Path $PSScriptRoot 'bootstrap.ps1'
$harnessOld = Join-Path $repoRoot 'orchestration\harness\harness.ps1'
$harnessModule = Join-Path $repoModulesRoot 'factory-core\engine\harness.ps1'
$hostExe = (Get-Process -Id $PID).Path

if (-not (Test-Path -LiteralPath $modulesHelper)) { throw "factory-modules.ps1 not found: $modulesHelper" }
. $modulesHelper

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

$work = Join-Path $env:TEMP ('factory-module-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function New-FixtureModuleTree {
    # Build a temp modules root. $Modules: name -> @{ Kind; Version; Requires;
    # Files = @( @{ Src; Dest; Content; Sha? } ) } (Sha overrides the real hash).
    param([string]$RootName, $Modules)
    $root = Join-Path $work $RootName
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    foreach ($mn in $Modules.Keys) {
        $spec = $Modules[$mn]
        $mroot = Join-Path $root $mn
        New-Item -ItemType Directory -Force -Path $mroot | Out-Null
        $entries = @()
        foreach ($f in @($spec.Files)) {
            $srcPath = Join-Path $mroot $f.Src
            $parent = Split-Path -Parent $srcPath
            if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
            Set-Content -LiteralPath $srcPath -Value $f.Content -Encoding UTF8
            $hash = Get-FactoryFileSha256 -Path $srcPath
            if ($f.ContainsKey('Sha')) { $hash = $f.Sha }
            $entries += [ordered]@{ src = $f.Src; dest = $f.Dest; sha256 = $hash }
        }
        $version = '1.0.0'
        if ($spec.ContainsKey('Version')) { $version = $spec.Version }
        $requires = @()
        if ($spec.ContainsKey('Requires')) { $requires = @($spec.Requires) }
        $manifest = [ordered]@{
            name = $mn; version = $version; schema = 1; kind = $spec.Kind
            install = [ordered]@{ target = 'either' }
            requires = @($requires)
            files = @($entries)
        }
        Set-Content -LiteralPath (Join-Path $mroot 'manifest.json') -Value ($manifest | ConvertTo-Json -Depth 6) -Encoding UTF8
    }
    return $root
}

function Get-VerifyErrors {
    param([string]$ModulesRoot)
    $r = Invoke-FactoryModuleVerify -ModulesRoot $ModulesRoot
    return (@($r.Errors) -join "`n")
}

try {
    # ========================================================================
    Write-Host 'A. clean repository module tree verifies'
    $repoVerify = Invoke-FactoryModuleVerify -ModulesRoot $repoModulesRoot -ExpectedModules $script:FactoryExpectedModules
    Assert 'A1 repo verify OK' ($repoVerify.Ok) ((@($repoVerify.Errors) -join '; '))
    Assert 'A2 repo has the 7 canonical modules' (@($repoVerify.Modules).Count -eq 7)
    Assert 'A3 repo file set is non-trivial' (@($repoVerify.Modules | ForEach-Object { $_.Files }).Count -ge 100)
    $coreModule = @($repoVerify.Modules | Where-Object { $_.Name -eq 'factory-core' })[0]
    $engineVersion = (Select-String -LiteralPath (Join-Path $repoModulesRoot 'factory-core\engine\harness.ps1') -Pattern "EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1).Matches[0].Groups[1].Value
    Assert 'A4 factory-core manifest version follows the engine version' ($coreModule.Version -eq $engineVersion) "manifest=$($coreModule.Version) engine=$engineVersion"

    # ========================================================================
    Write-Host 'B. manifest list shows all 7 modules, kinds and DAG'
    $listJson = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $modulesTool list -Json 2>&1 | Out-String
    $listCode = $LASTEXITCODE
    $listed = $null
    try { $listed = ($listJson | ConvertFrom-Json).modules } catch { $listed = $null }
    Assert 'B1 list exits 0' ($listCode -eq 0)
    Assert 'B2 list JSON parses' ($null -ne $listed)
    $names = @($listed | ForEach-Object { $_.name })
    Assert 'B3 list has all 7 names' (@($script:FactoryExpectedModules | Where-Object { $names -notcontains $_ }).Count -eq 0)
    $kinds = @{}
    foreach ($m in @($listed)) { $kinds[$m.name] = $m.kind }
    $kindOk = ($kinds['factory-core'] -eq 'core') -and ($kinds['factory-agents'] -eq 'agents') -and
              ($kinds['factory-tools'] -eq 'tools') -and ($kinds['factory-config'] -eq 'config') -and
              ($kinds['factory-skills'] -eq 'skills') -and ($kinds['factory-commands'] -eq 'commands') -and
              ($kinds['factory-adapters'] -eq 'adapter')
    Assert 'B4 kinds match the module taxonomy' $kindOk
    $toolsEntry = @($listed | Where-Object { $_.name -eq 'factory-tools' })[0]
    $toolsReq = @($toolsEntry.requires) -join ','
    Assert 'B5 factory-tools requires core+config' (($toolsReq -like 'factory-core@*') -and ($toolsReq -like '*factory-config@*'))

    # ========================================================================
    Write-Host 'C. corrupt manifest JSON fails'
    $cRoot = Join-Path $work 'corrupt-json'
    New-Item -ItemType Directory -Force -Path (Join-Path $cRoot 'factory-core') | Out-Null
    Set-Content -LiteralPath (Join-Path $cRoot 'factory-core\manifest.json') -Value '{ "name": ' -Encoding UTF8
    $cErr = Get-VerifyErrors $cRoot
    Assert 'C1 corrupt JSON reported' ($cErr -match 'invalid JSON')

    # ========================================================================
    Write-Host 'D. wrong sha256 fails'
    $dRoot = New-FixtureModuleTree 'wrong-sha' @{
        'factory-core' = @{ Kind = 'core'; Files = @(@{ Src = 'engine/harness.ps1'; Dest = 'orchestration/harness/harness.ps1'; Content = 'engine'; Sha = ('0' * 64) }) }
    }
    $dErr = Get-VerifyErrors $dRoot
    Assert 'D1 sha256 mismatch reported' ($dErr -match 'sha256 mismatch')

    # ========================================================================
    Write-Host 'E. missing src file fails'
    $eRoot = Join-Path $work 'missing-src'
    $eMod = Join-Path $eRoot 'factory-core'
    New-Item -ItemType Directory -Force -Path $eMod | Out-Null
    $eManifest = [ordered]@{ name = 'factory-core'; version = '1.0.0'; schema = 1; kind = 'core'; install = @{ target = 'either' }; requires = @(); files = @([ordered]@{ src = 'engine/nope.ps1'; dest = 'orchestration/harness/nope.ps1'; sha256 = ('1' * 64) }) }
    Set-Content -LiteralPath (Join-Path $eMod 'manifest.json') -Value ($eManifest | ConvertTo-Json -Depth 5) -Encoding UTF8
    $eErr = Get-VerifyErrors $eRoot
    Assert 'E1 missing src reported' ($eErr -match 'does not exist')

    # ========================================================================
    Write-Host 'F. unsatisfied requires fails'
    $fRoot = New-FixtureModuleTree 'bad-requires' @{
        'factory-core' = @{ Kind = 'core'; Version = '1.0.0'; Files = @(@{ Src = 'engine/harness.ps1'; Dest = 'orchestration/harness/harness.ps1'; Content = 'engine' }) }
        'factory-tools' = @{ Kind = 'tools'; Requires = @('factory-core@>=2.0'); Files = @(@{ Src = 'tools/a.ps1'; Dest = 'tools/a.ps1'; Content = 'tool' }) }
    }
    $fErr = Get-VerifyErrors $fRoot
    Assert 'F1 unsatisfied range reported' ($fErr -match 'requires .*factory-core@>=2\.0')

    # ========================================================================
    Write-Host 'G. duplicate dest fails'
    $gRoot = New-FixtureModuleTree 'dup-dest' @{
        'factory-tools' = @{ Kind = 'tools'; Files = @(@{ Src = 'tools/a.ps1'; Dest = 'tools/same.ps1'; Content = 'a' }) }
        'factory-commands' = @{ Kind = 'commands'; Files = @(@{ Src = 'commands/c.md'; Dest = 'tools/same.ps1'; Content = 'c' }) }
    }
    $gErr = Get-VerifyErrors $gRoot
    Assert 'G1 duplicate dest reported' ($gErr -match 'duplicate dest')

    # ========================================================================
    Write-Host 'H. dest traversal fails'
    $hRoot = New-FixtureModuleTree 'traversal' @{
        'factory-tools' = @{ Kind = 'tools'; Files = @(@{ Src = 'tools/a.ps1'; Dest = '..\..\evil.ps1'; Content = 'a' }) }
    }
    $hErr = Get-VerifyErrors $hRoot
    Assert 'H1 traversal dest rejected' ($hErr -match 'not a safe relative path')

    # ========================================================================
    Write-Host 'I. dest outside the kind install root fails'
    $iRoot = New-FixtureModuleTree 'wrong-prefix' @{
        'factory-agents' = @{ Kind = 'agents'; Files = @(@{ Src = 'agents/a.md'; Dest = 'tools/a.md'; Content = 'agent' }) }
    }
    $iErr = Get-VerifyErrors $iRoot
    Assert 'I1 wrong install root reported' ($iErr -match 'outside the install roots')

    # ========================================================================
    Write-Host 'J. dependency cycle fails'
    $jRoot = New-FixtureModuleTree 'cycle' @{
        'factory-tools' = @{ Kind = 'tools'; Requires = @('factory-commands@>=1.0'); Files = @(@{ Src = 'tools/a.ps1'; Dest = 'tools/a.ps1'; Content = 'a' }) }
        'factory-commands' = @{ Kind = 'commands'; Requires = @('factory-tools@>=1.0'); Files = @(@{ Src = 'commands/c.md'; Dest = 'commands/c.md'; Content = 'c' }) }
    }
    $jErr = Get-VerifyErrors $jRoot
    Assert 'J1 cycle reported' ($jErr -match 'dependency cycle')

    # ========================================================================
    Write-Host 'K. old-path shims forward (harness help, both paths, same output)'
    $oldOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $harnessOld help 2>&1 | Out-String
    $oldCode = $LASTEXITCODE
    $newOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $harnessModule help 2>&1 | Out-String
    $newCode = $LASTEXITCODE
    Assert 'K1 old path harness help forwards the exit code' ($oldCode -eq $newCode) "old=$oldCode new=$newCode"
    Assert 'K2 help output is the engine usage banner' ($newOut -match 'task board engine')
    Assert 'K3 old and module paths produce identical output' ($oldOut -eq $newOut)

    # ========================================================================
    Write-Host 'L. bootstrap -DryRun is side-effect free (temp LiveDir)'
    $live = Join-Path $work 'live-empty'
    New-Item -ItemType Directory -Force -Path $live | Out-Null
    $bootOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $bootstrap -DryRun -LiveDir $live -InferenceBaseUrl 'http://localhost:1/v1' 2>&1 | Out-String
    $bootCode = $LASTEXITCODE
    Assert 'L1 bootstrap dry-run exits 0' ($bootCode -eq 0) "exit=$bootCode"
    Assert 'L2 bootstrap dry-run planned file deploys' ($bootOut -match 'DRYRUN\s+deploy')
    Assert 'L3 bootstrap dry-run wrote nothing' (@(Get-ChildItem -LiteralPath $live -Recurse -Force).Count -eq 0)
    Assert 'L4 bootstrap skips optional adapters by default' ($bootOut -match 'skip \(optional')

    # ========================================================================
    Write-Host 'M. doctor module-aware check passes'
    $docLive = Join-Path $work 'doctor-live'
    New-Item -ItemType Directory -Force -Path $docLive | Out-Null
    $docOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $doctor -LiveDir $docLive 2>&1 | Out-String
    Assert 'M1 doctor reports modules verified' ($docOut -match 'OK\s+modules verified')
    Assert 'M2 doctor reports boundary check passed' ($docOut -match 'OK\s+boundary check passed')
    # ========================================================================
    Write-Host 'N. old-path config compatibility copies match the module sources'
    # tests/profiles/** (a non-module path) still reads these old locations, so
    # they remain as exact copies of the module source - never divergent.
    $compatCopies = @(
        @{ Old = 'config\AGENTS.md'; New = 'modules\factory-config\config\AGENTS.md' },
        @{ Old = 'config\opencode.json.template'; New = 'modules\factory-config\template\opencode.json.template' },
        @{ Old = 'config\profile.schema.json'; New = 'modules\factory-config\schema\profile.schema.json' },
        @{ Old = 'config\profiles\legacy-basalt.json'; New = 'modules\factory-config\profiles\legacy-basalt.json' }
    )
    foreach ($c in $compatCopies) {
        $oldF = Join-Path $repoRoot $c.Old
        $newF = Join-Path $repoRoot $c.New
        Assert "N: $($c.Old) exists" (Test-Path -LiteralPath $oldF)
        $same = $false
        if ((Test-Path -LiteralPath $oldF) -and (Test-Path -LiteralPath $newF)) {
            $same = ((Get-FileHash -LiteralPath $oldF -Algorithm SHA256).Hash -eq (Get-FileHash -LiteralPath $newF -Algorithm SHA256).Hash)
        }
        Assert "N: $($c.Old) matches the module source" $same
    }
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
