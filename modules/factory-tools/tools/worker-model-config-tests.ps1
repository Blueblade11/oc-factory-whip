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
# Hermetic home (T1105 integration): keep the host OpenCode spend DB out of the
# selector invocations so the paid-routing budget guard cannot trip or write
# the repo paid-spend ledger.
$origUserProfile = $env:USERPROFILE
$env:USERPROFILE = Join-Path $work 'fake-home'
New-Item -ItemType Directory -Force -Path $env:USERPROFILE | Out-Null
# Hermetic configured-provider fixture (T1116/#1099): selector integration tests
# validate emitted candidates against opencode.json providers/models.
$prevModelConfig = $env:OPENCODE_FACTORY_MODEL_CONFIG
$modelCfgFixture = Join-Path $work 'opencode-model-config.json'
[System.IO.File]::WriteAllText($modelCfgFixture, '{"providers":{"opencode-go":{"models":{"free-a":{},"free-b":{},"free-c":{},"free-z":{},"ghost":{},"hy4-flash":{},"nope":{},"should-not-land":{}}},"commandcode":{"models":{"free-b":{}}},"basalt":{"models":{"qwen4-local":{}}},"opencode":{"models":{"hy4-flash-free":{}}},"vercel":{"models":{"deepseek/deepseek-v4.1-flash":{}}}}}')
$env:OPENCODE_FACTORY_MODEL_CONFIG = $modelCfgFixture
try {
    # fixtures
    $regDir = Join-Path $work 'reg'
    New-Item -ItemType Directory -Force -Path $regDir | Out-Null
    $registry = @{
        schema_version='1.0'; generated_at='2026-12-27T00:00:00Z'; retrieved_at='2026-12-27T00:00:00Z'; max_age_days=7
        source_urls=@('https://example.test/models'); entries=@(
            @{ model_id='free-a'; provider='opencode-go'; type='chat'; eligibility_status='eligible'; cost_input_per_1m=0; cost_output_per_1m=0; monthly_usage=$null; source_urls=@('https://example.test'); evidence='fixture'; retrieved_at='2026-12-27T00:00:00Z'; last_verified_at='2026-12-27T00:00:00Z'; caveats=@(); docs_corroboration=$null },
            @{ model_id='free-b'; provider='commandcode'; type='chat'; eligibility_status='eligible'; cost_input_per_1m=0; cost_output_per_1m=0; monthly_usage=$null; source_urls=@('https://example.test'); evidence='fixture'; retrieved_at='2026-12-27T00:00:00Z'; last_verified_at='2026-12-27T00:00:00Z'; caveats=@(); docs_corroboration=$null }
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
                @{ model='vercel/deepseek/deepseek-v4.1-flash'; provider='vercel'; variants=@('none','low','high','max'); default_variant='none'; cost_input_per_1m=0.3; cost_output_per_1m=1.2; source_url='https://example.test' }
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
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $out = & pwsh -NoLogo -NoProfile -File $script @ArgList 2>&1 } finally { $ErrorActionPreference = $prevEap }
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
    Assert 'T03 registry entry eligible' ($regEntry.eligibility_status -eq 'eligible')
    $bak = Get-ChildItem (Split-Path $bucketsPath) -Filter 'model-category-buckets.json.bak.*' -ErrorAction SilentlyContinue
    Assert 'T03 backup created' ($bak.Count -ge 1)

    # T04 free add refusal: bad model name
    $r = Run-Cfg -ArgList (@('free','add','not-a-model','-Yes') + $common)
    Assert 'T04 bad model refused' ($r.exit_code -ne 0)
    Assert 'T04 bad model message' ($r.text -match 'provider/model')

    # T05 free add refusal: denied provider opencode per provider_policy
    $r = Run-Cfg -ArgList (@('free','add','opencode/hy4-flash-free','-Yes') + $common)
    Assert 'T05 opencode denied refused' ($r.exit_code -ne 0)
    Assert 'T05 opencode denied message' ($r.text -match 'denied')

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
    $r = Run-Cfg -ArgList (@('lead','set','opencode-go/free-a','-Yes') + $common)
    Assert 'T07 lead set exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    $b4 = Get-Content $bucketsPath -Raw | ConvertFrom-Json
    Assert 'T07 lead set value' ($b4.lead.model -eq 'opencode-go/free-a')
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
    $r = Run-Cfg -ArgList (@('pin','set','orchestrator','opencode-go/free-a','-Yes') + $common)
    Assert 'T10 pin set exits 0' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    $o2 = Get-Content $opencodePath -Raw | ConvertFrom-Json
    Assert 'T10 pin set value' ($o2.agent.orchestrator.model -eq 'opencode-go/free-a')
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

    # T16 (D1) selector preview reads STAGED registry (not real registry).
    # Real registry has free-a as ineligible + no cheap/local buckets => preview would fail if it read real registry.
    # Staged mutation (free add opencode-go/free-a) makes it eligible => preview succeeds only when staged registry is read.
    $d1Dir = Join-Path $work 'd1'
    New-Item -ItemType Directory -Force -Path $d1Dir | Out-Null
    $d1Registry = @{
        schema_version='1.0'; generated_at='2026-12-27T00:00:00Z'; retrieved_at='2026-12-27T00:00:00Z'; max_age_days=7
        source_urls=@('https://example.test/models'); entries=@(
            @{ model_id='free-a'; provider='opencode-go'; type='chat'; eligibility_status='ineligible'; cost_input_per_1m=0; cost_output_per_1m=0; monthly_usage=$null; source_urls=@('https://example.test'); evidence='fixture'; retrieved_at='2026-12-27T00:00:00Z'; last_verified_at='2026-12-27T00:00:00Z'; caveats=@(); docs_corroboration=$null }
        )
    }
    $d1RegPath = Join-Path $d1Dir 'infinite-quota-registry.json'
    [System.IO.File]::WriteAllText($d1RegPath, ($d1Registry | ConvertTo-Json -Depth 20) + "`n")
    $d1Buckets = @{
        schema_version='1.0'; policy='test'; approved_at='2026-12-27'; order=@('free','local','cheap')
        refresh = @{ mode='test'; procedure='test'; sources=@('https://example.test') }
        hard_environment_facts = @('test fact')
        provider_policy = @{ denied_providers=@('opencode'); note='test' }
        buckets = @{
            free = @{ approved='test'; providers=@('opencode-go'); entries=@(
                @{ model='opencode-go/free-a'; provider='opencode-go'; variants=@(); default_variant=$null; cost_input_per_1m=0; cost_output_per_1m=0; source_url='https://example.test'; note='fixture' }
            ) }
            cheap = @{ approved='test'; entries=@(); fallback_entries=@() }
            local = @{ approved='test'; entries=@() }
        }
    }
    $d1BucketsPath = Join-Path $d1Dir 'model-category-buckets.json'
    [System.IO.File]::WriteAllText($d1BucketsPath, ($d1Buckets | ConvertTo-Json -Depth 40) + "`n")
    $d1Oc = Join-Path $d1Dir 'opencode.json'
    [System.IO.File]::WriteAllText($d1Oc, (@{ agent = @{} } | ConvertTo-Json -Depth 10) + "`n")
    $d1Common = @('-RegistryPath', $d1RegPath, '-BucketsPath', $d1BucketsPath, '-OpencodeConfigPath', $d1Oc, '-CooldownStatePath', $cooldownPath, '-Now', '2026-12-27T00:00:00Z', '-AllocationTestsScript', $fakePassTests)
    $r = Run-Cfg -ArgList (@('free','add','opencode-go/free-a','-Yes') + $d1Common)
    Assert 'T16 D1 staged registry previewed (command succeeds)' ($r.exit_code -eq 0) "exit=$($r.exit_code)`n$($r.text)"
    $d1RegAfter = Get-Content $d1RegPath -Raw | ConvertFrom-Json
    $d1Entry = @($d1RegAfter.entries | Where-Object { $_.provider -eq 'opencode-go' -and $_.model_id -eq 'free-a' } | Select-Object -First 1)
    Assert 'T16 D1 real registry updated to eligible after staged-preview success' ($d1Entry.eligibility_status -eq 'eligible')
    Assert 'T16 D1 selector preview reported selected model' ($r.text -match 'selected_model' -or $r.text -match 'opencode-go/free-a')

    # T17 (D1 negative) failing preview blocks write (no partial write)
    $d1nDir = Join-Path $work 'd1n'
    New-Item -ItemType Directory -Force -Path $d1nDir | Out-Null
    $d1nReg = @{ schema_version='1.0'; generated_at='2026-12-27T00:00:00Z'; retrieved_at='2026-12-27T00:00:00Z'; max_age_days=7; source_urls=@(); entries=@() }
    $d1nRegPath = Join-Path $d1nDir 'infinite-quota-registry.json'
    [System.IO.File]::WriteAllText($d1nRegPath, ($d1nReg | ConvertTo-Json -Depth 20) + "`n")
    $d1nBuckets = @{
        schema_version='1.0'; policy='test'; approved_at='2026-12-27'; order=@('free','local','cheap')
        refresh = @{ mode='test'; procedure='test'; sources=@() }; hard_environment_facts=@(); provider_policy=@{ denied_providers=@('opencode') }
        buckets = @{ free=@{approved='test';providers=@();entries=@()}; cheap=@{approved='test';entries=@();fallback_entries=@()}; local=@{approved='test';entries=@()} }
    }
    $d1nBucketsPath = Join-Path $d1nDir 'model-category-buckets.json'
    [System.IO.File]::WriteAllText($d1nBucketsPath, ($d1nBuckets | ConvertTo-Json -Depth 40) + "`n")
    $d1nOc = Join-Path $d1nDir 'opencode.json'
    [System.IO.File]::WriteAllText($d1nOc, (@{ agent = @{} } | ConvertTo-Json -Depth 10) + "`n")
    $beforeD1nReg = Get-Content $d1nRegPath -Raw
    $beforeD1nBuckets = Get-Content $d1nBucketsPath -Raw
    $fakeFailSelector = Join-Path $work 'fake-fail-selector.ps1'
    [System.IO.File]::WriteAllText($fakeFailSelector, "Write-Output '{`"selected_model`":null,`"fallback_chain`":[]}'; exit 1`n")
    $d1nCommon = @('-RegistryPath', $d1nRegPath, '-BucketsPath', $d1nBucketsPath, '-OpencodeConfigPath', $d1nOc, '-CooldownStatePath', $cooldownPath, '-Now', '2026-12-27T00:00:00Z', '-AllocationTestsScript', $fakePassTests, '-SelectorScript', $fakeFailSelector)
    $r = Run-Cfg -ArgList (@('free','add','opencode-go/free-z','-Yes') + $d1nCommon)
    Assert 'T17 D1 failing preview blocks write (exit nonzero)' ($r.exit_code -ne 0) "exit=$($r.exit_code)"
    Assert 'T17 D1 no partial write to registry on preview fail' ((Get-Content $d1nRegPath -Raw) -eq $beforeD1nReg)
    Assert 'T17 D1 no partial write to buckets on preview fail' ((Get-Content $d1nBucketsPath -Raw) -eq $beforeD1nBuckets)

    # T18 (D2) mid-commit failure leaves no partial state (rollback or no-commit).
    # Lock the registry target with an exclusive handle so Move-Item cannot replace it.
    # Regardless of move order, both targets must end in pre-mutation state (no divergence).
    $d2Dir = Join-Path $work 'd2'
    New-Item -ItemType Directory -Force -Path $d2Dir | Out-Null
    $d2Reg = @{
        schema_version='1.0'; generated_at='2026-12-27T00:00:00Z'; retrieved_at='2026-12-27T00:00:00Z'; max_age_days=7
        source_urls=@('https://example.test/models'); entries=@(
            @{ model_id='free-a'; provider='opencode-go'; type='chat'; eligibility_status='eligible'; cost_input_per_1m=0; cost_output_per_1m=0; monthly_usage=$null; source_urls=@('https://example.test'); evidence='fixture'; retrieved_at='2026-12-27T00:00:00Z'; last_verified_at='2026-12-27T00:00:00Z'; caveats=@(); docs_corroboration=$null }
        )
    }
    $d2RegPath = Join-Path $d2Dir 'infinite-quota-registry.json'
    [System.IO.File]::WriteAllText($d2RegPath, (($d2Reg | ConvertTo-Json -Depth 20) + "`n"))
    $d2Buckets = @{
        schema_version='1.0'; policy='test'; approved_at='2026-12-27'; order=@('free','local','cheap')
        refresh = @{ mode='test'; procedure='test'; sources=@('https://example.test') }; hard_environment_facts=@('test fact')
        provider_policy = @{ denied_providers=@('opencode'); note='test' }
        buckets = @{
            free = @{ approved='test'; providers=@('opencode-go'); entries=@(
                @{ model='opencode-go/free-a'; provider='opencode-go'; variants=@(); default_variant=$null; cost_input_per_1m=0; cost_output_per_1m=0; source_url='https://example.test'; note='fixture' }
            ) }
            cheap = @{ approved='test'; entries=@(); fallback_entries=@() }
            local = @{ approved='test'; entries=@() }
        }
    }
    $d2BucketsPath = Join-Path $d2Dir 'model-category-buckets.json'
    [System.IO.File]::WriteAllText($d2BucketsPath, (($d2Buckets | ConvertTo-Json -Depth 40) + "`n"))
    $d2Oc = Join-Path $d2Dir 'opencode.json'
    [System.IO.File]::WriteAllText($d2Oc, (@{ agent = @{} } | ConvertTo-Json -Depth 10) + "`n")
    $beforeD2Buckets = Get-Content $d2BucketsPath -Raw
    $beforeD2Reg = Get-Content $d2RegPath -Raw
    # Lock registry target so backup can read it but Move-Item cannot replace it (mid-commit failure).
    $lock = [System.IO.File]::Open($d2RegPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
    try {
        $d2Common = @('-RegistryPath', $d2RegPath, '-BucketsPath', $d2BucketsPath, '-OpencodeConfigPath', $d2Oc, '-CooldownStatePath', $cooldownPath, '-Now', '2026-12-27T00:00:00Z', '-AllocationTestsScript', $fakePassTests)
        $r = Run-Cfg -ArgList (@('free','add','opencode-go/free-a','-Yes') + $d2Common)
    } finally {
        $lock.Dispose()
    }
    Assert 'T18 D2 commit failure exits nonzero' ($r.exit_code -ne 0) "exit=$($r.exit_code)`n$($r.text)"
    $afterD2Buckets = Get-Content $d2BucketsPath -Raw
    $afterD2Reg = Get-Content $d2RegPath -Raw
    Assert 'T18 D2 buckets unchanged after failed commit (no partial state)' ($afterD2Buckets -eq $beforeD2Buckets)
    Assert 'T18 D2 registry unchanged after failed commit (no partial state)' ($afterD2Reg -eq $beforeD2Reg)
    Assert 'T18 D2 error indicates commit failure/rollback' ($r.text -match 'commit failed|rolled back|no partial state|manual recovery')

} finally {
    $env:USERPROFILE = $origUserProfile
    $env:OPENCODE_FACTORY_MODEL_CONFIG = $prevModelConfig
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "worker-model-config tests: $pass passed, $fail failed"
if ($fail -gt 0) { exit 1 }
exit 0