#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic test for T1397/#1410 check.ps1 suite env sandbox.

.DESCRIPTION
    Proves that check.ps1 runs suites with USERPROFILE and HOME pointed at a
    per-run temp sandbox dir (not the real user profile), and restores them
    after the run. Zero-token, no network, no inference.

    The test creates a throwaway repo with a fake suite that records the env
    it observes, then runs check.ps1 against it.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0
$script:Roots = @()

function Assert([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if ($Condition) { $script:Pass++; Write-Host "PASS  $Name" }
    else { $script:Fail++; Write-Host "FAIL  $Name"; if ($Detail) { Write-Host "      $Detail" } }
}

$check = Join-Path $PSScriptRoot 'check.ps1'
if (-not (Test-Path -LiteralPath $check -PathType Leaf)) { Write-Host 'check.ps1 not found'; exit 2 }
$hostExe = (Get-Process -Id $PID).Path

$root = Join-Path ([IO.Path]::GetTempPath()) ('check-sandbox-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $root -Force | Out-Null
$script:Roots += $root

try {
    $origUP = $env:USERPROFILE
    $origHome = $env:HOME
    $probeOut = Join-Path $root 'probe.json'

    # Create a minimal fake suite that records the env it sees.
    $suitePath = Join-Path $root 'probe-tests.ps1'
    @"
`$obj = [pscustomobject]@{
    userProfile = `$env:USERPROFILE
    home        = `$env:HOME
    pid         = `$PID
}
(`$obj | ConvertTo-Json -Compress) | Set-Content -LiteralPath '$($probeOut.Replace("'","''"))' -Encoding utf8
Write-Host 'probe-tests: 1 passed, 0 failed'
exit 0
"@ | Set-Content -LiteralPath $suitePath -Encoding utf8

    # Run check.ps1 against the temp root selecting only our probe suite.
    $out = @(& $hostExe -NoProfile -ExecutionPolicy Bypass -File $check -Root $root -Suites 'probe-tests.ps1' 2>&1)
    $code = $LASTEXITCODE
    $outText = ($out | ForEach-Object { [string]$_ }) -join "`n"

    Assert 'A1 check.ps1 exited 0' ($code -eq 0) "exit=$code out=$outText"
    Assert 'A2 probe output exists' (Test-Path -LiteralPath $probeOut) "out=$outText"

    if (Test-Path -LiteralPath $probeOut) {
        $probe = Get-Content -LiteralPath $probeOut -Raw | ConvertFrom-Json
        $seenUP = [string]$probe.userProfile
        $seenHome = [string]$probe.home

        Assert 'B1 suite saw sandboxed USERPROFILE (not original)' ($seenUP -ne $origUP) "seen=$seenUP orig=$origUP"
        Assert 'B2 suite saw sandboxed HOME (not original)' ($seenHome -ne $origHome) "seen=$seenHome orig=$origHome"
        Assert 'B3 sandbox USERPROFILE was under temp' ($seenUP -like '*oc-check-home-*') "seen=$seenUP"
        Assert 'B4 sandbox HOME matched USERPROFILE' ($seenHome -eq $seenUP) "home=$seenHome up=$seenUP"
        Assert 'B5 sandbox dir name indicates check sandbox' ($seenUP -match 'oc-check-home-') "seen=$seenUP"
    }

    # After check.ps1 returned, the parent env must be restored.
    Assert 'C1 parent USERPROFILE restored after run' ($env:USERPROFILE -eq $origUP) "now=$env:USERPROFILE orig=$origUP"
    Assert 'C2 parent HOME restored after run' ($env:HOME -eq $origHome) "now=$env:HOME orig=$origHome"

    # The sandbox dir should have been cleaned up by check.ps1.
    # (probe.json is in $root, not in sandbox; sandbox was under TEMP with oc-check-home-* name)
    $sandboxLeak = @(Get-ChildItem -Path ([IO.Path]::GetTempPath()) -Directory -Filter 'oc-check-home-*' -ErrorAction SilentlyContinue)
    # There may be none from this run; allow other unrelated ones not to fail the test, but our probe should not have created one.
    # Stronger check: the seen sandbox path should not exist anymore.
    if (Test-Path -LiteralPath $probeOut) {
        $probe2 = Get-Content -LiteralPath $probeOut -Raw | ConvertFrom-Json
        $seenUP2 = [string]$probe2.userProfile
        if ($seenUP2) {
            Assert 'D1 sandbox dir cleaned up' (-not (Test-Path -LiteralPath $seenUP2)) "sandbox still exists: $seenUP2"
        }
    }

    Write-Host ""
    Write-Host "check-env-sandbox-tests: $script:Pass passed, $script:Fail failed"
}
finally {
    $env:USERPROFILE = $origUP
    $env:HOME = $origHome
    foreach ($r in @($script:Roots)) {
        if (Test-Path -LiteralPath $r) { Remove-Item -LiteralPath $r -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

if ($script:Fail -gt 0) { exit 1 }
exit 0
