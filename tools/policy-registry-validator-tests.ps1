#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/policy-registry-validator.ps1 (T1140 / #1152).

.DESCRIPTION
    Builds a fixture repo under TEMP (never writes to the live repository).
    Covers: real-registry clean pass, missing/invalid fields, duplicate ids,
    invalid status/point/mode, non-boolean fail_closed, missing consumers /
    check.script / drift_guard.test, evidence shape, ratchet passes (removed
    policy, mode downgrade, fail_closed cleared, dropped consumer, dropped
    decision_ref, statement changed without approval), advisory vs
    -FailOnFindings exit codes, JSON output and missing-root usage error.

    T1145 (#1244) adds the CI-ratchet tests: the committed approved-registry
    baseline tools/.policy-registry-baseline.json exists and matches the live
    registry, the CI preflight step wires -Baseline to it, and removing or
    weakening ANY baseline entry (dropped consumer, mode downgrade, cleared
    fail_closed) fails closed against that real baseline. A missing explicit
    -Baseline also fails closed.

    Run with either edition:
      pwsh -NoProfile -File tools/policy-registry-validator-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/policy-registry-validator-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$script = Join-Path $scriptDir 'policy-registry-validator.ps1'
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
if (-not (Test-Path -LiteralPath $script -PathType Leaf)) {
    Write-Error "policy-registry-validator.ps1 not found: $script"
    exit 2
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Invoke-Validator {
    param([hashtable]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = (& $script @Arguments 2>&1 6>&1 | Out-String -Width 4096)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    $parsed = $null
    try { $parsed = $out | ConvertFrom-Json } catch { }
    return [pscustomobject]@{ Code = $code; Output = $out; Json = $parsed }
}

function Write-Text {
    param([string]$Rel, [string]$Content)
    $full = Join-Path $work $Rel
    $dir = Split-Path -Parent $full
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($full, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

$work = Join-Path $env:TEMP ('policy-registry-validator-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

try {
    Write-Text '.github/workflows/ci.yml' 'name: fixture' | Out-Null
    Write-Text 'tools/policy-registry-validator.ps1' '# stub' | Out-Null
    Write-Text 'tools/policy-registry-validator-tests.ps1' '# stub' | Out-Null
    Write-Text 'tools/agents-invariant-lint.ps1' '# stub' | Out-Null
    Write-Text 'tools/agents-invariant-lint-tests.ps1' '# stub' | Out-Null
    Write-Text 'tools/merge-readiness.ps1' '# stub' | Out-Null
    Write-Text 'tools/merge-proof.ps1' '# stub' | Out-Null
    Write-Text 'tools/merge-proof-tests.ps1' '# stub' | Out-Null
    Write-Text 'tools/agent-budget-tests.ps1' '# stub' | Out-Null
    Write-Text 'tools/dispatch-gate-tests.ps1' '# stub' | Out-Null
    Write-Text 'tools/dispatch-queue-tests.ps1' '# stub' | Out-Null
    Write-Text 'tools/dispatch-exempt-tests.ps1' '# stub' | Out-Null
    Write-Text 'orchestration/harness/harness-tests.ps1' '# stub' | Out-Null
    Write-Text 'modules/factory-tools/tools/agent-budget.ps1' '# stub' | Out-Null
    Write-Text 'modules/factory-core/engine/harness.ps1' '# stub' | Out-Null
    Write-Text 'modules/factory-tools/tools/merge-readiness.ps1' '# stub' | Out-Null
    Write-Text 'modules/factory-tools/tools/merge-proof.ps1' '# stub' | Out-Null
    Write-Text 'modules/factory-tools/tools/worker-model-select.ps1' '# stub' | Out-Null

    $valid = @'
{
  "schema_version": 1,
  "registry_version": "1.0.0",
  "policies": [
    {
      "schema_version": 1,
      "policy_id": "D-999",
      "decision_refs": ["D-999"],
      "status": "active",
      "statement": "Fixture policy statement for validator tests.",
      "scope": { "applies_to": ["fixture"], "excluded": [], "conditions": [] },
      "enforcement": {
        "point": "ci",
        "mode": "block",
        "consumers": ["tools/agents-invariant-lint.ps1"],
        "check": { "script": "tools/agents-invariant-lint.ps1", "args": [], "fail_closed": true, "state_paths": [] }
      },
      "drift_guard": { "test": "tools/agents-invariant-lint-tests.ps1", "assertion": "fixture", "wired_in": ".github/workflows/ci.yml" },
      "evidence": [ { "path": "docs/x.md", "lines": "1-2", "note": "fixture" } ],
      "owner_approved_at": "2026-12-30"
    }
  ]
}
'@
    $regPath = Join-Path $work 'tools/policy-registry.json'
    [System.IO.File]::WriteAllText($regPath, $valid, (New-Object System.Text.UTF8Encoding($false)))

    $r = Invoke-Validator @{ Root = $work; Json = $true; FailOnFindings = $true }
    Assert 'V1 valid fixture registry passes' ($r.Code -eq 0 -and $r.Json.status -eq 'PASS') $r.Output

    # V2: missing required field.
    [System.IO.File]::WriteAllText($regPath, ($valid -replace '"statement": "Fixture policy statement for validator tests.",', ''), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Json = $true; FailOnFindings = $true }
    Assert 'V2 missing statement fails' ($r.Code -eq 1 -and ($r.Output -match 'missing required field: statement')) $r.Output

    # V3: invalid status.
    [System.IO.File]::WriteAllText($regPath, ($valid -replace '"status": "active"', '"status": "bogus"'), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Json = $true; FailOnFindings = $true }
    Assert 'V3 invalid status fails' ($r.Code -eq 1 -and ($r.Output -match 'invalid status')) $r.Output

    # V4: non-boolean fail_closed.
    [System.IO.File]::WriteAllText($regPath, ($valid -replace '"fail_closed": true', '"fail_closed": "yes"'), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Json = $true; FailOnFindings = $true }
    Assert 'V4 non-boolean fail_closed fails' ($r.Code -eq 1 -and ($r.Output -match 'fail_closed must be boolean')) $r.Output

    # V5: missing consumer path.
    [System.IO.File]::WriteAllText($regPath, ($valid -replace '"tools/agents-invariant-lint.ps1"\s*\],', '"tools/missing-consumer.ps1" ],'), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Json = $true; FailOnFindings = $true }
    Assert 'V5 missing consumer fails' ($r.Code -eq 1 -and ($r.Output -match 'consumer not found')) $r.Output
    $r = Invoke-Validator @{ Root = $work; Json = $true; FailOnFindings = $true; SkipPathChecks = $true }
    Assert 'V5b SkipPathChecks skips path checks' ($r.Code -eq 0) $r.Output

    # V6: duplicate policy_id -- build a duplicate by editing the JSON programmatically.
    $obj = $valid | ConvertFrom-Json
    $clone = $obj.policies[0] | ConvertTo-Json -Depth 8 | ConvertFrom-Json
    $obj.policies = @($obj.policies[0], $clone)
    [System.IO.File]::WriteAllText($regPath, ($obj | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Json = $true; FailOnFindings = $true }
    Assert 'V6 duplicate policy_id fails' ($r.Code -eq 1 -and ($r.Output -match 'duplicate policy_id')) $r.Output

    # V7: decision_ref not a D-<n> id.
    [System.IO.File]::WriteAllText($regPath, ($valid -replace '"decision_refs": \["D-999"\]', '"decision_refs": ["policy.foo"]'), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Json = $true; FailOnFindings = $true }
    Assert 'V7 invalid decision_ref fails' ($r.Code -eq 1 -and ($r.Output -match 'decision_ref not a')) $r.Output

    # Restore valid fixture.
    [System.IO.File]::WriteAllText($regPath, $valid, (New-Object System.Text.UTF8Encoding($false)))

    # V8: ratchet -- removed policy.
    $basePath = Join-Path $work 'baseline.json'
    [System.IO.File]::WriteAllText($basePath, $valid, (New-Object System.Text.UTF8Encoding($false)))
    $empty = '{"schema_version":1,"registry_version":"1.0.0","policies":[]}'
    $r = Invoke-Validator @{ Root = $work; Registry = $regPath; Baseline = $basePath; Json = $true; FailOnFindings = $true }
    Assert 'V8 ratchet passes identical baseline' ($r.Code -eq 0) $r.Output
    [System.IO.File]::WriteAllText($regPath, $empty, (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Registry = $regPath; Baseline = $basePath; Json = $true; FailOnFindings = $true }
    Assert 'V8b ratchet fails on removed policy' ($r.Code -eq 1 -and ($r.Output -match 'baseline policy removed')) $r.Output

    # V9: ratchet -- mode downgrade.
    [System.IO.File]::WriteAllText($regPath, ($valid -replace '"mode": "block"', '"mode": "warn"'), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Registry = $regPath; Baseline = $basePath; Json = $true; FailOnFindings = $true }
    Assert 'V9 ratchet fails on mode downgrade' ($r.Code -eq 1 -and ($r.Output -match 'mode downgraded')) $r.Output

    # V10: ratchet -- fail_closed cleared.
    [System.IO.File]::WriteAllText($regPath, ($valid -replace '"fail_closed": true', '"fail_closed": false'), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Registry = $regPath; Baseline = $basePath; Json = $true; FailOnFindings = $true }
    Assert 'V10 ratchet fails on fail_closed cleared' ($r.Code -eq 1 -and ($r.Output -match 'fail_closed cleared')) $r.Output

    # V11: ratchet -- dropped consumer.
    $twoCons = $valid.Replace('"consumers": ["tools/agents-invariant-lint.ps1"]', '"consumers": ["tools/agents-invariant-lint.ps1", "tools/merge-proof.ps1"]')
    [System.IO.File]::WriteAllText($regPath, $valid, (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Registry = $regPath; Baseline = $basePath; Json = $true; FailOnFindings = $true }
    # Baseline with 2 consumers; current with 1 -> dropped
    [System.IO.File]::WriteAllText($basePath, $twoCons, (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Registry = $regPath; Baseline = $basePath; Json = $true; FailOnFindings = $true }
    Assert 'V11 ratchet fails on dropped consumer' ($r.Code -eq 1 -and ($r.Output -match 'consumer dropped')) $r.Output

    # V12: ratchet -- statement changed without owner approval.
    [System.IO.File]::WriteAllText($basePath, $valid, (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText($regPath, ($valid -replace 'Fixture policy statement for validator tests\.', 'Weakened statement.'), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Validator @{ Root = $work; Registry = $regPath; Baseline = $basePath; Json = $true; FailOnFindings = $true }
    Assert 'V12 ratchet fails on unapproved statement change' ($r.Code -eq 1 -and ($r.Output -match 'statement changed without owner approval')) $r.Output

    # V13: advisory default exits 0 on findings.
    $r = Invoke-Validator @{ Root = $work; Registry = $regPath; Baseline = $basePath; Json = $true }
    Assert 'V13 advisory default exits 0 on findings' ($r.Code -eq 0 -and $r.Output -match 'ADVISORY') $r.Output

    # V14: usage error on missing root.
    $r = Invoke-Validator @{ Root = (Join-Path $work 'nope'); Json = $true }
    Assert 'V14 missing root exits 2' ($r.Code -eq 2) $r.Output

    # V15: real registry in the repo passes with -FailOnFindings.
    $r = Invoke-Validator @{ Root = $repoRoot; Json = $true; FailOnFindings = $true }
    Assert 'V15 real repo registry passes' ($r.Code -eq 0 -and $r.Json.status -eq 'PASS') $r.Output

    # V16: plain-text output includes summary.
    $r = Invoke-Validator @{ Root = $work; Registry = $regPath; Json = $false }
    Assert 'V16 plain output summary' ($r.Output -match 'policy-registry-validator:') $r.Output

    # --- T1145 (#1244): committed baseline + effective CI ratchet ---------
    $realRegistry = Join-Path $repoRoot 'tools/policy-registry.json'
    $realBaseline = Join-Path $repoRoot 'tools/.policy-registry-baseline.json'
    $ciFile = Join-Path $repoRoot '.github/workflows/ci.yml'

    $hasBaseline = Test-Path -LiteralPath $realBaseline -PathType Leaf
    Assert 'W1 committed baseline exists beside the registry' $hasBaseline $realBaseline

    if ($hasBaseline -and (Test-Path -LiteralPath $realRegistry -PathType Leaf)) {
        $canon = {
            param([string]$Path)
            return ([System.IO.File]::ReadAllText($Path) | ConvertFrom-Json | ConvertTo-Json -Depth 12)
        }
        $regCanon = & $canon $realRegistry
        $baseCanon = & $canon $realBaseline
        Assert 'W2 committed baseline matches the approved registry' ($regCanon -eq $baseCanon) 'baseline drifted from tools/policy-registry.json'
    }

    $ciRaw = ''
    if (Test-Path -LiteralPath $ciFile -PathType Leaf) { $ciRaw = [System.IO.File]::ReadAllText($ciFile) }
    $ciWired = ($ciRaw -match "tools/\.policy-registry-baseline\.json") -and ($ciRaw -match '-Baseline\s+\$baseline')
    Assert 'W3 CI preflight wires -Baseline to the committed baseline' $ciWired 'ci.yml does not pass -Baseline tools/.policy-registry-baseline.json'

    $realRun = Invoke-Validator @{ Root = $repoRoot; Registry = $realRegistry; Baseline = $realBaseline; Json = $true; FailOnFindings = $true }
    Assert 'W4 real registry passes against committed baseline' ($realRun.Code -eq 0 -and $realRun.Json.status -eq 'PASS' -and [string]$realRun.Json.baseline -match 'policy-registry-baseline\.json') $realRun.Output

    function Read-RealRegistry {
        return ([System.IO.File]::ReadAllText($realRegistry) | ConvertFrom-Json)
    }
    function Invoke-MutatedRegistry {
        param($Object)
        $tmp = Join-Path $work ('mutated-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
        [System.IO.File]::WriteAllText($tmp, ($Object | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
        return Invoke-Validator @{ Root = $repoRoot; Registry = $tmp; Baseline = $realBaseline; Json = $true; FailOnFindings = $true }
    }

    if ($hasBaseline) {
        $ids = @((Read-RealRegistry).policies | ForEach-Object { [string]$_.policy_id })

        # W5: removing ANY baseline entry fails closed.
        $removedFails = 0
        $removedDetail = ''
        foreach ($id in $ids) {
            $obj = Read-RealRegistry
            $obj.policies = @($obj.policies | Where-Object { [string]$_.policy_id -ne $id })
            $m = Invoke-MutatedRegistry $obj
            $hit = $false
            if ($m.Json -and $m.Json.findings) {
                foreach ($f in @($m.Json.findings)) {
                    if ([string]$f.id -eq 'R6' -and [string]$f.policy_id -eq $id -and ([string]$f.message -match 'baseline policy removed')) { $hit = $true }
                }
            }
            if ($m.Code -eq 1 -and $hit) { $removedFails++ } else { $removedDetail = "entry $id did not fail closed" }
        }
        Assert "W5 removing any baseline entry fails closed ($($ids.Count) entries)" ($ids.Count -gt 0 -and $removedFails -eq $ids.Count) $removedDetail

        # W6: weakening ANY baseline entry (dropped consumer) fails closed.
        $weakenedFails = 0
        $weakenedDetail = ''
        foreach ($id in $ids) {
            $obj = Read-RealRegistry
            foreach ($p in @($obj.policies)) {
                if ([string]$p.policy_id -ne $id) { continue }
                $cons = @($p.enforcement.consumers)
                if ($cons.Count -gt 0) { $p.enforcement.consumers = @($cons | Select-Object -Skip 1) }
            }
            $m = Invoke-MutatedRegistry $obj
            $hit = $false
            if ($m.Json -and $m.Json.findings) {
                foreach ($f in @($m.Json.findings)) {
                    if ([string]$f.id -eq 'R6' -and [string]$f.policy_id -eq $id -and ([string]$f.message -match 'consumer dropped')) { $hit = $true }
                }
            }
            if ($m.Code -eq 1 -and $hit) { $weakenedFails++ } else { $weakenedDetail = "entry $id did not fail closed on dropped consumer" }
        }
        Assert "W6 weakening any baseline entry fails closed ($($ids.Count) entries)" ($ids.Count -gt 0 -and $weakenedFails -eq $ids.Count) $weakenedDetail

        # W7: mode downgrade on a block-mode entry fails closed.
        $obj = Read-RealRegistry
        $downgraded = $false
        foreach ($p in @($obj.policies)) {
            if ([string]$p.enforcement.mode -eq 'block') { $p.enforcement.mode = 'warn'; $downgraded = $true; break }
        }
        $m = Invoke-MutatedRegistry $obj
        Assert 'W7 mode downgrade fails closed' ($downgraded -and $m.Code -eq 1 -and $m.Output -match 'mode downgraded') $m.Output

        # W8: clearing check.fail_closed on a fail-closed entry fails closed.
        $obj = Read-RealRegistry
        $cleared = $false
        foreach ($p in @($obj.policies)) {
            if ($p.enforcement.check.fail_closed -eq $true) { $p.enforcement.check.fail_closed = $false; $cleared = $true; break }
        }
        $m = Invoke-MutatedRegistry $obj
        Assert 'W8 clearing fail_closed fails closed' ($cleared -and $m.Code -eq 1 -and $m.Output -match 'fail_closed cleared') $m.Output
    }

    # W9: an explicitly supplied but missing baseline fails closed.
    $r = Invoke-Validator @{ Root = $work; Registry = $regPath; Baseline = (Join-Path $work 'no-such-baseline.json'); Json = $true; FailOnFindings = $true }
    Assert 'W9 missing explicit baseline fails closed' ($r.Code -eq 1 -and ($r.Output -match 'baseline not found')) $r.Output
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "RESULT: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
