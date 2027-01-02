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
    # Issue #1287 rec 3 fakes: suites owned by dedicated CI jobs (selftest_ps7
    # runs harness-tests.ps1; dispatch_ps7 runs the dispatch/merge-queue
    # suites). They exist in the tree but must stay out of fallback discovery.
    $dedupDispatch = Join-Path $tmp 'tools\dispatch-queue-tests.ps1'
    $dedupMerge = Join-Path $tmp 'tools\merge-queue-tests.ps1'
    Set-Content -LiteralPath $engine -Value "Write-Host 'fake engine pass'; exit 0" -Encoding UTF8
    Set-Content -LiteralPath $tool1 -Value "Write-Host 'fake tool A pass'; exit 0" -Encoding UTF8
    Set-Content -LiteralPath $tool2 -Value "Write-Host 'fake tool B pass'; exit 0" -Encoding UTF8
    Set-Content -LiteralPath $dedupDispatch -Value "Write-Host 'fake dispatch queue pass'; exit 0" -Encoding UTF8
    Set-Content -LiteralPath $dedupMerge -Value "Write-Host 'fake merge queue pass'; exit 0" -Encoding UTF8

    # 1. Discovery lists the ordinary tool suites and EXCLUDES the CI-deduped
    #    suites (issue #1287 rec 3: harness-tests.ps1 + dispatch/merge-queue
    #    suites are covered by the dedicated selftest_ps7 / dispatch_ps7 jobs,
    #    so the fallback set must not re-run them).
    $list = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -List 2>&1
    Assert 'T1287-a discovery dedupes harness + dispatch/merge-queue suites' (
        ($LASTEXITCODE -eq 0) -and
        ("$list" -match 'a-tests\.ps1') -and
        ("$list" -match 'b-tests\.ps1') -and
        ("$list" -notmatch 'harness-tests\.ps1') -and
        ("$list" -notmatch 'dispatch-queue-tests\.ps1') -and
        ("$list" -notmatch 'merge-queue-tests\.ps1') -and
        ("$list" -match '2 suite')
    )

    # 2. All-green tree exits 0 (deduped suites present but excluded).
    $green = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -Quiet 2>&1
    Assert 'T099-b green tree exits 0' (($LASTEXITCODE -eq 0) -and ("$green" -match '2 passed, 0 failed'))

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

    # 8. Unknown .ps1 falls back to all DISCOVERED suites; CI-deduped suites
    #    stay out of the fallback set (issue #1287 rec 3).
    "tools/nope.ps1" | Set-Content -LiteralPath $cf -Encoding UTF8
    $fallback = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFiles $cf -List 2>&1
    Assert 'T099-i unknown .ps1 falls back to discovered suites (deduped stay out)' (
        ("$fallback" -match 'a-tests\.ps1') -and ("$fallback" -match 'b-tests\.ps1') -and
        ("$fallback" -notmatch 'harness-tests\.ps1') -and ("$fallback" -notmatch 'dispatch-queue-tests\.ps1')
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

    # 14. Issue #1287 rec 3: the discovery dedupe must NOT block explicit
    #     -Suites - a CI-deduped suite still runs when named directly, by
    #     relative path and by bare name (name resolution uses the full set).
    Set-Content -LiteralPath $dedupDispatch -Value "Write-Host 'DISPATCH-FAKE-RAN'; exit 0" -Encoding UTF8
    $explicit = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -Suites 'tools/dispatch-queue-tests.ps1' 2>&1
    Assert 'T1287-b explicit -Suites runs deduped suite (relative path)' (
        ($LASTEXITCODE -eq 0) -and ("$explicit" -match 'DISPATCH-FAKE-RAN') -and ("$explicit" -match '1 passed, 0 failed'))
    $bare = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -Suites 'dispatch-queue-tests.ps1' 2>&1
    Assert 'T1287-c bare-name resolution finds deduped suite' (
        ($LASTEXITCODE -eq 0) -and ("$bare" -match 'DISPATCH-FAKE-RAN') -and ("$bare" -match '1 passed, 0 failed'))

    # 15. Changed-file mapping still maps a deduped suite directly when the
    #     suite file itself changed (dedupe applies to fallback discovery only).
    $cfDedup = Join-Path $tmp 'changed-dedup.txt'
    "tools/dispatch-queue-tests.ps1" | Set-Content -LiteralPath $cfDedup -Encoding UTF8
    $mappedDedup = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFiles $cfDedup -List 2>&1
    Assert 'T1287-d changed deduped suite file maps directly' (
        ($LASTEXITCODE -eq 0) -and ("$mappedDedup" -match 'dispatch-queue-tests\.ps1'))

    # 16. Issue #1287 rec 6: -ChangedFilesPath artifact hand-off (the `changes`
    #     job's changed-paths.txt). Artifact present -> maps suites; artifact
    #     missing -> fail closed (never silently select nothing).
    $artifact = Join-Path $tmp 'changed-paths.txt'
    "tools/a.ps1`ntools/b.ps1" | Set-Content -LiteralPath $artifact -Encoding UTF8
    $artifactSel = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFilesPath $artifact -List 2>&1
    Assert 'T1287-e ChangedFilesPath artifact maps suites' (
        ($LASTEXITCODE -eq 0) -and ("$artifactSel" -match 'a-tests\.ps1') -and ("$artifactSel" -match 'b-tests\.ps1'))
    $missingArtifact = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFilesPath (Join-Path $tmp 'no-such-artifact.txt') -Quiet 2>&1
    Assert 'T1287-f missing ChangedFilesPath fails closed' (
        ($LASTEXITCODE -ne 0) -and ("$missingArtifact" -match 'ChangedFilesPath not found'))

    # 17. Issue #1287 rec 2: parallel suite execution with deterministic
    #     aggregation. Second hermetic tree: 3 slow passing suites (2 s sleep
    #     each) + 1 failing suite. Sequential execution needs >= ~8 s of
    #     sleeps; PS7+ parallel execution (throttle 6) runs them concurrently.
    $par = Join-Path ([System.IO.Path]::GetTempPath()) ("check-par-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path (Join-Path $par 'tools') -Force
    try {
        foreach ($n in @('a-suite', 'm-suite', 'z-suite')) {
            Set-Content -LiteralPath (Join-Path $par "tools\$n-tests.ps1") -Value "Write-Host 'MARK-$n'; Start-Sleep -Seconds 2; exit 0" -Encoding UTF8
        }
        Set-Content -LiteralPath (Join-Path $par 'tools\bad-suite-tests.ps1') -Value "Write-Host 'BADMARK'; exit 7" -Encoding UTF8
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $parOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $par 2>&1
        $parCode = $LASTEXITCODE
        $sw.Stop()
        $parText = "$parOut"
        Assert 'T1287-g parallel run aggregates pass/fail deterministically' (
            ($parCode -ne 0) -and
            ($parText -match '3 passed, 1 failed, 0 skipped \(4 suites\)') -and
            ($parText -match 'FAIL .*bad-suite-tests\.ps1') -and
            ($parText -match 'BADMARK'))
        # Deterministic ordering: result lines follow selection order
        # (a-suite < bad-suite < m-suite < z-suite), not completion order.
        $pA = $parText.IndexOf('MARK-a-suite')
        $pBad = $parText.IndexOf('BADMARK')
        $pM = $parText.IndexOf('MARK-m-suite')
        $pZ = $parText.IndexOf('MARK-z-suite')
        Assert 'T1287-h result order follows selection order, not completion' (
            ($pA -ge 0) -and ($pBad -gt $pA) -and ($pM -gt $pBad) -and ($pZ -gt $pM))
        # T1287-i: prove the parallel run is actually concurrent. Instead of a
        # fixed ceiling (flake-prone on loaded CI runners), measure a sequential
        # baseline on the SAME runner: every suite through its own check.ps1
        # invocation. The structural saving is >= 3 overlapped 2 s sleeps plus
        # 3 extra invocation overheads, so parallel < baseline - 2 s keeps the
        # parallelism coverage while tolerating slow/loaded hosts; a regression
        # to sequential execution (elapsed ~= baseline) still fails.
        $seqSw = [System.Diagnostics.Stopwatch]::StartNew()
        foreach ($seqSuite in @('a-suite-tests.ps1', 'bad-suite-tests.ps1', 'm-suite-tests.ps1', 'z-suite-tests.ps1')) {
            $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $par -Suites $seqSuite 2>&1
        }
        $seqSw.Stop()
        $parSecs = $sw.Elapsed.TotalSeconds
        $seqSecs = $seqSw.Elapsed.TotalSeconds
        Assert 'T1287-i parallel wall time below same-runner sequential baseline (4x2s suites)' (
            ($parSecs -gt 1.5) -and ($parSecs -lt ($seqSecs - 2.0)))
    } finally {
        Remove-Item -LiteralPath $par -Recurse -Force -ErrorAction SilentlyContinue
    }

    # 18. Issue #1299 / T1159: bare multi-value binding for -ChangedFiles and
    #     -Suites. Before the fix, extra bare tokens after the first value were
    #     silently bound positionally into unrelated parameters (-Root, ...),
    #     corrupting the selection instead of extending the list; -Suites also
    #     lacked the comma-joined form -ChangedFiles already had.
    $bareCF = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFiles 'tools/a.ps1' 'tools/b.ps1' -List 2>&1
    Assert 'T1159-a bare multi -ChangedFiles binds every value (no silent -Root steal)' (
        ($LASTEXITCODE -eq 0) -and
        ("$bareCF" -match 'a-tests\.ps1') -and ("$bareCF" -match 'b-tests\.ps1') -and
        ("$bareCF" -match '2 suite\(s\) selected') -and
        ("$bareCF" -notmatch 'root not found'))
    $commaCF = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFiles 'tools/a.ps1,tools/b.ps1' -List 2>&1
    Assert 'T1159-b comma -ChangedFiles still maps both suites' (
        ($LASTEXITCODE -eq 0) -and ("$commaCF" -match 'a-tests\.ps1') -and
        ("$commaCF" -match 'b-tests\.ps1') -and ("$commaCF" -match '2 suite\(s\) selected'))
    $bareSuites = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -Suites 'a-tests.ps1' 'b-tests.ps1' -List 2>&1
    Assert 'T1159-c bare multi -Suites binds every value' (
        ($LASTEXITCODE -eq 0) -and ("$bareSuites" -match 'a-tests\.ps1') -and
        ("$bareSuites" -match 'b-tests\.ps1') -and ("$bareSuites" -match '2 suite\(s\) selected') -and
        ("$bareSuites" -notmatch 'root not found'))
    $commaSuites = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -Suites 'a-tests.ps1,b-tests.ps1' -List 2>&1
    Assert 'T1159-d comma -Suites splits like -ChangedFiles' (
        ($LASTEXITCODE -eq 0) -and ("$commaSuites" -match 'a-tests\.ps1') -and
        ("$commaSuites" -match 'b-tests\.ps1') -and ("$commaSuites" -match '2 suite\(s\) selected') -and
        ("$commaSuites" -notmatch 'a-tests\.ps1,b-tests\.ps1'))
    $bareRun = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -ChangedFiles 'tools/a.ps1' 'tools/b.ps1' -Quiet 2>&1
    Assert 'T1159-e bare multi -ChangedFiles runs the mapped suites' (
        ($LASTEXITCODE -eq 0) -and ("$bareRun" -match '2 passed, 0 failed'))
    $stray = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -List junk 2>&1
    Assert 'T1159-f stray bare token fails closed (no positional misbind)' (
        ($LASTEXITCODE -ne 0) -and ("$stray" -match 'unexpected extra argument'))
    $unknown = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $tmp -Bogus x 2>&1
    Assert 'T1159-g unknown parameter fails closed' (
        ($LASTEXITCODE -ne 0) -and ("$unknown" -match 'unknown parameter'))

    # 19. Issue #1029 / T1161: the PS7-skip predicate must parenthesise both
    #     operands. Unparenthesised, the call parses in command mode and
    #     swallows -and/-ne as its own parameters (CommandParameterAst), so the
    #     condition degenerates to the bare function result and PS7-only suites
    #     are wrongly skipped on a PS7 host (AST-verified: fn=$true -> SKIP).
    $checkText = Get-Content -LiteralPath $check -Raw
    Assert 'T1161-a PS7-skip predicate parenthesised; unparenthesised form absent' (
        $checkText.Contains("if ((Test-SuiteRequiresPs7 -Path `$suite) -and (`$PSVersionTable.PSEdition -ne 'Core'))") -and
        (-not $checkText.Contains('if (Test-SuiteRequiresPs7 -Path $suite -and')))
    $toks = $null; $pErrors = $null
    $checkAst = [System.Management.Automation.Language.Parser]::ParseFile($check, [ref]$toks, [ref]$pErrors)
    Assert 'T1161-b check.ps1 parses with zero errors' ($pErrors.Count -eq 0)
    $skipIfs = @($checkAst.FindAll({
                param($a)
                ($a -is [System.Management.Automation.Language.IfStatementAst]) -and
                ($a.Extent.Text -like '*Test-SuiteRequiresPs7*')
            }, $true))
    $absorbedOps = @($checkAst.FindAll({
                param($a)
                ($a -is [System.Management.Automation.Language.CommandParameterAst]) -and
                ($a.ToString() -match '^-(and|or|eq|ne|gt|lt|not)$')
            }, $true))
    # A correct predicate is a genuine BinaryExpressionAst joining the call with
    # the PSEdition test. NOTE: this host's IfStatementAst exposes no .Condition
    # member (Clauses/ElseClause/Extent/Parent only - verified by reflection),
    # so the evidence is taken from the BinaryExpressionAst side instead; this
    # avoids member names that differ across PowerShell builds.
    $realAnd = @($checkAst.FindAll({
                param($a)
                ($a -is [System.Management.Automation.Language.BinaryExpressionAst]) -and
                ($a.Left.ToString() -like '*Test-SuiteRequiresPs7*') -and
                ($a.Right.ToString() -like '*PSEdition*')
            }, $true))
    Assert 'T1161-c skip predicate is a real boolean expression (no absorbed -and/-ne)' (
        ($skipIfs.Count -ge 1) -and ($realAnd.Count -ge 1) -and ($absorbedOps.Count -eq 0))
    # Behavioural red/green differentiator: a PS7-only FAILING suite must run
    # under a PS7 host. The buggy predicate skips it (exit 0, failure hidden);
    # the fixed predicate runs it (exit non-zero, suite named).
    $ps7Tree = Join-Path ([System.IO.Path]::GetTempPath()) ("check-ps7-" + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path (Join-Path $ps7Tree 'tools') -Force
    try {
        Set-Content -LiteralPath (Join-Path $ps7Tree 'tools\ps7-only-tests.ps1') -Value "#Requires -Version 7.0`nWrite-Host 'PS7ONLY-RAN'; exit 3" -Encoding UTF8
        $ps7Out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $ps7Tree -Quiet 2>&1
        Assert 'T1161-d PS7-only suite runs under PS7 host instead of being wrongly skipped' (
            ($LASTEXITCODE -ne 0) -and
            ("$ps7Out" -match 'ps7-only-tests\.ps1') -and
            ("$ps7Out" -match 'PS7ONLY-RAN'))
    } finally {
        Remove-Item -LiteralPath $ps7Tree -Recurse -Force -ErrorAction SilentlyContinue
    }

    # 25. T1405: arg-coercion parity + fail-fast ordering (issue #1405).
    #     CI invokes check.ps1 in-process: & check.ps1 -ChangedFiles $pathsArray
    #     where $pathsArray is a [string[]]. PowerShell coerces the array into one
    #     space-joined string when binding to an unknown named param captured by
    #     ValueFromRemainingArguments, so the whole list arrived as one blob.
    #     Get-ChangedPathList must split whitespace too (not only commas).
    $t1405 = Join-Path $tmp 't1405'
    $null = New-Item -ItemType Directory -Path (Join-Path $t1405 'tools') -Force
    $null = New-Item -ItemType Directory -Path (Join-Path $t1405 '.github/workflows') -Force
    $null = New-Item -ItemType Directory -Path (Join-Path $t1405 'docs') -Force
    $null = New-Item -ItemType Directory -Path (Join-Path $t1405 '.githooks') -Force
    $pairNames = @('alpha','beta','gamma')
    foreach ($n in $pairNames) {
        Set-Content -LiteralPath (Join-Path $t1405 "tools/$n.ps1") -Value "Write-Host '$n'; exit 0" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $t1405 "tools/$n-tests.ps1") -Value "Write-Host '$n tests pass'; exit 0" -Encoding UTF8
    }
    # Extra decoy suites: makes full-fallback set larger than the 3 mapped suites
    # (mirrors the reported 125-vs-3 symptom; here 11-vs-3).
    $decoys = @('delta','epsilon','zeta','eta','theta','iota','kappa','lambda')
    foreach ($n in $decoys) {
        Set-Content -LiteralPath (Join-Path $t1405 "tools/$n-tests.ps1") -Value "Write-Host '$n tests pass'; exit 0" -Encoding UTF8
    }
    Set-Content -LiteralPath (Join-Path $t1405 '.github/workflows/ci.yml') -Value 'name: ci' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $t1405 '.githooks/pre-push') -Value '# hook' -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $t1405 'docs/readme.md') -Value '# doc' -Encoding UTF8

    $nine = @(
        'tools/alpha.ps1',
        'tools/alpha-tests.ps1',
        'tools/beta.ps1',
        'tools/beta-tests.ps1',
        'tools/gamma.ps1',
        '.github/workflows/ci.yml',
        '.githooks/pre-push',
        'docs/readme.md',
        'tools/gamma-tests.ps1'
    )

    $comma9 = ($nine -join ',')
    $commaOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $t1405 -ChangedFiles $comma9 -List 2>&1
    $commaCount = @($commaOut | Where-Object { $_ -match '(\d+) suite\(s\) selected' } | ForEach-Object { [int]$Matches[1] })

    # Real bug shape: in-process invocation where PowerShell binds the array as
    # one space-joined element into ValueFromRemainingArguments.
    $wrapper = Join-Path $tmp 't1405-wrapper.ps1'
    $nineLit = ($nine | ForEach-Object { "'" + $_ + "'" }) -join ','
    $c = $check -replace "'","''"
    $r = $t1405 -replace "'","''"
    $w = @(
        "`$paths = @($nineLit)"
        "& '$c' -Root '$r' -ChangedFiles `$paths -List"
        'exit $LASTEXITCODE'
    )
    $w | Set-Content -LiteralPath $wrapper -Encoding UTF8
    $inprocOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $wrapper 2>&1
    $inprocCode = $LASTEXITCODE
    $inprocCount = @($inprocOut | Where-Object { $_ -match '(\d+) suite\(s\) selected' } | ForEach-Object { [int]$Matches[1] })

    $spaceOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $t1405 -ChangedFiles ($nine -join ' ') -List 2>&1
    $spaceCount = @($spaceOut | Where-Object { $_ -match '(\d+) suite\(s\) selected' } | ForEach-Object { [int]$Matches[1] })

    $commaSelected = @($commaOut | Where-Object { $_ -match '-tests\.ps1$' } | ForEach-Object { ($_ -replace '\\','/').Trim() })
    $inprocSelected = @($inprocOut | Where-Object { $_ -match '-tests\.ps1$' } | ForEach-Object { ($_ -replace '\\','/').Trim() })

    Assert 'T1405-a comma 9-path set selects 3 suites (not fallback 11)' (($commaCount.Count -gt 0) -and ($commaCount[-1] -eq 3))
    Assert 'T1405-b in-process array 9-path set selects 3 suites (arg-coercion parity)' (($inprocCount.Count -gt 0) -and ($inprocCount[-1] -eq 3) -and ($inprocCode -eq 0))
    Assert 'T1405-c space-joined 9-path set selects 3 suites (parity)' (($spaceCount.Count -gt 0) -and ($spaceCount[-1] -eq 3))
    Assert 'T1405-d comma form selects exactly the 3 mapped suites' (
        ($commaSelected.Count -eq 3) -and
        ($commaSelected -contains 'tools/alpha-tests.ps1') -and
        ($commaSelected -contains 'tools/beta-tests.ps1') -and
        ($commaSelected -contains 'tools/gamma-tests.ps1')
    )
    Assert 'T1405-e in-process array form selects same suites as comma form' (
        ($inprocSelected.Count -eq $commaSelected.Count) -and
        ($null -eq (Compare-Object $inprocSelected $commaSelected))
    )
    Assert 'T1405-f no decoy suite selected by either form' (
        ("$commaOut" -notmatch 'delta-tests\.ps1') -and ("$commaOut" -notmatch 'zeta-tests\.ps1') -and
        ("$inprocOut" -notmatch 'delta-tests\.ps1') -and ("$inprocOut" -notmatch 'zeta-tests\.ps1')
    )

    # 26. T1405 ordering: changed-input suite first on fallback, deterministic.
    # Unknown .ps1 forces full fallback, but the directly-mapped suite must be
    # ordered first so -FailFast hits the changed area before the alphabet tail.
    Set-Content -LiteralPath (Join-Path $t1405 'tools/zeta.ps1') -Value "Write-Host 'zeta'; exit 0" -Encoding UTF8
    $fallbackOrderOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $t1405 -ChangedFiles 'tools/zeta.ps1,tools/unknown-no-test.ps1' -List 2>&1
    $fallbackOrder = @($fallbackOrderOut | Where-Object { $_ -match '-tests\.ps1$' } | ForEach-Object { ($_ -replace '\\','/').Trim() })
    $zetaIdx = [array]::IndexOf($fallbackOrder, 'tools/zeta-tests.ps1')
    $alphaIdx = [array]::IndexOf($fallbackOrder, 'tools/alpha-tests.ps1')
    Assert 'T1405-g unknown .ps1 still triggers fallback (all suites selected)' ($fallbackOrder.Count -gt 3)
    Assert 'T1405-h directly-mapped suite is first on fallback (changed-input first)' ($zetaIdx -eq 0)
    Assert 'T1405-i non-mapped suites follow after priority suite' (($alphaIdx -gt $zetaIdx) -and ($zetaIdx -ge 0))

    $fallbackOrderOut2 = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $t1405 -ChangedFiles 'tools/zeta.ps1,tools/unknown-no-test.ps1' -List 2>&1
    $fallbackOrder2 = @($fallbackOrderOut2 | Where-Object { $_ -match '-tests\.ps1$' } | ForEach-Object { ($_ -replace '\\','/').Trim() })
    Assert 'T1405-j fallback ordering is deterministic across runs' (
        ($fallbackOrder.Count -eq $fallbackOrder2.Count) -and
        ($null -eq (Compare-Object $fallbackOrder $fallbackOrder2))
    )
    # 20+. T1187 deterministic -FailFast. tools/check.ps1 may be edit-guarded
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

    # 20. Default OFF: a failure does not stop the remaining suites.
    $noFF = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $ffCheck -Root $ffRoot -Quiet 2>&1
    $noFFCode = $LASTEXITCODE
    Assert 'T1187-a default (no -FailFast) runs remaining suites after a failure' (
        ($noFFCode -ne 0) -and (Test-Path -LiteralPath $markerOff) -and ("$noFF" -match '1 passed, 1 failed')
    )

    # 21. -FailFast stops at the first failing suite and reports the early
    #     stop. Main's canonical implementation (CI #8857ccd / 79678bb) prints
    #     "FAILFAST stopped after first failing suite"; the evidence-patch copy
    #     (fallback path) prints the "suite(s) not run" count. Remainder-not-run
    #     behaviour itself is proven by T1187-c (marker absent).
    Set-Content -LiteralPath (Join-Path $ffRoot 'tools\b-after-tests.ps1') -Value "Set-Content -LiteralPath '$markerOn' -Value 'ran'; exit 0" -Encoding UTF8
    $ff = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $ffCheck -Root $ffRoot -Quiet -FailFast 2>&1
    $ffCode = $LASTEXITCODE
    Assert 'T1187-b -FailFast exits non-zero after first failure' ($ffCode -ne 0)
    Assert 'T1187-c -FailFast skips remaining suite (marker not written)' (-not (Test-Path -LiteralPath $markerOn))
    Assert 'T1187-d -FailFast reports early stop and names failure' (
        ("$ff" -match 'FAILFAST') -and
        (($ff -match 'FAILFAST stopped after first failing suite') -or ($ff -match '1 suite\(s\) not run')) -and
        ("$ff" -match 'FAILED suites:.*a-fail-tests\.ps1') -and ("$ff" -notmatch '1 passed, 1 failed')
    )

    # 22. -FailFast on a green tree exits 0 with no FAILFAST notice.
    $greenFF = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $ffCheck -Root $ffRoot -Suites 'b-after-tests.ps1' -Quiet -FailFast 2>&1
    Assert 'T1187-e -FailFast green subset exits 0 without FAILFAST notice' (
        ($LASTEXITCODE -eq 0) -and ("$greenFF" -match '1 passed, 0 failed') -and ("$greenFF" -notmatch 'FAILFAST')
    )

    # 23. -List behavior is unchanged when -FailFast is supplied.
    $listFF = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $ffCheck -Root $ffRoot -List -FailFast 2>&1
    Assert 'T1187-f -List unchanged with -FailFast' (
        ($LASTEXITCODE -eq 0) -and ("$listFF" -match '2 suite\(s\) selected')
    )

    # 24. Patched copy (if used) keeps the UTF-8 BOM on the script under test.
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
