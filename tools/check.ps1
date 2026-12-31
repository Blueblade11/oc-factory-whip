# tools/check.ps1 - the single repository check script (issue #211 / T099).
#
# Purpose: one script that both the harness verify process and CI call. It
# auto-discovers every self-test suite in the tree and runs each in a child
# process of the SAME PowerShell edition that invoked this script, so it works
# under both Windows PowerShell 5.1 and PowerShell 7. Any suite failure (or a
# suite host that cannot start) makes the whole script exit non-zero.
#
# Modes:
#   (default)               discover and run every *-tests.ps1 suite under -Root
#   -ChangedFiles <paths>   map changed files to their matching *-tests.ps1 suites
#                           (path list, comma-separated, or a file containing one
#                           path per line). Unknown .ps1 changes fall back to the
#                           full discovered set (fail closed).
#   -Suites <names>         run only the named suites (paths or bare names).
#   -List                   print the selected suites and exit.
#   -FailFast               stop after the first failing suite (default OFF for
#                           full local runs; CI targeted_tool_tests enables it).
#   -SuiteTimeoutSec <n>    per-suite wall-clock cap in seconds (0 = unlimited,
#                           default). A timed-out suite fails closed (exit code
#                           124) and counts as a failure.
#
# Preflight (deterministic, read-only, fails closed before any suite runs):
#   defender-forbidden-op-guard (always), then deployed-tools-drift-check
#   (T1112 / #1088, D-240) only when a deployed tools directory is configured:
#   -DeployedToolsDir <dir> or DEPLOYED_TOOLS_DIR / OPENCODE_DEPLOYED_TOOLS_DIR.
#   When no deployed directory is configured the drift preflight is skipped
#   explicitly (no host path is assumed).
#
# Usage:  pwsh -NoProfile -File tools/check.ps1 [-Root <repo>] [-ChangedFiles <paths|file>] [-Suites <names>] [-DeployedToolsDir <dir>] [-List] [-Quiet] [-FailFast] [-SuiteTimeoutSec <n>]
# Exit:   0 = all selected suites passed (or none selected in changed mode);
#         1 = any failure, no suites found in full-discovery mode, or bad root.

[CmdletBinding()]
param(
    [string]$Root = '',
    [string[]]$ChangedFiles = @(),
    [string]$ChangedFilesPath = '',
    [string[]]$Suites = @(),
    [string]$DeployedToolsDir = '',
    [switch]$List,
    [switch]$Quiet,
    [switch]$FailFast,
    [int]$SuiteTimeoutSec = 0
)

$ErrorActionPreference = 'Stop'

if (-not $Root) {
    $Root = Split-Path -Parent $PSScriptRoot
}
if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    Write-Host "check: root not found: $Root"
    exit 1
}
$Root = (Resolve-Path -LiteralPath $Root).Path

# Quarantined suites (#703 / T537): pre-existing broken or env-dependent on bare runners.
# Class A (broken on origin/main at issue time): fixed/confirmed passing on current main
#   and REMOVED from quarantine in this PR (re-enabled):
#   - tests/docs/worker-model-allocation-doc-tests.ps1 (doc-section locator + wording drift)
#   - tools/async-dispatch-invariants-tests.ps1 (stale location-specific assertions; contract now in async-orchestration.md)
#   - tools/dispatch-telemetry-tests.ps1 (passes on current main)
#   - tools/project-policy-guard-tests.ps1 (C2 narrowed to project-specific rule/binary; global AGENTS now carries generic overlay pointer)
#   - tools/turbo-state-hygiene-tests.ps1 (passes on current main)
#   - tools/worker-dispatch-retry-tests.ps1 (passes on current main)
#   - tools/worker-model-allocation-tests.ps1 (passes on current main)
#   - tools/worker-model-availability-probe-tests.ps1 (passes on current main)
#   - tools/worker-rate-limit-check-tests.ps1 (passes on current main)
# Class B (proved hermetic on bare runner in #726 / T553):
$script:QuarantinedSuites = @()
function Get-CheckSuites {
    param([string]$Base)
    $found = @()
    $engineSuite = Join-Path $Base 'orchestration\harness\harness-tests.ps1'
    if (Test-Path -LiteralPath $engineSuite -PathType Leaf) { $found += $engineSuite }
    foreach ($dir in @('tools', 'tests', 'skills')) {
        $scanDir = Join-Path $Base $dir
        if (Test-Path -LiteralPath $scanDir -PathType Container) {
            Get-ChildItem -LiteralPath $scanDir -Recurse -File -Filter '*-tests.ps1' -ErrorAction SilentlyContinue |
                ForEach-Object { $found += $_.FullName }
        }
    }
    return @($found | Sort-Object -Unique)
}

function Resolve-SuitePath {
    param([string]$Base, [string]$Name)
    if ([System.IO.Path]::IsPathRooted($Name)) { return $Name }
    $candidate = Join-Path $Base $Name
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return (Resolve-Path -LiteralPath $candidate).Path }
    $all = @(Get-CheckSuites -Base $Base)
    $match = @($all | Where-Object { [System.IO.Path]::GetFileName($_) -ieq $Name }) | Select-Object -First 1
    if ($match) { return $match }
    return $candidate
}

function Test-SuiteRequiresPs7 {
    param([string]$Path)
    try { $lines = @(Get-Content -LiteralPath $Path -TotalCount 8 -ErrorAction Stop) } catch { return $false }
    foreach ($line in $lines) { if ($line -match '#Requires\s+-Version\s+7') { return $true } }
    return $false
}

function Get-SuiteHost {
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $cmd = Get-Command 'pwsh' -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
        $cmd = Get-Command 'pwsh.exe' -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    } else {
        $winPs = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (Test-Path -LiteralPath $winPs) { return $winPs }
    }
    $cmd = Get-Command 'powershell.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return ''
}

function ConvertTo-ProcessArg {
    param([string]$Arg)
    if ($null -eq $Arg -or $Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Invoke-SuiteTimed {
    param([string]$Exe, [string]$SuitePath, [int]$TimeoutSec)
    $outFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    $argLine = (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $SuitePath) | ForEach-Object { ConvertTo-ProcessArg $_ }) -join ' '
    $proc = $null
    $timedOut = $false
    $code = 1
    $lines = @()
    try {
        $proc = Start-Process -FilePath $Exe -ArgumentList $argLine -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        if ($TimeoutSec -gt 0) {
            if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
                $timedOut = $true
                try { $proc.Kill($true) } catch { try { $proc.Kill() } catch { } }
                try { [void]$proc.WaitForExit(5000) } catch { }
            }
        }
        if (-not $timedOut) {
            $proc.WaitForExit()
            $code = [int]$proc.ExitCode
        } else {
            $code = 124
        }
        foreach ($f in @($outFile, $errFile)) {
            if (Test-Path -LiteralPath $f) {
                $raw = @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue)
                if ($raw.Count -gt 0) { $lines += $raw }
            }
        }
    } finally {
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
    return [pscustomobject]@{ ExitCode = $code; Output = @($lines); TimedOut = $timedOut }
}

function Get-ChangedPathList {
    param([string[]]$Paths, [string]$PathFile)
    $out = @()
    $candidates = @($Paths)
    if ($PathFile) { $candidates += $PathFile }
    foreach ($item in $candidates) {
        if ([string]::IsNullOrWhiteSpace($item)) { continue }
        $isPathFile = $false
        if ($PathFile -and $item -eq $PathFile -and (Test-Path -LiteralPath $item -PathType Leaf)) { $isPathFile = $true }
        elseif (Test-Path -LiteralPath $item -PathType Leaf) {
            $ext = [System.IO.Path]::GetExtension($item).ToLowerInvariant()
            if ($ext -in @('.txt', '.list')) { $isPathFile = $true }
        }
        if ($isPathFile) {
            $out += @(Get-Content -LiteralPath $item | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        } else {
            $out += $item
        }
    }
    $split = @()
    foreach ($o in $out) {
        foreach ($part in ($o -split ',')) {
            $t = $part.Trim()
            if ($t) { $split += $t }
        }
    }
    return @($split | Select-Object -Unique)
}

function Map-ChangedFilesToSuites {
    param([string]$Base, [string[]]$Changed)
    $mapped = @()
    $unknownPs1 = $false
    foreach ($raw in $Changed) {
        $p = $raw.Trim() -replace '\\', '/'
        while ($p.StartsWith('./')) { $p = $p.Substring(2) }
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        if ($p -like '*-tests.ps1') {
            $full = Join-Path $Base $p
            if (Test-Path -LiteralPath $full -PathType Leaf) { $mapped += (Resolve-Path -LiteralPath $full).Path }
            continue
        }
        if (-not $p.ToLowerInvariant().EndsWith('.ps1')) { continue }
        $dir = Split-Path -Parent $p
        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($p)
        $testRel = if ($dir) { Join-Path $dir ($baseName + '-tests.ps1') } else { ($baseName + '-tests.ps1') }
        $testFull = Join-Path $Base $testRel
        if (Test-Path -LiteralPath $testFull -PathType Leaf) {
            $mapped += (Resolve-Path -LiteralPath $testFull).Path
        } else {
            $unknownPs1 = $true
        }
    }
    return @{ Suites = @($mapped | Sort-Object -Unique); UnknownPs1 = $unknownPs1 }
}

$mode = 'all'
$selectedSuites = @()
$fullFallback = $false

if ($Suites.Count -gt 0) {
    $mode = 'suites'
    foreach ($s in $Suites) { $selectedSuites += (Resolve-SuitePath -Base $Root -Name $s) }
    $selectedSuites = @($selectedSuites | Sort-Object -Unique)
} elseif ($ChangedFiles.Count -gt 0 -or $ChangedFilesPath) {
    $mode = 'changed'
    $changed = @(Get-ChangedPathList -Paths $ChangedFiles -PathFile $ChangedFilesPath)
    $map = Map-ChangedFilesToSuites -Base $Root -Changed $changed
    if ($map.UnknownPs1) {
        $fullFallback = $true
        $selectedSuites = @(Get-CheckSuites -Base $Root)
    } else {
        $selectedSuites = @($map.Suites)
    }
} else {
    $selectedSuites = @(Get-CheckSuites -Base $Root)
}

if ($List) {
    foreach ($s in $selectedSuites) { Write-Host ($s.Substring($Root.Length).TrimStart('\', '/')) }
    Write-Host "check: $($selectedSuites.Count) suite(s) selected"
    exit 0
}

if ($mode -eq 'all' -and $selectedSuites.Count -eq 0) {
    Write-Host 'check: FAIL - no test suites discovered'
    exit 1
}

# Apply quarantine (#703).
$filtered = @()
foreach ($s in $selectedSuites) {
    $rel = ($s.Substring($Root.Length).TrimStart('\', '/')) -replace '\\','/'
    if ($script:QuarantinedSuites -contains $rel) {
        Write-Host "QUARANTINED (#703): $rel - reason: see issue #703 / T537"
    } else { $filtered += $s }
}
$selectedSuites = @($filtered)

$hostExe = Get-SuiteHost
if (-not $hostExe) {
    Write-Host 'check: FAIL - no PowerShell host available to run suites'
    exit 1
}

# Preflight: deterministic AST forbidden-op guard (T1111 / #1087).
# Fail closed before running suites when a script contains a forbidden
# Defender stop/disable/reconfigure operation (D-239).
$forbiddenGuard = Join-Path $PSScriptRoot 'defender-forbidden-op-guard.ps1'
if (-not (Test-Path -LiteralPath $forbiddenGuard -PathType Leaf)) {
    Write-Host "check: FAIL preflight guard missing: $forbiddenGuard"
    exit 1
}
if (-not $Quiet) { Write-Host 'check: preflight defender-forbidden-op-guard' }
$preflightOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $forbiddenGuard -RepoRoot $Root 2>&1
$preflightCode = $LASTEXITCODE
if ($preflightCode -ne 0) {
    Write-Host "check: FAIL preflight defender-forbidden-op-guard (exit $preflightCode)"
    @($preflightOut | Where-Object { $_ } | Select-Object -Last 20) | ForEach-Object { Write-Host "    $_" }
    exit 1
}

# Preflight: deployed-tools drift guard (T1112 / #1088, D-240).
# Deterministic, read-only. Runs only when a deployed tools directory is
# configured via -DeployedToolsDir or the DEPLOYED_TOOLS_DIR /
# OPENCODE_DEPLOYED_TOOLS_DIR environment variables; otherwise it is skipped
# explicitly (no host path is assumed). When configured, any non-zero checker
# exit fails closed: 1 = drift (missing-in-deployed / hash-drift), 2 = usage/IO.
$driftDir = $DeployedToolsDir
if ([string]::IsNullOrWhiteSpace($driftDir)) {
    $driftDir = [Environment]::GetEnvironmentVariable('DEPLOYED_TOOLS_DIR')
    if ([string]::IsNullOrWhiteSpace($driftDir)) {
        $driftDir = [Environment]::GetEnvironmentVariable('OPENCODE_DEPLOYED_TOOLS_DIR')
    }
}
if ([string]::IsNullOrWhiteSpace($driftDir)) {
    if (-not $Quiet) { Write-Host 'check: preflight deployed-tools-drift skipped (DEPLOYED_TOOLS_DIR unset)' }
}
else {
    $driftChecker = Join-Path $PSScriptRoot 'deployed-tools-drift-check.ps1'
    if (-not (Test-Path -LiteralPath $driftChecker -PathType Leaf)) {
        Write-Host "check: FAIL preflight deployed-tools-drift checker missing: $driftChecker"
        exit 1
    }
    if (-not $Quiet) { Write-Host 'check: preflight deployed-tools-drift' }
    $driftOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $driftChecker -RepoRoot $Root -DeployedToolsDir $driftDir -VerifyHashes 2>&1
    $driftCode = $LASTEXITCODE
    if ($driftCode -ne 0) {
        Write-Host "check: FAIL preflight deployed-tools-drift (exit $driftCode)"
        @($driftOut | Where-Object { $_ } | Select-Object -Last 20) | ForEach-Object { Write-Host "    $_" }
        exit 1
    }
    if (-not $Quiet) {
        $driftSummary = @($driftOut | Where-Object { $_ -match '^SUMMARY ' } | Select-Object -Last 1)
        if ($driftSummary.Count -gt 0) { Write-Host "  OK  $($driftSummary[0])" }
        else { Write-Host '  OK  deployed-tools-drift clean' }
    }
}

$passed = 0
$failed = 0
$skipped = 0
$failedNames = @()
$stoppedEarly = $false

foreach ($suite in $selectedSuites) {
    $rel = $suite.Substring($Root.Length).TrimStart('\', '/')
    if (Test-SuiteRequiresPs7 -Path $suite -and $PSVersionTable.PSEdition -ne 'Core') {
        $skipped++
        Write-Host "check: SKIP (PS7-only) $rel" 
        continue
    }
    if (-not $Quiet) { Write-Host "check: running $rel" }
    $timedOut = $false
    if ($SuiteTimeoutSec -gt 0) {
        $res = Invoke-SuiteTimed -Exe $hostExe -SuitePath $suite -TimeoutSec $SuiteTimeoutSec
        $output = @($res.Output)
        $code = [int]$res.ExitCode
        $timedOut = [bool]$res.TimedOut
    } else {
        $output = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $suite 2>&1
        $code = $LASTEXITCODE
    }
    if ($code -eq 0 -and -not $timedOut) {
        $passed++
        if (-not $Quiet) {
            $tail = @($output | Where-Object { $_ } | Select-Object -Last 2)
            if ($tail.Count -gt 0) { Write-Host "  OK  $($tail -join ' | ')" }
        }
    } else {
        $failed++
        $failedNames += $rel
        if ($timedOut) { Write-Host "  FAIL $rel (timeout after $SuiteTimeoutSec s)" }
        else { Write-Host "  FAIL $rel (exit $code)" }
        @($output | Where-Object { $_ } | Select-Object -Last 20) | ForEach-Object { Write-Host "    $_" }
        if ($FailFast) { $stoppedEarly = $true; break }
    }
}

Write-Host "check: $passed passed, $failed failed, $skipped skipped ($($selectedSuites.Count) suites)"
if ($stoppedEarly) { Write-Host 'check: FAILFAST stopped after first failing suite' }
if ($failed -gt 0) {
    Write-Host "check: FAILED suites: $($failedNames -join ', ')"
    exit 1
}
exit 0
