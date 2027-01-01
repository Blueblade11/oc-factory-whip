#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic, read-only health check for a candidate WSL2 self-hosted
    GitHub Actions runner on this host (T1144 / #1207). Nothing is installed,
    registered, started, stopped or modified.

.DESCRIPTION
    Evaluates four fail-closed preconditions before a self-hosted runner may be
    used (see .harness/evidence/self-hosted-ci-evaluation/REPORT.md):
      - host_cpu:     at least 4 logical processors visible;
      - host_ram:     free RAM percent >= -MinFreeRamPct (default 20);
      - host_disk:    free space on the runner drive (C:) >= -MinFreeDiskGB
                      (default 20);
      - wsl_version:  WSL default version is 2;
      - wsl_distro:   at least one non-Docker WSL2 distro is installed
                      (docker-desktop alone is not a CI runner distro);
      - runner_*:     at least one online registered repository runner carries
                      all expected labels (default self-hosted + wsl2).

    Live probes are read-only: CIM host metrics, Get-PSDrive, `wsl --status` /
    `wsl -l -v`, and `gh api repos/<owner>/<repo>/actions/runners` (GET only).
    `-SnapshotPath <json>` bypasses all live probes for hermetic testing.

    Exit codes: 0 = GO (all checks pass), 1 = NO-GO (at least one check failed),
                2 = usage / IO error.
#>
[CmdletBinding()]
param(
    [string]$SnapshotPath = '',
    [string]$Repo = 'Blueblade11/oc-factory-whip',
    [string]$Drive = 'C',
    [string[]]$ExpectedLabels = @('self-hosted', 'wsl2'),
    [int]$MinFreeRamPct = 20,
    [int]$MinFreeDiskGB = 20,
    [switch]$Json
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function New-Check {
    param([string]$Id, [bool]$Ok, [string]$Detail)
    return [pscustomobject]@{ id = $Id; ok = $Ok; detail = $Detail }
}

function Get-HealthReport {
    param(
        [psobject]$Snapshot,
        [string[]]$Labels = @('self-hosted', 'wsl2'),
        [int]$RamPct = 20,
        [int]$DiskGB = 20
    )
    $checks = New-Object System.Collections.ArrayList

    $cpu = 0
    if ($Snapshot.PSObject.Properties.Name -contains 'host' -and $null -ne $Snapshot.host) {
        if ($Snapshot.host.PSObject.Properties.Name -contains 'logicalProcessors') {
            $cpu = [int]$Snapshot.host.logicalProcessors
        }
    }
    $null = $checks.Add((New-Check 'host_cpu' ($cpu -ge 4) "logicalProcessors=$cpu (min 4)"))

    $ram = 0.0
    if ($Snapshot.PSObject.Properties.Name -contains 'host' -and $null -ne $Snapshot.host) {
        if ($Snapshot.host.PSObject.Properties.Name -contains 'freeRamPct') {
            $ram = [double]$Snapshot.host.freeRamPct
        }
    }
    $null = $checks.Add((New-Check 'host_ram' ($ram -ge $RamPct) ("freeRamPct={0:N1} (min {1})" -f $ram, $RamPct)))

    $disk = 0.0
    if ($Snapshot.PSObject.Properties.Name -contains 'host' -and $null -ne $Snapshot.host) {
        if ($Snapshot.host.PSObject.Properties.Name -contains 'freeDiskGB') {
            $disk = [double]$Snapshot.host.freeDiskGB
        }
    }
    $null = $checks.Add((New-Check 'host_disk' ($disk -ge $DiskGB) ("freeDiskGB={0:N1} (min {1})" -f $disk, $DiskGB)))

    $wslVer = 0
    $distros = @()
    if ($Snapshot.PSObject.Properties.Name -contains 'wsl' -and $null -ne $Snapshot.wsl) {
        if ($Snapshot.wsl.PSObject.Properties.Name -contains 'defaultVersion' -and $null -ne $Snapshot.wsl.defaultVersion) {
            $wslVer = [int]$Snapshot.wsl.defaultVersion
        }
        if ($Snapshot.wsl.PSObject.Properties.Name -contains 'distros' -and $null -ne $Snapshot.wsl.distros) {
            $distros = @($Snapshot.wsl.distros)
        }
    }
    $null = $checks.Add((New-Check 'wsl_version' ($wslVer -eq 2) "defaultVersion=$wslVer (expected 2)"))

    $ciDistros = @($distros | Where-Object {
            $n = [string]$_.name
            ($n -notmatch '^docker-desktop(-data)?$') -and ([int]$_.version -eq 2)
        })
    $names = (@($distros | ForEach-Object { [string]$_.name }) -join ', ')
    $null = $checks.Add((New-Check 'wsl_distro' ($ciDistros.Count -ge 1) "wsl2_non_docker_distros=$($ciDistros.Count) [all: $names]"))

    $total = 0
    $runnerList = @()
    if ($Snapshot.PSObject.Properties.Name -contains 'runners' -and $null -ne $Snapshot.runners) {
        if ($Snapshot.runners.PSObject.Properties.Name -contains 'totalCount' -and $null -ne $Snapshot.runners.totalCount) {
            $total = [int]$Snapshot.runners.totalCount
        }
        if ($Snapshot.runners.PSObject.Properties.Name -contains 'runners' -and $null -ne $Snapshot.runners.runners) {
            $runnerList = @($Snapshot.runners.runners)
        }
    }
    $labelSet = @{}
    foreach ($l in @($Labels)) { if (-not [string]::IsNullOrWhiteSpace([string]$l)) { $labelSet[[string]$l.ToLowerInvariant()] = $true } }

    $matching = @()
    foreach ($r in $runnerList) {
        $rLabels = @()
        if ($r.PSObject.Properties.Name -contains 'labels' -and $null -ne $r.labels) {
            $rLabels = @($r.labels | ForEach-Object {
                    if ($_ -is [string]) { $_ } elseif ($_.PSObject.Properties.Name -contains 'name') { [string]$_.name } else { [string]$_ }
                })
        }
        $have = @{}
        foreach ($rl in $rLabels) { $have[$rl.ToLowerInvariant()] = $true }
        $missing = @()
        foreach ($k in $labelSet.Keys) { if (-not $have.ContainsKey($k)) { $missing += $k } }
        $online = ([string]$r.status -eq 'online')
        if ($online -and $missing.Count -eq 0) { $matching += [string]$r.name }
    }
    $null = $checks.Add((New-Check 'runner_registered' ($total -ge 1 -and $matching.Count -ge 1) "totalCount=$total onlineMatchingLabels=$($matching.Count) labels=$($Labels -join '+')"))

    $failed = @($checks | Where-Object { -not $_.ok })
    $ok = ($failed.Count -eq 0)
    return [pscustomobject]@{
        ok     = $ok
        verdict = $(if ($ok) { 'GO' } else { 'NO-GO' })
        checks = @($checks)
    }
}

function Get-LiveSnapshot {
    param([string]$Repository, [string]$DriveLetter)
    $hostInfo = [ordered]@{ logicalProcessors = [Environment]::ProcessorCount; freeRamPct = 0.0; freeDiskGB = 0.0 }
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
        $totalKb = [double]$os.TotalVisibleMemorySize
        if ($totalKb -gt 0) {
            $hostInfo.freeRamPct = [math]::Round((([double]$os.FreePhysicalMemory / $totalKb) * 100), 1)
        }
    }
    catch { Write-Verbose "host RAM probe failed: $_" }
    try {
        $drv = Get-PSDrive -Name $DriveLetter -ErrorAction Stop
        $hostInfo.freeDiskGB = [math]::Round(($drv.Free / 1GB), 1)
    }
    catch { Write-Verbose "disk probe failed: $_" }

    $wslInfo = [ordered]@{ defaultVersion = 0; distros = @() }
    try {
        $statusRaw = ((& wsl.exe --status 2>&1) | Out-String) -replace "`0", ''
        if ($statusRaw -match 'Default\s+Version:\s*(\d+)') { $wslInfo.defaultVersion = [int]$Matches[1] }
        $listRaw = ((& wsl.exe -l -v 2>&1) | Out-String) -replace "`0", ''
        $distros = @()
        foreach ($line in ($listRaw -split "`r?`n")) {
            $clean = $line.TrimStart(' ', '*')
            if ($clean -match '^(\S+)\s+(Running|Stopped|Installing|Uninstalling|Converting)\s+(\d+)\s*$') {
                $distros += [pscustomobject]@{ name = $Matches[1]; state = $Matches[2]; version = [int]$Matches[3] }
            }
        }
        $wslInfo.distros = @($distros)
    }
    catch { Write-Verbose "wsl probe failed: $_" }

    $runnerInfo = [ordered]@{ totalCount = 0; runners = @(); error = '' }
    try {
        $raw = (& gh api "repos/$Repository/actions/runners" 2>&1) | Out-String
        if ($LASTEXITCODE -eq 0 -and $raw.Trim().StartsWith('{')) {
            $parsed = $raw | ConvertFrom-Json
            $runnerInfo.totalCount = [int]$parsed.total_count
            $runnerInfo.runners = @($parsed.runners)
        }
        else {
            $runnerInfo.error = 'gh api read failed'
        }
    }
    catch { $runnerInfo.error = [string]$_.Exception.Message }

    return [pscustomobject]@{ host = [pscustomobject]$hostInfo; wsl = [pscustomobject]$wslInfo; runners = [pscustomobject]$runnerInfo }
}

try {
    if (-not [string]::IsNullOrWhiteSpace($SnapshotPath)) {
        if (-not (Test-Path -LiteralPath $SnapshotPath -PathType Leaf)) {
            [Console]::Error.WriteLine("selfhosted-runner-health: snapshot not found: $SnapshotPath")
            exit 2
        }
        $snapshot = Get-Content -LiteralPath $SnapshotPath -Raw | ConvertFrom-Json
    }
    else {
        $snapshot = Get-LiveSnapshot -Repository $Repo -DriveLetter $Drive
    }
    $report = Get-HealthReport -Snapshot $snapshot -Labels $ExpectedLabels -RamPct $MinFreeRamPct -DiskGB $MinFreeDiskGB
}
catch {
    [Console]::Error.WriteLine("selfhosted-runner-health: $_")
    exit 2
}

if ($Json) {
    $report | ConvertTo-Json -Depth 6
}
else {
    Write-Host ("selfhosted-runner-health: {0}" -f $report.verdict)
    foreach ($c in $report.checks) {
        Write-Host ("  [{0}] {1}: {2}" -f $(if ($c.ok) { 'PASS' } else { 'FAIL' }), $c.id, $c.detail)
    }
}
if ($report.ok) { exit 0 } else { exit 1 }
