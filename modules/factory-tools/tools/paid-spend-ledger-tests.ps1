[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
# T1105 (#1080): deterministic $5/day paid-model spend cap (owner decision D-251).
# Hermetic tests: UTC-day ledger (rollover, per-provider attribution,
# concurrency, exceed -> paid refused + free/local fallback with recorded
# reason, headroom report, DB UTC-day merge). PS 5.1 + PS 7 compatible.
$guardScript = Join-Path $PSScriptRoot 'paid-routing-guard.ps1'
$selectScript = Join-Path $PSScriptRoot 'worker-model-select.ps1'
$pass = 0; $fail = 0
function Assert { param([string]$Name,[bool]$Cond,[string]$Detail='')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" } else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('psl-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
# Hermetic configured-provider fixture (T1116/#1099): selector integration tests
# validate emitted candidates against opencode.json providers/models.
$prevModelConfig = $env:OPENCODE_FACTORY_MODEL_CONFIG
$modelCfgFixture = Join-Path $work 'opencode-model-config.json'
[System.IO.File]::WriteAllText($modelCfgFixture, '{"providers":{"opencode-go":{"models":{"safe-free":{},"hy4-flash":{}}},"paidprov":{"models":{"paid-model":{}}},"localprov":{"models":{"local-model":{}}},"vercel":{"models":{"deepseek/deepseek-v4.1-flash-1214":{}}},"commandcode":{"models":{"deepseek/deepseek-v4.1-flash":{}}},"deepseek":{"models":{"deepseek-v4.1-flash":{},"deepseek-v4.1-flash-1214":{}}},"basalt":{"models":{"qwen4-local":{}}}}}')
$env:OPENCODE_FACTORY_MODEL_CONFIG = $modelCfgFixture

# --- fixture policy ---
$policyPath = Join-Path $work 'paid-routing-policy.json'
$policy = @{
    schema_version = '1.0'
    enforce_restricted_models = $true
    enforce_budgets = $true
    restricted_paid_models = @('vercel/deepseek/deepseek-v4.1-flash-1214')
    restricted_model_patterns = @()
    per_task_paid_budget_usd = 1.0
    per_session_paid_budget_usd = 3.0
    daily_paid_budget_usd = 5.0
    daily_cost_alert_usd = 5.0
    median_prompt_threshold = 150000
} | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText($policyPath, $policy)
$statePath = Join-Path $work 'budget-state.json'
$missingDb = Join-Path $work 'no-db.sqlite'

# Fixed UTC epochs: day1 = 2026-04-22T01:00:00Z; day2 = day1 + 24h.
$day1Start = [long]1776816000000
$day1 = [long]($day1Start + 3600000)
$day2Start = [long]($day1Start + 86400000)
$day2 = [long]($day2Start + 3600000)
$day1Key = '2026-04-22'
$day2Key = '2026-04-23'

function Invoke-Guard {
    param([string[]]$GuardArgs)
    # Translate a flat '-Name value' token list into a splat hashtable (array
    # splatting would bind tokens positionally). Standalone '-Flag' = switch.
    $splat = @{}
    for ($i = 0; $i -lt $GuardArgs.Count; $i++) {
        $tok = [string]$GuardArgs[$i]
        if ($tok -match '^-([A-Za-z][A-Za-z0-9]*)$') {
            $name = $Matches[1]
            $next = if (($i + 1) -lt $GuardArgs.Count) { [string]$GuardArgs[$i + 1] } else { $null }
            if ($null -ne $next -and -not ($next -match '^-[A-Za-z]')) {
                $splat[$name] = $next
                $i++
            } else {
                $splat[$name] = $true
            }
        }
    }
    $out = & $guardScript @splat 2>&1 | Out-String
    return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Text = $out }
}

# --- T01: UTC-day rollover (per-day accumulation, no bleed across midnight) ---
$ledgerPath = Join-Path $work 'ledger-rollover.json'
$r1 = Invoke-Guard @('-Mode','record','-Model','commandcode/deepseek/deepseek-v4.1-flash','-RecordCostUsd','4.0','-LedgerPath',$ledgerPath,'-NowMs',[string]$day1,'-PolicyPath',$policyPath,'-Json')
$r2 = Invoke-Guard @('-Mode','record','-Model','vercel/deepseek/deepseek-v4.1-flash-1214','-RecordCostUsd','4.0','-LedgerPath',$ledgerPath,'-NowMs',[string]$day2,'-PolicyPath',$policyPath,'-Json')
$o1 = $r1.Text | ConvertFrom-Json; $o2 = $r2.Text | ConvertFrom-Json
Assert 'T01 day1 record ok' ($r1.ExitCode -eq 0 -and $o1.ok -and $o1.day -eq $day1Key) "exit=$($r1.ExitCode) day=$($o1.day)"
Assert 'T01 day2 record ok' ($r2.ExitCode -eq 0 -and $o2.ok -and $o2.day -eq $day2Key) "exit=$($r2.ExitCode) day=$($o2.day)"
Assert 'T01 day1 total = 4.0' ([double]$o1.spend.daily_usd -eq 4.0) "daily=$($o1.spend.daily_usd)"
Assert 'T01 day2 total = 4.0 (rolled, not 8.0)' ([double]$o2.spend.daily_usd -eq 4.0) "daily=$($o2.spend.daily_usd)"
$ledgerRaw = [System.IO.File]::ReadAllText($ledgerPath) | ConvertFrom-Json
$dayKeys = @($ledgerRaw.days.PSObject.Properties.Name)
Assert 'T01 ledger has both UTC day keys' (($dayKeys -contains $day1Key) -and ($dayKeys -contains $day2Key)) "keys=$($dayKeys -join ',')"

# --- T02: day boundary is exactly UTC midnight ---
$r = Invoke-Guard @('-Mode','record','-Model','commandcode/deepseek/deepseek-v4.1-flash','-RecordCostUsd','0.5','-LedgerPath',$ledgerPath,'-NowMs',[string]($day2Start - 1),'-PolicyPath',$policyPath,'-Json')
$o = $r.Text | ConvertFrom-Json
Assert 'T02 23:59:59.999Z lands on prior UTC day' ($o.day -eq $day1Key -and [double]$o.spend.daily_usd -eq 4.5) "day=$($o.day) daily=$($o.spend.daily_usd)"
$r = Invoke-Guard @('-Mode','record','-Model','commandcode/deepseek/deepseek-v4.1-flash','-RecordCostUsd','0.25','-LedgerPath',$ledgerPath,'-NowMs',[string]$day2Start,'-PolicyPath',$policyPath,'-Json')
$o = $r.Text | ConvertFrom-Json
Assert 'T02 00:00:00.000Z lands on new UTC day' ($o.day -eq $day2Key -and [double]$o.spend.daily_usd -eq 4.25) "day=$($o.day) daily=$($o.spend.daily_usd)"

# --- T03: per-provider attribution on the ledger day ---
$r = Invoke-Guard @('-Mode','report','-LedgerPath',$ledgerPath,'-NowMs',[string]$day1,'-PolicyPath',$policyPath,'-DbPath',$missingDb,'-Json')
$rep = $r.Text | ConvertFrom-Json
Assert 'T03 day1 spent 4.5 cap 5.0 remaining 0.5' ([double]$rep.spent_usd -eq 4.5 -and [double]$rep.cap_usd -eq 5.0 -and [double]$rep.remaining_usd -eq 0.5) "spent=$($rep.spent_usd) cap=$($rep.cap_usd) rem=$($rep.remaining_usd)"
Assert 'T03 day1 headroom state' ($rep.headroom_state -eq 'HEADROOM' -and $r.ExitCode -eq 0) "state=$($rep.headroom_state) exit=$($r.ExitCode)"
Assert 'T03 day1 provider commandcode=4.5' ([double]$rep.providers.commandcode -eq 4.5) "providers=$($rep.providers | ConvertTo-Json -Compress)"
Assert 'T03 day1 report exposes spend sources' (@($rep.spend_sources | Where-Object { $_.source -eq 'paid-spend-ledger' }).Count -ge 1) "sources=$(@($rep.spend_sources | ForEach-Object { $_.source }) -join ',')"

# --- T04: exceed ceiling -> guard refuses paid model, reason recorded (no DB needed) ---
$r = Invoke-Guard @('-Mode','record','-Model','commandcode/deepseek/deepseek-v4.1-flash','-RecordCostUsd','0.75','-LedgerPath',$ledgerPath,'-NowMs',[string]$day1,'-PolicyPath',$policyPath,'-Json')
$o = $r.Text | ConvertFrom-Json
Assert 'T04 day1 now exceeded (5.25)' ([double]$o.spend.daily_usd -eq 5.25 -and $o.spend.exceeded -eq $true) "daily=$($o.spend.daily_usd) exceeded=$($o.spend.exceeded)"
$r = Invoke-Guard @('-Mode','guard','-Model','commandcode/deepseek/deepseek-v4.1-flash','-PolicyPath',$policyPath,'-StatePath',$statePath,'-LedgerPath',$ledgerPath,'-DbPath',$missingDb,'-NowMs',[string]$day1,'-Json')
$g = $r.Text | ConvertFrom-Json
Assert 'T04 guard refuses paid model past ceiling (exit 1)' ($r.ExitCode -eq 1 -and $g.allowed -eq $false) "exit=$($r.ExitCode) allowed=$($g.allowed)"
Assert 'T04 blocked_by daily_budget_exceeded' ($g.blocked_by -eq 'daily_budget_exceeded') "blocked_by=$($g.blocked_by) reason=$($g.reason)"
Assert 'T04 reason names UTC day + amount' (($g.reason -match $day1Key) -and ($g.reason -match '5\.25')) "reason=$($g.reason)"
Assert 'T04 guard daily_usd/ledger_usd = 5.25' ([double]$g.spend.daily_usd -eq 5.25 -and [double]$g.spend.ledger_usd -eq 5.25) "daily=$($g.spend.daily_usd) ledger=$($g.spend.ledger_usd)"
$r = Invoke-Guard @('-Mode','report','-LedgerPath',$ledgerPath,'-NowMs',[string]$day1,'-PolicyPath',$policyPath,'-DbPath',$missingDb,'-Json')
$rep = $r.Text | ConvertFrom-Json
Assert 'T04 report exit 1 + EXCEEDED' ($r.ExitCode -eq 1 -and $rep.exceeded -eq $true -and $rep.headroom_state -eq 'EXCEEDED' -and [double]$rep.remaining_usd -eq 0) "exit=$($r.ExitCode) state=$($rep.headroom_state) rem=$($rep.remaining_usd)"

# --- T05: under ceiling next UTC day -> paid allowed, headroom reported ---
$r = Invoke-Guard @('-Mode','guard','-Model','commandcode/deepseek/deepseek-v4.1-flash','-PolicyPath',$policyPath,'-StatePath',$statePath,'-LedgerPath',$ledgerPath,'-DbPath',$missingDb,'-NowMs',[string]$day2,'-Json')
$g = $r.Text | ConvertFrom-Json
Assert 'T05 new UTC day allows paid model (exit 0)' ($r.ExitCode -eq 0 -and $g.allowed -eq $true) "exit=$($r.ExitCode) reason=$($g.reason)"
Assert 'T05 day2 spend 4.25 + remaining 0.75 reported' ([double]$g.spend.daily_usd -eq 4.25) "daily=$($g.spend.daily_usd)"
$r = Invoke-Guard @('-Mode','report','-LedgerPath',$ledgerPath,'-NowMs',[string]$day2,'-PolicyPath',$policyPath,'-DbPath',$missingDb,'-Json')
$rep = $r.Text | ConvertFrom-Json
Assert 'T05 day2 report HEADROOM exit 0 remaining 0.75' ($r.ExitCode -eq 0 -and $rep.headroom_state -eq 'HEADROOM' -and [double]$rep.remaining_usd -eq 0.75) "exit=$($r.ExitCode) state=$($rep.headroom_state) rem=$($rep.remaining_usd)"

# --- T06: concurrency - parallel recorders never lose an event ---
$ledgerConc = Join-Path $work 'ledger-concurrent.json'
$hostExe = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh' } else { 'powershell' }
$procs = @()
$logs = @()
for ($i = 0; $i -lt 8; $i++) {
    $log = Join-Path $work "conc-$i.log"
    $logs += $log
    $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$guardScript`" -Mode record -Model `"commandcode/deepseek/deepseek-v4.1-flash`" -RecordCostUsd 0.25 -LedgerPath `"$ledgerConc`" -NowMs $day1 -PolicyPath `"$policyPath`" -Json"
    $procs += Start-Process -FilePath $hostExe -ArgumentList $argLine -NoNewWindow -PassThru -RedirectStandardOutput $log -RedirectStandardError ($log + '.err')
}
foreach ($p in $procs) { $p.WaitForExit(30000) | Out-Null }
$r = Invoke-Guard @('-Mode','report','-LedgerPath',$ledgerConc,'-NowMs',[string]$day1,'-PolicyPath',$policyPath,'-DbPath',$missingDb,'-Json')
$rep = $r.Text | ConvertFrom-Json
Assert 'T06 concurrent ledger total = 2.0 (8 x 0.25)' ([double]$rep.spent_usd -eq 2.0) "spent=$($rep.spent_usd)"
Assert 'T06 concurrent ledger event count = 8' ([int]$rep.ledger.events -eq 8) "events=$($rep.ledger.events)"
Assert 'T06 concurrent provider total = 2.0' ([double]$rep.providers.commandcode -eq 2.0) "providers=$($rep.providers | ConvertTo-Json -Compress)"
$errLogs = @($logs | ForEach-Object { $_ + '.err' } | Where-Object { (Test-Path $_) -and ((Get-Item $_).Length -gt 0) })
Assert 'T06 no child process errors' ($errLogs.Count -eq 0) "errs=$($errLogs -join ',')"

# --- T07: DB UTC-day window + per-provider attribution + rollover exclusion ---
$dbPath = Join-Path $work 'opencode.db'
$mkDb = Join-Path $work 'mkdb-day.py'
$mkDbPy = @'
import sqlite3, json, sys
db = sys.argv[1]
day1_start = int(sys.argv[2])
con = sqlite3.connect(db)
con.execute("CREATE TABLE session_message (id TEXT, session_id TEXT, type TEXT, data TEXT, time_created INTEGER)")
rows = [
    ('m1', 'ses_a', 'assistant', {'cost': 2.0, 'model': {'id': 'deepseek/deepseek-v4.1-flash-1214', 'providerID': 'vercel'}, 'tokens': {'input': 1000, 'cache': {'read': 0, 'write': 0}}}, day1_start + 12 * 3600 * 1000),
    ('m2', 'ses_b', 'assistant', {'cost': 1.5, 'model': {'id': 'deepseek/deepseek-v4.1-flash', 'providerID': 'commandcode'}, 'tokens': {'input': 2000, 'cache': {'read': 0, 'write': 0}}}, day1_start + 12 * 3600 * 1000 + 1000),
    ('m3', 'ses_c', 'assistant', {'cost': 3.0, 'model': {'id': 'deepseek/deepseek-v4.1-flash-1214', 'providerID': 'vercel'}, 'tokens': {'input': 3000, 'cache': {'read': 0, 'write': 0}}}, day1_start - 3600 * 1000),
]
for mid, sid, typ, data, t in rows:
    con.execute("INSERT INTO session_message VALUES (?,?,?,?,?)", (mid, sid, typ, json.dumps(data), t))
con.commit()
con.close()
print('ok')
'@
[System.IO.File]::WriteAllText($mkDb, $mkDbPy)
& python $mkDb $dbPath ([string]$day1Start) | Out-Null
if ($LASTEXITCODE -ne 0) { throw 'failed to build fixture db' }
$ledgerDb = Join-Path $work 'ledger-db.json'
$r = Invoke-Guard @('-Mode','guard','-Model','commandcode/deepseek/deepseek-v4.1-flash','-PolicyPath',$policyPath,'-StatePath',$statePath,'-LedgerPath',$ledgerDb,'-DbPath',$dbPath,'-NowMs',[string]$day1,'-Json')
$g = $r.Text | ConvertFrom-Json
Assert 'T07 DB UTC-day spend = 3.5 (prev-day 3.0 excluded)' ([double]$g.spend.daily_usd -eq 3.5 -and [double]$g.spend.db_utc_day_usd -eq 3.5) "daily=$($g.spend.daily_usd) db=$($g.spend.db_utc_day_usd)"
Assert 'T07 DB provider vercel=2.0 commandcode=1.5' ([double]$g.spend.providers.vercel -eq 2.0 -and [double]$g.spend.providers.commandcode -eq 1.5) "providers=$($g.spend.providers | ConvertTo-Json -Compress)"
Assert 'T07 under ceiling -> allowed' ($r.ExitCode -eq 0 -and $g.allowed -eq $true) "exit=$($r.ExitCode) reason=$($g.reason)"
Assert 'T07 guard output lists both spend sources' (@($g.spend_sources | Where-Object { $_.source -eq 'opencode-session_message.cost' }).Count -eq 1 -and @($g.spend_sources | Where-Object { $_.source -eq 'paid-spend-ledger' }).Count -eq 1) "sources=$(@($g.spend_sources | ForEach-Object { $_.source }) -join ',')"
$r = Invoke-Guard @('-Mode','guard','-Model','commandcode/deepseek/deepseek-v4.1-flash','-PolicyPath',$policyPath,'-StatePath',$statePath,'-LedgerPath',$ledgerDb,'-DbPath',$dbPath,'-NowMs',[string]$day2,'-Json')
$g2 = $r.Text | ConvertFrom-Json
Assert 'T07 next UTC day DB spend = 0 (rollover)' ([double]$g2.spend.daily_usd -eq 0 -and $r.ExitCode -eq 0) "daily=$($g2.spend.daily_usd)"
# DB single-day spend over 5.0 blocks paid model
$dbOver = Join-Path $work 'opencode-over.db'
$mkOver = Join-Path $work 'mkdb-over.py'
$mkOverPy = @'
import sqlite3, json, sys
db, day_start = sys.argv[1], int(sys.argv[2])
con = sqlite3.connect(db)
con.execute("CREATE TABLE session_message (id TEXT, session_id TEXT, type TEXT, data TEXT, time_created INTEGER)")
data = {'cost': 6.0, 'model': {'id': 'deepseek/deepseek-v4.1-flash', 'providerID': 'commandcode'}, 'tokens': {'input': 1000, 'cache': {'read': 0, 'write': 0}}}
con.execute("INSERT INTO session_message VALUES (?,?,?,?,?)", ('m1', 'ses_x', 'assistant', json.dumps(data), day_start + 60000))
con.commit(); con.close(); print('ok')
'@
[System.IO.File]::WriteAllText($mkOver, $mkOverPy)
& python $mkOver $dbOver ([string]$day1Start) | Out-Null
$r = Invoke-Guard @('-Mode','guard','-Model','commandcode/deepseek/deepseek-v4.1-flash','-PolicyPath',$policyPath,'-StatePath',$statePath,'-LedgerPath',(Join-Path $work 'ledger-empty.json'),'-DbPath',$dbOver,'-NowMs',[string]$day1,'-Json')
$g = $r.Text | ConvertFrom-Json
Assert 'T07 DB-only exceed refuses paid model' ($r.ExitCode -eq 1 -and $g.allowed -eq $false -and $g.blocked_by -eq 'daily_budget_exceeded') "exit=$($r.ExitCode) blocked_by=$($g.blocked_by)"

# --- T08: sync snapshots DB UTC-day idempotently; effective = max(events, measured) ---
$ledgerSync = Join-Path $work 'ledger-sync.json'
$r = Invoke-Guard @('-Mode','sync','-DbPath',$dbPath,'-LedgerPath',$ledgerSync,'-NowMs',[string]$day1,'-PolicyPath',$policyPath,'-Json')
$s1 = $r.Text | ConvertFrom-Json
Assert 'T08 first sync ok measured 3.5' ($r.ExitCode -eq 0 -and $s1.ok -and [double]$s1.measured.cost_usd -eq 3.5 -and [double]$s1.spend.daily_usd -eq 3.5) "exit=$($r.ExitCode) daily=$($s1.spend.daily_usd)"
$r = Invoke-Guard @('-Mode','sync','-DbPath',$dbPath,'-LedgerPath',$ledgerSync,'-NowMs',[string]$day1,'-PolicyPath',$policyPath,'-Json')
$s2 = $r.Text | ConvertFrom-Json
Assert 'T08 second sync idempotent (still 3.5, no double count)' ([double]$s2.spend.daily_usd -eq 3.5 -and [double]$s2.spend.events_usd -eq 0) "daily=$($s2.spend.daily_usd) events=$($s2.spend.events_usd)"
$r = Invoke-Guard @('-Mode','record','-Model','vercel/deepseek/deepseek-v4.1-flash-1214','-RecordCostUsd','4.0','-LedgerPath',$ledgerSync,'-NowMs',[string]$day1,'-PolicyPath',$policyPath,'-Json')
$o = $r.Text | ConvertFrom-Json
Assert 'T08 ledger + db merge uses max (measured 3.5 > events 4.0? no -> 4.0)' ([double]$o.spend.daily_usd -eq 4.0) "daily=$($o.spend.daily_usd)"

# --- T09: selector on exceed -> paid models refused, free/local routed, reason recorded ---
$regDir = Join-Path $work 'reg'
New-Item -ItemType Directory -Force -Path $regDir | Out-Null
$infReg = @{
    schema_version = '1.0'
    retrieved_at = '2026-12-26T00:00:00Z'
    provider = 'opencode-go'
    entries = @(
        @{ model_id = 'safe-free'; eligibility_status = 'eligible'; quota_status = 'infinite'; zero_input_cost = $true; zero_output_cost = $true; context = 100000; last_verified_at = '2026-12-26T00:00:00Z' }
    )
} | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText((Join-Path $regDir 'infinite-quota-registry.json'), $infReg)
[System.IO.File]::WriteAllText((Join-Path $regDir 'cheaper-models-audit.json'), (@{ schema_version='1.0'; audit_at='2026-12-26T00:00:00Z'; top_three=@() } | ConvertTo-Json -Depth 10))
$hpPath = Join-Path $work 'host-profile.json'
$hostProfile = @{
    schema_version = '1.0'
    name = 'test'
    free_rotation = @{ providers = @('opencode-go') }
    chains = @{
        depth1 = @('paidprov/paid-model', 'localprov/local-model')
        depth2 = @('localprov/local-model')
        escalation = @('paidprov/paid-model')
    }
    tiers = @{}
    local = @{ url='http://127.0.0.1:1'; api_key_file=''; providers=@('localprov'); gpu_providers=@(); resident_providers=@() }
    provider_health = @{ providers=@(); gate=@{} }
} | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText($hpPath, $hostProfile)
$selPolicyPath = Join-Path $work 'sel-policy.json'
$selPolicy = @{
    schema_version = '1.0'
    enforce_restricted_models = $true
    enforce_budgets = $true
    restricted_paid_models = @()
    restricted_model_patterns = @()
    per_task_paid_budget_usd = 10.0
    per_session_paid_budget_usd = 10.0
    daily_paid_budget_usd = 5.0
} | ConvertTo-Json -Depth 10
[System.IO.File]::WriteAllText($selPolicyPath, $selPolicy)
$ledgerSel = Join-Path $work 'ledger-selector.json'
$r = Invoke-Guard @('-Mode','record','-Model','paidprov/paid-model','-RecordCostUsd','5.5','-LedgerPath',$ledgerSel,'-NowMs',[string]$day1,'-PolicyPath',$selPolicyPath,'-Json')
if ($r.ExitCode -ne 0) { throw 'failed to seed selector ledger' }
$selOut = & $selectScript -Depth 1 -NoCategoryBuckets -RegistryDir $regDir -HostProfilePath $hpPath -Now '2026-12-26T12:00:00Z' -SkipLocalProbe -NoRotationAdvance -RotationStatePath (Join-Path $work 'rot.json') -CooldownStatePath (Join-Path $work 'cool.json') -ProviderHealthStatePath (Join-Path $work 'ph.json') -PaidRoutingPolicyPath $selPolicyPath -PaidRoutingStatePath (Join-Path $work 'st-sel.json') -PaidRoutingDbPath $missingDb -PaidRoutingNowMs $day1 -PaidSpendLedgerPath $ledgerSel 2>&1 | Out-String
$selExit = $LASTEXITCODE
$sel = $null
try { $sel = $selOut | ConvertFrom-Json } catch { }
Assert 'T09 selector exits 0 on exceed with fallback' ($selExit -eq 0 -and $null -ne $sel) "exit=$selExit out=$selOut"
if ($null -ne $sel) {
    $chain = @($sel.fallback_chain)
    Assert 'T09 paid model removed from chain' (-not ($chain -contains 'paidprov/paid-model')) "chain=$($chain -join ',')"
    Assert 'T09 selected model is non-paid (free/local)' ($sel.selected_model -and ($sel.selected_model -ne 'paidprov/paid-model') -and (($sel.selected_model -eq 'opencode-go/safe-free') -or ($sel.selected_model -eq 'localprov/local-model'))) "selected=$($sel.selected_model) chain=$($chain -join ',')"
    Assert 'T09 paid_routing_guard budget_blocked + reason' ($sel.paid_routing_guard.budget_blocked -eq $true -and $sel.paid_routing_guard.budget_reason -match 'daily paid budget exceeded') "blocked=$($sel.paid_routing_guard.budget_blocked) reason=$($sel.paid_routing_guard.budget_reason)"
    Assert 'T09 blocked_models records paid model' (@($sel.paid_routing_guard.blocked_models) -contains 'paidprov/paid-model') "blocked=$(@($sel.paid_routing_guard.blocked_models) -join ',')"
    $routedAny = (@($sel.paid_routing_guard.routed_to_free) + @($sel.paid_routing_guard.routed_to_local))
    Assert 'T09 routed_to_free/local populated' ($routedAny.Count -ge 1) "free=$(@($sel.paid_routing_guard.routed_to_free) -join ',') local=$(@($sel.paid_routing_guard.routed_to_local) -join ',')"
    Assert 'T09 drop reason recorded in output' ($sel.paid_routing_guard.drop_reason -match 'daily paid budget exceeded' -and $sel.paid_routing_guard.drop_recorded -eq $true) "reason=$($sel.paid_routing_guard.drop_reason) recorded=$($sel.paid_routing_guard.drop_recorded)"
    $r = Invoke-Guard @('-Mode','report','-LedgerPath',$ledgerSel,'-NowMs',[string]$day1,'-PolicyPath',$selPolicyPath,'-DbPath',$missingDb,'-Json')
    $rep = $r.Text | ConvertFrom-Json
    Assert 'T09 ledger last_drop persisted with reason' ($null -ne $rep.ledger.last_drop -and $rep.ledger.last_drop.reason -match 'daily paid budget exceeded' -and $rep.ledger.last_drop.on_exceed -eq $true) "last_drop=$($rep.ledger.last_drop | ConvertTo-Json -Compress)"
    Assert 'T09 ledger last_drop selected model matches' ($rep.ledger.last_drop.selected_model -eq $sel.selected_model) "ledger=$($rep.ledger.last_drop.selected_model) sel=$($sel.selected_model)"
    Assert 'T09 ledger last_drop routed targets non-empty' ((@($rep.ledger.last_drop.routed_to_free).Count + @($rep.ledger.last_drop.routed_to_local).Count) -ge 1) "drop=$($rep.ledger.last_drop | ConvertTo-Json -Compress)"
}

# --- T10: selector under ceiling keeps paid models and records no drop ---
$ledgerSelOk = Join-Path $work 'ledger-selector-ok.json'
$r = Invoke-Guard @('-Mode','record','-Model','paidprov/paid-model','-RecordCostUsd','1.0','-LedgerPath',$ledgerSelOk,'-NowMs',[string]$day1,'-PolicyPath',$selPolicyPath,'-Json')
$selOut2 = & $selectScript -Depth 1 -NoCategoryBuckets -RegistryDir $regDir -HostProfilePath $hpPath -Now '2026-12-26T12:00:00Z' -SkipLocalProbe -NoRotationAdvance -RotationStatePath (Join-Path $work 'rot2.json') -CooldownStatePath (Join-Path $work 'cool2.json') -ProviderHealthStatePath (Join-Path $work 'ph2.json') -PaidRoutingPolicyPath $selPolicyPath -PaidRoutingStatePath (Join-Path $work 'st-sel2.json') -PaidRoutingDbPath $missingDb -PaidRoutingNowMs $day1 -PaidSpendLedgerPath $ledgerSelOk 2>&1 | Out-String
$selExit2 = $LASTEXITCODE
$sel2 = $null
try { $sel2 = $selOut2 | ConvertFrom-Json } catch { }
Assert 'T10 selector under ceiling exits 0' ($selExit2 -eq 0 -and $null -ne $sel2) "exit=$selExit2 out=$selOut2"
if ($null -ne $sel2) {
    $chain2 = @($sel2.fallback_chain)
    Assert 'T10 paid model kept under ceiling' ($chain2 -contains 'paidprov/paid-model') "chain=$($chain2 -join ',')"
    Assert 'T10 no budget block / no drop recorded' ($sel2.paid_routing_guard.budget_blocked -eq $false -and $sel2.paid_routing_guard.drop_recorded -eq $false) "blocked=$($sel2.paid_routing_guard.budget_blocked) recorded=$($sel2.paid_routing_guard.drop_recorded)"
    $repObj = [System.IO.File]::ReadAllText($ledgerSelOk) | ConvertFrom-Json
    $dNode = $repObj.days.PSObject.Properties[$day1Key]
    $ldVal = $null
    if ($dNode -and $dNode.Value) {
        $ldP = $dNode.Value.PSObject.Properties['last_drop']
        if ($ldP) { $ldVal = $ldP.Value }
    }
    Assert 'T10 ledger under ceiling records no drop' ($null -eq $ldVal) "last_drop=$($ldVal | ConvertTo-Json -Compress)"
}

# --- T11: restricted route still refused even when under daily ceiling ---
$ledgerRestr = Join-Path $work 'ledger-restricted.json'
$r = Invoke-Guard @('-Mode','guard','-Model','vercel/deepseek/deepseek-v4.1-flash-1214','-PolicyPath',$policyPath,'-StatePath',$statePath,'-LedgerPath',$ledgerRestr,'-DbPath',$missingDb,'-NowMs',[string]$day1,'-Json')
$g = $r.Text | ConvertFrom-Json
Assert 'T11 restricted paid model blocked by policy' ($r.ExitCode -eq 1 -and $g.allowed -eq $false -and $g.blocked_by -eq 'restricted_paid_route') "exit=$($r.ExitCode) blocked_by=$($g.blocked_by)"

# --- T12: T1114 (#1097) hardening: shared helper + broadened lock-wait catch ---
$guardText = [System.IO.File]::ReadAllText($guardScript)
$selectText = [System.IO.File]::ReadAllText($selectScript)
Assert 'T12 guard and selector share paid-spend-ledger-lib.ps1' ($guardText -match 'paid-spend-ledger-lib\.ps1' -and $selectText -match 'paid-spend-ledger-lib\.ps1')
$helperPath = Join-Path $PSScriptRoot 'paid-spend-ledger-lib.ps1'
# A directory at <ledger>.lock makes File.Open throw UnauthorizedAccessException
# (not IOException) on Windows. The lock-wait must treat it as a busy lock and
# surface the deterministic timeout error, never a raw ACL exception.
$lockDirLedger = Join-Path $work 'ledger-lockdir.json'
New-Item -ItemType Directory -Force -Path ($lockDirLedger + '.lock') | Out-Null
$lockErr = $null
try {
    . $helperPath
    $null = Invoke-PaidLedgerLocked -Path $lockDirLedger -Action { 'ok' } -TimeoutMs 120
} catch { $lockErr = $_.Exception.Message }
Assert 'T12 lock-wait catches UnauthorizedAccessException and times out deterministically' ($null -ne $lockErr -and $lockErr -match 'paid-spend ledger lock timeout after 120ms') "err=$lockErr"

# cleanup
$env:OPENCODE_FACTORY_MODEL_CONFIG = $prevModelConfig
Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $pass, $fail)
if ($fail -gt 0) { exit 1 }
exit 0
