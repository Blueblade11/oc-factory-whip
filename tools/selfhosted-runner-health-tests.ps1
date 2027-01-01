#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/selfhosted-runner-health.ps1 (T1144 / #1207).

.DESCRIPTION
    Exercises the read-only WSL2 self-hosted runner health check through its
    -SnapshotPath fixture hook. No live probes: no CIM, WSL, gh or network
    access. Proves fail-closed behaviour for low RAM, missing non-Docker WSL2
    distro, WSL default version != 2, no registered runner, offline runner and
    missing expected labels, plus the GO path.

    Exit code 0 = all pass, 1 = at least one failure, 2 = usage/IO error.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$tool = Join-Path $scriptDir 'selfhosted-runner-health.ps1'
if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) {
    Write-Host "selfhosted-runner-health-tests: missing $tool"
    exit 2
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function New-Snapshot {
    param(
        [int]$Cpu = 28,
        [double]$RamPct = 30.0,
        [double]$DiskGB = 305.0,
        [int]$WslVer = 2,
        [object[]]$Distros = @(
            [pscustomobject]@{ name = 'docker-desktop'; state = 'Stopped'; version = 2 },
            [pscustomobject]@{ name = 'Ubuntu-24.04'; state = 'Running'; version = 2 }
        ),
        [object[]]$Runners = @(
            [pscustomobject]@{ name = 'wsl2-ubuntu-01'; status = 'online'; labels = @('self-hosted', 'Linux', 'X64', 'wsl2') }
        )
    )
    return [pscustomobject]@{
        host    = [pscustomobject]@{ logicalProcessors = $Cpu; freeRamPct = $RamPct; freeDiskGB = $DiskGB }
        wsl     = [pscustomobject]@{ defaultVersion = $WslVer; distros = @($Distros) }
        runners = [pscustomobject]@{ totalCount = @($Runners).Count; runners = @($Runners) }
    }
}

function Invoke-Health {
    param([psobject]$Snapshot, [string[]]$Extra = @())
    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("selfhosted-health-{0}.json" -f [guid]::NewGuid().ToString('N'))
    try {
        $Snapshot | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $tmp -Encoding utf8
        $pwshExe = (Get-Process -Id $PID).Path
        if ([string]::IsNullOrWhiteSpace($pwshExe)) { $pwshExe = 'pwsh' }
        $raw = & $pwshExe -NoProfile -File $tool -SnapshotPath $tmp -Json @Extra 2>&1 | Out-String
        $code = $LASTEXITCODE
        $obj = $null
        if ($raw.Trim().StartsWith('{')) { $obj = $raw | ConvertFrom-Json }
        return [pscustomobject]@{ code = $code; obj = $obj; raw = $raw }
    }
    finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force }
    }
}

function Get-Check {
    param([psobject]$Result, [string]$Id)
    if ($null -eq $Result.obj) { return $null }
    return @($Result.obj.checks | Where-Object { $_.id -eq $Id })[0]
}

try {
    $ok = Invoke-Health -Snapshot (New-Snapshot)
    Assert 'healthy snapshot -> exit 0' ($ok.code -eq 0) "code=$($ok.code) raw=$($ok.raw)"
    Assert 'healthy snapshot -> verdict GO' ($null -ne $ok.obj -and $ok.obj.verdict -eq 'GO')
    Assert 'healthy snapshot -> all 6 checks present' ($null -ne $ok.obj -and @($ok.obj.checks).Count -eq 6)

    $lowRam = Invoke-Health -Snapshot (New-Snapshot -RamPct 10.0)
    Assert 'low RAM -> exit 1' ($lowRam.code -eq 1) "code=$($lowRam.code)"
    Assert 'low RAM -> host_ram fails' ($null -ne (Get-Check $lowRam 'host_ram') -and -not (Get-Check $lowRam 'host_ram').ok)
    Assert 'low RAM -> verdict NO-GO' ($null -ne $lowRam.obj -and $lowRam.obj.verdict -eq 'NO-GO')

    $noDistro = Invoke-Health -Snapshot (New-Snapshot -Distros @(
            [pscustomobject]@{ name = 'docker-desktop'; state = 'Stopped'; version = 2 }
        ))
    Assert 'docker-desktop only -> exit 1' ($noDistro.code -eq 1)
    Assert 'docker-desktop only -> wsl_distro fails' ($null -ne (Get-Check $noDistro 'wsl_distro') -and -not (Get-Check $noDistro 'wsl_distro').ok)

    $v1 = Invoke-Health -Snapshot (New-Snapshot -WslVer 1)
    Assert 'WSL default version 1 -> wsl_version fails' ($null -ne (Get-Check $v1 'wsl_version') -and -not (Get-Check $v1 'wsl_version').ok)

    $v1Distro = Invoke-Health -Snapshot (New-Snapshot -Distros @(
            [pscustomobject]@{ name = 'Ubuntu-24.04'; state = 'Stopped'; version = 1 }
        ))
    Assert 'WSL1 distro only -> wsl_distro fails' ($null -ne (Get-Check $v1Distro 'wsl_distro') -and -not (Get-Check $v1Distro 'wsl_distro').ok)

    $noRunner = Invoke-Health -Snapshot (New-Snapshot -Runners @())
    Assert 'no registered runner -> exit 1' ($noRunner.code -eq 1)
    Assert 'no registered runner -> runner_registered fails' ($null -ne (Get-Check $noRunner 'runner_registered') -and -not (Get-Check $noRunner 'runner_registered').ok)

    $offline = Invoke-Health -Snapshot (New-Snapshot -Runners @(
            [pscustomobject]@{ name = 'wsl2-ubuntu-01'; status = 'offline'; labels = @('self-hosted', 'Linux', 'X64', 'wsl2') }
        ))
    Assert 'offline runner -> runner_registered fails' ($null -ne (Get-Check $offline 'runner_registered') -and -not (Get-Check $offline 'runner_registered').ok)

    $noLabel = Invoke-Health -Snapshot (New-Snapshot -Runners @(
            [pscustomobject]@{ name = 'win-runner-01'; status = 'online'; labels = @('self-hosted', 'Windows', 'X64') }
        ))
    Assert 'missing wsl2 label -> runner_registered fails' ($null -ne (Get-Check $noLabel 'runner_registered') -and -not (Get-Check $noLabel 'runner_registered').ok)

    $labelObjs = Invoke-Health -Snapshot (New-Snapshot -Runners @(
            [pscustomobject]@{ name = 'wsl2-ubuntu-01'; status = 'online'; labels = @(
                    [pscustomobject]@{ name = 'self-hosted' },
                    [pscustomobject]@{ name = 'wsl2' }
                )
            }
        ))
    Assert 'API label objects accepted -> exit 0' ($labelObjs.code -eq 0) "code=$($labelObjs.code) raw=$($labelObjs.raw)"

    $lowDisk = Invoke-Health -Snapshot (New-Snapshot -DiskGB 5.0)
    Assert 'low disk -> host_disk fails' ($null -ne (Get-Check $lowDisk 'host_disk') -and -not (Get-Check $lowDisk 'host_disk').ok)

    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $missing = & (Get-Process -Id $PID).Path -NoProfile -File $tool -SnapshotPath (Join-Path ([System.IO.Path]::GetTempPath()) 'definitely-not-a-real-snapshot-1207.json') -Json 2>&1 | Out-String
    $missingCode = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    Assert 'missing snapshot -> exit 2' ($missingCode -eq 2) "code=$missingCode"
}
catch {
    Write-Host "selfhosted-runner-health-tests: FAILED $_" -ForegroundColor Red
    exit 1
}

Write-Host ("selfhosted-runner-health-tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
