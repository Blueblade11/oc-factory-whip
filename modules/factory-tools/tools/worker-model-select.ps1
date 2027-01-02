<#
.SYNOPSIS
    Dispatch-time selector for worker model allocation: free-model rotation plus a
    host-profile-driven fallback chain (portable; no host identity in this file).

.DESCRIPTION
    This shipped selector names NO provider, model, endpoint, port, key path or
    user path. Every host-specific slot comes from a host profile JSON (or from
    the explicit parameters below), so the same code runs on any inference stack.

    Host profile resolution (first match wins):
      1. -HostProfilePath <file>
      2. $env:OPENCODE_FACTORY_HOST_PROFILE
      3. <repo>/docs/host-profiles/host-profile.json
      4. <repo>/orchestration/state/host-profile.json   (live user state)
      5. <home>/.config/opencode/adapters/worker-model-host-profile.json
         (explicitly installed adapter; optional)

    Host profile schema (every key optional; unknown keys are ignored):
      {
        "schema_version": "1.0",
        "name": "<informational label>",
        "free_rotation": { "providers": ["<provider>", ...] },
        "chains": {
          "depth1":     ["<provider/model>", ...],
          "depth2":     ["<provider/model>", ...],
          "escalation": ["<provider/model>", ...]
        },
        "tiers": { "<provider/model>": "<label>" },
        "local": {
          "url": "<base url of the local inference server>",
          "api_key_file": "<path; read only for the advisory probe, never logged>",
          "providers": ["<provider>", ...],
          "gpu_providers": ["<provider>", ...],       (optional, T588: opt-in only)
          "resident_providers": ["<provider>", ...]   (optional, T588: resident-safe local)
        },
        "provider_health": {
          "providers": { "<probe key>": "<provider>" },
          "gate": { "<probe key>": ["<provider>", ...] }
        }
      }

    Chains (the policy shape; the concrete models are host data):
      Depth 1 (subagent dispatched by the orchestrator / top level):
        free models in rotation -> chains.depth1
      Depth 2 (child spawned by a level-1 worker):
        chains.depth2
      Escalation (-Escalation, hard engineering only):
        chains.escalation

    Free models are the eligible + fresh entries of the infinite-quota
    registry, cycled by a durable rotation cursor (default
    orchestration/state/worker-model-rotation.json, gitignored).
    free_rotation.providers is optional: absent -> every provider in the
    registry rotates; present -> only those providers rotate. An entry's
    provider falls back to the registry-level "provider" field.

    Prints JSON with an ordered candidate chain. `selected_model` is the first
    candidate (pass it as the subagent tool's `model`); on a rate limit
    (429/quota), a dispatch timeout, or model/provider failure the orchestrator
    swaps to the next entry in `fallback_chain` and retries the same brief IN
    THE SAME subagent session (D-224: resume with the recorded sessionID, never
    a fresh worker unless resumption is impossible). A failed model is NEVER
    retried in the same rotation: mark it with `-ExcludeModel`, or let
    worker-rate-limit-check.ps1 cool it off (the selector omits cooling
    models). Record every swap (model, reason, timestamp) in the task journal;
    `-RecordPath` keeps a selector audit trail.

    `-ExcludeLocalModels` is a read-only maintenance switch: it drops every
    model of a local provider (host profile local.providers) from the chain for
    this dispatch (default OFF = chain unchanged). It never loads, unloads,
    restarts or stops any inference server; the advisory health probe is
    skipped entirely while it is ON.

    DeepSeek peak-price gate (#304): the selector evaluates the DeepSeek UTC
    schedule from gate-config.json (single source of truth; CN holidays exempt,
    windows start-inclusive/end-exclusive) and OMITS every DeepSeek model from
    ALL emitted chains (rotation, depth 1/2, escalation) during peak windows.
    Off-peak/holidays DeepSeek stays allowed. Fail closed: a corrupt/missing
    gate config or holiday calendar blocks DeepSeek (it is never silently
    allowed). The decision is reported in `deepseek_gate`.

    Pre-dispatch provider health + circuit breaker (T331, #399): the selector
    dot-sources provider-health-probe.ps1 and uses its cached parallel liveness
    probes. The probe endpoints are the probe tool's own configuration; the
    host profile maps probe keys to providers and declares which providers are
    gated by a probe (`provider_health.gate`). A gated candidate whose probe is
    unhealthy is removed from the chain with an explicit reason. A provider
    circuit opens after >=2 consecutive `provider.transport` failures
    (ECONNREFUSED/ENOTFOUND/EAI_AGAIN/5xx) within 5 minutes and only leaves
    `open` via a successful health probe (`open` -> `half-open` -> `closed`).
    HTTP 429 is NEVER a circuit failure (model-level cooldown lives in
    worker-model-cooldown.json). Output adds `provider_health` and
    `healthy_candidates`.

    Exits non-zero with tier 'none' when the chain is empty -> escalate.

    Model category buckets (T576, #756; owner policy 2026-12-25):
    Depth 1/2 subagents draw models from explicit category buckets:
      FREE  - free models of the active paid provider, populated live from the
              infinite-quota registry (worker-model-audit.ps1 refresh), rotated
              by the durable cursor; thinking variant LOW/NONE where available.
      CHEAP - approved paid cheap models (the cheap provider candidates in
              the bucket data file); thinking variant LOW/NONE where available.
      LOCAL - approved local models (local-resident + local llama.cpp/swap);
              thinking variant LOW/NONE where available (T915/#832 owner
              directive 2026-12-26: all model classes default low/none).
    Bucket data lives in a data file, NOT in this code: by default
      <RegistryDir>/model-category-buckets.json
    overridable with -CategoryBucketsPath and disabled with -NoCategoryBuckets.
    The file is the auditable approved-now list with a documented refresh
    procedure; FREE itself is dynamic (registry-driven). Bucket order comes from
    the file ("order", default free -> local -> cheap); FREE rotation still
    leads depth 1; escalation chains are NOT bucket-driven. When the buckets
    file is absent (e.g. fixtures) the legacy host-profile chains are used
    unchanged. Host profiles may opt out with model_categories.enabled=false or
    append bucket entries under model_categories.buckets.<category>.

    Thinking-variant defaults (T915 / #832 owner directive 2026-12-26: ALL
    models should be low or none reasoning where possible; raise to high/xhigh
    only when the owner explicitly directs): paid, free AND local bucket
    candidates are emitted with a '#none' or '#low' suffix (e.g.
    "provider/model#none") so the caller can pass the emitted string straight
    to the subagent model parameter and keep reasoning cost down; a model with
    no thinking variants exposed is emitted as-is. The selector defensively
    coerces any stale high/xhigh/max/medium default_variant to none/low (or
    drops it when no none/low variant exists); an explicit inline '#variant'
    in the bucket data is preserved as an override. Availability: a local candidate
    whose provider is health-gated/circuit-open or whose advisory endpoint probe
    reports unreachable is skipped with an explicit reason and the chain
    continues (graceful degradation, never a hard fail).

    Provider deny policy (T962/#914 data-driven; T1117/#1100 restores the
    opencode deny): buckets.provider_policy.denied_providers is the single deny
    list. The opencode umbrella provider is denied by default there
    (`opencode/*` models are excluded), matching the earlier #756 policy
    correction (2026-12-25). With no provider_policy no provider is denied.

    Owner provider rule (issue #756 correction 2026-12-25 + clarification
    2026-12-26): the ACTIVE DeepSeek path is the `vercel` provider ONLY - DeepSeek
    never routes through the paid provider (paid-provider DeepSeek candidates
    are removed and defensively dropped). Standalone `deepseek/*` entries are retained as
    INACTIVE fallback metadata in the bucket file (emergency use only) and are
    emitted only when the caller passes -AllowStandaloneDeepseek; by default
    they are never selected nor placed in fallback_chain. Primary cheap DeepSeek
    is vercel/deepseek/deepseek-v4.1-flash with thinking #none.

    Output JSON adds (additive; selected_model + fallback_chain unchanged):
      selected_category     - category label of selected_model (or null)
      candidates            - ordered [{ model, base_model, category, variant }]
      candidate_categories  - map base_model -> category for emitted candidates
      category_buckets      - { enabled, path, order, free[], cheap[], local[] }

    Deterministic resident safeguard (T588, #785): GPU-spawning local candidates
    are OPT-IN only (-AllowLocalGpu) and residency-safe. A candidate is treated
    as GPU-spawning local when its bucket entry is flagged gpu_local, when the
    host profile declares it under local.gpu_providers, when it is a local
    provider outside local.resident_providers, or when another local model is
    currently loaded on the local endpoint. Without -AllowLocalGpu these
    candidates are excluded with a resident_conflict reason. Even with
    -AllowLocalGpu they are emitted only when the local /v1/models probe proves
    no local model is currently loaded (fail closed when residency cannot be
    verified), and a candidate that would replace a loaded resident model is
    excluded. Output JSON adds `resident_conflict` { checked, endpoint,
    loaded_models, gpu_local_opt_in, excluded, reason } (additive; normal
    selections keep selected_model + fallback_chain contract). Read-only probe:
    never loads, unloads, starts or stops any inference server.
#>
[CmdletBinding()]
param(
    [ValidateSet(1, 2)]
    [int]$Depth = 1,
    [switch]$Escalation,                  # hard-engineering escalation chain (overrides depth chain)
    [string]$RegistryDir = 'docs/registries/worker-models',
    [string]$HostProfilePath = $null,      # host identity record (see .DESCRIPTION; no default host pins)
    [switch]$NoHostProfile,                # T1127 (#1127): hermetic tests: skip env + implicit host-profile discovery (fail closed with -HostProfilePath/env)
    [string]$Now = $null,
    [string]$LocalUrl = $null,            # local inference base URL (default: host profile local.url)
    [string]$LocalApiKeyFile = $null,     # key file for the advisory probe (default: host profile local.api_key_file)
    [int]$TimeoutSec = 5,
    [string]$LocalModelsFixturePath = $null,   # fixture for the local /v1/models probe (tests)
    [switch]$ProbeLocal,                 # advisory local reachability probe (does not block dispatch)
    [string]$RecordPath = $null,
    [string]$RotationStatePath = $null,
    [string]$CooldownStatePath = $null,   # default orchestration/state/worker-model-cooldown.json (rate-limit cool-off)
    [switch]$NoRotationAdvance,           # read-only preview: do not advance the rotation cursor
    [switch]$SkipLocalProbe,              # skip the advisory local probe
    [switch]$ExcludeLocalModels,          # read-only maintenance switch: drop local-provider models from the chain
    [string]$GateConfigPath = '',        # DeepSeek peak-price gate config (default: gate-config.json in the repo/adapter layout)
    [string]$ProviderHealthStatePath = $null,       # default orchestration/state/worker-model-health.json (probe cache + circuit state)
    [string]$ProviderHealthFixturePath = $null,     # deterministic health fixture (no live network)
    [string]$RecordTransportFailure = '',           # record a provider.transport failure for <provider/model|provider>
    [string]$TransportFailureReason = '',           # ECONNREFUSED / ENOTFOUND / EAI_AGAIN / provider.transport / 5xx
    [int]$TransportFailureStatus = 0,               # HTTP status (5xx opens circuit; 429 never does)
    [string[]]$ExcludeModel = @(),
    [string]$CategoryBucketsPath = '',              # category buckets JSON (default: <RegistryDir>/model-category-buckets.json)
    [switch]$NoCategoryBuckets,                     # legacy mode: no category buckets, no thinking-variant rewrite
    [switch]$AllowStandaloneDeepseek,               # opt-in: activate standalone deepseek/* fallback entries (inactive by default)
    [switch]$AllowLocalGpu,                         # T588 (#785): explicit opt-in for GPU-spawning local candidates (residency-safe; requires verified no loaded resident)
    [string]$ResidentModelsFixturePath = '',        # T588 (#785): optional local /v1/models JSON fixture for residency tests (no network)
    [string]$PaidRoutingPolicyPath = '',             # T920 (#837): paid routing policy JSON (default: docs/registries/worker-models/paid-routing-policy.json)
    [string]$PaidRoutingStatePath = '',              # T920 (#837): per-task/session paid budget state JSON (default: orchestration/state/paid-routing-budget-state.json)
    [string]$PaidRoutingDbPath = '',                 # T920 (#837): opencode sqlite DB for budget checks (default: ~/.local/share/opencode/opencode.db)
    [string]$PaidRoutingSessionId = '',              # T920 (#837): session id for per-session paid budget
    [string]$PaidRoutingTaskId = '',                 # T920 (#837): task id for per-task paid budget
    [string]$PaidSpendLedgerPath = '',               # T1105 (#1080): UTC-day paid spend ledger JSON (default: orchestration/state/paid-spend-ledger.json)
    [Nullable[long]]$PaidRoutingNowMs = $null,       # T920 (#837): test seam for budget window
    [switch]$NoPaidRoutingGuard,                     # T920 (#837): disable paid routing guard (emergency/test only)
    # T1108 (#1084): high-privacy (D-247) + role-pool enforcement (fail closed)
    [switch]$HighPrivacy,                            # force high-privacy dispatch policy (on-prem local / verified-ZDR only)
    [string]$Project = '',                           # project path or id; matched against the high-privacy project allowlist
    [string]$HighPrivacyPolicyPath = '',             # default <repo>/docs/registries/high-privacy-dispatch.json
    [string]$Role = '',                              # optional role ('verifier'|'explorer'); restrict chain to role-model-pool allowed_candidates (cooldown-aware; T1236/#1366 D5 - same view as tools/dispatch-gate.ps1)
    [string]$RolePoolPath = '',                      # default <repo>/docs/registries/role-model-pool.json
    [string]$RolePoolScriptPath = ''                 # default <repo>/tools/role-model-pool.ps1
)

$ErrorActionPreference = 'Stop'

# Shared paid-spend ledger helper (T1114/#1097): lock, tolerant read, atomic
# write and last_drop record shared with paid-routing-guard.ps1. Fail closed
# if the module file is missing.
$paidLedgerLibPath = Join-Path $PSScriptRoot 'paid-spend-ledger-lib.ps1'
if (-not (Test-Path -LiteralPath $paidLedgerLibPath -PathType Leaf)) { throw "paid-spend ledger lib not found: $paidLedgerLibPath" }
. $paidLedgerLibPath

function Get-UtcNow {
    if ($Now) { return [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) }
    return [DateTime]::UtcNow
}
function Iso([DateTime]$d) { $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }

function Test-Fresh {
    param([object]$Timestamp, [DateTime]$NowUtc, [int]$MaxAgeDays)
    if (-not $Timestamp) { return $false }
    try {
        if ($Timestamp -is [datetime]) {
            $dt = ([DateTime]$Timestamp).ToUniversalTime()
        } else {
            $dt = [DateTime]::Parse([string]$Timestamp, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
        }
        return (($NowUtc - $dt).TotalDays -le $MaxAgeDays)
    } catch { return $false }
}

function Get-JsonPropertyValue {
    # PS 5.1 / 7 safe property read on a PSCustomObject (never throws).
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $null
}

function Import-ModelPinValidation {
    # T464 (#589): load the read-only pin validator WITHOUT clobbering this
    # script's parameters. Dot-sourcing inside a function isolates the helper's
    # param() block to the function's local scope; its functions are then lifted
    # into script scope for use on free-rotation candidates.
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
    . $Path
    foreach ($fn in @('Get-PinUtcNow', 'Resolve-PinRegistryDir', 'Test-PinDeprecatedOrDisabled', 'Test-ModelPin')) {
        $cmd = Get-Command -Name $fn -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.CommandType -eq 'Function') {
            Set-Item -LiteralPath "function:script:$fn" -Value $cmd.ScriptBlock
        }
    }
    return ($null -ne (Get-Command Test-ModelPin -ErrorAction SilentlyContinue))
}

function Import-HighPrivacyPolicyHelper {
    # T1108 (#1084): load the high-privacy policy helpers WITHOUT clobbering
    # this script's parameters (dot-source inside a function = local scope),
    # then lift the helper functions into script scope.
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

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    # module source layout: <repo>/modules/factory-tools/tools -> <repo>
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
if (-not $RotationStatePath) { $RotationStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-rotation.json' }
if (-not $ProviderHealthStatePath) { $ProviderHealthStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-health.json' }
elseif (-not [System.IO.Path]::IsPathRooted($ProviderHealthStatePath)) {
    $cwdHealth = Join-Path (Get-Location).Path $ProviderHealthStatePath
    if (Test-Path -LiteralPath $cwdHealth) { $ProviderHealthStatePath = $cwdHealth }
    else { $ProviderHealthStatePath = Join-Path $repoRoot $ProviderHealthStatePath }
}

if (-not [System.IO.Path]::IsPathRooted($RegistryDir)) {
    $cwdCandidate = Join-Path (Get-Location).Path $RegistryDir
    $repoCandidate = Join-Path $repoRoot $RegistryDir
    $registryDirExplicit = $PSBoundParameters.ContainsKey('RegistryDir')
    if ($registryDirExplicit) {
        # Caller explicitly passed a relative RegistryDir: honour cwd-first resolution.
        if (Test-Path -LiteralPath $cwdCandidate) {
            $RegistryDir = $cwdCandidate
        } elseif (Test-Path -LiteralPath $repoCandidate) {
            $RegistryDir = $repoCandidate
        } else {
            $RegistryDir = $cwdCandidate
        }
    } else {
        # Default: resolve from the script's repo root so a stale checkout cwd cannot
        # shadow the authoritative registry (issue #1351 / T1194).
        if (Test-Path -LiteralPath $repoCandidate) {
            $RegistryDir = $repoCandidate
        } elseif (Test-Path -LiteralPath $cwdCandidate) {
            $RegistryDir = $cwdCandidate
        } else {
            $RegistryDir = $repoCandidate
        }
    }
}

$utc = Get-UtcNow
$checkedAt = Iso $utc

# --- host profile: the ONLY place host identity enters this tool ---------------
# A shipped default has no provider/model/endpoint/key path; a host installs a
# profile (or passes the explicit parameters above).
$hostProfileInfo = [ordered]@{ path = $null; name = $null; loaded = $false; error = $null }
$hostProfile = $null
$profilePath = $HostProfilePath
$profileExplicit = [bool]$HostProfilePath
if ($NoHostProfile) {
    # T1127 (#1127): hermetic no-profile tests must not resolve a real host
    # profile from $HOME or the repo state paths. Combining the opt-out with an
    # explicit profile is contradictory: fail closed.
    if ($profileExplicit -or $env:OPENCODE_FACTORY_HOST_PROFILE) {
        Write-Error '-NoHostProfile cannot be combined with -HostProfilePath or OPENCODE_FACTORY_HOST_PROFILE'
        exit 2
    }
} elseif (-not $profilePath -and $env:OPENCODE_FACTORY_HOST_PROFILE) {
    $profilePath = [string]$env:OPENCODE_FACTORY_HOST_PROFILE
    $profileExplicit = $true
}
if (-not $profilePath -and -not $NoHostProfile) {
    # T1104: prefer USERPROFILE so a test/CI harness that isolates the home via
    # USERPROFILE is honoured on Windows PowerShell 5.1 too ($HOME is fixed at
    # startup there and cannot be overridden from inside a process).
    $homeDir = $env:USERPROFILE
    if ([string]::IsNullOrWhiteSpace($homeDir)) { $homeDir = $HOME }
    if ([string]::IsNullOrWhiteSpace($homeDir)) { $homeDir = [Environment]::GetFolderPath('UserProfile') }
    $profileCandidates = @(
        (Join-Path $repoRoot 'docs\host-profiles\host-profile.json'),
        (Join-Path $repoRoot 'orchestration\state\host-profile.json')
    )
    if (-not [string]::IsNullOrWhiteSpace($homeDir)) {
        $profileCandidates += (Join-Path $homeDir '.config\opencode\adapters\worker-model-host-profile.json')
    }
    foreach ($candidate in $profileCandidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $profilePath = $candidate; break }
    }
}
if ($profilePath) {
    $hostProfileInfo.path = $profilePath
    try {
        if (-not (Test-Path -LiteralPath $profilePath -PathType Leaf)) { throw "host profile not found: $profilePath" }
        $profileRaw = [System.IO.File]::ReadAllText($profilePath)
        if ([string]::IsNullOrWhiteSpace($profileRaw)) { throw "host profile is empty: $profilePath" }
        $hostProfile = $profileRaw | ConvertFrom-Json
        $hostProfileInfo.loaded = $true
        $hostProfileInfo.name = Get-JsonPropertyValue $hostProfile 'name'
    } catch {
        $hostProfile = $null
        $hostProfileInfo.error = "$($_.Exception.Message)"
        if ($profileExplicit) {
            # An explicitly requested profile that cannot be read is a hard
            # error: never dispatch on a partial understanding of it.
            $failReasons = @("host profile could not be loaded (explicitly requested): $($hostProfileInfo.error)")
            $failResult = [ordered]@{
                depth = $Depth
                escalation = [bool]$Escalation
                exclude_local_models = [bool]$ExcludeLocalModels
                host_profile = $hostProfileInfo
                selected_model = $null
                fallback_chain = @()
                selected_category = $null
                candidates = @()
                candidate_categories = [ordered]@{}
                category_buckets = [ordered]@{ enabled = $false; path = $null; order = @(); free = @(); cheap = @(); local = @() }
                resident_conflict = [ordered]@{ checked = $false; endpoint = $null; loaded_models = @(); gpu_local_opt_in = [bool]$AllowLocalGpu; excluded = @(); reason = $null }
                tier = 'none'
                rotation_index = $null
                rotation_count = 0
                reasons = @($failReasons)
                registry_evidence_timestamps = [ordered]@{}
                local_availability = [ordered]@{ endpoint = $null; reachable = $null }
                provider_health = [ordered]@{}
                healthy_candidates = @()
                cooldown_state = [ordered]@{ path = $CooldownStatePath; active = @() }
                deepseek_gate = $null
                paid_routing_guard = $null
                checked_at = $checkedAt
            }
            Write-Output ($failResult | ConvertTo-Json -Depth 20)
            exit 1
        }
    }
}

# --- host profile readers (each returns an empty default when absent) ---------
function Get-ProfileChain {
    # Ordered model-slot list of a named chain ('depth1' / 'depth2' / 'escalation').
    # Slots are strings or { "model": "..." } objects.
    param([string]$Name)
    $out = New-Object System.Collections.Generic.List[string]
    $chains = Get-JsonPropertyValue $hostProfile 'chains'
    $raw = Get-JsonPropertyValue $chains $Name
    foreach ($item in @($raw)) {
        if ($null -eq $item) { continue }
        if ($item -is [string]) {
            if ($item) { $out.Add($item) }
        } else {
            $m = [string](Get-JsonPropertyValue $item 'model')
            if ($m) { $out.Add($m) }
        }
    }
    return $out.ToArray()
}
function Get-FreeRotationProviders {
    $fr = Get-JsonPropertyValue $hostProfile 'free_rotation'
    $providers = Get-JsonPropertyValue $fr 'providers'
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($p in @($providers)) { if ($p) { $out.Add([string]$p) } }
    return $out.ToArray()
}
function Get-LocalProviderList {
    $local = Get-JsonPropertyValue $hostProfile 'local'
    $providers = Get-JsonPropertyValue $local 'providers'
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($p in @($providers)) { if ($p) { $out.Add([string]$p) } }
    return $out.ToArray()
}
function Get-LocalProfileProviders {
    # Optional host profile local.<Key> provider list (e.g. gpu_providers,
    # resident_providers). Absent -> empty array (no declaration).
    param([string]$Key)
    $local = Get-JsonPropertyValue $hostProfile 'local'
    $providers = Get-JsonPropertyValue $local $Key
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($p in @($providers)) { if ($p) { $out.Add([string]$p) } }
    return $out.ToArray()
}
function Test-OccupiedResidentStatus {
    # T588/T900 (#785): one occupied-status set across guard, dispatch-gate and
    # selector. A model in any of these states holds/claims GPU residency.
    param([string]$StatusValue)
    if ([string]::IsNullOrWhiteSpace($StatusValue)) { return $false }
    $v = $StatusValue.Trim().ToLowerInvariant()
    return (@('loaded', 'loading', 'active', 'resident', 'running') -contains $v)
}
function Get-LoadedResidentIds {
    # Occupied model ids from a local /v1/models response (data[] or models[];
    # occupied status set). Generic, no host names.
    param($Response)
    $ids = New-Object System.Collections.Generic.List[string]
    if ($null -eq $Response) { return @() }
    foreach ($listName in @('data', 'models')) {
        $list = Get-JsonPropertyValue $Response $listName
        if ($null -eq $list) { continue }
        foreach ($entry in @($list)) {
            if ($null -eq $entry) { continue }
            $id = [string](Get-JsonPropertyValue $entry 'id')
            if ([string]::IsNullOrWhiteSpace($id)) { continue }
            $st = Get-JsonPropertyValue $entry 'status'
            $val = ''
            if ($null -ne $st) { $val = [string](Get-JsonPropertyValue $st 'value') }
            if (Test-OccupiedResidentStatus $val) {
                if (-not ($ids -contains $id)) { $ids.Add($id) }
            }
        }
    }
    return @($ids.ToArray())
}
function Get-ProbeProviderMap {
    # probe key -> provider it represents (reporting + gating).
    $map = [ordered]@{}
    $ph = Get-JsonPropertyValue $hostProfile 'provider_health'
    $providers = Get-JsonPropertyValue $ph 'providers'
    if ($providers) {
        foreach ($p in $providers.PSObject.Properties) { $map[[string]$p.Name] = [string]$p.Value }
    }
    return $map
}
function Get-ProviderGateMap {
    # probe key -> providers whose candidates are dropped when that probe is unhealthy.
    $map = [ordered]@{}
    $ph = Get-JsonPropertyValue $hostProfile 'provider_health'
    $gate = Get-JsonPropertyValue $ph 'gate'
    if ($gate) {
        foreach ($p in $gate.PSObject.Properties) {
            $list = New-Object System.Collections.Generic.List[string]
            foreach ($v in @($p.Value)) { if ($v) { $list.Add([string]$v) } }
            $map[[string]$p.Name] = $list.ToArray()
        }
    }
    return $map
}
function Get-ProfileTier {
    param([string]$ModelId)
    $tiers = Get-JsonPropertyValue $hostProfile 'tiers'
    $tier = Get-JsonPropertyValue $tiers $ModelId
    if ($tier) { return [string]$tier }
    return 'fallback'
}

# --- DeepSeek peak-price gate (#304): hard-block DeepSeek in ALL chains during peak ---
# Single source of truth: gate-config.json + its holidaysPath
# (CN holiday exemption, start-inclusive/end-exclusive UTC windows). The gate is
# invoked through its CLI contract (JSON + exit code); it is NOT dot-sourced here
# because a dot-sourced param block would overwrite this script's parameters.
# Fail closed: if the schedule cannot be evaluated, DeepSeek is blocked, never
# silently allowed.
function Test-DeepSeekModelId {
    # Keep in sync with deepseek-peak-gate.ps1 (provider/model segment names DeepSeek).
    param([string]$ModelId)
    if ([string]::IsNullOrWhiteSpace($ModelId)) { return $false }
    return ($ModelId -match '(^|[/])deepseek([/.\-]|$)')
}
$deepseekGateScript = Join-Path $PSScriptRoot 'model-schedule\deepseek-peak-gate.ps1'
$deepseekAllowed = $false
$deepseekDecision = $null
try {
    if (-not (Test-Path -LiteralPath $deepseekGateScript -PathType Leaf)) {
        throw "DeepSeek peak gate not found: $deepseekGateScript"
    }
    $gateArgs = @{ AsOfUtc = $checkedAt }
    if (-not [string]::IsNullOrEmpty($GateConfigPath)) { $gateArgs['GateConfigPath'] = $GateConfigPath }
    $gateRaw = & $deepseekGateScript @gateArgs 2>&1
    $gateExit = $LASTEXITCODE
    $deepseekDecision = (($gateRaw | Out-String).Trim() | ConvertFrom-Json)
    if ($gateExit -eq 0) { $deepseekAllowed = [bool]$deepseekDecision.allowed }
    elseif ($gateExit -eq 3) { $deepseekAllowed = $false }
    else { throw "DeepSeek peak gate exited with unexpected code $gateExit" }
}
catch {
    $deepseekAllowed = $false
    $deepseekDecision = [pscustomobject]@{
        allowed          = $false
        reason_code      = 'gate_error'
        reason           = "DeepSeek peak gate unavailable (fail-closed: DeepSeek blocked): $($_.Exception.Message)"
        gate_config_path = $GateConfigPath
    }
}
$deepseekExemptProviders = @()
try {
    if ($null -ne $deepseekDecision.exempt_providers) {
        foreach ($p in @($deepseekDecision.exempt_providers)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$p)) { $deepseekExemptProviders += ([string]$p).Trim().ToLowerInvariant() }
        }
    }
} catch { $deepseekExemptProviders = @() }
$deepseekGateInfo = [ordered]@{
    allowed          = $deepseekAllowed
    reason_code      = $deepseekDecision.reason_code
    reason           = $deepseekDecision.reason
    gate_config_path = $deepseekDecision.gate_config_path
    evaluated_at     = $checkedAt
    exempt_providers = @($deepseekExemptProviders)
}

function Test-DeepSeekProviderExemptByGate {
    # Provider exemption (#998): vercel-routed DeepSeek is exempt from the peak
    # gate (billed via Vercel, not DeepSeek API peak pricing). Config-driven via
    # gate-config.json exemptProviders; fail-closed when missing/malformed (the
    # gate returns exempt_providers=[] in that case).
    param([string]$ModelId)
    if (-not (Test-DeepSeekModelId $ModelId)) { return $false }
    $prov = Get-ProviderKeyFromModel $ModelId
    if ([string]::IsNullOrWhiteSpace($prov)) { return $false }
    return ($deepseekExemptProviders -contains $prov.Trim().ToLowerInvariant())
}

# load registries (fail closed on corrupt)
$infReg = $null
$cheapReg = $null
try {
    $raw = [System.IO.File]::ReadAllText((Join-Path $RegistryDir 'infinite-quota-registry.json'))
    $infReg = $raw | ConvertFrom-Json
} catch { $infReg = $null }
try {
    $raw = [System.IO.File]::ReadAllText((Join-Path $RegistryDir 'cheaper-models-audit.json'))
    $cheapReg = $raw | ConvertFrom-Json
} catch { $cheapReg = $null }

$maxAge = 7
if ($infReg -and $infReg.max_age_days) { $maxAge = [int]$infReg.max_age_days }
elseif ($cheapReg -and $cheapReg.max_age_days) { $maxAge = [int]$cheapReg.max_age_days }

$reasons = New-Object System.Collections.Generic.List[string]
$pinValidationAvailable = Import-ModelPinValidation -Path (Join-Path $PSScriptRoot 'pin-validate.ps1')

# --- T1108 (#1084): high-privacy (D-247) + role-pool enforcement -------------
# Data lives in docs/registries/high-privacy-dispatch.json and
# docs/registries/role-model-pool.json; this shipped tool names no model.
# Fail closed: a missing/unreadable policy or role pool, an expired ZDR
# verification, or a requested model outside the allowlist empties the chain.
$highPrivacyInfo = [ordered]@{
    active = $false; forced = [bool]$HighPrivacy; project = $Project; project_listed = $null
    policy_path = $null; policy_loaded = $false; error = $null
}
$highPrivacyActive = $false
$highPrivacyPolicy = $null
$highPrivacyInstant = [DateTimeOffset]$utc
$hpPolicyFile = $HighPrivacyPolicyPath
if ([string]::IsNullOrWhiteSpace($hpPolicyFile)) { $hpPolicyFile = Join-Path $repoRoot 'docs\registries\high-privacy-dispatch.json' }
$highPrivacyInfo.policy_path = $hpPolicyFile
if ($HighPrivacy -or -not [string]::IsNullOrWhiteSpace($Project)) {
    try {
        $hpHelperScript = Join-Path $repoRoot 'tools\high-privacy-policy.ps1'
        if (-not (Test-Path -LiteralPath $hpHelperScript -PathType Leaf)) { throw "high-privacy policy helper not found: $hpHelperScript" }
        if (-not (Import-HighPrivacyPolicyHelper -Path $hpHelperScript)) { throw "high-privacy policy helper could not be loaded: $hpHelperScript" }
        $highPrivacyPolicy = Get-HighPrivacyPolicy -Path $hpPolicyFile
        $highPrivacyInfo.policy_loaded = $true
        if (-not [string]::IsNullOrWhiteSpace($Project)) {
            $highPrivacyInfo.project_listed = [bool](Test-HighPrivacyProject -Policy $highPrivacyPolicy -ProjectInput $Project)
        }
        $highPrivacyActive = [bool]$HighPrivacy -or ($highPrivacyInfo.project_listed -eq $true)
        $highPrivacyInfo.active = $highPrivacyActive
        if ($highPrivacyActive) {
            $reasons.Add("high-privacy policy active (D-247): on-prem local or verified-ZDR models only (project_listed=$($highPrivacyInfo.project_listed))")
        }
    } catch {
        $highPrivacyInfo.error = "$($_.Exception.Message)"
        $highPrivacyActive = $true
        $highPrivacyInfo.active = $true
        $reasons.Add("high-privacy policy unavailable (fail closed): $($highPrivacyInfo.error)")
    }
}

$rolePoolInfo = [ordered]@{
    active = $false; role = $Role; invoked = $false; script_path = $null; pool_path = $null
    exit_code = $null; selected_model = $null; allowed_candidates = @(); chain_bases = @()
    escalate = $null; error = $null; cooldown_state_path = $null
}
$rolePoolActive = $false
$rolePoolError = ''
$rolePoolChainBases = @()
if (-not [string]::IsNullOrWhiteSpace($Role)) {
    $rolePoolActive = $true
    $rolePoolInfo.active = $true
    $rpScript = $RolePoolScriptPath
    if ([string]::IsNullOrWhiteSpace($rpScript)) { $rpScript = Join-Path $repoRoot 'tools\role-model-pool.ps1' }
    $rpPool = $RolePoolPath
    if ([string]::IsNullOrWhiteSpace($rpPool)) { $rpPool = Join-Path $repoRoot 'docs\registries\role-model-pool.json' }
    $rolePoolInfo.script_path = $rpScript
    $rolePoolInfo.pool_path = $rpPool
    try {
        if (-not ((@('verifier', 'explorer')) -contains $Role)) { throw "unknown role '$Role' (expected verifier|explorer)" }
        # T1236 (#1366 D5): resolve the cooldown-state default BEFORE the
        # invocation below and forward it, so role-model-pool's
        # allowed_candidates are cooldown-aware and match the dispatch gate's
        # view (tools/dispatch-gate.ps1 -RolePoolCooldownStatePath). The chain
        # filters read the same state further down (rate-limit cooldown section).
        if (-not $CooldownStatePath) { $CooldownStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-cooldown.json' }
        $rolePoolInfo.cooldown_state_path = $CooldownStatePath
        if (-not (Test-Path -LiteralPath $rpScript -PathType Leaf)) { throw "role-model-pool script not found: $rpScript" }
        $rolePoolInfo.invoked = $true
        $rpOut = & $rpScript -Role $Role -PoolPath $rpPool -CooldownStatePath $CooldownStatePath -Now $checkedAt -Json 2>&1 | Out-String
        $rpCode = $LASTEXITCODE
        $rolePoolInfo.exit_code = $rpCode
        $rpObj = $null
        try { $rpObj = $rpOut | ConvertFrom-Json } catch { $rpObj = $null }
        if ($null -eq $rpObj -or $rpObj -isnot [pscustomobject]) { throw "role-model-pool returned no parseable JSON (exit $rpCode)" }
        $rolePoolInfo.selected_model = $rpObj.selected_model
        $rolePoolInfo.allowed_candidates = @($rpObj.allowed_candidates)
        $rolePoolInfo.escalate = [bool]$rpObj.escalate
        $rpBases = New-Object System.Collections.Generic.List[string]
        # T1236 (#1366 D5): align with tools/dispatch-gate.ps1 - membership is
        # derived from allowed_candidates (cooldown/exclusion-aware), NOT the
        # full pool fallback_chain, so selector and gate enforce the same
        # role-pool view. Fall back to the full chain only when the pool tool
        # predates the allowed_candidates field (empty list stays empty: an
        # exhausted pool must fail closed, not resurrect the chain).
        $rpCandidateSource = if ($null -ne $rpObj.PSObject.Properties['allowed_candidates']) { @($rpObj.allowed_candidates) } else { @($rpObj.fallback_chain) }
        foreach ($c in @($rpCandidateSource)) {
            $cStr = [string]$c
            $cb = if ($cStr -match '^(.*)#[^#]+$') { $Matches[1] } else { $cStr }
            if ($cb -and -not $rpBases.Contains($cb)) { $rpBases.Add($cb) }
        }
        $rolePoolChainBases = @($rpBases.ToArray())
        $rolePoolInfo.chain_bases = @($rolePoolChainBases)
        if (-not ((@(0, 3)) -contains $rpCode)) { throw "role-model-pool failed (exit $rpCode)" }
        if ($rpCode -eq 3 -or [bool]$rpObj.escalate) {
            $reasons.Add("role pool '$Role' exhausted: escalate to owner (role-model-pool exit $rpCode)")
        }
    } catch {
        $rolePoolError = "$($_.Exception.Message)"
        $rolePoolInfo.error = $rolePoolError
        $reasons.Add("role pool '$Role' failed closed: $rolePoolError")
    }
}

# --- T576 (#756): model category buckets (FREE / CHEAP / LOCAL) ---------------
# See the .DESCRIPTION header for the policy. Bucket definitions are DATA
# (model-category-buckets.json), not code constants: FREE is populated live
# from the infinite-quota registry at dispatch time; CHEAP/LOCAL come from the
# auditable approved-now list (refresh procedure documented in that file).
# Variant suffix rule (T915/#832 owner directive 2026-12-26): every model class
# (paid/cheap/free/local) carries '#none'/'#low' when the model exposes it;
# raise to high/xhigh only when the owner explicitly directs. Models exposing
# no thinking variants are emitted as-is; explicit inline '#variant' overrides
# are preserved.
# Provider deny policy (T962/#914; T1117/#1100 restores the opencode deny):
# data-driven via provider_policy.denied_providers; the default list denies the
# opencode umbrella provider (opencode/* models excluded).
$categoryBucketsEnabled = $false
$categoryBucketsResolvedPath = $null
$categoryBuckets = $null
$categoryBucketsError = $null
$categoryOrder = @('free', 'local', 'cheap')
$modelCategory = @{}    # base model id -> category label ('free'/'local'/'cheap'/'host')
$freeBaseIds = New-Object System.Collections.Generic.List[string]
if (-not $NoCategoryBuckets) {
    $bucketCandidate = if ($CategoryBucketsPath) { $CategoryBucketsPath } else { Join-Path $RegistryDir 'model-category-buckets.json' }
    if (Test-Path -LiteralPath $bucketCandidate -PathType Leaf) {
        $categoryBucketsResolvedPath = $bucketCandidate
        try {
            $bucketRaw = [System.IO.File]::ReadAllText($categoryBucketsResolvedPath)
            if ([string]::IsNullOrWhiteSpace($bucketRaw)) { throw 'category buckets file is empty' }
            $categoryBuckets = $bucketRaw | ConvertFrom-Json
            $categoryBucketsEnabled = $true
            $orderList = New-Object System.Collections.Generic.List[string]
            foreach ($o in @(Get-JsonPropertyValue $categoryBuckets 'order')) {
                if ($o -and (@('free', 'local', 'cheap') -contains ([string]$o)) -and -not ($orderList -contains [string]$o)) { $orderList.Add([string]$o) }
            }
            foreach ($cat in @('free', 'local', 'cheap')) { if (-not ($orderList -contains $cat)) { $orderList.Add($cat) } }
            $categoryOrder = $orderList.ToArray()
        } catch {
            $categoryBuckets = $null
            $categoryBucketsEnabled = $false
            $categoryBucketsError = "$($_.Exception.Message)"
            $reasons.Add("category buckets unreadable; legacy host-profile chains only ($categoryBucketsResolvedPath): $categoryBucketsError")
        }
    } elseif ($CategoryBucketsPath) {
        $categoryBucketsError = 'category buckets file not found'
        $reasons.Add("category buckets file not found; legacy host-profile chains only ($bucketCandidate)")
    }
}
if ($categoryBucketsEnabled -and $hostProfile) {
    $mc = Get-JsonPropertyValue $hostProfile 'model_categories'
    if ($mc) {
        $mcEnabled = Get-JsonPropertyValue $mc 'enabled'
        if ($null -ne $mcEnabled -and -not [bool]$mcEnabled) {
            $categoryBucketsEnabled = $false
            $reasons.Add('category buckets disabled by host profile model_categories.enabled=false')
        }
    }
}
function Get-BaseModelId {
    # strip a '#variant' thinking suffix (if present)
    param([string]$ModelId)
    if ([string]::IsNullOrWhiteSpace($ModelId)) { return '' }
    if ($ModelId -match '^(.*)#[^#]+$') { return $Matches[1] }
    return $ModelId
}
function Get-VariantOfModel {
    param([string]$ModelId)
    if ($ModelId -match '^.*#([^#]+)$') { return $Matches[1] }
    return $null
}
function Get-DeniedProvidersFromBuckets {
    # Data-driven provider policy (T962/#914): buckets.provider_policy.denied_providers.
    # No provider_policy present -> empty deny list (deny is data-driven only;
    # the default bucket data denies the opencode umbrella provider).
    $denied = New-Object System.Collections.Generic.List[string]
    if ($categoryBuckets) {
        $pp = Get-JsonPropertyValue $categoryBuckets 'provider_policy'
        if ($pp) {
            foreach ($p in @(Get-JsonPropertyValue $pp 'denied_providers')) {
                $pv = ([string]$p).Trim()
                if ($pv -and -not $denied.Contains($pv)) { $denied.Add($pv) }
            }
        }
    }
    return @($denied.ToArray())
}
function Test-DeniedProviderModel {
    # Data-driven provider deny policy (T962/#914): denied providers come only
    # from buckets.provider_policy.denied_providers (data-driven; default denies opencode).
    param([string]$ModelId)
    if ([string]::IsNullOrWhiteSpace($ModelId)) { return $false }
    $base = Get-BaseModelId $ModelId
    $prov = if ($base -match '^([^/]+)/') { $Matches[1] } else { '' }
    if (-not $prov) { return $false }
    $denied = @(Get-DeniedProvidersFromBuckets)
    return ($denied -contains $prov)
}
function Test-UmbrellaOpencodeModel {
    # Backward-compat alias; policy is now data-driven (T962/#914).
    param([string]$ModelId)
    return (Test-DeniedProviderModel $ModelId)
}
function Get-PolicyThinkingVariant {
    # T915 (#832) owner directive 2026-12-26: every model class defaults to
    # LOW or NONE reasoning where the provider exposes the variant. Prefer
    # 'none' when exposed, otherwise 'low'; $null when neither exists.
    param([object[]]$Variants)
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($v in @($Variants)) {
        if ($null -eq $v) { continue }
        $n = ([string]$v).Trim().ToLowerInvariant()
        if ($n) { $names.Add($n) }
    }
    if ($names.Contains('none')) { return 'none' }
    if ($names.Contains('low')) { return 'low' }
    return $null
}
function Resolve-BucketDefaultVariant {
    # T915 (#832): applies the low/none thinking policy to a bucket entry.
    # Explicit inline '#variant' in the model field is a data override and is
    # preserved. Otherwise a none/low default is enforced from the exposed
    # variants; stale high/xhigh/max/medium defaults are coerced to none/low
    # or dropped when no none/low variant exists.
    param([string]$ModelId, [object]$DefaultVariant, [object[]]$Variants)
    $inline = [string](Get-VariantOfModel $ModelId)
    if ($inline) { return $inline }
    $dv = if ($null -ne $DefaultVariant) { [string]$DefaultVariant } else { '' }
    $policyVariant = Get-PolicyThinkingVariant $Variants
    if ($policyVariant) {
        if ($dv -and ($dv.ToLowerInvariant() -ne $policyVariant)) {
            $reasons.Add("thinking default coerced: $(Get-BaseModelId $ModelId) '$dv' -> '#$policyVariant' (T915/#832 owner directive: low/none default for all models)")
        }
        return $policyVariant
    }
    if ($dv -and (@('high', 'xhigh', 'max', 'medium') -contains $dv.ToLowerInvariant())) {
        $reasons.Add("thinking default dropped: $(Get-BaseModelId $ModelId) '$dv' -> provider default (no none/low variant exposed; T915/#832 owner directive)")
        return ''
    }
    return $dv
}
function Get-BucketEntries {
    # normalized entries of a bucket: [{ model, default_variant, variants, note }]
    param([string]$Category)
    $out = New-Object System.Collections.Generic.List[object]
    if (-not $categoryBucketsEnabled -or -not $categoryBuckets) { return ,$out }
    $buckets = Get-JsonPropertyValue $categoryBuckets 'buckets'
    $bucket = Get-JsonPropertyValue $buckets $Category
    foreach ($e in @(Get-JsonPropertyValue $bucket 'entries')) {
        if ($null -eq $e) { continue }
        if ($e -is [string]) {
            $mid = [string]$e
            if ($mid) {
                $out.Add([pscustomobject]@{ model = (Get-BaseModelId $mid); default_variant = (Resolve-BucketDefaultVariant -ModelId $mid -DefaultVariant $null -Variants @()); variants = @(); note = $null; active = $true; gpu_local = $false })
            }
        } else {
            $mid = [string](Get-JsonPropertyValue $e 'model')
            if (-not $mid) { continue }
            $variants = @(Get-JsonPropertyValue $e 'variants')
            $dv = Resolve-BucketDefaultVariant -ModelId $mid -DefaultVariant (Get-JsonPropertyValue $e 'default_variant') -Variants $variants
            $out.Add([pscustomobject]@{
                model           = (Get-BaseModelId $mid)
                default_variant = $dv
                variants        = $variants
                note            = (Get-JsonPropertyValue $e 'note')
                active          = $true
                gpu_local       = ((Get-JsonPropertyValue $e 'gpu_local') -eq $true)
            })
        }
    }
    # documented inactive fallback entries (e.g. standalone deepseek/*): kept as
    # metadata; emitted only with the explicit -AllowStandaloneDeepseek opt-in.
    foreach ($e in @(Get-JsonPropertyValue $bucket 'fallback_entries')) {
        if ($null -eq $e) { continue }
        if ($e -is [string]) {
            $mid = [string]$e
            if ($mid) {
                $out.Add([pscustomobject]@{ model = (Get-BaseModelId $mid); default_variant = (Resolve-BucketDefaultVariant -ModelId $mid -DefaultVariant $null -Variants @()); variants = @(); note = 'fallback'; active = $false; gpu_local = $false })
            }
        } else {
            $mid = [string](Get-JsonPropertyValue $e 'model')
            if (-not $mid) { continue }
            $variants = @(Get-JsonPropertyValue $e 'variants')
            $dv = Resolve-BucketDefaultVariant -ModelId $mid -DefaultVariant (Get-JsonPropertyValue $e 'default_variant') -Variants $variants
            $out.Add([pscustomobject]@{
                model           = (Get-BaseModelId $mid)
                default_variant = $dv
                variants        = $variants
                note            = (Get-JsonPropertyValue $e 'note')
                active          = $false
                gpu_local       = ((Get-JsonPropertyValue $e 'gpu_local') -eq $true)
            })
        }
    }
    # host profile may append entries per category (model_categories.buckets.<cat>)
    if ($hostProfile) {
        $mc = Get-JsonPropertyValue $hostProfile 'model_categories'
        $mcBuckets = Get-JsonPropertyValue $mc 'buckets'
        foreach ($item in @(Get-JsonPropertyValue $mcBuckets $Category)) {
            if (-not $item) { continue }
            $mid = [string]$item
            if ($mid) {
                $out.Add([pscustomobject]@{ model = (Get-BaseModelId $mid); default_variant = (Get-VariantOfModel $mid); variants = @(); note = 'host-profile'; active = $true; gpu_local = $false })
            }
        }
    }
    return ,$out
}
function Test-GpuLocalBucketDeclared {
    # True when the category bucket data flags this base model as a GPU-spawning
    # local candidate (gpu_local: true). Host data, never a code default.
    param([string]$Base)
    if (-not $categoryBucketsEnabled -or -not $categoryBuckets) { return $false }
    foreach ($e in (Get-BucketEntries 'local')) {
        if ($e.model -eq $Base -and $e.PSObject.Properties['gpu_local'] -and $e.gpu_local -eq $true) { return $true }
    }
    return $false
}
function Format-BucketCandidate {
    param([string]$BaseModel, [string]$Variant)
    if ($Variant) { return "$BaseModel#$Variant" }
    return $BaseModel
}
function Get-FreeBucketProviders {
    $out = New-Object System.Collections.Generic.List[string]
    if (-not $categoryBucketsEnabled -or -not $categoryBuckets) { return $out.ToArray() }
    $buckets = Get-JsonPropertyValue $categoryBuckets 'buckets'
    $free = Get-JsonPropertyValue $buckets 'free'
    foreach ($p in @(Get-JsonPropertyValue $free 'providers')) { if ($p) { $out.Add([string]$p) } }
    return $out.ToArray()
}
function Get-FreeBucketVariantMap {
    $map = @{}
    foreach ($e in (Get-BucketEntries 'free')) {
        if ($e.model) { $map[$e.model] = [string]$e.default_variant }
    }
    return $map
}
function Get-WorkerQuarantineModels {
    # T968 (#927): data-driven worker-role quarantine. Models listed here are
    # excluded from worker-model-select rotation/fallback (worker dispatch) until
    # they pass a bounded worker-role usability test. Catalog/registry eligibility
    # is unchanged; re-enable by removing the entry from model-category-buckets.json.
    # Read-only: consults the already-loaded buckets object, or falls back to the
    # buckets file on disk so quarantine applies even when category-buckets mode is off.
    $out = New-Object System.Collections.Generic.List[string]
    $src = $categoryBuckets
    if (-not $src) {
        $bucketCandidate = if ($CategoryBucketsPath) { $CategoryBucketsPath } else { Join-Path $RegistryDir 'model-category-buckets.json' }
        if (Test-Path -LiteralPath $bucketCandidate -PathType Leaf) {
            try {
                $raw = [System.IO.File]::ReadAllText($bucketCandidate)
                if (-not [string]::IsNullOrWhiteSpace($raw)) { $src = $raw | ConvertFrom-Json }
            } catch { $src = $null }
        }
    }
    if (-not $src) { return ,$out }
    $q = Get-JsonPropertyValue $src 'worker_quarantine'
    if (-not $q) { return ,$out }
    foreach ($m in @(Get-JsonPropertyValue $q 'models')) {
        $id = [string](Get-JsonPropertyValue $m 'model')
        if (-not $id) { $id = [string]$m }
        $id = $id.Trim()
        if ($id -and -not ($out -contains $id)) { $out.Add($id) }
    }
    return ,$out
}

function Test-WorkerQuarantinedModel {
    param([string]$ModelId)
    if ([string]::IsNullOrWhiteSpace($ModelId)) { return $false }
    $base = Get-BaseModelId $ModelId
    foreach ($q in @(Get-WorkerQuarantineModels)) {
        if ($q -eq $ModelId -or $q -eq $base) { return $true }
    }
    return $false
}

function Get-LeadBucketModels {
    # T590/#786 temporary owner override: optional top-level "lead" / "first_pick"
    # (object or list) naming a model to emit FIRST at depth 1, before the FREE
    # rotation. Reversible by removing the key (no code change). Validation:
    # must resolve to an existing ACTIVE bucket entry (any category) so its
    # default_variant is applied; inactive/unknown entries are skipped with a
    # reason (fail-closed for the lead slot only). NOT part of rotation cursor
    # math; cooldown/exclude/lease are enforced by Add-ChainCandidate.
    $out = New-Object System.Collections.Generic.List[object]
    if (-not $categoryBucketsEnabled -or -not $categoryBuckets) { return @() }
    $rawLead = Get-JsonPropertyValue $categoryBuckets 'lead'
    if ($null -eq $rawLead) { $rawLead = Get-JsonPropertyValue $categoryBuckets 'first_pick' }
    foreach ($item in @($rawLead)) {
        if ($null -eq $item) { continue }
        $leadModel = $null
        $leadVariant = $null
        if ($item -is [string]) {
            $leadModel = [string]$item
        } else {
            $leadModel = [string](Get-JsonPropertyValue $item 'model')
            $leadVariant = [string](Get-JsonPropertyValue $item 'default_variant')
        }
        if (-not $leadModel) { continue }
        $leadBase = Get-BaseModelId $leadModel
        if (-not $leadVariant) { $leadVariant = [string](Get-VariantOfModel $leadModel) }
        # validate: must be an existing ACTIVE bucket entry (any category)
        $matched = $null
        $matchedCat = $null
        foreach ($cat in @('free', 'cheap', 'local')) {
            foreach ($e in (Get-BucketEntries $cat)) {
                if ($e.model -eq $leadBase) { $matched = $e; $matchedCat = $cat; break }
            }
            if ($matched) { break }
        }
        if (-not $matched) {
            $reasons.Add("lead/first_pick ignored: '$leadBase' is not an existing bucket entry (remove or fix the lead key)")
            continue
        }
        if (-not $matched.active) {
            $reasons.Add("lead/first_pick ignored: '$leadBase' is not an active bucket entry")
            continue
        }
        $dv = if ($leadVariant) { $leadVariant } else { [string]$matched.default_variant }
        $out.Add([pscustomobject]@{ model = $leadBase; default_variant = $dv; category = $matchedCat; emitted = (Format-BucketCandidate $leadBase $dv) })
    }
    return ,@($out.ToArray())
}

# Fail closed on a fresh deployment with neither a host profile nor a model
# registry: never synthesize host-specific chains or endpoints.
if (-not $hostProfile -and -not $infReg -and -not $cheapReg) {
    $reasons.Add('no model registry configured: install a host profile or model registry before dispatching (fail-closed; no default host pins)')
    $reasons.Add('no host profile loaded (pass -HostProfilePath or install a host profile)')
    $failResult = [ordered]@{
        depth                       = $Depth
        escalation                  = [bool]$Escalation
        exclude_local_models        = [bool]$ExcludeLocalModels
        host_profile                = $hostProfileInfo
        selected_model              = $null
        fallback_chain              = @()
        selected_category           = $null
        candidates                  = @()
        candidate_categories        = [ordered]@{}
        category_buckets            = [ordered]@{ enabled = $false; path = $null; order = @(); free = @(); cheap = @(); local = @() }
        resident_conflict           = [ordered]@{ checked = $false; endpoint = $null; loaded_models = @(); gpu_local_opt_in = [bool]$AllowLocalGpu; excluded = @(); reason = $null }
        tier                        = 'none'
        rotation_index              = $null
        rotation_count              = 0
        reasons                     = @($reasons)
        registry_evidence_timestamps = [ordered]@{}
        local_availability          = [ordered]@{ endpoint = $null; reachable = $null }
        provider_health             = [ordered]@{}
        healthy_candidates          = @()
        cooldown_state              = [ordered]@{ path = $CooldownStatePath; active = @() }
        deepseek_gate               = $deepseekGateInfo
        checked_at                  = $checkedAt
    }
    Write-Output ($failResult | ConvertTo-Json -Depth 20)
    exit 1
}

function ConvertTo-UtcOrNull {
    param($Value)
    if (-not $Value) { return $null }
    try {
        if ($Value -is [datetime]) { return ([datetime]$Value).ToUniversalTime() }
        return [DateTime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    } catch { return $null }
}

function Get-ProviderKeyFromModel {
    param([string]$ModelId)
    if ($ModelId -match '^([^/]+)/') { return $Matches[1] }
    return ''
}

# --- T331 (#399): pre-dispatch provider health probe + circuit breaker ---
$probeScriptPath = Join-Path $repoRoot 'tools\provider-health-probe.ps1'
$providerHealth = [ordered]@{}
$circuits = @{}
$circuitsDirty = $false
$probeProviderMap = Get-ProbeProviderMap
$providerGateMap = Get-ProviderGateMap

function Test-CircuitTransportFailure {
    param([string]$Reason, [int]$Status)
    # HTTP 429 / quota is model-level (worker-model-cooldown.json), NEVER a circuit event.
    if ($Status -eq 429 -or $Reason -match '429|rate.?limit|too many requests|quota') { return $false }
    if ($Status -ge 500 -and $Status -lt 600) { return $true }
    return ($Reason -match 'ECONNREFUSED|ENOTFOUND|EAI_AGAIN|provider\.transport|connection.?refused|name.?not.?resolved|temporary name resolution|\b5\d\d\b')
}
function ConvertTo-CircuitDictionary {
    param([object]$Value)
    $d = [ordered]@{}
    if ($Value -is [System.Collections.IDictionary]) {
        foreach ($k in $Value.Keys) { $d[$k] = $Value[$k] }
    } elseif ($null -ne $Value) {
        foreach ($p in $Value.PSObject.Properties) { $d[$p.Name] = $p.Value }
    }
    foreach ($k in @('state', 'consecutive_failures', 'failures', 'opened_at', 'half_open_at', 'reopened_at')) {
        if (-not $d.Contains($k)) {
            $d[$k] = switch ($k) {
                'state' { 'closed' }
                'consecutive_failures' { 0 }
                'failures' { @() }
                default { $null }
            }
        }
    }
    return $d
}
function Get-CircuitRecord {
    param([string]$Provider)
    if ($circuits.ContainsKey($Provider)) { return $circuits[$Provider] }
    return (ConvertTo-CircuitDictionary $null)
}
function Set-CircuitRecord {
    param([string]$Provider, [object]$Record)
    $circuits[$Provider] = $Record
    $script:circuitsDirty = $true
}
function Get-CircuitFailureWindow {
    param([object]$Record, [DateTime]$NowUtc)
    $events = New-Object System.Collections.Generic.List[object]
    foreach ($ev in @($Record.failures)) {
        if (-not $ev) { continue }
        $at = ConvertTo-UtcOrNull $ev.at
        if ($at -and $at -le $NowUtc.AddSeconds(1) -and ($NowUtc - $at).TotalSeconds -le 300) {
            $events.Add($ev)
        }
    }
    return ,$events
}

# load existing circuit state (same file as the health cache)
$healthStateOnDisk = $null
if (Test-Path -LiteralPath $ProviderHealthStatePath) {
    try {
        $hRaw = [System.IO.File]::ReadAllText($ProviderHealthStatePath)
        if (-not [string]::IsNullOrWhiteSpace($hRaw)) { $healthStateOnDisk = $hRaw | ConvertFrom-Json }
    } catch { $healthStateOnDisk = $null }
}
if ($healthStateOnDisk -and $healthStateOnDisk.circuits) {
    foreach ($p in $healthStateOnDisk.circuits.PSObject.Properties) {
        $circuits[[string]$p.Name] = (ConvertTo-CircuitDictionary $p.Value)
    }
}
foreach ($prov in @($circuits.Keys)) {
    $c = $circuits[$prov]
    $events = Get-CircuitFailureWindow -Record $c -NowUtc $utc
    $origCount = @($c.failures).Count
    if ($events.Count -ne $origCount) {
        $c.failures = $events.ToArray()
        $c.consecutive_failures = $events.Count
        $circuitsDirty = $true
    }
    $st = if ($c.state) { [string]$c.state } else { 'closed' }
    if ($events.Count -ge 2 -and $st -ne 'open' -and $st -ne 'half-open') {
        $c.state = 'open'
        $c.opened_at = $checkedAt
        $c.consecutive_failures = $events.Count
        $circuitsDirty = $true
        $lastReason = $events[$events.Count - 1].reason
        $reasons.Add("$prov circuit OPEN after $($events.Count) consecutive provider.transport failures within 300s ($lastReason)")
    }
}

# Cached health is used whenever a live probe is not appropriate; the host
# profile decides which endpoints/providers the probe covers.
if (-not $ProviderHealthFixturePath -and ($SkipLocalProbe -or $ExcludeLocalModels -or $LocalModelsFixturePath)) {
    # no live probe; cached health (if any) is reported without network I/O
    if ($healthStateOnDisk -and $healthStateOnDisk.providers) {
        foreach ($p in $healthStateOnDisk.providers.PSObject.Properties) {
            $providerHealth[[string]$p.Name] = $p.Value
        }
    }
    $reasons.Add('provider health probe skipped; cached provider_health used')
} elseif ($probeProviderMap.Count -eq 0 -and -not $ProviderHealthFixturePath) {
    $reasons.Add('provider health probe skipped: no provider health configuration (host profile provider_health.providers or -ProviderHealthFixturePath)')
    if ($healthStateOnDisk -and $healthStateOnDisk.providers) {
        foreach ($p in $healthStateOnDisk.providers.PSObject.Properties) {
            $providerHealth[[string]$p.Name] = $p.Value
        }
    }
} elseif (Test-Path -LiteralPath $probeScriptPath -PathType Leaf) {
    # dot-source defines Invoke-ProviderHealthProbe without invoking a probe;
    # cached probes do zero network I/O, cold probes run both URLs in parallel.
    . $probeScriptPath
    $probeArgs = @{ StatePath = $ProviderHealthStatePath; TimeoutSec = 1; Now = $checkedAt; FixturePath = $ProviderHealthFixturePath }
    $probeLocalUrl = Get-JsonPropertyValue (Get-JsonPropertyValue $hostProfile 'provider_health') 'local_url'
    $probeRemoteUrl = Get-JsonPropertyValue (Get-JsonPropertyValue $hostProfile 'provider_health') 'remote_url'
    if ($probeLocalUrl) { $probeArgs['LocalUrl'] = [string]$probeLocalUrl }
    if ($probeRemoteUrl) { $probeArgs['RemoteUrl'] = [string]$probeRemoteUrl }
    $probeResult = Invoke-ProviderHealthProbe @probeArgs
    foreach ($k in $probeResult.providers.Keys) { $providerHealth[[string]$k] = $probeResult.providers[$k] }
    foreach ($key in $probeProviderMap.Keys) {
        if (-not $providerHealth.Contains($key)) { continue }
        $entry = $providerHealth[$key]
        $prov = $probeProviderMap[$key]
        $c = Get-CircuitRecord $prov
        $st = if ($c.state) { [string]$c.state } else { 'closed' }
        if ($entry.healthy -eq $true) {
            if ($st -eq 'open') {
                $c.state = 'half-open'
                $c.half_open_at = $checkedAt
                Set-CircuitRecord $prov $c
                $reasons.Add("$prov circuit half-open after successful health probe ($key returned 2xx)")
            } elseif ($st -eq 'half-open') {
                $c.state = 'closed'
                $c.half_open_at = $null
                $c.opened_at = $null
                $c.consecutive_failures = 0
                $c.failures = @()
                Set-CircuitRecord $prov $c
                $reasons.Add("$prov circuit closed after consecutive successful health probes")
            }
        } elseif ($entry.healthy -eq $false -and $st -eq 'half-open') {
            $c.state = 'open'
            $c.reopened_at = $checkedAt
            Set-CircuitRecord $prov $c
            $reasons.Add("$prov circuit re-opened after unsuccessful health probe ($($entry.reason))")
        }
    }
} else {
    $reasons.Add("provider health probe not found ($probeScriptPath); cached provider_health only")
}

if ($RecordTransportFailure) {
    $targetProv = Get-ProviderKeyFromModel $RecordTransportFailure
    if (-not $targetProv) { $targetProv = $RecordTransportFailure }
    $reasonText = if ($TransportFailureReason) { $TransportFailureReason } else { 'provider.transport' }
    if (Test-CircuitTransportFailure -Reason $reasonText -Status $TransportFailureStatus) {
        $c = Get-CircuitRecord $targetProv
        $events = Get-CircuitFailureWindow -Record $c -NowUtc $utc
        $events.Add([ordered]@{
            at      = $checkedAt
            model   = $RecordTransportFailure
            provider = $targetProv
            reason  = $reasonText
            status  = $TransportFailureStatus
        })
        $c.failures = $events.ToArray()
        $c.consecutive_failures = $events.Count
        if ($events.Count -ge 2 -and [string]$c.state -ne 'open') {
            $c.state = 'open'
            $c.opened_at = $checkedAt
            $reasons.Add("$targetProv circuit OPEN after $($events.Count) consecutive provider.transport failures within 300s ($reasonText)")
        } elseif ([string]$c.state -eq 'open') {
            $reasons.Add("$targetProv circuit remains OPEN after additional provider.transport failure ($reasonText)")
        }
        Set-CircuitRecord $targetProv $c
    } else {
        $reasons.Add("$RecordTransportFailure failure classified as model-level (status=$TransportFailureStatus, reason=$reasonText); provider circuit NOT opened")
    }
}

# enrich provider_health with circuit state (never include credentials)
$providerHealthOut = [ordered]@{}
$probeKeys = New-Object System.Collections.Generic.List[string]
foreach ($k in $probeProviderMap.Keys) { if (-not ($probeKeys -contains [string]$k)) { $probeKeys.Add([string]$k) } }
foreach ($k in @($providerHealth.Keys)) { if (-not ($probeKeys -contains [string]$k)) { $probeKeys.Add([string]$k) } }
foreach ($key in $probeKeys) {
    $p = $providerHealth[$key]
    $prov = $null
    if ($probeProviderMap.Contains($key)) { $prov = $probeProviderMap[$key] }
    $c = Get-CircuitRecord ([string]$prov)
    $entry = [ordered]@{}
    if ($p -is [System.Collections.IDictionary]) {
        foreach ($pk in $p.Keys) { $entry[$pk] = $p[$pk] }
    } else {
        foreach ($prop in $p.PSObject.Properties) { $entry[$prop.Name] = $prop.Value }
    }
    foreach ($tsKey in @('checked_at', 'expires_at')) {
        if ($entry.Contains($tsKey) -and $entry[$tsKey] -is [datetime]) { $entry[$tsKey] = Iso $entry[$tsKey] }
    }
    if ($prov) { $entry['provider'] = $prov }
    $entry['circuit'] = $(if ($c.state) { [string]$c.state } else { 'closed' })
    $entry['consecutive_transport_failures'] = [int]$c.consecutive_failures
    $providerHealthOut[$key] = $entry
}
$providerHealth = $providerHealthOut

if ($circuitsDirty) {
    try {
        $curObj = [ordered]@{}
        if ($null -ne $healthStateOnDisk) {
            foreach ($prop in $healthStateOnDisk.PSObject.Properties) {
                if ($prop.Name -notin @('PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider')) {
                    $curObj[$prop.Name] = $prop.Value
                }
            }
        }
        $curObj['circuits'] = $circuits
        $hDir = Split-Path -Parent $ProviderHealthStatePath
        if ($hDir -and -not (Test-Path -LiteralPath $hDir)) { New-Item -ItemType Directory -Force -Path $hDir | Out-Null }
        $hTmp = "$ProviderHealthStatePath.tmp-$PID"
        [System.IO.File]::WriteAllText($hTmp, ($curObj | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $hTmp -Destination $ProviderHealthStatePath -Force
    } catch {
        $reasons.Add("circuit state not persisted: $($_.Exception.Message)")
    }
}

# --- rate-limit cooldown state (advisory; corrupt/unreadable is ignored without blocking dispatch) ---
# T1236 (#1366 D5): with -Role set, the default path is already resolved (and
# forwarded to role-model-pool) in the role-pool section above; this line is the
# no-role fallback and keeps both consumers on the same state file.
if (-not $CooldownStatePath) { $CooldownStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-cooldown.json' }
$cooling = @{}
$softCooling = @{}
try {
    if (Test-Path -LiteralPath $CooldownStatePath) {
        $cdRaw = [System.IO.File]::ReadAllText($CooldownStatePath)
        if (-not [string]::IsNullOrWhiteSpace($cdRaw)) {
            $cdObj = $cdRaw | ConvertFrom-Json
            if ($cdObj.models) {
                foreach ($p in $cdObj.models.PSObject.Properties) {
                    $entry = $p.Value
                    $blocks = $true
                    if ($entry -and $entry.PSObject.Properties['blocks_selection']) { $blocks = [bool]$entry.blocks_selection }
                    if (-not $blocks) { continue }
                    # Honour daily quota exhaustion entries (cool_off_until and/or
                    # quota_reset_at); auto-expiry when the reset timestamp passes.
                    $until = $null
                    if ($entry -and $entry.PSObject.Properties['cool_off_until']) { $until = ConvertTo-UtcOrNull $entry.cool_off_until }
                    if (-not $until -and $entry -and $entry.PSObject.Properties['quota_reset_at']) { $until = ConvertTo-UtcOrNull $entry.quota_reset_at }
                    if ($until -and $until -gt $utc) { $cooling[[string]$p.Name] = $until }
                }
            }
            # T1104: soft/one-shot backoff records from non-corroborated 429s.
            # Honoured for selection only when blocks_selection is true (the
            # last-routable guard writes blocks_selection=false so that model
            # stays selectable).
            if ($cdObj.soft_backoffs) {
                foreach ($p in $cdObj.soft_backoffs.PSObject.Properties) {
                    $blocks = $true
                    if ($p.Value -and $p.Value.PSObject.Properties['blocks_selection']) { $blocks = [bool]$p.Value.blocks_selection }
                    if (-not $blocks) { continue }
                    $sUntil = ConvertTo-UtcOrNull $p.Value.soft_backoff_until
                    if ($sUntil -and $sUntil -gt $utc) { $softCooling[[string]$p.Name] = $sUntil }
                }
            }
        }
    }
} catch {
    $cooling = @{}
    $softCooling = @{}
    $reasons.Add("cooldown state unreadable; ignored ($CooldownStatePath)")
}

$recordOutPath = $null
if ($RecordPath) {
    $dir = Split-Path -Parent $RecordPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $recordOutPath = $RecordPath
}

function Emit-Result {
    param($Result)
    $json = $Result | ConvertTo-Json -Depth 20
    Write-Output $json
    if ($recordOutPath) { Add-Content -LiteralPath $recordOutPath -Value $json }
}

# --- local inference reachability (read-only probe; advisory - dispatch attempt is final) ---
# (distinct names: variable names are case-insensitive, so $localUrl would alias
# the [string]-constrained $LocalUrl parameter and coerce $null back to ''.)
$effectiveLocalUrl = $LocalUrl
if (-not $effectiveLocalUrl) { $effectiveLocalUrl = Get-JsonPropertyValue (Get-JsonPropertyValue $hostProfile 'local') 'url' }
if ([string]::IsNullOrEmpty($effectiveLocalUrl)) { $effectiveLocalUrl = $null }
$effectiveApiKeyFile = $LocalApiKeyFile
if (-not $effectiveApiKeyFile) { $effectiveApiKeyFile = Get-JsonPropertyValue (Get-JsonPropertyValue $hostProfile 'local') 'api_key_file' }
$localReachable = $null
# T588 (#785): residency state learned from the same read-only /v1/models read.
# Unknown (probe skipped/unreachable) is fail-closed for GPU-local candidates.
$residencyChecked = $false
$loadedResidentIds = @()
$residencyProbeError = ''
if ($ExcludeLocalModels) {
    # maintenance switch: no local model can be dispatched, so do not touch the local server at all
    $reasons.Add('local health probe skipped: local models excluded (-ExcludeLocalModels)')
} elseif ($SkipLocalProbe) {
    $reasons.Add('local health probe skipped (-SkipLocalProbe)')
} elseif (-not $effectiveLocalUrl -and -not $LocalModelsFixturePath -and -not $ResidentModelsFixturePath) {
    $reasons.Add('local health probe skipped: no local endpoint configured (host profile local.url or -LocalUrl)')
} else {
    $localReachable = $false
    try {
        $modelsRaw = $null
        if ($ResidentModelsFixturePath) {
            $modelsRaw = [System.IO.File]::ReadAllText($ResidentModelsFixturePath)
            if ($modelsRaw -match 'UNREACHABLE') { throw 'unreachable' }
            $localReachable = $true
        } elseif ($LocalModelsFixturePath) {
            $bRaw = [System.IO.File]::ReadAllText($LocalModelsFixturePath)
            if ($bRaw -match 'UNREACHABLE') { throw 'unreachable' }
            $modelsRaw = $bRaw
            $localReachable = $true
        } elseif ($ProbeLocal) {
            $headers = @{}
            if ($effectiveApiKeyFile -and (Test-Path -LiteralPath $effectiveApiKeyFile)) {
                $k = ([System.IO.File]::ReadAllText($effectiveApiKeyFile)).Trim()
                if ($k) { $headers['Authorization'] = "Bearer $k" }
            }
            $wResp = Invoke-WebRequest -Uri "$($effectiveLocalUrl.TrimEnd('/'))/v1/models" -UseBasicParsing -TimeoutSec $TimeoutSec -Headers $headers
            if ($wResp.StatusCode -ge 200 -and $wResp.StatusCode -lt 300) {
                $localReachable = $true
                $modelsRaw = [string]$wResp.Content
            }
        } else {
            # no probe requested; do not guess reachability
            $localReachable = $null
            $reasons.Add('local probe not requested (dispatch attempt decides)')
        }
        if ($null -ne $modelsRaw) {
            $modelsParsed = $modelsRaw | ConvertFrom-Json -ErrorAction Stop
            $loadedResidentIds = @(Get-LoadedResidentIds -Response $modelsParsed)
            $residencyChecked = $true
        }
    } catch {
        $localReachable = $false
        $residencyChecked = $false
        $residencyProbeError = "$($_.Exception.Message)"
    }
}
$localSnapshot = [ordered]@{
    endpoint  = $effectiveLocalUrl
    reachable = $localReachable
}

# --- free models in rotation (eligible + fresh), provider-agnostic -----------
$freeProviders = @(Get-FreeRotationProviders)
$freeBucketProviders = @(Get-FreeBucketProviders)
$freeVariantMap = @{}
if ($categoryBucketsEnabled) { $freeVariantMap = Get-FreeBucketVariantMap }
$freeCandidates = New-Object System.Collections.Generic.List[string]
$freeEvidence = $null
if (-not $Escalation -and $Depth -eq 1 -and $infReg -and $infReg.entries) {
    foreach ($e in $infReg.entries) {
        if ($e.eligibility_status -ne 'eligible') { continue }
        $entryProvider = [string]$e.provider
        if (-not $entryProvider) { $entryProvider = [string]$infReg.provider }
        $mid = [string]$e.model_id
        if (-not $mid) { continue }
        $id = if ($entryProvider) { "$entryProvider/$mid" } else { $mid }
        if (Test-UmbrellaOpencodeModel $id) {
            $reasons.Add("$id omitted from rotation: provider '$entryProvider' is denied by provider_policy.denied_providers")
            continue
        }
        # owner provider rule (#756 correction + clarification): the active
        # DeepSeek path is provider vercel only; standalone deepseek/* is
        # fallback-only metadata (never emitted without -AllowStandaloneDeepseek)
        if ($categoryBucketsEnabled -and (Test-DeepSeekModelId $id) -and ((Get-ProviderKeyFromModel $id) -ne 'vercel')) {
            $reasons.Add("$id omitted from rotation: active DeepSeek must route through provider vercel (#756 owner directive); standalone deepseek/* is fallback-only")
            continue
        }
        if ($categoryBucketsEnabled) {
            # FREE bucket: provider allowlist from the bucket data (policy: free pool only)
            if ($freeBucketProviders.Count -gt 0 -and ($freeBucketProviders -notcontains $entryProvider)) { continue }
        } elseif ($freeProviders.Count -gt 0 -and ($freeProviders -notcontains $entryProvider)) { continue }
        if ($ExcludeModel -contains $id) { continue }
        # T968 (#927): worker-role quarantine (data-driven). Exclude before freshness/
        # rotation so a quarantined model cannot enter the worker fallback chain.
        if (Test-WorkerQuarantinedModel $id) { $reasons.Add("$id omitted from rotation: worker-quarantined (model-category-buckets.json worker_quarantine; T968/#927)"); continue }
        $ts = $e.last_verified_at
        if (-not $ts) { $ts = $e.retrieved_at }
        if (-not (Test-Fresh -Timestamp $ts -NowUtc $utc -MaxAgeDays $maxAge)) { continue }
        if ($cooling.ContainsKey($id)) { $reasons.Add("$id cooling off until $(Iso $cooling[$id]) (rate limited); omitted from rotation"); continue }
        # Provider exemption (#998): DeepSeek routed via a gate-config
        # exemptProviders provider (e.g. vercel) is not peak-price gated;
        # non-exempt DeepSeek stays peak-blocked.
        $gateOmitted = (-not $deepseekAllowed) -and (Test-DeepSeekModelId $id) -and -not (Test-DeepSeekProviderExemptByGate $id)
        if ($gateOmitted) {
            $reasons.Add("$id omitted from rotation: DeepSeek peak-price gate blocks DeepSeek ($($deepseekDecision.reason_code))")
            continue
        }
        if ($deepseekAllowed -eq $false -and (Test-DeepSeekModelId $id) -and (Test-DeepSeekProviderExemptByGate $id) -and ($deepseekDecision.reason_code -eq 'peak_window')) {
            $reasons.Add("$id retained in rotation: DeepSeek peak gate provider exemption applies ($($deepseekDecision.reason_code) -> provider_exempt for exempt provider)")
        }
        # T464 (#589): read-only deprecation/validity check on registry-tracked
        # free pins (the validator itself decides which providers it tracks).
        if ($pinValidationAvailable -and $id -match '/') {
            try {
                $pinVerdict = Test-ModelPin -Pin $id -RegistryDir $RegistryDir -CooldownStatePath $CooldownStatePath -NowUtc $utc -SkipCooldown
                if (-not $pinVerdict.valid) {
                    $reasons.Add("$id omitted from rotation: pin validation failed ($($pinVerdict.reason))")
                    continue
                }
            } catch {
                $reasons.Add("$id omitted from rotation: pin validation unavailable ($($_.Exception.Message))")
                continue
            }
        }
        # thinking-variant default: free models carry #none/#low where the model
        # exposes the variant (bucket mapping); otherwise emitted as-is.
        $emittedId = $id
        if ($categoryBucketsEnabled -and $freeVariantMap.ContainsKey($id) -and $freeVariantMap[$id]) {
            $emittedId = Format-BucketCandidate $id $freeVariantMap[$id]
        }
        if (-not ($freeCandidates -contains $emittedId)) {
            $freeCandidates.Add($emittedId)
            if (-not ($freeBaseIds -contains $id)) { $freeBaseIds.Add($id) }
            $modelCategory[$id] = 'free'
        }
        if (-not $freeEvidence) { $freeEvidence = $ts }
    }
}

# --- rotation cursor (durable; resets to 0 on missing/corrupt state) ---
$rotationIndex = $null
$freeOrdered = New-Object System.Collections.Generic.List[string]
$nextCursor = $null
if ($freeCandidates.Count -gt 0) {
    $cursor = 0
    if ($RotationStatePath) {
        try {
            if (Test-Path -LiteralPath $RotationStatePath) {
                $stRaw = [System.IO.File]::ReadAllText($RotationStatePath)
                if (-not [string]::IsNullOrWhiteSpace($stRaw)) {
                    $st = $stRaw | ConvertFrom-Json
                    if ($null -ne $st.cursor -and [int]$st.cursor -ge 0) { $cursor = [int]$st.cursor }
                }
            }
        } catch {
            $cursor = 0
            $reasons.Add("rotation state unreadable; reset cursor to 0 ($RotationStatePath)")
        }
    }
    $start = $cursor % $freeCandidates.Count
    $rotationIndex = $start
    for ($i = 0; $i -lt $freeCandidates.Count; $i++) {
        $freeOrdered.Add($freeCandidates[($start + $i) % $freeCandidates.Count])
    }
    $nextCursor = ($start + 1) % $freeCandidates.Count
}

# --- build ordered candidate chain (model priority order; cooling models skipped) ---
$chain = New-Object System.Collections.Generic.List[string]
$localProviders = @(Get-LocalProviderList)
$residentConflictExcluded = New-Object System.Collections.Generic.List[string]
$residentConflictReasons = New-Object System.Collections.Generic.List[string]
if (-not $hostProfile) {
    $reasons.Add('no host profile loaded: host chain slots unavailable (pass -HostProfilePath or install a profile)')
}
function Test-LocalModelId {
    param([string]$ModelId)
    $base = Get-BaseModelId $ModelId
    if ($localProviders.Count -gt 0 -and ($localProviders -contains (Get-ProviderKeyFromModel $base))) { return $true }
    if ($modelCategory.ContainsKey($base) -and $modelCategory[$base] -eq 'local') { return $true }
    return $false
}
function Get-LocalCandidateKind {
    # T588 (#785) classification for local candidates:
    #   gpu-local - would spawn/claim a separate GPU model (opt-in + residency-checked)
    #   resident  - served by the resident server (safe when matching; replacing
    #               the loaded resident is reported as a resident-replacing
    #               request, not mislabelled GPU-local - T900/F7)
    param([string]$ModelId)
    $base = Get-BaseModelId $ModelId
    $prov = Get-ProviderKeyFromModel $base
    $gpuProviders = @(Get-LocalProfileProviders 'gpu_providers')
    if ($gpuProviders.Count -gt 0 -and ($gpuProviders -contains $prov)) { return 'gpu-local' }
    $residentProviders = @(Get-LocalProfileProviders 'resident_providers')
    if ($residentProviders.Count -gt 0) {
        if ($residentProviders -contains $prov) { return 'resident' }
        return 'gpu-local'
    }
    if (Test-GpuLocalBucketDeclared $base) { return 'gpu-local' }
    foreach ($rid in @($loadedResidentIds)) {
        if ([string]::IsNullOrWhiteSpace($rid)) { continue }
        if (($base -ieq $rid) -or ($base -match ('/' + [regex]::Escape($rid) + '$'))) { return 'resident' }
    }
    if (@($loadedResidentIds).Count -gt 0) {
        # Same provider as the loaded resident model => resident-replacing request.
        foreach ($rid in @($loadedResidentIds)) {
            if ([string]::IsNullOrWhiteSpace($rid)) { continue }
            foreach ($e in (Get-BucketEntries 'local')) {
                if ($e.model -match ('/' + [regex]::Escape($rid) + '$')) {
                    if ((Get-ProviderKeyFromModel $e.model) -eq $prov) { return 'resident' }
                }
            }
        }
        return 'gpu-local'
    }
    return 'resident'
}
function Get-BucketDefaultVariantForBase {
    # T915 (#832): policy default thinking variant for a base model from bucket
    # data (first matching active entry across free/cheap/local).
    param([string]$Base)
    if (-not $categoryBucketsEnabled -or -not $categoryBuckets) { return $null }
    foreach ($cat in @('free', 'cheap', 'local')) {
        foreach ($e in (Get-BucketEntries $cat)) {
            if ($e.active -and $e.model -eq $Base -and $e.default_variant) { return [string]$e.default_variant }
        }
    }
    return $null
}
function Add-PolicyChainCandidate {
    # T915 (#832): appends the low/none default '#variant' suffix to a bare
    # host-profile chain slot when the base model has a policy default and
    # category buckets are enabled. Explicit inline '#variant' slots and legacy
    # (-NoCategoryBuckets) chains are left untouched.
    param([string]$ModelId, [string]$Category = 'host')
    $out = $ModelId
    if ($categoryBucketsEnabled -and $ModelId -and -not (Get-VariantOfModel $ModelId)) {
        $dv = Get-BucketDefaultVariantForBase (Get-BaseModelId $ModelId)
        if ($dv) { $out = Format-BucketCandidate $ModelId $dv }
    }
    Add-ChainCandidate $out -Category $Category
}
function Add-ChainCandidate {
    param([string]$ModelId, [string]$Category = 'host')
    if (-not $ModelId) { return }
    if ($chain -contains $ModelId) { return }
    $base = Get-BaseModelId $ModelId
    # T1108 (#1084): role-pool membership + high-privacy (D-247) filters. Both
    # fail closed: an unavailable pool/policy drops every candidate.
    if ($rolePoolActive) {
        if ($rolePoolError) { $reasons.Add("$ModelId excluded: role pool '$Role' unavailable (fail closed)"); return }
        if (-not ($rolePoolChainBases -contains $base)) { $reasons.Add("$ModelId excluded: not in role '$Role' model pool"); return }
    }
    if ($highPrivacyActive) {
        if ($highPrivacyInfo.error) { $reasons.Add("$ModelId excluded: high-privacy policy unavailable (fail closed)"); return }
        $hpVerdict = Get-HighPrivacyModelVerdict -Policy $highPrivacyPolicy -ModelId $ModelId -Instant $highPrivacyInstant
        if (-not $hpVerdict.allowed) { $reasons.Add("$ModelId excluded: high-privacy policy: $($hpVerdict.reason)"); return }
    }
    if (Test-UmbrellaOpencodeModel $ModelId) {
        $reasons.Add("$ModelId excluded: provider is denied by provider_policy.denied_providers")
        return
    }
    # OWNER PROVIDER RULE STOP
    # Owner provider rule (#756 correction 2026-12-25 + clarification 2026-12-26):
    # the active DeepSeek path is provider vercel; paid-provider DeepSeek names
    # are never allowed, and standalone deepseek/* is fallback-only (emitted
    # only through the explicit -AllowStandaloneDeepseek opt-in). Bucket-routed
    # DeepSeek candidates from any other provider are dropped even if a future
    # catalog sync adds them.
    if ($categoryBucketsEnabled -and (@('free', 'cheap', 'local') -contains $Category) -and (Test-DeepSeekModelId $base)) {
        $deepseekProv = Get-ProviderKeyFromModel $base
        $standaloneAllowed = ($AllowStandaloneDeepseek -and $deepseekProv -eq 'deepseek' -and $Category -eq 'cheap')
        if ($deepseekProv -ne 'vercel' -and -not $standaloneAllowed) {
            $reasons.Add("$ModelId excluded: active DeepSeek must route through provider vercel (#756 owner directive); standalone deepseek/* is fallback-only (-AllowStandaloneDeepseek); got provider '$deepseekProv'")
            return
        }
    }
    if (($ExcludeModel -contains $ModelId) -or ($ExcludeModel -contains $base)) { $reasons.Add("$ModelId excluded by -ExcludeModel"); return }
    # T968 (#927): worker-quarantine (data-driven). Applies to all categories so a
    # quarantined model can never enter the worker fallback chain.
    if (Test-WorkerQuarantinedModel $ModelId) { $reasons.Add("$ModelId excluded: worker-quarantined (model-category-buckets.json worker_quarantine; T968/#927)"); return }
    if ($ExcludeLocalModels -and ((Test-LocalModelId $ModelId) -or $Category -eq 'local')) { $reasons.Add("$ModelId excluded by -ExcludeLocalModels (local provider)"); return }
    # T588 (#785): deterministic resident safeguard. GPU-spawning local candidates
    # are opt-in only and residency-safe; a candidate that would replace a loaded
    # resident model is excluded (fail closed when residency cannot be verified).
    $isLocalCandidate = ($Category -eq 'local') -or (Test-LocalModelId $ModelId)
    if ($isLocalCandidate) {
        $localKind = Get-LocalCandidateKind $ModelId
        if ($localKind -eq 'gpu-local') {
            if (-not $AllowLocalGpu) {
                $msg = "resident_conflict: $ModelId excluded: GPU-local candidate requires explicit -AllowLocalGpu opt-in (residency-safe default)"
                $reasons.Add($msg)
                if (-not ($residentConflictExcluded -contains $ModelId)) { $residentConflictExcluded.Add($ModelId) }
                if (-not ($residentConflictReasons -contains $msg)) { $residentConflictReasons.Add($msg) }
                return
            }
            if (-not $residencyChecked) {
                $detail = if ($residencyProbeError) { $residencyProbeError } else { 'residency probe not run or unreachable' }
                $msg = "resident_conflict: $ModelId excluded: cannot verify local residency ($detail); GPU-local candidate fails closed"
                $reasons.Add($msg)
                if (-not ($residentConflictExcluded -contains $ModelId)) { $residentConflictExcluded.Add($ModelId) }
                if (-not ($residentConflictReasons -contains $msg)) { $residentConflictReasons.Add($msg) }
                return
            }
            if (@($loadedResidentIds).Count -gt 0) {
                $residentId = [string](@($loadedResidentIds)[0])
                $msg = "resident_conflict: resident-model conflict - loaded resident '$residentId' blocks GPU-local $ModelId (one-model-resident invariant)"
                $reasons.Add($msg)
                if (-not ($residentConflictExcluded -contains $ModelId)) { $residentConflictExcluded.Add($ModelId) }
                if (-not ($residentConflictReasons -contains $msg)) { $residentConflictReasons.Add($msg) }
                return
            }
        } elseif ($localKind -eq 'resident' -and $residencyChecked -and (@($loadedResidentIds).Count -gt 0)) {
            $matchesResident = $false
            foreach ($rid in @($loadedResidentIds)) {
                if (($base -ieq $rid) -or ($base -match ('/' + [regex]::Escape($rid) + '$'))) { $matchesResident = $true }
            }
            if (-not $matchesResident) {
                $residentId = [string](@($loadedResidentIds)[0])
                $msg = "resident_conflict: resident-model conflict - loaded resident '$residentId' would be replaced by $ModelId"
                $reasons.Add($msg)
                if (-not ($residentConflictExcluded -contains $ModelId)) { $residentConflictExcluded.Add($ModelId) }
                if (-not ($residentConflictReasons -contains $msg)) { $residentConflictReasons.Add($msg) }
                return
            }
        }
    }
    # graceful local degradation (#756): an explicitly unreachable local endpoint
    # skips local bucket candidates with a reason; the chain continues to CHEAP.
    if ($categoryBucketsEnabled -and $Category -eq 'local' -and $localReachable -eq $false) {
        $reasons.Add("$ModelId skipped: local endpoint unreachable per advisory probe (graceful degrade; chain continues)")
        return
    }
    if ($cooling.ContainsKey($ModelId) -or $cooling.ContainsKey($base)) {
        $until = if ($cooling.ContainsKey($ModelId)) { $cooling[$ModelId] } else { $cooling[$base] }
        $reasons.Add("$ModelId cooling off until $(Iso $until) (rate limited); skipped"); return
    }
    if ($softCooling.ContainsKey($ModelId) -or $softCooling.ContainsKey($base)) {
        $sUntil = if ($softCooling.ContainsKey($ModelId)) { $softCooling[$ModelId] } else { $softCooling[$base] }
        $reasons.Add("$ModelId soft backoff until $(Iso $sUntil) (single-session 429 not corroborated; T1104); skipped"); return
    }
    # Provider exemption (#998): DeepSeek routed via a gate-config
    # exemptProviders provider (e.g. vercel) is not peak-price gated;
    # non-exempt DeepSeek stays peak-blocked.
    if ((-not $deepseekAllowed) -and (Test-DeepSeekModelId $base) -and -not (Test-DeepSeekProviderExemptByGate $base)) {
        $reasons.Add("$ModelId omitted: DeepSeek peak-price gate blocks DeepSeek ($($deepseekDecision.reason_code))")
        return
    }
    if ($deepseekAllowed -eq $false -and (Test-DeepSeekModelId $base) -and (Test-DeepSeekProviderExemptByGate $base) -and ($deepseekDecision.reason_code -eq 'peak_window')) {
        $reasons.Add("$ModelId retained: DeepSeek peak gate provider exemption applies (provider_exempt for exempt provider)")
    }
    $prov = Get-ProviderKeyFromModel $base
    $c = Get-CircuitRecord $prov
    if ($c.state -eq 'open') {
        $lastReason = if ($c.failures -and $c.failures.Count -gt 0) { $c.failures[$c.failures.Count - 1].reason } else { 'transport' }
        $reasons.Add("$ModelId excluded: $prov circuit OPEN after $([int]$c.consecutive_failures) consecutive provider.transport failures within 300s ($lastReason); needs a successful health probe")
        return
    }
    foreach ($gateKey in $providerGateMap.Keys) {
        $gatedProviders = @($providerGateMap[$gateKey])
        if ($gatedProviders -notcontains $prov) { continue }
        $h = if ($providerHealth.Contains($gateKey)) { $providerHealth[$gateKey] } else { $null }
        if ($SkipLocalProbe -or $ExcludeLocalModels) {
            $reasons.Add("$ModelId kept: health probe '$gateKey' skipped (-SkipLocalProbe / -ExcludeLocalModels)")
        } elseif ($null -eq $h -or $h.healthy -ne $true) {
            $hReason = if ($h -and $h.reason) { [string]$h.reason } else { 'no probe result' }
            $hStatus = if ($h -and $null -ne $h.http_status) { [string]$h.http_status } else { 'none' }
            $reasons.Add("$ModelId excluded: health probe '$gateKey' unhealthy (reason=$hReason; http_status=$hStatus)")
            return
        }
    }
    $chain.Add($ModelId)
    if (-not $modelCategory.ContainsKey($base)) { $modelCategory[$base] = $Category }
}
function Add-BucketCandidates {
    # Append candidate buckets in configured order. FREE rotation already led
    # depth 1 (freeOrdered); the remaining categories come from bucket data.
    param([string]$ForDepth)
    foreach ($cat in $categoryOrder) {
        if ($cat -eq 'free') {
            if ($ForDepth -eq '1') { foreach ($m in $freeOrdered) { Add-ChainCandidate $m -Category 'free' } }
            continue
        }
        foreach ($e in (Get-BucketEntries $cat)) {
            if (-not $e.active) {
                if (-not $AllowStandaloneDeepseek) {
                    $fi = Format-BucketCandidate $e.model $e.default_variant
                    if (-not ($reasons -contains "inactive fallback entry not emitted: $fi (pass -AllowStandaloneDeepseek to activate)")) {
                        $reasons.Add("inactive fallback entry not emitted: $fi (pass -AllowStandaloneDeepseek to activate)")
                    }
                    continue
                }
            }
            Add-ChainCandidate (Format-BucketCandidate $e.model $e.default_variant) -Category $cat
        }
    }
}
function Test-BucketManagedBase {
    # true when the base model id is governed by the bucket layer (so a host
    # chain slot for it must not be re-added behind a bucket-level skip)
    param([string]$Base)
    if ($freeBaseIds -contains $Base) { return $true }
    foreach ($cat in @('free', 'cheap', 'local')) {
        foreach ($e in (Get-BucketEntries $cat)) { if ($e.model -eq $Base) { return $true } }
    }
    return $false
}
function Add-ResidualHostChain {
    # host-profile chain entries not already represented (by base model id) and
    # not bucket-managed are appended as legacy extras behind the buckets.
    param([string[]]$Slots)
    $presentBase = @{}
    foreach ($m in $chain) { $presentBase[(Get-BaseModelId $m)] = $true }
    foreach ($m in @($Slots)) {
        if (-not $m) { continue }
        $slotBase = Get-BaseModelId $m
        if ($presentBase.ContainsKey($slotBase)) { continue }
        if (Test-BucketManagedBase $slotBase) { continue }
        Add-PolicyChainCandidate $m -Category 'host'
        $presentBase[$slotBase] = $true
    }
}
# Resolve lead/first_pick once (T590/#786). Reversible data-driven override.
$leadResolved = @()
if ($categoryBucketsEnabled) { $leadResolved = @(Get-LeadBucketModels | Where-Object { $_ -and $_.emitted }) }

if ($Escalation) {
    $escalationSlots = @(Get-ProfileChain 'escalation')
    $reasons.Add("escalation: hard-engineering chain ($($escalationSlots -join ' -> '))")
    foreach ($m in $escalationSlots) { Add-PolicyChainCandidate $m }
} elseif ($Depth -eq 1) {
    # T590/#786 temporary owner override: lead/first_pick emitted before FREE rotation.
    # NOT part of rotation cursor math; cooldown/exclude/lease honoured by Add-ChainCandidate.
    # Absent -> previous behaviour (no code change needed to revert; remove bucket lead key).
    $leadModels = @()
    foreach ($lead in @($leadResolved)) {
        if (-not $lead -or -not $lead.emitted) { continue }
        $leadModels += $lead.emitted
        Add-ChainCandidate $lead.emitted -Category 'lead'
    }
    if ($leadModels.Count -gt 0) {
        $reasons.Add("depth 1: lead/first_pick override (temporary, data-driven; remove bucket 'lead' key to restore free-first): $($leadModels -join ' -> ')")
    }
    foreach ($m in $freeOrdered) { Add-ChainCandidate $m -Category 'free' }
    $providerNote = if ($freeProviders.Count -gt 0) { " (providers: $($freeProviders -join ', '))" } else { ' (all registry providers)' }
    if ($categoryBucketsEnabled -and $freeBucketProviders.Count -gt 0) { $providerNote = " (bucket providers: $($freeBucketProviders -join ', '))" }
    if ($freeOrdered.Count -gt 0) {
        $reasons.Add("depth 1: free models in rotation$providerNote (cursor $rotationIndex of $($freeOrdered.Count)): $($freeOrdered -join ' -> ')")
    } else {
        $reasons.Add("depth 1: no eligible+fresh (non-cooling) free model in the infinite-quota registry$providerNote")
    }
    if ($categoryBucketsEnabled) {
        Add-BucketCandidates -ForDepth '1'
        Add-ResidualHostChain -Slots @(Get-ProfileChain 'depth1')
        $reasons.Add("depth 1: category buckets enabled ($($categoryOrder -join ' -> ')); candidates: $($chain -join ' -> ')")
    } else {
        foreach ($m in @(Get-ProfileChain 'depth1')) { Add-ChainCandidate $m }
    }
} else {
    $reasons.Add('depth 2: free-model rotation is not used at depth 2')
    if ($categoryBucketsEnabled) {
        # FREE rotation stays depth-1 only (pre-existing rotation contract); the
        # depth-2 pool is the LOCAL + CHEAP buckets (FREE is still reported in
        # category_buckets as a bucket definition).
        Add-BucketCandidates -ForDepth '2'
        Add-ResidualHostChain -Slots @(Get-ProfileChain 'depth2')
        $reasons.Add("depth 2: category buckets enabled ($($categoryOrder -join ' -> ')); candidates: $($chain -join ' -> ')")
    } else {
        foreach ($m in @(Get-ProfileChain 'depth2')) { Add-ChainCandidate $m }
    }
}

# dedupe preserving order (defensive)
$seen = @{}
$ordered = New-Object System.Collections.Generic.List[string]
foreach ($m in $chain) { if (-not $seen.ContainsKey($m)) { $seen[$m] = $true; $ordered.Add($m) } }

function Get-Tier {
    param([string]$ModelId)
    if (-not $ModelId) { return 'none' }
    $base = Get-BaseModelId $ModelId
    if ($freeCandidates -contains $ModelId -or ($freeBaseIds -contains $base)) { return 'free-rotation' }
    $profileTier = Get-ProfileTier $base
    if ($profileTier -and $profileTier -ne 'fallback') { return $profileTier }
    if ($modelCategory.ContainsKey($base)) { return [string]$modelCategory[$base] }
    return $profileTier
}

# additive category projection for the output JSON (#756)
function Get-CategoryOutput {
    param([string[]]$Ordered)
    $candList = New-Object System.Collections.Generic.List[object]
    $catMap = [ordered]@{}
    foreach ($m in @($Ordered)) {
        if (-not $m) { continue }
        $b = Get-BaseModelId $m
        $cat = if ($modelCategory.ContainsKey($b)) { [string]$modelCategory[$b] } else { $null }
        $candList.Add([ordered]@{
            model      = $m
            base_model = $b
            category   = $cat
            variant    = (Get-VariantOfModel $m)
        })
        if ($cat -and -not $catMap.Contains($b)) { $catMap[$b] = $cat }
    }
    return [ordered]@{
        selected_category    = if ($candList.Count -gt 0) { $candList[0].category } else { $null }
        candidates           = @($candList.ToArray())
        candidate_categories = $catMap
    }
}
function Get-CategoryBucketSummary {
    $summary = [ordered]@{
        enabled           = [bool]$categoryBucketsEnabled
        path              = $categoryBucketsResolvedPath
        order             = @($categoryOrder)
        lead              = @()
        free              = @()
        cheap             = @()
        local             = @()
        inactive_fallbacks = @()
    }
    if ($categoryBucketsEnabled) {
        $summary.free = @($freeCandidates.ToArray())
        foreach ($lead in @($leadResolved)) { $summary.lead += $lead.emitted }
        foreach ($cat in @('cheap', 'local')) {
            $list = New-Object System.Collections.Generic.List[string]
            foreach ($e in (Get-BucketEntries $cat)) {
                $emitted = Format-BucketCandidate $e.model $e.default_variant
                if (Test-UmbrellaOpencodeModel $emitted) { continue }
                if (-not $e.active) {
                    if (-not ($summary.inactive_fallbacks -contains $emitted)) { $summary.inactive_fallbacks += $emitted }
                    if (-not $AllowStandaloneDeepseek) { continue }
                }
                if (-not ($list -contains $emitted)) { $list.Add($emitted) }
            }
            $summary[$cat] = @($list.ToArray())
        }
    }
    return $summary
}

# --- Paid routing guard (T920, #837) -----------------------------------------
# Restricts expensive paid routes and enforces per-task/session/daily paid budgets.
# Policy is data-driven (docs/registries/worker-models/paid-routing-policy.json).
# Restricted-model enforcement is fail-closed when policy is present/defaulted;
# DB budget checks are fail-soft when DB/python is unavailable (restriction still applies).
$paidRoutingGuard = [ordered]@{
    enabled = $false
    policy_path = $null
    policy_source = 'none'
    restricted_models = @()
    blocked_models = @()
    budget_blocked = $false
    budget_reason = $null
    daily_usd = $null
    daily_window = 'utc_day'
    utc_day = $null
    ledger_path = $null
    ledger_usd = $null
    db_utc_day_usd = $null
    session_usd = $null
    task_usd = $null
    routed_to_free = @()
    routed_to_local = @()
    drop_reason = $null
    drop_recorded = $false
    drop_record_error = $null
}
if (-not $NoPaidRoutingGuard) {
    $paidRoutingGuard.enabled = $true
    $prPolicyPath = $PaidRoutingPolicyPath
    if (-not $prPolicyPath) { $prPolicyPath = Join-Path $repoRoot 'docs\registries\worker-models\paid-routing-policy.json' }
    $paidRoutingGuard.policy_path = $prPolicyPath
    $prPolicy = $null
    if (Test-Path -LiteralPath $prPolicyPath -PathType Leaf) {
        try {
            $prRaw = [System.IO.File]::ReadAllText($prPolicyPath)
            if (-not [string]::IsNullOrWhiteSpace($prRaw)) { $prPolicy = $prRaw | ConvertFrom-Json; $paidRoutingGuard.policy_source = 'file' }
        } catch {
            $reasons.Add("paid routing policy unreadable; using defaults ($prPolicyPath): $($_.Exception.Message)")
            $prPolicy = $null
        }
    }
    if ($null -eq $prPolicy) {
        # Safe defaults matching T916 R4 / #837
        $prPolicy = [pscustomobject]@{
            enforce_restricted_models = $true
            enforce_budgets = $true
            restricted_paid_models = @('vercel/deepseek/deepseek-v4.1-flash-1214', 'commandcode/deepseek/deepseek-v4.1-flash-fast')
            restricted_model_patterns = @()
            per_task_paid_budget_usd = 1.0
            per_session_paid_budget_usd = 3.0
            daily_paid_budget_usd = 5.0
        }
        if ($paidRoutingGuard.policy_source -eq 'none') { $paidRoutingGuard.policy_source = 'default' }
    }
    $prEnforceRestricted = $true
    $prEnforceBudgets = $true
    $prRestricted = @('vercel/deepseek/deepseek-v4.1-flash-1214', 'commandcode/deepseek/deepseek-v4.1-flash-fast')
    # TEMPORARY (#1132, owner directive 2026-12-31): budget-exempt routes bypass
    # the daily paid budget block (which falls back to the restricted guard set).
    # Safe default: empty (no exemption) until the shipped policy lists one.
    $prBudgetExempt = @()
    $prPatterns = @()
    $prDailyBudget = 5.0
    $prSessionBudget = 3.0
    $prTaskBudget = 1.0
    $p = $prPolicy.PSObject.Properties['enforce_restricted_models']; if ($p) { $prEnforceRestricted = [bool]$p.Value }
    $p = $prPolicy.PSObject.Properties['enforce_budgets']; if ($p) { $prEnforceBudgets = [bool]$p.Value }
    $p = $prPolicy.PSObject.Properties['restricted_paid_models']; if ($p -and $null -ne $p.Value) { $prRestricted = @($p.Value) }
    $p = $prPolicy.PSObject.Properties['budget_exempt_models']; if ($p -and $null -ne $p.Value) { $prBudgetExempt = @($p.Value) }
    $p = $prPolicy.PSObject.Properties['restricted_model_patterns']; if ($p -and $null -ne $p.Value) { $prPatterns = @($p.Value) }
    $p = $prPolicy.PSObject.Properties['daily_paid_budget_usd']; if ($p -and $null -ne $p.Value) { $prDailyBudget = [double]$p.Value }
    $p = $prPolicy.PSObject.Properties['per_session_paid_budget_usd']; if ($p -and $null -ne $p.Value) { $prSessionBudget = [double]$p.Value }
    $p = $prPolicy.PSObject.Properties['per_task_paid_budget_usd']; if ($p -and $null -ne $p.Value) { $prTaskBudget = [double]$p.Value }
    $paidRoutingGuard.restricted_models = @($prRestricted)

    # T1105 (#1080): UTC-day paid spend ledger (deterministic spend events +
    # DB UTC-day snapshot; effective daily = max(ledger, db)).
    $prLedgerPath = $PaidSpendLedgerPath
    if (-not $prLedgerPath) { $prLedgerPath = Join-Path $repoRoot 'orchestration\state\paid-spend-ledger.json' }
    $paidRoutingGuard.ledger_path = $prLedgerPath

    # Local provider set (host profile local.providers + gpu/resident providers).
    $profileLocalProviders = @{}
    foreach ($lp in @(Get-LocalProviderList)) { if ($lp) { $profileLocalProviders[[string]$lp] = $true } }
    foreach ($lpKey in @('gpu_providers', 'resident_providers')) {
        foreach ($lp in @(Get-LocalProfileProviders $lpKey)) { if ($lp) { $profileLocalProviders[[string]$lp] = $true } }
    }

    function Test-PrBudgetExempt([string]$ModelId) {
        # TEMPORARY (#1132): base-model-id match against budget_exempt_models.
        $base = Get-BaseModelId $ModelId
        foreach ($m in @($prBudgetExempt)) { if ($m -and $base -eq (Get-BaseModelId ([string]$m))) { return [string]$m } }
        return $null
    }
    function Test-PrModelRestricted([string]$ModelId) {
        $base = Get-BaseModelId $ModelId
        foreach ($m in @($prRestricted)) { if ($m -and $base -eq (Get-BaseModelId ([string]$m))) { return [string]$m } }
        foreach ($pat in @($prPatterns)) {
            if (-not $pat) { continue }
            try { if ($base -match [string]$pat) { return [string]$pat } } catch { }
        }
        return $null
    }
    function Test-PrFreeModel([string]$ModelId) {
        $base = Get-BaseModelId $ModelId
        if ($freeCandidates -contains $ModelId -or ($freeBaseIds -contains $base)) { return $true }
        return $false
    }
    function Test-PrLocalModel([string]$ModelId) {
        $base = Get-BaseModelId $ModelId
        $prov = if ($base -match '^([^/]+)/') { $Matches[1] } else { '' }
        if ($localProviders -contains $prov) { return $true }
        if ($profileLocalProviders -and $profileLocalProviders.ContainsKey($prov)) { return $true }
        return $false
    }
    function Test-PrPaidModel([string]$ModelId) {
        if (Test-PrFreeModel $ModelId) { return $false }
        if (Test-PrLocalModel $ModelId) { return $false }
        return $true
    }
    function Save-PrLedgerDrop {
        # Record the routing drop decision (paid -> free/local) on the UTC-day
        # ledger entry. Shared helper (T1114/#1097): cross-process lock
        # ($Path.lock, FileShare.None) + atomic temp/move lives in
        # paid-spend-ledger-lib.ps1 (same helper as paid-routing-guard.ps1).
        param([string]$Path, [long]$NowMsEpoch, [string]$DayKey, [string]$Reason, [string[]]$Dropped, [string[]]$Free, [string[]]$Local, [string]$Selected)
        # Statement call: the drop record is not emitted on the selector stdout.
        $null = Set-PaidLedgerDrop -Path $Path -NowMsEpoch $NowMsEpoch -Reason $Reason -Dropped $Dropped -Free $Free -Local $Local -Selected $Selected
    }

    # Budget check (UTC-day daily + session + task). DB read is fail-soft; the
    # UTC-day ledger is evaluated even when the DB is unavailable.
    $prBudgetBlockPaid = $false
    if ($prEnforceBudgets) {
        $prDb = $PaidRoutingDbPath
        if (-not $prDb) { $prDb = Join-Path $env:USERPROFILE '.local\share\opencode\opencode.db' }
        $prNowMs = if ($null -ne $PaidRoutingNowMs) { [long]$PaidRoutingNowMs } else { [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) }
        $prNowDto = [DateTimeOffset]::FromUnixTimeMilliseconds($prNowMs)
        $prUtcDay = $prNowDto.UtcDateTime.ToString('yyyy-MM-dd')
        $prDayMidnightUtc = [DateTime]::SpecifyKind($prNowDto.UtcDateTime.Date, [System.DateTimeKind]::Utc)
        $prDayStartMs = [long]([DateTimeOffset]$prDayMidnightUtc).ToUnixTimeMilliseconds()
        $prDayEndMs = $prDayStartMs + 86400000
        $paidRoutingGuard.utc_day = $prUtcDay

        # ledger spend for the UTC day (event total vs measured snapshot; max)
        $prLedgerUsd = 0.0
        $prLedgerFound = $false
        $prDbSpendRead = $false
        if (Test-Path -LiteralPath $prLedgerPath -PathType Leaf) {
            try {
                $prLedgerDoc = Read-PaidLedgerFile -Path $prLedgerPath
                if ($prLedgerDoc.days.Contains($prUtcDay)) {
                    $prLedgerFound = $true
                    $dd = $prLedgerDoc.days[$prUtcDay]
                    $prLedgerUsd = [double]$dd.events_total_usd
                    $mCost = Get-PaidLedgerJsonProperty $dd.measured 'cost_usd'
                    if ($null -ne $mCost -and [double]$mCost -gt $prLedgerUsd) { $prLedgerUsd = [double]$mCost }
                }
            } catch {
                $reasons.Add("paid routing guard: ledger unreadable ($($_.Exception.Message))")
            }
        }
        $paidRoutingGuard.ledger_usd = [math]::Round($prLedgerUsd, 6)

        # task budget from state file
        $prStatePath = $PaidRoutingStatePath
        if (-not $prStatePath) { $prStatePath = Join-Path $repoRoot 'orchestration\state\paid-routing-budget-state.json' }
        if ($PaidRoutingTaskId -and (Test-Path -LiteralPath $prStatePath -PathType Leaf)) {
            try {
                $stRaw = [System.IO.File]::ReadAllText($prStatePath)
                if (-not [string]::IsNullOrWhiteSpace($stRaw)) {
                    $st = $stRaw | ConvertFrom-Json
                    $tp = $st.PSObject.Properties['tasks']
                    if ($tp -and $null -ne $tp.Value) {
                        $te = $tp.Value.PSObject.Properties[$PaidRoutingTaskId]
                        if ($te -and $null -ne $te.Value) {
                            $cv = $te.Value.PSObject.Properties['cost_usd']
                            if ($cv) { $paidRoutingGuard.task_usd = [double]$cv.Value }
                        }
                    }
                }
            } catch { }
        }
        # daily/session from DB over the UTC day via python (fail-soft)
        if (Test-Path -LiteralPath $prDb -PathType Leaf) {
            $prPy = @'
import json, sqlite3, sys
db = sys.argv[1].replace('\\','/')
start_ms, end_ms, now_ms = int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
session_id = sys.argv[5] if len(sys.argv) > 5 else ''
cutoff = now_ms - 720 * 3600 * 1000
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
uri = 'file:' + db + '?mode=ro'
con = sqlite3.connect(uri, uri=True)
try:
    cost = 0.0
    provs = {}
    for (raw,) in con.execute("SELECT data FROM session_message WHERE type='assistant' AND time_created >= ? AND time_created < ?", (start_ms, end_ms)):
        try:
            data = json.loads(raw)
        except Exception:
            continue
        c = data.get('cost')
        if isinstance(c, (int, float)) and c > 0:
            cost += float(c)
            p = prov_of(data)
            provs[p] = round(provs.get(p, 0.0) + float(c), 6)
    sess = 0.0
    if session_id:
        for (raw,) in con.execute("SELECT data FROM session_message WHERE type='assistant' AND time_created >= ? AND session_id = ?", (cutoff, session_id)):
            try:
                data = json.loads(raw)
            except Exception:
                continue
            c = data.get('cost')
            if isinstance(c, (int, float)) and c > 0:
                sess += float(c)
    print(json.dumps({'ok': True, 'daily_usd': round(cost, 6), 'providers': provs, 'session_usd': round(sess, 6)}))
finally:
    con.close()
'@
            $tmpPy = Join-Path ([System.IO.Path]::GetTempPath()) ("prg-sel-" + [Guid]::NewGuid().ToString('n') + '.py')
            try {
                [System.IO.File]::WriteAllText($tmpPy, $prPy, (New-Object System.Text.UTF8Encoding($false)))
                $pyOut = & python $tmpPy $prDb ([string]$prDayStartMs) ([string]$prDayEndMs) ([string]$prNowMs) $PaidRoutingSessionId 2>&1
                if ($LASTEXITCODE -eq 0) {
                    $pyTxt = (($pyOut | ForEach-Object { [string]$_ }) -join "`n").Trim()
                    if ($pyTxt) {
                        $pyObj = $pyTxt | ConvertFrom-Json
                        if ($pyObj.ok) {
                            $paidRoutingGuard.db_utc_day_usd = [double]$pyObj.daily_usd
                            $prDbSpendRead = $true
                            if ($PaidRoutingSessionId) { $paidRoutingGuard.session_usd = [double]$pyObj.session_usd }
                        }
                    }
                } else {
                    $reasons.Add('paid routing guard: DB budget check skipped (python query failed)')
                }
            } catch {
                $reasons.Add("paid routing guard: DB budget check skipped ($($_.Exception.Message))")
            } finally {
                Remove-Item -LiteralPath $tmpPy -ErrorAction SilentlyContinue
            }
        }
        $prHasDailySpend = ($prLedgerFound -or $prDbSpendRead)
        $prEffectiveDaily = $prLedgerUsd
        if ($null -ne $paidRoutingGuard.db_utc_day_usd -and [double]$paidRoutingGuard.db_utc_day_usd -gt $prEffectiveDaily) {
            $prEffectiveDaily = [double]$paidRoutingGuard.db_utc_day_usd
        }
        if ($prHasDailySpend) { $paidRoutingGuard.daily_usd = [math]::Round($prEffectiveDaily, 6) }
        if ($prHasDailySpend -and $prEffectiveDaily -ge $prDailyBudget) {
            $prBudgetBlockPaid = $true; $paidRoutingGuard.budget_blocked = $true
            $paidRoutingGuard.budget_reason = "daily paid budget exceeded (UTC day $prUtcDay): $([math]::Round($prEffectiveDaily,4)) >= $prDailyBudget USD (ledger=$([math]::Round($prLedgerUsd,4)), db=$($paidRoutingGuard.db_utc_day_usd))"
        } elseif ($PaidRoutingSessionId -and $null -ne $paidRoutingGuard.session_usd -and [double]$paidRoutingGuard.session_usd -ge $prSessionBudget) {
            $prBudgetBlockPaid = $true; $paidRoutingGuard.budget_blocked = $true
            $paidRoutingGuard.budget_reason = "session paid budget exceeded: $($paidRoutingGuard.session_usd) >= $prSessionBudget USD"
        } elseif ($PaidRoutingTaskId -and $null -ne $paidRoutingGuard.task_usd -and [double]$paidRoutingGuard.task_usd -ge $prTaskBudget) {
            $prBudgetBlockPaid = $true; $paidRoutingGuard.budget_blocked = $true
            $paidRoutingGuard.budget_reason = "task paid budget exceeded: $($paidRoutingGuard.task_usd) >= $prTaskBudget USD"
        }
        if ($prBudgetBlockPaid) { $reasons.Add("paid routing guard: $($paidRoutingGuard.budget_reason)") }
    }

    # Apply filter
    $prKept = New-Object System.Collections.Generic.List[string]
    $prBlocked = New-Object System.Collections.Generic.List[string]
    foreach ($m in $ordered) {
        $base = Get-BaseModelId $m
        $blockReason = $null
        if ($prEnforceRestricted) {
            $hit = Test-PrModelRestricted $m
            if ($hit) { $blockReason = "restricted_paid_route:$hit" }
        }
        if (-not $blockReason -and $prBudgetBlockPaid -and (Test-PrPaidModel $m)) {
            $exemptHit = Test-PrBudgetExempt $m
            if ($exemptHit) {
                $reasons.Add("paid routing guard: kept $m (budget_exempt_route:$exemptHit; TEMPORARY #1132 owner directive 2026-12-31: bypasses paid_budget_exceeded)")
            } else {
                $blockReason = "paid_budget_exceeded"
            }
        }
        if ($blockReason) {
            $prBlocked.Add($m)
            $reasons.Add("paid routing guard: excluded $m ($blockReason)")
        } else {
            $prKept.Add($m)
        }
    }
    if ($prBlocked.Count -gt 0) {
        $ordered = $prKept
        $paidRoutingGuard.blocked_models = @($prBlocked.ToArray())
        $reasons.Add("paid routing guard: removed $($prBlocked.Count) candidate(s); $($ordered.Count) remain")
    } else {
        $reasons.Add('paid routing guard: no candidates blocked')
    }

    # T1105 (#1080): on budget exceed, paid models were removed and free/local
    # candidates lead the chain. Record the drop decision (reason + routed
    # targets) on the UTC-day ledger for auditability.
    if ($prBudgetBlockPaid) {
        $prRouteFree = New-Object System.Collections.Generic.List[string]
        $prRouteLocal = New-Object System.Collections.Generic.List[string]
        foreach ($m in $ordered) {
            if (Test-PrFreeModel $m) { $prRouteFree.Add($m) }
            elseif (Test-PrLocalModel $m) { $prRouteLocal.Add($m) }
        }
        $paidRoutingGuard.routed_to_free = @($prRouteFree.ToArray())
        $paidRoutingGuard.routed_to_local = @($prRouteLocal.ToArray())
        $paidRoutingGuard.drop_reason = [string]$paidRoutingGuard.budget_reason
        $prSelFirst = if ($ordered.Count -gt 0) { [string]$ordered[0] } else { '' }
        try {
            Save-PrLedgerDrop -Path $prLedgerPath -NowMsEpoch $prNowMs -DayKey $prUtcDay -Reason ([string]$paidRoutingGuard.budget_reason) -Dropped @($prBlocked.ToArray()) -Free @($prRouteFree.ToArray()) -Local @($prRouteLocal.ToArray()) -Selected $prSelFirst
            $paidRoutingGuard.drop_recorded = $true
            $reasons.Add("paid routing guard: drop recorded on ledger ($prUtcDay): reason=$($paidRoutingGuard.budget_reason); routed_to_free=$(@($prRouteFree.ToArray()) -join ','); routed_to_local=$(@($prRouteLocal.ToArray()) -join ','); selected=$prSelFirst")
        } catch {
            $paidRoutingGuard.drop_record_error = $_.Exception.Message
            $reasons.Add("paid routing guard: drop not recorded on ledger: $($_.Exception.Message)")
        }
    }
} else {
    $reasons.Add('paid routing guard disabled (-NoPaidRoutingGuard)')
}

$evidence = [ordered]@{ infinite_quota = $null; cheaper_audit = $null }
if ($infReg) { $evidence.infinite_quota = if ($freeEvidence) { $freeEvidence } else { $infReg.retrieved_at } }
if ($cheapReg) { $evidence.cheaper_audit = $cheapReg.audit_at }
$cooldownState = [ordered]@{ path = $CooldownStatePath; active = @($cooling.Keys | Sort-Object); soft_active = @($softCooling.Keys | Sort-Object) }
$residentConflictInfo = [ordered]@{
    checked        = [bool]$residencyChecked
    endpoint       = $effectiveLocalUrl
    loaded_models  = @($loadedResidentIds)
    gpu_local_opt_in = [bool]$AllowLocalGpu
    excluded       = @($residentConflictExcluded.ToArray())
    reason         = $(if ($residentConflictReasons.Count -gt 0) { ($residentConflictReasons.ToArray() -join '; ') } else { $null })
}

# --- T1104 fail-open: a fully cooled/excluded chain must not return null while
# a resident local or verified-ZDR model exists (0-token deterministic fallback).
# Candidate derivation is data-driven (buckets + host profile local providers):
# no host identity is hardcoded in this shipped tool.
$failOpenInfo = [ordered]@{ used = $false; model = $null; category = $null; reason = $null }
if ($ordered.Count -eq 0) {
    $failOpenModel = $null
    $failOpenCategory = $null
    $failOpenReason = $null
    $failOpenBlocked = $false
    if ($highPrivacyActive -and $highPrivacyInfo.error) {
        $reasons.Add('fail-open skipped: high-privacy policy unavailable (fail closed)')
        $failOpenBlocked = $true
    }
    if ($rolePoolActive -and $rolePoolError) {
        $reasons.Add('fail-open skipped: role pool unavailable (fail closed)')
        $failOpenBlocked = $true
    }
    $localCandidates = New-Object System.Collections.Generic.List[string]
    if ($failOpenBlocked) {
    } elseif ($ExcludeLocalModels) {
        $reasons.Add('fail-open skipped: local models excluded (-ExcludeLocalModels)')
    } else {
        $localBaseSet = @{}
        foreach ($e in (Get-BucketEntries 'local')) {
            if (-not $e.model) { continue }
            if (-not $e.active -and -not $AllowStandaloneDeepseek) { continue }
            $em = Format-BucketCandidate ([string]$e.model) ([string]$e.default_variant)
            $eb = Get-BaseModelId $em
            if ($eb) { $localBaseSet[$eb] = $true }
            if (-not ($localCandidates -contains $em)) { $localCandidates.Add($em) }
        }
        $slotSets = @()
        $slotSets += ,@(Get-ProfileChain 'depth1')
        $slotSets += ,@(Get-ProfileChain 'depth2')
        $slotSets += ,@(Get-ProfileChain 'escalation')
        foreach ($slotSet in $slotSets) {
            foreach ($slot in $slotSet) {
                if (-not $slot) { continue }
                $sb = Get-BaseModelId ([string]$slot)
                if (-not $sb) { continue }
                $sp = Get-ProviderKeyFromModel $sb
                $isLocalSlot = ($localProviders.Count -gt 0 -and ($localProviders -contains $sp)) -or $localBaseSet.ContainsKey($sb) -or (Test-LocalModelId $sb)
                if (-not $isLocalSlot) { continue }
                $em = [string]$slot
                if ($categoryBucketsEnabled -and -not (Get-VariantOfModel $em)) {
                    $dv = Get-BucketDefaultVariantForBase $sb
                    if ($dv) { $em = Format-BucketCandidate $em $dv }
                }
                if (-not ($localCandidates -contains $em)) { $localCandidates.Add($em) }
            }
        }
        foreach ($localModel in $localCandidates) {
            $baseLocal = Get-BaseModelId $localModel
            if (($ExcludeModel -contains $localModel) -or ($ExcludeModel -contains $baseLocal)) {
                $reasons.Add("fail-open skipped for ${localModel}: excluded by -ExcludeModel"); continue
            }
            if ($rolePoolActive -and -not ($rolePoolChainBases -contains $baseLocal)) {
                $reasons.Add("fail-open skipped for ${localModel}: not in role '$Role' model pool"); continue
            }
            if ($highPrivacyActive) {
                $hpLocalVerdict = Get-HighPrivacyModelVerdict -Policy $highPrivacyPolicy -ModelId $localModel -Instant $highPrivacyInstant
                if (-not $hpLocalVerdict.allowed) { $reasons.Add("fail-open skipped for ${localModel}: high-privacy policy: $($hpLocalVerdict.reason)"); continue }
            }
            if (Test-WorkerQuarantinedModel $localModel) {
                $reasons.Add("fail-open skipped for ${localModel}: worker-quarantined"); continue
            }
            if (Test-UmbrellaOpencodeModel $localModel) {
                $reasons.Add("fail-open skipped for ${localModel}: umbrella provider rejected"); continue
            }
            if ($localReachable -eq $false) {
                $reasons.Add("fail-open skipped for ${localModel}: local endpoint unreachable per advisory probe"); continue
            }
            $localKind = Get-LocalCandidateKind $localModel
            if ($localKind -eq 'gpu-local') {
                if (-not $AllowLocalGpu -or -not $residencyChecked) {
                    $reasons.Add("fail-open skipped for ${localModel}: GPU-local candidate requires -AllowLocalGpu and verified residency"); continue
                }
                if (@($loadedResidentIds).Count -gt 0) {
                    $reasons.Add("fail-open skipped for ${localModel}: loaded resident '$([string](@($loadedResidentIds)[0]))' blocks GPU-local spawn"); continue
                }
            } elseif ($localKind -eq 'resident' -and $residencyChecked -and (@($loadedResidentIds).Count -gt 0)) {
                $matchesResident = $false
                foreach ($rid in @($loadedResidentIds)) {
                    if ($rid -and (($baseLocal -ieq $rid) -or ($baseLocal -match ('/' + [regex]::Escape($rid) + '$')))) { $matchesResident = $true }
                }
                if (-not $matchesResident) {
                    $reasons.Add("fail-open skipped for ${localModel}: loaded resident '$([string](@($loadedResidentIds)[0]))' would be replaced"); continue
                }
            }
            if (-not $deepseekAllowed -and (Test-DeepSeekModelId $baseLocal)) {
                $reasons.Add("fail-open skipped for ${localModel}: DeepSeek peak-price gate blocks DeepSeek ($($deepseekDecision.reason_code))"); continue
            }
            $provLocal = Get-ProviderKeyFromModel $baseLocal
            $cLocal = Get-CircuitRecord $provLocal
            if ($cLocal.state -eq 'open') {
                $reasons.Add("fail-open skipped for ${localModel}: $provLocal circuit OPEN"); continue
            }
            $gateBlocked = $false
            foreach ($gateKey in $providerGateMap.Keys) {
                $gatedProviders = @($providerGateMap[$gateKey])
                if ($gatedProviders -notcontains $provLocal) { continue }
                $h = if ($providerHealth.Contains($gateKey)) { $providerHealth[$gateKey] } else { $null }
                if ($SkipLocalProbe -or $ExcludeLocalModels) { continue }
                if ($null -eq $h -or $h.healthy -ne $true) {
                    $reasons.Add("fail-open skipped for ${localModel}: health probe '$gateKey' unhealthy"); $gateBlocked = $true; break
                }
            }
            if ($gateBlocked) { continue }
            if ($paidRoutingGuard -and $paidRoutingGuard.Contains('blocked_models')) {
                $prBlocked = @($paidRoutingGuard.blocked_models)
                if (($prBlocked -contains $localModel) -or ($prBlocked -contains $baseLocal)) {
                    $reasons.Add("fail-open skipped for ${localModel}: paid routing guard blocked"); continue
                }
            }
            $failOpenModel = $localModel
            $failOpenCategory = 'local'
            $failOpenReason = "fail-open (T1104): all candidates cooled/excluded; falling back to resident local $localModel"
            break
        }
    }
    if (-not $failOpenModel -and -not $failOpenBlocked -and $RegistryDir) {
        # verified-ZDR registry entry (data-driven; never assumed)
        $regPathZ = Join-Path $RegistryDir 'infinite-quota-registry.json'
        if (Test-Path -LiteralPath $regPathZ) {
            try {
                $regObjZ = [System.IO.File]::ReadAllText($regPathZ) | ConvertFrom-Json
                $maxAgeZ = 7
                if ($regObjZ.max_age_days) { $maxAgeZ = [int]$regObjZ.max_age_days }
                foreach ($e in @($regObjZ.entries)) {
                    if (-not $e) { continue }
                    if ([string]$e.eligibility_status -ne 'eligible') { continue }
                    if ($e.type -and [string]$e.type -ne 'chat') { continue }
                    $isZdr = $false
                    if ($e.PSObject.Properties['zdr'] -and [bool]$e.zdr) { $isZdr = $true }
                    if ($e.PSObject.Properties['zero_data_retention'] -and [bool]$e.zero_data_retention) { $isZdr = $true }
                    if ([string]$e.reliability_notes -match 'zdr\s*=\s*true') { $isZdr = $true }
                    if (-not $isZdr) { continue }
                    $mid = [string]$e.model_id; $prov = [string]$e.provider
                    if (-not $mid -or -not $prov) { continue }
                    $zid = "$prov/$mid"
                    $zbase = Get-BaseModelId $zid
                    if (($ExcludeModel -contains $zid) -or ($ExcludeModel -contains $zbase)) { continue }
                    if ($rolePoolActive -and -not ($rolePoolChainBases -contains $zbase)) { continue }
                    if ($highPrivacyActive) {
                        $hpZdrVerdict = Get-HighPrivacyModelVerdict -Policy $highPrivacyPolicy -ModelId $zid -Instant $highPrivacyInstant
                        if (-not $hpZdrVerdict.allowed) { $reasons.Add("fail-open ZDR candidate ${zid} skipped: $($hpZdrVerdict.reason)"); continue }
                    }
                    if (Test-WorkerQuarantinedModel $zid) { continue }
                    if ($ExcludeLocalModels -and (Test-LocalModelId $zid)) { continue }
                    if ($paidRoutingGuard -and $paidRoutingGuard.Contains('blocked_models')) {
                        $prBlocked = @($paidRoutingGuard.blocked_models)
                        if (($prBlocked -contains $zid) -or ($prBlocked -contains $zbase)) { continue }
                    }
                    $ts = if ($e.last_verified_at) { $e.last_verified_at } else { $e.retrieved_at }
                    if (-not (Test-Fresh -Timestamp $ts -NowUtc $utc -MaxAgeDays $maxAgeZ)) { continue }
                    $failOpenModel = $zid
                    $failOpenCategory = 'zdr'
                    $failOpenReason = "fail-open (T1104): all candidates cooled/excluded; falling back to verified-ZDR $zid"
                    break
                }
            } catch {
                $reasons.Add("fail-open ZDR scan failed: $($_.Exception.Message)")
            }
        }
    }
    if ($failOpenModel) {
        $ordered.Add($failOpenModel)
        $foBase = Get-BaseModelId $failOpenModel
        if (-not $modelCategory.ContainsKey($foBase)) { $modelCategory[$foBase] = $failOpenCategory }
        $reasons.Add($failOpenReason)
        $failOpenInfo = [ordered]@{ used = $true; model = $failOpenModel; category = $failOpenCategory; reason = $failOpenReason }
    }
}


if ($ordered.Count -eq 0) {
    $reasons.Add('no eligible worker model - escalate to Oscar/owner')
    $emptyCatOut = Get-CategoryOutput @()
    $emptyBucketSummary = Get-CategoryBucketSummary
    $result = [ordered]@{
        depth = $Depth
        escalation = [bool]$Escalation
        exclude_local_models = [bool]$ExcludeLocalModels
        host_profile = $hostProfileInfo
        selected_model = $null
        fallback_chain = @()
        selected_category = $null
        candidates = @()
        candidate_categories = [ordered]@{}
        category_buckets = $emptyBucketSummary
        resident_conflict = $residentConflictInfo
        tier = 'none'
        rotation_index = $null
        rotation_count = 0
        fail_open = $failOpenInfo
        reasons = @($reasons)
        registry_evidence_timestamps = $evidence
        local_availability = $localSnapshot
        provider_health = $providerHealth
        healthy_candidates = @()
        cooldown_state = $cooldownState
        deepseek_gate = $deepseekGateInfo
        paid_routing_guard = $paidRoutingGuard
        high_privacy = $highPrivacyInfo
        role_pool = $rolePoolInfo
        checked_at = $checkedAt
    }
    Emit-Result $result
    exit 1
}

# advance rotation cursor when a free model leads the depth-1 chain
if ($NoRotationAdvance) {
    $reasons.Add('rotation cursor not advanced (-NoRotationAdvance)')
} elseif (-not $Escalation -and $Depth -eq 1 -and $freeOrdered.Count -gt 0 -and $nextCursor -ne $null) {
    try {
        $stateDir = Split-Path -Parent $RotationStatePath
        if ($stateDir -and -not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Force -Path $stateDir | Out-Null }
        $stateObj = [ordered]@{ schema_version = '1.0'; cursor = $nextCursor; updated_at = $checkedAt }
        $stateTmp = "$RotationStatePath.tmp-$PID"
        [System.IO.File]::WriteAllText($stateTmp, ($stateObj | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $stateTmp -Destination $RotationStatePath -Force
        $reasons.Add("rotation cursor advanced to $nextCursor")
    } catch {
        $reasons.Add("rotation state not persisted: $($_.Exception.Message)")
    }
}

$selected = $ordered[0]
if ($SkipLocalProbe) { }
elseif ($null -eq $localReachable) { }
elseif ($localReachable) { $reasons.Add('local inference probe reachable') }
else { $reasons.Add('local inference probe unreachable (local candidates skipped; remote candidates remain; dispatch attempt decides)') }

$catOut = Get-CategoryOutput @($ordered.ToArray())
$bucketSummary = Get-CategoryBucketSummary
$result = [ordered]@{
    depth = $Depth
    escalation = [bool]$Escalation
    exclude_local_models = [bool]$ExcludeLocalModels
    host_profile = $hostProfileInfo
    selected_model = $selected
    fallback_chain = @($ordered)
    selected_category = $catOut.selected_category
    candidates = @($catOut.candidates)
    candidate_categories = $catOut.candidate_categories
    category_buckets = $bucketSummary
    resident_conflict = $residentConflictInfo
    tier = Get-Tier $selected
    rotation_index = $rotationIndex
    rotation_count = $freeCandidates.Count
    fail_open = $failOpenInfo
    reasons = @($reasons)
    registry_evidence_timestamps = $evidence
    local_availability = $localSnapshot
    provider_health = $providerHealth
    healthy_candidates = @($ordered.ToArray())
    cooldown_state = $cooldownState
    deepseek_gate = $deepseekGateInfo
    paid_routing_guard = $paidRoutingGuard
    high_privacy = $highPrivacyInfo
    role_pool = $rolePoolInfo
    checked_at = $checkedAt
}
Emit-Result $result
exit 0
