#Requires -Version 7.0
# tools/check-tests.ps1 - hermetic tests for tools/check.ps1 (T099).
# Builds a throwaway tree, so no real repo files are touched. PowerShell 7 only (T402/#494).

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0

function Assert([string]$Name, [bool]$Condition) {
    if ($Condition) {
        $script:Pass++
        Write-Host "PASS  $Name"
    } else {
        $script:Fail++
        Write-Host "FAIL  $Name"
    }
}

$check = Join-Path $PSScriptRoot 'check.ps1'
# PowerShell 7 only (T402/#494): drive check.ps1 with the current host, never a
# powershell.exe fallback.
$hostExe = (Get-Process -Id $PID).Path

# T1112 (D-240): keep the drift preflight hermetic - no deployed tools dir
# env var may leak in from the host; restored in the finally block.
$savedDriftEnv = @{
    DEPLOYED_TOOLS_DIR        = [Environment]::GetEnvironmentVariable('DEPLOYED_TOOLS_DIR')
    OPENCODE_DEPLOYED_TOOLS_DIR = [Environment]::GetEnvironmentVariable('OPENCODE_DEPLOYED_TOOLS_DIR')
}
[Environment]::SetEnvironmentVariable('DEPLOYED_TOOLS_DIR', $null)
[Environment]::SetEnvironmentVariable('OPENCODE_DEPLOYED_TOOLS_DIR', $null)

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("check-tests-" + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path (Join-Path $tmp 'orchestration\harness') -Force
$null = New-Item -ItemType Directory -Path (Join-Path $tmp 'tools') -Force

try {
    $engine = Join-Path $tmp 'orchestration\harness\harness-tests.ps1'
    $tool1 = Join-Path $tmp 'tools\a-tests.ps1'
    $tool2 = Join-Path $tmp 'tools\b-tests.ps1'
    Set-Content -LiteralPath $engine -Value "Write-Host 'fake engine pass'; exit 0" -Encoding UTF8
    Set-Content -LiteralPath $tool1 -Value "Write-Host 'fake tool A pass'; exit 0" -Encoding UTF8
    Set-Content -LiteralPath $tool2 -Value "Write-Host 'fake tool B pass'; exit 0" -Encoding UTF8

    # 1. Discovery lists all three suites.
    $list = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -List 2>&1
    Assert 'T099-a List discovers engine + both tool suites' (
        ($LASTEXITCODE -eq 0) -and
        ("$list" -match 'harness-tests\.ps1') -and
        ("$list" -match 'a-tests\.ps1') -and
        ("$list" -match 'b-tests\.ps1') -and
        ("$list" -match '3 suite')
    )

    # 2. All-green tree exits 0.
    $green = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -Quiet 2>&1
    Assert 'T099-b green tree exits 0' (($LASTEXITCODE -eq 0) -and ("$green" -match '3 passed, 0 failed'))

    # 3. One broken suite exits non-zero and names it, with failing output.
    Set-Content -LiteralPath $tool2 -Value "Write-Host 'BOGUS-BREAK'; exit 7" -Encoding UTF8
    $red = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -Quiet 2>&1
    Assert 'T099-c broken suite exits non-zero' ($LASTEXITCODE -ne 0)
    Assert 'T099-d failing output names suite and includes its text' (
        ("$red" -match 'b-tests\.ps1') -and ("$red" -match 'BOGUS-BREAK')
    )

    # 4. Engine suite missing is NOT fatal when tool suites remain.
    Remove-Item -LiteralPath $engine -Force
    Set-Content -LiteralPath $tool2 -Value "exit 0" -Encoding UTF8
    $noEngine = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -Quiet 2>&1
    Assert 'T099-e missing engine suite tolerated' (($LASTEXITCODE -eq 0) -and ("$noEngine" -match '2 passed, 0 failed'))

    # 5. No suites at all is a failure (fail closed).
    $empty = Join-Path ([System.IO.Path]::GetTempPath()) ("check-empty-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $empty -Force
    try {
        $none = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $empty -Quiet 2>&1
        Assert 'T099-f empty tree fails closed' (($LASTEXITCODE -ne 0) -and ("$none" -match 'no test suites'))
    } finally {
        Remove-Item -LiteralPath $empty -Recurse -Force -ErrorAction SilentlyContinue
    }

    # 6. Bad root fails closed.
    $bad = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root (Join-Path $tmp 'does-not-exist') -Quiet 2>&1
    Assert 'T099-g missing root fails closed' (($LASTEXITCODE -ne 0) -and ("$bad" -match 'root not found'))

    # 7. -ChangedFiles maps a tool source to its suite.
    $cf = Join-Path $tmp 'changed.txt'
    "tools/a.ps1" | Set-Content -LiteralPath $cf -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $tmp 'tools\a.ps1') -Value "x" -Encoding UTF8
    $mapped = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFiles $cf -List 2>&1
    Assert 'T099-h ChangedFiles maps source to suite' (
        ("$mapped" -match 'a-tests\.ps1') -and ("$mapped" -notmatch 'b-tests\.ps1')
    )

    # 8. Unknown .ps1 falls back to all suites.
    "tools/nope.ps1" | Set-Content -LiteralPath $cf -Encoding UTF8
    $fallback = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFiles $cf -List 2>&1
    Assert 'T099-i unknown .ps1 falls back to all suites' (
        ("$fallback" -match 'a-tests\.ps1') -and ("$fallback" -match 'b-tests\.ps1')
    )

    # 9. -Suites runs only named suite.
    $named = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -Suites 'b-tests.ps1' -List 2>&1
    Assert 'T099-j Suites filters to named suite' (
        ("$named" -match 'b-tests\.ps1') -and ("$named" -notmatch 'a-tests\.ps1')
    )

    # 10. Docs-only changed set selects no suites and exits 0.
    "README.md" | Set-Content -LiteralPath $cf -Encoding UTF8
    $docs = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFiles $cf -Quiet 2>&1
    Assert 'T099-k docs-only changed set exits 0' ($LASTEXITCODE -eq 0)

    # 11. Repo-relative changed path is NOT read as a pathfile (F3 regression).
    Set-Content -LiteralPath (Join-Path $tmp 'tools\a.ps1') -Value "x" -Encoding UTF8
    $direct = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFiles 'tools/a.ps1' -List 2>&1
    Assert 'T099-l repo-relative path maps to suite (not 0)' (
        ("$direct" -match 'a-tests\.ps1') -and ("$direct" -notmatch '51 suite')
    )

    # 12. Multiple repo-relative paths do not full-fallback unless unknown.
    $cf2 = Join-Path $tmp 'changed2.txt'
    "tools/a.ps1`ntools/b.ps1" | Set-Content -LiteralPath $cf2 -Encoding UTF8
    $multi = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFiles $cf2 -List 2>&1
    Assert 'T099-m multiple repo-relative paths map (not full fallback)' (
        ("$multi" -match 'a-tests\.ps1') -and ("$multi" -match 'b-tests\.ps1')
    )

    # 13. T1112 (#1088, D-240): deployed-tools drift preflight wiring.
    $driftRepo = Join-Path $tmp 'drift-repo'
    $null = New-Item -ItemType Directory -Path (Join-Path $driftRepo 'config') -Force
    $null = New-Item -ItemType Directory -Path (Join-Path $driftRepo 'tools') -Force
    Set-Content -LiteralPath (Join-Path $driftRepo 'config\AGENTS.md') -Value 'Loop: run `tools/alpha.ps1` before dispatch.' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $driftRepo 'tools\alpha.ps1') -Value "Write-Host 'alpha v1'" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $driftRepo 'tools\pass-tests.ps1') -Value "Write-Host 'fake pass'; exit 0" -Encoding UTF8
    $driftDir = Join-Path $tmp 'drift-deployed'
    $null = New-Item -ItemType Directory -Path $driftDir -Force

    if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'deployed-tools-drift-check.ps1') -PathType Leaf) {
        Copy-Item -LiteralPath (Join-Path $driftRepo 'tools\alpha.ps1') -Destination (Join-Path $driftDir 'alpha.ps1')

        # 13a. No deployed dir configured -> explicit skip, suites still run, exit 0.
        $driftSkip = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $driftRepo 2>&1
        Assert 'T1112-a unset deployed dir skips drift preflight (exit 0)' (
            ($LASTEXITCODE -eq 0) -and ("$driftSkip" -match 'deployed-tools-drift skipped')
        )

        # 13b. Matching deployed dir -> drift preflight runs and passes.
        $driftClean = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $driftRepo -DeployedToolsDir $driftDir 2>&1
        Assert 'T1112-b clean deployed dir passes drift preflight' (
            ($LASTEXITCODE -eq 0) -and ("$driftClean" -match 'preflight deployed-tools-drift') -and ("$driftClean" -match 'verdict=PASS')
        )

        # 13c. Referenced tool missing from deployed dir -> fail closed.
        Remove-Item -LiteralPath (Join-Path $driftDir 'alpha.ps1') -Force
        $driftMissing = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $driftRepo -DeployedToolsDir $driftDir -Quiet 2>&1
        Assert 'T1112-c missing deployed tool fails closed' (
            ($LASTEXITCODE -ne 0) -and ("$driftMissing" -match 'FAIL preflight deployed-tools-drift') -and ("$driftMissing" -match 'missing-in-deployed')
        )

        # 13d. Deployed bytes differ from repo source -> hash drift fails closed.
        Set-Content -LiteralPath (Join-Path $driftDir 'alpha.ps1') -Value "Write-Host 'alpha v2'" -Encoding UTF8
        $driftHash = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $driftRepo -DeployedToolsDir $driftDir -Quiet 2>&1
        Assert 'T1112-d hash drift fails closed' (
            ($LASTEXITCODE -ne 0) -and ("$driftHash" -match 'FAIL preflight deployed-tools-drift') -and ("$driftHash" -match 'hash-drift')
        )

        # 13e. Env-var fallback with a missing deployed dir -> fail closed (exit 2 -> 1).
        [Environment]::SetEnvironmentVariable('DEPLOYED_TOOLS_DIR', (Join-Path $tmp 'no-such-deployed'))
        $driftBad = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $driftRepo -Quiet 2>&1
        Assert 'T1112-e env deployed dir missing fails closed' (
            ($LASTEXITCODE -ne 0) -and ("$driftBad" -match 'FAIL preflight deployed-tools-drift')
        )

        # 13f. Env-var fallback with a clean deployed dir -> passes.
        Copy-Item -LiteralPath (Join-Path $driftRepo 'tools\alpha.ps1') -Destination (Join-Path $driftDir 'alpha.ps1') -Force
        [Environment]::SetEnvironmentVariable('DEPLOYED_TOOLS_DIR', $driftDir)
        $driftEnv = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $driftRepo -Quiet 2>&1
        Assert 'T1112-f env deployed dir clean passes' ($LASTEXITCODE -eq 0) ("exit=$LASTEXITCODE out=$driftEnv")
        [Environment]::SetEnvironmentVariable('DEPLOYED_TOOLS_DIR', $null)
    }
} finally {
    [Environment]::SetEnvironmentVariable('DEPLOYED_TOOLS_DIR', $savedDriftEnv.DEPLOYED_TOOLS_DIR)
    [Environment]::SetEnvironmentVariable('OPENCODE_DEPLOYED_TOOLS_DIR', $savedDriftEnv.OPENCODE_DEPLOYED_TOOLS_DIR)
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "check-tests: $script:Pass passed, $script:Fail failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
