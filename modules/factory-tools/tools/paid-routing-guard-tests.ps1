# Hermetic tests for paid-routing-guard.ps1 (T920 / #837)
$ErrorActionPreference = 'Stop'
$script:Pass = 0; $script:Fail = 0; $script:Failures = @()
function Assert-True { param($name,$cond) if ($cond) { $script:Pass++; Write-Host "PASS  $name" } else { $script:Fail++; $script:Failures += $name; Write-Host "FAIL  $name" } }
$tool = Join-Path $PSScriptRoot 'paid-routing-guard.ps1'
$shim = Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path 'tools/paid-routing-guard.ps1'

function New-TempDb {
    param([double[]]$Costs, [int[]]$Prompts, [string]$SessionId = 'ses_test')
    $db = Join-Path $env:TEMP "prg-$([guid]::NewGuid()).db"
    $py = @"
import sqlite3, json, sys
db = sys.argv[1]
costs = json.loads(sys.argv[2])
prompts = json.loads(sys.argv[3])
sid = sys.argv[4]
con = sqlite3.connect(db)
con.execute('CREATE TABLE session_message (id TEXT, session_id TEXT, type TEXT, seq INTEGER, time_created INTEGER, time_updated INTEGER, data TEXT)')
now = 1000000000000
for i,(c,p) in enumerate(zip(costs,prompts)):
    d = {'tokens':{'input':p,'output':10,'cache':{'read':0,'write':0}}, 'cost': c}
    con.execute('INSERT INTO session_message VALUES (?,?,?,?,?,?,?)', (f'm{i}', sid, 'assistant', i, now + i*1000, now + i*1000, json.dumps(d)))
con.commit(); con.close()
"@
    $tmpPy = Join-Path $env:TEMP "prg-$([guid]::NewGuid()).py"
    Set-Content -LiteralPath $tmpPy -Value $py -Encoding utf8
    $cJson = ($Costs | ConvertTo-Json -Compress)
    $pJson = ($Prompts | ConvertTo-Json -Compress)
    & python $tmpPy $db $cJson $pJson $SessionId | Out-Null
    Remove-Item -LiteralPath $tmpPy -ErrorAction SilentlyContinue
    return $db
}

function Invoke-Guard {
    param([string[]]$A)
    $psExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
    $o = [System.IO.Path]::GetTempFileName()
    $e = [System.IO.Path]::GetTempFileName()
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$tool) + $A
    $proc = Start-Process -FilePath $psExe -ArgumentList $argList -Wait -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e
    $out = Get-Content $o -Raw
    $err = Get-Content $e -Raw
    Remove-Item $o,$e -ErrorAction SilentlyContinue
    return [pscustomobject]@{ ExitCode = $proc.ExitCode; Out = $out; Err = $err }
}

# --- config fixture ---
$cfgPath = Join-Path $env:TEMP "prg-cfg-$([guid]::NewGuid()).json"
@{
    schema_version = '1.0'
    daily_usd_cap = 5.0
    per_session_usd_cap = 2.0
    per_task_usd_cap = 1.0
    median_prompt_tokens_alert = 100000
    p90_prompt_tokens_alert = 150000
    restricted_paid_models = @('vercel/deepseek/deepseek-v4.1-flash-1214','commandcode/deepseek/deepseek-v4.1-flash-fast')
    watchdog = @{ hours = 24; daily_usd_alert = 5.0; median_prompt_tokens_alert = 100000; p90_prompt_tokens_alert = 150000 }
} | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $cfgPath -Encoding utf8

$ledgerPath = Join-Path $env:TEMP "prg-ledger-$([guid]::NewGuid()).json"

# 1) Watch OK
$db1 = New-TempDb -Costs @(0.10,0.20) -Prompts @(1000,2000)
$r = Invoke-Guard -A @('-Watch','-Json','-ConfigPath',$cfgPath,'-DbPath',$db1,'-NowMs','1000003600000','-LedgerPath',$ledgerPath)
$j = $r.Out | ConvertFrom-Json
Assert-True 'watch-ok-exit0' ($r.ExitCode -eq 0)
Assert-True 'watch-ok-status' ($j.status -eq 'OK')
Assert-True 'watch-ok-cost' ([double]$j.daily_cost_usd -eq 0.3)
Assert-True 'watch-ok-median' ([int]$j.median_prompt_tokens -eq 1000)

# 2) Watch ALERT on daily cost
$db2 = New-TempDb -Costs @(3.0,3.0) -Prompts @(1000,2000)
$r = Invoke-Guard -A @('-Watch','-Json','-ConfigPath',$cfgPath,'-DbPath',$db2,'-NowMs','1000003600000','-LedgerPath',$ledgerPath)
$j = $r.Out | ConvertFrom-Json
Assert-True 'watch-cost-alert-exit1' ($r.ExitCode -eq 1)
Assert-True 'watch-cost-alert-status' ($j.status -eq 'ALERT')
Assert-True 'watch-cost-reason' ((@($j.reasons) -join ' ') -match 'daily_cost_usd')

# 3) Watch ALERT on median prompt
$db3 = New-TempDb -Costs @(0.1,0.1,0.1) -Prompts @(200000,250000,300000)
$r = Invoke-Guard -A @('-Watch','-Json','-ConfigPath',$cfgPath,'-DbPath',$db3,'-NowMs','1000003600000','-LedgerPath',$ledgerPath)
$j = $r.Out | ConvertFrom-Json
Assert-True 'watch-median-alert-exit1' ($r.ExitCode -eq 1)
Assert-True 'watch-median-alert-status' ($j.status -eq 'ALERT')
Assert-True 'watch-median-reason' ((@($j.reasons) -join ' ') -match 'median_prompt_tokens')

# 4) CheckDispatch GO under budget
$r = Invoke-Guard -A @('-CheckDispatch','-Json','-ConfigPath',$cfgPath,'-DbPath',$db1,'-NowMs','1000003600000','-LedgerPath',$ledgerPath,'-TaskId','T920','-SessionId','ses_test')
$j = $r.Out | ConvertFrom-Json
Assert-True 'dispatch-go-exit0' ($r.ExitCode -eq 0)
Assert-True 'dispatch-go-status' ($j.status -eq 'GO')
Assert-True 'dispatch-go-no-excludes' (@($j.exclude_models).Count -eq 0)

# 5) CheckDispatch HOLD on daily cap exceeded -> excludes restricted paid models
$db5 = New-TempDb -Costs @(2.5,2.6) -Prompts @(1000,1000)
$r = Invoke-Guard -A @('-CheckDispatch','-Json','-ConfigPath',$cfgPath,'-DbPath',$db5,'-NowMs','1000003600000','-LedgerPath',$ledgerPath,'-TaskId','T920')
$j = $r.Out | ConvertFrom-Json
Assert-True 'dispatch-hold-daily-exit1' ($r.ExitCode -eq 1)
Assert-True 'dispatch-hold-daily-status' ($j.status -eq 'HOLD')
Assert-True 'dispatch-hold-has-excludes' (@($j.exclude_models).Count -eq 2)
Assert-True 'dispatch-hold-excludes-1214' (@($j.exclude_models) -contains 'vercel/deepseek/deepseek-v4.1-flash-1214')
Assert-True 'dispatch-hold-excludes-fast' (@($j.exclude_models) -contains 'commandcode/deepseek/deepseek-v4.1-flash-fast')

# 6) CheckDispatch HOLD on per-session cap (DB session cost)
$db6 = New-TempDb -Costs @(1.0,1.5) -Prompts @(1000,1000) -SessionId 'ses_budget'
$r = Invoke-Guard -A @('-CheckDispatch','-Json','-ConfigPath',$cfgPath,'-DbPath',$db6,'-NowMs','1000003600000','-LedgerPath',$ledgerPath,'-SessionId','ses_budget')
$j = $r.Out | ConvertFrom-Json
Assert-True 'dispatch-hold-session-exit1' ($r.ExitCode -eq 1)
Assert-True 'dispatch-hold-session-reason' ((@($j.reasons) -join ' ') -match 'session_cost_usd')

# 7) Record mode writes ledger, then CheckDispatch HOLD on per-task cap
$ledger2 = Join-Path $env:TEMP "prg-ledger2-$([guid]::NewGuid()).json"
$r = Invoke-Guard -A @('-Json','-ConfigPath',$cfgPath,'-DbPath',$db1,'-NowMs','1000003600000','-LedgerPath',$ledger2,'-TaskId','T920','-RecordCostUsd','0.6')
$j = $r.Out | ConvertFrom-Json
Assert-True 'record-exit0' ($r.ExitCode -eq 0)
Assert-True 'record-status' ($j.status -eq 'RECORDED')
$r = Invoke-Guard -A @('-Json','-ConfigPath',$cfgPath,'-DbPath',$db1,'-NowMs','1000003600000','-LedgerPath',$ledger2,'-TaskId','T920','-RecordCostUsd','0.5')
# now ledger has 1.1 for T920, cap is 1.0
$r = Invoke-Guard -A @('-CheckDispatch','-Json','-ConfigPath',$cfgPath,'-DbPath',$db1,'-NowMs','1000003600000','-LedgerPath',$ledger2,'-TaskId','T920')
$j = $r.Out | ConvertFrom-Json
Assert-True 'dispatch-hold-task-exit1' ($r.ExitCode -eq 1)
Assert-True 'dispatch-hold-task-reason' ((@($j.reasons) -join ' ') -match 'task_cost_usd')
Assert-True 'dispatch-hold-task-excludes' (@($j.exclude_models).Count -eq 2)

# 8) Missing DB => exit 2
$r = Invoke-Guard -A @('-Watch','-Json','-ConfigPath',$cfgPath,'-DbPath',(Join-Path $env:TEMP 'nope-missing.db'),'-NowMs','1000003600000')
Assert-True 'missing-db-exit2' ($r.ExitCode -eq 2)

# 9) Root shim exists and forwards
Assert-True 'shim-exists' (Test-Path -LiteralPath $shim)

# cleanup
Remove-Item $db1,$db2,$db3,$db5,$db6,$cfgPath,$ledgerPath,$ledger2 -ErrorAction SilentlyContinue

# --- summary ---
Write-Host ""
Write-Host ("Results: {0} pass, {1} fail" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { Write-Host "Failures:"; $script:Failures | ForEach-Object { Write-Host " - $_" }; exit 1 }
exit 0
