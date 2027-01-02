# agent-budget.ps1 - centralized atomic active-agent budget manager.
#
# A single durable state file governs ALL agent sessions (top-level workers and
# child agents). Every active agent consumes one slot regardless of spawn path.
#
# Usage (examples):
#   pwsh tools/agent-budget.ps1 -Acquire -Kind top-level -Owner agent-a -TaskId T1
#   pwsh tools/agent-budget.ps1 -Acquire -Kind child -ParentSlot <id> -Owner agent-b -TaskId T1
#   pwsh tools/agent-budget.ps1 -Release -Slot <id>
#   pwsh tools/agent-budget.ps1 -Renew -Slot <id> [-LeaseSeconds 300]
#   pwsh tools/agent-budget.ps1 -Status [-StatePath <path>]   (JSON)
#   pwsh tools/agent-budget.ps1 -Reap [-StatePath <path>]
#   pwsh tools/agent-budget.ps1 -ReleaseAll -Force [-Reason "..."] [-StatePath <path>]
#
# Parameters:
#   -StatePath        durable state file (default: <boardRoot>\orchestration\state\agent-budget.json
#                     when a board root resolves, else <repoRoot>\orchestration\state\agent-budget.json)
#   -MaxTotal         global cap from the board .harness/tasks.json maxParallel
#                     (documented fallback 20, T1396 / #1408). An explicit positive
#                     -MaxTotal is a non-persistent override for capacity checks;
#                     the state file always mirrors the board value (board wins).
#   -Project / -OwnerStatePath  optional board-locating hints forwarded to the
#                     shared board-max-parallel resolver.
#   -MaxChildrenPerParent  per-parent child cap (default 2)
#   -MaxLocal         host-local worker cap (default 2, D-249 / T1107 #1083).
#                     Counts acquired slots classified local (explicit -Locality
#                     local/resident/gpu-local, local -RequestedModel/-RequestedProvider
#                     such as basalt/* or llama-local/*, or local fields in
#                     -ModelLocalityJson/-TaskJson). Remote/unknown dispatch is
#                     never throttled by this cap; only the global cap applies.
#   -LeaseSeconds     lease TTL (default 3600)
#   -RequestedModel / -RequestedProvider  T588/T900 (#785): requested dispatch
#                     model/provider forwarded verbatim to dispatch-gate.ps1
#                     (-RequestedModel/-RequestedProvider) so the gate's
#                     resident-model check sees the pin. Empty = legacy call.
#                     With -DispatchExempt and a requested model/provider the
#                     gate still runs (residency BLOCK is never exempt).

[CmdletBinding()]
param(
    [switch]$Acquire,
    [switch]$Release,
    [switch]$Renew,
    [switch]$Status,
    [switch]$Reap,
    [switch]$ReleaseAll,
    [switch]$Force,
    [string]$Kind,            # top-level | child
    [string]$ParentSlot,
    [string]$Owner,
    [string]$TaskId,
    [string]$Slot,
    [string]$Reason,
    [string]$StatePath,
    [string]$Project,
    [string]$OwnerStatePath,
    [int]$MaxTotal = 0,
    [int]$MaxChildrenPerParent = 2,
    [int]$MaxLocal = 2,
    [int]$LeaseSeconds = 3600,
    [switch]$DispatchExempt,
    [string]$GateScriptPath,
    [string]$GateVerdictFixture,
    [string]$RequestedModel = '',
    [string]$RequestedProvider = '',
    # T948 / #875: task metadata + model locality forwarded to dispatch-gate so
    # class-aware admission can reserve heavy headroom. All optional (legacy callers).
    [string]$TaskJson = '',
    [string]$ModelLocalityJson = '',
    [string]$AgentRole = '',
    [string]$TaskKind = '',
    [string]$Locality = ''
)

$ErrorActionPreference = 'Stop'

# Resolve install/repo root (same dual-layout heuristic as sibling tools):
#   live install  : <root>\tools                        -> <root>
#   module source : <repo>\modules\factory-tools\tools  -> <repo>
# The orchestration/ marker decides which parent is the root.
# IMPORTANT: compute unconditionally (engine passes -StatePath; gate default
# path also depends on repoRoot) - see T446/#540 corrective fix.
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
if (-not $repoRoot) { $repoRoot = (Resolve-Path '.').Path }

# T1396 (#1408): ONE shared resolver (mandatory, no stub fallback) for board
# root, board maxParallel and state path: board-max-parallel.ps1.
$sharedBoardResolver = Join-Path $PSScriptRoot 'board-max-parallel.ps1'
if (-not (Test-Path -LiteralPath $sharedBoardResolver -PathType Leaf)) {
    throw "agent-budget: required shared resolver not found: $sharedBoardResolver"
}
. $sharedBoardResolver

$boardRoot = Resolve-BoardRoot -Project $Project -OwnerStatePath $OwnerStatePath
$resolvedMaxTotal = Get-BoardMaxParallel -Project $Project -OwnerStatePath $OwnerStatePath
if ($null -eq $resolvedMaxTotal -or [int]$resolvedMaxTotal -le 0) { $resolvedMaxTotal = 20 }
$resolvedMaxTotal = [int]$resolvedMaxTotal

# Explicit positive -MaxTotal is a non-persistent capacity override. The state
# file's maxTotal always mirrors the board/resolver value (board wins); stored
# maxTotal is never authoritative.
$explicitMaxTotal = $PSBoundParameters.ContainsKey('MaxTotal') -and $MaxTotal -gt 0
$effectiveMaxTotal = if ($explicitMaxTotal) { [int]$MaxTotal } else { $resolvedMaxTotal }
$MaxTotal = $resolvedMaxTotal

if (-not $StatePath) {
    if ($boardRoot) {
        $StatePath = Join-Path $boardRoot 'orchestration\state\agent-budget.json'
    } else {
        $StatePath = Join-Path $repoRoot 'orchestration\state\agent-budget.json'
    }
}

$lockPath = "$StatePath.lock"

# T1107 (#1083) / D-249: host-local worker cap classification.
# Local dispatch = a worker served by the local host (resident Basalt server or
# a GPU-local llama-server model). Remote/unknown dispatch is never throttled
# by the local cap; the global -MaxTotal cap remains separate (D-230).
function Get-AgentBudgetFieldValue {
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

function Test-AgentBudgetTruthy {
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

function Test-AgentBudgetLocalModelText {
    # Same local-model token contract as tools/dispatch-throttle.ps1.
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $s = $Text.ToLowerInvariant()
    if ($s -match 'llama-local|llama-swap|llama-server|llama\.cpp|lmstudio|ollama|qwen3\.5-4b|qwen3\.5-9b|(^|[^a-z0-9])basalt([^a-z0-9]|$)|(^|[/#\s])local([/#\s]|$)') { return $true }
    return $false
}

function Test-AgentBudgetLocalLocalityValue {
    param([string]$Locality)
    $l = ([string]$Locality).Trim().ToLowerInvariant()
    if (-not $l) { return $false }
    if (@('local', 'gpu-local', 'gpu', 'on-prem', 'onprem', 'resident', 'resident-server', 'llama-local') -contains $l) { return $true }
    if ($l -match 'local|resident|on-prem|onprem') { return $true }
    return $false
}

function ConvertFrom-AgentBudgetJsonArg {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $t = $Text.Trim()
    try { return ($t | ConvertFrom-Json -ErrorAction Stop) } catch {}
    if (Test-Path -LiteralPath $t -PathType Leaf) {
        try { return ((Get-Content -LiteralPath $t -Raw -ErrorAction Stop) | ConvertFrom-Json -ErrorAction Stop) } catch {}
    }
    return $null
}

function Resolve-AgentBudgetLocality {
    # Returns [ordered]@{ locality = 'local'|'remote'; source = '<signals>' }.
    # Any local signal wins; no local signal = 'remote' (default: never throttled).
    param(
        [string]$Locality,
        [string]$RequestedModel,
        [string]$RequestedProvider,
        [string]$ModelLocalityJson,
        [string]$TaskJson
    )
    $sources = New-Object 'System.Collections.Generic.List[string]'
    if (Test-AgentBudgetLocalLocalityValue $Locality) { $sources.Add('locality') }
    if (Test-AgentBudgetLocalModelText (([string]$RequestedModel) + ' ' + ([string]$RequestedProvider))) { $sources.Add('requested-model') }

    $ml = ConvertFrom-AgentBudgetJsonArg $ModelLocalityJson
    if ($null -ne $ml) {
        if (Test-AgentBudgetLocalLocalityValue ([string](Get-AgentBudgetFieldValue $ml @('locality', 'modelLocality', 'localityKind')))) { $sources.Add('model-locality') }
        $mlModel = [string](Get-AgentBudgetFieldValue $ml @('selected_model', 'model', 'requested_model', 'requestedModel', 'modelHint'))
        $mlProv = [string](Get-AgentBudgetFieldValue $ml @('provider', 'selected_provider', 'modelProvider'))
        if (Test-AgentBudgetLocalModelText ($mlModel + ' ' + $mlProv)) { $sources.Add('model-locality-json') }
        $mlCat = ([string](Get-AgentBudgetFieldValue $ml @('selected_category', 'category'))).Trim().ToLowerInvariant()
        if (@('local', 'gpu-local', 'gpu') -contains $mlCat) { $sources.Add('model-locality-category') }
        foreach ($flagName in @('localModel', 'local_model', 'is_local', 'isLocal', 'local', 'gpu_local', 'gpuLocal')) {
            if (Test-AgentBudgetTruthy (Get-AgentBudgetFieldValue $ml @($flagName))) { $sources.Add("model-locality-flag=$flagName"); break }
        }
        $rc = Get-AgentBudgetFieldValue $ml @('resident_conflict', 'residentConflict')
        if ($null -ne $rc) {
            if ($rc -is [string] -or $rc -is [ValueType]) {
                if (Test-AgentBudgetTruthy $rc) { $sources.Add('resident-conflict') }
            } elseif ($rc -is [bool]) {
                if ($rc) { $sources.Add('resident-conflict') }
            } else {
                foreach ($n in @('conflict', 'blocked', 'active', 'selected_local', 'local_fallback', 'fallback_to_local')) {
                    if (Test-AgentBudgetTruthy (Get-AgentBudgetFieldValue $rc @($n))) { $sources.Add('resident-conflict'); break }
                }
            }
        }
    }

    $tj = ConvertFrom-AgentBudgetJsonArg $TaskJson
    if ($null -ne $tj) {
        if (Test-AgentBudgetLocalLocalityValue ([string](Get-AgentBudgetFieldValue $tj @('locality', 'modelLocality', 'localityKind')))) { $sources.Add('task-locality') }
        $tModel = [string](Get-AgentBudgetFieldValue $tj @('requestedModel', 'requested_model', 'model', 'modelHint', 'model_hint', 'selected_model'))
        $tProv = [string](Get-AgentBudgetFieldValue $tj @('provider', 'modelProvider', 'selected_provider'))
        if (Test-AgentBudgetLocalModelText ($tModel + ' ' + $tProv)) { $sources.Add('task-model') }
        foreach ($flagName in @('localModel', 'local_model', 'is_local', 'isLocal', 'gpu_local', 'gpuLocal')) {
            if (Test-AgentBudgetTruthy (Get-AgentBudgetFieldValue $tj @($flagName))) { $sources.Add("task-flag=$flagName"); break }
        }
    }

    if ($sources.Count -gt 0) {
        return [ordered]@{ locality = 'local'; source = (@($sources.ToArray()) -join '+') }
    }
    return [ordered]@{ locality = 'remote'; source = 'non-local-default' }
}

# Hermetic test hooks (T503 / #650): env fallbacks let harness selftests and
# CI fixtures override the gate without plumbing params through harness.ps1.
# Explicit params win over env; env wins over the default gate script path.
if (-not $GateVerdictFixture -and $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE) {
    $GateVerdictFixture = $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE
}
if (-not $GateScriptPath -and $env:AGENT_BUDGET_GATE_SCRIPT_PATH) {
    $GateScriptPath = $env:AGENT_BUDGET_GATE_SCRIPT_PATH
}
if (-not $GateScriptPath) {
    # dispatch-gate.ps1 lives in <repoRoot>/tools/ (not the module tools dir).
    $GateScriptPath = Join-Path $repoRoot 'tools\dispatch-gate.ps1'
}

function Invoke-DispatchGateCheck {
    param(
        [string]$Action
    )
    # Explicit passthrough exemption (D-238 deterministic-test): task-agnostic.
    # Honored locally so missing gate script cannot block an exempt caller.
    # T588/T900 (#785): exemption does NOT skip the gate when a requested
    # model/provider is supplied - the gate runs with -DispatchExempt and its
    # resident-model BLOCK still applies (safety class, not load throttle).
    # T948/#875: exemption also does NOT skip when task metadata is provided,
    # because metadata can yield a heavy admission reservation that must be tracked.
    $hasGateMetadata = (-not [string]::IsNullOrWhiteSpace($TaskJson)) -or (-not [string]::IsNullOrWhiteSpace($ModelLocalityJson)) -or (-not [string]::IsNullOrWhiteSpace($AgentRole)) -or (-not [string]::IsNullOrWhiteSpace($TaskKind)) -or (-not [string]::IsNullOrWhiteSpace($Locality))
    if ($DispatchExempt -and [string]::IsNullOrWhiteSpace($RequestedModel) -and [string]::IsNullOrWhiteSpace($RequestedProvider) -and -not $hasGateMetadata) { return '' }

    # Hermetic test hook (T503 / #650): a verdict fixture JSON file stands in for
    # the live gate probe. Format: {"verdict":"GO","reason":"..."} (or HOLD).
    # Production behavior unchanged when the param/env is not set.
    if ($GateVerdictFixture) {
        if (-not (Test-Path -LiteralPath $GateVerdictFixture)) {
            [Console]::Error.WriteLine("dispatch gate HOLD: gate verdict fixture not found: $GateVerdictFixture (fail-closed)")
            exit 2
        }
        $fixtureRaw = Get-Content -LiteralPath $GateVerdictFixture -Raw -ErrorAction SilentlyContinue
        $verdict = $null
        $reason = $null
        $reservationId = ''
        if ($fixtureRaw) {
            try {
                $fixtureObj = $fixtureRaw | ConvertFrom-Json
                if ($null -ne $fixtureObj) {
                    if ($fixtureObj.PSObject.Properties.Name -contains 'verdict') { $verdict = [string]$fixtureObj.verdict }
                    if ($fixtureObj.PSObject.Properties.Name -contains 'reason') { $reason = [string]$fixtureObj.reason }
                    if ($fixtureObj.PSObject.Properties.Name -contains 'reservationId') { $reservationId = [string]$fixtureObj.reservationId }
                }
            } catch {
                # fail closed below
            }
        }
        if ($verdict -eq 'GO') { return $reservationId }
        if (-not $reason) { $reason = "dispatch gate denied $Action (invalid verdict fixture)" }
        [Console]::Error.WriteLine("dispatch gate HOLD: $reason")
        exit 2
    }

    if (-not (Test-Path -LiteralPath $GateScriptPath)) {
        [Console]::Error.WriteLine("dispatch gate HOLD: dispatch gate script not found: $GateScriptPath (fail-closed)")
        exit 2
    }
    $psExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
    # T948/#875: when task metadata is supplied we must NOT pass -NoRecord, so the
    # gate can atomically persist a heavy reservation (and the caller can release it
    # on slot release). Metadata-less calls keep -NoRecord to preserve legacy behavior.
    $gateArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File', $GateScriptPath, '-Json')
    if (-not $hasGateMetadata) { $gateArgs += '-NoRecord' }
    if ($DispatchExempt) { $gateArgs += '-DispatchExempt' }
    if (-not [string]::IsNullOrWhiteSpace($RequestedModel)) { $gateArgs += @('-RequestedModel', $RequestedModel) }
    if (-not [string]::IsNullOrWhiteSpace($RequestedProvider)) { $gateArgs += @('-RequestedProvider', $RequestedProvider) }
    # T948/#875: forward task metadata + locality so gate can classify weight / reserve headroom.
    if (-not [string]::IsNullOrWhiteSpace($TaskJson)) { $gateArgs += @('-TaskJson', $TaskJson) }
    if (-not [string]::IsNullOrWhiteSpace($ModelLocalityJson)) { $gateArgs += @('-ModelLocalityJson', $ModelLocalityJson) }
    if (-not [string]::IsNullOrWhiteSpace($AgentRole)) { $gateArgs += @('-Agent', $AgentRole) }
    if (-not [string]::IsNullOrWhiteSpace($TaskKind)) { $gateArgs += @('-TaskKind', $TaskKind) }
    if (-not [string]::IsNullOrWhiteSpace($Locality)) { $gateArgs += @('-Locality', $Locality) }
    $o = [System.IO.Path]::GetTempFileName()
    $e = [System.IO.Path]::GetTempFileName()
    try {
        # #1126: splat args directly onto the native command line. Start-Process
        # -ArgumentList (even with manual quoting) passes through the PowerShell
        # 5.1 native-argument escaper, which corrupts arguments containing \"
        # or \\ sequences (quoted phrases / Windows paths in task metadata).
        & $psExe @gateArgs 1> $o 2> $e
        $proc = [PSCustomObject]@{ ExitCode = $LASTEXITCODE }
        $outRaw = Get-Content -LiteralPath $o -Raw -ErrorAction SilentlyContinue
        $errRaw = Get-Content -LiteralPath $e -Raw -ErrorAction SilentlyContinue
    } finally {
        Remove-Item -LiteralPath $o,$e -Force -ErrorAction SilentlyContinue
    }
    $verdict = $null
    $reason = $null
    $reservationId = ''
    if ($outRaw) {
        try {
            $gateObj = $outRaw | ConvertFrom-Json
            if ($null -ne $gateObj) {
                if ($gateObj.PSObject.Properties.Name -contains 'verdict') { $verdict = [string]$gateObj.verdict }
                if ($gateObj.PSObject.Properties.Name -contains 'reason') { $reason = [string]$gateObj.reason }
                if ($gateObj.PSObject.Properties.Name -contains 'reservationId') { $reservationId = [string]$gateObj.reservationId }
            }
        } catch {
            # fail closed below
        }
    }
    if ($proc.ExitCode -eq 0 -and $verdict -eq 'GO') {
        return $reservationId
    }
    if (-not $reason) {
        $reason = "dispatch gate denied $Action (exit $($proc.ExitCode))"
        $errText = ''
        if ($errRaw) { $errText = ([string]$errRaw).Trim() }
        if ($errText) { $reason = "$reason; $errText" }
    }
    [Console]::Error.WriteLine("dispatch gate HOLD: $reason")
    exit 2
}

function Acquire-Lock {
    param([string]$Path, [int]$TimeoutSec = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        try {
            if (-not (Test-Path (Split-Path $Path -Parent))) {
                New-Item -ItemType Directory -Path (Split-Path $Path -Parent) -Force | Out-Null
            }
            $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            return $fs
        } catch {
            if ((Get-Date) -ge $deadline) { throw "lock timeout acquiring $Path" }
            Start-Sleep -Milliseconds 50
        }
    }
}

function Read-StateFile {
    param([string]$Path)
    if (-not (Test-Path $Path)) {
        return [ordered]@{ version = 1; maxTotal = $MaxTotal; maxChildrenPerParent = $MaxChildrenPerParent; maxLocal = $MaxLocal; slots = @() }
    }
    $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "corrupt agent-budget state: empty file" }
    try { $obj = $raw | ConvertFrom-Json } catch { throw "corrupt agent-budget state: invalid JSON" }
    if (-not $obj) { throw "corrupt agent-budget state: null" }
    if (-not ($obj.PSObject.Properties.Name -contains 'slots')) { throw "corrupt agent-budget state: missing slots" }
    # normalise
    $slots = @()
    if ($obj.slots) { foreach ($s in @($obj.slots)) { $slots += $s } }
    $mt = if ($obj.maxTotal) { [int]$obj.maxTotal } else { $MaxTotal }
    $mc = if ($obj.maxChildrenPerParent) { [int]$obj.maxChildrenPerParent } else { $MaxChildrenPerParent }
    $ml = $MaxLocal
    if (($obj.PSObject.Properties.Name -contains 'maxLocal') -and $null -ne $obj.maxLocal) { $ml = [int]$obj.maxLocal }
    $ver = if ($obj.version) { [int]$obj.version } else { 1 }
    return [ordered]@{ version = $ver; maxTotal = $mt; maxChildrenPerParent = $mc; maxLocal = $ml; slots = $slots }
}

function Write-StateFile {
    param([string]$Path, $State)
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$Path.tmp.$PID"
    $json = $State | ConvertTo-Json -Depth 10
    Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8
    # atomic replace
    if (Test-Path $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Reap-Expired {
    param($State)
    $now = [DateTime]::UtcNow   # T1158: tz-immune UTC (Get-Date shifts on corrupt tzdata)
    $kept = @()
    foreach ($s in @($State.slots)) {
        try {
            # T1158: Kind-independent UTC parse - the [datetime] cast mislabels
            # 'Z' stamps as Local on PS5.1 and ToUniversalTime() then shifts by
            # the host offset, mis-reaping fresh leases on a skewed host.
            $expRaw = $s.lease_expires_at
            if ($expRaw -is [DateTime]) {
                $exp = if ($expRaw.Kind -eq [DateTimeKind]::Utc) { $expRaw } else { $expRaw.ToUniversalTime() }
            } else {
                $exp = [DateTimeOffset]::Parse([string]$expRaw, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).UtcDateTime
            }
            if ($exp -lt $now) { continue } # expired -> reap
        } catch { continue }
        $kept += $s
    }
    $State.slots = $kept
    return $State
}

function New-SlotId {
    return "slot-$([guid]::NewGuid().ToString('N').Substring(0,12))"
}

# ---- dispatch
$lock = Acquire-Lock -Path $lockPath
try {
    $state = Read-StateFile -Path $StatePath

    if ($state.maxTotal -and [int]$state.maxTotal -ne $MaxTotal) {
        # T1396: emit the conflict notice on stderr as plain text. The JSON
        # status (and slot-id output) stdout stays machine-parseable, and
        # host-dependent ANSI colouring of Write-Warning cannot pollute it.
        [Console]::Error.WriteLine("WARNING: stored maxTotal $($state.maxTotal) != board maxParallel $MaxTotal; board wins")
    }
    $state.maxTotal = $MaxTotal
    if (-not $state.maxChildrenPerParent) { $state.maxChildrenPerParent = $MaxChildrenPerParent }
    if ($null -eq $state.maxLocal) { $state.maxLocal = $MaxLocal }
    if ($MaxChildrenPerParent -ne 2) { $state.maxChildrenPerParent = $MaxChildrenPerParent }
    if ($MaxLocal -ne 2) { $state.maxLocal = $MaxLocal }

    if ($Status) {
        $state = Reap-Expired $state
        Write-StateFile -Path $StatePath -State $state
        $localActiveCount = @($state.slots | Where-Object { ([string](Get-AgentBudgetFieldValue $_ @('locality'))).Trim().ToLowerInvariant() -eq 'local' }).Count
        $out = [ordered]@{
            statePath = $StatePath
            maxTotal = $state.maxTotal
            maxChildrenPerParent = $state.maxChildrenPerParent
            maxLocal = $state.maxLocal
            activeCount = @($state.slots).Count
            localActiveCount = $localActiveCount
            localCapRemaining = [Math]::Max(0, [int]$state.maxLocal - $localActiveCount)
            slots = @($state.slots)
        }
        $out | ConvertTo-Json -Depth 10
        exit 0
    }

    if ($Reap) {
        $before = @($state.slots).Count
        $state = Reap-Expired $state
        Write-StateFile -Path $StatePath -State $state
        $after = @($state.slots).Count
        Write-Output ($before - $after)
        exit 0
    }

    if ($ReleaseAll) {
        if (-not $Force) { throw "ReleaseAll requires -Force" }
        $active = @($state.slots).Count
        if ($active -gt 0 -and -not $Reason) { throw "ReleaseAll refuses while $active slots active unless -Reason provided" }
        # T948/#875: best-effort release of any heavy reservations held by slots.
        if (Test-Path -LiteralPath $GateScriptPath) {
            foreach ($s in @($state.slots)) {
                $rid = $null
                if ($s -is [System.Collections.IDictionary]) { $rid = $s['reservation_id'] }
                elseif ($s.PSObject.Properties['reservation_id']) { $rid = $s.reservation_id }
                if (-not [string]::IsNullOrWhiteSpace([string]$rid)) {
                    try {
                        $psExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
                        $gateArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File', $GateScriptPath, '-ReleaseReservation', [string]$rid, '-Json')
                        $o = [System.IO.Path]::GetTempFileName(); $e = [System.IO.Path]::GetTempFileName()
                        try { & $psExe @gateArgs > $null 2> $null } finally { Remove-Item -LiteralPath $o,$e -Force -ErrorAction SilentlyContinue }
                    } catch { }
                }
            }
        }
        $state.slots = @()
        Write-StateFile -Path $StatePath -State $state
        Write-Output "released-all"
        exit 0
    }

    function Release-GateReservationBestEffort {
        param([string]$ReservationId)
        # T948/#875 corrective: best-effort release for orphan-prevention on early exits.
        # Swallows errors; gate TTL is the backstop.
        if ([string]::IsNullOrWhiteSpace($ReservationId)) { return }
        if (-not (Test-Path -LiteralPath $GateScriptPath)) { return }
        try {
            $psExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
            $gateArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File', $GateScriptPath, '-ReleaseReservation', [string]$ReservationId, '-Json')
            $o = [System.IO.Path]::GetTempFileName(); $e = [System.IO.Path]::GetTempFileName()
            try { & $psExe @gateArgs > $null 2> $null } finally { Remove-Item -LiteralPath $o,$e -Force -ErrorAction SilentlyContinue }
        } catch { }
    }

    if ($Release) {
        if (-not $Slot) { throw "Missing -Slot" }
        # T948/#875: release any heavy reservation recorded for this slot (best-effort).
        $slotRec = @($state.slots | Where-Object { $_.slot_id -eq $Slot }) | Select-Object -First 1
        $resId = $null
        if ($slotRec) {
            if ($slotRec -is [System.Collections.IDictionary]) { $resId = $slotRec['reservation_id'] }
            elseif ($slotRec.PSObject.Properties['reservation_id']) { $resId = $slotRec.reservation_id }
        }
        Release-GateReservationBestEffort -ReservationId ([string]$resId)
        $state.slots = @($state.slots | Where-Object { $_.slot_id -ne $Slot })
        Write-StateFile -Path $StatePath -State $state
        Write-Output "released"
        exit 0
    }

    if ($Renew) {
        if (-not $Slot) { throw "Missing -Slot" }
        # Re-check the gate on renew: a long lease must not outlive a saturated host.
        # T948 corrective: renew is not an admission; release any reservation the gate
        # may have created when metadata is supplied (best-effort, TTL backstop).
        $renewReservationId = Invoke-DispatchGateCheck -Action 'renew'
        Release-GateReservationBestEffort -ReservationId ([string]$renewReservationId)
        $found = $false
        $newExpiry = [DateTime]::UtcNow.AddSeconds($LeaseSeconds).ToString('o')   # T1158: tz-immune
        foreach ($s in @($state.slots)) {
            if ($s.slot_id -eq $Slot) {
                $s.lease_expires_at = $newExpiry
                $found = $true
            }
        }
        if (-not $found) { throw "slot not found: $Slot" }
        Write-StateFile -Path $StatePath -State $state
        Write-Output "renewed"
        exit 0
    }

    if ($Acquire) {
        if ($Kind -notin @('top-level','child')) { throw "-Kind must be top-level or child" }
        if (-not $Owner) { throw "Missing -Owner" }
        if (-not $TaskId) { throw "Missing -TaskId" }
        # reap expired first
        $state = Reap-Expired $state

        # T1107 (#1083) / D-249: classify this acquire once; any local signal
        # consumes a host-local slot, everything else is remote/untracked.
        $locInfo = Resolve-AgentBudgetLocality -Locality $Locality -RequestedModel $RequestedModel -RequestedProvider $RequestedProvider -ModelLocalityJson $ModelLocalityJson -TaskJson $TaskJson
        $acquireLocality = [string]$locInfo.locality

        # Fail-closed dispatch gate precondition (T446 / #540): refuse new
        # acquisition on HOLD. Exemptions: -DispatchExempt passthrough and the
        # gate's own dispatch-exempt.json policy (D-238 deterministic-test).
        # T948/#875: capture heavy reservation id (if any) so Release can free it.
        $gateReservationId = Invoke-DispatchGateCheck -Action 'acquire'
        $slotPersisted = $false
        try {
            # idempotency: existing active slot same owner/task/kind/parent
            foreach ($s in @($state.slots)) {
                if ($s.owner -eq $Owner -and $s.task_id -eq $TaskId -and $s.kind -eq $Kind) {
                    $parentMatch = $true
                    if ($Kind -eq 'child') {
                        if ($s.parent_slot -ne $ParentSlot) { $parentMatch = $false }
                    }
                    if ($parentMatch) {
                        # T948 corrective: do not leak a reservation on idempotent no-op acquire.
                        Release-GateReservationBestEffort -ReservationId ([string]$gateReservationId)
                        Write-StateFile -Path $StatePath -State $state
                        Write-Output $s.slot_id
                        exit 0
                    }
                }
            }

            # global capacity (explicit positive -MaxTotal overrides for checks only)
            if (@($state.slots).Count -ge $effectiveMaxTotal) {
                # T948 corrective: release reservation before failing capacity.
                Release-GateReservationBestEffort -ReservationId ([string]$gateReservationId)
                Write-StateFile -Path $StatePath -State $state
                Write-Error "capacity exhausted: global active-agent budget ($effectiveMaxTotal) full"
                exit 1
            }

            # T1107 (#1083) / D-249: host-local worker cap (default 2). Remote/unknown
            # acquires never hit this branch; only clearly local dispatches count.
            if ($acquireLocality -eq 'local') {
                $localCount = @($state.slots | Where-Object { ([string](Get-AgentBudgetFieldValue $_ @('locality'))).Trim().ToLowerInvariant() -eq 'local' }).Count
                if ($localCount -ge [int]$state.maxLocal) {
                    # T948 corrective: release reservation before failing the local cap.
                    Release-GateReservationBestEffort -ReservationId ([string]$gateReservationId)
                    Write-StateFile -Path $StatePath -State $state
                    Write-Error "capacity exhausted: local worker cap D-249 (max $($state.maxLocal)) full - remote/light dispatch is not throttled by this cap"
                    exit 1
                }
            }

            # child rules
            $depth = 0
            $parent = $null
            if ($Kind -eq 'child') {
                if (-not $ParentSlot) {
                    Release-GateReservationBestEffort -ReservationId ([string]$gateReservationId)
                    throw "child acquire requires -ParentSlot"
                }
                $parent = @($state.slots | Where-Object { $_.slot_id -eq $ParentSlot }) | Select-Object -First 1
                if (-not $parent) {
                    Release-GateReservationBestEffort -ReservationId ([string]$gateReservationId)
                    throw "parent slot not found or expired: $ParentSlot"
                }
                if ($parent.kind -ne 'top-level') {
                    Release-GateReservationBestEffort -ReservationId ([string]$gateReservationId)
                    throw "child cannot parent: slot $ParentSlot is not top-level"
                }
                $childCount = @($state.slots | Where-Object { $_.kind -eq 'child' -and $_.parent_slot -eq $ParentSlot }).Count
                if ($childCount -ge $state.maxChildrenPerParent) {
                    # T948 corrective: release reservation before failing child-cap.
                    Release-GateReservationBestEffort -ReservationId ([string]$gateReservationId)
                    Write-StateFile -Path $StatePath -State $state
                    Write-Error "capacity exhausted: parent $ParentSlot already has $childCount child(ren) (max $($state.maxChildrenPerParent))"
                    exit 1
                }
                $depth = 1
            }

            $slotId = New-SlotId
            $now = [DateTime]::UtcNow   # T1158: tz-immune UTC
            $expiry = $now.AddSeconds($LeaseSeconds).ToString('o')
            $parentSlotVal = if ($Kind -eq 'child') { $ParentSlot } else { $null }
            $record = [ordered]@{
                slot_id = $slotId
                kind = $Kind
                parent_slot = $parentSlotVal
                depth = $depth
                owner = $Owner
                task_id = $TaskId
                acquired_at = $now.ToString('o')
                lease_expires_at = $expiry
                locality = $acquireLocality
                locality_source = [string]$locInfo.source
            }
            # T948/#875: persist heavy admission reservation id for deterministic release.
            if (-not [string]::IsNullOrWhiteSpace([string]$gateReservationId)) {
                $record['reservation_id'] = [string]$gateReservationId
            }
            $state.slots = @($state.slots) + $record
            Write-StateFile -Path $StatePath -State $state
            $slotPersisted = $true
            Write-Output $slotId
            exit 0
        } catch {
            # T948 corrective: if acquire throws after gate reserved headroom (e.g. state
            # write I/O failure), release reservation best-effort so it is not orphaned
            # until TTL. Double-release is harmless (idempotent/best-effort).
            if (-not $slotPersisted) { Release-GateReservationBestEffort -ReservationId ([string]$gateReservationId) }
            throw
        }
    }

    throw "No operation specified. Use -Acquire/-Release/-Renew/-Status/-Reap/-ReleaseAll."
} finally {
    $lock.Close()
    $lock.Dispose()
}
