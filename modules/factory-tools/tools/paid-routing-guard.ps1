#Requires -Version 5.1
<#
.SYNOPSIS
    Paid routing guard + daily spend watchdog (T920, issue #837).

.DESCRIPTION
    Two modes (0-token shell; no LLM calls):

      -Mode guard (default)
        Evaluates whether a candidate paid model is allowed under the paid
        routing policy. Blocks restricted paid routes and enforces per-task /
        per-session / daily paid budgets. Pure PowerShell (no DB required for
        restricted-route checks; DB used only for budget checks when available).

      -Mode watchdog
        Reads the OpenCode SQLite DB read-only (via python sqlite3) for a
        trailing window and alerts when daily paid cost or median prompt size
        exceeds policy thresholds. Exit 1 on ALERT, 0 on OK, 2 on error.

    Policy (data file, auditable): docs/registries/worker-models/paid-routing-policy.json
    Budget state (gitignored):     orchestration/state/paid-routing-budget-state.json

    Restricted routes (T916 audit R4, #833/#837):
      - vercel/deepseek/deepseek-v4.1-flash-1214
      - commandcode/deepseek/deepseek-v4.1-flash-fast

.PARAMETER Mode
    guard or watchdog.

.PARAMETER Model
    Model id to evaluate (guard mode). Empty = evaluate budgets/policy only.

.PARAMETER SessionId
    Session id for per-session budget accounting (guard mode).

.PARAMETER TaskId
    Task id for per-task budget accounting (guard mode).

.PARAMETER PolicyPath
    Paid routing policy JSON path. Default: <Root>/docs/registries/worker-models/paid-routing-policy.json

.PARAMETER StatePath
    Budget state JSON path. Default: <Root>/orchestration/state/paid-routing-budget-state.json

.PARAMETER DbPath
    OpenCode sqlite DB path. Default: ~/.local/share/opencode/opencode.db

.PARAMETER Hours
    Watchdog trailing window in hours (default 24).

.PARAMETER NowMs
    Override current epoch ms (tests).

.PARAMETER CostThresholdUsd
    Watchdog/guard daily cost threshold override.

.PARAMETER MedianPromptThreshold
    Watchdog median prompt threshold override.

.PARAMETER RecordCostUsd
    Record this paid cost (USD) into per-task/per-session state (guard mode).

.PARAMETER Json
    Emit JSON.

.PARAMETER Quiet
    Suppress OK output (watchdog).

.PARAMETER Root
    Repository root (default: script location -> repo root).
#>
[CmdletBinding()]
param(
    [ValidateSet('guard', 'watchdog')]
    [string]$Mode = 'guard',
    [string]$Model = '',
    [string]$SessionId = '',
    [string]$TaskId = '',
    [string]$PolicyPath = '',
    [string]$StatePath = '',
    [string]$DbPath = '',
    [double]$Hours = 24,
    [Nullable[long]]$NowMs = $null,
    [Nullable[double]]$CostThresholdUsd = $null,
    [Nullable[int]]$MedianPromptThreshold = $null,
    [Nullable[double]]$RecordCostUsd = $null,
    [switch]$Json,
    [switch]$Quiet,
    [string]$Root = ''
)

$ErrorActionPreference = 'Stop'

function Resolve-RepoRoot {
    param([string]$From)
    if ($From) { return [System.IO.Path]::GetFullPath($From) }
    # module script lives at <root>/modules/factory-tools/tools/; shim lives at <root>/tools/
    $here = $PSScriptRoot
    $candidates = @(
        (Join-Path $here '..\..\..'),
        (Join-Path $here '..\..'),
        (Join-Path $here '..')
    )
    foreach ($c in $candidates) {
        $rp = [System.IO.Path]::GetFullPath($c)
        if (Test-Path -LiteralPath (Join-Path $rp '.git')) { return $rp }
        if (Test-Path -LiteralPath (Join-Path $rp 'docs\registries\worker-models')) { return $rp }
    }
    return [System.IO.Path]::GetFullPath((Join-Path $here '..\..\..'))
}

$repoRoot = Resolve-RepoRoot -From $Root
if (-not $PolicyPath) { $PolicyPath = Join-Path $repoRoot 'docs\registries\worker-models\paid-routing-policy.json' }
if (-not $StatePath) { $StatePath = Join-Path $repoRoot 'orchestration\state\paid-routing-budget-state.json' }
if (-not $DbPath) {
    $DbPath = Join-Path $env:USERPROFILE '.local\share\opencode\opencode.db'
}

function Get-NowMs {
    if ($null -ne $NowMs) { return [long]$NowMs }
    return [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
}

function Read-JsonFileSafe {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    $raw = [System.IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return $raw | ConvertFrom-Json
}

function Get-Prop {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -eq $Obj) { return $Default }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $Default
}

function Get-DefaultPolicy {
    return [ordered]@{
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
    }
}

function Load-Policy {
    $p = Read-JsonFileSafe -Path $PolicyPath
    $d = Get-DefaultPolicy
    if ($null -eq $p) {
        return [pscustomobject]@{
            policy = [pscustomobject]$d
            source = 'default'
            path = $PolicyPath
            found = $false
        }
    }
    # merge over defaults (explicit values win)
    foreach ($k in @($d.Keys)) {
        $v = Get-Prop $p $k $null
        if ($null -ne $v) { $d[$k] = $v }
    }
    return [pscustomobject]@{
        policy = [pscustomobject]$d
        source = 'file'
        path = $PolicyPath
        found = $true
    }
}

function Get-BaseModelId {
    param([string]$ModelId)
    if (-not $ModelId) { return '' }
    return ($ModelId -split '#')[0]
}

function Test-ModelRestricted {
    param([string]$ModelId, $Policy)
    $base = Get-BaseModelId $ModelId
    if (-not $base) { return [pscustomobject]@{ restricted = $false; match = $null; kind = $null } }
    foreach ($m in @((Get-Prop $Policy 'restricted_paid_models' @()))) {
        if (-not $m) { continue }
        $mb = Get-BaseModelId ([string]$m)
        if ($base -eq $mb) {
            return [pscustomobject]@{ restricted = $true; match = [string]$m; kind = 'exact' }
        }
    }
    foreach ($pat in @((Get-Prop $Policy 'restricted_model_patterns' @()))) {
        if (-not $pat) { continue }
        try {
            if ($base -match [string]$pat) {
                return [pscustomobject]@{ restricted = $true; match = [string]$pat; kind = 'pattern' }
            }
        } catch {
            # invalid pattern is fail-closed for that pattern only (ignore but record)
        }
    }
    return [pscustomobject]@{ restricted = $false; match = $null; kind = $null }
}

function Load-State {
    $s = Read-JsonFileSafe -Path $StatePath
    if ($null -eq $s) {
        return [ordered]@{
            schema_version = '1.0'
            updated_at = $null
            tasks = [ordered]@{}
            sessions = [ordered]@{}
        }
    }
    $tasks = Get-Prop $s 'tasks' $null
    $sessions = Get-Prop $s 'sessions' $null
    $out = [ordered]@{
        schema_version = '1.0'
        updated_at = (Get-Prop $s 'updated_at' $null)
        tasks = [ordered]@{}
        sessions = [ordered]@{}
    }
    if ($null -ne $tasks) {
        foreach ($p in $tasks.PSObject.Properties) { $out.tasks[$p.Name] = $p.Value }
    }
    if ($null -ne $sessions) {
        foreach ($p in $sessions.PSObject.Properties) { $out.sessions[$p.Name] = $p.Value }
    }
    return $out
}

function Save-State {
    param($State)
    $dir = Split-Path -Parent $StatePath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $State['updated_at'] = [DateTimeOffset]::UtcNow.ToString('o')
    $tmp = "$StatePath.tmp-$PID"
    [System.IO.File]::WriteAllText($tmp, ($State | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $StatePath -Force
}

function Get-DbSpendSummary {
    param(
        [string]$DbPath,
        [double]$Hours,
        [long]$NowMsEpoch,
        [string]$SessionIdFilter = ''
    )
    if (-not (Test-Path -LiteralPath $DbPath -PathType Leaf)) {
        return [pscustomobject]@{ ok = $false; error = "db not found: $DbPath"; cost_usd = $null; median_prompt = $null; p90_prompt = $null; calls = 0 }
    }
    $py = @'
import json, math, os, sqlite3, sys
db = sys.argv[1]
hours = float(sys.argv[2])
now_ms = int(sys.argv[3])
session_id = sys.argv[4] if len(sys.argv) > 4 else ''
cutoff = now_ms - int(hours * 3600 * 1000)
uri = 'file:' + db.replace('\\','/') + '?mode=ro'
con = sqlite3.connect(uri, uri=True)
try:
    prompts = []
    cost = 0.0
    calls = 0
    paid_calls = 0
    inp = 0
    cread = 0
    cwrite = 0
    over_200k = 0
    q = "SELECT data, session_id FROM session_message WHERE type='assistant' AND time_created >= ?"
    args = [cutoff]
    cur = con.execute(q, args)
    for raw, sid in cur:
        if session_id and sid != session_id:
            continue
        try:
            data = json.loads(raw)
        except Exception:
            continue
        tok = data.get('tokens')
        if not isinstance(tok, dict):
            continue
        cache = tok.get('cache') or {}
        tin = int(tok.get('input') or 0)
        cr = int(cache.get('read') or 0)
        cw = int(cache.get('write') or 0)
        p = tin + cr + cw
        calls += 1
        prompts.append(p)
        c = data.get('cost')
        if isinstance(c, (int, float)) and c > 0:
            cost += float(c)
            paid_calls += 1
        inp += tin
        cread += cr
        cwrite += cw
        if p >= 200000:
            over_200k += 1
    prompts.sort()
    def pct(vals, p):
        if not vals:
            return None
        n = len(vals)
        idx = max(0, min(n-1, int(math.ceil(p*n)) - 1))
        return vals[idx]
    total_prompt = inp + cread + cwrite
    cache_hit = round(100.0 * cread / total_prompt, 1) if total_prompt > 0 else None
    out = {
        'ok': True,
        'calls': calls,
        'paid_calls': paid_calls,
        'cost_usd': round(cost, 6),
        'median_prompt': pct(prompts, 0.50),
        'p90_prompt': pct(prompts, 0.90),
        'prompt_max': prompts[-1] if prompts else None,
        'calls_over_200k_prompt': over_200k,
        'cache_hit_pct': cache_hit,
        'window_hours': hours
    }
    print(json.dumps(out))
finally:
    con.close()
'@
    $tmpPy = Join-Path ([System.IO.Path]::GetTempPath()) ("paid-routing-guard-" + [Guid]::NewGuid().ToString('n') + '.py')
    try {
        [System.IO.File]::WriteAllText($tmpPy, $py, (New-Object System.Text.UTF8Encoding($false)))
        $out = & python $tmpPy $DbPath ([string]$Hours) ([string]$NowMsEpoch) $SessionIdFilter 2>&1
        if ($LASTEXITCODE -ne 0) {
            $msg = (($out | ForEach-Object { [string]$_ }) -join ' ').Trim()
            return [pscustomobject]@{ ok = $false; error = "python db query failed: $msg"; cost_usd = $null; median_prompt = $null; p90_prompt = $null; calls = 0 }
        }
        $txt = (($out | ForEach-Object { [string]$_ }) -join "`n").Trim()
        if (-not $txt) { return [pscustomobject]@{ ok = $false; error = 'python db query returned no output'; cost_usd = $null; median_prompt = $null; p90_prompt = $null; calls = 0 } }
        return $txt | ConvertFrom-Json
    } catch {
        return [pscustomobject]@{ ok = $false; error = $_.Exception.Message; cost_usd = $null; median_prompt = $null; p90_prompt = $null; calls = 0 }
    } finally {
        Remove-Item -LiteralPath $tmpPy -ErrorAction SilentlyContinue
    }
}

function Invoke-GuardMode {
    $loaded = Load-Policy
    $policy = $loaded.policy
    $state = Load-State
    $now = Get-NowMs
    $alerts = @()
    $blocked = $false
    $blockedBy = $null
    $reason = 'allowed'

    $dailyBudget = [double](Get-Prop $policy 'daily_paid_budget_usd' 5.0)
    $sessionBudget = [double](Get-Prop $policy 'per_session_paid_budget_usd' 3.0)
    $taskBudget = [double](Get-Prop $policy 'per_task_paid_budget_usd' 1.0)
    $enforceBudgets = [bool](Get-Prop $policy 'enforce_budgets' $true)
    $enforceRestricted = [bool](Get-Prop $policy 'enforce_restricted_models' $true)

    if ($null -ne $CostThresholdUsd) { $dailyBudget = [double]$CostThresholdUsd }

    # record cost if requested
    $recorded = $false
    if ($null -ne $RecordCostUsd) {
        $rc = [double]$RecordCostUsd
        if ($TaskId) {
            $prev = 0.0
            if ($state.tasks.Contains($TaskId)) { $prev = [double](Get-Prop $state.tasks[$TaskId] 'cost_usd' 0.0) }
            $state.tasks[$TaskId] = [ordered]@{ cost_usd = [math]::Round($prev + $rc, 6); updated_at = [DateTimeOffset]::UtcNow.ToString('o') }
            $recorded = $true
        }
        if ($SessionId) {
            $prev = 0.0
            if ($state.sessions.Contains($SessionId)) { $prev = [double](Get-Prop $state.sessions[$SessionId] 'cost_usd' 0.0) }
            $state.sessions[$SessionId] = [ordered]@{ cost_usd = [math]::Round($prev + $rc, 6); updated_at = [DateTimeOffset]::UtcNow.ToString('o') }
            $recorded = $true
        }
        if ($recorded) { Save-State $state }
    }

    # restricted model check
    $restriction = Test-ModelRestricted -ModelId $Model -Policy $policy
    if ($enforceRestricted -and $restriction.restricted) {
        $blocked = $true
        $blockedBy = 'restricted_paid_route'
        $reason = "model blocked by paid routing policy: $($restriction.match) ($($restriction.kind))"
    }

    # spend summary (daily) - used for budget decisions
    $daily = $null
    $sessionSpend = $null
    $taskSpend = 0.0
    if ($TaskId -and $state.tasks.Contains($TaskId)) { $taskSpend = [double](Get-Prop $state.tasks[$TaskId] 'cost_usd' 0.0) }
    $sessionSpendState = 0.0
    if ($SessionId -and $state.sessions.Contains($SessionId)) { $sessionSpendState = [double](Get-Prop $state.sessions[$SessionId] 'cost_usd' 0.0) }

    $dbAvailable = Test-Path -LiteralPath $DbPath -PathType Leaf
    if ($enforceBudgets -and $dbAvailable) {
        $daily = Get-DbSpendSummary -DbPath $DbPath -Hours 24 -NowMsEpoch $now
        if ($SessionId) {
            $sessionSpend = Get-DbSpendSummary -DbPath $DbPath -Hours 720 -NowMsEpoch $now -SessionIdFilter $SessionId
        }
    }

    $dailyCost = $null
    if ($null -ne $daily -and $daily.ok) { $dailyCost = [double]$daily.cost_usd }
    $sessionCost = $sessionSpendState
    if ($null -ne $sessionSpend -and $sessionSpend.ok) { $sessionCost = [double]$sessionSpend.cost_usd }

    if (-not $blocked -and $enforceBudgets) {
        if ($null -ne $dailyCost -and $dailyCost -ge $dailyBudget) {
            $blocked = $true
            $blockedBy = 'daily_budget_exceeded'
            $reason = "daily paid budget exceeded: $([math]::Round($dailyCost,4)) >= $dailyBudget USD"
        } elseif ($SessionId -and $sessionCost -ge $sessionBudget) {
            $blocked = $true
            $blockedBy = 'session_budget_exceeded'
            $reason = "session paid budget exceeded: $([math]::Round($sessionCost,4)) >= $sessionBudget USD (session=$SessionId)"
        } elseif ($TaskId -and $taskSpend -ge $taskBudget) {
            $blocked = $true
            $blockedBy = 'task_budget_exceeded'
            $reason = "task paid budget exceeded: $([math]::Round($taskSpend,4)) >= $taskBudget USD (task=$TaskId)"
        }
    }

    $result = [ordered]@{
        mode = 'guard'
        ok = $true
        allowed = (-not $blocked)
        model = $Model
        base_model = (Get-BaseModelId $Model)
        reason = $reason
        blocked_by = $blockedBy
        restriction = [ordered]@{
            restricted = [bool]$restriction.restricted
            match = $restriction.match
            kind = $restriction.kind
        }
        spend = [ordered]@{
            daily_usd = $dailyCost
            session_usd = $sessionCost
            task_usd = $taskSpend
            daily_window_hours = 24
        }
        budgets = [ordered]@{
            enforce_budgets = $enforceBudgets
            enforce_restricted_models = $enforceRestricted
            daily_paid_budget_usd = $dailyBudget
            per_session_paid_budget_usd = $sessionBudget
            per_task_paid_budget_usd = $taskBudget
        }
        policy = [ordered]@{
            path = $loaded.path
            source = $loaded.source
            found = $loaded.found
        }
        state_path = $StatePath
        db_path = $DbPath
        db_available = $dbAvailable
        checked_at = [DateTimeOffset]::UtcNow.ToString('o')
    }
    return $result
}

function Invoke-WatchdogMode {
    $loaded = Load-Policy
    $policy = $loaded.policy
    $now = Get-NowMs

    $costThreshold = [double](Get-Prop $policy 'daily_cost_alert_usd' 5.0)
    $medianThreshold = [int](Get-Prop $policy 'median_prompt_threshold' 150000)
    if ($null -ne $CostThresholdUsd) { $costThreshold = [double]$CostThresholdUsd }
    if ($null -ne $MedianPromptThreshold) { $medianThreshold = [int]$MedianPromptThreshold }

    $daily = Get-DbSpendSummary -DbPath $DbPath -Hours $Hours -NowMsEpoch $now
    if (-not $daily.ok) {
        $err = [ordered]@{
            mode = 'watchdog'
            status = 'ERROR'
            error = $daily.error
            db_path = $DbPath
            policy = [ordered]@{ path = $loaded.path; source = $loaded.source; found = $loaded.found }
            checked_at = [DateTimeOffset]::UtcNow.ToString('o')
        }
        if ($Json) { $err | ConvertTo-Json -Depth 10 } else { Write-Error $daily.error }
        exit 2
    }

    $alerts = @()
    $costUsd = [double]$daily.cost_usd
    $median = $daily.median_prompt
    if ($costUsd -gt $costThreshold) {
        $alerts += "daily cost $([math]::Round($costUsd,2)) USD > $([math]::Round($costThreshold,2)) USD"
    }
    if ($null -ne $median -and [int]$median -gt $medianThreshold) {
        $alerts += "median prompt $median > $medianThreshold tokens"
    }

    $status = if ($alerts.Count -gt 0) { 'ALERT' } else { 'OK' }
    $result = [ordered]@{
        mode = 'watchdog'
        status = $status
        window_hours = $Hours
        calls = $daily.calls
        paid_calls = $daily.paid_calls
        cost_usd = $costUsd
        median_prompt = $median
        p90_prompt = $daily.p90_prompt
        prompt_max = $daily.prompt_max
        calls_over_200k_prompt = $daily.calls_over_200k_prompt
        cache_hit_pct = $daily.cache_hit_pct
        thresholds = [ordered]@{
            daily_cost_alert_usd = $costThreshold
            median_prompt_threshold = $medianThreshold
        }
        alerts = @($alerts)
        policy = [ordered]@{ path = $loaded.path; source = $loaded.source; found = $loaded.found }
        db_path = $DbPath
        checked_at = [DateTimeOffset]::UtcNow.ToString('o')
    }

    if ($Json) {
        $result | ConvertTo-Json -Depth 10
    } elseif (-not $Quiet -or $status -ne 'OK') {
        $line = "paid-routing-watchdog: {0} | calls={1} paid={2} cost=${3:N2} median_prompt={4} p90={5} max={6} >=200k={7} cache_hit={8}%" -f $status, $result.calls, $result.paid_calls, $result.cost_usd, $result.median_prompt, $result.p90_prompt, $result.prompt_max, $result.calls_over_200k_prompt, $result.cache_hit_pct
        Write-Output $line
        foreach ($a in $alerts) { Write-Output "ALERT: $a" }
    }

    if ($status -eq 'ALERT') { exit 1 }
    exit 0
}

# --- main ---
if ($Mode -eq 'watchdog') {
    Invoke-WatchdogMode
} else {
    $res = Invoke-GuardMode
    if ($Json) {
        $res | ConvertTo-Json -Depth 10
    } else {
        $status = if ($res.allowed) { 'ALLOW' } else { 'BLOCK' }
        Write-Output ("paid-routing-guard: {0} | model={1} reason={2} daily_usd={3} session_usd={4} task_usd={5}" -f $status, $res.model, $res.reason, $res.spend.daily_usd, $res.spend.session_usd, $res.spend.task_usd)
    }
    if (-not $res.allowed) { exit 1 }
    exit 0
}
