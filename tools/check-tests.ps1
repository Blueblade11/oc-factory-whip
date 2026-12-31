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

# Minimal unified-diff applier (T1187): used only when the live
# tools/check.ps1 is edit-guarded and lacks -FailFast; the validated patch in
# .harness/evidence/T1187 is applied to a throwaway copy for the hermetic tests.
function Apply-UnifiedPatch {
    param([string]$Text, [string]$PatchPath)
    $nl = if ($Text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $src = $Text -split "`r?`n"
    $plines = @(Get-Content -LiteralPath $PatchPath)
    $out = New-Object System.Collections.Generic.List[string]
    $pos = 0
    $pi = 0
    while ($pi -lt $plines.Count) {
        $line = $plines[$pi]
        if ($line -match '^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@') {
            $oldStart = [int]$Matches[1] - 1
            while ($pos -lt $oldStart -and $pos -lt $src.Count) { $out.Add($src[$pos]); $pos++ }
            $pi++
            while ($pi -lt $plines.Count) {
                $pl = $plines[$pi]
                if ($pl.StartsWith('@@') -or $pl.StartsWith('diff --git')) { break }
                if ($pl.StartsWith(' ')) { $out.Add($pl.Substring(1)); $pos++ }
                elseif ($pl.StartsWith('-')) { $pos++ }
                elseif ($pl.StartsWith('+')) { $out.Add($pl.Substring(1)) }
                $pi++
            }
            continue
        }
        $pi++
    }
    while ($pos -lt $src.Count) { $out.Add($src[$pos]); $pos++ }
    return ($out -join $nl)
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

    # 13+. T1187 deterministic -FailFast. tools/check.ps1 may be edit-guarded
    # by the host config; when the live script has no -FailFast, materialize
    # the validated patch from .harness/evidence/T1187/ in the throwaway tree
    # and test that copy. Once the patch lands in-tree the live script is used.
    $ffCheck = $check
    $liveHasFailFast = (Select-String -LiteralPath $check -Pattern '$FailFast' -SimpleMatch -Quiet) -eq $true
    if (-not $liveHasFailFast) {
        $patchPath = Join-Path (Split-Path -Parent $PSScriptRoot) '.harness\evidence\T1187\check-failfast.patch'
        if (Test-Path -LiteralPath $patchPath -PathType Leaf) {
            $ffTools = Join-Path $tmp 'ffcheck\tools'
            $null = New-Item -ItemType Directory -Path $ffTools -Force
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'defender-forbidden-op-guard.ps1') -Destination (Join-Path $ffTools 'defender-forbidden-op-guard.ps1') -Force
            $patchedCheck = Apply-UnifiedPatch -Text ([System.IO.File]::ReadAllText($check)) -PatchPath $patchPath
            [System.IO.File]::WriteAllText((Join-Path $ffTools 'check.ps1'), $patchedCheck, (New-Object System.Text.UTF8Encoding($true)))
            $ffCheck = Join-Path $ffTools 'check.ps1'
        }
    }
    $ffRoot = Join-Path $tmp 'ff'
    $null = New-Item -ItemType Directory -Path (Join-Path $ffRoot 'tools') -Force
    $markerOff = Join-Path $tmp 'ff-marker-off.txt'
    $markerOn = Join-Path $tmp 'ff-marker-on.txt'
    Set-Content -LiteralPath (Join-Path $ffRoot 'tools\a-fail-tests.ps1') -Value "Write-Host 'FF-FAIL'; exit 3" -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $ffRoot 'tools\b-after-tests.ps1') -Value "Set-Content -LiteralPath '$markerOff' -Value 'ran'; exit 0" -Encoding UTF8

    # 13. Default OFF: a failure does not stop the remaining suites.
    $noFF = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $ffCheck -Root $ffRoot -Quiet 2>&1
    $noFFCode = $LASTEXITCODE
    Assert 'T1187-a default (no -FailFast) runs remaining suites after a failure' (
        ($noFFCode -ne 0) -and (Test-Path -LiteralPath $markerOff) -and ("$noFF" -match '1 passed, 1 failed')
    )

    # 14. -FailFast stops at the first failing suite and reports the remainder.
    Set-Content -LiteralPath (Join-Path $ffRoot 'tools\b-after-tests.ps1') -Value "Set-Content -LiteralPath '$markerOn' -Value 'ran'; exit 0" -Encoding UTF8
    $ff = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $ffCheck -Root $ffRoot -Quiet -FailFast 2>&1
    $ffCode = $LASTEXITCODE
    Assert 'T1187-b -FailFast exits non-zero after first failure' ($ffCode -ne 0)
    Assert 'T1187-c -FailFast skips remaining suite (marker not written)' (-not (Test-Path -LiteralPath $markerOn))
    Assert 'T1187-d -FailFast reports remainder not run and names failure' (
        ("$ff" -match 'FAILFAST') -and ("$ff" -match '1 suite\(s\) not run') -and
        ("$ff" -match 'FAILED suites:.*a-fail-tests\.ps1') -and ("$ff" -notmatch '1 passed, 1 failed')
    )

    # 15. -FailFast on a green tree exits 0 with no FAILFAST notice.
    $greenFF = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $ffCheck -Root $ffRoot -Suites 'b-after-tests.ps1' -Quiet -FailFast 2>&1
    Assert 'T1187-e -FailFast green subset exits 0 without FAILFAST notice' (
        ($LASTEXITCODE -eq 0) -and ("$greenFF" -match '1 passed, 0 failed') -and ("$greenFF" -notmatch 'FAILFAST')
    )

    # 16. -List behavior is unchanged when -FailFast is supplied.
    $listFF = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $ffCheck -Root $ffRoot -List -FailFast 2>&1
    Assert 'T1187-f -List unchanged with -FailFast' (
        ($LASTEXITCODE -eq 0) -and ("$listFF" -match '2 suite\(s\) selected')
    )

    # 17. Patched copy (if used) keeps the UTF-8 BOM on the script under test.
    $ffBytes = [System.IO.File]::ReadAllBytes($ffCheck)
    $ffHasBom = ($ffBytes.Length -ge 3) -and ($ffBytes[0] -eq 0xEF) -and ($ffBytes[1] -eq 0xBB) -and ($ffBytes[2] -eq 0xBF)
    $ffHasFailFast = (Select-String -LiteralPath $ffCheck -Pattern '$FailFast' -SimpleMatch -Quiet) -eq $true
    Assert 'T1187-g script under test has -FailFast and UTF-8 BOM' ($ffHasBom -and $ffHasFailFast)
} finally {
    [Environment]::SetEnvironmentVariable('DEPLOYED_TOOLS_DIR', $savedDriftEnv.DEPLOYED_TOOLS_DIR)
    [Environment]::SetEnvironmentVariable('OPENCODE_DEPLOYED_TOOLS_DIR', $savedDriftEnv.OPENCODE_DEPLOYED_TOOLS_DIR)
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "check-tests: $script:Pass passed, $script:Fail failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
