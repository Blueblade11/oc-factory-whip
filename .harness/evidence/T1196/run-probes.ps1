#Requires -Version 5.1
<#
T1196 independent verification probes for tools/policy-registry-validator.ps1
ratchet-only enforcement. Builds mutated copies of tools/policy-registry.json
inside this worktree's temp folder (never edits the repo registry) and runs
the validator with the pristine registry as -Baseline.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$evidenceDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $evidenceDir '..\..\..'))
$validator = Join-Path $repoRoot 'tools\policy-registry-validator.ps1'
$registryPath = Join-Path $repoRoot 'tools\policy-registry.json'
$tmp = Join-Path $evidenceDir '_tmp'
if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
New-Item -ItemType Directory -Force -Path $tmp | Out-Null

$pristineRaw = [System.IO.File]::ReadAllText($registryPath)
$baselinePath = Join-Path $tmp 'baseline-pristine.json'
[System.IO.File]::WriteAllText($baselinePath, $pristineRaw, (New-Object System.Text.UTF8Encoding($false)))
$regObj = $pristineRaw | ConvertFrom-Json

function Invoke-Val {
    param([string]$RegistryFile, [string]$BaselineFile, [switch]$FailOnFindings)
    $argsList = @('-NoProfile','-File',$validator,'-Root',$repoRoot,'-Registry',$RegistryFile,'-Json')
    if ($BaselineFile) { $argsList += @('-Baseline', $BaselineFile) }
    if ($FailOnFindings) { $argsList += '-FailOnFindings' }
    $ErrorActionPreference = 'Continue'
    $out = (& pwsh @argsList 2>&1 | Out-String -Width 4096)
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    $parsed = $null
    try { $parsed = $out | ConvertFrom-Json } catch { }
    return [pscustomobject]@{ Code = $code; Json = $parsed; Raw = $out }
}

function Write-Mutant {
    param([string]$Name, $Object)
    $p = Join-Path $tmp ("$Name.json")
    $json = $Object | ConvertTo-Json -Depth 12
    [System.IO.File]::WriteAllText($p, $json, (New-Object System.Text.UTF8Encoding($false)))
    return $p
}

function Clone-Reg { return ([System.IO.File]::ReadAllText($registryPath) | ConvertFrom-Json) }

# Emission record rows: policy_id, probe, expected_exit=1, got, finding_ids, PASS/FAIL
$rows = New-Object 'System.Collections.Generic.List[object]'
function Record {
    param([string]$PolicyId, [string]$Probe, [string]$MutationClass, $Result)
    $findingIds = @()
    if ($Result.Json -and $Result.Json.findings) { $findingIds = @($Result.Json.findings | ForEach-Object { $_.id }) }
    $ok = ($Result.Code -eq 1)
    $rows.Add([pscustomobject]@{
        policy_id = $PolicyId
        probe = $Probe
        mutation_class = $MutationClass
        expected_exit = 1
        actual_exit = $Result.Code
        finding_ids = ($findingIds -join ',')
        verdict = $(if ($ok) { 'PASS' } else { 'FAIL' })
    })
    Write-Host ("{0,-6} {1,-24} {2,-22} exit={3} findings={4}" -f $(if($ok){'PASS'}else{'FAIL'}), $PolicyId, $Probe, $Result.Code, ($findingIds -join ','))
}

# Sanity: pristine registry against pristine baseline passes.
$r0 = Invoke-Val -RegistryFile $registryPath -BaselineFile $baselinePath -FailOnFindings
Write-Host ("SANITY pristine vs pristine baseline: exit={0} findings={1}" -f $r0.Code, @($r0.Json.findings).Count)

$modeRank = @{ record = 1; warn = 2; block = 3 }
$policyIds = @($regObj.policies | ForEach-Object { $_.policy_id })

foreach ($polId in $policyIds) {
    # P1: remove the entry entirely
    $m = Clone-Reg
    $m.policies = @($m.policies | Where-Object { $_.policy_id -ne $polId })
    $p = Write-Mutant ("remove-" + ($polId -replace '[^A-Za-z0-9]','_')) $m
    Record -PolicyId $polId -Probe 'removed-entry' -MutationClass 'removal' -Result (Invoke-Val -RegistryFile $p -BaselineFile $baselinePath -FailOnFindings)

    # P2: downgrade mode (block->record) where possible
    $orig = @($regObj.policies | Where-Object { $_.policy_id -eq $polId })[0]
    $origMode = [string]$orig.enforcement.mode
    if ($origMode -ne 'record') {
        $m = Clone-Reg
        $t = @($m.policies | Where-Object { $_.policy_id -eq $polId })[0]
        $t.enforcement.mode = 'record'
        $p = Write-Mutant ("downgrade-mode-" + ($polId -replace '[^A-Za-z0-9]','_')) $m
        Record -PolicyId $polId -Probe ("mode-downgrade($origMode->record)") -MutationClass 'weaken' -Result (Invoke-Val -RegistryFile $p -BaselineFile $baselinePath -FailOnFindings)
    }

    # P3: clear fail_closed (only meaningful when baseline true)
    if ([bool]$orig.enforcement.check.fail_closed) {
        $m = Clone-Reg
        $t = @($m.policies | Where-Object { $_.policy_id -eq $polId })[0]
        $t.enforcement.check.fail_closed = $false
        $p = Write-Mutant ("clear-failclosed-" + ($polId -replace '[^A-Za-z0-9]','_')) $m
        Record -PolicyId $polId -Probe 'fail_closed-cleared' -MutationClass 'weaken' -Result (Invoke-Val -RegistryFile $p -BaselineFile $baselinePath -FailOnFindings)
    }

    # P4: drop first consumer
    $m = Clone-Reg
    $t = @($m.policies | Where-Object { $_.policy_id -eq $polId })[0]
    $cons = @($t.enforcement.consumers)
    if ($cons.Count -gt 0) {
        $t.enforcement.consumers = @($cons | Select-Object -Skip 1)
        $p = Write-Mutant ("drop-consumer-" + ($polId -replace '[^A-Za-z0-9]','_')) $m
        Record -PolicyId $polId -Probe ("consumer-dropped($($cons[0]))") -MutationClass 'weaken' -Result (Invoke-Val -RegistryFile $p -BaselineFile $baselinePath -FailOnFindings)
    }

    # P5: drop first decision_ref
    $m = Clone-Reg
    $t = @($m.policies | Where-Object { $_.policy_id -eq $polId })[0]
    $refs = @($t.decision_refs)
    if ($refs.Count -gt 0) {
        $t.decision_refs = @($refs | Select-Object -Skip 1)
        $p = Write-Mutant ("drop-ref-" + ($polId -replace '[^A-Za-z0-9]','_')) $m
        Record -PolicyId $polId -Probe ("decision_ref-dropped($($refs[0]))") -MutationClass 'weaken' -Result (Invoke-Val -RegistryFile $p -BaselineFile $baselinePath -FailOnFindings)
    }

    # P6: weaken statement text without bumping owner_approved_at
    $m = Clone-Reg
    $t = @($m.policies | Where-Object { $_.policy_id -eq $polId })[0]
    $t.statement = [string]$t.statement + ' (weakened)'
    $p = Write-Mutant ("weaken-statement-" + ($polId -replace '[^A-Za-z0-9]','_')) $m
    Record -PolicyId $polId -Probe 'statement-weakened' -MutationClass 'weaken' -Result (Invoke-Val -RegistryFile $p -BaselineFile $baselinePath -FailOnFindings)

    # P7: status change without owner approval
    $m = Clone-Reg
    $t = @($m.policies | Where-Object { $_.policy_id -eq $polId })[0]
    $t.status = 'expired'
    $p = Write-Mutant ("status-expired-" + ($polId -replace '[^A-Za-z0-9]','_')) $m
    Record -PolicyId $polId -Probe 'status-expired' -MutationClass 'weaken' -Result (Invoke-Val -RegistryFile $p -BaselineFile $baselinePath -FailOnFindings)
}

# CI-surface: validate the REAL registry against a baseline copy of itself with
# no explicit -Baseline (auto-discovery path used by CI, which passes none).
Write-Host ''
Write-Host '=== CI invocation form (no -Baseline on CLI; relies on committed baseline beside registry) ==='
$ciBaselineExists = Test-Path -LiteralPath (Join-Path $repoRoot 'tools\.policy-registry-baseline.json') -PathType Leaf
Write-Host "committed tools/.policy-registry-baseline.json present: $ciBaselineExists"
$rReal = Invoke-Val -RegistryFile $registryPath -BaselineFile '' -FailOnFindings
Write-Host ("real registry, CLI form as in ci.yml: exit={0} findings={1}" -f $rReal.Code, @($rReal.Json.findings).Count)
# Removal without baseline (what CI would see if baseline is absent):
$mRemovedNoBase = Join-Path $tmp 'remove-noBaseline-D-220.json'
$m = Clone-Reg; $m.policies = @($m.policies | Where-Object { $_.policy_id -ne 'D-220' })
[System.IO.File]::WriteAllText($mRemovedNoBase, ($m | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
$rNoBase = Invoke-Val -RegistryFile $mRemovedNoBase -BaselineFile '' -FailOnFindings
Write-Host ("removal probe WITHOUT baseline (CI form today): exit={0} findings={1}" -f $rNoBase.Code, @($rNoBase.Json.findings).Count)

$rows | Export-Csv -NoTypeInformation -Path (Join-Path $evidenceDir 'probe-matrix.csv') -Encoding UTF8
$rows | ConvertTo-Json -Depth 5 | Set-Content -Path (Join-Path $evidenceDir 'probe-matrix.json') -Encoding UTF8
Write-Host ''
$passCount = @($rows | Where-Object { $_.verdict -eq 'PASS' }).Count
Write-Host ("TOTAL probes={0} PASS={1} FAIL={2}" -f $rows.Count, $passCount, ($rows.Count - $passCount))
$script:Meta = [ordered]@{
    sanity_pristine_exit = $r0.Code
    committed_baseline_present = $ciBaselineExists
    ci_form_real_registry_exit = $rReal.Code
    removal_without_baseline_exit = $rNoBase.Code
    total_probes = $rows.Count
    pass = $passCount
    fail = ($rows.Count - $passCount)
}
$script:Meta | ConvertTo-Json | Set-Content -Path (Join-Path $evidenceDir 'summary.json') -Encoding UTF8

if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
if ($passCount -ne $rows.Count) { exit 1 }
exit 0
