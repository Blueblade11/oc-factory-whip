#Requires -Version 5.1
<#
.SYNOPSIS
    Paid routing guard + daily spend watchdog (T920 / #837, T916 audit R4).

.DESCRIPTION
    Read-only guard that (1) enforces per-day / per-session / per-task paid
    budgets and restricts expensive paid routes, and (2) acts as a 0-token daily
    spend watchdog alerting on $ and median prompt size.

    Spend is computed READ-ONLY from the OpenCode SQLite DB (no network, no model
    calls). Per-task spend is tracked in a local ledger file (Record mode).

    Modes:
      -Watch (default): daily watchdog. Alerts when daily cost > threshold or
        median prompt tokens > threshold (also reports p90). Exit 1 = ALERT.
      -CheckDispatch: routing guard for a dispatch. When any budget is exceeded
        (daily / per-session / per-task) it returns HOLD and emits
        restricted_paid_models so the orchestrator can pass them as -ExcludeModel
        to worker-model-select.ps1. Exit 1 = HOLD, 0 = GO.

    Exit codes: 0 = GO/OK, 1 = HOLD/ALERT, 2 = usage/read error.

.PARAMETER ConfigPath
    Budget config JSON. Default: <repo>/config/paid-routing-budget.json.

.PARAMETER DbPath
    OpenCode SQLite DB. Default: <user home>/.local/share/opencode/opencode.db.

.PARAMETER SessionId
    Session id for per-session budget check (CheckDispatch).

.PARAMETER TaskId
    Task id for per-task budget check (CheckDispatch, ledger-backed).

.PARAMETER LedgerPath
    Per-task/session spend ledger JSON. Default: <repo>/orchestration/state/paid-routing-ledger.json.

.PARAMETER RecordCostUsd
    Record this USD amount into the ledger for -TaskId/-SessionId (used by the
    orchestrator after a paid dispatch completes). No DB read required.

.PARAMETER Hours
    Lookback window in hours (default: config watchdog.hours or 24).

.PARAMETER NowMs
    Override current epoch ms (tests).

.PARAMETER Json
    Emit a single machine-readable JSON object.

.PARAMETER Quiet
    Suppress human-readable output.

.NOTES
    Windows PowerShell 5.1 and PowerShell 7 compatible. No model is hardcoded as
    a paid default; restricted_paid_models come from the config.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath = '',
    [string]$DbPath = '',
    [string]$SessionId = '',
    [string]$TaskId = '',
    [string]$LedgerPath = '',
    [double]$RecordCostUsd = -1,
    [double]$Hours = -1,
    [long]$NowMs = -1,
    [switch]$Watch,
    [switch]$CheckDispatch,
    [switch]$Json,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

function Resolve-RepoRoot {
    $here = $PSScriptRoot
    if (-not $here) { $here = (Get-Location).Path }
    # module location: <repo>/modules/factory-tools/tools -> repo root is ../../..
    $candidate = [System.IO.Path]::GetFullPath((Join-Path $here '..\..\..'))
    if (Test-Path -LiteralPath (Join-Path $candidate 'config')) { return $candidate }
    # shim/root location: <repo>/tools -> repo root is ..
    $candidate2 = [System.IO.Path]::GetFullPath((Join-Path $here '..'))
    if (Test-Path -LiteralPath (Join-Path $candidate2 'config')) { return $candidate2 }
    return $candidate
}

function Read-JsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    if (-not $raw -or -not $raw.Trim()) { return $null }
    return $raw | ConvertFrom-Json -ErrorAction Stop
}

function Get-Prop {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value) { return $Default }
    return $p.Value
}

function Get-DefaultDbPath {
    $homeDir = [Environment]::GetFolderPath('UserProfile')
    if (-not $homeDir) { $homeDir = $env:USERPROFILE }
    return (Join-Path $homeDir '.local\share\opencode\opencode.db')
}

function Ensure-Ledger {
    param([string]$Path)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if (-not (Test-Path -LiteralPath $Path)) {
        @{ schema_version = '1.0'; tasks = @{}; sessions = @{} } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $Path -Encoding utf8
    }
}

function Read-Ledger {
    param([string]$Path)
    Ensure-Ledger -Path $Path
    $l = Read-JsonFile -Path $Path
    if ($null -eq $l) { $l = [pscustomobject]@{ schema_version = '1.0'; tasks = [pscustomobject]@{}; sessions = [pscustomobject]@{} } }
    return $l
}

function Write-Ledger {
    param($Ledger, [string]$Path)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $Ledger | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Path -Encoding utf8
}

function Get-LedgerValue {
    param($Ledger, [string]$Bucket, [string]$Key)
    if (-not $Key) { return 0.0 }
    $b = Get-Prop $Ledger $Bucket $null
    if ($null -eq $b) { return 0.0 }
    $v = Get-Prop $b $Key $null
    if ($null -eq $v) { return 0.0 }
    $n = 0.0
    if ([double]::TryParse([string](Get-Prop $v 'cost_usd' $v), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { return $n }
    return 0.0
}

function Set-LedgerValue {
    param($Ledger, [string]$Bucket, [string]$Key, [double]$Amount, [long]$Now)
    if (-not $Key) { return $Ledger }
    $b = Get-Prop $Ledger $Bucket $null
    if ($null -eq $b) { $Ledger | Add-Member -NotePropertyName $Bucket -NotePropertyValue ([pscustomobject]@{}) -Force; $b = Get-Prop $Ledger $Bucket $null }
    $existing = Get-LedgerValue -Ledger $Ledger -Bucket $Bucket -Key $Key
    $entry = [pscustomobject]@{ cost_usd = [math]::Round(($existing + $Amount), 6); updated_at_ms = $Now }
    if ($null -ne $b.PSObject.Properties[$Key]) { $b.PSObject.Properties[$Key].Value = $entry } else { $b | Add-Member -NotePropertyName $Key -NotePropertyValue $entry }
    return $Ledger
}

function Invoke-DbQuery {
    param([string]$DbPath, [double]$Hours, [long]$NowMs, [string]$SessionId)
    $py = @"
import json, os, sqlite3, math, sys
db = sys.argv[1]
hours = float(sys.argv[2])
now_ms = int(sys.argv[3])
session_id = sys.argv[4] if len(sys.argv) > 4 else ''
cutoff = now_ms - int(hours * 3600 * 1000)
uri = 'file:' + db.replace('\\','/') + '?mode=ro'
res = {'daily_cost_usd':0.0,'calls':0,'paid_calls':0,'prompts':[],'session_cost_usd':0.0,'session_calls':0,'error':None}
try:
    con = sqlite3.connect(uri, uri=True)
    try:
        # detect schema shape
        cols = [r[1] for r in con.execute("PRAGMA table_info(session_message)").fetchall()]
        if 'data' in cols:
            cur = con.execute("SELECT session_id, data FROM session_message WHERE type='assistant' AND time_created >= ?", (cutoff,))
            for sid, raw in cur:
                try:
                    d = json.loads(raw)
                except Exception:
                    continue
                tok = d.get('tokens')
                if not isinstance(tok, dict):
                    continue
                cache = tok.get('cache') or {}
                tin = int(tok.get('input') or 0)
                cread = int(cache.get('read') or 0)
                cwrite = int(cache.get('write') or 0)
                prompt = tin + cread + cwrite
                res['calls'] += 1
                res['prompts'].append(prompt)
                c = d.get('cost')
                cval = float(c) if isinstance(c,(int,float)) else 0.0
                if cval > 0:
                    res['daily_cost_usd'] += cval
                    res['paid_calls'] += 1
                if session_id and sid == session_id:
                    res['session_calls'] += 1
                    if cval > 0:
                        res['session_cost_usd'] += cval
        else:
            # legacy/alternate schema: try best-effort
            res['error'] = 'unsupported session_message schema'
    finally:
        con.close()
except Exception as e:
    res['error'] = str(e)
# compute median/p90
prompts = sorted(res['prompts'])
def pct(vals, p):
    if not vals: return None
    n=len(vals); idx=max(0,min(n-1,int(math.ceil(p*n))-1)); return vals[idx]
out = {
    'daily_cost_usd': round(res['daily_cost_usd'], 6),
    'calls': res['calls'],
    'paid_calls': res['paid_calls'],
    'median_prompt_tokens': pct(prompts, 0.5),
    'p90_prompt_tokens': pct(prompts, 0.9),
    'max_prompt_tokens': (prompts[-1] if prompts else None),
    'session_cost_usd': round(res['session_cost_usd'], 6),
    'session_calls': res['session_calls'],
    'error': res['error']
}
print(json.dumps(out))
"@
    $tmp = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), ('paid-routing-guard-' + [guid]::NewGuid().ToString('n') + '.py'))
    try {
        Set-Content -LiteralPath $tmp -Value $py -Encoding utf8
        $out = & python $tmp $DbPath ([string]$Hours) ([string]$NowMs) $SessionId 2>&1
        if ($LASTEXITCODE -ne 0) {
            $msg = ($out | Out-String).Trim()
            throw "python db query failed: $msg"
        }
        $text = ($out | Out-String).Trim()
        # take last non-empty line (in case of warnings)
        $lines = @($text -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
        if ($lines.Count -eq 0) { throw 'python db query returned no output' }
        return ($lines[-1] | ConvertFrom-Json -ErrorAction Stop)
    } finally {
        Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
    }
}

# --- main ---
$repo = Resolve-RepoRoot
if (-not $ConfigPath) { $ConfigPath = Join-Path $repo 'config/paid-routing-budget.json' }
if (-not $DbPath) { $DbPath = Get-DefaultDbPath }
if (-not $LedgerPath) { $LedgerPath = Join-Path $repo 'orchestration/state/paid-routing-ledger.json' }

$cfg = $null
if (Test-Path -LiteralPath $ConfigPath) { $cfg = Read-JsonFile -Path $ConfigPath }
if ($null -eq $cfg) { $cfg = [pscustomobject]@{} }

$watchCfg = Get-Prop $cfg 'watchdog' $null
$dailyCap = [double](Get-Prop $cfg 'daily_usd_cap' 5.0)
$perSessionCap = [double](Get-Prop $cfg 'per_session_usd_cap' 2.0)
$perTaskCap = [double](Get-Prop $cfg 'per_task_usd_cap' 1.0)
$medianAlert = [int](Get-Prop $cfg 'median_prompt_tokens_alert' 100000)
$p90Alert = [int](Get-Prop $cfg 'p90_prompt_tokens_alert' 150000)
$watchDaily = [double](Get-Prop $watchCfg 'daily_usd_alert' $dailyCap)
$watchMedian = [int](Get-Prop $watchCfg 'median_prompt_tokens_alert' $medianAlert)
$watchP90 = [int](Get-Prop $watchCfg 'p90_prompt_tokens_alert' $p90Alert)
$hoursVal = if ($Hours -gt 0) { [double]$Hours } else { [double](Get-Prop $watchCfg 'hours' 24) }
$restricted = @()
$rawRestricted = Get-Prop $cfg 'restricted_paid_models' @()
foreach ($m in $rawRestricted) { if ($m) { $restricted += [string]$m } }

$nowMsVal = if ($NowMs -ge 0) { [long]$NowMs } else { [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) }

# Record-only mode: update ledger and exit.
if ($RecordCostUsd -ge 0) {
    $ledger = Read-Ledger -Path $LedgerPath
    if ($TaskId) { $ledger = Set-LedgerValue -Ledger $ledger -Bucket 'tasks' -Key $TaskId -Amount $RecordCostUsd -Now $nowMsVal }
    if ($SessionId) { $ledger = Set-LedgerValue -Ledger $ledger -Bucket 'sessions' -Key $SessionId -Amount $RecordCostUsd -Now $nowMsVal }
    if (-not $TaskId -and -not $SessionId) {
        Write-Error 'RecordCostUsd requires -TaskId and/or -SessionId'
        exit 2
    }
    Write-Ledger -Ledger $ledger -Path $LedgerPath
    $out = [pscustomobject]@{
        status = 'RECORDED'
        task_id = $TaskId
        session_id = $SessionId
        recorded_cost_usd = [math]::Round($RecordCostUsd, 6)
        ledger_path = $LedgerPath
        now_ms = $nowMsVal
    }
    if ($Json) { $out | ConvertTo-Json -Depth 8 } elseif (-not $Quiet) { "RECORDED task=$TaskId session=$SessionId cost_usd=$RecordCostUsd" }
    exit 0
}

# Determine mode: default Watch unless CheckDispatch.
$mode = if ($CheckDispatch) { 'CheckDispatch' } else { 'Watch' }

# DB query (read-only). Missing DB is an error for watchdog/guard.
if (-not (Test-Path -LiteralPath $DbPath)) {
    $out = [pscustomobject]@{ status = 'ERROR'; error = "opencode db not found: $DbPath"; mode = $mode }
    if ($Json) { $out | ConvertTo-Json -Depth 8 } else { Write-Error $out.error }
    exit 2
}

$db = $null
try {
    $db = Invoke-DbQuery -DbPath $DbPath -Hours $hoursVal -NowMs $nowMsVal -SessionId $SessionId
} catch {
    $out = [pscustomobject]@{ status = 'ERROR'; error = $_.Exception.Message; mode = $mode }
    if ($Json) { $out | ConvertTo-Json -Depth 8 } else { Write-Error $out.error }
    exit 2
}

if ($db.error) {
    $out = [pscustomobject]@{ status = 'ERROR'; error = [string]$db.error; mode = $mode }
    if ($Json) { $out | ConvertTo-Json -Depth 8 } else { Write-Error $out.error }
    exit 2
}

$dailyCost = [double]$db.daily_cost_usd
$sessionCost = [double]$db.session_cost_usd
$median = $db.median_prompt_tokens
$p90 = $db.p90_prompt_tokens
$maxPrompt = $db.max_prompt_tokens
$calls = [int]$db.calls
$paidCalls = [int]$db.paid_calls

$ledger = Read-Ledger -Path $LedgerPath
$taskCost = Get-LedgerValue -Ledger $ledger -Bucket 'tasks' -Key $TaskId
$ledgerSessionCost = Get-LedgerValue -Ledger $ledger -Bucket 'sessions' -Key $SessionId
# Use the larger of DB-observed session cost and ledger-recorded session cost.
$effectiveSessionCost = [math]::Max($sessionCost, $ledgerSessionCost)

$reasons = New-Object System.Collections.Generic.List[string]
$excludeModels = New-Object System.Collections.Generic.List[string]

if ($mode -eq 'Watch') {
    if ($dailyCost -gt $watchDaily) { $reasons.Add(("daily_cost_usd {0} > {1}" -f $dailyCost, $watchDaily)) }
    if ($null -ne $median -and [int]$median -gt $watchMedian) { $reasons.Add(("median_prompt_tokens {0} > {1}" -f $median, $watchMedian)) }
    if ($null -ne $p90 -and [int]$p90 -gt $watchP90) { $reasons.Add(("p90_prompt_tokens {0} > {1}" -f $p90, $watchP90)) }
    $status = if ($reasons.Count -gt 0) { 'ALERT' } else { 'OK' }
} else {
    # CheckDispatch
    $overBudget = $false
    if ($dailyCost -ge $dailyCap) { $overBudget = $true; $reasons.Add(("daily_cost_usd {0} >= daily_usd_cap {1}" -f $dailyCost, $dailyCap)) }
    if ($SessionId -and $effectiveSessionCost -ge $perSessionCap) { $overBudget = $true; $reasons.Add(("session_cost_usd {0} >= per_session_usd_cap {1}" -f $effectiveSessionCost, $perSessionCap)) }
    if ($TaskId -and $taskCost -ge $perTaskCap) { $overBudget = $true; $reasons.Add(("task_cost_usd {0} >= per_task_usd_cap {1}" -f $taskCost, $perTaskCap)) }
    if ($overBudget) {
        foreach ($m in $restricted) { $excludeModels.Add($m) }
    }
    $status = if ($overBudget) { 'HOLD' } else { 'GO' }
}

$result = [ordered]@{
    status = $status
    mode = $mode
    now_ms = $nowMsVal
    window_hours = $hoursVal
    daily_cost_usd = [math]::Round($dailyCost, 6)
    daily_usd_cap = $dailyCap
    calls = $calls
    paid_calls = $paidCalls
    median_prompt_tokens = $median
    p90_prompt_tokens = $p90
    max_prompt_tokens = $maxPrompt
    median_prompt_tokens_alert = $watchMedian
    p90_prompt_tokens_alert = $watchP90
    session_id = $SessionId
    session_cost_usd = [math]::Round($effectiveSessionCost, 6)
    per_session_usd_cap = $perSessionCap
    task_id = $TaskId
    task_cost_usd = [math]::Round($taskCost, 6)
    per_task_usd_cap = $perTaskCap
    restricted_paid_models = @($restricted)
    exclude_models = @($excludeModels)
    reasons = @($reasons)
    config_path = $ConfigPath
    db_path = $DbPath
    ledger_path = $LedgerPath
}

$obj = [pscustomobject]$result
if ($Json) {
    $obj | ConvertTo-Json -Depth 8
} elseif (-not $Quiet) {
    $color = if ($status -eq 'GO' -or $status -eq 'OK') { 'Green' } else { 'Yellow' }
    Write-Host ("[{0}] paid-routing-guard mode={1} daily=${2} median={3} p90={4} calls={5}" -f $status, $mode, $dailyCost, $median, $p90, $calls) -ForegroundColor $color
    if ($reasons.Count -gt 0) { foreach ($r in $reasons) { Write-Host ("  reason: {0}" -f $r) -ForegroundColor Yellow } }
    if ($excludeModels.Count -gt 0) { Write-Host ("  exclude_models: {0}" -f ($excludeModels -join ', ')) -ForegroundColor Yellow }
}

if ($status -eq 'GO' -or $status -eq 'OK' -or $status -eq 'RECORDED') { exit 0 }
exit 1
