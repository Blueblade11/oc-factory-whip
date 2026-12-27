[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$script = Join-Path $PSScriptRoot 'worker-model-config.ps1'
$selectScript = Join-Path $PSScriptRoot 'worker-model-select.ps1'
$pass = 0; $fail = 0
function Assert { param([string]$Name,[bool]$Cond,[string]$Detail='')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" } else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('wmc-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
try {
    # fixtures
    $regDir = Join-Path $work 'reg'
    New-Item -ItemType Directory -Force -Path $regDir | Out-Null
    $registry = @{
        schema_version='1.0'; generated_at='2026-12-27T00:00:00Z'; retrieved_at='2026-12-27T00:00:00Z'; max_age_days=7
        source_urls=@('https://example.test/models'); entries=@(
            @{ model_id='free-a'; provider='opencode-go'; type='chat'; eligibility_status='infinite-quota'; cost_input_per_1m=0; cost_output_per_1m=0; monthly_usage=$null; source_urls=@('https://example.test'); evidence='fixture'; retrieved_at='2026-12-27T00:00:00Z'; last_verified_at='2026-12-27T00:00:00Z'; caveats=@(); docs_corroboration=$null },
            @{ model_id='free-b'; provider='commandcode'; type='chat'; eligibility_status='infinite-quota'; cost_input_per_1m=0; cost_output_per_1m=0; monthly_usage=$null; source_urls=@('https://example.test'); evidence='fixture'; retrieved_at='2026-12-27T00:00:00Z'; last_verified_at='2026-12-27T00:00:00Z'; caveats=@(); docs_corroboration=$null }
        )
    }
    $regPath = Join-Path $regDir 'infinite-quota-registry.json'
    [System.IO.File]::WriteAllText($regPath, ($registry | ConvertTo-Json -Depth 20) + "`n")

    $buckets = @{
        schema_version='1.0'; policy='test'; approved_at='2026-12-27'; order=@('free','local','cheap')
        lead = @{ model='opencode-go/free-a'; note='test lead' }
        refresh = @{ mode='test'; procedure='test'; sources=@('https://example.test') }
        hard_environment_facts = @('test fact')
        provider_policy = @{ denied_providers=@('opencode'); note='test' }
        buckets = @{
            free = @{ approved='test'; providers=@('opencode-go','commandcode'); entries=@(
                @{ model='opencode-go/free-a'; provider='opencode-go'; variants=@(); default_variant=$null; cost_input_per_1m=0; cost_output_per_1m=0; source_url='https://example.test'; note='fixture' },
                @{ model='commandcode/free-b'; provider='commandcode'; variants=@(); default_variant=$null; cost_input_per_1m=0; cost_output_per_1m=0; source_url='https://example.test'; note='fixture' }
            ) }
            cheap = @{ approved='test'; entries=@(
                @{ model='opencode-go/hy4-flash'; provider='opencode-go'; variants=@('none','high'); default_variant='none'; cost_input_per_1m=0.07; cost_output_per_1m=0.281; source_url='https://example.test' }
            ); fallback_entries=@() }
            local = @{ approved='test'; entries=@(
                @{ model='basalt/qwen4-local'; provider='basalt'; variants=@('low','medium','high'); default_variant='low'; source_url='local' }
            ) }
        }
    }
    $bucketsPath = Join-Path $work 'model-category-buckets.json'
    [System.IO.File]::WriteAllText($bucketsPath, ($buckets | ConvertTo-Json -Depth 40) + "`n")

    $opencodePath = Join-Path $work 'opencode.json'
    $ocfg = @{ agent = @{ orchestrator = @{ model='opencode-go/free-a' }; verifier = @{ model='opencode-go/free-a' } } }
    [System.IO.File]::WriteAllText($opencodePath, ($ocfg | ConvertTo-Json -Depth 20) + "`n")

    $cooldownPath = Join-Path $work 'cooldown.json'
    [System.IO.File]::WriteAllText($cooldownPath, (@{ schema_version=1; models=@{} } | ConvertTo-Json -Depth 10) + "`n")

    # fake allocation tests scripts
    $fakePassTests = Join-Path $work 'fake-pass-tests.ps1'
    [System.IO.File]::WriteAllText($fakePassTests, "Write-Host 'Summary: 1 passed, 0 failed'; exit 0`n")
    $fakeFailTests = Join-Path $work 'fake-fail-tests.ps1'
    [System.IO.File]::WriteAllText($fakeFailTests, "Write-Host 'Summary: 0 passed, 1 failed'; Write-Host 'FAIL: boom'; exit 1`n")

    function Run-Cfg {
        param([string[]]$ArgList, [switch]$ExpectFail)
        $out = & pwsh -NoLogo -NoProfile -File $script @ArgList 2>&1
        $code = $LASTEXITCODE
        $txt = ($out | ForEach-Object { [string]$_ }) -join "`n"
        return [pscustomobject]@{ exit_code=$code; text=$txt }
    }

    $common = @('-RegistryPath', $regPath, '-BucketsPath', $bucketsPath, '-OpencodeConfigPath', $opencodePath, '-CooldownStatePath', $cooldownPath, '-Now', '2026-12-27T00:00:00Z', '-AllocationTestsScript', $fakePassTests)

    # T01 show
    $r = Run-Cfg -ArgList (@('show') + $common)
    Assert 'T01 show exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    Assert 'T01 show prints free rotation' ($r.text -match 'Free rotation')
    Assert 'T01 show prints depth 1 chain' ($r.text -match 'Depth 1 chain')
    Assert 'T01 show prints depth 2 chain' ($r.text -match 'Depth 2 chain')
    Assert 'T01 show prints free-a' ($r.text -match 'opencode-go/free-a')

    # T02 free list
    $r = Run-Cfg -ArgList (@('free','list') + $common)
    Assert 'T02 free list exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)"
    Assert 'T02 free list shows free-b' ($r.text -match 'commandcode/free-b')

    # T03 free add success (mutating, -Yes)
    $r = Run-Cfg -ArgList (@('free','add','opencode-go/free-c','-Yes') + $common)
    Assert 'T03 free add exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    $b2 = Get-Content $bucketsPath -Raw | ConvertFrom-Json
    $models = @($b2.buckets.free.entries | ForEach-Object { $_.model })
    Assert 'T03 bucket contains free-c' ($models -contains 'opencode-go/free-c')
    $providers = @($b2.buckets.free.providers)
    Assert 'T03 providers still contain opencode-go' ($providers -contains 'opencode-go')
    $reg2 = Get-Content $regPath -Raw | ConvertFrom-Json
    $regEntry = @($reg2.entries | Where-Object { $_.provider -eq 'opencode-go' -and $_.model_id -eq 'free-c' } | Select-Object -First 1)
    Assert 'T03 registry entry created' ($null -ne $regEntry)
    Assert 'T03 registry entry eligible' ($regEntry.eligibility_status -eq 'infinite-quota')
    $bak = Get-ChildItem (Split-Path $bucketsPath) -Filter 'model-category-buckets.json.bak.*' -ErrorAction SilentlyContinue
    Assert 'T03 backup created' ($bak.Count -ge 1)

    # T04 free add refusal: bad model name
    $r = Run-Cfg -ArgList (@('free','add','not-a-model','-Yes') + $common)
    Assert 'T04 bad model refused' ($r.exit_code -ne 0)
    Assert 'T04 bad model message' ($r.text -match 'provider/model')

    # T05 free add refusal: denied umbrella provider opencode
    $r = Run-Cfg -ArgList (@('free','add','opencode/hy4-flash-free','-Yes') + $common)
    Assert 'T05 opencode umbrella refused' ($r.exit_code -ne 0)
    Assert 'T05 opencode umbrella message' ($r.text -match 'umbrella|denied')

    # T06 free remove
    $r = Run-Cfg -ArgList (@('free','remove','opencode-go/free-c','-Yes') + $common)
    Assert 'T06 free remove exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    $b3 = Get-Content $bucketsPath -Raw | ConvertFrom-Json
    $models3 = @($b3.buckets.free.entries | ForEach-Object { $_.model })
    Assert 'T06 free-c removed from bucket' (-not ($models3 -contains 'opencode-go/free-c'))
    $reg3 = Get-Content $regPath -Raw | ConvertFrom-Json
    $regEntry3 = @($reg3.entries | Where-Object { $_.provider -eq 'opencode-go' -and $_.model_id -eq 'free-c' } | Select-Object -First 1)
    Assert 'T06 registry entry marked ineligible' ($regEntry3.eligibility_status -eq 'ineligible')

    # T07 lead set / clear
    $r = Run-Cfg -ArgList (@('lead','set','opencode-go/hy4-flash','-Yes') + $common)
    Assert 'T07 lead set exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    $b4 = Get-Content $bucketsPath -Raw | ConvertFrom-Json
    Assert 'T07 lead set value' ($b4.lead.model -eq 'opencode-go/hy4-flash')
    $r = Run-Cfg -ArgList (@('lead','clear','-Yes') + $common)
    Assert 'T07b lead clear exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    $b5 = Get-Content $bucketsPath -Raw | ConvertFrom-Json
    Assert 'T07b lead cleared' ($null -eq $b5.lead)

    # T08 lead set refuses unknown model
    $r = Run-Cfg -ArgList (@('lead','set','opencode-go/nope','-Yes') + $common)
    Assert 'T08 unknown lead refused' ($r.exit_code -ne 0)
    Assert 'T08 unknown lead message' ($r.text -match 'not an existing bucket entry')

    # T09 provider deny/allow
    $r = Run-Cfg -ArgList (@('provider','deny','foo','-Yes') + $common)
    Assert 'T09 provider deny exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    $b6 = Get-Content $bucketsPath -Raw | ConvertFrom-Json
    Assert 'T09 foo denied' (@($b6.provider_policy.denied_providers) -contains 'foo')
    $r = Run-Cfg -ArgList (@('provider','allow','foo','-Yes') + $common)
    Assert 'T09b provider allow exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    $b7 = Get-Content $bucketsPath -Raw | ConvertFrom-Json
    Assert 'T09b foo allowed' (-not (@($b7.provider_policy.denied_providers) -contains 'foo'))

    # T10 pin set/clear
    $r = Run-Cfg -ArgList (@('pin','set','orchestrator','opencode-go/hy4-flash','-Yes') + $common)
    Assert 'T10 pin set exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    $o2 = Get-Content $opencodePath -Raw | ConvertFrom-Json
    Assert 'T10 pin set value' ($o2.agent.orchestrator.model -eq 'opencode-go/hy4-flash')
    $r = Run-Cfg -ArgList (@('pin','clear','orchestrator','-Yes') + $common)
    Assert 'T10b pin clear exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    $o3 = Get-Content $opencodePath -Raw | ConvertFrom-Json
    $orchModel = $o3.agent.orchestrator.PSObject.Properties['model']
    Assert 'T10b pin cleared' ($null -eq $orchModel)

    # T11 doctor detects stale registry
    $staleReg = Get-Content $regPath -Raw | ConvertFrom-Json
    $staleReg.retrieved_at = '2020-01-01T00:00:00Z'
    foreach ($e in $staleReg.entries) { $e.last_verified_at = '2020-01-01T00:00:00Z' }
    $staleRegPath = Join-Path $work 'stale-reg.json'
    [System.IO.File]::WriteAllText($staleRegPath, ($staleReg | ConvertTo-Json -Depth 20) + "`n")
    $staleCommon = @('-RegistryPath', $staleRegPath, '-BucketsPath', $bucketsPath, '-OpencodeConfigPath', $opencodePath, '-CooldownStatePath', $cooldownPath, '-Now', '2026-12-27T00:00:00Z', '-AllocationTestsScript', $fakePassTests)
    $r = Run-Cfg -ArgList (@('doctor') + $staleCommon)
    Assert 'T11 doctor stale exits 1' ($r.exit_code -eq 1) "exit=$($r.exit_code)"
    Assert 'T11 doctor reports stale' ($r.text -match 'stale')

    # T12 doctor detects drift (bucket entry missing from registry)
    $driftBuckets = Get-Content $bucketsPath -Raw | ConvertFrom-Json
    $driftBuckets.buckets.free.entries += [pscustomobject]@{ model='opencode-go/ghost'; provider='opencode-go'; variants=@(); default_variant=$null; cost_input_per_1m=0; cost_output_per_1m=0; source_url='x'; note='x' }
    $driftBucketsPath = Join-Path $work 'drift-buckets.json'
    [System.IO.File]::WriteAllText($driftBucketsPath, ($driftBuckets | ConvertTo-Json -Depth 40) + "`n")
    $driftCommon = @('-RegistryPath', $regPath, '-BucketsPath', $driftBucketsPath, '-OpencodeConfigPath', $opencodePath, '-CooldownStatePath', $cooldownPath, '-Now', '2026-12-27T00:00:00Z', '-AllocationTestsScript', $fakePassTests)
    $r = Run-Cfg -ArgList (@('doctor') + $driftCommon)
    Assert 'T12 doctor drift exits 1' ($r.exit_code -eq 1) "exit=$($r.exit_code)"
    Assert 'T12 doctor reports missing registry' ($r.text -match 'missing from registry')

    # T13 mutating verb refuses when allocation tests fail (no partial write)
    $before = Get-Content $bucketsPath -Raw
    $failCommon = @('-RegistryPath', $regPath, '-BucketsPath', $bucketsPath, '-OpencodeConfigPath', $opencodePath, '-CooldownStatePath', $cooldownPath, '-Now', '2026-12-27T00:00:00Z', '-AllocationTestsScript', $fakeFailTests)
    $r = Run-Cfg -ArgList (@('free','add','opencode-go/should-not-land','-Yes') + $failCommon)
    Assert 'T13 alloc test failure refused' ($r.exit_code -ne 0)
    $after = Get-Content $bucketsPath -Raw
    Assert 'T13 no partial write on alloc failure' ($before -eq $after)
    Assert 'T13 message mentions allocation tests' ($r.text -match 'allocation tests failed')

    # T14 mutating verb refuses on bad JSON buckets (no partial write)
    $badBucketsPath = Join-Path $work 'bad.json'
    [System.IO.File]::WriteAllText($badBucketsPath, '{not json')
    $badCommon = @('-RegistryPath', $regPath, '-BucketsPath', $badBucketsPath, '-OpencodeConfigPath', $opencodePath, '-CooldownStatePath', $cooldownPath, '-Now', '2026-12-27T00:00:00Z', '-AllocationTestsScript', $fakePassTests)
    $r = Run-Cfg -ArgList (@('lead','clear','-Yes') + $badCommon)
    Assert 'T14 bad JSON refused' ($r.exit_code -ne 0)
    Assert 'T14 bad JSON message' ($r.text -match 'invalid JSON')

    # T15 doctor detects opencode pin drift
    $driftOc = @{ agent = @{ orchestrator = @{ model='unknown-provider/nope' } } }
    $driftOcPath = Join-Path $work 'drift-oc.json'
    [System.IO.File]::WriteAllText($driftOcPath, ($driftOc | ConvertTo-Json -Depth 20) + "`n")
    $driftOcCommon = @('-RegistryPath', $regPath, '-BucketsPath', $bucketsPath, '-OpencodeConfigPath', $driftOcPath, '-CooldownStatePath', $cooldownPath, '-Now', '2026-12-27T00:00:00Z', '-AllocationTestsScript', $fakePassTests)
    $r = Run-Cfg -ArgList (@('doctor') + $driftOcCommon)
    Assert 'T15 doctor pin drift exits 1' ($r.exit_code -eq 1) "exit=$($r.exit_code)"
    Assert 'T15 doctor reports pin drift' ($r.text -match 'opencode pin')

} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "worker-model-config tests: $pass passed, $fail failed"
if ($fail -gt 0) { exit 1 }
exit 0