#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/check-model-ref.ps1 and the dispatch-gate model-ref
    BLOCK path (T1116 / #1099).
.DESCRIPTION
    Temp opencode.json fixtures only; no network, no live service calls.
    Run with either edition:
      pwsh tools/check-model-ref-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/check-model-ref-tests.ps1
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$scriptDir = $PSScriptRoot
$checkerPath = Join-Path $scriptDir 'check-model-ref.ps1'
$gatePath = Join-Path $scriptDir 'dispatch-gate.ps1'
$selectPath = Join-Path $scriptDir 'worker-model-select.ps1'
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0; $script:Fail = 0
function Assert { param([string]$Name,[bool]$Condition,[string]$Detail='')
  if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" } else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('cmr-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Write-Fixture {
    param([string]$Path, [string]$Content)
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

$goodCfg = Join-Path $work 'good.json'
Write-Fixture $goodCfg @'
{
  "providers": {
    "opencode-go": {
      "models": {
        "hy4-flash": { "name": "hy4" },
        "deepseek-v4.1-flash": { "name": "ds" }
      }
    },
    "commandcode": {
      "models": {
        "deepseek/deepseek-v4.1-flash": { "name": "cc ds" }
      }
    },
    "opencode": {
      "models": { "muse-ember-1.1-free": { "name": "rejected" } }
    }
  }
}
'@

$malformedCfg = Join-Path $work 'malformed.json'
Write-Fixture $malformedCfg '{ "providers": { this is not json'
$noProvidersCfg = Join-Path $work 'no-providers.json'
Write-Fixture $noProvidersCfg '{ "model": "opencode-go/hy4-flash" }'
$missingCfg = Join-Path $work 'does-not-exist.json'

function Invoke-Check {
    param([string]$Model, [string]$ConfigPath, [switch]$RawPath)
    $params = @{ Model = $Model }
    if ($ConfigPath) { $params['ConfigPath'] = $ConfigPath }
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $raw = & $checkerPath @params 2>&1 | Out-String } finally { $ErrorActionPreference = $prev }
    $code = $LASTEXITCODE
    $json = $null
    try { $json = $raw | ConvertFrom-Json } catch { $json = $null }
    return @{ exit = $code; raw = $raw; json = $json }
}

try {
    Write-Host 'A. check-model-ref.ps1'

    $r = Invoke-Check 'opencode-go/hy4-flash' $goodCfg
    Assert 'A1 resolvable provider+model exit 0' ($r.exit -eq 0 -and $r.json.valid -eq $true) "exit=$($r.exit) raw=$($r.raw)"
    Assert 'A1 provider/model reported' ($r.json.provider -eq 'opencode-go' -and $r.json.model -eq 'hy4-flash') "provider=$($r.json.provider) model=$($r.json.model)"

    $r = Invoke-Check 'commandcode/deepseek/deepseek-v4.1-flash#low' $goodCfg
    Assert 'A2 #variant stripped before lookup (slash model key)' ($r.exit -eq 0 -and $r.json.valid -eq $true -and $r.json.variant -eq 'low' -and $r.json.model -eq 'deepseek/deepseek-v4.1-flash') "exit=$($r.exit) model=$($r.json.model) variant=$($r.json.variant)"

    $r = Invoke-Check 'opencode-go/deepseek-v4.1-flash#none' $goodCfg
    Assert 'A3 #none variant valid' ($r.exit -eq 0 -and $r.json.valid -eq $true -and $r.json.variant -eq 'none')

    $r = Invoke-Check 'unknown-provider/hy4-flash' $goodCfg
    Assert 'A4 unresolvable provider exit 1' ($r.exit -eq 1 -and $r.json.valid -eq $false) "exit=$($r.exit)"
    Assert 'A4 provider reason' ($r.json.reason -match "provider 'unknown-provider' is not configured") "reason=$($r.json.reason)"

    $r = Invoke-Check 'opencode-go/not-a-model' $goodCfg
    Assert 'A5 unresolvable model exit 1' ($r.exit -eq 1 -and $r.json.valid -eq $false) "exit=$($r.exit)"
    Assert 'A5 model reason' ($r.json.reason -match "model 'not-a-model' is not configured") "reason=$($r.json.reason)"

    $r = Invoke-Check 'opencode/muse-ember-1.1-free' $goodCfg
    Assert 'A6 opencode umbrella provider rejected even when configured' ($r.exit -eq 1 -and $r.json.reason -match 'rejected') "exit=$($r.exit) reason=$($r.json.reason)"

    $r = Invoke-Check 'hy4-flash' $goodCfg
    Assert 'A7 bare model without provider unresolvable' ($r.exit -eq 1 -and $r.json.reason -match '<provider>/<model>') "exit=$($r.exit) reason=$($r.json.reason)"

    $r = Invoke-Check 'opencode-go/hy4-flash#low#none' $goodCfg
    Assert 'A8 multiple # rejected' ($r.exit -eq 1) "exit=$($r.exit)"

    $r = Invoke-Check 'opencode-go/hy4-flash' $malformedCfg
    Assert 'A9 malformed JSON config fails closed exit 1' ($r.exit -eq 1 -and $r.json.valid -eq $false -and $r.json.reason -match 'malformed') "exit=$($r.exit) reason=$($r.json.reason)"

    $r = Invoke-Check 'opencode-go/hy4-flash' $noProvidersCfg
    Assert 'A10 missing providers map fails closed exit 1' ($r.exit -eq 1 -and $r.json.reason -match 'missing providers map') "exit=$($r.exit) reason=$($r.json.reason)"

    $r = Invoke-Check 'opencode-go/hy4-flash' $missingCfg
    Assert 'A11 missing config file fails closed exit 1' ($r.exit -eq 1 -and $r.json.reason -match 'not found') "exit=$($r.exit) reason=$($r.json.reason)"

    Write-Host 'B. dispatch-gate BLOCK proof'

    function Invoke-GateModelRef {
        param([string]$RequestedModel, [string]$ConfigPath, [string]$SimKey)
        $state = Join-Path $work ("gate-state-$SimKey.json")
        $owner = Join-Path $work ("owner-$SimKey.json")
        $tmp = Join-Path $work ("turbopol-$SimKey.json")
        Write-Fixture $tmp '{}'
        $gateArgs = @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $gatePath,
            '-RequestedModel', $RequestedModel,
            '-ModelRefConfigPath', $ConfigPath,
            '-ModelDriftGuardPath', (Join-Path $work 'no-such-guard.ps1'),
            '-TurboPolicyPath', $tmp,
            '-StatePath', $state,
            '-OwnerStatePath', $owner,
            '-CpuPercent', '10', '-WaveThreads', '4', '-WaveProcs', '1', '-LogicalCpus', '8',
            '-Now', '2026-12-30T12:00:00Z', '-Json'
        )
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $raw = & $hostExe @gateArgs 2>&1 | Out-String } finally { $ErrorActionPreference = $prev }
        $code = $LASTEXITCODE
        $json = $null
        try { $json = $raw | ConvertFrom-Json } catch { $json = $null }
        return @{ exit = $code; raw = $raw; json = $json }
    }

    $g = Invoke-GateModelRef 'opencode/muse-ember-1.1-free' $goodCfg 'unresolvable'
    Assert 'B1 gate hard BLOCK (exit 3) on unresolvable ref' ($g.exit -eq 3 -and $g.json.verdict -eq 'BLOCK') "exit=$($g.exit) raw=$($g.raw)"
    Assert 'B1 BLOCK reason names model-ref + provider' ($g.json.reason -match 'model-ref' -and $g.json.reason -match "provider 'opencode'" -and $g.json.requestedModel -eq 'opencode/muse-ember-1.1-free') "reason=$($g.json.reason) model=$($g.json.requestedModel)"

    $g = Invoke-GateModelRef 'opencode-go/not-a-model' $goodCfg 'badmodel'
    Assert 'B2 gate hard BLOCK (exit 3) on unresolvable model' ($g.exit -eq 3 -and $g.json.verdict -eq 'BLOCK' -and $g.json.reason -match "model 'not-a-model'") "exit=$($g.exit) reason=$($g.json.reason)"

    $g = Invoke-GateModelRef 'opencode-go/hy4-flash' $malformedCfg 'malformedcfg'
    Assert 'B3 gate hard BLOCK (exit 3) on malformed config (fail closed)' ($g.exit -eq 3 -and $g.json.verdict -eq 'BLOCK' -and $g.json.reason -match 'malformed') "exit=$($g.exit) reason=$($g.json.reason)"

    $g = Invoke-GateModelRef 'hy4-flash' $goodCfg 'providerjoin'
    Assert 'B4 bare model + no provider fails closed before dispatch (exit 1, model-string validation)' ($g.exit -eq 1 -and $g.raw -match 'must be provider/model') "exit=$($g.exit) raw=$($g.raw)"

    Write-Host 'C. worker-model-select candidate validation'

    $selReg = Join-Path $work 'sel-reg'
    New-Item -ItemType Directory -Force -Path $selReg | Out-Null
    Write-Fixture (Join-Path $selReg 'infinite-quota-registry.json') '{ "schema_version":"1.0","generated_at":"2026-12-30T00:00:00Z","retrieved_at":"2026-12-30T00:00:00Z","max_age_days":7,"provider":"opencode-go","entries":[] }'
    Write-Fixture (Join-Path $selReg 'cheaper-models-audit.json') '{ "schema_version":"1.0","audit_at":"2026-12-30T00:00:00Z","max_age_days":7,"top_three":[] }'

    $selHp = Join-Path $work 'sel-host-profile.json'
    $hpObj = @{
        schema_version = '1.0'
        name = 'cmr-test'
        free_rotation = @{ providers = @('opencode-go') }
        chains = @{
            depth1 = @('opencode-go/hy4-flash', 'opencode-go/not-a-model', 'unknown-provider/hy4-flash')
            depth2 = @('opencode-go/hy4-flash')
            escalation = @('opencode-go/hy4-flash')
        }
        tiers = @{}
        local = @{ url='http://127.0.0.1:1'; api_key_file=''; providers=@(); gpu_providers=@(); resident_providers=@() }
        provider_health = @{ providers=@{}; gate=@{} }
    }
    Write-Fixture $selHp ($hpObj | ConvertTo-Json -Depth 10)

    function Invoke-Select {
        param([string]$ConfigPath)
        $selectArgs = @{
            Depth = 1; NoCategoryBuckets = $true; RegistryDir = $selReg; HostProfilePath = $selHp
            Now = '2026-12-30T12:00:00Z'; SkipLocalProbe = $true; NoRotationAdvance = $true
            RotationStatePath = (Join-Path $work 'sel-rot.json')
            CooldownStatePath = (Join-Path $work 'sel-cool.json')
            ProviderHealthStatePath = (Join-Path $work 'sel-ph.json')
            NoPaidRoutingGuard = $true
        }
        if ($ConfigPath) { $selectArgs['ModelConfigPath'] = $ConfigPath }
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $raw = & $selectPath @selectArgs 2>&1 | Out-String } finally { $ErrorActionPreference = $prev }
        $code = $LASTEXITCODE
        $json = $null
        try { $json = $raw | ConvertFrom-Json } catch { $json = $null }
        return @{ exit = $code; raw = $raw; json = $json }
    }

    $s = Invoke-Select $goodCfg
    Assert 'C1 selector keeps resolvable candidate (exit 0)' ($s.exit -eq 0 -and (@($s.json.fallback_chain) -contains 'opencode-go/hy4-flash')) "exit=$($s.exit) chain=$(@($s.json.fallback_chain) -join ',') reasons=$(@($s.json.reasons) -join ' | ') raw=$($s.raw)"
    Assert 'C1 unresolvable model dropped from chain' (-not (@($s.json.fallback_chain) -contains 'opencode-go/not-a-model')) "chain=$(@($s.json.fallback_chain) -join ',')"
    Assert 'C1 unresolvable provider dropped from chain' (-not (@($s.json.fallback_chain) -contains 'unknown-provider/hy4-flash')) "chain=$(@($s.json.fallback_chain) -join ',')"
    Assert 'C1 drop reason names model and unresolvable' (((@($s.json.reasons) -join ' ') -match "not-a-model excluded: unresolvable") -and ((@($s.json.reasons) -join ' ') -match "unknown-provider/hy4-flash excluded: unresolvable")) "reasons=$(@($s.json.reasons) -join ' | ')"

    $s = Invoke-Select $malformedCfg
    Assert 'C2 malformed config fails closed (non-zero, no selection)' ($s.exit -ne 0 -and $null -eq $s.json.selected_model -and (@($s.json.fallback_chain)).Count -eq 0) "exit=$($s.exit) sel=$($s.json.selected_model) chain=$(@($s.json.fallback_chain) -join ',')"
    Assert 'C2 fail-closed reason names unusable model config' ((@($s.json.reasons) -join ' ') -match 'model config unusable \(fail closed\)') "reasons=$(@($s.json.reasons) -join ' | ')"

    $s = Invoke-Select (Join-Path $work 'no-such-config.json')
    Assert 'C3 missing config fails closed (non-zero, no selection)' ($s.exit -ne 0 -and $null -eq $s.json.selected_model -and (@($s.json.fallback_chain)).Count -eq 0) "exit=$($s.exit) sel=$($s.json.selected_model)"
    Assert 'C3 missing-config reason names unusable model config' ((@($s.json.reasons) -join ' ') -match 'model config unusable \(fail closed\)') "reasons=$(@($s.json.reasons) -join ' | ')"
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "check-model-ref-tests: PASS=$($script:Pass) FAIL=$($script:Fail)"
if ($script:Fail -gt 0) { exit 1 }
exit 0
