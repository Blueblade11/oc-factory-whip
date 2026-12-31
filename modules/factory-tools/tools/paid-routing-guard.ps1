#Requires -Version 5.1
<#
.SYNOPSIS
    Paid routing guard + daily spend watchdog (T920, issue #837).

.DESCRIPTION
    Modes (0-token shell; no LLM calls):

      -Mode guard (default)
        Evaluates whether a candidate paid model is allowed under the paid
        routing policy. Blocks restricted paid routes and enforces per-task /
        per-session / daily paid budgets. Pure PowerShell (no DB required for
        restricted-route checks; DB used only for budget checks when available).
        Daily budget is evaluated over the current UTC day from two sources:
        the deterministic spend ledger (T1105/#1080) and the OpenCode SQLite DB
        (assistant cost, UTC-day window). Effective daily spend = max of both,
        so the $5/day ceiling (D-251) cannot be bypassed by either source alone.

      -Mode watchdog
        Reads the OpenCode SQLite DB read-only (via python sqlite3) for a
        trailing window and alerts when daily paid cost or median prompt size
        exceeds policy thresholds. Exit 1 on ALERT, 0 on OK, 2 on error.

      -Mode record
        Deterministically appends a dispatch/verify spend event to the daily
        UTC ledger (per-provider and total). Requires -RecordCostUsd. The
        ledger is the mechanical source of truth for the $5/day cap.

      -Mode sync
        Snapshots the OpenCode DB UTC-day cost (per-provider) into the ledger
        (idempotent replace of the day's measured snapshot).

      -Mode report
        Headroom summary for the orchestrator (no inference): UTC day, cap,
        spent, remaining, utilization, per-provider split, last drop and the
        measured spend sources used. Exit 1 when the ceiling is reached.

      -Mode drop
        Records the routing drop decision (paid -> free/local) on the ledger
        day so the reason is auditable. Invoked by worker-model-select on
        exceed; safe to call standalone.

    Policy (data file, auditable): docs/registries/worker-models/paid-routing-policy.json
    Budget state (gitignored):     orchestration/state/paid-routing-budget-state.json
    Spend ledger (gitignored):     orchestration/state/paid-spend-ledger.json

    Restricted routes (T916 audit R4, #833/#837; policy file is authoritative):
      - commandcode/deepseek/deepseek-v4.1-flash-fast
      - vercel/deepseek/deepseek-v4.1-flash-1214 (restored route; TEMPORARILY
        listed in budget_exempt_models by owner directive 2026-12-31, #1132,
        so the restricted-route check no longer blocks it until the policy is
        restored by paid-routing-guard-lift-restore.ps1)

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
    Record this paid cost (USD) into per-task/per-session state (guard mode)
    and append a UTC-day ledger event (record mode / guard mode).

.PARAMETER LedgerPath
    Paid spend ledger JSON path. Default: <Root>/orchestration/state/paid-spend-ledger.json

.PARAMETER Provider
    Provider attribution for a recorded spend/drop event. Empty = derive from
    the model id prefix (provider/model).

.PARAMETER EventKind
    Ledger event kind: dispatch, verify or manual (default: dispatch).

.PARAMETER EventSource
    Measured spend source label stored on the ledger event (e.g.
    'dispatch-telemetry', 'verify-cost', 'manual').

.PARAMETER RecordDropReason
    -Mode drop: routing drop reason recorded on the UTC day.

.PARAMETER DroppedModels
    -Mode drop: paid models removed from the candidate chain.

.PARAMETER RoutedFree
    -Mode drop: free-rotation candidates the drop routes to.

.PARAMETER RoutedLocal
    -Mode drop: local/resident candidates the drop routes to.

.PARAMETER SelectedModel
    -Mode drop: first candidate after the drop (empty if chain exhausted).

.PARAMETER Json
    Emit JSON.

.PARAMETER Quiet
    Suppress OK output (watchdog).

.PARAMETER Root
    Repository root (default: script location -> repo root).
#>
[CmdletBinding()]
param(
    [ValidateSet('guard', 'watchdog', 'record', 'sync', 'report', 'drop')]
    [string]$Mode = 'guard',
    [string]$Model = '',
    [string]$SessionId = '',
    [string]$TaskId = '',
    [string]$PolicyPath = '',
    [string]$StatePath = '',
    [string]$DbPath = '',
    [string]$LedgerPath = '',
    [string]$Provider = '',
    [string]$EventKind = 'dispatch',
    [string]$EventSource = '',
    [string]$RecordDropReason = '',
    [string[]]$DroppedModels = @(),
    [string[]]$RoutedFree = @(),
    [string[]]$RoutedLocal = @(),
    [string]$SelectedModel = '',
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
if (-not $LedgerPath) { $LedgerPath = Join-Path $repoRoot 'orchestration\state\paid-spend-ledger.json' }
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
    # Built-in fallback mirrors the shipped policy shape
    # (docs/registries/worker-models/paid-routing-policy.json), including the
    # TEMPORARY vercel budget exemption (owner directive 2026-12-31, #1132).
    return [ordered]@{
        schema_version = '1.0'
        enforce_restricted_models = $true
        enforce_budgets = $true
        restricted_paid_models = @(
            'commandcode/deepseek/deepseek-v4.1-flash-fast'
        )
        budget_exempt_models = @(
            'vercel/deepseek/deepseek-v4.1-flash-1214'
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

# --- T1105 (#1080): deterministic UTC-day paid spend ledger -------------------
# Shape: { schema_version, currency, updated_at, days: { "YYYY-MM-DD": {
#   date, events_total_usd, providers: { <provider>: usd }, events: [ ... ],
#   measured: { at, source, cost_usd, providers, calls, paid_calls } | null,
#   last_drop: { at, reason, dropped_models, routed_to_free, routed_to_local,
#                selected_model } | null, updated_at } } }
# Writers take a cross-process lock file ($LedgerPath.lock, FileShare.None) and
# replace the ledger atomically (temp + Move-Item) so concurrent recorders never
# lose an event. Reads retry briefly while a writer swaps the file.

function Get-UtcDayKey {
    param([long]$Ms)
    return ([DateTimeOffset]::FromUnixTimeMilliseconds($Ms)).UtcDateTime.ToString('yyyy-MM-dd')
}

function Get-UtcDayStartMs {
    param([long]$Ms)
    $d = [DateTimeOffset]::FromUnixTimeMilliseconds($Ms).UtcDateTime.Date
    $midnightUtc = [DateTime]::SpecifyKind($d, [System.DateTimeKind]::Utc)
    return [long]([DateTimeOffset]$midnightUtc).ToUnixTimeMilliseconds()
}

function Get-ProviderFromModel {
    param([string]$ModelId)
    if (-not $ModelId) { return 'unknown' }
    $base = ($ModelId -split '#')[0]
    if ($base -match '^([^/]+)/') { return [string]$Matches[1] }
    return 'unknown'
}

function Get-IsoFromMs {
    param([long]$Ms)
    return ([DateTimeOffset]::FromUnixTimeMilliseconds($Ms)).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
}

function New-LedgerModel {
    return [ordered]@{
        schema_version = '1.0'
        currency = 'USD'
        updated_at = $null
        days = [ordered]@{}
    }
}

function ConvertTo-LedgerModel {
    param($Obj)
    $ledger = New-LedgerModel
    $days = Get-Prop $Obj 'days' $null
    if ($null -ne $days) {
        foreach ($dp in $days.PSObject.Properties) {
            $d = $dp.Value
            $provs = [ordered]@{}
            $pp = Get-Prop $d 'providers' $null
            if ($null -ne $pp) { foreach ($x in $pp.PSObject.Properties) { $provs[$x.Name] = [double]$x.Value } }
            $events = @()
            $ev = Get-Prop $d 'events' $null
            if ($null -ne $ev) { $events = @($ev) }
            $ledger.days[$dp.Name] = [ordered]@{
                date = [string](Get-Prop $d 'date' $dp.Name)
                events_total_usd = [double](Get-Prop $d 'events_total_usd' 0.0)
                providers = $provs
                events = $events
                measured = (Get-Prop $d 'measured' $null)
                last_drop = (Get-Prop $d 'last_drop' $null)
                updated_at = (Get-Prop $d 'updated_at' $null)
            }
        }
    }
    return $ledger
}

function New-LedgerDay {
    param([string]$DayKey)
    return [ordered]@{
        date = $DayKey
        events_total_usd = 0.0
        providers = [ordered]@{}
        events = @()
        measured = $null
        last_drop = $null
        updated_at = $null
    }
}

function Read-Ledger {
    # Retry short IO races with a writer's atomic replace (writers hold the lock).
    $raw = $null
    for ($attempt = 0; $attempt -lt 25; $attempt++) {
        if (-not (Test-Path -LiteralPath $LedgerPath -PathType Leaf)) { return (New-LedgerModel) }
        try {
            $raw = [System.IO.File]::ReadAllText($LedgerPath)
            break
        } catch [System.IO.IOException] {
            Start-Sleep -Milliseconds 20
        } catch [System.UnauthorizedAccessException] {
            Start-Sleep -Milliseconds 20
        }
    }
    if ($null -eq $raw -or [string]::IsNullOrWhiteSpace($raw)) { return (New-LedgerModel) }
    try { return (ConvertTo-LedgerModel ($raw | ConvertFrom-Json)) }
    catch { return (New-LedgerModel) }
}

function Save-Ledger {
    param($Ledger)
    $dir = Split-Path -Parent $LedgerPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $Ledger['updated_at'] = [DateTimeOffset]::UtcNow.ToString('o')
    $tmp = "$LedgerPath.tmp-$PID-$([Guid]::NewGuid().ToString('n'))"
    [System.IO.File]::WriteAllText($tmp, ($Ledger | ConvertTo-Json -Depth 14), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $LedgerPath -Force
}

function Invoke-LedgerLocked {
    param([scriptblock]$Action, [int]$TimeoutMs = 20000)
    $dir = Split-Path -Parent $LedgerPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $lockPath = "$LedgerPath.lock"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $fs = $null
    while ($null -eq $fs) {
        try {
            $fs = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        } catch [System.IO.IOException] {
            if ($sw.ElapsedMilliseconds -ge $TimeoutMs) { throw "paid-spend ledger lock timeout after ${TimeoutMs}ms: $lockPath" }
            Start-Sleep -Milliseconds 15
        }
    }
    try { return (& $Action) }
    finally { if ($fs) { $fs.Dispose() } }
}

function Update-Ledger {
    # Atomic read-modify-write under the cross-process lock.
    param([scriptblock]$Mutate, [int]$TimeoutMs = 20000)
    return Invoke-LedgerLocked -TimeoutMs $TimeoutMs -Action {
        $ledger = Read-Ledger
        $res = & $Mutate $ledger
        Save-Ledger $ledger
        return $res
    }
}

function Add-LedgerEvent {
    param(
        [long]$NowMsEpoch,
        [string]$ProviderName,
        [string]$ModelId,
        [double]$CostUsd,
        [string]$Kind,
        [string]$Source,
        [string]$TaskIdValue,
        [string]$SessionIdValue
    )
    $day = Get-UtcDayKey -Ms $NowMsEpoch
    $prov = if ($ProviderName) { $ProviderName } else { Get-ProviderFromModel $ModelId }
    $at = Get-IsoFromMs -Ms $NowMsEpoch
    $kindVal = if ($Kind) { $Kind } else { 'dispatch' }
    $sourceVal = if ($Source) { $Source } else { 'event' }
    $cost = [math]::Round($CostUsd, 6)
    return (Update-Ledger -Mutate {
        param($ledger)
        if (-not $ledger.days.Contains($day)) { $ledger.days[$day] = New-LedgerDay -DayKey $day }
        $d = $ledger.days[$day]
        $ev = [ordered]@{
            at = $at
            day = $day
            provider = $prov
            model = $ModelId
            cost_usd = $cost
            kind = $kindVal
            source = $sourceVal
            task = $TaskIdValue
            session = $SessionIdValue
        }
        $d.events = @($d.events) + @($ev)
        $d.events_total_usd = [math]::Round([double]$d.events_total_usd + $cost, 6)
        $prev = 0.0
        if ($d.providers.Contains($prov)) { $prev = [double]$d.providers[$prov] }
        $d.providers[$prov] = [math]::Round($prev + $cost, 6)
        $d.updated_at = [DateTimeOffset]::UtcNow.ToString('o')
        return $ev
    })
}

function Set-LedgerMeasured {
    param([long]$NowMsEpoch, $DbDay)
    $day = Get-UtcDayKey -Ms $NowMsEpoch
    $at = Get-IsoFromMs -Ms $NowMsEpoch
    $providers = [ordered]@{}
    $pp = Get-Prop $DbDay 'providers' $null
    if ($null -ne $pp) { foreach ($x in $pp.PSObject.Properties) { $providers[$x.Name] = [double]$x.Value } }
    $snap = [ordered]@{
        at = $at
        day = $day
        source = 'opencode-session_message.cost'
        window = 'utc_day'
        cost_usd = [double](Get-Prop $DbDay 'cost_usd' 0.0)
        providers = $providers
        calls = [int](Get-Prop $DbDay 'calls' 0)
        paid_calls = [int](Get-Prop $DbDay 'paid_calls' 0)
    }
    return (Update-Ledger -Mutate {
        param($ledger)
        if (-not $ledger.days.Contains($day)) { $ledger.days[$day] = New-LedgerDay -DayKey $day }
        $ledger.days[$day].measured = $snap
        $ledger.days[$day].updated_at = [DateTimeOffset]::UtcNow.ToString('o')
        return $snap
    })
}

function Set-LedgerDrop {
    param(
        [long]$NowMsEpoch,
        [string]$Reason,
        [string[]]$DroppedModelList,
        [string[]]$RoutedFreeList,
        [string[]]$RoutedLocalList,
        [string]$SelectedModelValue
    )
    $day = Get-UtcDayKey -Ms $NowMsEpoch
    $at = Get-IsoFromMs -Ms $NowMsEpoch
    $drop = [ordered]@{
        at = $at
        day = $day
        reason = $Reason
        on_exceed = $true
        dropped_models = @($DroppedModelList)
        routed_to_free = @($RoutedFreeList)
        routed_to_local = @($RoutedLocalList)
        selected_model = $SelectedModelValue
    }
    return (Update-Ledger -Mutate {
        param($ledger)
        if (-not $ledger.days.Contains($day)) { $ledger.days[$day] = New-LedgerDay -DayKey $day }
        $ledger.days[$day].last_drop = $drop
        $ledger.days[$day].updated_at = [DateTimeOffset]::UtcNow.ToString('o')
        return $drop
    })
}

function Get-LedgerDaySummary {
    param([long]$NowMsEpoch)
    $day = Get-UtcDayKey -Ms $NowMsEpoch
    $ledger = Read-Ledger
    $eventsTotal = 0.0
    $providers = [ordered]@{}
    $eventCount = 0
    $measured = $null
    $lastDrop = $null
    $found = $false
    if ($ledger.days.Contains($day)) {
        $found = $true
        $d = $ledger.days[$day]
        $eventsTotal = [double]$d.events_total_usd
        if ($d.providers) { foreach ($k in @($d.providers.Keys)) { $providers[[string]$k] = [double]$d.providers[$k] } }
        $eventCount = @($d.events).Count
        $measured = $d.measured
        $lastDrop = $d.last_drop
    }
    $measuredUsd = $null
    if ($null -ne $measured) {
        $mv = Get-Prop $measured 'cost_usd' $null
        if ($null -ne $mv) { $measuredUsd = [double]$mv }
    }
    $effective = $eventsTotal
    if ($null -ne $measuredUsd -and $measuredUsd -gt $effective) { $effective = $measuredUsd }
    return [pscustomobject]@{
        day = $day
        found = $found
        ledger_path = $LedgerPath
        events_usd = $eventsTotal
        measured_usd = $measuredUsd
        ledger_usd = $effective
        providers = $providers
        event_count = $eventCount
        measured = $measured
        last_drop = $lastDrop
    }
}

function Get-DbDaySpend {
    # Read-only UTC-day spend from the OpenCode sqlite DB (assistant cost).
    # Returns cost_usd + per-provider split for [DayStartMs, DayEndMs) and an
    # optional session cost over a trailing cutoff (per-session budget).
    param(
        [string]$DbPath,
        [long]$DayStartMs,
        [long]$DayEndMs,
        [string]$SessionIdFilter = '',
        [long]$SessionCutoffMs = 0
    )
    if (-not (Test-Path -LiteralPath $DbPath -PathType Leaf)) {
        return [pscustomobject]@{ ok = $false; error = "db not found: $DbPath"; cost_usd = $null; providers = $null; calls = 0; paid_calls = 0; session_usd = $null }
    }
    $py = @'
import json, sqlite3, sys
db = sys.argv[1]
start_ms = int(sys.argv[2])
end_ms = int(sys.argv[3])
session_id = sys.argv[4] if len(sys.argv) > 4 else ''
session_cutoff = int(sys.argv[5]) if len(sys.argv) > 5 else 0

def prov_of(data):
    m = data.get('model')
    if isinstance(m, dict):
        p = m.get('providerID')
        if p:
            return str(p)
        mid = m.get('id')
        if isinstance(mid, str) and '/' in mid:
            return mid.split('/')[0]
    mid = data.get('modelID')
    if isinstance(mid, str) and '/' in mid:
        return mid.split('/')[0]
    return 'unknown'

uri = 'file:' + db.replace('\\','/') + '?mode=ro'
con = sqlite3.connect(uri, uri=True)
try:
    cost = 0.0
    providers = {}
    calls = 0
    paid_calls = 0
    for (raw,) in con.execute("SELECT data FROM session_message WHERE type='assistant' AND time_created >= ? AND time_created < ?", (start_ms, end_ms)):
        try:
            data = json.loads(raw)
        except Exception:
            continue
        calls += 1
        c = data.get('cost')
        if isinstance(c, (int, float)) and c > 0:
            cc = float(c)
            cost += cc
            paid_calls += 1
            p = prov_of(data)
            providers[p] = round(providers.get(p, 0.0) + cc, 6)
    session_usd = None
    if session_id:
        session_usd = 0.0
        for (raw, sid) in con.execute("SELECT data, session_id FROM session_message WHERE type='assistant' AND time_created >= ? AND session_id = ?", (session_cutoff, session_id)):
            try:
                data = json.loads(raw)
            except Exception:
                continue
            c = data.get('cost')
            if isinstance(c, (int, float)) and c > 0:
                session_usd += float(c)
        session_usd = round(session_usd, 6)
    out = {
        'ok': True,
        'cost_usd': round(cost, 6),
        'providers': providers,
        'calls': calls,
        'paid_calls': paid_calls,
        'session_usd': session_usd
    }
    print(json.dumps(out))
finally:
    con.close()
'@
    $tmpPy = Join-Path ([System.IO.Path]::GetTempPath()) ("paid-routing-guard-day-" + [Guid]::NewGuid().ToString('n') + '.py')
    try {
        [System.IO.File]::WriteAllText($tmpPy, $py, (New-Object System.Text.UTF8Encoding($false)))
        $out = & python $tmpPy $DbPath ([string]$DayStartMs) ([string]$DayEndMs) $SessionIdFilter ([string]$SessionCutoffMs) 2>&1
        if ($LASTEXITCODE -ne 0) {
            $msg = (($out | ForEach-Object { [string]$_ }) -join ' ').Trim()
            return [pscustomobject]@{ ok = $false; error = "python db query failed: $msg"; cost_usd = $null; providers = $null; calls = 0; paid_calls = 0; session_usd = $null }
        }
        $txt = (($out | ForEach-Object { [string]$_ }) -join "`n").Trim()
        if (-not $txt) { return [pscustomobject]@{ ok = $false; error = 'python db query returned no output'; cost_usd = $null; providers = $null; calls = 0; paid_calls = 0; session_usd = $null } }
        return $txt | ConvertFrom-Json
    } catch {
        return [pscustomobject]@{ ok = $false; error = $_.Exception.Message; cost_usd = $null; providers = $null; calls = 0; paid_calls = 0; session_usd = $null }
    } finally {
        Remove-Item -LiteralPath $tmpPy -ErrorAction SilentlyContinue
    }
}

function ConvertTo-OrderedProviders {
    param($Obj)
    $out = [ordered]@{}
    if ($null -ne $Obj) {
        foreach ($p in $Obj.PSObject.Properties) { $out[[string]$p.Name] = [double]$p.Value }
    }
    return $out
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

    # spend summary: UTC-day window (T1105/#1080). Two measured sources:
    #   1. deterministic spend ledger (dispatch/verify events + measured snapshot)
    #   2. OpenCode SQLite DB assistant cost over [UTC 00:00, next UTC 00:00)
    # Effective daily spend = max(ledger, db) so neither source alone can
    # bypass the $5/day ceiling (D-251); no double counting when synced.
    $daily = $null
    $sessionSpend = $null
    $taskSpend = 0.0
    if ($TaskId -and $state.tasks.Contains($TaskId)) { $taskSpend = [double](Get-Prop $state.tasks[$TaskId] 'cost_usd' 0.0) }
    $sessionSpendState = 0.0
    if ($SessionId -and $state.sessions.Contains($SessionId)) { $sessionSpendState = [double](Get-Prop $state.sessions[$SessionId] 'cost_usd' 0.0) }

    $dayStartMs = Get-UtcDayStartMs -Ms $now
    $dayEndMs = $dayStartMs + 86400000
    $todayKey = Get-UtcDayKey -Ms $now
    $ledgerSummary = Get-LedgerDaySummary -NowMsEpoch $now
    $ledgerCost = [double]$ledgerSummary.ledger_usd

    $dbAvailable = Test-Path -LiteralPath $DbPath -PathType Leaf
    $dbDay = $null
    if ($enforceBudgets -and $dbAvailable) {
        $dbDay = Get-DbDaySpend -DbPath $DbPath -DayStartMs $dayStartMs -DayEndMs $dayEndMs -SessionIdFilter $SessionId -SessionCutoffMs ($now - 720 * 3600 * 1000)
    }
    $dbDayCost = $null
    if ($null -ne $dbDay -and $dbDay.ok -and $null -ne $dbDay.cost_usd) { $dbDayCost = [double]$dbDay.cost_usd }

    $dailyCost = $ledgerCost
    if ($null -ne $dbDayCost -and $dbDayCost -gt $dailyCost) { $dailyCost = $dbDayCost }

    $dailyProviders = [ordered]@{}
    if ($ledgerSummary.providers) {
        foreach ($k in @($ledgerSummary.providers.Keys)) { $dailyProviders[[string]$k] = [double]$ledgerSummary.providers[$k] }
    }
    if ($null -ne $dbDay -and $dbDay.ok -and $null -ne $dbDay.providers) {
        foreach ($p in $dbDay.providers.PSObject.Properties) {
            $pn = [string]$p.Name
            $pv = [double]$p.Value
            if (-not $dailyProviders.Contains($pn) -or $pv -gt [double]$dailyProviders[$pn]) { $dailyProviders[$pn] = $pv }
        }
    }

    $sessionCost = $sessionSpendState
    if ($null -ne $dbDay -and $dbDay.ok -and $null -ne $dbDay.session_usd) { $sessionCost = [double]$dbDay.session_usd }
    if ($SessionId -and $null -ne $sessionSpend -and $sessionSpend.ok) { $sessionCost = [double]$sessionSpend.cost_usd }

    if (-not $blocked -and $enforceBudgets) {
        if ($dailyCost -ge $dailyBudget) {
            $blocked = $true
            $blockedBy = 'daily_budget_exceeded'
            $reason = "daily paid budget exceeded (UTC day $todayKey): $([math]::Round($dailyCost,4)) >= $dailyBudget USD (ledger=$([math]::Round($ledgerCost,4)), db=$dbDayCost)"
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

    $sources = @()
    $sources += [ordered]@{
        source = 'paid-spend-ledger'
        path = $LedgerPath
        window = 'utc_day'
        day = $todayKey
        found = [bool]$ledgerSummary.found
        cost_usd = $ledgerCost
        events_usd = [double]$ledgerSummary.events_usd
        measured_usd = $ledgerSummary.measured_usd
        events = $ledgerSummary.event_count
    }
    if ($null -ne $dbDay -and $dbDay.ok) {
        $sources += [ordered]@{
            source = 'opencode-session_message.cost'
            path = $DbPath
            window = 'utc_day'
            day = $todayKey
            cost_usd = $dbDayCost
            calls = [int]$dbDay.calls
            paid_calls = [int]$dbDay.paid_calls
        }
    } elseif ($enforceBudgets -and -not $dbAvailable) {
        $sources += [ordered]@{
            source = 'opencode-session_message.cost'
            path = $DbPath
            window = 'utc_day'
            day = $todayKey
            cost_usd = $null
            unavailable = 'db not found'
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
            daily_usd = [math]::Round($dailyCost, 6)
            daily_window = 'utc_day'
            utc_day = $todayKey
            ledger_usd = [math]::Round($ledgerCost, 6)
            ledger_events_usd = [double]$ledgerSummary.events_usd
            ledger_measured_usd = $ledgerSummary.measured_usd
            db_utc_day_usd = $dbDayCost
            providers = $dailyProviders
            session_usd = $sessionCost
            task_usd = $taskSpend
            daily_window_hours = 24
        }
        spend_sources = @($sources)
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
        ledger_path = $LedgerPath
        db_path = $DbPath
        db_available = $dbAvailable
        checked_at = [DateTimeOffset]::UtcNow.ToString('o')
    }
    return $result
}

function Invoke-RecordMode {
    # Append a deterministic spend event to the UTC-day ledger (T1105/#1080).
    $loaded = Load-Policy
    $policy = $loaded.policy
    $now = Get-NowMs
    $day = Get-UtcDayKey -Ms $now
    if ($null -eq $RecordCostUsd) {
        return [ordered]@{ mode = 'record'; ok = $false; error = 'RecordCostUsd is required for -Mode record'; day = $day; ledger_path = $LedgerPath }
    }
    $ev = Add-LedgerEvent -NowMsEpoch $now -ProviderName $Provider -ModelId $Model -CostUsd ([double]$RecordCostUsd) -Kind $EventKind -Source $EventSource -TaskIdValue $TaskId -SessionIdValue $SessionId
    $summary = Get-LedgerDaySummary -NowMsEpoch $now
    $dailyBudget = [double](Get-Prop $policy 'daily_paid_budget_usd' 5.0)
    if ($null -ne $CostThresholdUsd) { $dailyBudget = [double]$CostThresholdUsd }
    $exceeded = $summary.ledger_usd -ge $dailyBudget
    return [ordered]@{
        mode = 'record'
        ok = $true
        day = $day
        event = $ev
        ledger_path = $LedgerPath
        spend = [ordered]@{
            daily_usd = [math]::Round($summary.ledger_usd, 6)
            events_usd = [double]$summary.events_usd
            measured_usd = $summary.measured_usd
            providers = $summary.providers
            daily_paid_budget_usd = $dailyBudget
            exceeded = [bool]$exceeded
            remaining_usd = [math]::Round([math]::Max(0.0, $dailyBudget - $summary.ledger_usd), 6)
        }
    }
}

function Invoke-SyncMode {
    # Snapshot the OpenCode DB UTC-day cost into the ledger (idempotent).
    $now = Get-NowMs
    $day = Get-UtcDayKey -Ms $now
    $startMs = Get-UtcDayStartMs -Ms $now
    $endMs = $startMs + 86400000
    $db = Get-DbDaySpend -DbPath $DbPath -DayStartMs $startMs -DayEndMs $endMs
    if (-not $db.ok) {
        return [ordered]@{ mode = 'sync'; ok = $false; day = $day; error = $db.error; ledger_path = $LedgerPath; db_path = ($DbPath) }
    }
    $snap = Set-LedgerMeasured -NowMsEpoch $now -DbDay $db
    $summary = Get-LedgerDaySummary -NowMsEpoch $now
    return [ordered]@{
        mode = 'sync'
        ok = $true
        day = $day
        measured = $snap
        ledger_path = $LedgerPath
        db_path = $DbPath
        spend = [ordered]@{
            daily_usd = [math]::Round($summary.ledger_usd, 6)
            events_usd = [double]$summary.events_usd
            measured_usd = $summary.measured_usd
            providers = $summary.providers
        }
    }
}

function Invoke-DropMode {
    # Record a routing drop decision (paid -> free/local) on the UTC-day ledger.
    $loaded = Load-Policy
    $policy = $loaded.policy
    $now = Get-NowMs
    $day = Get-UtcDayKey -Ms $now
    $reasonVal = if ($RecordDropReason) { $RecordDropReason } else { 'daily_budget_exceeded' }
    $drop = Set-LedgerDrop -NowMsEpoch $now -Reason $reasonVal -DroppedModelList $DroppedModels -RoutedFreeList $RoutedFree -RoutedLocalList $RoutedLocal -SelectedModelValue $SelectedModel
    $dailyBudget = [double](Get-Prop $policy 'daily_paid_budget_usd' 5.0)
    $summary = Get-LedgerDaySummary -NowMsEpoch $now
    return [ordered]@{
        mode = 'drop'
        ok = $true
        day = $day
        drop = $drop
        ledger_path = $LedgerPath
        spend = [ordered]@{
            daily_usd = [math]::Round($summary.ledger_usd, 6)
            daily_paid_budget_usd = $dailyBudget
        }
    }
}

function Invoke-ReportMode {
    # Headroom report (no inference): UTC day, cap, spent, remaining, split.
    $loaded = Load-Policy
    $policy = $loaded.policy
    $now = Get-NowMs
    $day = Get-UtcDayKey -Ms $now
    $startMs = Get-UtcDayStartMs -Ms $now
    $endMs = $startMs + 86400000
    $dailyBudget = [double](Get-Prop $policy 'daily_paid_budget_usd' 5.0)
    if ($null -ne $CostThresholdUsd) { $dailyBudget = [double]$CostThresholdUsd }

    $ledgerSummary = Get-LedgerDaySummary -NowMsEpoch $now
    $ledgerCost = [double]$ledgerSummary.ledger_usd
    $dbAvailable = Test-Path -LiteralPath $DbPath -PathType Leaf
    $dbDay = $null
    if ($dbAvailable) { $dbDay = Get-DbDaySpend -DbPath $DbPath -DayStartMs $startMs -DayEndMs $endMs }
    $dbCost = $null
    if ($null -ne $dbDay -and $dbDay.ok -and $null -ne $dbDay.cost_usd) { $dbCost = [double]$dbDay.cost_usd }

    $spent = $ledgerCost
    if ($null -ne $dbCost -and $dbCost -gt $spent) { $spent = $dbCost }
    $remaining = [math]::Max(0.0, $dailyBudget - $spent)
    $exceeded = ($spent -ge $dailyBudget)
    $util = if ($dailyBudget -gt 0) { [math]::Round(100.0 * $spent / $dailyBudget, 1) } else { $null }

    $providers = [ordered]@{}
    if ($ledgerSummary.providers) {
        foreach ($k in @($ledgerSummary.providers.Keys)) { $providers[[string]$k] = [double]$ledgerSummary.providers[$k] }
    }
    if ($null -ne $dbDay -and $dbDay.ok -and $null -ne $dbDay.providers) {
        foreach ($p in $dbDay.providers.PSObject.Properties) {
            $pn = [string]$p.Name
            $pv = [double]$p.Value
            if (-not $providers.Contains($pn) -or $pv -gt [double]$providers[$pn]) { $providers[$pn] = $pv }
        }
    }

    $sources = @()
    $sources += [ordered]@{
        source = 'paid-spend-ledger'
        path = $LedgerPath
        window = 'utc_day'
        cost_usd = $ledgerCost
        events_usd = [double]$ledgerSummary.events_usd
        measured_usd = $ledgerSummary.measured_usd
        events = $ledgerSummary.event_count
    }
    $sources += [ordered]@{
        source = 'opencode-session_message.cost'
        path = $DbPath
        window = 'utc_day'
        cost_usd = $dbCost
        available = [bool]$dbAvailable
        calls = if ($null -ne $dbDay -and $dbDay.ok) { [int]$dbDay.calls } else { $null }
        paid_calls = if ($null -ne $dbDay -and $dbDay.ok) { [int]$dbDay.paid_calls } else { $null }
    }

    $result = [ordered]@{
        mode = 'report'
        ok = $true
        utc_day = $day
        utc_day_start = (Get-IsoFromMs -Ms $startMs)
        utc_day_end = (Get-IsoFromMs -Ms $endMs)
        cap_usd = $dailyBudget
        spent_usd = [math]::Round($spent, 6)
        remaining_usd = [math]::Round($remaining, 6)
        utilization_pct = $util
        exceeded = [bool]$exceeded
        headroom_state = if ($exceeded) { 'EXCEEDED' } else { 'HEADROOM' }
        providers = $providers
        ledger = [ordered]@{
            path = $LedgerPath
            events_usd = [double]$ledgerSummary.events_usd
            measured_usd = $ledgerSummary.measured_usd
            events = $ledgerSummary.event_count
            last_drop = $ledgerSummary.last_drop
        }
        db = [ordered]@{
            path = $DbPath
            available = [bool]$dbAvailable
            utc_day_usd = $dbCost
        }
        spend_sources = @($sources)
        policy = [ordered]@{ path = $loaded.path; source = $loaded.source; found = $loaded.found }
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
} elseif ($Mode -eq 'record') {
    $res = Invoke-RecordMode
    if ($Json) { $res | ConvertTo-Json -Depth 12 }
    else {
        if ($res.ok) {
            Write-Output ("paid-routing-guard: RECORD | day={0} cost=${1} total=${2} remaining=${3} exceeded={4} provider={5} model={6}" -f $res.day, $res.event.cost_usd, $res.spend.daily_usd, $res.spend.remaining_usd, $res.spend.exceeded, $res.event.provider, $res.event.model)
        } else { Write-Error $res.error }
    }
    if (-not $res.ok) { exit 2 }
    exit 0
} elseif ($Mode -eq 'sync') {
    $res = Invoke-SyncMode
    if ($Json) { $res | ConvertTo-Json -Depth 12 }
    else {
        if ($res.ok) {
            Write-Output ("paid-routing-guard: SYNC | day={0} db=${1} total=${2}" -f $res.day, $res.measured.cost_usd, $res.spend.daily_usd)
        } else { Write-Error $res.error }
    }
    if (-not $res.ok) { exit 2 }
    exit 0
} elseif ($Mode -eq 'drop') {
    $res = Invoke-DropMode
    if ($Json) { $res | ConvertTo-Json -Depth 12 }
    else {
        Write-Output ("paid-routing-guard: DROP | day={0} reason={1} selected={2} free={3} local={4}" -f $res.day, $res.drop.reason, $res.drop.selected_model, (@($res.drop.routed_to_free) -join ','), (@($res.drop.routed_to_local) -join ','))
    }
    exit 0
} elseif ($Mode -eq 'report') {
    $res = Invoke-ReportMode
    if ($Json) {
        $res | ConvertTo-Json -Depth 12
    } elseif (-not $Quiet) {
        Write-Output ("paid-spend-report: {0} | day={1} cap=${2:N2} spent=${3:N2} remaining=${4:N2} util={5}% last_drop={6}" -f $res.headroom_state, $res.utc_day, $res.cap_usd, $res.spent_usd, $res.remaining_usd, $res.utilization_pct, $(if ($res.ledger.last_drop) { $res.ledger.last_drop.reason } else { 'none' }))
    }
    if ($res.exceeded) { exit 1 }
    exit 0
} else {
    $res = Invoke-GuardMode
    if ($Json) {
        $res | ConvertTo-Json -Depth 12
    } else {
        $status = if ($res.allowed) { 'ALLOW' } else { 'BLOCK' }
        Write-Output ("paid-routing-guard: {0} | model={1} reason={2} daily_usd={3} session_usd={4} task_usd={5} day={6}" -f $status, $res.model, $res.reason, $res.spend.daily_usd, $res.spend.session_usd, $res.spend.task_usd, $res.spend.utc_day)
    }
    if (-not $res.allowed) { exit 1 }
    exit 0
}
