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

    Canonical manifest JSON is compact, LF-only, UTF-8 without BOM, so PS 5.1
    and PS 7 produce byte-identical output for identical input (-Now freezes the
    timestamp, -SkipGate removes host-load variance).
#>
[CmdletBinding()]
param(
    [string]$Project = (Get-Location).Path,
    [switch]$Json,
    [switch]$Dispatch,
    [switch]$DryRun,
    [string]$HarnessDir = $null,
    [string]$Now = $null,
    [switch]$SkipGate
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

function Get-AdGlobalPausePath {
    return (Join-Path (Get-AdRepoRoot) 'orchestration\state\global-pause.json')
}

function Test-AdGlobalPaused {
    $p = Get-AdGlobalPausePath
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    try {
        $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8
        if (-not $raw.Trim()) { return $false }
        $o = $raw | ConvertFrom-Json
        return [bool]$o.paused
    } catch { return $false }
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
    # Mirrors harness.ps1 Get-AgentBudgetStatePath: env override, else one global
    # budget beside the engine's orchestration dir.
    if ($env:AGENT_BUDGET_STATE_PATH) { return $env:AGENT_BUDGET_STATE_PATH }
    return (Join-Path (Get-AdRepoRoot) 'orchestration\state\agent-budget.json')
}

function Get-AdAgentBudgetActive {
    $p = Get-AdAgentBudgetStatePath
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
    $max = 20
    $p = Get-AdAgentBudgetStatePath
    if (Test-Path -LiteralPath $p) {
        try {
            $raw = Get-Content -LiteralPath $p -Raw -Encoding UTF8
            $o = $raw | ConvertFrom-Json
            if ($o.maxTotal) { $max = [int]$o.maxTotal }
        } catch {}
    }
    return $max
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
      in_flight / max_parallel / slots / gate_verdict / dispatch_gate /
      dispatch_gate_verdict / tasks[] (id, title, agent, priority, deps,
      file_claims, model_hint, gate_verdict).
    Never mutates State or writes files.
    #>
    [CmdletBinding()]
    param(
        $State = $null,
        [string]$HarnessDir = $null,
        [int]$Count = 0,
        [string]$Now = $null,
        [switch]$SkipGate
    )
    if ($null -eq $State -and $HarnessDir) { $State = Read-AdState -HDir $HarnessDir }
    if ($null -eq $State) { throw 'Get-AutoDispatchPlan requires -State or -HarnessDir' }

    $repoRoot = Get-AdRepoRoot

    $pinViolation = $null
    if ($HarnessDir) { $pinViolation = Test-AdEnginePinViolation -HDir $HarnessDir }

    $paused = Test-AdGlobalPaused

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

    $maxParallel = 20
    try { if ($State.maxParallel) { $maxParallel = [int]$State.maxParallel } } catch {}
    $inFlight = Get-AdInFlight $State
    $slots = [Math]::Max(0, $maxParallel - $inFlight.Count)
    $budgetActive = Get-AdAgentBudgetActive
    $budgetMax = Get-AdAgentBudgetMax
    $slots = [Math]::Min($slots, [Math]::Max(0, $budgetMax - $budgetActive))
    if ($Count -gt 0) { $slots = [Math]::Min($slots, $Count) }

    $candidates = @()
    if (-not $paused -and -not $pinViolation -and -not $healthRefuse) {
        # Same deterministic order as harness Get-NextTasks (priority then id),
        # but a deliberately paused task (harness pause verb) is never dispatched.
        $candidates = @($State.tasks | Where-Object { $_.status -eq 'Ready' -and -not $_.paused } |
            ForEach-Object { [pscustomobject]@{ k = '{0:00}-{1}' -f [int]$_.priority, [string]$_.id; t = $_ } } |
            Sort-Object k | ForEach-Object { $_.t })
    }

    $selected = @()
    foreach ($t in $candidates) {
        if ($selected.Count -ge $slots) { break }
        $conflicts = Test-AdFileConflict -State $State -Task $t -Selected $selected
        if ($conflicts.Count -gt 0) { continue }
        $selected += $t
    }

    $modelHint = Invoke-AdWorkerModelSelect -RepoRoot $repoRoot
    Import-AdDispatchThrottle -RepoRoot $repoRoot | Out-Null

    $globalHoldReason = $null
    if ($paused) { $globalHoldReason = 'paused' }
    elseif ($pinViolation) { $globalHoldReason = 'pin-violation' }
    elseif ($healthRefuse) { $globalHoldReason = 'health-refuse' }

    $entries = @()
    $dispatchable = @()
    foreach ($t in $selected) {
        $weight = Get-AdTaskWeight -Task $t -ModelHint $modelHint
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

    if (-not $Now) { $Now = (Get-Date).ToUniversalTime().ToString('o') }
    return [ordered]@{
        generated_at          = $Now
        paused                = [bool]$paused
        pin_violation         = $pinViolation
        health_refuse         = [bool]$healthRefuse
        health_note           = $healthNote
        in_flight             = $inFlight.Count
        max_parallel          = $maxParallel
        slots                 = $slots
        gate_verdict          = $gateVerdict
        dispatch_gate         = $gateVerdict
        dispatch_gate_verdict = $gateVerdict
        tasks                 = @($entries)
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
    $plan = Get-AutoDispatchPlan -State $state -HarnessDir $hd -Now $Now -SkipGate:$SkipGate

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
            dispatch_directives = @($directives)
            gate_verdict        = $plan.gate_verdict
            count               = $directives.Count
        }
        if ($Json) { Write-Output (ConvertTo-AdCanonicalJson -Obj $out) }
        else {
            Write-Output "Dispatch directives: $($directives.Count) (gate=$($plan.gate_verdict))"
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
        }
        if ($Dispatch -and -not $DryRun -and $plan.gate_verdict -eq 'HOLD') { Write-Output 'Dispatch withheld: gate HOLD (paused/pin/health/host load).' }
    }
    exit 0
}
