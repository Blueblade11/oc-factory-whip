[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$guardScript = Join-Path $PSScriptRoot 'paid-routing-guard.ps1'
$selectScript = Join-Path $PSScriptRoot 'worker-model-select.ps1'
$pass = 0; $fail = 0
function Assert { param([string]$Name,[bool]$Cond,[string]$Detail='')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" } else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('prg-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
# Hermetic configured-provider fixture (T1116/#1099): selector integration tests
# validate emitted candidates against opencode.json providers/models.
$prevModelConfig = $env:OPENCODE_FACTORY_MODEL_CONFIG
$modelCfgFixture = Join-Path $work 'opencode-model-config.json'
[System.IO.File]::WriteAllText($modelCfgFixture, '{"providers":{"opencode-go":{"models":{"safe-free":{},"hy4-flash":{}}},"basalt":{"models":{"qwen4-local":{}}},"vercel":{"models":{"expensive-model-a":{},"deepseek/deepseek-v4.1-flash-1214":{},"deepseek/deepseek-v4.1-flash":{},"deepseek/deepseek-v4-flash":{}}},"commandcode":{"models":{"expensive-model-b":{},"safe-paid-model":{},"deepseek/deepseek-v4.1-flash":{},"deepseek/deepseek-v4.1-flash-fast":{}}},"llama-local":{"models":{"qwen3.5-4b":{}}}}}')
$env:OPENCODE_FACTORY_MODEL_CONFIG = $modelCfgFixture

# --- fixture policy ---
$policyPath = Join-Path $work 'paid-routing-policy.json'
$policy = @{
    schema_version = '1.0'
    enforce_restricted_models = $true
    enforce_budgets = $true
    restricted_paid_models = @(
        'vercel/deepseek/deepseek-v4.1-flash-1214',
        'commandcode/deepseek/deepseek-v4.1-flash-fast'
    )
    restricted_model_patterns = @()
    per_task_paid_budget_usd = 1.0
    per_session_paid_budget_usd = 3.0
    daily_paid_budget_usd = 5.0
    daily_cost_alert_usd = 5.0
    median_prompt_threshold = 150000
} | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText($policyPath, $policy)

$statePath = Join-Path $work 'budget-state.json'
$ledgerPath = Join-Path $work 'paid-spend-ledger.json'
$dbPath = Join-Path $work 'opencode.db'
# T1105: daily budget is a UTC-day window; place fixture messages at 00:59:59Z
# (same UTC day as $nowMs) so the day query sees them while watchdog 24h still does.
$nowMs = 1776819600000 # fixed epoch ms (2026-04-22T01:00:00Z)

# --- fixture DB helper (python) ---
$mkDb = Join-Path $work 'mkdb.py'
$mkDbPy = @'
import sqlite3, json, sys
db = sys.argv[1]
cost = float(sys.argv[2])
median_prompt = int(sys.argv[3])
calls = int(sys.argv[4])
session_id = sys.argv[5] if len(sys.argv) > 5 else 'ses_test'
now_ms = int(sys.argv[6]) if len(sys.argv) > 6 else 1776816000000
con = sqlite3.connect(db)
con.execute("CREATE TABLE session_message (id TEXT, session_id TEXT, type TEXT, data TEXT, time_created INTEGER)")
con.execute("CREATE TABLE session_part (id TEXT, session_id TEXT, type TEXT, data TEXT, time_created INTEGER)")
for i in range(calls):
    p = median_prompt
    # vary a bit so median is stable
    if i % 2 == 0: p = median_prompt - 10
    else: p = median_prompt + 10
    if calls == 1: p = median_prompt
    data = {
        'cost': cost / calls if calls else 0,
        'tokens': { 'input': p, 'output': 10, 'reasoning': 0, 'cache': { 'read': 0, 'write': 0 } }
    }
    con.execute("INSERT INTO session_message VALUES (?,?,?,?,?)", (f'm{i}', session_id, 'assistant', json.dumps(data), now_ms - 1000))
con.commit()
con.close()
print('ok')
'@
[System.IO.File]::WriteAllText($mkDb, $mkDbPy)

function New-TestDb {
    param([double]$Cost, [int]$MedianPrompt, [int]$Calls, [string]$SessionId = 'ses_test', [string]$Path = $dbPath)
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    & python $mkDb $Path $Cost $MedianPrompt $Calls $SessionId $nowMs | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "failed to create test db $Path" }
}

# --- T01: guard blocks restricted model (vercel 1214) ---
New-TestDb -Cost 0.0 -MedianPrompt 1000 -Calls 1
$r = & $guardScript -Mode guard -Model 'vercel/deepseek/deepseek-v4.1-flash-1214#low' -PolicyPath $policyPath -StatePath $statePath -DbPath $dbPath -NowMs $nowMs -LedgerPath $ledgerPath -Json 2>&1 | Out-String
$exit = $LASTEXITCODE
$obj = $r | ConvertFrom-Json
Assert 'T01 restricted vercel-1214 exits 1' ($exit -eq 1) "exit=$exit"
Assert 'T01 blocked' ($obj.allowed -eq $false)
Assert 'T01 reason restricted_paid_route' ($obj.blocked_by -eq 'restricted_paid_route') "blocked_by=$($obj.blocked_by)"

# --- T02: guard blocks restricted model (commandcode flash-fast) ---
$r = & $guardScript -Mode guard -Model 'commandcode/deepseek/deepseek-v4.1-flash-fast#low' -PolicyPath $policyPath -StatePath $statePath -DbPath $dbPath -NowMs $nowMs -LedgerPath $ledgerPath -Json 2>&1 | Out-String
$exit = $LASTEXITCODE
$obj = $r | ConvertFrom-Json
Assert 'T02 restricted flash-fast exits 1' ($exit -eq 1) "exit=$exit"
Assert 'T02 blocked' ($obj.allowed -eq $false)
Assert 'T02 reason restricted_paid_route' ($obj.blocked_by -eq 'restricted_paid_route') "blocked_by=$($obj.blocked_by)"

# --- T03: guard allows non-restricted model ---
$r = & $guardScript -Mode guard -Model 'commandcode/deepseek/deepseek-v4.1-flash#low' -PolicyPath $policyPath -StatePath $statePath -DbPath $dbPath -NowMs $nowMs -LedgerPath $ledgerPath -Json 2>&1 | Out-String
$exit = $LASTEXITCODE
$obj = $r | ConvertFrom-Json
Assert 'T03 non-restricted exits 0' ($exit -eq 0) "exit=$exit out=$r"
Assert 'T03 allowed' ($obj.allowed -eq $true)

# --- T04: guard blocks on daily budget exceeded ---
New-TestDb -Cost 6.0 -MedianPrompt 1000 -Calls 2
$r = & $guardScript -Mode guard -Model 'commandcode/deepseek/deepseek-v4.1-flash#low' -PolicyPath $policyPath -StatePath $statePath -DbPath $dbPath -NowMs $nowMs -LedgerPath $ledgerPath -Json 2>&1 | Out-String
$exit = $LASTEXITCODE
$obj = $r | ConvertFrom-Json
Assert 'T04 daily budget exits 1' ($exit -eq 1) "exit=$exit"
Assert 'T04 blocked daily_budget_exceeded' ($obj.blocked_by -eq 'daily_budget_exceeded') "blocked_by=$($obj.blocked_by) reason=$($obj.reason)"

# --- T05: guard blocks on session budget exceeded ---
# daily under budget but session over: use DB with session-specific cost; daily budget set high via policy override
$policySession = @{
    schema_version = '1.0'
    enforce_restricted_models = $true
    enforce_budgets = $true
    restricted_paid_models = @('vercel/deepseek/deepseek-v4.1-flash-1214')
    restricted_model_patterns = @()
    per_task_paid_budget_usd = 10.0
    per_session_paid_budget_usd = 1.0
    daily_paid_budget_usd = 100.0
    daily_cost_alert_usd = 100.0
    median_prompt_threshold = 150000
} | ConvertTo-Json -Depth 10
$policySessionPath = Join-Path $work 'policy-session.json'
[System.IO.File]::WriteAllText($policySessionPath, $policySession)
New-TestDb -Cost 2.0 -MedianPrompt 1000 -Calls 2 -SessionId 'ses_budget'
$r = & $guardScript -Mode guard -Model 'commandcode/deepseek/deepseek-v4.1-flash#low' -SessionId 'ses_budget' -PolicyPath $policySessionPath -StatePath (Join-Path $work 'state2.json') -DbPath $dbPath -NowMs $nowMs -LedgerPath $ledgerPath -Json 2>&1 | Out-String
$exit = $LASTEXITCODE
$obj = $r | ConvertFrom-Json
Assert 'T05 session budget exits 1' ($exit -eq 1) "exit=$exit out=$r"
Assert 'T05 blocked session_budget_exceeded' ($obj.blocked_by -eq 'session_budget_exceeded') "blocked_by=$($obj.blocked_by) reason=$($obj.reason)"

# --- T06: guard blocks on task budget exceeded (state file) ---
$stateTaskPath = Join-Path $work 'state-task.json'
$taskState = @{ schema_version = '1.0'; tasks = @{ 'T920' = @{ cost_usd = 2.0; updated_at = '2026-12-26T00:00:00Z' } }; sessions = @{} } | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText($stateTaskPath, $taskState)
New-TestDb -Cost 0.0 -MedianPrompt 1000 -Calls 1
$r = & $guardScript -Mode guard -Model 'commandcode/deepseek/deepseek-v4.1-flash#low' -TaskId 'T920' -PolicyPath $policyPath -StatePath $stateTaskPath -DbPath $dbPath -NowMs $nowMs -LedgerPath $ledgerPath -Json 2>&1 | Out-String
$exit = $LASTEXITCODE
$obj = $r | ConvertFrom-Json
Assert 'T06 task budget exits 1' ($exit -eq 1) "exit=$exit out=$r"
Assert 'T06 blocked task_budget_exceeded' ($obj.blocked_by -eq 'task_budget_exceeded') "blocked_by=$($obj.blocked_by) reason=$($obj.reason)"

# --- T07: watchdog ALERT on cost ---
New-TestDb -Cost 7.5 -MedianPrompt 1000 -Calls 3
$r = & $guardScript -Mode watchdog -PolicyPath $policyPath -DbPath $dbPath -NowMs $nowMs -LedgerPath $ledgerPath -Hours 24 -Json 2>&1 | Out-String
$exit = $LASTEXITCODE
$obj = $r | ConvertFrom-Json
Assert 'T07 watchdog cost ALERT exit 1' ($exit -eq 1) "exit=$exit"
Assert 'T07 status ALERT' ($obj.status -eq 'ALERT') "status=$($obj.status)"
Assert 'T07 alerts mention cost' ((@($obj.alerts) -join ' ') -match 'cost') "alerts=$(@($obj.alerts) -join '|')"

# --- T08: watchdog ALERT on median prompt size ---
New-TestDb -Cost 1.0 -MedianPrompt 200000 -Calls 3
$r = & $guardScript -Mode watchdog -PolicyPath $policyPath -DbPath $dbPath -NowMs $nowMs -LedgerPath $ledgerPath -Hours 24 -Json 2>&1 | Out-String
$exit = $LASTEXITCODE
$obj = $r | ConvertFrom-Json
Assert 'T08 watchdog median ALERT exit 1' ($exit -eq 1) "exit=$exit"
Assert 'T08 status ALERT' ($obj.status -eq 'ALERT') "status=$($obj.status)"
Assert 'T08 alerts mention median' ((@($obj.alerts) -join ' ') -match 'median') "alerts=$(@($obj.alerts) -join '|')"

# --- T09: watchdog OK under thresholds ---
New-TestDb -Cost 1.0 -MedianPrompt 10000 -Calls 3
$r = & $guardScript -Mode watchdog -PolicyPath $policyPath -DbPath $dbPath -NowMs $nowMs -LedgerPath $ledgerPath -Hours 24 -Json 2>&1 | Out-String
$exit = $LASTEXITCODE
$obj = $r | ConvertFrom-Json
Assert 'T09 watchdog OK exit 0' ($exit -eq 0) "exit=$exit out=$r"
Assert 'T09 status OK' ($obj.status -eq 'OK') "status=$($obj.status)"

# --- T10: selector integration filters restricted paid routes ---
# Build a minimal host profile + registry so selector emits a chain containing a restricted model.
$regDir = Join-Path $work 'reg'
New-Item -ItemType Directory -Force -Path $regDir | Out-Null
# minimal infinite-quota registry with one free model
$infReg = @{
    schema_version = '1.0'
    retrieved_at = '2026-12-26T00:00:00Z'
    provider = 'opencode-go'
    entries = @(
        @{ model_id = 'safe-free'; eligibility_status = 'eligible'; quota_status = 'infinite'; zero_input_cost = $true; zero_output_cost = $true; context = 100000 }
    )
} | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText((Join-Path $regDir 'infinite-quota-registry.json'), $infReg)
$cheapReg = @{ schema_version='1.0'; audit_at='2026-12-26T00:00:00Z'; top_three=@() } | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText((Join-Path $regDir 'cheaper-models-audit.json'), $cheapReg)
# host profile with restricted model in depth1 chain (use non-deepseek names to avoid deepseek-gate side effects)
$hostProfile = @{
    schema_version = '1.0'
    name = 'test'
    free_rotation = @{ providers = @('opencode-go') }
    chains = @{
        depth1 = @('vercel/expensive-model-a', 'commandcode/expensive-model-b', 'commandcode/safe-paid-model')
        depth2 = @('commandcode/safe-paid-model')
        escalation = @('commandcode/safe-paid-model')
    }
    tiers = @{}
    local = @{ url='http://127.0.0.1:1'; api_key_file=''; providers=@(); gpu_providers=@(); resident_providers=@() }
    provider_health = @{ providers=@{}; gate=@{} }
} | ConvertTo-Json -Depth 10
$hpPath = Join-Path $work 'host-profile.json'
[System.IO.File]::WriteAllText($hpPath, $hostProfile)
$selPolicyPath = Join-Path $work 'sel-policy.json'
$selPolicy = @{
    schema_version = '1.0'
    enforce_restricted_models = $true
    enforce_budgets = $true
    restricted_paid_models = @('vercel/expensive-model-a', 'commandcode/expensive-model-b')
    restricted_model_patterns = @()
    per_task_paid_budget_usd = 10.0
    per_session_paid_budget_usd = 10.0
    daily_paid_budget_usd = 100.0
} | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText($selPolicyPath, $selPolicy)

$selOut = & $selectScript -Depth 1 -NoCategoryBuckets -RegistryDir $regDir -HostProfilePath $hpPath -Now '2026-12-26T12:00:00Z' -SkipLocalProbe -NoRotationAdvance -RotationStatePath (Join-Path $work 'rot.json') -CooldownStatePath (Join-Path $work 'cool.json') -ProviderHealthStatePath (Join-Path $work 'ph.json') -PaidRoutingPolicyPath $selPolicyPath -PaidRoutingStatePath $statePath -PaidRoutingDbPath $dbPath -PaidRoutingNowMs $nowMs -PaidSpendLedgerPath $ledgerPath 2>&1 | Out-String
$selExit = $LASTEXITCODE
$sel = $null
try { $sel = $selOut | ConvertFrom-Json } catch { }
Assert 'T10 selector exits 0' ($selExit -eq 0) "exit=$selExit out=$selOut"
if ($null -ne $sel) {
    $chain = @($sel.fallback_chain)
    Assert 'T10 restricted model A not in chain' (-not ($chain -contains 'vercel/expensive-model-a')) "chain=$($chain -join ',')"
    Assert 'T10 restricted model B not in chain' (-not ($chain -contains 'commandcode/expensive-model-b')) "chain=$($chain -join ',')"
    Assert 'T10 safe model remains in chain' ($chain -contains 'commandcode/safe-paid-model') "chain=$($chain -join ',')"
    Assert 'T10 paid_routing_guard present' ($null -ne $sel.paid_routing_guard)
    Assert 'T10 blocked_models recorded' (@($sel.paid_routing_guard.blocked_models).Count -ge 2) "blocked=$(@($sel.paid_routing_guard.blocked_models) -join ',')"
} else {
    Assert 'T10 selector JSON parsed' $false "out=$selOut"
}

# --- T11: selector -NoPaidRoutingGuard keeps restricted models (escape hatch) ---
$selOut2 = & $selectScript -Depth 1 -NoCategoryBuckets -RegistryDir $regDir -HostProfilePath $hpPath -Now '2026-12-26T12:00:00Z' -SkipLocalProbe -NoRotationAdvance -RotationStatePath (Join-Path $work 'rot2.json') -CooldownStatePath (Join-Path $work 'cool2.json') -ProviderHealthStatePath (Join-Path $work 'ph2.json') -PaidRoutingPolicyPath $selPolicyPath -NoPaidRoutingGuard 2>&1 | Out-String
$selExit2 = $LASTEXITCODE
$sel2 = $null
try { $sel2 = $selOut2 | ConvertFrom-Json } catch { }
Assert 'T11 selector exits 0 with -NoPaidRoutingGuard' ($selExit2 -eq 0) "exit=$selExit2 out=$selOut2"
if ($null -ne $sel2) {
    $chain2 = @($sel2.fallback_chain)
    Assert 'T11 restricted model remains when guard disabled' ($chain2 -contains 'vercel/expensive-model-a') "chain=$($chain2 -join ',')"
}

# --- T12: built-in fallback default aligns with the shipped policy shape ---
# T1138: the guard's Get-DefaultPolicy fallback must mirror
# docs/registries/worker-models/paid-routing-policy.json (including the
# TEMPORARY vercel budget exemption, owner directive 2026-12-31, #1132).
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$shippedPolicyPath = Join-Path $repoRoot 'docs\registries\worker-models\paid-routing-policy.json'
$shippedPolicy = Get-Content -LiteralPath $shippedPolicyPath -Raw | ConvertFrom-Json
$shippedRestricted = @($shippedPolicy.restricted_paid_models)
$shippedExempt = @($shippedPolicy.budget_exempt_models)
$guardText = [System.IO.File]::ReadAllText($guardScript)
# Extract the Get-DefaultPolicy hashtable literal and evaluate it in isolation.
$m = [regex]::Match($guardText, 'function Get-DefaultPolicy\s*\{[\s\S]*?return \[ordered\]@\{(?<body>.*?)\r?\n    \}\r?\n\}', [System.Text.RegularExpressions.RegexOptions]::Singleline)
Assert 'T12 Get-DefaultPolicy block located in guard source' ($m.Success)
$defaultPolicy = $null
if ($m.Success) { $defaultPolicy = Invoke-Expression ('[ordered]@{' + $m.Groups['body'].Value + '}') }
Assert 'T12 fallback restricted_paid_models mirrors shipped policy' ($null -ne $defaultPolicy -and (@($defaultPolicy.restricted_paid_models) -join ',') -eq (@($shippedRestricted) -join ',')) "fallback=$(@($defaultPolicy.restricted_paid_models) -join ',') shipped=$($shippedRestricted -join ',')"
Assert 'T12 fallback budget_exempt_models mirrors shipped policy' ($null -ne $defaultPolicy -and (@($defaultPolicy.budget_exempt_models) -join ',') -eq (@($shippedExempt) -join ',')) "fallback=$(@($defaultPolicy.budget_exempt_models) -join ',') shipped=$($shippedExempt -join ',')"
Assert 'T12 fallback carries the temporary vercel exemption and keeps commandcode-flash-fast restricted' ($null -ne $defaultPolicy -and -not (@($defaultPolicy.restricted_paid_models) -contains 'vercel/deepseek/deepseek-v4.1-flash-1214') -and (@($defaultPolicy.restricted_paid_models) -contains 'commandcode/deepseek/deepseek-v4.1-flash-fast') -and (@($defaultPolicy.budget_exempt_models) -contains 'vercel/deepseek/deepseek-v4.1-flash-1214')) "fallback-restricted=$(@($defaultPolicy.restricted_paid_models) -join ',') fallback-exempt=$(@($defaultPolicy.budget_exempt_models) -join ',')"

# --- T13: T1114 (#1097) hardening - no dead guard branch, no duplicated lock writer ---
Assert 'T13 no dead sessionSpend branch in guard source' (-not ($guardText -match '\$sessionSpend\b'))
$selectTextT13 = [System.IO.File]::ReadAllText($selectScript)
Assert 'T13 selector uses shared ledger helper (no duplicated lock/drop writer)' (($selectTextT13 -match 'paid-spend-ledger-lib\.ps1') -and (-not ($selectTextT13 -match 'FileMode\]::OpenOrCreate')))
Assert 'T13 guard lock-wait delegates to shared helper' (($guardText -match 'Invoke-PaidLedgerLocked') -and (-not ($guardText -match 'FileMode\]::OpenOrCreate')))

# cleanup
$env:OPENCODE_FACTORY_MODEL_CONFIG = $prevModelConfig
Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host ("RESULT: {0} passed, {1} failed" -f $pass, $fail)
if ($fail -gt 0) { exit 1 }
exit 0
