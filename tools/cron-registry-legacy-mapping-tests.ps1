#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic guard for cron-registry legacyTaskName mappings (T1119 / #1118).

.DESCRIPTION
    config/cron-registry.json is the authoritative inventory for the
    other-machine migration (tools/migrate-scheduled-tasks-to-crons.ps1). That
    script maps each non-empty crons[].legacyTaskName back to its cron spec and
    reports the mapping count as Audit legacyTaskCount.

    Registry reconciliation (T1099 / #1075) dropped the
    worker-rate-limit-check mapping ("OpenCode Worker Rate-Limit Check" ->
    null), silently shrinking legacyTaskCount 7 -> 6. This suite pins the
    mapping and the count so the omission cannot land again.

    Checks are deterministic and zero-inference. The only external read is the
    read-only -Audit run of the migration script (T07), which is SKIPPED when
    the ScheduledTasks module (Get-ScheduledTask) is unavailable on the host.

    Coverage:
      T01 registry parses and exposes a non-empty crons array
      T02 exactly one worker-rate-limit-check entry exists
      T03 worker-rate-limit-check.legacyTaskName =
          "OpenCode Worker Rate-Limit Check"
      T04 non-empty legacyTaskName mapping count = 7
      T05 legacyTaskName values are unique (migrate hashtable cannot collapse)
      T06 guard self-check: real registry yields zero findings and a
          T1099-shaped fixture (mapping null, count 6) is rejected
      T07 migrate-scheduled-tasks-to-crons.ps1 -Audit reports legacyTaskCount 7
          and lists the worker legacy task (SKIP without ScheduledTasks)

    Exit code 0 = all pass (skips allowed), 1 = at least one failure.
#>
[CmdletBinding()]
param(
    [string]$Registry = ''
)

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = Split-Path -Parent $scriptDir
if (-not $Registry) { $Registry = Join-Path $repoRoot 'config/cron-registry.json' }

$ExpectedLegacyTaskName = 'OpenCode Worker Rate-Limit Check'
$ExpectedLegacyTaskCount = 7

$script:passed = 0
$script:failed = 0
$script:skipped = 0

function Assert-True {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:passed++; Write-Host "  PASS  $Name" }
    else { $script:failed++; Write-Host "  FAIL  $Name  $Detail" }
}

function Skip-Test {
    param([string]$Name, [string]$Reason)
    $script:skipped++; Write-Host "  SKIP  $Name  ($Reason)"
}

function Get-LegacyMappingFindings {
    param([object]$Doc)
    $findings = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Doc -or $null -eq $Doc.crons) {
        $findings.Add('registry has no crons array')
        return $findings
    }
    $crons = @($Doc.crons)
    if ($crons.Count -eq 0) {
        $findings.Add('registry has no crons array')
        return $findings
    }
    $worker = @($crons | Where-Object { $_.name -eq 'worker-rate-limit-check' })
    if ($worker.Count -ne 1) {
        $findings.Add("expected exactly one 'worker-rate-limit-check' cron entry, found $($worker.Count)")
    } elseif ([string]$worker[0].legacyTaskName -ne $ExpectedLegacyTaskName) {
        $findings.Add("worker-rate-limit-check.legacyTaskName is '$([string]$worker[0].legacyTaskName)', expected '$ExpectedLegacyTaskName' (T1119/#1118)")
    }
    $map = @{}
    foreach ($c in $crons) {
        $legacy = [string]$c.legacyTaskName
        if ([string]::IsNullOrWhiteSpace($legacy)) { continue }
        if ($map.ContainsKey($legacy)) {
            $findings.Add("duplicate legacyTaskName '$legacy' on cron '$($map[$legacy])' and '$([string]$c.name)'")
        } else {
            $map[$legacy] = [string]$c.name
        }
    }
    if ($map.Count -ne $ExpectedLegacyTaskCount) {
        $findings.Add("legacyTaskName mapping count is $($map.Count), expected $ExpectedLegacyTaskCount (T1119/#1118; migrate-scheduled-tasks-to-crons -Audit legacyTaskCount)")
    }
    return $findings
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('cron-legacy-mapping-tests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $work | Out-Null

try {
    # T01: parse the registry.
    $doc = $null
    $parseError = ''
    try {
        $doc = Get-Content -LiteralPath $Registry -Raw | ConvertFrom-Json
    } catch {
        $parseError = $_.Exception.Message
    }
    $parsed = ($null -ne $doc -and $null -ne $doc.crons -and @($doc.crons).Count -gt 0)
    Assert-True 'T01 registry parses with a non-empty crons array' $parsed $parseError
    if (-not $parsed) {
        Write-Host "cron-registry-legacy-mapping-tests: $($script:passed) passed, $($script:failed) failed, $($script:skipped) skipped"
        exit 1
    }

    $crons = @($doc.crons)

    # T02: exactly one worker-rate-limit-check entry.
    $worker = @($crons | Where-Object { $_.name -eq 'worker-rate-limit-check' })
    Assert-True 'T02 exactly one worker-rate-limit-check entry' ($worker.Count -eq 1) ("count=$($worker.Count)")

    # T03: the mapping value is pinned.
    $actualLegacy = '<missing>'
    if ($worker.Count -ge 1) { $actualLegacy = [string]$worker[0].legacyTaskName }
    Assert-True "T03 worker-rate-limit-check.legacyTaskName is '$ExpectedLegacyTaskName'" ($worker.Count -eq 1 -and $actualLegacy -eq $ExpectedLegacyTaskName) ("actual='$actualLegacy'")

    # T04 / T05: mapping count and uniqueness (mirrors migrate-scheduled-tasks-to-crons).
    $map = @{}
    $dupes = New-Object System.Collections.Generic.List[string]
    foreach ($c in $crons) {
        $legacy = [string]$c.legacyTaskName
        if ([string]::IsNullOrWhiteSpace($legacy)) { continue }
        if ($map.ContainsKey($legacy)) {
            $dupes.Add("'$legacy' on '$($map[$legacy])' and '$([string]$c.name)'")
        } else {
            $map[$legacy] = [string]$c.name
        }
    }
    Assert-True "T04 legacyTaskName mapping count is $ExpectedLegacyTaskCount" ($map.Count -eq $ExpectedLegacyTaskCount) ("actual=$($map.Count); maps to: " + (($map.Keys | Sort-Object) -join ', '))
    Assert-True 'T05 legacyTaskName values are unique' ($dupes.Count -eq 0) ($dupes -join '; ')
    Assert-True 'T05b worker legacy task maps to worker-rate-limit-check' ($map.ContainsKey($ExpectedLegacyTaskName) -and $map[$ExpectedLegacyTaskName] -eq 'worker-rate-limit-check') ("actual='$(if ($map.ContainsKey($ExpectedLegacyTaskName)) { $map[$ExpectedLegacyTaskName] } else { '<missing>' })'")

    # T06: guard self-check - clean on the real registry, rejects the T1099 shape.
    $realFindings = @(Get-LegacyMappingFindings -Doc $doc)
    Assert-True 'T06a guard logic reports zero findings on the real registry' ($realFindings.Count -eq 0) ($realFindings -join '; ')

    $mutated = Get-Content -LiteralPath $Registry -Raw | ConvertFrom-Json
    foreach ($c in @($mutated.crons)) {
        if ($c.name -eq 'worker-rate-limit-check') { $c.legacyTaskName = $null }
    }
    $fixturePath = Join-Path $work 'cron-registry-t1099-shape.json'
    [System.IO.File]::WriteAllText($fixturePath, ($mutated | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
    $fixture = Get-Content -LiteralPath $fixturePath -Raw | ConvertFrom-Json
    $fxFindings = @(Get-LegacyMappingFindings -Doc $fixture)
    $hasWorkerFinding = (@($fxFindings | Where-Object { $_ -like 'worker-rate-limit-check.legacyTaskName*' })).Count -ge 1
    $hasCountFinding = (@($fxFindings | Where-Object { $_ -like 'legacyTaskName mapping count*' })).Count -ge 1
    Assert-True 'T06b guard logic rejects the T1099-shaped omission fixture' ($hasWorkerFinding -and $hasCountFinding) ("workerFinding=$hasWorkerFinding countFinding=$hasCountFinding findings=$($fxFindings -join ' | ')")

    # T07: read-only -Audit of the migration script (needs ScheduledTasks module).
    $schedCmd = Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue
    if (-not $schedCmd) {
        Skip-Test 'T07 migrate -Audit legacyTaskCount = 7' 'Get-ScheduledTask (ScheduledTasks module) not available on this host'
    } else {
        $migrate = Join-Path $scriptDir 'migrate-scheduled-tasks-to-crons.ps1'
        # The migration script's -Root default uses $PSScriptRoot during param
        # binding, which is empty under Windows PowerShell 5.1 -File. Prefer a
        # pwsh 7 host; skip (never fail) when only PS 5.1 is available.
        $hostExe = ''
        $pwshCmd = Get-Command pwsh -ErrorAction SilentlyContinue
        if ($pwshCmd) { $hostExe = $pwshCmd.Source }
        elseif ($PSVersionTable.PSEdition -eq 'Core') { $hostExe = (Get-Process -Id $PID).Path }
        if (-not (Test-Path -LiteralPath $migrate -PathType Leaf)) {
            Assert-True 'T07 migrate -Audit legacyTaskCount = 7' $false "migration script missing: $migrate"
        } elseif ([string]::IsNullOrWhiteSpace($hostExe)) {
            Skip-Test 'T07 migrate -Audit legacyTaskCount = 7' 'pwsh 7 host not available; migrate script -Root default needs pwsh'
        } else {
            $auditErr = Join-Path $work 'audit-stderr.txt'
            $rawOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $migrate -Audit -Registry $Registry 2>$auditErr
            $auditCode = $LASTEXITCODE
            $auditText = (@($rawOut) | Out-String)
            $audit = $null
            try { $audit = $auditText | ConvertFrom-Json } catch { }
            $countOk = ($null -ne $audit -and [int]$audit.legacyTaskCount -eq $ExpectedLegacyTaskCount)
            $inventory = @()
            if ($null -ne $audit) {
                $inventory = @($audit.matchedLegacyTasks) + @($audit.absentLegacyTasks)
            }
            $mappingListed = ($inventory -contains $ExpectedLegacyTaskName)
            $auditCount = '<unparsed>'
            if ($null -ne $audit) { $auditCount = [string]$audit.legacyTaskCount }
            Assert-True 'T07 migrate -Audit reports legacyTaskCount 7 and lists the worker legacy task' ($auditCode -eq 0 -and $countOk -and $mappingListed) ("exit=$auditCode legacyTaskCount=$auditCount mappingListed=$mappingListed stderr=$((Get-Content -LiteralPath $auditErr -Raw -ErrorAction SilentlyContinue))")
        }
    }
} finally {
    if (Test-Path -LiteralPath $work -PathType Container) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Host "cron-registry-legacy-mapping-tests: $($script:passed) passed, $($script:failed) failed, $($script:skipped) skipped"
if ($script:failed -gt 0) { exit 1 }
exit 0
