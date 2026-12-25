# tools/check.ps1 - the single repository check script (issue #211 / T099).
#
# Purpose: one script that both the harness verify process and CI call. It
# auto-discovers every self-test suite in the tree and runs each in a child
# process of the SAME PowerShell edition that invoked this script, so it works
# under both Windows PowerShell 5.1 and PowerShell 7. Any suite failure (or a
# suite host that cannot start) makes the whole script exit non-zero.
#
# Design notes (per the #211 brief):
#   - Works from a fresh clone: no ignored files, caches or installed state are
#     needed; discovery is purely from files under -Root.
#   - Starts no services: this repo's suites are hermetic PowerShell tests that
#     create their own temp state. There is no service to launch here.
#   - Fake values: the suites use temp directories / fake values internally; no
#     real credential is read or required.
#   - Fast: linear in the number of suites; no network, no inference calls.
#
# Usage:  pwsh -NoProfile -File tools/check.ps1 [-Root <repo>] [-List] [-Quiet]
# Exit:   0 = all discovered suites passed; 1 = any failure or no suites found.

[CmdletBinding()]
param(
    [string]$Root = '',
    [switch]$List,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

if (-not $Root) {
    # tools/ lives directly under the repo root.
    $Root = Split-Path -Parent $PSScriptRoot
}
if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    Write-Host "check: root not found: $Root"
    exit 1
}
$Root = (Resolve-Path -LiteralPath $Root).Path

function Get-CheckSuites {
    param([string]$Base)

    $found = @()
    $engineSuite = Join-Path $Base 'orchestration\harness\harness-tests.ps1'
    if (Test-Path -LiteralPath $engineSuite -PathType Leaf) {
        $found += $engineSuite
    }
    foreach ($dir in @('tools', 'tests', 'skills')) {
        $scanDir = Join-Path $Base $dir
        if (Test-Path -LiteralPath $scanDir -PathType Container) {
            Get-ChildItem -LiteralPath $scanDir -Recurse -File -Filter '*-tests.ps1' -ErrorAction SilentlyContinue |
                ForEach-Object { $found += $_.FullName }
        }
    }
    return @($found | Sort-Object -Unique)
}

function Get-SuiteHost {
    # Run each suite under the same PowerShell edition as this script.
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

$suites = @(Get-CheckSuites -Base $Root)

if ($List) {
    foreach ($s in $suites) {
        Write-Host ($s.Substring($Root.Length).TrimStart('\', '/'))
    }
    Write-Host "check: $($suites.Count) suite(s) discovered"
    exit 0
}

if ($suites.Count -eq 0) {
    Write-Host 'check: FAIL - no test suites discovered'
    exit 1
}

$hostExe = Get-SuiteHost
if (-not $hostExe) {
    Write-Host 'check: FAIL - no PowerShell host available to run suites'
    exit 1
}

$passed = 0
$failed = 0
$failedNames = @()

foreach ($suite in $suites) {
    $rel = $suite.Substring($Root.Length).TrimStart('\', '/')
    if (-not $Quiet) { Write-Host "check: running $rel" }
    $output = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $suite 2>&1
    $code = $LASTEXITCODE
    if ($code -eq 0) {
        $passed++
        if (-not $Quiet) {
            $tail = @($output | Where-Object { $_ } | Select-Object -Last 2)
            if ($tail.Count -gt 0) { Write-Host "  OK  $($tail -join ' | ')" }
        }
    } else {
        $failed++
        $failedNames += $rel
        Write-Host "  FAIL $rel (exit $code)"
        @($output | Where-Object { $_ } | Select-Object -Last 20) | ForEach-Object { Write-Host "    $_" }
    }
}

Write-Host "check: $passed passed, $failed failed ($($suites.Count) suites)"
if ($failed -gt 0) {
    Write-Host "check: FAILED suites: $($failedNames -join ', ')"
    exit 1
}
exit 0
