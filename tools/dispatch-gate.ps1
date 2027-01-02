#Requires -Version 7.0
<#
.SYNOPSIS
    Host-load-aware dispatch gate for parallel worker launches (D-232 / #386).

.DESCRIPTION
    Parallel agents are allowed (the cap is the board .harness/tasks.json
    maxParallel via the shared resolver / agent-budget.ps1; T1396). What must be
    avoided is firing several heavy child-process trees in the same instant,
    which drives wave-shaped CPU
    spikes (Godot headless 34-38 threads each, pwsh harness trees 15-28 threads,
    opencode serve ~100% of a core).

    Baseline host processes (opencode TUI/serve, shell, Defender, indexer) are
    excluded by PID snapshot so the gate measures WAVE load, not idle baseline.
    Use -CaptureBaseline once at session idle to record the baseline PID set.

    On top of the plain load thresholds, tools/dispatch-throttle.ps1 adds:
      * heavy-child classification (-ChildKind/-EstimateChildCost) so known
        CPU/thread-heavy workloads get a longer stagger and cooldown;
      * a wave cooldown persisted in a machine-local ignored state file, which
        staggers consecutive dispatches even while the host reports GO;
      * burst ramp-up detection: if wave threads/CPU jump between samples, the
        gate recommends HOLD instead of adding another child to the burst.

    Advisory only: exit 2 = HOLD, exit 0 = GO. The gate never kills processes
    and never mutates harness state; the parallel cap is the board maxParallel
    derived via the shared resolver and enforced by agent-budget.ps1.

    Sustained-HOLD escalation (T541 / #695 item 4): when the gate HOLDs for
    30+ minutes and the result shows waveProcessTreesIdle dominating
    (idle trees, 0 active) with CPU below MaxLoadPercent, the orchestrator
    must escalate to the owner via the question tool with the gate's tree
    list (topWave + idle count) instead of silently re-arming drain waiters.
    The standard companion is the atomic drain-waiter pattern: poll the gate,
    on GO run -Dequeue in the same script, verify the ticket left
    tools/dispatch-queue.json, then exit (see tools/dispatch-watcher.md when
    the zero-token watcher is deployed). Pollers pass -IgnorePids $PID so the
    waiting process never pins the threshold it waits on (#695 item 2).

    Deterministic resident-model safeguard (T588 / #785): optional
    -RequestedModel / -RequestedProvider (or env DISPATCH_GATE_REQUESTED_MODEL /
    DISPATCH_GATE_REQUESTED_PROVIDER) run BEFORE and INDEPENDENT of the D-238
    exempt short-circuit. A GPU-local request (llama-local) while ANY model is
    loaded on the resident server, or any request that would change the loaded
    resident model, is a hard BLOCK: exit 3, verdict BLOCK. An unreachable
    resident server fails closed with the same BLOCK. 0 = GO and 2 = HOLD keep
    their meaning. Detect -> refuse -> report only; never stops/restarts the
    resident server and never calls its load/unload API.

    Agent-pin override guard (T1115 / #1098, D-254): optional
    -AgentPinConfigPath / -AgentPinRegistryPath / -AgentPinGuardPath run
    tools/check-agent-model-pins.ps1 BEFORE owner-lease/exempt/turbo admission
    (defaults: <home>/.config/opencode/opencode.json and
    docs/registries/agent-model-pins-allowlist.json). Any non-allow-listed
    agents.*.model pin, malformed config/registry or missing guard is a hard
    BLOCK: exit 3, verdict BLOCK, with remediation. An allow-listed pin on the
    dispatched agent (-Agent) whose model differs from the requested dispatch
    model (-SelectedModel / -RequestedModel) is advisory only (agentPinAdvisory
    in -Json, non-blocking). Read-only: the gate never edits the config.

    Config-driven high-privacy / role-pool enforcement (T1236 / #1366, D-247
    verifier notes D1-D5): enforcement is NOT opt-in per call. The project
    subject to the high-privacy (PII) policy is resolved in this order:
    -Project, then env DISPATCH_GATE_PROJECT, then the current working
    directory (the caller's project context). Any listed project activates
    D-247 admission automatically - callers wire it once via
    DISPATCH_GATE_PROJECT (or by running the gate from the project directory)
    instead of passing -HighPrivacy/-Project per call. A role-pool admission
    (-Role verifier|explorer or -Agent verifier|explorer) with no
    -RequestedModel/-SelectedModel fails closed (exit 3), matching the
    high-privacy no-model rule. Role-pool admission consults the cooldown
    state (-RolePoolCooldownStatePath, default
    orchestration/state/worker-model-cooldown.json) so allowed_candidates
    match tools/worker-model-select.ps1 (selector and gate stay equivalent
    under cooldown/exclusion). high_privacy and role_pool reports are
    included in the GO JSON as well as BLOCK output (observability).

.PARAMETER HighPrivacy / Project
    T1108/T1236: high-privacy (D-247) admission. -HighPrivacy forces the
    policy; -Project names the project (path, name or leaf) to match against
    docs/registries/high-privacy-dispatch.json high_privacy_projects. When
    neither is passed the project is resolved from env DISPATCH_GATE_PROJECT
    and then the current working directory, so enforcement activates by
    project/config rather than per-call flags (T1236/#1366 D2).
    T1393/#1387 (board scope): -Project ALSO scopes the owner-lease/overlap
    check to that project's board (the board being mutated). Precedence for
    board scope: explicit -Project -> -OwnerStatePath -> $env:HARNESS_OWNER_STATE_PATH
    -> cwd .harness/owner.json. Cross-project dispatches MUST pass -Project so
    the gate does not silently evaluate the caller's cwd board.

.PARAMETER Role / RolePoolPath / RolePoolScriptPath / RolePoolCooldownStatePath
    T1108/T1236: role-pool admission for verifier/explorer roles. The gate
    invokes role-model-pool.ps1 and requires the requested model to be an
    allowed candidate; a role dispatch with no -RequestedModel/-SelectedModel
    fails closed (D1). -RolePoolCooldownStatePath (default
    orchestration/state/worker-model-cooldown.json) is forwarded to
    role-model-pool so the gate's allowed_candidates are cooldown-aware,
    matching the selector's role-pool view (D5).

.PARAMETER CaptureBaseline
    Record current process PIDs as host baseline (writes dispatch-baseline.json).

.PARAMETER RefreshBaseline
    Refresh the baseline only when it is missing/stale AND no ACTIVE wave is
    running. T541 / #695 item 3: an idle-dominated wave (every counted tree
    below the CPU-activity floor) does NOT block refresh - the idle trees are
    exactly what a refresh must clear. -Force is the owner-authorized override
    for the residual cases.

.PARAMETER MaxLoadPercent
    CPU load threshold above which dispatch is HOLD (default 75).

.PARAMETER MaxWaveProcs
    Maximum number of NEW heavy process trees tolerated before HOLD (default 6).

.PARAMETER StaggerSec
    Minimum seconds between consecutive dispatches when load is moderate (default 8).

.PARAMETER HoldDelaySec
    A remaining heavy-child cooldown above this many seconds means HOLD instead
    of GO-with-delay (default 30).

.PARAMETER RampWindowSec / RampCpuDelta / RampThreadsDelta
    Burst ramp-up detection: compare the current reading with the latest sample
    inside the window; a thread or CPU delta at/above the threshold recommends HOLD.

.PARAMETER ChildKind
    Child cost classification for the workload about to be dispatched:
    light | standard | harness | serve | godot, or a plain thread count ("38").
    Default standard. Alias: -EstimateChildCost.

.PARAMETER StatePath
    Machine-local, git-ignored throttle state file
    (default tools/dispatch-gate-state.json).

.PARAMETER BaselinePath
    Baseline PID snapshot path (default tools/dispatch-baseline.json).

.PARAMETER MaxBaselineAgeMin
    Baseline older than this is stale and eligible for -RefreshBaseline (default 1440).

.PARAMETER Now
    Injectable UTC clock for tests/replays (default: current UTC time).

.PARAMETER Clock
    Alias for -Now (injectable UTC clock) for deterministic replay.

.PARAMETER SnapshotPath
    Injectable load snapshot JSON for deterministic replay (no CIM reads).
    Schema: cpuPercent,waveThreads,waveProcs,logicalCpus,baselinePids,
    waveProcesses[{ProcessId,Name,ThreadCount,MB}] and the additive memory
    fields pagesInputPerSec,availableMB,totalMB,memoryCompressionMB (old
    snapshots without them behave exactly as before: memory not measured).

.PARAMETER IdleOnly
    For -CaptureBaseline/-RefreshBaseline: require no active wave (waveProcs==0).
    Refresh already enforces this; CaptureBaseline refuses when set and a wave exists.

.PARAMETER NoRecord
    Do not write a sample/lease to the state file (pure status check).

.PARAMETER Json
    Emit machine-readable JSON.

.PARAMETER Wait
    Sleep the recommended stagger delay (bounded to StaggerSec * 2) before returning GO.

.PARAMETER CpuPercent / WaveThreads / WaveProcs / LogicalCpus
    Diagnostic sample overrides: when supplied, the corresponding live probe is
    skipped (used by tools/dispatch-gate-tests.ps1 for hermetic CLI tests).

.PARAMETER PagesInputPerSec / AvailableMB / TotalMB / MemoryCompressionMB
    Memory-pressure sample overrides (T447 / #541): -1 (default) = probe live.
    Live memory probing happens only for a fully live sample (no snapshot and
    none of the CPU/wave/cores overrides), or when a memory value is supplied
    explicitly - an injected sample is treated as complete so replays stay
    deterministic. Thrash signature: low free memory AND (high page-ins OR a
    large Memory Compression working set) -> HOLD regardless of CPU verdict.

.PARAMETER ThrashPageInPerSec / ThrashFreePercent / ThrashFreeMB / ThrashCompressionMB
    Thrash thresholds (defaults 500 page-ins/s, 20% free of total, 4096MB when
    total is unknown, 1024MB compression) - tuned from the 2026-12-23 evidence;
    see the tools/dispatch-throttle.ps1 comment block for the rationale.

.PARAMETER SustainedSamples / SustainedCpuPercent / SustainedWindowSec / MaxThreadsPerCpu
    Sustained-load term (T447 / #541): N consecutive in-window samples at/above
    the sustained CPU threshold (default 3 samples, threshold MaxLoadPercent-10)
    or waveThreads/logicalCpus >= MaxThreadsPerCpu (default 3.5) -> HOLD instead
    of GO at the 75% edge. 0 disables either term.

.PARAMETER IdleSampleSec / IdleCpuFloorPercent / NoIdleFilter
    Idle-tree filter (T541 / #695 item 1): for fully live samples, each wave
    tree is CPU-sampled twice across IdleSampleSec seconds (default 1). A tree
    whose CPU delta is below IdleCpuFloorPercent of one core (default 1%) is
    IDLE and excluded from the wave count: fan-out risk is active threads, not
    idle windows (idle Godot editors, helper stubs). -NoIdleFilter restores the
    legacy count-everything behaviour; IdleSampleSec 0 also disables sampling.
    Injected snapshots/overrides never trigger sampling (replays stay hermetic).

.PARAMETER IgnorePids
    PIDs excluded from BOTH wave buckets (T541 / #695 item 2): the drain-waiter
    and other pollers pass their own PID so the waiting process never pins the
    threshold it waits on (self-referential deadlock). The gate's own process
    ($PID) is always excluded automatically. The environment variable
    DISPATCH_GATE_IGNORE_PIDS (comma/semicolon/whitespace-separated PIDs) is
    merged in as well - the backward-compatible channel for callers that cannot
    pass parameters (pre-T541 gate copies ignore it).

.PARAMETER Force
    Owner-authorized baseline refresh override (T541 / #695 item 3): with
    -RefreshBaseline, refresh even when a non-idle wave is active. Only use
    when the owner has confirmed the active trees are expected.

.PARAMETER RequestedModel / RequestedProvider
    T588 (#785): requested dispatch model/provider for resident-model conflict
    checking (env fallbacks DISPATCH_GATE_REQUESTED_MODEL /
    DISPATCH_GATE_REQUESTED_PROVIDER). Empty (default) = no residency check, so
    existing callers keep their exact behaviour.

.PARAMETER BasaltUrl / BasaltKeyFile / BasaltModelsFixturePath / ResidencyTimeoutSec
    T588 (#785): read-only resident server probe configuration. Defaults match
    the local Basalt-Ada endpoint and key file; the fixture path is for hermetic
    tests (no network).

.PARAMETER RemoteWave / RemoteWaveMaxWaveProcs
    T1176: deterministic admission for remote/vercel-routed lightweight waves.
    -RemoteWave declares the wave is remote-routed lightweight work. It is
    APPLIED only when no local/GPU/heavy signal is present (task weight not
    heavy/local, no -LocalModel/-GpuLocal/-ResidentConflict, no heavy child
    kind) and there is remote-routing evidence (light task weight, or a remote
    provider/category/locality in the model locality metadata) - otherwise it
    is INERT and the legacy host-load safety applies unchanged. When applied,
    the fast-preset limits take effect for parameters the caller did not bind
    (MaxLoadPercent 95, MaxWaveProcs RemoteWaveMaxWaveProcs or the board
    maxParallel when RemoteWaveMaxWaveProcs is 0, StaggerSec 2,
    HoldDelaySec 8, RampWindowSec 45, RampCpuDelta 25, RampThreadsDelta 40) and
    the wave is evaluated with the light-class path (wave-procs/ratio/sustained/
    ramp/cooldown HOLDs ignored; memory-thrash, extreme-CPU >= 95% and free-RAM
    floor backstops stay armed). JSON reports remoteWave / remoteWaveApplied /
    remoteWaveReason and the effective thresholds.
#>
[CmdletBinding()]
param(
    [switch]$CaptureBaseline,
    [switch]$RefreshBaseline,
    [int]$MaxLoadPercent = 75,
    [int]$MaxWaveProcs = 6,
    [int]$StaggerSec = 8,
    [int]$HoldDelaySec = 30,
    [int]$RampWindowSec = 30,
    [int]$RampCpuDelta = 15,
    [int]$RampThreadsDelta = 20,
    [Alias('EstimateChildCost')]
    [string[]]$ChildKind = @(),
    [string]$StatePath,
    [string]$BaselinePath,
    [int]$MaxBaselineAgeMin = 1440,
    [string]$Now,
    [string]$Clock,
    [string]$SnapshotPath,
    [switch]$IdleOnly,
    [switch]$NoRecord,
    [switch]$Json,
    [switch]$Wait,
    [switch]$Lightweight,
    [switch]$DispatchExempt,
    [int]$CpuPercent = -1,
    [int]$WaveThreads = -1,
    [int]$WaveProcs = -1,
    [int]$LogicalCpus = -1,
    # ---- memory pressure (T447 / #541): -1 = probe live ----
    [int]$PagesInputPerSec = -1,
    [int]$AvailableMB = -1,
    [int]$TotalMB = -1,
    [int]$MemoryCompressionMB = -1,
    [int]$ThrashPageInPerSec = 500,
    [int]$ThrashFreePercent = 20,
    [int]$ThrashFreeMB = 4096,
    [int]$ThrashCompressionMB = 1024,
    [int]$ThrashHoldDelaySec = 30,
    # ---- sustained load (T447 / #541) ----
    [int]$SustainedSamples = 3,
    [int]$SustainedCpuPercent = -1,
    [int]$SustainedWindowSec = 120,
    [double]$MaxThreadsPerCpu = 3.5,
    [int]$SustainedHoldDelaySec = 20,
    [int]$RatioHoldDelaySec = 20,
    # ---- fast telemetry / cache (T005 / #634, T006) ----
    [int]$TelemetryCacheTtlSec = 15,
    [string]$TelemetryCachePath = '',
    # ---- dispatch queue (T366 / #453) ----
    [switch]$Enqueue,
    [switch]$Dequeue,
    [switch]$NextQueued,
    [switch]$QueueStatus,
    [string]$CancelTicket = '',
    [string]$Ticket = '',
    [int]$Priority = 0,
    [int]$MaxQueue = 100,
    [string]$QueuePath = '',
    [string]$BriefHash = '',
    [string]$TurboPolicyPath = '',
    # T500 (#645): owner-lease conflict guard (fail closed on cross-session conflict).
    # T569 (#748): -SessionID defaults to $env:OPENCODE_SESSION_ID so the caller's
    # session identity is compared against the lease without an explicit flag.
    [string]$SessionID = $(if ($env:OPENCODE_SESSION_ID) { [string]$env:OPENCODE_SESSION_ID } else { '' }),
    [string]$OwnerStatePath = '',
    [int]$OwnerTtlMinutes = 3, # T1208 (#1208): engine idle-TTL default (3 min since last harness write)
    # T501 (#646): read-only default-model drift guard (non-blocking WARN).
    [string]$ModelDriftGuardPath = '',
    [string]$ModelDriftConfigPath = '',
    # T1115 (#1098): agent-pin override guard (D-254) - fail-closed BLOCK (exit 3)
    # while any non-allow-listed agents.*.model pin exists; advisory WARN when
    # the dispatched agent's allow-listed pin differs from the requested model.
    [string]$AgentPinGuardPath = '',
    [string]$AgentPinConfigPath = '',
    [string]$AgentPinRegistryPath = '',
    # ---- T541 / #695: sustained-HOLD pathology fixes ----
    [int]$IdleSampleSec = 1,
    [int]$IdleCpuFloorPercent = 1,
    [switch]$NoIdleFilter,
    [int[]]$IgnorePids = @(),
    [switch]$Force,
    # ---- T588 / #785: deterministic resident-model safeguard (hard BLOCK, exit 3) ----
    [string]$RequestedModel = '',
    [string]$RequestedProvider = '',
    [string]$BasaltUrl = '',
    [string]$BasaltKeyFile = '',
    [string]$BasaltModelsFixturePath = '',
    [int]$ResidencyTimeoutSec = 5,
    # ---- T947 / #874: class-aware dispatch admission + heavy reservations ----
    # Task metadata + model locality feed Get-DispatchTaskWeight (absent/unknown
    # fails closed to 'standard', never light). Heavy reservations are atomic in
    # the gate state file with a TTL; release with -ReleaseReservation <id>.
    [string]$TaskJson = '',
    [string]$ModelLocalityJson = '',
    [string]$Agent = '',
    [string]$TaskKind = '',
    [string[]]$Verify = @(),
    [string[]]$Files = @(),
    [string]$ResourceClass = '',
    [string]$SelectedModel = '',
    [string]$SelectedCategory = '',
    [string]$ModelProvider = '',
    [string]$Locality = '',
    [switch]$LocalModel,
    [switch]$GpuLocal,
    [switch]$ResidentConflict,
    [string]$ReservationId = '',
    [string]$ReleaseReservation = '',
    [int]$ReservationTtlSec = 300,
    [int]$HeavyReserveRamMB = 2048,
    [double]$HeavyThreadFactor = 2.0,
    [double]$HeavyThreadHardFactor = 3.5,
    [int]$LightExtremeCpuPercent = 95,
    [int]$LightSafetyFreeMB = 1024,
    [double]$LightSafetyFreePercent = 5,
    [int]$LightStaggerSec = 1,
    [int]$LockTimeoutMs = 5000,
    # ---- T1176: remote/vercel-routed lightweight wave (fast-preset eligible) ----
    # Declares the wave being dispatched is remote/vercel-routed lightweight work:
    # when the task metadata/locality agree (no heavy/local signal and either a
    # light task weight or remote-routing evidence) the gate evaluates the wave
    # with the tools/dispatch-gate-fast.ps1 preset values and the light-class
    # path, so a full remote-wave fan-out is not capped below the board
    # maxParallel (shared resolver; T1396). Local-heavy work keeps the full
    # legacy host-load safety (-RemoteWave stays inert).
    [switch]$RemoteWave,
    [int]$RemoteWaveMaxWaveProcs = 0, # 0 = derive from board maxParallel via the shared resolver
    # ---- T1108 / #1084: high-privacy (D-247) + role-pool admission (hard BLOCK, exit 3) ----
    [switch]$HighPrivacy,
    [string]$Project = '',
    [string]$HighPrivacyPolicyPath = '',
    [string]$Role = '',
    [string]$RolePoolPath = '',
    [string]$RolePoolScriptPath = '',
    # ---- T1236 / #1366 (D5): cooldown state consulted for role-pool admission ----
    # Forwarded to role-model-pool.ps1 so the gate's allowed_candidates match the
    # selector's cooldown-aware view (default: orchestration/state/worker-model-cooldown.json).
    [string]$RolePoolCooldownStatePath = ''
)
$ErrorActionPreference = 'Stop'
# T1396 (#1408): the concurrency cap is the board .harness/tasks.json maxParallel.
# Load the ONE shared resolver from the module tree (or the same directory when
# deployed as a flat tools/ mirror). Required: fail closed when it is missing.
$gateResolverCandidates = @(
    (Join-Path $PSScriptRoot 'board-max-parallel.ps1'),
    (Join-Path $PSScriptRoot '..\modules\factory-tools\tools\board-max-parallel.ps1')
)
$gateResolverPath = ''
foreach ($cand in $gateResolverCandidates) {
    if (Test-Path -LiteralPath $cand -PathType Leaf) { $gateResolverPath = $cand; break }
}
if (-not $gateResolverPath) { throw "dispatch-gate: required shared resolver not found: $($gateResolverCandidates -join '; ')" }
. $gateResolverPath
# T1192/D7 (#1208): clamp the idle-TTL window to >= 1 minute (the engine clamps
# identically) and warn on sub-1 input - a zero/negative window would make every
# holder look instantly stale.
if ([int]$OwnerTtlMinutes -lt 1) {
    Write-Warning "OwnerTtlMinutes=$OwnerTtlMinutes is invalid; clamped to 1 minute."
    $OwnerTtlMinutes = 1
}
# T947 / #874: reservation release mode runs first (before residency/owner/
# exempt/turbo guards and host probing): a caller or agent-budget slot release
# must always be able to free its heavy reservation. Atomic (lock + TTL).
if (-not [string]::IsNullOrWhiteSpace($ReleaseReservation)) {
    $relThrottlePath = Join-Path $PSScriptRoot 'dispatch-throttle.ps1'
    if (-not (Test-Path -LiteralPath $relThrottlePath)) { Write-Error "dispatch throttle helper not found: $relThrottlePath"; exit 2 }
    . $relThrottlePath
    $relStatePath = $StatePath
    if (-not $relStatePath) { $relStatePath = Join-Path $PSScriptRoot 'dispatch-gate-state.json' }
    $relClock = $Clock
    if (-not $relClock) { $relClock = $Now }
    $relResult = $null
    $relError = ''
    try { $relResult = Release-DispatchReservation -Path $relStatePath -Id $ReleaseReservation -Now $relClock -LockTimeoutMs $LockTimeoutMs }
    catch { $relError = $_.Exception.Message }
    if ($relError) {
        if ($Json) { [ordered]@{ verdict = 'HOLD'; released = $false; reservationId = $ReleaseReservation; reason = "reservation release failed: $relError"; statePath = $relStatePath } | ConvertTo-Json -Depth 4 }
        else { "[HOLD] reservation release failed: $relError" }
        exit 2
    }
    if ($Json) {
        [ordered]@{
            verdict              = 'OK'
            released             = [bool]$relResult.Released
            reservationId        = $ReleaseReservation
            removed              = [int]$relResult.Removed
            activeReservations   = [int]$relResult.ActiveReservations
            activeHeavyThreads   = [int]$relResult.ActiveHeavyThreads
            statePath            = $relStatePath
        } | ConvertTo-Json -Depth 5
    }
    else { "[OK] released=$($relResult.Released) reservation=$ReleaseReservation active=$($relResult.ActiveReservations) threads=$($relResult.ActiveHeavyThreads)" }
    exit 0
}
# T501 (#646): pre-dispatch deterministic READ-ONLY drift check for the
# OpenCode default model. Non-blocking WARN only: the guard never writes, and
# any guard/parse/host error fails OPEN so this check cannot turn dispatch-gate
# into exit 2. Injectable paths keep hermetic tests independent of live config.
$script:modelDriftWarn = ''
$modelDriftGuardResolved = $ModelDriftGuardPath
if ([string]::IsNullOrWhiteSpace($modelDriftGuardResolved)) {
    $modelDriftGuardResolved = Join-Path $PSScriptRoot 'model-drift-guard.ps1'
}
$modelDriftConfigResolved = $ModelDriftConfigPath
if ([string]::IsNullOrWhiteSpace($modelDriftConfigResolved)) {
    $driftHome = $HOME
    if ([string]::IsNullOrEmpty($driftHome)) { $driftHome = [Environment]::GetFolderPath('UserProfile') }
    $modelDriftConfigResolved = Join-Path $driftHome '.config/opencode/opencode.json'
}
if (Test-Path -LiteralPath $modelDriftGuardResolved -PathType Leaf) {
    try {
        $guardExe = (Get-Process -Id $PID).Path
        if ([string]::IsNullOrWhiteSpace($guardExe)) { throw 'powershell host executable unavailable' }
        # PS5.1 + $ErrorActionPreference='Stop' turns native stderr into a
        # terminating NativeCommandError; scope to Continue around the call.
        $guardEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $guardOut = & $guardExe -NoProfile -ExecutionPolicy Bypass -File $modelDriftGuardResolved `
                -ConfigPath $modelDriftConfigResolved -Json 2>$null | Out-String
        }
        finally { $ErrorActionPreference = $guardEap }
        $guardResult = $guardOut | ConvertFrom-Json -ErrorAction Stop
        if ($guardResult.verdict -eq 'FAIL') {
            $script:modelDriftWarn = "MODEL-DRIFT-WARN: $($guardResult.reason) - recover with skills/local-remote-toggle/toggle-local-remote.ps1 -Mode Remote"
        }
    }
    catch { $script:modelDriftWarn = '' }
}
function Write-ModelDriftWarn {
    if (-not [string]::IsNullOrEmpty($script:modelDriftWarn)) {
        if ($Json) { [Console]::Error.WriteLine("[WARN] $script:modelDriftWarn") }
        else { Write-Host "[WARN] $script:modelDriftWarn" -ForegroundColor Yellow }
    }
}
# T1115 (#1098): advisory for an allow-listed agent pin that differs from the
# requested dispatch model (non-blocking; the pin silently wins at runtime).
$script:agentPinAdvisory = ''
function Write-AgentPinAdvisory {
    if (-not [string]::IsNullOrEmpty($script:agentPinAdvisory)) {
        if ($Json) { [Console]::Error.WriteLine("[WARN] $script:agentPinAdvisory") }
        else { Write-Host "[WARN] $script:agentPinAdvisory" -ForegroundColor Yellow }
    }
}
# T1236 (#1366 D4): shift-left ZDR expiry advisory (non-blocking; stale registry
# entries fail closed at dispatch time - this surfaces them the moment the
# registry loads so they can be re-verified/renewed before any dispatch blocks).
$script:highPrivacyZdrWarn = ''

function Import-DispatchHighPrivacyHelper {
    # T1108 (#1084): load the high-privacy policy helper WITHOUT clobbering this
    # script's parameters (dot-source inside a function = local scope), then
    # lift the helper functions into script scope.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    . $Path
    foreach ($fn in @('Get-HighPrivacyPolicy', 'Get-HighPrivacyBaseModelId', 'ConvertTo-HighPrivacyUtc', 'Get-HighPrivacyProjectEntry', 'Test-HighPrivacyProject', 'Get-HighPrivacyModelVerdict')) {
        $cmd = Get-Command -Name $fn -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.CommandType -eq 'Function') {
            Set-Item -LiteralPath "function:script:$fn" -Value $cmd.ScriptBlock
        }
    }
    return ($null -ne (Get-Command Get-HighPrivacyModelVerdict -ErrorAction SilentlyContinue))
}
# =========================================================================
# T588 (#785): deterministic resident-model safeguard (hard BLOCK, exit 3).
# Runs BEFORE and INDEPENDENT of the D-238 exempt short-circuit: this is a
# safety invariant, not a host-load throttle. Detect -> refuse -> report only:
# never terminates/restarts a resident server and never calls a load/unload
# API. Exit 3 = BLOCK (0 = GO / 2 = HOLD keep their existing meaning).
# Requested model/provider come from -RequestedModel/-RequestedProvider or the
# env fallbacks DISPATCH_GATE_REQUESTED_MODEL / DISPATCH_GATE_REQUESTED_PROVIDER.
# =========================================================================
$residencyModel = $RequestedModel
if ([string]::IsNullOrWhiteSpace($residencyModel) -and -not [string]::IsNullOrWhiteSpace($env:DISPATCH_GATE_REQUESTED_MODEL)) {
    $residencyModel = [string]$env:DISPATCH_GATE_REQUESTED_MODEL
}
$residencyProvider = $RequestedProvider
if ([string]::IsNullOrWhiteSpace($residencyProvider) -and -not [string]::IsNullOrWhiteSpace($env:DISPATCH_GATE_REQUESTED_PROVIDER)) {
    $residencyProvider = [string]$env:DISPATCH_GATE_REQUESTED_PROVIDER
}
if ($null -eq $residencyModel) { $residencyModel = '' }
if ($null -eq $residencyProvider) { $residencyProvider = '' }
$residencyModel = $residencyModel.Trim()
$residencyProvider = $residencyProvider.Trim()

# T932 (#859): fail-closed validation of the requested model string.
if (-not [string]::IsNullOrWhiteSpace($residencyModel)) {
    $dmsScript = Join-Path $PSScriptRoot 'dispatch-model-string.ps1'
    if (Test-Path -LiteralPath $dmsScript) {
        $dmsRaw = & $dmsScript -Model $residencyModel -Json 2>&1 | Out-String
        $dmsCode = $LASTEXITCODE
        $dmsObj = $null
        try { $dmsObj = $dmsRaw | ConvertFrom-Json } catch { $dmsObj = $null }
        if ($dmsCode -ne 0 -or $null -eq $dmsObj -or -not [bool]$dmsObj.valid) {
            $dmsReason = if ($null -ne $dmsObj -and $dmsObj.reason) { [string]$dmsObj.reason } else { 'invalid model string' }
            Write-Error "dispatch-gate: invalid -RequestedModel '$residencyModel': $dmsReason"
            exit 1
        }
        $residencyModel = [string]$dmsObj.normalized
    }
}

function Test-DispatchOccupiedStatus {
    # T588/T900 (#785): one occupied-status set across guard, dispatch-gate and
    # selector. A model in any of these states holds/claims GPU residency.
    param([string]$StatusValue)
    if ([string]::IsNullOrWhiteSpace($StatusValue)) { return $false }
    $v = $StatusValue.Trim().ToLowerInvariant()
    return (@('loaded', 'loading', 'active', 'resident', 'running') -contains $v)
}

function Get-DispatchResidencyTarget {
    # Classify the requested model/provider for residency conflicts:
    #   none            - not GPU-local and not a resident-server model (no check)
    #   gpu-local       - GPU-spawning local provider/model (e.g. llama-local)
    #   resident-server - a model served by the resident server; only conflicts
    #                     when it differs from the currently loaded one
    # T588/T900 F4: any id/provider TOKEN equal to (or containing) a known
    # GPU-local provider name or bare llama-server model name is GPU-local
    # regardless of prefix segmentation (e.g. 'local/llama-local/qwen3.5-4b'
    # and bare 'llama-local' are both blocked).
    param([string]$Model, [string]$Provider)
    $base = ($Model -replace '#[^#]*$', '').Trim()
    $prov = $Provider.Trim()
    $leaf = $base
    if ($base -and ($base -match '^([^/]+)/(.+)$')) {
        if (-not $prov) { $prov = $Matches[1] }
        $leaf = $Matches[2]
    }
    $tokens = New-Object System.Collections.Generic.List[string]
    foreach ($src in @($Provider, $base)) {
        if ([string]::IsNullOrWhiteSpace($src)) { continue }
        foreach ($tok in ($src -split '[/\\|#,\s]+')) {
            if (-not [string]::IsNullOrWhiteSpace($tok)) { $tokens.Add($tok.Trim().ToLowerInvariant()) }
        }
    }
    $isGpuLocalToken = $false
    foreach ($tok in $tokens) {
        if (($tok -eq 'llama-local') -or ($tok -like '*llama-local*') -or
            ($tok -eq 'qwen3.5-4b') -or ($tok -eq 'qwen3.5-9b')) {
            $isGpuLocalToken = $true
        }
    }
    $kind = 'none'
    if ($isGpuLocalToken) {
        $kind = 'gpu-local'
    } elseif (($prov -ieq 'basalt') -or ($base -match '^basalt/')) {
        $kind = 'resident-server'
    }
    $full = if ($base -and $prov -and ($base -notmatch '/')) { "$prov/$base" } elseif ($base) { $base } else { $prov }
    return @{ Kind = $kind; Provider = $prov; Model = $base; Leaf = $leaf; Full = $full }
}

function Get-DispatchBasaltResidency {
    # Read-only GET <BasaltUrl>/v1/models using the Bearer key file. Returns
    # Ok=false on ANY probe/parse failure (caller fails closed).
    param([string]$Url, [string]$KeyFile, [string]$FixturePath, [int]$TimeoutSec)
    $result = @{ Ok = $false; Loaded = @(); All = @(); Error = '' }
    $raw = $null
    if (-not [string]::IsNullOrWhiteSpace($FixturePath)) {
        try {
            if (-not (Test-Path -LiteralPath $FixturePath -PathType Leaf)) { throw "models fixture not found: $FixturePath" }
            $raw = Get-Content -LiteralPath $FixturePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        } catch {
            $result.Error = "$($_.Exception.Message)"
            return $result
        }
    } else {
        if ([string]::IsNullOrWhiteSpace($Url)) { $Url = 'http://127.0.0.1:8080' }
        if ([string]::IsNullOrWhiteSpace($KeyFile)) {
            $localApp = $env:LOCALAPPDATA
            if ([string]::IsNullOrWhiteSpace($localApp)) { $localApp = [Environment]::GetFolderPath('LocalApplicationData') }
            $KeyFile = Join-Path $localApp 'Basalt-Ada\api-key.txt'
        }
        if (-not (Test-Path -LiteralPath $KeyFile -PathType Leaf)) {
            $result.Error = "api key file missing: $KeyFile"
            return $result
        }
        try {
            $key = ([System.IO.File]::ReadAllText($KeyFile)).Trim()
            if ([string]::IsNullOrWhiteSpace($key)) { throw 'api key file is empty' }
            $raw = Invoke-RestMethod -Method GET -Uri "$($Url.TrimEnd('/'))/v1/models" -Headers @{ Authorization = "Bearer $key" } -TimeoutSec $TimeoutSec -UseBasicParsing -ErrorAction Stop
        } catch {
            $result.Error = "$($_.Exception.Message)"
            return $result
        }
    }
    try {
        if ($null -eq $raw) { throw 'empty /v1/models response' }
        $all = New-Object System.Collections.Generic.List[string]
        $loaded = New-Object System.Collections.Generic.List[string]
        foreach ($listName in @('data', 'models')) {
            $listProp = $raw.PSObject.Properties[$listName]
            if ($null -eq $listProp -or $null -eq $listProp.Value) { continue }
            foreach ($entry in @($listProp.Value)) {
                if ($null -eq $entry) { continue }
                $id = ''
                try { $id = [string]$entry.id } catch { $id = '' }
                if ([string]::IsNullOrWhiteSpace($id)) { continue }
                if (-not $all.Contains($id)) { $all.Add($id) }
                $statusVal = ''
                try { $statusVal = [string]$entry.status.value } catch { $statusVal = '' }
                if (Test-DispatchOccupiedStatus $statusVal) {
                    if (-not $loaded.Contains($id)) { $loaded.Add($id) }
                }
            }
        }
        $result.Ok = $true
        $result.All = @($all.ToArray())
        $result.Loaded = @($loaded.ToArray())
    } catch {
        $result.Ok = $false
        $result.Error = "malformed /v1/models response: $($_.Exception.Message)"
    }
    return $result
}

$residencyTarget = Get-DispatchResidencyTarget -Model $residencyModel -Provider $residencyProvider
if ($residencyTarget.Kind -ne 'none') {
    $residencyProbe = Get-DispatchBasaltResidency -Url $BasaltUrl -KeyFile $BasaltKeyFile -FixturePath $BasaltModelsFixturePath -TimeoutSec $ResidencyTimeoutSec
    $residencyBlockReason = ''
    $loadedIds = @($residencyProbe.Loaded)
    if (-not $residencyProbe.Ok) {
        $residencyBlockReason = "resident-model conflict: basalt unreachable; cannot verify residency ($($residencyProbe.Error))"
    } elseif ($residencyTarget.Kind -eq 'gpu-local') {
        if ($loadedIds.Count -gt 0) {
            $residentId = [string]$loadedIds[0]
            $residencyBlockReason = "resident-model conflict: Basalt '$residentId' is loaded on :8080; one-model-resident invariant; requested '$($residencyTarget.Full)' is a GPU-local model"
        }
    } else {
        if ($loadedIds.Count -gt 0) {
            $matchesLoaded = $false
            foreach ($rid in $loadedIds) {
                if (($rid -ieq $residencyTarget.Leaf) -or ($rid -ieq $residencyTarget.Model)) { $matchesLoaded = $true }
            }
            if (-not $matchesLoaded) {
                $residentId = [string]$loadedIds[0]
                $residencyBlockReason = "resident-model conflict: Basalt '$residentId' is loaded on :8080; one-model-resident invariant; requested '$($residencyTarget.Full)' would change the loaded resident model"
            }
        }
    }
    if ($residencyBlockReason -ne '') {
        if ($Json) {
            [ordered]@{
                verdict             = 'BLOCK'
                recommendedDelaySec = 0
                reason              = $residencyBlockReason
                requestedModel      = $residencyTarget.Full
                requestedProvider   = $residencyTarget.Provider
                residentModels      = @($loadedIds)
                residency           = [ordered]@{
                    checked = [bool]$residencyProbe.Ok
                    loaded  = @($loadedIds)
                    models  = @($residencyProbe.All)
                    error   = $residencyProbe.Error
                }
                cpuPercent          = 0
                waveThreads         = 0
                waveProcessTrees    = 0
                logicalCpus         = 0
                baselinePids        = @()
                waveProcesses       = @()
                cooldownRemainingSec = 0
                taskAgnostic        = $false
                modelDriftWarn      = $script:modelDriftWarn
            } | ConvertTo-Json -Depth 6
        } else {
            "[BLOCK] $residencyBlockReason"
        }
        Write-ModelDriftWarn
        Write-AgentPinAdvisory
        exit 3
    }
}

# =========================================================================
# T1115 (#1098): agent-pin override guard (D-254). opencode.json per-agent
# `model` pins silently override dispatch-time model selection. Runs BEFORE
# owner-lease/exempt/turbo short-circuits: a non-allow-listed pin is a hard
# BLOCK (exit 3, fail closed) with remediation; an allow-listed pin on the
# dispatched agent (-Agent) that differs from the requested dispatch model
# (-SelectedModel / -RequestedModel) is an advisory WARN only (non-blocking).
# Read-only: the gate never edits the config; remediation is -Fix.
# =========================================================================
$agentPinGuardResolved = $AgentPinGuardPath
if ([string]::IsNullOrWhiteSpace($agentPinGuardResolved)) {
    $agentPinGuardResolved = Join-Path $PSScriptRoot 'check-agent-model-pins.ps1'
}
$agentPinConfigExplicit = -not [string]::IsNullOrWhiteSpace($AgentPinConfigPath)
$agentPinConfigResolved = $AgentPinConfigPath
if (-not $agentPinConfigExplicit) {
    $pinHome = $HOME
    if ([string]::IsNullOrEmpty($pinHome)) { $pinHome = [Environment]::GetFolderPath('UserProfile') }
    $agentPinConfigResolved = Join-Path $pinHome '.config/opencode/opencode.json'
}
# The guard treats an explicitly supplied config path that does not exist as a
# caller error (fail closed), but a missing DEFAULT config means "no agents =>
# no pins => PASS". Pass -ConfigPath only when the caller supplied it, or when
# the default config actually exists; otherwise let the guard resolve its own
# default so a machine without opencode.json is not blocked.
$agentPinConfigPassArg = $agentPinConfigExplicit -or (Test-Path -LiteralPath $agentPinConfigResolved -PathType Leaf)
$agentPinRegistryResolved = $AgentPinRegistryPath
if ([string]::IsNullOrWhiteSpace($agentPinRegistryResolved)) {
    $agentPinRegistryResolved = Join-Path (Split-Path -Parent $PSScriptRoot) 'docs/registries/agent-model-pins-allowlist.json'
}
$agentPinBlockReason = ''
$agentPinResult = $null
$agentPinRemediation = 'Remediation: run tools/check-agent-model-pins.ps1 -Fix (removes offending pins after a timestamped backup) or obtain owner approval and add the entry to docs/registries/agent-model-pins-allowlist.json'
if (-not (Test-Path -LiteralPath $agentPinGuardResolved -PathType Leaf)) {
    $agentPinBlockReason = "agent-pin override guard missing: $agentPinGuardResolved (fail closed)"
}
else {
    try {
        $pinGuardExe = (Get-Process -Id $PID).Path
        if ([string]::IsNullOrWhiteSpace($pinGuardExe)) { throw 'powershell host executable unavailable' }
        $pinGuardEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $pinGuardArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $agentPinGuardResolved)
            if ($agentPinConfigPassArg) { $pinGuardArgs += @('-ConfigPath', $agentPinConfigResolved) }
            $pinGuardArgs += @('-RegistryPath', $agentPinRegistryResolved, '-Json')
            $pinGuardOut = & $pinGuardExe @pinGuardArgs 2>$null | Out-String
            $pinGuardCode = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = $pinGuardEap }
        try { $agentPinResult = $pinGuardOut | ConvertFrom-Json -ErrorAction Stop } catch { $agentPinResult = $null }
        if ($pinGuardCode -ne 0) {
            $pinReason = if ($null -ne $agentPinResult -and $agentPinResult.reason) { [string]$agentPinResult.reason } else { "guard exit $pinGuardCode" }
            if ($pinReason -match 'remediation') { $agentPinBlockReason = "AGENT-PIN-OVERRIDE: $pinReason" }
            else { $agentPinBlockReason = "AGENT-PIN-OVERRIDE: $pinReason. $agentPinRemediation" }
        }
        elseif ($null -eq $agentPinResult -or [string]$agentPinResult.verdict -ne 'PASS') {
            $agentPinBlockReason = 'AGENT-PIN-OVERRIDE: agent-pin guard output unreadable or inconclusive (fail closed)'
        }
    }
    catch {
        $agentPinBlockReason = "AGENT-PIN-OVERRIDE: agent-pin guard error: $($_.Exception.Message) (fail closed)"
    }
}
if ($agentPinBlockReason -eq '' -and $null -ne $agentPinResult) {
    # Advisory (non-blocking): dispatched agent type carries an allow-listed pin
    # whose model differs from the requested dispatch model. The pin silently
    # wins at runtime, so surface it before dispatch.
    $dispatchAgentName = ''
    if ($Agent) { $dispatchAgentName = $Agent.Trim() }
    $requestedDispatchModel = ''
    if ($SelectedModel) { $requestedDispatchModel = $SelectedModel.Trim() }
    elseif ($residencyModel) { $requestedDispatchModel = $residencyModel.Trim() }
    if ($dispatchAgentName -ne '' -and $requestedDispatchModel -ne '') {
        $agentPinForAgent = $null
        foreach ($pinEntry in @($agentPinResult.pins)) {
            if ($null -eq $pinEntry) { continue }
            if (([string]$pinEntry.agent) -ieq $dispatchAgentName -and [bool]$pinEntry.allowListed) {
                $agentPinForAgent = [string]$pinEntry.model
                break
            }
        }
        if ($null -ne $agentPinForAgent -and ($agentPinForAgent -ine $requestedDispatchModel)) {
            $script:agentPinAdvisory = "AGENT-PIN-ADVISORY: dispatched agent '$dispatchAgentName' is pinned to '$agentPinForAgent' (owner-approved allow-listed pin); requested dispatch model '$requestedDispatchModel' differs - the pin overrides dispatch-time model selection"
        }
    }
}
if ($agentPinBlockReason -ne '') {
    if ($Json) {
        [ordered]@{
            verdict             = 'BLOCK'
            recommendedDelaySec = 0
            reason              = $agentPinBlockReason
            agentPinStatus      = 'BLOCK'
            agentPinAdvisory    = $script:agentPinAdvisory
            agentPinGuard       = $agentPinGuardResolved
            agentPinConfig      = $agentPinConfigResolved
            agentPinRegistry    = $agentPinRegistryResolved
            cpuPercent          = 0
            waveThreads         = 0
            waveProcessTrees    = 0
            logicalCpus         = 0
            baselinePids        = @()
            waveProcesses       = @()
            cooldownRemainingSec = 0
            taskAgnostic        = $false
            modelDriftWarn      = $script:modelDriftWarn
        } | ConvertTo-Json -Depth 6
    }
    else {
        "[BLOCK] $agentPinBlockReason"
    }
    Write-ModelDriftWarn
    Write-AgentPinAdvisory
    exit 3
}

# T1108 (#1084): high-privacy (D-247) + role-pool admission (hard BLOCK, exit 3).
# Runs BEFORE the D-238 exempt short-circuit and the owner-lease guard: policy
# compliance is a safety invariant, never bypassed by exempt/turbo. Fail closed
# on a missing/unreadable policy, a high-privacy request with no model, an
# expired or non-ZDR model, or a role-pool error/exhaustion/non-member.
# T1236 (#1366 D2): enforcement is config-driven, not opt-in per call - the
# project subject is resolved from -Project, then env DISPATCH_GATE_PROJECT,
# then the current working directory, so a listed project activates D-247
# admission without any caller flag.
# =========================================================================
$hpGateNowRaw = $Clock
if ([string]::IsNullOrWhiteSpace($hpGateNowRaw)) { $hpGateNowRaw = $Now }
$hpGateInstant = [DateTimeOffset]::UtcNow
$hpGateNowError = ''
if (-not [string]::IsNullOrWhiteSpace($hpGateNowRaw)) {
    try {
        $hpGateInstant = [DateTimeOffset]::Parse([string]$hpGateNowRaw, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal).ToUniversalTime()
    } catch {
        $hpGateNowError = "unparseable -Now/-Clock '$hpGateNowRaw' for high-privacy expiry check (fail closed)"
    }
}
$hpGatePolicyPath = $HighPrivacyPolicyPath
if ([string]::IsNullOrWhiteSpace($hpGatePolicyPath)) { $hpGatePolicyPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'docs\registries\high-privacy-dispatch.json' }
# T1236 (#1366 D2): project resolution order - explicit parameter, then the
# DISPATCH_GATE_PROJECT env wiring channel, then the caller's working directory.
$hpGateProjectInput = $Project
$hpGateProjectSource = 'param'
if ([string]::IsNullOrWhiteSpace($hpGateProjectInput)) {
    $hpGateProjectInput = [string]$env:DISPATCH_GATE_PROJECT
    $hpGateProjectSource = 'env'
}
if ([string]::IsNullOrWhiteSpace($hpGateProjectInput)) {
    $hpGateProjectInput = (Get-Location).Path
    $hpGateProjectSource = 'cwd'
}
$hpGatePolicy = $null
$hpGateError = ''
$hpGateProjectListed = $null
$hpGateActive = $false
$hpGateReport = [ordered]@{ active = $false; project = $hpGateProjectInput; project_source = $hpGateProjectSource; project_listed = $null; policy_path = $hpGatePolicyPath; checked_at = $hpGateInstant.ToUniversalTime().ToString('o'); error = $null; verdicts = @() }
if ($HighPrivacy -or -not [string]::IsNullOrWhiteSpace($hpGateProjectInput)) {
    try {
        if ($hpGateNowError) { throw $hpGateNowError }
        $hpGateHelper = Join-Path $PSScriptRoot 'high-privacy-policy.ps1'
        if (-not (Import-DispatchHighPrivacyHelper -Path $hpGateHelper)) { throw "high-privacy policy helper not found or unloadable: $hpGateHelper" }
        $hpGatePolicy = Get-HighPrivacyPolicy -Path $hpGatePolicyPath
        if (-not [string]::IsNullOrWhiteSpace($hpGateProjectInput)) {
            $hpGateProjectListed = [bool](Test-HighPrivacyProject -Policy $hpGatePolicy -ProjectInput $hpGateProjectInput)
        }
        $hpGateActive = [bool]$HighPrivacy -or ($hpGateProjectListed -eq $true)
    } catch {
        $hpGateError = "$($_.Exception.Message)"
        $hpGateActive = $true
    }
    $hpGateReport.active = $hpGateActive
    $hpGateReport.project_listed = $hpGateProjectListed
    $hpGateReport.error = $(if ($hpGateError) { $hpGateError } else { $null })
    if ($hpGateActive) {
        $hpGateReason = ''
        $hpGateVerdicts = @()
        if ($hpGateError) {
            $hpGateReason = "high-privacy policy unavailable (fail closed): $hpGateError"
        } else {
            $hpGateModels = @()
            if (-not [string]::IsNullOrWhiteSpace($residencyModel)) { $hpGateModels += $residencyModel }
            if (-not [string]::IsNullOrWhiteSpace($SelectedModel)) { $hpGateModels += $SelectedModel.Trim() }
            if ($hpGateModels.Count -eq 0) {
                $hpGateReason = 'high-privacy dispatch requires -RequestedModel or -SelectedModel; none supplied (fail closed)'
            } else {
                foreach ($hpModel in $hpGateModels) {
                    $hpVerdict = Get-HighPrivacyModelVerdict -Policy $hpGatePolicy -ModelId $hpModel -Instant $hpGateInstant
                    $hpGateVerdicts += $hpVerdict
                    if (-not $hpVerdict.allowed -and -not $hpGateReason) {
                        $hpGateReason = "high-privacy policy blocked '$hpModel': $($hpVerdict.reason)"
                    }
                }
            }
        }
        $hpGateReport.verdicts = @($hpGateVerdicts)
        if ($hpGateReason) {
            if ($Json) {
                [ordered]@{
                    verdict              = 'BLOCK'
                    recommendedDelaySec  = 0
                    reason               = $hpGateReason
                    requestedModel       = $residencyModel
                    requestedProvider    = $residencyProvider
                    high_privacy         = $hpGateReport
                    cpuPercent           = 0
                    waveThreads          = 0
                    waveProcessTrees     = 0
                    logicalCpus          = 0
                    baselinePids         = @()
                    waveProcesses        = @()
                    cooldownRemainingSec = 0
                    taskAgnostic         = $false
                    modelDriftWarn       = $script:modelDriftWarn
                } | ConvertTo-Json -Depth 6
            } else {
                "[BLOCK] $hpGateReason"
            }
            Write-ModelDriftWarn
            exit 3
        }
    }
}
# T1236 (#1366 D4): shift-left ZDR expiry check. Stale allowlist entries fail
# closed at dispatch time (by design - see Get-HighPrivacyModelVerdict); this
# surfaces them the moment the registry loads, BEFORE any dispatch can block on
# them, so the operator can re-verify/renew docs/registries/high-privacy-dispatch.json.
# Non-blocking advisory: never changes any verdict. Entries expired, missing an
# expiry, carrying an unparseable expiry, or expiring within 7 days are flagged.
$hpGateZdrStale = @()
if ($null -ne $hpGatePolicy) {
    $zdrProp = $hpGatePolicy.PSObject.Properties['zdr_allowlist']
    if ($zdrProp -and $null -ne $zdrProp.Value) {
        foreach ($zdrEntry in @($zdrProp.Value)) {
            if ($null -eq $zdrEntry) { continue }
            $zdrModel = ''
            $zmp = $zdrEntry.PSObject.Properties['model']
            if ($zmp -and $null -ne $zmp.Value) { $zdrModel = ([string]$zmp.Value).Trim() }
            $zep = $zdrEntry.PSObject.Properties['expires_at']
            $zdrExpiry = $null
            if ($zep -and $null -ne $zep.Value) { $zdrExpiry = ConvertTo-HighPrivacyUtc -Value $zep.Value }
            if (-not $zep -or $null -eq $zep.Value -or $null -eq $zdrExpiry) {
                $zdrState = 'expiry-missing-or-unparseable'
            } elseif ($zdrExpiry -lt $hpGateInstant) {
                $zdrState = 'expired'
            } elseif (($zdrExpiry - $hpGateInstant).TotalDays -le 7) {
                $zdrState = 'expiring-soon'
            } else {
                continue
            }
            $hpGateZdrStale += [ordered]@{ model = $zdrModel; expires_at = $(if ($zdrExpiry) { $zdrExpiry.ToString('o') } else { $null }); state = $zdrState }
        }
    }
}
$hpGateReport.zdr_stale = $hpGateZdrStale
if ($hpGateZdrStale.Count -gt 0) {
    $zdrWarnItems = @()
    foreach ($zs in $hpGateZdrStale) {
        $zsExpTxt = if ($zs.expires_at) { "expires $($zs.expires_at)" } else { 'expiry missing/unparseable' }
        $zdrWarnItems += "$($zs.model) [$($zs.state); $zsExpTxt]"
    }
    $zdrWord = if ($hpGateZdrStale.Count -eq 1) { 'entry' } else { 'entries' }
    $script:highPrivacyZdrWarn = "HIGH-PRIVACY-WARN: stale ZDR allowlist $zdrWord - $($zdrWarnItems -join '; ') - re-verify/renew docs/registries/high-privacy-dispatch.json (expired entries fail closed at dispatch)"
    # T1236 (#1366 D4): in -Json mode the advisory rides the structured
    # high_privacy.zdr_stale report carried by every JSON verdict (final result,
    # exempt/turbo GO and BLOCK outputs); a separate stderr line would pollute
    # callers that capture 2>&1 before ConvertFrom-Json. Human mode prints it.
    if (-not $Json) { Write-Host "[WARN] $script:highPrivacyZdrWarn" -ForegroundColor Yellow }
}
$gateRole = $Role
if ([string]::IsNullOrWhiteSpace($gateRole) -and -not [string]::IsNullOrWhiteSpace($Agent)) {
    $gateRoleAgent = $Agent.Trim().ToLowerInvariant()
    if (@('verifier', 'explorer') -contains $gateRoleAgent) { $gateRole = $gateRoleAgent }
}
$gateRoleReport = $null
if (-not [string]::IsNullOrWhiteSpace($gateRole)) {
    $gateRole = $gateRole.Trim().ToLowerInvariant()
    $rpGateScript = $RolePoolScriptPath
    if ([string]::IsNullOrWhiteSpace($rpGateScript)) { $rpGateScript = Join-Path $PSScriptRoot 'role-model-pool.ps1' }
    $rpGatePool = $RolePoolPath
    if ([string]::IsNullOrWhiteSpace($rpGatePool)) { $rpGatePool = Join-Path (Split-Path -Parent $PSScriptRoot) 'docs\registries\role-model-pool.json' }
    $gateRoleReport = [ordered]@{ role = $gateRole; invoked = $false; script_path = $rpGateScript; pool_path = $rpGatePool; cooldown_state_path = $null; exit_code = $null; selected_model = $null; allowed_candidates = @(); escalate = $null; error = $null }
    # T1236 (#1366 D5): consult the cooldown state so the gate's allowed_candidates
    # match tools/worker-model-select.ps1's cooldown-aware role-pool view.
    $rpGateCooldown = $RolePoolCooldownStatePath
    if ([string]::IsNullOrWhiteSpace($rpGateCooldown)) {
        $rpGateCooldown = Join-Path (Split-Path -Parent $PSScriptRoot) 'orchestration\state\worker-model-cooldown.json'
    }
    $gateRoleReport.cooldown_state_path = $rpGateCooldown
    $rpGateReason = ''
    if (-not ((@('verifier', 'explorer')) -contains $gateRole)) {
        $rpGateReason = "role-pool admission failed closed: unknown role '$gateRole' (expected verifier|explorer)"
        $gateRoleReport.error = $rpGateReason
    } elseif ([string]::IsNullOrWhiteSpace($residencyModel) -and [string]::IsNullOrWhiteSpace($SelectedModel)) {
        # T1236 (#1366 D1): a role dispatch with NO requested model fails closed
        # (mirrors the high-privacy no-model rule above): with an empty model list
        # the membership check vacuously passes and an unbounded dispatch would go.
        $rpGateReason = "role-pool admission failed closed: no -RequestedModel/-SelectedModel for role '$gateRole' (pass the model to dispatch)"
        $gateRoleReport.error = $rpGateReason
    } else {
        try {
            if (-not (Test-Path -LiteralPath $rpGateScript -PathType Leaf)) { throw "role-model-pool script not found: $rpGateScript" }
            $gateRoleReport.invoked = $true
            $rpGateOut = & $rpGateScript -Role $gateRole -PoolPath $rpGatePool -CooldownStatePath $rpGateCooldown -Now $hpGateInstant.ToUniversalTime().ToString('o') -Json 2>&1 | Out-String
            $rpGateCode = $LASTEXITCODE
            $gateRoleReport.exit_code = $rpGateCode
            $rpGateObj = $null
            try { $rpGateObj = $rpGateOut | ConvertFrom-Json } catch { $rpGateObj = $null }
            if ($null -eq $rpGateObj -or $rpGateObj -isnot [pscustomobject]) { throw "role-model-pool returned no parseable JSON (exit $rpGateCode)" }
            $gateRoleReport.selected_model = $rpGateObj.selected_model
            $gateRoleReport.allowed_candidates = @($rpGateObj.allowed_candidates)
            $gateRoleReport.escalate = [bool]$rpGateObj.escalate
            if (-not ((@(0, 3)) -contains $rpGateCode)) { throw "role-model-pool failed (exit $rpGateCode)" }
            $rpGateAllowedBases = @()
            foreach ($rc in @($rpGateObj.allowed_candidates)) {
                $rcStr = [string]$rc
                $rcBase = if ($rcStr -match '^(.*)#[^#]+$') { $Matches[1] } else { $rcStr }
                if ($rcBase -and -not ($rpGateAllowedBases -contains $rcBase)) { $rpGateAllowedBases += $rcBase }
            }
            if (@($rpGateObj.allowed_candidates).Count -eq 0 -or [bool]$rpGateObj.escalate) {
                $rpGateReason = "role '$gateRole' pool exhausted: escalate to owner (role-model-pool exit $rpGateCode)"
            } else {
                $rpGateModels = @()
                if (-not [string]::IsNullOrWhiteSpace($residencyModel)) { $rpGateModels += $residencyModel }
                if (-not [string]::IsNullOrWhiteSpace($SelectedModel)) { $rpGateModels += $SelectedModel.Trim() }
                foreach ($rpModel in $rpGateModels) {
                    $rpModelBase = if ($rpModel -match '^(.*)#[^#]+$') { $Matches[1] } else { $rpModel }
                    if (-not ($rpGateAllowedBases -contains $rpModelBase)) {
                        if (-not $rpGateReason) { $rpGateReason = "model '$rpModel' is not an allowed candidate in role '$gateRole' model pool" }
                    }
                }
            }
        } catch {
            $gateRoleReport.error = "$($_.Exception.Message)"
            $rpGateReason = "role-pool admission failed closed: $($_.Exception.Message)"
        }
    }
    if ($rpGateReason) {
        if ($Json) {
            [ordered]@{
                verdict              = 'BLOCK'
                recommendedDelaySec  = 0
                reason               = $rpGateReason
                requestedModel       = $residencyModel
                requestedProvider    = $residencyProvider
                role_pool            = $gateRoleReport
                high_privacy         = $hpGateReport
                cpuPercent           = 0
                waveThreads          = 0
                waveProcessTrees     = 0
                logicalCpus          = 0
                baselinePids         = @()
                waveProcesses        = @()
                cooldownRemainingSec = 0
                taskAgnostic         = $false
                modelDriftWarn       = $script:modelDriftWarn
            } | ConvertTo-Json -Depth 6
        } else {
            "[BLOCK] $rpGateReason"
        }
        Write-ModelDriftWarn
        exit 3
    }
}

# T1376 (#1376): task-scoped concurrency. owner.json is a multi-session PRESENCE
# registry (liveness only, NOT exclusion): another live session never causes
# OWNER-CONFLICT / NO-OWNER. Deterministic, local-only: HOLD only on a GENUINE
# overlap between the dispatch's file claims (-Files / -TaskJson.files) and the
# file claims of in-flight board tasks (Assigned/InProgress; same path-overlap
# semantics as the engine Test-PathOverlap: equal paths or one inside the
# other's directory). A missing owner.json / tasks.json is not a HOLD; the
# existing host-load / stagger / queue checks run unchanged after this block.
# D-238 exempt short-circuit below stays task-agnostic and unchanged.
function Test-GatePathOverlap {
    param([string]$A, [string]$B)
    $a = $A.Trim('\', '/').ToLowerInvariant().Replace('/', '\')
    $b = $B.Trim('\', '/').ToLowerInvariant().Replace('/', '\')
    if (-not $a -or -not $b) { return $false }
    if ($a -eq $b) { return $true }
    if ($a.StartsWith("$b\")) { return $true }
    if ($b.StartsWith("$a\")) { return $true }
    return $false
}
# Board-scope resolution (T1393 / #1387): the gate gates the BOARD BEING MUTATED.
# Precedence: explicit -Project -> -OwnerStatePath -> $env:HARNESS_OWNER_STATE_PATH -> cwd .harness\owner.json.
# Cross-project dispatches MUST pass -Project (or -OwnerStatePath) so the gate
# evaluates the target board, not the caller's/cwd board.
$ownerStateResolved = ''
$gateBoardScopeSource = ''
$gateBoardScopeWarning = $null
$gateProjectExplicit = -not [string]::IsNullOrWhiteSpace([string]$Project)
if ($gateProjectExplicit) {
    $pRaw = [string]$Project
    if ($pRaw.ToLowerInvariant().EndsWith('owner.json')) {
        $ownerStateResolved = $pRaw
    } elseif (Test-Path -LiteralPath (Join-Path $pRaw '.harness\owner.json') -PathType Leaf) {
        $ownerStateResolved = Join-Path $pRaw '.harness\owner.json'
    } elseif (Test-Path -LiteralPath $pRaw -PathType Container) {
        $ownerStateResolved = Join-Path $pRaw '.harness\owner.json'
    } else {
        # Treat as a project path/name hint; resolve deterministically to <path>/.harness/owner.json.
        $ownerStateResolved = Join-Path $pRaw '.harness\owner.json'
    }
    $gateBoardScopeSource = 'project'
} elseif (-not [string]::IsNullOrWhiteSpace($OwnerStatePath)) {
    $ownerStateResolved = $OwnerStatePath
    $gateBoardScopeSource = 'owner-state-path'
} elseif (-not [string]::IsNullOrWhiteSpace($env:HARNESS_OWNER_STATE_PATH)) {
    # Engine-internal probes (claim -> agent-budget -> gate) run with a CWD that
    # is NOT the probed project; the engine points this env at the project's
    # owner.json so the overlap check targets the right board.
    $ownerStateResolved = $env:HARNESS_OWNER_STATE_PATH
    $gateBoardScopeSource = 'env'
} else {
    $ownerStateResolved = Join-Path (Get-Location).Path '.harness\owner.json'
    $gateBoardScopeSource = 'cwd'
    # No explicit project context: warn so cross-project dispatches cannot silently
    # gate the wrong (cwd) board. This is the T1393/#1387 scope foot-gun guard.
    $gateBoardScopeWarning = "BOARD-SCOPE WARNING: dispatch-gate board scope inferred from cwd ('$((Get-Location).Path)'); pass -Project <board-root> (or -OwnerStatePath / HARNESS_OWNER_STATE_PATH) to scope the gate to the board being mutated. Cross-project dispatches MUST NOT rely on cwd discovery (issue #1387)."
    [Console]::Error.WriteLine($gateBoardScopeWarning)
}
$gateBoardScopePath = $ownerStateResolved
# T1396 (#1408): derive the board maxParallel from the SAME board the gate scopes
# to via the shared resolver (explicit inputs win; env is read by the resolver;
# cwd scope passes the cwd as an explicit project so the resolver never walks up).
$gateBoardScopeProject = ''
$gateBoardScopeOwnerState = ''
if ($gateBoardScopeSource -eq 'project') { $gateBoardScopeProject = [string]$Project }
elseif ($gateBoardScopeSource -eq 'owner-state-path') { $gateBoardScopeOwnerState = [string]$OwnerStatePath }
elseif ($gateBoardScopeSource -eq 'cwd') { $gateBoardScopeProject = (Get-Location).Path }
$gateBoardMaxParallel = [int](Get-BoardMaxParallel -Project $gateBoardScopeProject -OwnerStatePath $gateBoardScopeOwnerState)
$gateOverlaps = @()
try {
    $gateClaimFiles = @()
    foreach ($f in @($Files)) { if (-not [string]::IsNullOrWhiteSpace([string]$f)) { $gateClaimFiles += ([string]$f).Trim() } }
    $gateTaskId = ''
    if ($TaskJson) {
        try {
            $gateTaskObj = $null
            $gateTaskText = ([string]$TaskJson).Trim()
            if (Test-Path -LiteralPath $gateTaskText -PathType Leaf) {
                $gateTaskObj = Get-Content -LiteralPath $gateTaskText -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            } else {
                $gateTaskObj = $gateTaskText | ConvertFrom-Json -ErrorAction Stop
            }
            if ($null -ne $gateTaskObj) {
                $idProp = $gateTaskObj.PSObject.Properties['id']
                if ($null -ne $idProp -and $null -ne $idProp.Value) { $gateTaskId = [string]$idProp.Value }
                $filesProp = $gateTaskObj.PSObject.Properties['files']
                if ($null -ne $filesProp -and $null -ne $filesProp.Value) {
                    foreach ($f in @($filesProp.Value)) { if (-not [string]::IsNullOrWhiteSpace([string]$f)) { $gateClaimFiles += ([string]$f).Trim() } }
                }
            }
        } catch { }
    }
    $gateClaimFiles = @($gateClaimFiles | Select-Object -Unique)
    $gateTasksPath = Join-Path (Split-Path -Path $ownerStateResolved -Parent) 'tasks.json'
    if ($gateClaimFiles.Count -gt 0 -and (Test-Path -LiteralPath $gateTasksPath -PathType Leaf)) {
        $gateTasksObj = Get-Content -LiteralPath $gateTasksPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        foreach ($gt in @($gateTasksObj.tasks)) {
            if ($null -eq $gt) { continue }
            $gtStatus = ''
            $sp = $gt.PSObject.Properties['status']
            if ($null -ne $sp) { $gtStatus = [string]$sp.Value }
            if ($gtStatus -notin @('Assigned', 'InProgress')) { continue }
            $gtId = ''
            $ip = $gt.PSObject.Properties['id']
            if ($null -ne $ip) { $gtId = [string]$ip.Value }
            if ($gateTaskId -and $gtId -eq $gateTaskId) { continue }
            $fp = $gt.PSObject.Properties['files']
            if ($null -eq $fp -or $null -eq $fp.Value) { continue }
            foreach ($gf in @($fp.Value)) {
                foreach ($cf in $gateClaimFiles) {
                    if (Test-GatePathOverlap $cf ([string]$gf)) { $gateOverlaps += "$gtId`:$gf" }
                }
            }
        }
        $gateOverlaps = @($gateOverlaps | Select-Object -Unique)
        if ($gateOverlaps.Count -gt 0) {
            $gateOverlapReason = "file-claim overlap with in-flight task(s): $($gateOverlaps -join ', ') (claimed: $($gateClaimFiles -join ', '))"
        }
    }
}
catch { $gateOverlaps = @() }
if ($null -ne $gateOverlapReason) {
    $ownerReason = "OVERLAP: $gateOverlapReason. Concurrent sessions may work on non-conflicting tasks; this dispatch overlaps an in-flight file claim. Wait for the in-flight task to finish or coordinate the claim (D-248: a live claim is never stolen)."
    if ($Json) {
        [ordered]@{
            verdict              = 'HOLD'
            recommendedDelaySec  = 0
            reason               = $ownerReason
            overlaps             = @($gateOverlaps)
            cpuPercent           = 0
            waveThreads          = 0
            waveProcessTrees     = 0
            logicalCpus          = 0
            baselinePids         = @()
            waveProcesses        = @()
            cooldownRemainingSec = 0
            taskAgnostic         = $false
            ownerStatePath       = $ownerStateResolved
            boardScopePath       = $gateBoardScopePath
            boardScopeSource     = $gateBoardScopeSource
            boardScopeWarning    = $gateBoardScopeWarning
            boardMaxParallel     = [int]$gateBoardMaxParallel
            modelDriftWarn       = $script:modelDriftWarn
        } | ConvertTo-Json -Depth 5
    } else {
        "[HOLD] $ownerReason [board-scope=$gateBoardScopeSource path=$ownerStateResolved]"
    }
    Write-ModelDriftWarn
    Write-AgentPinAdvisory
    exit 2
}
# D-238 / T394: deterministic, task-agnostic always-GO short-circuit, scoped
# to deterministic-test dispatches (2026-12-27 owner decision, T949/#876).
# Evaluated BEFORE any dot-sourcing, CIM/host probing, baseline/queue reads,
# or state/lease/queue mutations. Depends ONLY on -DispatchExempt or
# tools/dispatch-exempt.json {"dispatch_exempt": true}; never inspects task ID,
# ticket, brief, priority, queue entry, agent role, child kind, cost class,
# or file claims. The concurrency cap is the board maxParallel via agent-budget.ps1.
$exemptPolicyPath = Join-Path $PSScriptRoot 'dispatch-exempt.json'
$exemptPolicyOn = $false
if (Test-Path -LiteralPath $exemptPolicyPath) {
    try {
        $exemptPolicyJson = Get-Content -LiteralPath $exemptPolicyPath -Raw | ConvertFrom-Json
        $exemptPolicyOn = ($null -ne $exemptPolicyJson -and $exemptPolicyJson.dispatch_exempt -eq $true)
    } catch { $exemptPolicyOn = $false }
}
if ($DispatchExempt -or $exemptPolicyOn) {
    $exemptReason = 'dispatch-exempt: D-238 deterministic-test exemption (task-agnostic; cap from board maxParallel via agent-budget; 2026-12-27 policy; host load ignored)'
    if ($Json) {
        [ordered]@{
            verdict             = 'GO'
            recommendedDelaySec = 0
            reason              = $exemptReason
            cpuPercent          = 0
            waveThreads         = 0
            waveProcessTrees    = 0
            logicalCpus         = 0
            baselinePids        = @()
            waveProcesses       = @()
            cooldownRemainingSec = 0
            taskAgnostic        = $true
            boardScopePath      = $gateBoardScopePath
            boardScopeSource    = $gateBoardScopeSource
            boardScopeWarning   = $gateBoardScopeWarning
            boardMaxParallel    = [int]$gateBoardMaxParallel
            modelDriftWarn      = $script:modelDriftWarn
            # T1236 (#1366 D2): enforcement reports surface on GO paths too.
            high_privacy          = $hpGateReport
            role_pool             = $gateRoleReport
        } | ConvertTo-Json -Depth 5
    } else {
        "[GO] cpu=0% cores=0 waveTrees=0 waveThreads=0 baseline=0 child= delay=0s cooldown=0s - $exemptReason [board-scope=$gateBoardScopeSource]"
    }
    Write-ModelDriftWarn
    Write-AgentPinAdvisory
    exit 0
}

# T499 / #642: owner-controlled turbo mode. When enabled, all host-load HOLDs
# (CPU, wave trees/threads, memory pressure, sustained load, cooldown) are
# bypassed with a visible banner. Fails closed on malformed policy file.
# Does NOT bypass agent-budget cap, G7 owner review, or hard invariants.
if (-not $TurboPolicyPath) { $TurboPolicyPath = Join-Path $PSScriptRoot 'dispatch-turbo.json' }
$turboPolicyPath = $TurboPolicyPath
$turboPolicyOn = $false
if (Test-Path -LiteralPath $turboPolicyPath) {
    $turboPolicyJson = Get-Content -LiteralPath $turboPolicyPath -Raw | ConvertFrom-Json
    if ($null -eq $turboPolicyJson -or -not ($turboPolicyJson.PSObject.Properties.Name -contains 'turbo_enabled')) {
        throw "dispatch-turbo policy is malformed ($turboPolicyPath); refusing to guess state"
    }
    if ($turboPolicyJson.turbo_enabled -isnot [bool]) {
        throw "dispatch-turbo turbo_enabled must be boolean ($turboPolicyPath)"
    }
    $turboPolicyOn = $turboPolicyJson.turbo_enabled
}
if ($turboPolicyOn) {
    $turboReason = "TURBO ENABLED: dispatch gate HOLDs bypassed (host load ignored; agent-budget still applies; reason='$($turboPolicyJson.reason)')"
    if ($Json) {
        [ordered]@{
            verdict             = 'GO'
            recommendedDelaySec = 0
            reason              = $turboReason
            turbo               = $true
            cpuPercent          = 0
            waveThreads         = 0
            waveProcessTrees    = 0
            logicalCpus         = 0
            baselinePids        = @()
            waveProcesses       = @()
            cooldownRemainingSec = 0
            taskAgnostic        = $true
            modelDriftWarn      = $script:modelDriftWarn
            # T1236 (#1366 D2): enforcement reports surface on GO paths too.
            high_privacy          = $hpGateReport
            role_pool             = $gateRoleReport
        } | ConvertTo-Json -Depth 5
    } else {
        Write-Warning '[TURBO] dispatch gate OFF - host load HOLDs bypassed; disable with tools/dispatch-turbo.ps1 -Disable'
        "[GO] TURBO cpu=0% cores=0 waveTrees=0 waveThreads=0 baseline=0 child= delay=0s cooldown=0s - $turboReason"
    }
    Write-ModelDriftWarn
    Write-AgentPinAdvisory
    exit 0
}

$throttlePath = Join-Path $PSScriptRoot 'dispatch-throttle.ps1'
if (-not (Test-Path -LiteralPath $throttlePath)) {
    Write-Error "dispatch throttle helper not found: $throttlePath"
    exit 2
}
. $throttlePath

$queueHelperPath = Join-Path $PSScriptRoot 'dispatch-queue.ps1'
if (-not (Test-Path -LiteralPath $queueHelperPath)) {
    Write-Error "dispatch queue helper not found: $queueHelperPath"
    exit 2
}
. $queueHelperPath

$telemetryHelperPath = Join-Path $PSScriptRoot 'dispatch-telemetry.ps1'
if (-not (Test-Path -LiteralPath $telemetryHelperPath)) {
    Write-Error "dispatch telemetry helper not found: $telemetryHelperPath"
    exit 2
}
. $telemetryHelperPath

if (-not $StatePath) { $StatePath = Join-Path $PSScriptRoot 'dispatch-gate-state.json' }
if (-not $QueuePath) { $QueuePath = Join-Path $PSScriptRoot 'dispatch-queue.json' }
if (-not $BaselinePath) { $BaselinePath = Join-Path $PSScriptRoot 'dispatch-baseline.json' }

# T947 / #874: classify the dispatch weight from task metadata + model locality.
# Pure classifier (Get-DispatchTaskWeight), fail closed: absent/unknown metadata
# => 'standard' (legacy host-load policy, never light). A caller cannot claim
# light via -ChildKind; only metadata/locality can.
function ConvertFrom-GateMetadataArg {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $t = $Text.Trim()
    if (Test-Path -LiteralPath $t -PathType Leaf) { return (Get-Content -LiteralPath $t -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop) }
    return ($t | ConvertFrom-Json -ErrorAction Stop)
}
function Test-DispatchRemoteRoutingText {
    # T1176: deterministic remote-routing evidence for -RemoteWave. True only when
    # the text names a remote provider/category/locality and carries NO local/GPU
    # model token (local tokens always win -> false, fail closed). Same provider
    # vocabulary as the T947 task-weight classifier.
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $s = $Text.Trim().ToLowerInvariant()
    if ($s -match 'llama-local|llama-swap|llama-server|llama\.cpp|lmstudio|ollama|qwen3\.5-4b|qwen3\.5-9b|(^|[^a-z0-9])basalt([^a-z0-9]|$)') { return $false }
    if (@('local', 'gpu-local', 'gpu', 'on-prem', 'onprem', 'resident') -contains $s) { return $false }
    if (@('remote', 'cloud', 'api', 'hosted', 'free', 'cheap', 'paid') -contains $s) { return $true }
    foreach ($prov in @('opencode-go', 'commandcode', 'vercel', 'deepseek', 'anthropic', 'openai', 'openrouter', 'google', 'gemini', 'groq', 'mistral', 'fireworks', 'together', 'xai')) {
        if ($s -match ('(^|[\s/:#])' + [regex]::Escape($prov) + '([/\s:#]|$)')) { return $true }
    }
    return $false
}
$taskMetadataObj = $null
if ($TaskJson) {
    try { $taskMetadataObj = ConvertFrom-GateMetadataArg $TaskJson }
    catch { Write-Error "invalid -TaskJson: $($_.Exception.Message)"; exit 2 }
}
$modelLocalityObj = $null
if ($ModelLocalityJson) {
    try { $modelLocalityObj = ConvertFrom-GateMetadataArg $ModelLocalityJson }
    catch { Write-Error "invalid -ModelLocalityJson: $($_.Exception.Message)"; exit 2 }
}
$taskWeightLocal = if ($LocalModel) { $true } else { $null }
$taskWeightGpu = if ($GpuLocal) { $true } else { $null }
$taskWeightConflict = if ($ResidentConflict) { $true } else { $null }
$taskWeight = Get-DispatchTaskWeight -Task $taskMetadataObj -Agent $Agent -TaskKind $TaskKind -Verify $Verify -Files $Files `
    -ResourceClass $ResourceClass -ModelLocality $modelLocalityObj -SelectedModel $SelectedModel -SelectedCategory $SelectedCategory `
    -ModelProvider $ModelProvider -LocalModel $taskWeightLocal -GpuLocal $taskWeightGpu -ResidentConflict $taskWeightConflict -Locality $Locality

# T541 / #695 item 2: merge env-based waiter exclusion (DISPATCH_GATE_IGNORE_PIDS)
# into -IgnorePids. Backward compatible: gate copies without T541 ignore the env
# var; callers that can pass -IgnorePids directly are unaffected.
$envIgnorePids = @(Get-DispatchEnvIgnorePids)
if ($envIgnorePids.Count -gt 0) { $IgnorePids = @(Get-DispatchSortedPids (@($IgnorePids) + $envIgnorePids)) }

$clockValue = $Now
if ($Clock) { $clockValue = $Clock }
$nowT = ConvertTo-DispatchTime $clockValue
if ($null -eq $nowT) { $nowT = [DateTimeOffset]::UtcNow }

$snapshot = $null
if ($SnapshotPath) {
    if (-not (Test-Path -LiteralPath $SnapshotPath)) {
        Write-Error "dispatch snapshot not found: $SnapshotPath"
        exit 2
    }
    $snapshot = Read-DispatchSnapshot -Path $SnapshotPath
}

function Get-DispatchLivePids {
    # Sorted numeric PID list (live only). Used for capture/refresh.
    # Get-Process first with CIM fallback (T001/T005: ~10-85 ms vs ~200-450 ms).
    return @(Get-DispatchSortedPids @(Get-DispatchTelemetryLivePids))
}

function Get-DispatchLiveHeavyProcesses {
    # Live heavy process list (unsorted; caller sorts canonically).
    # Get-Process first with CIM fallback; field parity verified in T001.
    return @(Get-DispatchTelemetryHeavyProcesses)
}

function Get-DispatchWaveCpuTimeMs {
    # T541 / #695 item 1: PID -> cumulative CPU time (milliseconds) map for
    # idle-vs-active classification. Get-Process first (TotalProcessorTime),
    # CIM fallback (Win32_Process UserModeTime + KernelModeTime, 100ns units).
    # Best-effort: PIDs that cannot be read are simply absent from the map.
    $map = @{}
    try {
        Get-Process -ErrorAction Stop | ForEach-Object {
            $ms = 0.0
            try { $ms = [double]$_.TotalProcessorTime.TotalMilliseconds } catch { $ms = 0.0 }
            $map[[int]$_.Id] = $ms
        }
        return $map
    }
    catch { }
    try {
        Get-CimInstance Win32_Process -ErrorAction Stop | ForEach-Object {
            $ms = ([double]$_.KernelModeTime + [double]$_.UserModeTime) / 10000.0
            $map[[int]$_.ProcessId] = $ms
        }
    }
    catch { }
    return $map
}

function Measure-DispatchWaveCpuDelta {
    # T541 / #695 item 1: annotate each wave entry with CpuDeltaMs = CPU
    # milliseconds consumed during $IdleSampleSec seconds (two Get-Process/CIM
    # samples around a short sleep). Fail-safe: when the second sampling pass
    # yields nothing (probe failure) the wave is returned UNANNOTATED so
    # Split-DispatchWaveActivity keeps every tree active (fail closed toward
    # HOLD, never toward a falsely-empty wave). PIDs that vanished between the
    # passes get delta 0 (a gone process is not fan-out risk).
    param($Wave, [int]$IdleSampleSec)
    $waveArr = @($Wave)
    if ($IdleSampleSec -le 0 -or $waveArr.Count -eq 0) { return $waveArr }
    $first = Get-DispatchWaveCpuTimeMs
    Start-Sleep -Seconds $IdleSampleSec
    $second = Get-DispatchWaveCpuTimeMs
    if ($second.Count -eq 0) { return $waveArr }
    $out = @()
    foreach ($w in $waveArr) {
        $wPid = 0
        try { $wPid = [int]$w.ProcessId } catch { continue }
        $copy = [ordered]@{}
        foreach ($k in $w.Keys) { $copy[$k] = $w[$k] }
        $t0 = 0.0
        $t1 = 0.0
        if ($first.ContainsKey($wPid)) { $t0 = [double]$first[$wPid] }
        if ($second.ContainsKey($wPid)) { $t1 = [double]$second[$wPid] }
        $delta = $t1 - $t0
        if ($delta -lt 0) { $delta = 0 }  # counter reset / PID reuse
        $copy['CpuDeltaMs'] = [int][Math]::Round($delta)
        $out += $copy
    }
    return $out
}

function Get-DispatchMemoryLive {
    # Live memory-pressure probes (T447 / #541), best-effort.
    # PowerShell 7 (pwsh) only (T400/#492). Any value that cannot be
    # measured stays -1 ("not measured") and the memory term ignores it.
    # Delegates to the shared fast telemetry helper (T005/T006).
    return Get-DispatchTelemetryMemoryLive
}

if ($CaptureBaseline) {
    $capPids = $null
    $capWaveProcs = 0
    if ($snapshot) {
        $capPids = @(Get-DispatchSortedPids $snapshot.BaselinePids)
        $capWaveProcs = [int]$snapshot.WaveProcs
    }
    else {
        $capPids = @(Get-DispatchLivePids)
        # For idle validation we need wave count; compute from live unless overridden.
        if ($IdleOnly) {
            if ($WaveProcs -ge 0) { $capWaveProcs = $WaveProcs }
            else {
                $baseForCap = Read-DispatchBaseline -Path $BaselinePath
                $basePidsForCap = @($baseForCap.Pids)
                $capWave = @(Get-DispatchLiveHeavyProcesses | Where-Object { $basePidsForCap -notcontains [int]$_.ProcessId })
                $capWaveProcs = @($capWave).Count
            }
        }
    }
    if ($IdleOnly -and $capWaveProcs -gt 0) {
        $msg = "baseline capture refused: wave active ($capWaveProcs process trees) - capture only when idle"
        if ($Json) {
            $out = [ordered]@{ at = (Format-DispatchTimestamp $nowT); verdict = 'HOLD'; reason = $msg; baselineRefreshed = $false; baselineRefreshReason = 'capture-refused-wave-active' }
            $jsonText = ConvertTo-DispatchCanonicalJson -Object $out -Depth 6
            $enc = New-Object System.Text.UTF8Encoding($false)
            $bytes = $enc.GetBytes($jsonText)
            $stream = [System.Console]::OpenStandardOutput(); $stream.Write($bytes, 0, $bytes.Length); $stream.Flush()
        } else {
            $msg
        }
        exit 2
    }
    if ($NoRecord) {
        $msg = "baseline capture skipped (-NoRecord): $(@($capPids).Count) PIDs would be written -> $BaselinePath"
        if ($Json) {
            $out = [ordered]@{ at = (Format-DispatchTimestamp $nowT); verdict = 'GO'; reason = $msg; baselinePids = @($capPids).Count; baselineCapturedAt = (Format-DispatchTimestamp $nowT); baselineRefreshed = $false; baselineRefreshReason = 'norecord' }
            $jsonText = ConvertTo-DispatchCanonicalJson -Object $out -Depth 6
            $enc = New-Object System.Text.UTF8Encoding($false)
            $bytes = $enc.GetBytes($jsonText)
            $stream = [System.Console]::OpenStandardOutput(); $stream.Write($bytes, 0, $bytes.Length); $stream.Flush()
        } else {
            $msg
        }
        exit 0
    }
    Write-DispatchBaseline -Path $BaselinePath -Pids $capPids -Now $nowT | Out-Null
    "Captured $($capPids.Count) baseline PIDs -> $BaselinePath"
    exit 0
}

$queueState = Read-DispatchQueue -Path $QueuePath

# Determine the effective child kind for the gate decision. For -Dequeue/-NextQueued
# the gate must be evaluated against the head ticket's child kind (not the caller's).
$gateChildKind = @()
if ($ChildKind) { $gateChildKind = @($ChildKind) }
$dequeueMode = ($Dequeue -or $NextQueued)
$queueStatusMode = $QueueStatus
if (($dequeueMode -or $queueStatusMode) -and @($queueState.Tickets).Count -gt 0) {
    $sortedQ = @(Get-DispatchQueueSortedTickets -Tickets $queueState.Tickets)
    if ($sortedQ.Count -gt 0) { $gateChildKind = @([string]$sortedQ[0].childKind) }
}
if (-not $gateChildKind -or $gateChildKind.Count -eq 0) { $gateChildKind = @('standard') }

# =========================================================================
# T1176: deterministic -RemoteWave admission for remote/vercel-routed
# lightweight waves. -RemoteWave declares the wave is remote-routed lightweight
# work (remote/vercel inference, no local build/GUI/GPU work). Applied ONLY
# when every signal agrees: no heavy child kind, no local/GPU flag or heavy/
# local task weight, and remote-routing evidence (light task weight, or a
# remote provider/category/locality in the locality inputs). When applied the
# gate uses the fast-preset limits (same values as dispatch-gate-fast.ps1) and
# the light-class path, so a remote-wave fan-out up to the board maxParallel
# (shared resolver; fallback when no board) is not capped at MaxWaveProcs 6/12,
# ratio 3.5 threads/CPU, sustained or cooldown HOLDs. The
# light-class emergency backstops stay armed (memory thrash, extreme CPU >=
# LightExtremeCpuPercent, free-RAM floor). FAIL CLOSED: anything else leaves
# -RemoteWave INERT and the legacy host-load safety applies unchanged.
# =========================================================================
$remoteWaveApplied = $false
$remoteWaveReason = ''
if ($RemoteWave) {
    $rwBlock = ''
    # 1) heavy child kind never gets the remote-wave path.
    foreach ($k in @($gateChildKind)) {
        $kk = ([string]$k).Trim().ToLowerInvariant()
        if (-not $kk -or $kk -eq 'light' -or $kk -eq 'standard') { continue }
        if ($kk -match '^\d+$') {
            if ([int]$kk -ge 8) { $rwBlock = "heavy child kind '$kk' (>= 8 threads)"; break }
            continue
        }
        if (@('godot', 'harness', 'serve', 'heavy', 'localmodel', 'local-model', 'gpu', 'gpu-local', 'local') -contains $kk) { $rwBlock = "heavy child kind '$kk'"; break }
        $kp = Get-DispatchChildCostProfile -ChildKind @($k)
        if ($kp.CostClass -eq 'heavy' -or [int]$kp.Threads -ge 8) { $rwBlock = "heavy child kind '$kk'"; break }
    }
    # 2) local/GPU model flags and heavy/local task weight keep legacy safety.
    if (-not $rwBlock -and ($LocalModel -or $GpuLocal -or $ResidentConflict)) { $rwBlock = 'local/GPU model flag set' }
    if (-not $rwBlock -and ($taskWeight.class -eq 'heavy' -or [bool]$taskWeight.gpuLocal -or [bool]$taskWeight.localModel)) {
        $rwBlock = "task weight is $($taskWeight.class)$(if ([bool]$taskWeight.localModel) { '/local-model' } else { '' })"
    }
    # 3) remote-routing evidence: light weight, or remote provider/locality text.
    $rwEvidence = ''
    if (-not $rwBlock) {
        if ($taskWeight.class -eq 'light') {
            $rwEvidence = 'task weight light'
        } else {
            $rwTexts = @([string]$SelectedModel, [string]$ModelProvider, [string]$SelectedCategory, [string]$Locality, [string]$RequestedModel, [string]$RequestedProvider)
            if ($null -ne $modelLocalityObj) {
                foreach ($rn in @('selected_model', 'model', 'requested_model', 'requestedModel', 'provider', 'selected_provider', 'selected_category', 'category', 'locality', 'modelLocality', 'localityKind')) {
                    $rv = Get-DispatchWeightField $modelLocalityObj @($rn)
                    if ($null -ne $rv -and -not [string]::IsNullOrWhiteSpace([string]$rv)) { $rwTexts += [string]$rv }
                }
            }
            foreach ($rt in $rwTexts) {
                if (Test-DispatchRemoteRoutingText $rt) { $rwEvidence = "remote-routing '$($rt.Trim())'"; break }
            }
            if (-not $rwEvidence) { $rwBlock = 'no remote-routing evidence (standard/unknown locality)' }
        }
    }
    if (-not $rwBlock) {
        $remoteWaveApplied = $true
        $remoteWaveReason = "remote/vercel-routed lightweight wave ($rwEvidence): fast-preset eligible"
    } else {
        $remoteWaveReason = "ineligible: $rwBlock; legacy host-load safety retained"
    }
}

# Effective thresholds: explicit caller parameters always win; with an applied
# -RemoteWave the fast-preset values (dispatch-gate-fast.ps1) fill the rest.
$effectiveMaxLoadPercent = $MaxLoadPercent
$effectiveMaxWaveProcs = $MaxWaveProcs
$effectiveStaggerSec = $StaggerSec
$effectiveHoldDelaySec = $HoldDelaySec
$effectiveRampWindowSec = $RampWindowSec
$effectiveRampCpuDelta = $RampCpuDelta
$effectiveRampThreadsDelta = $RampThreadsDelta
$effectiveTaskWeight = $taskWeight
if ($remoteWaveApplied) {
    if (-not $PSBoundParameters.ContainsKey('MaxLoadPercent')) { $effectiveMaxLoadPercent = 95 }
    if (-not $PSBoundParameters.ContainsKey('MaxWaveProcs')) {
        $rwWaveCap = if ($RemoteWaveMaxWaveProcs -gt 0) { $RemoteWaveMaxWaveProcs } else { $gateBoardMaxParallel }
        $effectiveMaxWaveProcs = [Math]::Max(1, $rwWaveCap)
    }
    if (-not $PSBoundParameters.ContainsKey('StaggerSec')) { $effectiveStaggerSec = 2 }
    if (-not $PSBoundParameters.ContainsKey('HoldDelaySec')) { $effectiveHoldDelaySec = 8 }
    if (-not $PSBoundParameters.ContainsKey('RampWindowSec')) { $effectiveRampWindowSec = 45 }
    if (-not $PSBoundParameters.ContainsKey('RampCpuDelta')) { $effectiveRampCpuDelta = 25 }
    if (-not $PSBoundParameters.ContainsKey('RampThreadsDelta')) { $effectiveRampThreadsDelta = 40 }
    $effectiveTaskWeight = [pscustomobject][ordered]@{
        class               = 'light'
        predictedCpuThreads = 2
        predictedRamMB      = 128
        gpuLocal            = $false
        localModel          = $false
        source              = "$($taskWeight.source); remoteWave=fast-preset(light)"
    }
}

$baseline = Read-DispatchBaseline -Path $BaselinePath

# Live probes are skipped only for the samples supplied as overrides / snapshot.
# Captured BEFORE probing: $waveThreads later aliases the case-insensitive
# $WaveThreads parameter, so the original override flags must be read first.
$sampleInjected = ($SnapshotPath -ne '') -or ($CpuPercent -ge 0) -or ($WaveThreads -ge 0) -or ($WaveProcs -ge 0) -or ($LogicalCpus -ge 0) -or
    ($PagesInputPerSec -ge 0) -or ($AvailableMB -ge 0) -or ($TotalMB -ge 0) -or ($MemoryCompressionMB -ge 0)
$cpu = $CpuPercent
$cores = $LogicalCpus
$wave = @()
$waveCount = $WaveProcs
$waveThreads = $WaveThreads
# T541 / #695: active-wave view (idle trees + ignored pollers excluded) and
# diagnostics carried into the result/refresh logic below.
$waveActive = @()
$waveIdleCount = 0
$waveIdleDominant = $false

if ($snapshot) {
    if ($cpu -lt 0) { $cpu = [int]$snapshot.CpuPercent }
    if ($cores -lt 0) { $cores = [int]$snapshot.LogicalCpus }
    if ($waveCount -lt 0) { $waveCount = [int]$snapshot.WaveProcs }
    if ($waveThreads -lt 0) { $waveThreads = [int]$snapshot.WaveThreads }
    $wave = @(Get-DispatchSortedWave $snapshot.Wave)
    # T541 / #695: injected snapshots are complete samples - no idle sampling;
    # every snapshot wave tree counts as active (deterministic replays).
    $waveActive = @($wave)
    if (@($baseline.Pids).Count -eq 0 -and @($snapshot.BaselinePids).Count -gt 0) {
        # Snapshot carries baseline PIDs for deterministic replay when no baseline file is present.
        $baseline = [pscustomobject]@{ CapturedAt = $baseline.CapturedAt; Pids = @(Get-DispatchSortedPids $snapshot.BaselinePids); Exists = $baseline.Exists; Corrupt = $baseline.Corrupt }
    }
}

$liveNeeded = ($cpu -lt 0 -or $cores -lt 0 -or $waveCount -lt 0 -or $waveThreads -lt 0)
$liveSnapshot = $null
if ($liveNeeded -and -not $snapshot) {
    # One coherent host sample via fast .NET telemetry + short-TTL cache
    # (T001/T005/#634). Never runs for injected snapshots/overrides.
    $needLiveMemory = (-not $sampleInjected) -and ($pagesIn -lt 0 -or $availMB -lt 0 -or $totalMB -lt 0 -or $compMB -lt 0)
    $liveSnapshot = Get-DispatchHostSnapshot -TtlSec $TelemetryCacheTtlSec -CachePath $TelemetryCachePath `
        -IncludeMemory:$needLiveMemory -NoCacheWrite:$NoRecord
}
if ($liveNeeded) {
    if ($cpu -lt 0) { $cpu = [int]$liveSnapshot.CpuPercent }
    if ($cores -lt 0) { $cores = [int]$liveSnapshot.LogicalCpus }
    $basePids = @(Get-DispatchSortedPids $baseline.Pids)
    if ($null -ne $liveSnapshot) {
        # Wave = heavy processes NOT present in the idle baseline PID snapshot
        $wave = @(Get-DispatchSortedWave @($liveSnapshot.AllHeavy | Where-Object { $basePids -notcontains [int]$_.ProcessId }))
    }
    else {
        $allHeavy = @(Get-DispatchLiveHeavyProcesses)
        $wave = @(Get-DispatchSortedWave @($allHeavy | Where-Object { $basePids -notcontains [int]$_.ProcessId }))
    }
    # T541 / #695 items 1+2: idle-tree filter + waiter/self exclusion. Fan-out
    # risk is ACTIVE threads, not idle windows: trees below the CPU-activity
    # floor are excluded from the counted wave (reported via waveProcessTreesIdle)
    # and pollers/waiters never pin the threshold they wait on. Injected
    # snapshots/overrides never reach here with sampling (replays stay hermetic).
    $waveIdleCount = 0
    $waveActive = @($wave)
    if (-not $NoIdleFilter -and $IdleSampleSec -gt 0) {
        $wave = @(Measure-DispatchWaveCpuDelta -Wave $wave -IdleSampleSec $IdleSampleSec)
        $activity = Split-DispatchWaveActivity -Wave $wave -IdleSampleSec $IdleSampleSec -IdleCpuFloorPercent $IdleCpuFloorPercent -IgnorePids $IgnorePids -GatePid $PID
        $waveActive = @($activity.Active)
        $waveIdleCount = @($activity.Idle).Count
    }
    else {
        # No CPU sampling: still apply waiter/self exclusion (pure PID filter).
        $waveActive = @((Split-DispatchWaveActivity -Wave $wave -IdleSampleSec 0 -IgnorePids $IgnorePids -GatePid $PID).Active)
    }
    $waveIdleDominant = (@($waveActive).Count -eq 0) -and (@($wave).Count -gt 0)
    if ($waveCount -lt 0) { $waveCount = @($waveActive).Count }
    if ($waveThreads -lt 0) {
        $sum = 0
        foreach ($w in @($waveActive)) { $sum += [int]$w['ThreadCount'] }
        $waveThreads = [int]$sum
    }
}
if ($cpu -lt 0) { $cpu = 0 }
if ($cores -lt 1) { $cores = 1 }
if ($waveCount -lt 0) { $waveCount = 0 }
if ($waveThreads -lt 0) { $waveThreads = 0 }

# Memory-pressure sample (T447 / #541): explicit overrides win, then snapshot
# fields (old snapshots: absent -> -1), then live probing. Live memory probing
# runs only for a fully live sample (no snapshot, no sample overrides): once the
# caller injects any part of the sample, the sample is treated as complete so
# replays and tests stay deterministic.
$pagesIn = $PagesInputPerSec
$availMB = $AvailableMB
$totalMB = $TotalMB
$compMB = $MemoryCompressionMB
if ($snapshot) {
    if ($pagesIn -lt 0) { $pagesIn = [int]$snapshot.PagesInputPerSec }
    if ($availMB -lt 0) { $availMB = [int]$snapshot.AvailableMB }
    if ($totalMB -lt 0) { $totalMB = [int]$snapshot.TotalMB }
    if ($compMB -lt 0) { $compMB = [int]$snapshot.MemoryCompressionMB }
}
if ((-not $sampleInjected) -and ($pagesIn -lt 0 -or $availMB -lt 0 -or $totalMB -lt 0 -or $compMB -lt 0)) {
    $memLive = if ($null -ne $liveSnapshot) { $liveSnapshot } else { Get-DispatchMemoryLive }
    if ($pagesIn -lt 0) { $pagesIn = [int]$memLive.PagesInputPerSec }
    if ($availMB -lt 0) { $availMB = [int]$memLive.AvailableMB }
    if ($totalMB -lt 0) { $totalMB = [int]$memLive.TotalMB }
    if ($compMB -lt 0) { $compMB = [int]$memLive.MemoryCompressionMB }
}

# If overrides/snapshot gave counts but no wave list, keep wave as empty list (deterministic).
$wave = @(Get-DispatchSortedWave $wave)

$baselineRefreshed = $false
$baselineRefreshReason = ''
if ($RefreshBaseline) {
    $refresh = Get-DispatchBaselineRefresh -Path $BaselinePath -WaveProcs $waveCount -MaxAgeMin $MaxBaselineAgeMin -Now $nowT -WaveIdleDominant $waveIdleDominant -Force:$Force
    $baselineRefreshReason = $refresh.Reason
    if ($refresh.ShouldRefresh) {
        if ($NoRecord) {
            $baselineRefreshReason = "$($refresh.Reason); refresh skipped (-NoRecord)"
        } else {
            $pids = $null
            if ($snapshot -and @($snapshot.BaselinePids).Count -gt 0) { $pids = @(Get-DispatchSortedPids $snapshot.BaselinePids) }
            elseif ($snapshot) { $pids = @(Get-DispatchSortedPids @($snapshot.Wave | ForEach-Object { $_.ProcessId })) }
            else { $pids = @(Get-DispatchLivePids) }
            Write-DispatchBaseline -Path $BaselinePath -Pids $pids -Now $nowT | Out-Null
            $baseline = Read-DispatchBaseline -Path $BaselinePath
            $baselineRefreshed = $true
            if ($Force.IsPresent -and $waveCount -gt 0) { $baselineRefreshReason = 'refreshed (forced, #695)' }
            elseif ($waveIdleDominant) { $baselineRefreshReason = 'refreshed (idle-dominated wave, #695)' }
            else { $baselineRefreshReason = 'refreshed' }
        }
    }
}

if ($Lightweight -and $ChildKind -and (($ChildKind -join ',') -ne 'light')) { throw '-Lightweight requires -ChildKind light (no heavy-child exemption)' }
$decision = Invoke-DispatchThrottleDecision -CpuPercent $cpu -WaveProcs $waveCount -WaveThreads $waveThreads `
    -LogicalCpus $cores -ChildKind $gateChildKind -MaxLoadPercent $effectiveMaxLoadPercent -MaxWaveProcs $effectiveMaxWaveProcs `
    -StaggerSec $effectiveStaggerSec -HoldDelaySec $effectiveHoldDelaySec -Lightweight:$Lightweight -DispatchExempt:$DispatchExempt -RampWindowSec $effectiveRampWindowSec `
    -RampCpuDelta $effectiveRampCpuDelta -RampThreadsDelta $effectiveRampThreadsDelta -StatePath $StatePath -Now $nowT -NoRecord:$NoRecord `
    -PagesInputPerSec $pagesIn -AvailableMB $availMB -TotalMB $totalMB -MemoryCompressionMB $compMB `
    -ThrashPageInPerSec $ThrashPageInPerSec -ThrashFreePercent $ThrashFreePercent -ThrashFreeMB $ThrashFreeMB `
    -ThrashCompressionMB $ThrashCompressionMB -ThrashHoldDelaySec $ThrashHoldDelaySec `
    -SustainedSamples $SustainedSamples -SustainedCpuPercent $SustainedCpuPercent -SustainedWindowSec $SustainedWindowSec `
    -MaxThreadsPerCpu $MaxThreadsPerCpu -SustainedHoldDelaySec $SustainedHoldDelaySec -RatioHoldDelaySec $RatioHoldDelaySec `
    -TaskWeight $effectiveTaskWeight -ReservationId $ReservationId -ReservationTtlSec $ReservationTtlSec `
    -HeavyReserveRamMB $HeavyReserveRamMB -HeavyThreadFactor $HeavyThreadFactor -HeavyThreadHardFactor $HeavyThreadHardFactor `
    -LightExtremeCpuPercent $LightExtremeCpuPercent -LightSafetyFreeMB $LightSafetyFreeMB -LightSafetyFreePercent $LightSafetyFreePercent `
    -LightStaggerSec $LightStaggerSec -LockTimeoutMs $LockTimeoutMs

$topWave = @($waveActive | Select-Object -First 5 | ForEach-Object {
    [ordered]@{
        ProcessId   = [int]$_.ProcessId
        Name        = [string]$_.Name
        ThreadCount = [int]$_.ThreadCount
        MB          = [int]$_.MB
    }
})

$result = [ordered]@{
    at                    = $decision.At
    verdict               = $decision.Verdict
    boardScopePath        = $gateBoardScopePath
    boardScopeSource      = $gateBoardScopeSource
    boardScopeWarning     = $gateBoardScopeWarning
    boardMaxParallel      = [int]$gateBoardMaxParallel
    cpuPercent            = $decision.CpuPercent
    logicalCpus           = $decision.LogicalCpus
    baselinePids          = @($baseline.Pids).Count
    baselineCapturedAt    = (Format-DispatchTimestamp $baseline.CapturedAt)
    baselineRefreshed     = [bool]$baselineRefreshed
    baselineRefreshReason = $baselineRefreshReason
    waveProcessTrees      = $decision.WaveProcs
    waveProcessTreesIdle  = $waveIdleCount
    waveThreads           = $decision.WaveThreads
    childKinds            = @($decision.ChildKinds)
    childThreads          = $decision.ChildThreads
    costClass             = $decision.CostClass
    taskClass             = $decision.TaskClass
    predictedCpuThreads   = $decision.PredictedCpuThreads
    predictedRamMB        = $decision.PredictedRamMB
    gpuLocal              = [bool]$decision.GpuLocal
    taskWeightSource      = $decision.TaskWeightSource
    remoteWave            = [bool]$RemoteWave
    remoteWaveApplied     = [bool]$remoteWaveApplied
    remoteWaveReason      = $remoteWaveReason
    thresholds            = [ordered]@{
        maxLoadPercent   = [int]$effectiveMaxLoadPercent
        maxWaveProcs     = [int]$effectiveMaxWaveProcs
        staggerSec       = [int]$effectiveStaggerSec
        holdDelaySec     = [int]$effectiveHoldDelaySec
        rampWindowSec    = [int]$effectiveRampWindowSec
        rampCpuDelta     = [int]$effectiveRampCpuDelta
        rampThreadsDelta = [int]$effectiveRampThreadsDelta
    }
    reservationId         = $decision.ReservationId
    reservationExpiresAt  = $decision.ReservationExpiresAt
    activeHeavyReservations = $decision.ActiveHeavyReservations
    activeHeavyThreads    = $decision.ActiveHeavyThreads
    heavyThreadHeadroomCap = $decision.HeavyThreadHeadroomCap
    heavyThreadHardCap    = $decision.HeavyThreadHardCap
    recommendedDelaySec   = $decision.RecommendedDelaySec
    cooldownRemainingSec  = $decision.CooldownRemainingSec
    rampUp                = [bool]$decision.RampUp
    rampDeltaThreads      = $decision.RampDeltaThreads
    rampDeltaCpu          = $decision.RampDeltaCpu
    pagesInputPerSec      = $decision.PagesInputPerSec
    availableMB           = $decision.AvailableMB
    totalMB               = $decision.TotalMB
    freeMemoryPercent     = $decision.FreeMemoryPercent
    memoryCompressionMB   = $decision.MemoryCompressionMB
    memoryThrash          = [bool]$decision.MemoryThrash
    threadsPerCpu         = $decision.ThreadsPerCpu
    consecutiveHighSamples = $decision.ConsecutiveHighSamples
    sustainedHold         = [bool]$decision.SustainedHold
    ratioHold             = [bool]$decision.RatioHold
    statePath             = $StatePath
    stateCorrupt          = [bool]$decision.StateCorrupt
    stateWriteError       = $decision.StateWriteError
    reason                = $decision.Reason
    modelDriftWarn        = $script:modelDriftWarn
    agentPinStatus        = $(if ($script:agentPinAdvisory) { 'ADVISORY' } else { 'PASS' })
    agentPinAdvisory      = $script:agentPinAdvisory
    # T1236 (#1366 D2): enforcement observability - reports surface on the GO
    # path too, not only on BLOCK, so callers can see which policy was active.
    high_privacy          = $hpGateReport
    role_pool             = $gateRoleReport
    topWave               = @($topWave)
}

# =========================================================================
# Dispatch queue handling (T366 / #453)
# =========================================================================
$exitCode = if ($decision.Verdict -ne 'GO') { 2 } else { 0 }
$queueMode = $Enqueue -or $Dequeue -or $NextQueued -or $QueueStatus -or ($CancelTicket -ne '')

if ($QueueStatus) {
    $sorted = @(Get-DispatchQueueSortedTickets -Tickets $queueState.Tickets)
    $head = $null
    if ($sorted.Count -gt 0) { $head = $sorted[0] }
    $releaseReady = $false
    if ($head) { $releaseReady = ($decision.Verdict -eq 'GO') }
    $oldestAge = Get-DispatchQueueOldestAgeSec -State $queueState -Now $nowT
    $ticketList = @()
    for ($i = 0; $i -lt $sorted.Count; $i++) {
        $t = $sorted[$i]
        $ticketList += [ordered]@{
            position  = ($i + 1)
            seq       = [int]$t.seq
            id        = [string]$t.id
            ticket    = [string]$t.ticket
            childKind = [string]$t.childKind
            priority  = [int]$t.priority
            timestamp = (Format-DispatchTimestamp $t.timestamp)
            briefHash = $t.briefHash
        }
    }
    $result = [ordered]@{
        at             = $decision.At
        verdict        = 'OK'
        queueDepth     = $sorted.Count
        oldestAgeSec   = $oldestAge
        releaseReady   = [bool]$releaseReady
        queuePath      = $QueuePath
        stateCorrupt   = [bool]$queueState.Corrupt
        tickets        = @($ticketList)
    }
    $exitCode = 0
}
elseif ($CancelTicket -ne '') {
    $removed = 0
    if (-not $NoRecord) {
        $removed = Remove-DispatchQueueTicketById -State $queueState -Id $CancelTicket
        Write-DispatchQueue -Path $QueuePath -State $queueState
    } else {
        foreach ($t in @($queueState.Tickets)) {
            if ([string]$t.id -eq $CancelTicket -or [string]$t.ticket -eq $CancelTicket) { $removed++ }
        }
    }
    $result = [ordered]@{
        at           = $decision.At
        verdict      = 'OK'
        cancelled    = $CancelTicket
        removed      = $removed
        queueDepth   = @($queueState.Tickets).Count
        queuePath    = $QueuePath
        stateCorrupt = [bool]$queueState.Corrupt
    }
    $exitCode = 0
}
elseif ($dequeueMode) {
    if (@($queueState.Tickets).Count -eq 0) {
        $result = [ordered]@{
            at         = $decision.At
            verdict    = 'GO'
            released   = @()
            queueDepth = 0
            queuePath  = $QueuePath
        }
        $exitCode = 0
    } elseif ($decision.Verdict -eq 'GO') {
        if (-not $NoRecord) {
            $head = Remove-DispatchQueueHead -State $queueState
            Write-DispatchQueue -Path $QueuePath -State $queueState
        } else {
            $sorted = @(Get-DispatchQueueSortedTickets -Tickets $queueState.Tickets)
            $head = if ($sorted.Count -gt 0) { $sorted[0] } else { $null }
        }
        $released = @()
        if ($head) { $released = @([string]$head.ticket) }
        $result = [ordered]@{
            at         = $decision.At
            verdict    = 'GO'
            released   = @($released)
            queueDepth = @($queueState.Tickets).Count
            queuePath  = $QueuePath
        }
        $exitCode = 0
    } else {
        $result = [ordered]@{
            at         = $decision.At
            verdict    = 'HOLD'
            released   = @()
            queueDepth = @($queueState.Tickets).Count
            queuePath  = $QueuePath
            reason     = $decision.Reason
        }
        $exitCode = 2
    }
}
elseif ($Enqueue) {
    if ($decision.Verdict -eq 'GO') {
        $result['queueDepth'] = @($queueState.Tickets).Count
        $exitCode = 0
    } else {
        if ($NoRecord) {
            $result['verdict'] = 'QUEUED'
            $result['ticket'] = $Ticket
            $result['queuePosition'] = $(if ((Get-DispatchQueuePosition -State $queueState -Id $Ticket) -gt 0) { (Get-DispatchQueuePosition -State $queueState -Id $Ticket) } else { @($queueState.Tickets).Count + 1 })
            $result['estimatedWaitSec'] = $decision.RecommendedDelaySec
            $result['queueDepth'] = @($queueState.Tickets).Count
            $result['queuePath'] = $QueuePath
            $exitCode = 3
        } elseif (@($queueState.Tickets).Count -ge $MaxQueue) {
            $result['verdict'] = 'HOLD'
            $result['ticket'] = $Ticket
            $result['queueDepth'] = @($queueState.Tickets).Count
            $result['queuePath'] = $QueuePath
            $result['reason'] = "queue full ($MaxQueue)"
            $exitCode = 2
        } else {
            $added = Add-DispatchQueueTicket -State $queueState -Id $Ticket -Ticket $Ticket -ChildKind ($gateChildKind -join '+') -Priority $Priority -Now $nowT -BriefHash $(if ($BriefHash) { $BriefHash } else { $null })
            if ($null -ne $added) {
                Write-DispatchQueue -Path $QueuePath -State $queueState
            }
            $pos = Get-DispatchQueuePosition -State $queueState -Id $Ticket
            $result['verdict'] = 'QUEUED'
            $result['ticket'] = $Ticket
            $result['queuePosition'] = $pos
            $result['estimatedWaitSec'] = $decision.RecommendedDelaySec
            $result['queueDepth'] = @($queueState.Tickets).Count
            $result['queuePath'] = $QueuePath
            $exitCode = 3
        }
    }
}

Write-ModelDriftWarn
Write-AgentPinAdvisory

if ($Json) {
    $jsonText = ConvertTo-DispatchCanonicalJson -Object $result -Depth 6
    $enc = New-Object System.Text.UTF8Encoding($false)
    $bytes = $enc.GetBytes($jsonText)
    $stream = [System.Console]::OpenStandardOutput()
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
}
else {
    "[$($result.verdict)] cpu=$($result.cpuPercent)% cores=$($result.logicalCpus) waveTrees=$($result.waveProcessTrees) waveThreads=$($result.waveThreads) baseline=$($result.baselinePids) child=$($result.costClass) delay=$($result.recommendedDelaySec)s cooldown=$($result.cooldownRemainingSec)s - $($result.reason)"
    foreach ($h in @($result.topWave)) { "  pid=$($h.ProcessId) $($h.Name) threads=$($h.ThreadCount) $($h.MB)MB" }
    if ($result.stateWriteError) { "  state write error: $($result.stateWriteError)" }
}

if ($Wait -and $decision.Verdict -eq 'GO' -and $decision.RecommendedDelaySec -gt 0) {
    Start-Sleep -Seconds ([Math]::Min($decision.RecommendedDelaySec, $StaggerSec * 2))
}
exit $exitCode


