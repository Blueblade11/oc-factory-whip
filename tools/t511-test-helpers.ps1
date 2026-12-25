#Requires -Version 7.0
# Shared hermetic test helpers for the T511 phase-1 context-reduction tools.
# Dot-source from tools/*-tests.ps1; no network, no live .harness state.

$script:T511Pass = 0
$script:T511Fail = 0
$script:T511Failures = @()

function New-T511TempDir {
    param([string]$Name = 't511')
    $p = Join-Path $env:TEMP ("{0}-{1}-{2}" -f $Name, $PID, [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    return $p
}

function Invoke-T511Script {
    param([string]$Script, [string[]]$ScriptArgs = @())
    $exe = (Get-Process -Id $PID).Path
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script) + $ScriptArgs
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = (& $exe @all 2>$null | Out-String) }
    finally { $ErrorActionPreference = $oldEap }
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $out }
}

function Assert-T511 {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        $script:T511Pass++
        Write-Host "PASS  $Name"
    }
    else {
        $script:T511Fail++
        $script:T511Failures += $Name
        Write-Host "FAIL  $Name$(if ($Detail) { " - $Detail" })"
    }
}

function Finish-T511Suite {
    Write-Host "Results: $($script:T511Pass) passed, $($script:T511Fail) failed"
    if ($script:T511Fail -gt 0) { exit 1 }
    exit 0
}
