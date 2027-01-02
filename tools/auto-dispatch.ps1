#Requires -Version 5.1
<#
.SYNOPSIS
    Automatic dependency-aware dispatcher (T393 / issue #483).

.DESCRIPTION
    Computes a deterministic, idempotent dispatch plan of newly-unblocked Ready
    tasks after a task completes/verifies. Project-agnostic; PS 5.1 + PS 7.

    Dot-sourcable:  Get-AutoDispatchPlan -State <state> -HarnessDir <dir>
    Standalone:     auto-dispatch.ps1 -Project <path> [-Json] [-Dispatch] [-DryRun]

    Never spawns processes. When -Dispatch is set, emits exact self-contained
    `subagent` dispatch directives (agent, model hint, brief) for the orchestrator
    to launch (the subagent tool is the only launcher). Respects maxParallel,
    the global agent budget, file-claim conflicts, global pause, engine pin and
    health gates; records the fast dispatch gate verdict. Idempotent: only
    Ready tasks are ever emitted (Assigned/InProgress/AwaitingVerification/
    Completed/Verified/Blocked/Failed are excluded), so a task is never
    double-dispatched.

    T407 (#499): the plan also carries `hung_worker_preflight`, a report-only,
    deterministic-only advisory from the hung-worker scanner (stuck-risk
    suspects + recommended next actions for the orchestrator). It never blocks
    a ticket, never mutates state, never kills/interrupts anything and is not
    coupled to rate-limit cooldown state.

    Canonical manifest JSON is compact, LF-only, UTF-8 without BOM, so PS 5.1
    and PS 7 produce byte-identical output for identical input (-Now freezes the
    timestamp, -SkipGate removes host-load variance, -SkipHungPreflight skips
    the advisory scan).
#>
[CmdletBinding()]
param(
    [string]$Project = (Get-Location).Path,
    [switch]$Json,
    [switch]$Dispatch,
    [switch]$DryRun,
    [string]$HarnessDir = $null,
    [string]$Now = $null,
    [switch]$SkipGate,
    [switch]$SkipHungPreflight
)

$ErrorActionPreference = 'Stop'

# Captured at load time: dot-sourced callers keep their own PSScriptRoot, so the
# tools directory must be fixed here (same pattern as harness.ps1).
$script:AdToolsDir = $PSScriptRoot

function ConvertTo-AdHashtable {
    param($Obj)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($prop in $Obj.PSObject.Properties) { $h[$prop.Name] = ConvertTo-AdHashtable $prop.Value }
        return $h
    }
    if ($Obj -is [object[]]) {
        $arr = @()
        foreach ($item in $Obj) { $arr += ,(ConvertTo-AdHashtable $item) }
        return ,$arr
    }
    return $Obj
}

function Read-AdState {
    param([string]$HDir)
    $p = Join-Path $HDir 'tasks.json'
    if (-not (Test-Path -LiteralPath $p)) { throw "tasks.json not found: $p" }
    $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8
    if ($PSVersionTable.PSVersion.Major -ge 6) { return ($raw | ConvertFrom-Json -AsHashtable) }
    return (ConvertTo-AdHashtable ($raw | ConvertFrom-Json))
}

function Get-AdRepoRoot { return (Split-Path -Parent $script:AdToolsDir) }

# T1396 (#1408): the concurrency cap comes from ONE shared resolver reading the
# board's .harness/tasks.json maxParallel. Mandatory - no stub fallback.
$script:AdBoardResolver = Join-Path (Get-AdRepoRoot) 'modules\factory-tools\tools\board-max-parallel.ps1'
if (-not (Test-Path -LiteralPath $script:AdBoardResolver -PathType Leaf)) {
    throw "auto-dispatch: required shared resolver not found: $script:AdBoardResolver"
}
. $script:AdBoardResolver

function Get-AdBoardRootFromHarnessDir {
    param([string]$HarnessDir)
    if ([string]::IsNullOrWhiteSpace($HarnessDir)) { return '' }
    $trimmed = $HarnessDir.TrimEnd('\', '/')
    if ([System.IO.Path]::GetFileName($trimmed) -eq '.harness') {
        return (Split-Path -Parent $trimmed)
    }
    return ''
}

function Resolve-AdBoardRoot {
    param([string]$Project = '', [string]$HarnessDir = '')
    if (-not [string]::IsNullOrWhiteSpace($Project)) {
        return (Resolve-BoardRoot -Project $Project)
    }
    $hdBoard = Get-AdBoardRootFromHarnessDir $HarnessDir
    if ($hdBoard) { return (Resolve-BoardRoot -Project $hdBoard) }
    return (Resolve-BoardRoot)
}

function Get-AdBoardMaxParallel {
    param([string]$BoardRoot = '')
    if ($BoardRoot) { return [int](Get-BoardMaxParallel -Project $BoardRoot) }
    return [int](Get-BoardMaxParallel)
}

function Get-AdGlobalPausePath {
    return (Join-Path (Get-AdRepoRoot) 'orchestration\state\global-pause.json')
}

function Get-AdStopAllPath {
    return (Join-Path (Get-AdRepoRoot) 'orchestration\state\stop-all.json')
}

function Get-AdRawJsonStringProperty {
    # Read a JSON string property verbatim from raw text. ConvertFrom-Json on
    # PS 7.5+ coerces ISO-8601 strings to DateTime, and PS 5.1 renders DateTime
    # with the current locale, so round-tripping timestamps through the parsed
    # object loses ISO fidelity. Returns $null when absent or not a string.
    param([string]$Json, [string]$Name)
    if ([string]::IsNullOrEmpty($Json) -or [string]::IsNullOrEmpty($Name)) { return $null }
    $pattern = '"' + [regex]::Escape($Name) + '"\s*:\s*"((?:[^"\\]|\\.)*)"'
    $m = [regex]::Match($Json, $pattern)
    if (-not $m.Success) { return $null }
    $val = $m.Groups[1].Value
    return $val.Replace('\"', '"').Replace('\\', '\')
}

function Test-AdGlobalPaused {
    # Missing file = clear. Unreadable/empty/corrupt/malformed = FAIL CLOSED (treated
    # as paused) to match dispatch-gate-consult.ps1 and the documented contract.
    $p = Get-AdGlobalPausePath
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return $false }
    try {
        $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { throw 'global pause state is empty' }
        $o = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $o -or -not ($o.PSObject.Properties.Name -contains 'paused')) { throw "missing 'paused'" }
        if ($o.paused -isnot [bool]) { throw "'paused' is not boolean" }
        return [bool]$o.paused
    } catch { return $true }
}

function Read-AdStopAllState {
    # Stop-all sentinel contract (T1085/#1061), shared with dispatch-gate-consult:
    # absent = clear; active=false = clear; active=true = blocked; anything else
    # (empty/corrupt/malformed/non-boolean active) = FAIL CLOSED (blocked).
    $p = Get-AdStopAllPath
    $res = [ordered]@{ active = $false; reason = $null; set_at = $null; fail_closed = $false; error = $null }
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return $res }
    try {
        $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { throw 'stop-all marker is empty' }
        $o = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $o -or -not ($o.PSObject.Properties.Name -contains 'active')) { throw "stop-all marker malformed (missing 'active')" }
        if ($o.active -isnot [bool]) { throw "stop-all marker 'active' is not boolean" }
        $res.active = [bool]$o.active
        if ($o.PSObject.Properties.Name -contains 'reason') { $res.reason = [string]$o.reason }
        if ($o.PSObject.Properties.Name -contains 'setAt') {
            # Preserve the original ISO-8601 string (avoid DateTime coercion).
            $rawSetAt = Get-AdRawJsonStringProperty -Json $raw -Name 'setAt'
            if ($null -ne $rawSetAt) { $res.set_at = $rawSetAt } else { $res.set_at = [string]$o.setAt }
        }
        return $res
    } catch {
        $res.active = $true
        $res.fail_closed = $true
        $res.error = $_.Exception.Message
        return $res
    }
}

function Get-AdEngineVersion {
    $harnessPath = Join-Path (Get-AdRepoRoot) 'modules\factory-core\engine\harness.ps1'
    if (-not (Test-Path -LiteralPath $harnessPath)) { return '0.0.0' }
    try {
        $raw = Get-Content -LiteralPath $harnessPath -Raw -Encoding UTF8
        $m = [regex]::Match($raw, '\$script:EngineVersion\s*=\s*''([^'']+)''')
        if ($m.Success) { return $m.Groups[1].Value }
    } catch {}
    return '0.0.0'
}

function Test-AdEnginePinViolation {
    param([string]$HDir)
    $pinPath = Join-Path $HDir 'engine-pin'
    if (-not (Test-Path -LiteralPath $pinPath)) { return $null }
    try { $pin = (Get-Content -LiteralPath $pinPath -Raw -Encoding UTF8).Trim() } catch { return 'engine-pin unreadable' }
    if (-not $pin) { return 'engine-pin is empty' }
    $engine = [version](Get-AdEngineVersion)
    if ($pin -match '^>=(\d+(?:\.\d+){0,2})$') {
        $req = [version]$Matches[1]
        if ($engine -lt $req) { return "engine-pin requires >= v$req but live engine is v$engine" }
        return $null
    }
    if ($pin -match '^(\d+(?:\.\d+){0,2})$') {
        $parts = $Matches[1].Split('.')
        while ($parts.Length -lt 3) { $parts += '0' }
        $req = [version]($parts -join '.')
        if ($engine -ne $req) { return "engine-pin requires exact v$req but live engine is v$engine" }
        return $null
    }
    return "engine-pin format not recognised: '$pin'"
}

function Sync-AdStatusesInMemory {
    # Mirrors harness.ps1 Sync-Statuses exactly (Pending -> Ready when every dep
    # is Completed). In-memory only: this tool never mutates the board.
    param($State)
    foreach ($t in @($State.tasks)) {
        if ($t.status -ne 'Pending') { continue }
        $depsOk = $true
        foreach ($d in @($t.deps)) {
            $dep = @($State.tasks) | Where-Object { $_.id -eq $d } | Select-Object -First 1
            if (-not $dep -or $dep.status -ne 'Completed') { $depsOk = $false; break }
        }
        if ($depsOk) { $t.status = 'Ready' }
    }
}

function Get-AdInFlight {
    param($State)
    return @($State.tasks | Where-Object { $_.status -in @('Assigned', 'InProgress') })
}

function Test-AdPathOverlap {
    # Identical semantics to harness.ps1 Test-PathOverlap: equal (case-
    # insensitive) or one path inside the other's directory.
    param([string]$A, [string]$B)
    $a = $A.Trim('\', '/').ToLowerInvariant().Replace('/', '\')
    $b = $B.Trim('\', '/').ToLowerInvariant().Replace('/', '\')
    if (-not $a -or -not $b) { return $false }
    if ($a -eq $b) { return $true }
    if ($a.StartsWith("$b\")) { return $true }
    if ($b.StartsWith("$a\")) { return $true }
    return $false
}

function Test-AdFileConflict {
    param($State, $Task, $Selected = @())
    $conflicts = @()
    $others = @(Get-AdInFlight $State) + @($Selected)
    foreach ($other in $others) {
        if ($other.id -eq $Task.id) { continue }
        foreach ($f in @($Task.files)) {
            foreach ($g in @($other.files)) {
                if (Test-AdPathOverlap $f $g) { $conflicts += "$($other.id):$g" }
            }
        }
    }
    return @($conflicts | Select-Object -Unique)
}

function Get-AdAgentBudgetStatePath {
    # T1396 (#1408): env override, else board-scoped state beside the board
    # (resolved through the shared board resolver), else legacy repo root.
    param([string]$BoardRoot = '')
    if ($env:AGENT_BUDGET_STATE_PATH) { return $env:AGENT_BUDGET_STATE_PATH }
    $br = $BoardRoot
    if (-not $br) { $br = Resolve-BoardRoot }
    if ($br) { return (Join-Path $br 'orchestration\state\agent-budget.json') }
    return (Join-Path (Get-AdRepoRoot) 'orchestration\state\agent-budget.json')
}

function Get-AdAgentBudgetActive {
    param([string]$BoardRoot = '')
    $p = Get-AdAgentBudgetStatePath -BoardRoot $BoardRoot
    if (-not (Test-Path -LiteralPath $p)) { return 0 }
    try {
        $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8
        $o = $raw | ConvertFrom-Json
        if ($o.slots) { return @($o.slots).Count }
        if ($null -ne $o.active) { return [int]$o.active }
        return 0
    } catch { return 0 }
}

function Get-AdAgentBudgetMax {
    # The cap is the board maxParallel via the shared resolver; stored maxTotal
    # in the budget state file is never authoritative.
    param([string]$BoardRoot = '')
    return (Get-AdBoardMaxParallel -BoardRoot $BoardRoot)
}

function Get-AdAgentBudgetLocalActive {
    # T1107 (#1083) / D-249: count active slots classified host-local.
    param([string]$BoardRoot = '')
    $p = Get-AdAgentBudgetStatePath -BoardRoot $BoardRoot
    if (-not (Test-Path -LiteralPath $p)) { return 0 }
    try {
        $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8
        $o = $raw | ConvertFrom-Json
        if (-not $o.slots) { return 0 }
        return @($o.slots | Where-Object { ([string](Get-AdFieldValue $_ @('locality'))).Trim().ToLowerInvariant() -eq 'local' }).Count
    } catch { return 0 }
}

function Get-AdAgentBudgetLocalMax {
    # T1107 (#1083) / D-249: local cap from budget state (default 2).
    param([string]$BoardRoot = '')
    $max = 2
    $p = Get-AdAgentBudgetStatePath -BoardRoot $BoardRoot
    if (Test-Path -LiteralPath $p) {
        try {
            $o = (Get-Content -LiteralPath $p -Raw -Encoding UTF8) | ConvertFrom-Json
            if ($null -ne $o.maxLocal -and [int]$o.maxLocal -ge 0) { $max = [int]$o.maxLocal }
        } catch {}
    }
    return $max
}

function Get-AdFieldValue {
    # Case-insensitive field read over hashtable/IDictionary/PSCustomObject.
    param($Object, [string[]]$Names)
    if ($null -eq $Object) { return $null }
    if ($Object -is [string] -or $Object -is [ValueType]) { return $null }
    foreach ($n in @($Names)) {
        if ($Object -is [System.Collections.IDictionary]) {
            foreach ($k in @($Object.Keys)) { if ([string]$k -ieq $n) { return $Object[$k] } }
        } else {
            foreach ($p in @($Object.PSObject.Properties)) { if ($p.Name -ieq $n) { return $p.Value } }
        }
    }
    return $null
}

function Test-AdTruthy {
    param($Value)
    if ($null -eq $Value) { return $false }
    if ($Value -is [bool]) { return [bool]$Value }
    if ($Value -is [string]) {
        $s = $Value.Trim().ToLowerInvariant()
        if (-not $s) { return $false }
        return -not (@('false', '0', 'no', 'none', 'null') -contains $s)
    }
    return [bool]$Value
}

function Test-AdLocalModelText {
    # Same local-model token contract as tools/dispatch-throttle.ps1 / agent-budget.ps1.
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $s = $Text.ToLowerInvariant()
    if ($s -match 'llama-local|llama-swap|llama-server|llama\.cpp|lmstudio|ollama|qwen3\.5-4b|qwen3\.5-9b|(^|[^a-z0-9])basalt([^a-z0-9]|$)|(^|[/#\s])local([/#\s]|$)') { return $true }
    return $false
}

function Test-AdLocalLocalityValue {
    param([string]$Locality)
    $l = ([string]$Locality).Trim().ToLowerInvariant()
    if (-not $l) { return $false }
    if (@('local', 'gpu-local', 'gpu', 'on-prem', 'onprem', 'resident', 'resident-server', 'llama-local') -contains $l) { return $true }
    if ($l -match 'local|resident|on-prem|onprem') { return $true }
    return $false
}

function Get-AdTaskDispatchLocality {
    # T1107 (#1083) / D-249: 'local' when the model hint or task pin/locality
    # resolves to the local host; otherwise 'remote' (never throttled).
    param($Task, [string]$ModelHint = '')
    $isLocal = $false
    if (Test-AdLocalModelText $ModelHint) { $isLocal = $true }
    if ($null -ne $Task) {
        if (Test-AdLocalLocalityValue ([string](Get-AdFieldValue $Task @('locality', 'modelLocality', 'localityKind')))) { $isLocal = $true }
        $tm = [string](Get-AdFieldValue $Task @('requestedModel', 'requested_model', 'model', 'modelHint', 'model_hint'))
        $tp = [string](Get-AdFieldValue $Task @('provider', 'modelProvider'))
        if (Test-AdLocalModelText ($tm + ' ' + $tp)) { $isLocal = $true }
        foreach ($flagName in @('localModel', 'local_model', 'is_local', 'isLocal', 'gpu_local', 'gpuLocal')) {
            if (Test-AdTruthy (Get-AdFieldValue $Task @($flagName))) { $isLocal = $true; break }
        }
    }
    if ($isLocal) { return 'local' }
    return 'remote'
}

function Invoke-AdWorkerModelSelect {
    # Depth-1 model hint from worker-model-select.ps1. Read-only (-NoRotationAdvance)
    # so repeated plan computations are idempotent. Returns $null fail-soft.
    param([string]$RepoRoot)
    $scriptPath = Join-Path $RepoRoot 'tools\worker-model-select.ps1'
    if (-not (Test-Path -LiteralPath $scriptPath)) { return $null }
    foreach ($h in @('powershell', 'pwsh')) {
        try {
            $out = & $h -NoProfile -ExecutionPolicy Bypass -File $scriptPath -Depth 1 -SkipLocalProbe -NoRotationAdvance 2>$null
            $json = ($out | Out-String)
            if (-not $json.Trim()) { continue }
            $obj = $json | ConvertFrom-Json
            if ($obj.selected_model) {
                $candidate = [string]$obj.selected_model
                $dmsScript = Join-Path $RepoRoot 'tools\dispatch-model-string.ps1'
                $ok = $true
                if (Test-Path -LiteralPath $dmsScript) {
                    & $dmsScript -Model $candidate -Json *> $null
                    if ($LASTEXITCODE -ne 0) { $ok = $false }
                }
                if ($ok) { return $candidate }
            }
        } catch { continue }
    }
    return $null
}

function Invoke-AdDispatchGateFast {
    # Fast dispatch gate verdict (D-232/D-236). When tools/dispatch-gate-fast.ps1
    # is installed it is invoked; older checkouts fall back to tools/dispatch-gate.ps1.
    # T588/T900 (#785): -RequestedModel/-RequestedProvider forwarded (exit 3 BLOCK -> HOLD).
    # T948/#875: optional task metadata/locality forwarded for class-aware admission.
    # When task metadata is provided, do NOT hardcode -ChildKind light / -Lightweight;
    # the gate derives weight from metadata (light bypass, heavy reservations) itself.
    # Advisory: returns GO or HOLD, never throws.
    param(
        [string]$RepoRoot,
        [string]$RequestedModel = '',
        [string]$RequestedProvider = '',
        [string]$TaskJson = '',
        [string]$ModelLocalityJson = '',
        [string]$Agent = '',
        [string]$TaskKind = '',
        [string]$Locality = ''
    )
    $fast = Join-Path $RepoRoot 'tools\dispatch-gate-fast.ps1'
    $full = Join-Path $RepoRoot 'tools\dispatch-gate.ps1'
    $extraArgs = @()
    if (-not [string]::IsNullOrWhiteSpace($RequestedModel)) { $extraArgs += @('-RequestedModel', $RequestedModel) }
    if (-not [string]::IsNullOrWhiteSpace($RequestedProvider)) { $extraArgs += @('-RequestedProvider', $RequestedProvider) }
    # T1393/#1387: scope the gate to the board being mutated (this repo), never the caller's cwd.
    if (-not [string]::IsNullOrWhiteSpace($RepoRoot)) { $extraArgs += @('-Project', $RepoRoot) }
    $metaArgs = @()
    if (-not [string]::IsNullOrWhiteSpace($TaskJson)) { $metaArgs += @('-TaskJson', $TaskJson) }
    if (-not [string]::IsNullOrWhiteSpace($ModelLocalityJson)) { $metaArgs += @('-ModelLocalityJson', $ModelLocalityJson) }
    if (-not [string]::IsNullOrWhiteSpace($Agent)) { $metaArgs += @('-Agent', $Agent) }
    if (-not [string]::IsNullOrWhiteSpace($TaskKind)) { $metaArgs += @('-TaskKind', $TaskKind) }
    if (-not [string]::IsNullOrWhiteSpace($Locality)) { $metaArgs += @('-Locality', $Locality) }
    $hasMeta = $metaArgs.Count -gt 0
    $hosts = @('powershell', 'pwsh')
    foreach ($h in $hosts) {
        try {
            if (Test-Path -LiteralPath $fast) {
                $fastArgs = @('-NoRecord') + $extraArgs + $metaArgs
                if (-not $hasMeta) { $fastArgs += @('-ChildKind', 'light', '-Lightweight') }
                & $h -NoProfile -ExecutionPolicy Bypass -File $fast @fastArgs 2>$null | Out-Null
                if ($LASTEXITCODE -eq 0) { return 'GO' }
                return 'HOLD'
            }
            if (Test-Path -LiteralPath $full) {
                $fullArgs = @('-NoRecord') + $extraArgs + $metaArgs
                if (-not $hasMeta) { $fullArgs += @('-ChildKind', 'light') }
                & $h -NoProfile -ExecutionPolicy Bypass -File $full @fullArgs 2>$null | Out-Null
                if ($LASTEXITCODE -eq 0) { return 'GO' }
                return 'HOLD'
            }
            return 'GO'
        } catch { continue }
    }
    return 'GO'
}

function Get-AdHungPreflightScannerPath {
    # T407 (#499): locate the report-only hung-worker scanner. Live installs ship
    # it at tools/hung-worker-scanner.ps1; checkouts keep the canonical source in
    # the factory-tools module tree (installed to tools/ on deploy).
    param([string]$RepoRoot)
    foreach ($c in @(
            (Join-Path $RepoRoot 'tools\hung-worker-scanner.ps1'),
            (Join-Path $RepoRoot 'modules\factory-tools\tools\hung-worker-scanner.ps1'))) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

function New-AdHungPreflightAdvisory {
    param([string]$Status = 'unavailable', [string]$ErrorText = $null)
    return [ordered]@{
        mode                = 'report-only'
        status              = $Status
        verdict             = $null
        suspects            = @()
        findings            = @()
        recommended_actions = @('observe')
        decision_required   = $false
        auto_action         = $false
        error               = $ErrorText
        boundary            = [ordered]@{
            report_only         = $true
            board_mutation      = $false
            budget_mutation     = $false
            journal_mutation    = $false
            session_interrupt   = $false
            process_termination = $false
            cooldown_coupling   = $false
        }
    }
}

function Get-AdHungPreflightActions {
    # T407 (#499): deterministic advisory-only next-step labels (T396 safe action
    # vocabulary). These are recommendations for the orchestrator, never an
    # automatic action.
    param([string[]]$FindingCodes = @(), [int]$SuspectCount = 0)
    $actions = New-Object 'System.Collections.Generic.List[string]'
    $codes = @($FindingCodes)
    if ($SuspectCount -le 0 -and $codes.Count -eq 0) {
        $actions.Add('observe') | Out-Null
        return $actions.ToArray()
    }
    if (@($codes | Where-Object { $_ -in @('task-stale-claim', 'task-no-worker-pid') }).Count -gt 0) {
        if (-not $actions.Contains('harness-reap-eligible')) { $actions.Add('harness-reap-eligible') | Out-Null }
    }
    if (@($codes | Where-Object { $_ -in @('budget-slot-lease-expired', 'budget-slot-orphan-task', 'budget-slot-no-task') }).Count -gt 0) {
        if (-not $actions.Contains('budget-reap-expired')) { $actions.Add('budget-reap-expired') | Out-Null }
    }
    if (@($codes | Where-Object { $_ -in @('task-slot-mismatch', 'task-slot-missing', 'task-slot-unlinked', 'board-duplicate-task-id', 'budget-duplicate-top-level-slot', 'budget-slot-task-not-active') }).Count -gt 0) {
        if (-not $actions.Contains('ask-orchestrator')) { $actions.Add('ask-orchestrator') | Out-Null }
    }
    if ($actions.Count -eq 0) { $actions.Add('manual-review') | Out-Null }
    $actions.Sort([System.StringComparer]::Ordinal)
    return $actions.ToArray()
}

function Invoke-AdHungWorkerPreflight {
    # T407 (#499): advisory/report-only hung-worker preflight for the auto-dispatch
    # plan. Runs the scanner's deterministic mode only (no process snapshot, no
    # heuristic live signals), read-only, and fail-soft: missing inputs or a
    # scanner error only change the advisory status - they never throw, never
    # block a ticket and never touch the dispatch gate. The orchestrator decides
    # the next step (existing harness reap, budget reap, or ask the owner);
    # nothing here kills processes, interrupts sessions or reads or writes
    # rate-limit cooldown state.
    param(
        [string]$RepoRoot = '',
        [string]$HarnessDir = '',
        [string]$TasksPath = '',
        [string]$JournalPath = '',
        [string]$BudgetPath = '',
        [string]$Now = '',
        [switch]$Skip
    )
    if ($Skip) {
        $a = New-AdHungPreflightAdvisory -Status 'skipped' -ErrorText 'preflight skipped by caller'
        return $a
    }
    if (-not $RepoRoot) { $RepoRoot = Get-AdRepoRoot }
    $scannerPath = Get-AdHungPreflightScannerPath -RepoRoot $RepoRoot
    if (-not $scannerPath) {
        return (New-AdHungPreflightAdvisory -Status 'unavailable' -ErrorText 'hung-worker scanner not found')
    }
    if (-not $TasksPath) {
        if (-not $HarnessDir) {
            return (New-AdHungPreflightAdvisory -Status 'skipped' -ErrorText 'no harness directory supplied')
        }
        $TasksPath = Join-Path $HarnessDir 'tasks.json'
    }
    if (-not $JournalPath) {
        if ($HarnessDir) { $JournalPath = Join-Path $HarnessDir 'journal.jsonl' }
        else { $JournalPath = Join-Path (Split-Path -Parent $TasksPath) 'journal.jsonl' }
    }
    if (-not $BudgetPath) {
        $hdBoard = Get-AdBoardRootFromHarnessDir $HarnessDir
        if ($hdBoard) { $BudgetPath = Get-AdAgentBudgetStatePath -BoardRoot $hdBoard }
        else { $BudgetPath = Get-AdAgentBudgetStatePath }
    }

    $scan = $null
    try {
        # Child scriptblock scope: the scanner's param() block must not clobber
        # auto-dispatch variables, and our own arguments must survive the
        # dot-source (its param() defaults would otherwise shadow same-named
        # locals), so bind them to private names before dot-sourcing. The
        # scanner's main block is skipped because it is dot-sourced here.
        $scan = & {
            $__adScannerPath = $scannerPath
            $__adHarnessDir = $HarnessDir
            $__adTasksPath = $TasksPath
            $__adJournalPath = $JournalPath
            $__adBudgetPath = $BudgetPath
            $__adNow = $Now
            . $__adScannerPath
            Get-HungWorkerScan -HarnessDir $__adHarnessDir -TasksPath $__adTasksPath -JournalPath $__adJournalPath -BudgetPath $__adBudgetPath -Now $__adNow
        }
    }
    catch {
        return (New-AdHungPreflightAdvisory -Status 'unavailable' -ErrorText ([string]$_.Exception.Message))
    }
    if ($null -eq $scan -or $null -eq $scan.summary) {
        return (New-AdHungPreflightAdvisory -Status 'unavailable' -ErrorText 'scanner produced no report')
    }

    # Deterministic-only projection. Strings/ints/bools only, so PS 5.1 and PS 7
    # emit byte-identical canonical JSON for the same inputs.
    $suspects = @()
    foreach ($s in @($scan.suspects)) {
        if ($null -eq $s) { continue }
        if ([string]$s.confidence -ne 'deterministic') { continue }
        $suspects += [ordered]@{
            task     = [string]$s.task
            severity = [string]$s.severity
            reasons  = @($s.reasons | ForEach-Object { [string]$_ })
        }
    }
    $findings = @()
    $codeList = New-Object 'System.Collections.Generic.List[string]'
    foreach ($f in @($scan.findings)) {
        if ($null -eq $f) { continue }
        if ([string]$f.confidence -ne 'deterministic') { continue }
        if ([string]$f.severity -eq 'info') { continue }
        $code = [string]$f.code
        if (-not $codeList.Contains($code)) { $codeList.Add($code) }
        $findings += [ordered]@{
            code     = $code
            severity = [string]$f.severity
            task     = [string]$f.task
            slot     = [string]$f.slot
            message  = [string]$f.message
        }
    }
    $actions = @(Get-AdHungPreflightActions -FindingCodes @($codeList.ToArray()) -SuspectCount $suspects.Count)

    $scannerVerdict = [string]$scan.summary.verdict
    $status = 'ok'
    if ($suspects.Count -gt 0) { $status = 'stuck-risk' }
    elseif ($scannerVerdict -eq 'input-error') { $status = 'input-error' }
    elseif ($scannerVerdict -eq 'attention') { $status = 'attention' }

    $inputErrors = @($scan.summary.input_errors | ForEach-Object { [string]$_ })
    $advisory = [ordered]@{
        mode                = 'report-only'
        status              = $status
        verdict             = $scannerVerdict
        suspects            = $suspects
        findings            = $findings
        summary             = [ordered]@{
            active_tasks         = [int]$scan.summary.active_tasks
            budget_slots         = [int]$scan.summary.budget_slots
            expired_budget_slots = [int]$scan.summary.expired_budget_slots
            orphan_budget_slots  = [int]$scan.summary.orphan_budget_slots
            suspects             = $suspects.Count
        }
        recommended_actions = $actions
        decision_required   = ($suspects.Count -gt 0)
        auto_action         = $false
        error               = $(if ($inputErrors.Count -gt 0) { ($inputErrors -join '; ') } else { $null })
        boundary            = [ordered]@{
            report_only         = $true
            board_mutation      = $false
            budget_mutation     = $false
            journal_mutation    = $false
            session_interrupt   = $false
            process_termination = $false
            cooldown_coupling   = $false
        }
    }
    return $advisory
}

function Get-AdTaskBrief {
    param($Task)
    $lines = @()
    $lines += "Task: $($Task.id) - $($Task.title)"
    if ($Task.desc) { $lines += "Description: $($Task.desc)" }
    if ($Task.outcome) { $lines += "Outcome: $($Task.outcome)" }
    if ($Task.accept) { $lines += "Acceptance: $($Task.accept)" }
    if ($Task.files) { $lines += "Files: $(@($Task.files) -join ', ')" }
    if ($Task.deps) { $lines += "Deps: $(@($Task.deps) -join ', ')" }
    if ($Task.issue) { $lines += "Issue: #$($Task.issue)" }
    $lines += "Agent: $($Task.agent)"
    $lines += 'Dispatched automatically by auto-dispatch (T393/#483).'
    return ($lines -join "`n")
}

function Import-AdDispatchThrottle {
    # T948/#875: dot-source the throttle/classifier for per-ticket weight (fail-soft).
    param([string]$RepoRoot)
    $p = Join-Path $RepoRoot 'tools\dispatch-throttle.ps1'
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    try { . $p; return $true } catch { return $false }
}

function Get-AdTaskWeight {
    # T948/#875: derive weight class from task metadata (+ optional model hint/locality).
    param($Task, [string]$ModelHint = '')
    $w = $null
    try {
        if (Get-Command -Name Get-DispatchTaskWeight -ErrorAction SilentlyContinue) {
            $modelLoc = $null
            if (-not [string]::IsNullOrWhiteSpace($ModelHint)) {
                $modelLoc = [pscustomobject]@{ selected_model = $ModelHint }
            }
            $w = Get-DispatchTaskWeight -Task $Task -Agent ([string]$Task.agent) -ModelLocality $modelLoc -SelectedModel $ModelHint
        }
    } catch { $w = $null }
    if ($null -eq $w) {
        # fail-soft fallback: treat as standard (never silently promote to light)
        return [pscustomobject]@{ class = 'standard'; predictedCpuThreads = 0; predictedRamMB = 0; gpuLocal = $false; localModel = $false; source = 'fallback:classifier-unavailable' }
    }
    return $w
}

function Get-AutoDispatchPlan {
    <#
    Dot-sourceable core. Returns an ordered hashtable:
      generated_at / paused / pin_violation / health_refuse / health_note /
      in_flight / max_parallel / slots / local_max / local_active / local_slots /
      gate_verdict / dispatch_gate / dispatch_gate_verdict /
      tasks[] (id, title, agent, priority, deps, file_claims, model_hint,
      locality, gate_verdict, weight_class, weight) /
      hung_worker_preflight (report-only advisory, T407/#499).
    T1107 (#1083) / D-249: local-slot bound for host-local dispatch (local cap
    default 2, remote never throttled by it).
    Never mutates State or writes files.
    #>
    [CmdletBinding()]
    param(
        $State = $null,
        [string]$HarnessDir = $null,
        [int]$Count = 0,
        [string]$Now = $null,
        [switch]$SkipGate,
        [switch]$SkipHungPreflight
    )
    if ($null -eq $State -and $HarnessDir) { $State = Read-AdState -HDir $HarnessDir }
    if ($null -eq $State) { throw 'Get-AutoDispatchPlan requires -State or -HarnessDir' }

    $repoRoot = Get-AdRepoRoot

    $pinViolation = $null
    if ($HarnessDir) { $pinViolation = Test-AdEnginePinViolation -HDir $HarnessDir }

    $paused = Test-AdGlobalPaused
    $stopAll = Read-AdStopAllState
    $stopAllActive = [bool]$stopAll.active
    if ($stopAllActive) { $paused = $true }

    Sync-AdStatusesInMemory -State $State

    $healthRefuse = $false
    $healthNote = $null
    if ($State.health -and $State.health.enabled) {
        $lastOk = $null
        try { $lastOk = [bool]$State.health.lastOk } catch { $lastOk = $null }
        if ($lastOk -eq $false -and -not $State.health.failOpen) {
            $healthRefuse = $true
            $healthNote = 'health probe: service unreachable - dispatch paused'
        }
    }

    $boardRoot = Resolve-AdBoardRoot -HarnessDir ([string]$HarnessDir)
    if (-not $boardRoot) { $boardRoot = '' }
    $maxParallel = Get-AdBoardMaxParallel -BoardRoot $boardRoot
    $inFlight = Get-AdInFlight $State
    $slots = [Math]::Max(0, $maxParallel - $inFlight.Count)
    $budgetActive = Get-AdAgentBudgetActive -BoardRoot $boardRoot
    $budgetMax = Get-AdAgentBudgetMax -BoardRoot $boardRoot
    $slots = [Math]::Min($slots, [Math]::Max(0, $budgetMax - $budgetActive))
    if ($Count -gt 0) { $slots = [Math]::Min($slots, $Count) }

    # T1107 (#1083) / D-249: host-local worker cap (default 2). Only local
    # tickets consume local slots; remote/light tickets keep the global slots.
    $localActive = Get-AdAgentBudgetLocalActive -BoardRoot $boardRoot
    $localMax = Get-AdAgentBudgetLocalMax -BoardRoot $boardRoot
    $localSlots = [Math]::Max(0, $localMax - $localActive)

    $candidates = @()
    if (-not $paused -and -not $pinViolation -and -not $healthRefuse) {
        # Same deterministic order as harness Get-NextTasks (priority then id),
        # but a deliberately paused task (harness pause verb) is never dispatched.
        $candidates = @($State.tasks | Where-Object { $_.status -eq 'Ready' -and -not $_.paused } |
            ForEach-Object { [pscustomobject]@{ k = '{0:00}-{1}' -f [int]$_.priority, [string]$_.id; t = $_ } } |
            Sort-Object k | ForEach-Object { $_.t })
    }

    # Read-only model hint needed before selection so the local cap can bound it.
    $modelHint = Invoke-AdWorkerModelSelect -RepoRoot $repoRoot
    Import-AdDispatchThrottle -RepoRoot $repoRoot | Out-Null

    $selected = @()
    $selectedLocal = 0
    foreach ($t in $candidates) {
        if ($selected.Count -ge $slots) { break }
        $candidateLocality = Get-AdTaskDispatchLocality -Task $t -ModelHint $modelHint
        if ($candidateLocality -eq 'local' -and $selectedLocal -ge $localSlots) { continue }
        $conflicts = Test-AdFileConflict -State $State -Task $t -Selected $selected
        if ($conflicts.Count -gt 0) { continue }
        $selected += $t
        if ($candidateLocality -eq 'local') { $selectedLocal++ }
    }

    $globalHoldReason = $null
    if ($stopAllActive) { $globalHoldReason = 'stop-all' }
    elseif ($paused) { $globalHoldReason = 'paused' }
    elseif ($pinViolation) { $globalHoldReason = 'pin-violation' }
    elseif ($healthRefuse) { $globalHoldReason = 'health-refuse' }

    $entries = @()
    $dispatchable = @()
    foreach ($t in $selected) {
        $weight = Get-AdTaskWeight -Task $t -ModelHint $modelHint
        $entryLocality = Get-AdTaskDispatchLocality -Task $t -ModelHint $modelHint
        $taskJson = ''
        try { $taskJson = ($t | ConvertTo-Json -Depth 20 -Compress) } catch { $taskJson = '' }
        $modelLocJson = ''
        if (-not [string]::IsNullOrWhiteSpace($modelHint)) {
            try { $modelLocJson = (@{ selected_model = $modelHint } | ConvertTo-Json -Depth 5 -Compress) } catch { $modelLocJson = '' }
        }

        $ticketVerdict = 'GO'
        if ($SkipGate) { $ticketVerdict = 'SKIP' }
        elseif ($globalHoldReason) { $ticketVerdict = 'HOLD' }
        else {
            # T588/T900 (#785): residency check against selector hint + any explicit task pin.
            $requestedModels = New-Object System.Collections.Generic.List[string]
            if (-not [string]::IsNullOrWhiteSpace($modelHint) -and -not ($requestedModels -contains $modelHint)) { $requestedModels.Add($modelHint) }
            foreach ($propName in @('model', 'requestedModel', 'requested_model', 'modelHint')) {
                $pinVal = ''
                if ($t -is [System.Collections.IDictionary]) {
                    if ($t.Contains($propName) -and $null -ne $t[$propName]) { $pinVal = [string]$t[$propName] }
                } else {
                    $prop = $t.PSObject.Properties[$propName]
                    if ($prop -and $null -ne $prop.Value) { $pinVal = [string]$prop.Value }
                }
                if (-not [string]::IsNullOrWhiteSpace($pinVal) -and -not ($requestedModels -contains $pinVal)) { $requestedModels.Add($pinVal) }
            }
            if ($requestedModels.Count -eq 0) {
                $ticketVerdict = Invoke-AdDispatchGateFast -RepoRoot $repoRoot -TaskJson $taskJson -ModelLocalityJson $modelLocJson -Agent ([string]$t.agent)
            } else {
                $ticketVerdict = 'GO'
                foreach ($rm in $requestedModels) {
                    $rv = Invoke-AdDispatchGateFast -RepoRoot $repoRoot -RequestedModel $rm -TaskJson $taskJson -ModelLocalityJson $modelLocJson -Agent ([string]$t.agent)
                    if ($rv -ne 'GO') { $ticketVerdict = $rv; break }
                }
            }
        }

        $entry = [ordered]@{
            id           = [string]$t.id
            title        = [string]$t.title
            agent        = [string]$t.agent
            priority     = [int]$t.priority
            deps         = @(if ($t.deps) { @($t.deps) } else { @() })
            file_claims  = @(if ($t.files) { @($t.files) } else { @() })
            model_hint   = $modelHint
            locality     = $entryLocality
            gate_verdict = $ticketVerdict
            weight_class = [string]$weight.class
            weight       = [ordered]@{
                class               = [string]$weight.class
                predictedCpuThreads = [int]$weight.predictedCpuThreads
                predictedRamMB      = [int]$weight.predictedRamMB
                gpuLocal            = [bool]$weight.gpuLocal
                localModel          = [bool]$weight.localModel
                source              = [string]$weight.source
            }
        }
        $entries += $entry
        if ($ticketVerdict -eq 'GO' -or $ticketVerdict -eq 'SKIP') { $dispatchable += $entry }
    }

    # T948/#875: gate_verdict reflects dispatchability of the plan (GO if any ticket
    # dispatchable; HOLD only when no ticket can be dispatched). Per-ticket verdicts
    # carry the class-aware decision so light tickets are not blocked by heavy HOLDs.
    $gateVerdict = 'GO'
    if ($SkipGate) { $gateVerdict = 'SKIP' }
    elseif ($globalHoldReason) { $gateVerdict = 'HOLD' }
    elseif ($dispatchable.Count -gt 0) { $gateVerdict = 'GO' }
    elseif ($entries.Count -gt 0) { $gateVerdict = 'HOLD' }
    else { $gateVerdict = 'GO' }

    if (-not $Now) { $Now = [DateTimeOffset]::UtcNow.UtcDateTime.ToString('o') }   # T1158: tz-immune UTC

    # T407 (#499): advisory/report-only hung-worker preflight. Recorded in the
    # plan so the orchestrator can review deterministic stuck-risk evidence and
    # decide (harness reap / budget reap / ask owner). It never blocks a ticket,
    # never mutates state and is not coupled to rate-limit cooldown state.
    $hungPreflight = Invoke-AdHungWorkerPreflight `
        -RepoRoot $repoRoot `
        -HarnessDir ([string]$HarnessDir) `
        -BudgetPath (Get-AdAgentBudgetStatePath -BoardRoot $boardRoot) `
        -Now $Now `
        -Skip:$SkipHungPreflight

    return [ordered]@{
        generated_at          = $Now
        paused                = [bool]$paused
        stop_all_active       = [bool]$stopAllActive
        stop_all_reason       = $stopAll.reason
        stop_all_set_at       = $stopAll.set_at
        stop_all_fail_closed  = [bool]$stopAll.fail_closed
        pin_violation         = $pinViolation
        health_refuse         = [bool]$healthRefuse
        health_note           = $healthNote
        in_flight             = $inFlight.Count
        max_parallel          = $maxParallel
        slots                 = $slots
        local_max             = $localMax
        local_active          = $localActive
        local_slots           = $localSlots
        gate_verdict          = $gateVerdict
        dispatch_gate         = $gateVerdict
        dispatch_gate_verdict = $gateVerdict
        tasks                 = @($entries)
        hung_worker_preflight = $hungPreflight
    }
}

function ConvertTo-AdCanonicalJson {
    # Canonical manifest JSON: compact (PS 5.1 and PS 7 emit the same compact
    # form), LF-only line endings, no BOM on write.
    param($Obj)
    $json = $Obj | ConvertTo-Json -Depth 20 -Compress
    $json = $json -replace "`r`n", "`n"
    $json = $json -replace "`r", "`n"
    return $json
}

function Write-AdCanonicalFile {
    param([string]$Path, [string]$Json)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Json, $utf8NoBom)
}

# Standalone execution (only when invoked as a script, never when dot-sourced).
if ($MyInvocation.InvocationName -ne '.') {
    $hd = $HarnessDir
    if (-not $hd) { $hd = Join-Path $Project '.harness' }
    $state = Read-AdState -HDir $hd
    $plan = Get-AutoDispatchPlan -State $state -HarnessDir $hd -Now $Now -SkipGate:$SkipGate -SkipHungPreflight:$SkipHungPreflight

    $emitDispatch = ($Dispatch -and -not $DryRun -and $plan.gate_verdict -ne 'HOLD')
    if ($emitDispatch) {
        $directives = @()
        foreach ($e in @($plan.tasks)) {
            # T948/#875: per-ticket admission - emit only tickets the gate allowed (GO/SKIP).
            if ($e.gate_verdict -eq 'HOLD') { continue }
            $task = @($state.tasks) | Where-Object { $_.id -eq $e.id } | Select-Object -First 1
            $directives += [ordered]@{
                id           = $e.id
                agent        = $e.agent
                model        = $e.model_hint
                weight_class = $e.weight_class
                brief        = (Get-AdTaskBrief -Task $task)
            }
        }
        $out = [ordered]@{
            dispatch_directives   = @($directives)
            gate_verdict          = $plan.gate_verdict
            count                 = $directives.Count
            hung_worker_preflight = $plan.hung_worker_preflight
        }
        if ($Json) { Write-Output (ConvertTo-AdCanonicalJson -Obj $out) }
        else {
            Write-Output "Dispatch directives: $($directives.Count) (gate=$($plan.gate_verdict))"
            Write-Output ("Hung-worker preflight (advisory): status={0} suspects={1} actions={2} auto_action=false" -f `
                $plan.hung_worker_preflight.status, @($plan.hung_worker_preflight.suspects).Count, (@($plan.hung_worker_preflight.recommended_actions) -join ','))
            foreach ($d in $directives) {
                Write-Output "=== $($d.id) agent=$($d.agent) model=$($d.model) ==="
                Write-Output $d.brief
            }
        }
    }
    else {
        if ($Json) { Write-Output (ConvertTo-AdCanonicalJson -Obj $plan) }
        else {
            Write-Output "Auto-dispatch plan: $(@($plan.tasks).Count) task(s) (gate=$($plan.gate_verdict), paused=$($plan.paused), slots=$($plan.slots))"
            foreach ($e in @($plan.tasks)) { Write-Output "  $($e.id) [$($e.agent)] p=$($e.priority) model=$($e.model_hint)" }
            Write-Output ("Hung-worker preflight (advisory): status={0} suspects={1} actions={2} auto_action=false" -f `
                $plan.hung_worker_preflight.status, @($plan.hung_worker_preflight.suspects).Count, (@($plan.hung_worker_preflight.recommended_actions) -join ','))
            foreach ($s in @($plan.hung_worker_preflight.suspects)) {
                Write-Output "  stuck-risk $($s.task) [$($s.severity)] reasons=$(@($s.reasons) -join ',')"
            }
        }
        if ($Dispatch -and -not $DryRun -and $plan.gate_verdict -eq 'HOLD') { Write-Output 'Dispatch withheld: gate HOLD (stop-all/paused/pin/health/host load).' }
    }
    exit 0
}
