#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for the local pre-push gate (T1007 / issue #978).

.DESCRIPTION
    Covers the pure step-plan selection (unknown .ps1 -> full fallback),
    end-to-end execution against a TEMP fixture tree with stub check scripts
    (selection, failure propagation, missing required tool, present/absent
    companion lints, git base unresolved fail-closed, real temp git repo diff),
    and CLI smoke tests via the root shim.

    No network, no writes outside TEMP, never pushes or commits to a remote.
#>
[CmdletBinding()]
param([string]$PrepushedPath = '')
$ErrorActionPreference = 'Stop'
$scriptDir = $PSScriptRoot
if (-not $PrepushedPath) { $PrepushedPath = Join-Path $scriptDir 'prepush.ps1' }

. $PrepushedPath
$repoRoot = Resolve-PrepushRepoRoot -ScriptDir $scriptDir
$selectorReal = Join-Path $repoRoot 'tools\select-ci-scope.ps1'
if (-not (Test-Path -LiteralPath $selectorReal -PathType Leaf)) {
    Write-Output ("  FAIL  setup: selector not found: {0}" -f $selectorReal)
    exit 1
}
. $selectorReal

$passed = 0; $failed = 0
function Assert([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:passed++; Write-Output "  PASS  $name" }
    else { $script:failed++; Write-Output "  FAIL  $name $detail" }
}

function Get-Step([object]$Result, [string]$Name) {
    $hit = @($Result.steps | Where-Object { $_.name -eq $Name }) | Select-Object -First 1
    return $hit
}

function Get-LogLines {
    param([string]$LogPath)
    if (-not (Test-Path -LiteralPath $LogPath)) { return @() }
    return @(Get-Content -LiteralPath $LogPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
}

function New-Stub {
    param([string]$Path, [string]$Tag, [string]$ExitEnv = '')
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $lines = @(
        '# stub check script (prepush hermetic tests)'
        '$ErrorActionPreference = ''Stop'''
        ('if ($env:PREPUSH_TEST_LOG) { Add-Content -LiteralPath $env:PREPUSH_TEST_LOG -Value (''' + $Tag + ''' + ''|'' + ($args -join '' '')) }')
    )
    if ($ExitEnv) {
        $lines += ('$codeVar = $env:' + $ExitEnv)
        $lines += 'if ($codeVar) { exit ([int]$codeVar) }'
    }
    $lines += 'exit 0'
    [System.IO.File]::WriteAllText($Path, ($lines -join "`r`n"), (New-Object System.Text.ASCIIEncoding))
}

function New-Fixture {
    param([string]$Root)
    New-Item -ItemType Directory -Path $Root -Force | Out-Null
    New-Stub (Join-Path $Root 'tools\root-module-drift-guard.ps1') 'drift' 'PREPUSH_TEST_DRIFT_EXIT'
    New-Stub (Join-Path $Root 'tools\syntax-guard.ps1') 'syntax' 'PREPUSH_TEST_SYNTAX_EXIT'
    New-Stub (Join-Path $Root 'tools\docs-linter.ps1') 'docs_lint'
    New-Stub (Join-Path $Root 'tools\module-layout-tests.ps1') 'module_layout_tests'
    New-Stub (Join-Path $Root 'tools\check.ps1') 'targeted_tools' 'PREPUSH_TEST_CHECK_EXIT'
    New-Stub (Join-Path $Root 'orchestration\harness\harness-tests.ps1') 'harness_tests'
    # changed-path targets referenced by scope tests
    [System.IO.File]::WriteAllText((Join-Path $Root 'tools\foo.ps1'), "# fixture tool`r`nexit 0`r`n", (New-Object System.Text.ASCIIEncoding))
    New-Item -ItemType Directory -Path (Join-Path $Root 'scripts') -Force | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $Root 'scripts\random.ps1'), "# fixture unmapped script`r`nexit 0`r`n", (New-Object System.Text.ASCIIEncoding))
}

$work = Join-Path $env:TEMP ('prepush-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$savedEnv = @{}
foreach ($k in @('PREPUSH_TEST_LOG', 'PREPUSH_TEST_DRIFT_EXIT', 'PREPUSH_TEST_SYNTAX_EXIT', 'PREPUSH_TEST_CHECK_EXIT', 'PREPUSH_TEST_ANTICHEAT_EXIT')) {
    $savedEnv[$k] = [Environment]::GetEnvironmentVariable($k)
    [Environment]::SetEnvironmentVariable($k, $null)
}

try {
    # ========================================================================
    Write-Output 'A. Pure plan selection (real select-ci-scope classifier)'
    $planDocs = Get-PrepushPlan -Scope (Get-CiScope -InputPaths @('README.md', 'docs/x.md')) -ChangedPaths @('README.md', 'docs/x.md')
    Assert 'A1 docs-only: full_fallback false' (-not $planDocs.full_fallback)
    Assert 'A1 docs-only: drift selected' ((Get-Step $planDocs 'drift').selected -eq $true)
    Assert 'A1 docs-only: syntax skipped' ((Get-Step $planDocs 'syntax').selected -eq $false)
    Assert 'A1 docs-only: docs_lint selected' ((Get-Step $planDocs 'docs_lint').selected -eq $true)
    Assert 'A1 docs-only: harness skipped' ((Get-Step $planDocs 'harness_tests').selected -eq $false)
    Assert 'A1 docs-only: module_layout skipped' ((Get-Step $planDocs 'module_layout_tests').selected -eq $false)
    Assert 'A1 docs-only: targeted skipped' ((Get-Step $planDocs 'targeted_tools').selected -eq $false)
    Assert 'A1 docs-only: companions optional+selected' (((Get-Step $planDocs 'companion_anti_cheat').optional -eq $true) -and ((Get-Step $planDocs 'companion_anti_cheat').selected -eq $true))

    $planUnknown = Get-PrepushPlan -Scope (Get-CiScope -InputPaths @('scripts/random.ps1')) -ChangedPaths @('scripts/random.ps1')
    Assert 'A2 unknown .ps1: full_fallback true' ($planUnknown.full_fallback -eq $true)
    foreach ($n in @('drift', 'syntax', 'docs_lint', 'harness_tests', 'module_layout_tests', 'targeted_tools')) {
        Assert ("A2 unknown .ps1: {0} selected" -f $n) ((Get-Step $planUnknown $n).selected -eq $true)
    }

    $planHarness = Get-PrepushPlan -Scope (Get-CiScope -InputPaths @('orchestration/harness/harness-tests.ps1')) -ChangedPaths @('orchestration/harness/harness-tests.ps1')
    Assert 'A3 harness: harness_tests selected' ((Get-Step $planHarness 'harness_tests').selected -eq $true)
    Assert 'A3 harness: module_layout skipped' ((Get-Step $planHarness 'module_layout_tests').selected -eq $false)
    Assert 'A3 harness: docs_lint skipped' ((Get-Step $planHarness 'docs_lint').selected -eq $false)

    $planTool = Get-PrepushPlan -Scope (Get-CiScope -InputPaths @('tools/foo.ps1')) -ChangedPaths @('tools/foo.ps1')
    Assert 'A4 tool: targeted_tools selected' ((Get-Step $planTool 'targeted_tools').selected -eq $true)
    Assert 'A4 tool: syntax selected' ((Get-Step $planTool 'syntax').selected -eq $true)
    Assert 'A4 tool: harness skipped' ((Get-Step $planTool 'harness_tests').selected -eq $false)

    $planModule = Get-PrepushPlan -Scope (Get-CiScope -InputPaths @('modules/x/manifest.json')) -ChangedPaths @('modules/x/manifest.json')
    Assert 'A5 module manifest: module_layout selected' ((Get-Step $planModule 'module_layout_tests').selected -eq $true)
    Assert 'A5 module manifest: syntax skipped (no .ps1)' ((Get-Step $planModule 'syntax').selected -eq $false)

    $planForced = Get-PrepushPlan -Scope $null -ChangedPaths @() -ForceFullFallback -FullFallbackReason 'git base unresolved'
    Assert 'A6 forced fallback: full_fallback true' ($planForced.full_fallback -eq $true)
    Assert 'A6 forced fallback: reason carried' ($planForced.fallback_reason -eq 'git base unresolved')
    foreach ($n in @('drift', 'syntax', 'docs_lint', 'harness_tests', 'module_layout_tests', 'targeted_tools')) {
        Assert ("A6 forced fallback: {0} selected" -f $n) ((Get-Step $planForced $n).selected -eq $true)
    }

    # ========================================================================
    Write-Output 'B. End-to-end against TEMP fixture tree (stub checks)'
    $fixture = Join-Path $work 'fixture'
    New-Fixture $fixture
    $log = Join-Path $work 'calls.log'

    function Invoke-Fixture([string[]]$PathsArg, [string]$SelectorArg = '') {
        if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
        $env:PREPUSH_TEST_LOG = $log
        if (-not $SelectorArg) { $SelectorArg = $selectorReal }
        return (Invoke-PrepushGate -RepoRoot $fixture -SelectorPath $SelectorArg -Paths $PathsArg)
    }

    $r = Invoke-Fixture @('README.md')
    $lines = Get-LogLines $log
    Assert 'B1 docs-only: exit 0' ($r.exit_code -eq 0 -and $r.ok) ("exit=$($r.exit_code)")
    Assert 'B1 docs-only: drift ran' (@($lines | Where-Object { $_ -like 'drift|*' }).Count -eq 1)
    Assert 'B1 docs-only: docs_lint ran' (@($lines | Where-Object { $_ -like 'docs_lint|*' }).Count -eq 1)
    Assert 'B1 docs-only: harness did not run' (@($lines | Where-Object { $_ -like 'harness_tests|*' }).Count -eq 0)
    Assert 'B1 docs-only: targeted did not run' (@($lines | Where-Object { $_ -like 'targeted_tools|*' }).Count -eq 0)
    Assert 'B1 docs-only: absent companion skipped' ((Get-Step $r 'companion_secret_scan').status -eq 'skipped')

    $r = Invoke-Fixture @('scripts/random.ps1')
    $lines = Get-LogLines $log
    Assert 'B2 unknown .ps1: full_fallback true' ($r.full_fallback -eq $true)
    Assert 'B2 unknown .ps1: exit 0' ($r.exit_code -eq 0)
    foreach ($tag in @('drift|', 'syntax|', 'docs_lint|', 'harness_tests|', 'module_layout_tests|', 'targeted_tools|')) {
        Assert ("B2 unknown .ps1: {0} ran" -f $tag.TrimEnd('|')) (@($lines | Where-Object { $_ -like ($tag + '*') }).Count -eq 1)
    }
    $targetedLine = (@($lines | Where-Object { $_ -like 'targeted_tools|*' }) | Select-Object -First 1)
    Assert 'B2 unknown .ps1: check.ps1 got -ChangedFiles' ($targetedLine -match '-ChangedFiles scripts/random\.ps1')

    $r = Invoke-Fixture @('tools/foo.ps1')
    $lines = Get-LogLines $log
    Assert 'B3 tool .ps1: exit 0' ($r.exit_code -eq 0)
    Assert 'B3 tool .ps1: syntax ran' (@($lines | Where-Object { $_ -like 'syntax|*' }).Count -eq 1)
    Assert 'B3 tool .ps1: targeted ran' (@($lines | Where-Object { $_ -like 'targeted_tools|*' }).Count -eq 1)
    Assert 'B3 tool .ps1: harness did not run' (@($lines | Where-Object { $_ -like 'harness_tests|*' }).Count -eq 0)

    # failure propagation + fail-fast
    $env:PREPUSH_TEST_LOG = $log
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
    $env:PREPUSH_TEST_DRIFT_EXIT = '1'
    $r = Invoke-PrepushGate -RepoRoot $fixture -SelectorPath $selectorReal -Paths @('tools/foo.ps1')
    [Environment]::SetEnvironmentVariable('PREPUSH_TEST_DRIFT_EXIT', $null)
    $lines = Get-LogLines $log
    Assert 'B4 drift failure: exit 1' ($r.exit_code -eq 1 -and (-not $r.ok)) ("exit=$($r.exit_code)")
    Assert 'B4 drift failure: drift status failed' ((Get-Step $r 'drift').status -eq 'failed')
    Assert 'B4 drift failure: later step skipped (fail-fast)' ((Get-Step $r 'syntax').status -eq 'skipped')
    Assert 'B4 drift failure: syntax did not run' (@($lines | Where-Object { $_ -like 'syntax|*' }).Count -eq 0)

    # companion present: failure fails the gate; success passes
    New-Stub (Join-Path $fixture 'tools\anti-cheat-lint.ps1') 'anti_cheat' 'PREPUSH_TEST_ANTICHEAT_EXIT'
    $env:PREPUSH_TEST_LOG = $log
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
    $env:PREPUSH_TEST_ANTICHEAT_EXIT = '1'
    $r = Invoke-PrepushGate -RepoRoot $fixture -SelectorPath $selectorReal -Paths @('README.md')
    [Environment]::SetEnvironmentVariable('PREPUSH_TEST_ANTICHEAT_EXIT', $null)
    Assert 'B5 companion failure: exit 1' ($r.exit_code -eq 1) ("exit=$($r.exit_code)")
    Assert 'B5 companion failure: status failed' ((Get-Step $r 'companion_anti_cheat').status -eq 'failed')
    $r = Invoke-PrepushGate -RepoRoot $fixture -SelectorPath $selectorReal -Paths @('README.md')
    Assert 'B5 companion pass: exit 0' ($r.exit_code -eq 0)
    Assert 'B5 companion pass: status passed' ((Get-Step $r 'companion_anti_cheat').status -eq 'passed')
    Assert 'B5 companion missing: still skipped' ((Get-Step $r 'companion_min_tests').status -eq 'skipped')

    # missing required script => error exit 2
    $fixtureMissing = Join-Path $work 'fixture-missing'
    New-Fixture $fixtureMissing
    Remove-Item -LiteralPath (Join-Path $fixtureMissing 'tools\syntax-guard.ps1') -Force
    $r = Invoke-PrepushGate -RepoRoot $fixtureMissing -SelectorPath $selectorReal -Paths @('tools/foo.ps1')
    Assert 'B6 missing syntax-guard: exit 2' ($r.exit_code -eq 2) ("exit=$($r.exit_code)")
    Assert 'B6 missing syntax-guard: status error' ((Get-Step $r 'syntax').status -eq 'error')

    # missing selector => error exit 2
    $r = Invoke-PrepushGate -RepoRoot $fixture -SelectorPath (Join-Path $work 'nope.ps1') -Paths @('README.md')
    Assert 'B7 missing selector: exit 2' ($r.exit_code -eq 2) ("exit=$($r.exit_code)")
    Assert 'B7 missing selector: error mentions fail closed' ($r.error -match 'fail closed')

    # git base unresolved on non-git fixture => forced full fallback
    $r = Invoke-PrepushGate -RepoRoot $fixture -SelectorPath $selectorReal
    Assert 'B8 git base unresolved: full_fallback true' ($r.full_fallback -eq $true)
    Assert 'B8 git base unresolved: exit 0' ($r.exit_code -eq 0) ("exit=$($r.exit_code)")
    Assert 'B8 git base unresolved: syntax passed' ((Get-Step $r 'syntax').status -eq 'passed')
    $lines = Get-LogLines $log
    $syntaxLine = (@($lines | Where-Object { $_ -like 'syntax|*' }) | Select-Object -First 1)
    Assert 'B8 git base unresolved: syntax-guard -Root -Recurse' ($syntaxLine -match '-Root .* -Recurse')
    Assert 'B8 git base unresolved: check.ps1 without -ChangedFiles' ((@($lines | Where-Object { $_ -like 'targeted_tools|*' }) | Select-Object -First 1) -match '^targeted_tools\|(-Quiet)$')

    # ========================================================================
    Write-Output 'C. PathFile input + temp git repo base diff'
    $pathFile = Join-Path $work 'paths.txt'
    [System.IO.File]::WriteAllText($pathFile, "tools/foo.ps1`r`n")
    $env:PREPUSH_TEST_LOG = $log
    $r = Invoke-PrepushGate -RepoRoot $fixture -SelectorPath $selectorReal -PathFile $pathFile
    Assert 'C1 pathfile: base_ref marked' ($r.base_ref -eq '(pathfile)')
    Assert 'C1 pathfile: targeted selected' ((Get-Step $r 'targeted_tools').selected -eq $true)

    $gitRepo = Join-Path $work 'gitrepo'
    New-Fixture $gitRepo
    $gitOut = ''
    try {
        $gitOut += (& git -C $gitRepo init -q 2>&1 | Out-String)
        $gitOut += (& git -C $gitRepo config user.email 'prepush-test@example.invalid' 2>&1 | Out-String)
        $gitOut += (& git -C $gitRepo config user.name 'prepush test' 2>&1 | Out-String)
        [System.IO.File]::WriteAllText((Join-Path $gitRepo 'README.md'), "base`n")
        $gitOut += (& git -C $gitRepo add README.md 2>&1 | Out-String)
        $gitOut += (& git -C $gitRepo commit -q -m 'base' 2>&1 | Out-String)
        $baseSha = (& git -C $gitRepo rev-parse HEAD 2>&1 | Out-String).Trim()
        [System.IO.File]::WriteAllText((Join-Path $gitRepo 'docs-extra.md'), "doc change`n")
        $gitOut += (& git -C $gitRepo add docs-extra.md 2>&1 | Out-String)
        $gitOut += (& git -C $gitRepo commit -q -m 'docs' 2>&1 | Out-String)
        $r = Invoke-PrepushGate -RepoRoot $gitRepo -SelectorPath $selectorReal -BaseRef $baseSha
        Assert 'C2 git repo: base_ref echoed' ($r.base_ref -eq $baseSha) ("base=$($r.base_ref)")
        Assert 'C2 git repo: changed path detected' (@($r.changed_paths) -contains 'docs-extra.md') ("paths=$(@($r.changed_paths) -join ',')")
        Assert 'C2 git repo: docs_lint selected' ((Get-Step $r 'docs_lint').selected -eq $true)
        Assert 'C2 git repo: harness skipped' ((Get-Step $r 'harness_tests').selected -eq $false)
        Assert 'C2 git repo: exit 0' ($r.exit_code -eq 0)
    }
    catch {
        Assert 'C2 git repo: fixture setup succeeded' $false $_.Exception.Message
    }

    # ========================================================================
    Write-Output 'D. CLI smoke via root shim'
    $hostExe = (Get-Process -Id $PID).Path
    $shim = Join-Path $repoRoot 'tools\prepush.ps1'
    if (-not (Test-Path -LiteralPath $shim -PathType Leaf)) {
        Assert 'D0 root shim exists' $false $shim
    }
    else {
        $raw = (& $hostExe -NoProfile -ExecutionPolicy Bypass -File $shim -Paths 'tools/foo.ps1' -Plan -Json 2>&1 | Out-String)
        $code = $LASTEXITCODE
        Assert 'D1 CLI plan json: exit 0' ($code -eq 0) "exit=$code"
        $obj = $null
        try { $obj = $raw.Trim() | ConvertFrom-Json } catch { $obj = $null }
        Assert 'D1 CLI plan json: parses' ($null -ne $obj)
        if ($obj) {
            Assert 'D1 CLI plan json: plan true' ($obj.plan -eq $true)
            Assert 'D1 CLI plan json: full_fallback false' ($obj.full_fallback -eq $false)
            $tstep = @($obj.steps | Where-Object { $_.name -eq 'targeted_tools' }) | Select-Object -First 1
            Assert 'D1 CLI plan json: targeted_tools planned' ($tstep.status -eq 'planned')
        }
        $raw2 = (& $hostExe -NoProfile -ExecutionPolicy Bypass -File $shim -Paths 'scripts/random.ps1' -Plan -Json 2>&1 | Out-String)
        $code2 = $LASTEXITCODE
        $obj2 = $null
        try { $obj2 = $raw2.Trim() | ConvertFrom-Json } catch { $obj2 = $null }
        Assert 'D2 CLI unknown ps1: exit 0' ($code2 -eq 0) "exit=$code2"
        Assert 'D2 CLI unknown ps1: full_fallback true' ($obj2 -and $obj2.full_fallback -eq $true)
        $raw3 = (& $hostExe -NoProfile -ExecutionPolicy Bypass -File $shim -Paths 'docs/x.md' -Plan 2>&1 | Out-String)
        Assert 'D3 CLI plan text: exit 0' ($LASTEXITCODE -eq 0)
        Assert 'D3 CLI plan text: shows PLAN ok' ($raw3 -match 'prepush: PLAN ok')
        $raw4 = (& $hostExe -NoProfile -ExecutionPolicy Bypass -File $shim -PathFile $pathFile -Plan -Json 2>&1 | Out-String)
        $obj4 = $null
        try { $obj4 = $raw4.Trim() | ConvertFrom-Json } catch { $obj4 = $null }
        Assert 'D4 CLI pathfile: base_ref (pathfile)' ($obj4 -and $obj4.base_ref -eq '(pathfile)')
    }
}
finally {
    foreach ($k in $savedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($k, $savedEnv[$k])
    }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output ''
Write-Output "Results: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
