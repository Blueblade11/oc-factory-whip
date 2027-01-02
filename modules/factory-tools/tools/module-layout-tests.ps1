# module-layout-tests.ps1 - tests for the Factory module layout (T068, epic #151).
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

# Hermetic dependency stubs: bootstrap.ps1 -DryRun still runs its read-only
# dependency checks (git, a PowerShell host, opencode), so a runner without the
# opencode CLI on PATH would fail L*/P* for the wrong reason. Prepend a temp
# stub dir for the duration of the suite; the caller's PATH is restored in the
# outer finally. git and a PowerShell host are expected on the runner already.
$stubBin = Join-Path $work 'stub-bin'
New-Item -ItemType Directory -Force -Path $stubBin | Out-Null
Set-Content -LiteralPath (Join-Path $stubBin 'opencode.cmd') -Encoding ASCII -Value @(
    '@echo off',
    'rem TEST FIXTURE - stub opencode CLI created by module-layout-tests.ps1.',
    'rem It exists only so bootstrap.ps1 dependency checks see opencode on PATH;',
    'rem it is never the host install and does nothing.',
    'exit /b 0'
)
foreach ($depStub in @('docker', 'wsl', 'node')) {
    Set-Content -LiteralPath (Join-Path $stubBin "$depStub.cmd") -Encoding ASCII -Value @(
        '@echo off',
        "rem TEST FIXTURE - stub $depStub CLI created by module-layout-tests.ps1.",
        "echo $depStub 27.0.0",
        'exit /b 0'
    )
}
$savedPath = $env:PATH
$env:PATH = $stubBin + [System.IO.Path]::PathSeparator + $savedPath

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
    Assert 'A2 repo has the 9 canonical modules' (@($repoVerify.Modules).Count -eq 9)
    Assert 'A3 repo file set is non-trivial' (@($repoVerify.Modules | ForEach-Object { $_.Files }).Count -ge 100)
    $coreModule = @($repoVerify.Modules | Where-Object { $_.Name -eq 'factory-core' })[0]
    $engineVersion = (Select-String -LiteralPath (Join-Path $repoModulesRoot 'factory-core\engine\harness.ps1') -Pattern "EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1).Matches[0].Groups[1].Value
    Assert 'A4 factory-core manifest version follows the engine version' ($coreModule.Version -eq $engineVersion) "manifest=$($coreModule.Version) engine=$engineVersion"

    # ========================================================================
    Write-Host 'B. manifest list shows all 8 modules, kinds and DAG'
    $listJson = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $modulesTool list -Json 2>&1 | Out-String
    $listCode = $LASTEXITCODE
    $listed = $null
    try { $listed = ($listJson | ConvertFrom-Json).modules } catch { $listed = $null }
    Assert 'B1 list exits 0' ($listCode -eq 0)
    Assert 'B2 list JSON parses' ($null -ne $listed)
    $names = @($listed | ForEach-Object { $_.name })
    Assert 'B3 list has all 9 names' (@($script:FactoryExpectedModules | Where-Object { $names -notcontains $_ }).Count -eq 0)
    $kinds = @{}
    foreach ($m in @($listed)) { $kinds[$m.name] = $m.kind }
    $kindOk = ($kinds['factory-core'] -eq 'core') -and ($kinds['factory-agents'] -eq 'agents') -and
              ($kinds['factory-tools'] -eq 'tools') -and ($kinds['factory-config'] -eq 'config') -and
              ($kinds['factory-skills'] -eq 'skills') -and ($kinds['factory-commands'] -eq 'commands') -and
              ($kinds['factory-adapters'] -eq 'adapter') -and ($kinds['factory-themes'] -eq 'themes') -and
              ($kinds['factory-monitor'] -eq 'monitor')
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

    # K4 (T1199/#1139): unknown verb exits non-zero on BOTH paths, identical code.
    $kProj = Join-Path $work 'k-proj'
    New-Item -ItemType Directory -Force -Path $kProj | Out-Null
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $harnessOld 'k4-no-such-verb' -Project $kProj 2>&1 | Out-String
    $oldBad = $LASTEXITCODE
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $harnessModule 'k4-no-such-verb' -Project $kProj 2>&1 | Out-String
    $newBad = $LASTEXITCODE
    Assert 'K4 unknown verb exits non-zero identically on both paths' ($oldBad -eq $newBad -and $oldBad -ne 0) "old=$oldBad new=$newBad"

    # K5 (T1199/#1139): a verify through the old shim still exits 0 and records the
    # task locally Verified even with a mock -GhExe that exits 1 on optional gh reads.
    $kMockGh = Join-Path $work 'mock-gh-k5.ps1'
    Set-Content -LiteralPath $kMockGh -Encoding ASCII -Value @(
        '# TEST FIXTURE - mock gh for module-layout-tests K5.',
        '# Every invocation exits 1: optional gh reads must never leak an exit code.',
        'exit 1'
    )
    # Hermetic agent-budget + gate verdict + session identity so claim/verify do
    # not consult the host's live budget/lease/CI env state (restored below).
    # Explicit -SessionID is passed on every mutating verb: on a clean CI runner
    # OPENCODE_SESSION_ID is unset and the owner-lease guard fails closed.
    $k5Session = 'module-layout-k5-fixture'
    $k5PrevBudgetPath = $env:AGENT_BUDGET_STATE_PATH
    $k5PrevGateFixture = $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE
    $k5PrevSessionId = $env:OPENCODE_SESSION_ID
    $k5PrevGhAuthoritative = $env:HARNESS_GH_AUTHORITATIVE
    $env:AGENT_BUDGET_STATE_PATH = Join-Path $work 'k5-agent-budget.json'
    Set-Content -LiteralPath $env:AGENT_BUDGET_STATE_PATH -Encoding ASCII -Value '{ "version":1, "maxTotal":1000, "maxChildrenPerParent":2, "slots":[] }'
    $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE = Join-Path $work 'k5-agent-budget-gate.json'
    Set-Content -LiteralPath $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE -Encoding ASCII -Value '{ "verdict":"GO", "reason":"hermetic module-layout K5 fixture" }'
    Remove-Item Env:\OPENCODE_SESSION_ID -ErrorAction SilentlyContinue
    Remove-Item Env:\HARNESS_GH_AUTHORITATIVE -ErrorAction SilentlyContinue
    try {
        $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $harnessModule init -Project $kProj 2>&1 | Out-String
        $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $harnessModule add -Title 'k5 verify task' -Verify '1' -SessionID $k5Session -Project $kProj 2>&1 | Out-String
        $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $harnessModule claim -Id T001 -Agent implementer -SessionID $k5Session -Project $kProj 2>&1 | Out-String
        $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $harnessModule start -Id T001 -SessionID $k5Session -Project $kProj 2>&1 | Out-String
        $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $harnessModule impl-done -Id T001 -Files 'a.txt' -Tests 'suite green' -SessionID $k5Session -Project $kProj 2>&1 | Out-String
        $k5Out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $harnessOld verify -Id T001 -Stage 1 -Result pass -By external-verifier -SessionID $k5Session -GhExe $kMockGh -Project $kProj 2>&1 | Out-String
        $k5Code = $LASTEXITCODE
    } finally {
        $env:AGENT_BUDGET_STATE_PATH = $k5PrevBudgetPath
        $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE = $k5PrevGateFixture
        if ($null -eq $k5PrevSessionId) { Remove-Item Env:\OPENCODE_SESSION_ID -ErrorAction SilentlyContinue }
        else { $env:OPENCODE_SESSION_ID = $k5PrevSessionId }
        if ($null -eq $k5PrevGhAuthoritative) { Remove-Item Env:\HARNESS_GH_AUTHORITATIVE -ErrorAction SilentlyContinue }
        else { $env:HARNESS_GH_AUTHORITATIVE = $k5PrevGhAuthoritative }
    }
    $k5State = $null
    $k5Status = ''
    if (Test-Path -LiteralPath (Join-Path $kProj '.harness\tasks.json')) {
        $k5State = Get-Content -LiteralPath (Join-Path $kProj '.harness\tasks.json') -Raw | ConvertFrom-Json
        $k5Status = [string](@($k5State.tasks | Where-Object { $_.id -eq 'T001' })[0].status)
    }
    Assert 'K5 verify via shim exits 0 despite failing mock gh' ($k5Code -eq 0) "exit=$k5Code out=$($k5Out.Trim())"
    Assert 'K5 task locally Verified after shim verify' ($k5Status -eq 'Verified') "status=$k5Status"

    # ========================================================================
    Write-Host 'L. bootstrap -DryRun is side-effect free (temp LiveDir)'
    $ocResolved = Get-Command opencode -ErrorAction SilentlyContinue
    Assert 'L0 opencode resolves to the test stub, not the host install' ($null -ne $ocResolved -and $ocResolved.Source.StartsWith($stubBin, 'OrdinalIgnoreCase')) "source=$(if ($ocResolved) { $ocResolved.Source } else { '<none>' })"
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
        @{ Old = 'config\local\README.md'; New = 'modules\factory-adapters\adapters\llama-swap\local-README.md' },
        @{ Old = 'config\local\llama-swap\README.md'; New = 'modules\factory-adapters\adapters\llama-swap\README.md' },
        @{ Old = 'config\local\llama-swap\swap.yaml'; New = 'modules\factory-adapters\adapters\llama-swap\swap.yaml' },
        @{ Old = 'tools\deepseek-gate\README.md'; New = 'modules\factory-adapters\adapters\deepseek-gate\README.md' },
        @{ Old = 'tools\deepseek-gate\gate-config.json'; New = 'modules\factory-adapters\adapters\deepseek-gate\gate-config.json' },
        @{ Old = 'tools\deepseek-gate\gate.py'; New = 'modules\factory-adapters\adapters\deepseek-gate\gate.py' },
        @{ Old = 'tools\deepseek-gate\proxy.py'; New = 'modules\factory-adapters\adapters\deepseek-gate\proxy.py' },
        @{ Old = 'tools\deepseek-gate\_gen_holidays.py'; New = 'modules\factory-adapters\adapters\deepseek-gate\_gen_holidays.py' },
        @{ Old = 'tools\deepseek-gate\test_gate.py'; New = 'modules\factory-adapters\adapters\deepseek-gate\test_gate.py' },
        @{ Old = 'tools\deepseek-gate\holidays-cn.json'; New = 'modules\factory-adapters\adapters\deepseek-gate\holidays-cn.json' },
        @{ Old = 'tools\deepseek-usage-audit.py'; New = 'modules\factory-adapters\adapters\deepseek-gate\usage-audit.py' },
        @{ Old = 'tools\agent-session-gc.py'; New = 'modules\factory-tools\tools\agent-session-gc.py' },
        @{ Old = 'tools\agent-session-gc-tests.py'; New = 'modules\factory-tools\tools\agent-session-gc-tests.py' },
        @{ Old = 'tools\repo-access-baseline.json'; New = 'modules\factory-tools\tools\repo-access-baseline.json' }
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

    # T340/#426 FU-04: the shipped factory-config default must NOT install a
    # host-specific profile. The Basalt-Ada host profile remains as an explicit
    # opt-in host config (config/profiles/legacy-basalt.json) but is no longer a
    # module-shipped default.
    $hostProfile = Join-Path $repoRoot 'config\profiles\legacy-basalt.json'
    Assert 'N2h host opt-in profile exists (config/profiles/legacy-basalt.json)' (Test-Path -LiteralPath $hostProfile)
    $shippedProfile = Join-Path $repoRoot 'modules\factory-config\profiles\legacy-basalt.json'
    Assert 'N3h shipped module does NOT contain legacy-basalt profile' (-not (Test-Path -LiteralPath $shippedProfile))
    $cfgManifest = Get-Content -LiteralPath (Join-Path $repoRoot 'modules\factory-config\manifest.json') -Raw -Encoding UTF8
    Assert 'N4h factory-config manifest has no legacy-basalt reference' ($cfgManifest -notmatch 'legacy-basalt')
    Assert 'N5h factory-config manifest has no host identifiers' ($cfgManifest -notmatch '(?i)\bbasalt\b|qwen4|127\.0\.0\.1|:8080|api-key\.txt|C:\\Users')

    # ========================================================================
    Write-Host 'N2. shipped AGENTS.md carries no host inference identity'
    $agentsCopies = @('config\AGENTS.md', 'modules\factory-config\config\AGENTS.md')
    $hostIdPatterns = @('basalt', 'qwen4', 'qwen3', 'qwen35', 'kimi-k3', 'opencode-go', 'deepseek', 'llama-local', 'llama-server', 'llama\.cpp', '127\.0\.0\.1', '10\.0\.0\.', ':8080', ':8081', ':8791', ':8090', 'api-key', 'C:\\Users\\<user>', 'USERPROFILE')
    foreach ($ac in $agentsCopies) {
        $af = Join-Path $repoRoot $ac
        Assert "N2: $ac exists" (Test-Path -LiteralPath $af)
        if (Test-Path -LiteralPath $af) {
            $atext = [System.IO.File]::ReadAllText($af)
            foreach ($hp in $hostIdPatterns) {
                $matches = [regex]::Matches($atext, $hp, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
                Assert "N2: $ac contains no '$hp'" ($matches.Count -eq 0) "found $($matches.Count)"
            }
            Assert "N2: $ac has no model: frontmatter" (-not ([regex]::IsMatch($atext, '^\s*model\s*:', [System.Text.RegularExpressions.RegexOptions]::Multiline)))
        }
    }

    # ========================================================================
    Write-Host 'O. boundary-check default root resolves from the script location'
    $boundaryOld = Join-Path $repoRoot 'tools\boundary-check.ps1'
    $boundaryModule = Join-Path $repoModulesRoot 'factory-tools\tools\boundary-check.ps1'
    Push-Location $repoRoot
    try {
        $oOld = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $boundaryOld 2>&1 | Out-String
        $oOldCode = $LASTEXITCODE
        $oMod = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $boundaryModule 2>&1 | Out-String
        $oModCode = $LASTEXITCODE
    }
    finally { Pop-Location }
    Assert 'O1 old-path shim, no args, from repo root: exit 0' ($oOldCode -eq 0) "exit=$oOldCode out=$oOld"
    Assert 'O2 old-path shim, no args: PASS summary' ($oOld -match 'PASS: \d+ file\(s\) scanned')
    Assert 'O3 module path, no args, from repo root: exit 0' ($oModCode -eq 0) "exit=$oModCode out=$oMod"
    Assert 'O4 module path, no args: PASS summary' ($oMod -match 'PASS: \d+ file\(s\) scanned')
    $boundaryCwd = Join-Path $work 'boundary-cwd'
    New-Item -ItemType Directory -Force -Path $boundaryCwd | Out-Null
    Push-Location $boundaryCwd
    try {
        $oCwd = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $boundaryModule 2>&1 | Out-String
        $oCwdCode = $LASTEXITCODE
    }
    finally { Pop-Location }
    Assert 'O5 absolute module path from a different cwd: exit 0' ($oCwdCode -eq 0) "exit=$oCwdCode out=$oCwd"
    $cleanRoot = Join-Path $work 'boundary-clean'
    New-Item -ItemType Directory -Force -Path (Join-Path $cleanRoot 'agents') | Out-Null
    Set-Content -LiteralPath (Join-Path $cleanRoot 'agents\ok.md') -Value 'session model from the active profile' -Encoding UTF8
    & $hostExe -NoProfile -ExecutionPolicy Bypass -File $boundaryModule -Root $cleanRoot *> $null
    Assert 'O6 explicit clean -Root: exit 0' ($LASTEXITCODE -eq 0)
    Set-Content -LiteralPath (Join-Path $cleanRoot 'agents\bad.md') -Value "---`nmodel: foo/bar`n---" -Encoding UTF8
    & $hostExe -NoProfile -ExecutionPolicy Bypass -File $boundaryModule -Root $cleanRoot *> $null
    Assert 'O7 explicit violating -Root: exit 1' ($LASTEXITCODE -eq 1)
    $emptyRoot = Join-Path $work 'boundary-empty'
    New-Item -ItemType Directory -Force -Path $emptyRoot | Out-Null
    & $hostExe -NoProfile -ExecutionPolicy Bypass -File $boundaryModule -Root $emptyRoot *> $null
    Assert 'O8 no boundary target under -Root fails closed: exit 2' ($LASTEXITCODE -eq 2)

    # ========================================================================
    Write-Host 'P. shims never mask terminating errors'
    # Native stderr becomes a terminating error under EA Stop on Windows
    # PowerShell 5.1; the failing invocation is expected, so relax it here.
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $bootstrapOld = Join-Path $repoRoot 'tools\bootstrap.ps1'
    $liveP = Join-Path $work 'live-shim'
    New-Item -ItemType Directory -Force -Path $liveP | Out-Null
    $badArgs = @('-DryRun', '-LiveDir', $liveP, '-ProfileVar', 'not-a-hashtable', '-InferenceBaseUrl', 'http://localhost:1/v1')
    $pDirect = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $bootstrap @badArgs 2>&1 | Out-String
    $pDirectCode = $LASTEXITCODE
    $pShim = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $bootstrapOld @badArgs 2>&1 | Out-String
    $pShimCode = $LASTEXITCODE
    Assert 'P1 direct module bad parameter: non-zero exit' ($pDirectCode -ne 0) "exit=$pDirectCode"
    Assert 'P2 shim bad parameter: non-zero exit (not masked as 0)' ($pShimCode -ne 0) "exit=$pShimCode out=$pShim"
    Assert 'P3 shim and module exit codes agree on failure' ($pShimCode -eq $pDirectCode) "shim=$pShimCode direct=$pDirectCode"
    $okArgs = @('-DryRun', '-LiveDir', $liveP, '-InferenceBaseUrl', 'http://localhost:1/v1')
    $sShim = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $bootstrapOld @okArgs 2>&1 | Out-String
    $sShimCode = $LASTEXITCODE
    $sDirect = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $bootstrap @okArgs 2>&1 | Out-String
    $sDirectCode = $LASTEXITCODE
    Assert 'P4 shim dry-run success: exit 0' ($sShimCode -eq 0) "exit=$sShimCode"
    Assert 'P5 module dry-run success: exit 0' ($sDirectCode -eq 0) "exit=$sDirectCode"
    Assert 'P6 shim and module dry-run output identical' ($sShim -eq $sDirect)
    $selectOld = Join-Path $repoRoot 'tools\worker-model-select.ps1'
    $selectModule = Join-Path $repoModulesRoot 'factory-tools\tools\worker-model-select.ps1'
    $selectProfile = Join-Path $work 'select-host-profile.json'
    [System.IO.File]::WriteAllText($selectProfile, '{ "schema_version": "1.0", "name": "layout-test", "chains": { "depth2": ["layout-test/model-a", "layout-test/model-b"] } }')
    $paidHermetic = @('-PaidRoutingDbPath', (Join-Path $work 'no-paid-db.sqlite'), '-PaidSpendLedgerPath', (Join-Path $work 'sel-paid-ledger.json'))
    $selShim = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $selectOld -Depth 2 -SkipLocalProbe -HostProfilePath $selectProfile @paidHermetic 2>&1 | Out-String
    $selShimCode = $LASTEXITCODE
    $selDirect = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $selectModule -Depth 2 -SkipLocalProbe -HostProfilePath $selectProfile @paidHermetic 2>&1 | Out-String
    $selDirectCode = $LASTEXITCODE
    Assert 'P7 worker-model-select shim: exit 0' ($selShimCode -eq 0) "exit=$selShimCode"
    Assert 'P8 worker-model-select shim exit matches module' ($selShimCode -eq $selDirectCode)
    $selFields = $null
    $selFieldsDirect = $null
    try {
        $j1 = $selShim | ConvertFrom-Json
        $selFields = (@($j1.depth, $j1.selected_model, ($j1.fallback_chain -join ','), $j1.tier) -join '|')
        $j2 = $selDirect | ConvertFrom-Json
        $selFieldsDirect = (@($j2.depth, $j2.selected_model, ($j2.fallback_chain -join ','), $j2.tier) -join '|')
    }
    catch { $selFields = $null; $selFieldsDirect = 'unparsable' }
    Assert 'P9 worker-model-select shim yields the same selection as the module path' ($null -ne $selFields -and $selFields -eq $selFieldsDirect) "shim=$selFields direct=$selFieldsDirect"
    $ErrorActionPreference = $prevEap

    # ========================================================================
    Write-Host 'Q. Docker Desktop + WSL2 required, Node.js optional (doctor + bootstrap)'
    function New-DepStubDir {
        # Fresh PATH dir containing only the named dependency stubs.
        param([string]$Name, [string[]]$Stubs)
        $dir = Join-Path $work $Name
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        foreach ($s in $Stubs) {
            Set-Content -LiteralPath (Join-Path $dir "$s.cmd") -Encoding ASCII -Value @(
                '@echo off',
                "rem TEST FIXTURE - restricted $s stub.",
                "echo $s 27.0.0",
                'exit /b 0'
            )
        }
        return $dir
    }
    function Invoke-WithPath {
        param([string]$Dir, [string]$File, [string[]]$ToolArgs = @())
        $saved = $env:PATH
        $savedEap = $ErrorActionPreference
        $env:PATH = $Dir
        $ErrorActionPreference = 'Continue'
        try {
            $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $File @ToolArgs 2>&1 | Out-String
            $code = $LASTEXITCODE
        }
        finally {
            $env:PATH = $saved
            $ErrorActionPreference = $savedEap
        }
        return @{ Out = $out; Code = $code }
    }
    $qStubs = @('git', 'pwsh', 'opencode', 'docker', 'wsl', 'node')
    $qLive = Join-Path $work 'q-live'
    New-Item -ItemType Directory -Force -Path $qLive | Out-Null

    # doctor: stubs present -> docker/wsl OK (required), node OK (optional)
    $qDocStubs = New-DepStubDir 'q-doc-stubs' $qStubs
    $qDoc = Invoke-WithPath -Dir $qDocStubs -File $doctor -ToolArgs @('-LiveDir', $qLive)
    Assert 'Q1 doctor reports docker OK when present' ($qDoc.Out -match 'OK\s+docker .*Docker Desktop \+ WSL2 backend') $qDoc.Out
    Assert 'Q2 doctor reports wsl OK when present' ($qDoc.Out -match 'OK\s+wsl .*WSL2') $qDoc.Out
    Assert 'Q3 doctor reports node OK as optional' ($qDoc.Out -match 'OK\s+node .*\(optional\)') $qDoc.Out

    # doctor: docker missing -> FAIL (non-zero exit)
    $qNoDocker = New-DepStubDir 'q-no-docker' ($qStubs | Where-Object { $_ -ne 'docker' })
    $qDocNoDocker = Invoke-WithPath -Dir $qNoDocker -File $doctor -ToolArgs @('-LiveDir', $qLive)
    Assert 'Q4 doctor FAILs when docker is missing' ($qDocNoDocker.Out -match 'FAIL\s+docker .*not found') $qDocNoDocker.Out
    Assert 'Q5 doctor missing-docker message carries the install link' ($qDocNoDocker.Out -match 'docs\.docker\.com/desktop/install') $qDocNoDocker.Out
    Assert 'Q6 doctor missing docker exits non-zero' ($qDocNoDocker.Code -ne 0) "exit=$($qDocNoDocker.Code)"

    # doctor: wsl missing -> FAIL; node missing -> WARN only
    $qNoWsl = New-DepStubDir 'q-no-wsl' ($qStubs | Where-Object { $_ -ne 'wsl' })
    $qDocNoWsl = Invoke-WithPath -Dir $qNoWsl -File $doctor -ToolArgs @('-LiveDir', $qLive)
    Assert 'Q7 doctor FAILs when wsl is missing' ($qDocNoWsl.Out -match 'FAIL\s+wsl .*not found') $qDocNoWsl.Out
    $qNoNode = New-DepStubDir 'q-no-node' ($qStubs | Where-Object { $_ -ne 'node' })
    $qDocNoNode = Invoke-WithPath -Dir $qNoNode -File $doctor -ToolArgs @('-LiveDir', $qLive)
    Assert 'Q8 doctor WARNs (not FAILs) when node is missing' (($qDocNoNode.Out -match 'WARN\s+node .*optional') -and ($qDocNoNode.Out -notmatch 'FAIL\s+node')) $qDocNoNode.Out

    # bootstrap: docker/wsl missing -> dependency gate fails before file changes
    $qBootArgs = @('-DryRun', '-LiveDir', $qLive, '-ApiKeyFile', 'fake-key.txt')
    $qBootNoDocker = Invoke-WithPath -Dir $qNoDocker -File $bootstrap -ToolArgs $qBootArgs
    Assert 'Q9 bootstrap FAILs when docker is missing' ($qBootNoDocker.Out -match '\[FAIL\]\s+docker .*not found') $qBootNoDocker.Out
    Assert 'Q10 bootstrap missing docker aborts before file changes' ($qBootNoDocker.Out -match 'dependency check failed; aborting') $qBootNoDocker.Out
    Assert 'Q11 bootstrap missing docker exits non-zero' ($qBootNoDocker.Code -ne 0) "exit=$($qBootNoDocker.Code)"
    $qBootNoWsl = Invoke-WithPath -Dir $qNoWsl -File $bootstrap -ToolArgs $qBootArgs
    Assert 'Q12 bootstrap FAILs when wsl is missing' ($qBootNoWsl.Out -match '\[FAIL\]\s+wsl .*not found') $qBootNoWsl.Out
    $qBootNoNode = Invoke-WithPath -Dir $qNoNode -File $bootstrap -ToolArgs $qBootArgs
    Assert 'Q13 bootstrap WARNs on missing node and exits 0' (($qBootNoNode.Out -match '\[WARN\].*node .*optional') -and ($qBootNoNode.Code -eq 0)) "exit=$($qBootNoNode.Code) $($qBootNoNode.Out)"
    $qBootStubs = Invoke-WithPath -Dir $qDocStubs -File $bootstrap -ToolArgs $qBootArgs
    Assert 'Q14 bootstrap exits 0 with docker+wsl present' (($qBootStubs.Out -match 'dependency checks') -and ($qBootStubs.Out -notmatch '\[FAIL\]') -and ($qBootStubs.Code -eq 0)) "exit=$($qBootStubs.Code) $($qBootStubs.Out)"
}
finally {
    $env:PATH = $savedPath
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    Write-Host ("Failed: " + ($script:Failures -join ', '))
    exit 1
}
exit 0
