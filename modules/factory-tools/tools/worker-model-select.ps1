<#
.SYNOPSIS
    Dispatch-time selector for worker model allocation (T075 #161; depth-based
    rotation/fallback policy, owner directive 2026-12-18; #279 basalt/qwen4-local).

.DESCRIPTION
    Owner policy (current harness, 2026-12-20; supersedes 2026-12-18):

      Depth 1 (subagent dispatched by the orchestrator / top level):
        free opencode-go models in rotation
          -> basalt/qwen4-local
          -> opencode-go/hy4-flash

      Depth 2 (child spawned by a level-1 worker):
        basalt/qwen4-local
          -> opencode-go/hy4-flash

      Escalation (-Escalation, hard engineering only):
        opencode-go/deepseek-v4.1-flash
          -> opencode-go/hy4-flash
          -> basalt/qwen4-local

    Prints JSON with an ordered candidate chain. `selected_model` is the first
    candidate (pass it as the subagent tool's `model`); on a rate limit
    (429/quota), a dispatch timeout, or model/provider failure the orchestrator
    swaps to the next entry in `fallback_chain` and retries the same brief. A
    failed model is NEVER retried in the same rotation: mark it with
    `-ExcludeModel`, or let worker-rate-limit-check.ps1 cool it off (the
    selector omits cooling models). Record every swap (model, reason,
    timestamp) in the task journal; `-RecordPath` keeps a selector audit trail.

    `-ExcludeLocalModels` is a read-only maintenance switch (#302): it drops
    every local-provider model from the chain for this dispatch (default OFF =
    chain unchanged). It never loads, unloads, restarts or stops any inference
    server; the advisory health probe is skipped entirely while it is ON.

    DeepSeek peak-price gate (#304): the selector evaluates the DeepSeek UTC
    schedule from tools/deepseek-gate/gate-config.json (single source of truth;
    CN holidays exempt, windows start-inclusive/end-exclusive) and OMITS every
    DeepSeek model from ALL emitted chains (rotation, depth 1/2, escalation)
    during peak windows. Off-peak/holidays DeepSeek stays allowed. Fail closed:
    a corrupt/missing gate config or holiday calendar blocks DeepSeek (it is
    never silently allowed). The decision is reported in `deepseek_gate`.

    Free models are the eligible + fresh entries of the infinite-quota
    registry, cycled by a durable rotation cursor (default
    orchestration/state/worker-model-rotation.json, gitignored).

    Exits non-zero with tier 'none' when the chain is empty -> escalate.
#>
[CmdletBinding()]
param(
    [ValidateSet(1, 2)]
    [int]$Depth = 1,
    [switch]$Escalation,                  # hard-engineering escalation chain (overrides depth chain)
    [string]$RegistryDir = 'docs/registries/worker-models',
    [string]$Now = $null,
    [string]$BasaltUrl = 'http://127.0.0.1:8080',        # Basalt-Ada base URL (advisory probe when -ProbeBasalt)
    [string]$WorkerUrl = 'http://10.0.0.18:8080',        # deprecated: llama.cpp URL (accepted for caller compatibility)
    [int]$TimeoutSec = 5,
    [string]$ApiKeyFile = 'C:\Users\Blu\AppData\Local\Basalt-Ada\api-key.txt',  # Basalt API key (for advisory probe)
    [string]$BasaltModelsFixturePath = $null,            # fixture for Basalt /v1/models probe (tests)
    [string]$BasaltStatusFixturePath = $null,            # deprecated (accepted for caller compatibility)
    [string]$WorkerHealthFixturePath = $null,            # deprecated (accepted for caller compatibility)
    [switch]$ProbeBasalt,                 # advisory Basalt reachability probe (does not block dispatch)
    [string]$RecordPath = $null,
    [string]$RotationStatePath = $null,
    [string]$CooldownStatePath = $null,   # default orchestration/state/worker-model-cooldown.json (rate-limit cool-off)
    [switch]$NoRotationAdvance,           # read-only preview: do not advance the rotation cursor
    [switch]$SkipLocalProbe,              # skip advisory local/Basalt probe
    [switch]$ExcludeLocalModels,         # read-only maintenance switch: drop local-provider models from the chain
    [string]$GateConfigPath = '',        # DeepSeek peak-price gate config (default: gate-config.json in the repo/adapter layout)
    [string[]]$ExcludeModel = @()
)

$ErrorActionPreference = 'Stop'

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

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    # module source layout: <repo>/modules/factory-tools/tools -> <repo>
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
if (-not $RotationStatePath) { $RotationStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-rotation.json' }

if (-not [System.IO.Path]::IsPathRooted($RegistryDir)) {
    $cwdCandidate = Join-Path (Get-Location).Path $RegistryDir
    if (Test-Path -LiteralPath $cwdCandidate) {
        $RegistryDir = $cwdCandidate
    } else {
        $scriptCandidate = Join-Path $repoRoot $RegistryDir
        if (Test-Path -LiteralPath $scriptCandidate) { $RegistryDir = $scriptCandidate } else { $RegistryDir = $cwdCandidate }
    }
}

$utc = Get-UtcNow
$checkedAt = Iso $utc

# --- DeepSeek peak-price gate (#304): hard-block DeepSeek in ALL chains during peak ---
# Single source of truth: tools/deepseek-gate/gate-config.json + its holidaysPath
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
$deepseekGateInfo = [ordered]@{
    allowed          = $deepseekAllowed
    reason_code      = $deepseekDecision.reason_code
    reason           = $deepseekDecision.reason
    gate_config_path = $deepseekDecision.gate_config_path
    evaluated_at     = $checkedAt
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
function ConvertTo-UtcOrNull {
    param($Value)
    if (-not $Value) { return $null }
    try {
        if ($Value -is [datetime]) { return ([datetime]$Value).ToUniversalTime() }
        return [DateTime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    } catch { return $null }
}

# --- rate-limit cooldown state (advisory; corrupt/unreadable is ignored without blocking dispatch) ---
if (-not $CooldownStatePath) { $CooldownStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-cooldown.json' }
$cooling = @{}
try {
    if (Test-Path -LiteralPath $CooldownStatePath) {
        $cdRaw = [System.IO.File]::ReadAllText($CooldownStatePath)
        if (-not [string]::IsNullOrWhiteSpace($cdRaw)) {
            $cdObj = $cdRaw | ConvertFrom-Json
            if ($cdObj.models) {
                foreach ($p in $cdObj.models.PSObject.Properties) {
                    $until = ConvertTo-UtcOrNull $p.Value.cool_off_until
                    if ($until -and $until -gt $utc) { $cooling[[string]$p.Name] = $until }
                }
            }
        }
    }
} catch {
    $cooling = @{}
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

# --- local Basalt/llama.cpp reachability (read-only probe; advisory - dispatch attempt is final) ---
$localReachable = $null
if ($ExcludeLocalModels) {
    # maintenance switch: no local model can be dispatched, so do not touch the local server at all
    $reasons.Add('local health probe skipped: local models excluded (-ExcludeLocalModels)')
} elseif ($SkipLocalProbe) {
    $reasons.Add('local Basalt health probe skipped (-SkipLocalProbe)')
} else {
    $localReachable = $false
    try {
        if ($WorkerHealthFixturePath) {
            # backwards compat: legacy llama.cpp health fixture
            $wRaw = [System.IO.File]::ReadAllText($WorkerHealthFixturePath)
            if ($wRaw -match 'UNREACHABLE') { throw 'unreachable' }
            $localReachable = $true
        } elseif ($BasaltModelsFixturePath) {
            $bRaw = [System.IO.File]::ReadAllText($BasaltModelsFixturePath)
            if ($bRaw -match 'UNREACHABLE') { throw 'unreachable' }
            $null = $bRaw | ConvertFrom-Json
            $localReachable = $true
        } elseif ($ProbeBasalt) {
            $headers = @{}
            if ($ApiKeyFile -and (Test-Path -LiteralPath $ApiKeyFile)) {
                $k = ([System.IO.File]::ReadAllText($ApiKeyFile)).Trim()
                if ($k) { $headers['Authorization'] = "Bearer $k" }
            }
            $wResp = Invoke-WebRequest -Uri "$($BasaltUrl.TrimEnd('/'))/v1/models" -UseBasicParsing -TimeoutSec $TimeoutSec -Headers $headers
            if ($wResp.StatusCode -ge 200 -and $wResp.StatusCode -lt 300) { $localReachable = $true }
        } else {
            # no probe requested; do not guess reachability
            $localReachable = $null
            $reasons.Add('local Basalt probe not requested (dispatch attempt decides)')
        }
    } catch { $localReachable = $false }
}
$llamaReachableCompat = $null
if ($WorkerHealthFixturePath) { $llamaReachableCompat = $localReachable }
$localSnapshot = [ordered]@{
    basalt = [ordered]@{ url = $BasaltUrl; reachable = $localReachable }
    llama  = [ordered]@{ url = $WorkerUrl; reachable = $llamaReachableCompat }  # deprecated; kept for caller compatibility
}

# --- depth 1 free opencode-go models (eligible + fresh), rotated ---
$freeCandidates = New-Object System.Collections.Generic.List[string]
$freeEvidence = $null
if (-not $Escalation -and $Depth -eq 1 -and $infReg -and $infReg.entries) {
    foreach ($e in $infReg.entries) {
        if ($e.eligibility_status -ne 'eligible') { continue }
        if ($e.provider -and $e.provider -ne 'opencode-go') { continue }
        $mid = [string]$e.model_id
        if (-not $mid) { continue }
        $id = "opencode-go/$mid"
        if ($ExcludeModel -contains $id) { continue }
        $ts = $e.last_verified_at
        if (-not $ts) { $ts = $e.retrieved_at }
        if (-not (Test-Fresh -Timestamp $ts -NowUtc $utc -MaxAgeDays $maxAge)) { continue }
        if ($cooling.ContainsKey($id)) { $reasons.Add("$id cooling off until $(Iso $cooling[$id]) (rate limited); omitted from rotation"); continue }
        if (-not $deepseekAllowed -and (Test-DeepSeekModelId $id)) {
            $reasons.Add("$id omitted from rotation: DeepSeek peak-price gate blocks DeepSeek ($($deepseekDecision.reason_code))")
            continue
        }
        if (-not ($freeCandidates -contains $id)) { $freeCandidates.Add($id) }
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
function Test-LocalModelId {
    param([string]$ModelId)
    return ($ModelId -like 'llama-local/*' -or $ModelId -like 'basalt/*')
}
function Add-ChainCandidate {
    param([string]$ModelId)
    if ($ExcludeModel -contains $ModelId) { $reasons.Add("$ModelId excluded by -ExcludeModel"); return }
    if ($ExcludeLocalModels -and (Test-LocalModelId $ModelId)) { $reasons.Add("$ModelId excluded by -ExcludeLocalModels (local provider)"); return }
    if ($cooling.ContainsKey($ModelId)) { $reasons.Add("$ModelId cooling off until $(Iso $cooling[$ModelId]) (rate limited); skipped"); return }
    if (-not $deepseekAllowed -and (Test-DeepSeekModelId $ModelId)) {
        $reasons.Add("$ModelId omitted: DeepSeek peak-price gate blocks DeepSeek ($($deepseekDecision.reason_code))")
        return
    }
    $chain.Add($ModelId)
}
if ($Escalation) {
    $escalationChainText = 'deepseek-v4.1-flash -> hy4-flash -> basalt/qwen4-local'
    if (-not $deepseekAllowed) { $escalationChainText = "deepseek-v4.1-flash OMITTED by the DeepSeek peak-price gate ($($deepseekDecision.reason_code)) -> hy4-flash -> basalt/qwen4-local" }
    $reasons.Add("escalation: hard-engineering chain ($escalationChainText)")
    Add-ChainCandidate 'opencode-go/deepseek-v4.1-flash'
    Add-ChainCandidate 'opencode-go/hy4-flash'
    Add-ChainCandidate 'basalt/qwen4-local'
} elseif ($Depth -eq 1) {
    foreach ($m in $freeOrdered) { $chain.Add($m) }
    if ($freeOrdered.Count -gt 0) {
        $reasons.Add("depth 1: free opencode-go models in rotation (cursor $rotationIndex of $($freeOrdered.Count)): $($freeOrdered -join ' -> ')")
    } else {
        $reasons.Add('depth 1: no eligible+fresh (non-cooling) free opencode-go model in the infinite-quota registry')
    }
    Add-ChainCandidate 'basalt/qwen4-local'
    Add-ChainCandidate 'opencode-go/hy4-flash'
} else {
    $reasons.Add('depth 2: free-model rotation is not used at depth 2')
    Add-ChainCandidate 'basalt/qwen4-local'
    Add-ChainCandidate 'opencode-go/hy4-flash'
}

# dedupe preserving order (defensive)
$seen = @{}
$ordered = New-Object System.Collections.Generic.List[string]
foreach ($m in $chain) { if (-not $seen.ContainsKey($m)) { $seen[$m] = $true; $ordered.Add($m) } }

function Get-Tier {
    param([string]$ModelId)
    if (-not $ModelId) { return 'none' }
    if ($ModelId -eq 'opencode-go/hy4-flash') { return 'hy4-flash' }
    if ($ModelId -eq 'opencode-go/deepseek-v4.1-flash') { return 'deepseek-escalation' }
    if ($ModelId -eq 'basalt/qwen4-local') { return 'qwen4-local' }
    if ($ModelId -like 'opencode-go/*') { return 'free-rotation' }
    if ($ModelId -like 'llama-local/*') { return 'local' }
    if ($ModelId -like 'basalt/*') { return 'local' }
    return 'none'
}

$evidence = [ordered]@{ infinite_quota = $null; cheaper_audit = $null }
if ($infReg) { $evidence.infinite_quota = if ($freeEvidence) { $freeEvidence } else { $infReg.retrieved_at } }
if ($cheapReg) { $evidence.cheaper_audit = $cheapReg.audit_at }
$cooldownState = [ordered]@{ path = $CooldownStatePath; active = @($cooling.Keys | Sort-Object) }

if ($ordered.Count -eq 0) {
    $reasons.Add('no eligible worker model — escalate to Oscar/owner')
    $result = [ordered]@{
        depth = $Depth
        escalation = [bool]$Escalation
        exclude_local_models = [bool]$ExcludeLocalModels
        selected_model = $null
        fallback_chain = @()
        tier = 'none'
        rotation_index = $null
        rotation_count = 0
        reasons = @($reasons)
        registry_evidence_timestamps = $evidence
        local_availability = $localSnapshot
        cooldown_state = $cooldownState
        deepseek_gate = $deepseekGateInfo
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
elseif ($localReachable) { $reasons.Add('local Basalt probe reachable') }
else { $reasons.Add('local Basalt probe unreachable (fallback remains in chain; dispatch attempt decides)') }

$result = [ordered]@{
    depth = $Depth
    escalation = [bool]$Escalation
    exclude_local_models = [bool]$ExcludeLocalModels
    selected_model = $selected
    fallback_chain = @($ordered)
    tier = Get-Tier $selected
    rotation_index = $rotationIndex
    rotation_count = $freeCandidates.Count
    reasons = @($reasons)
    registry_evidence_timestamps = $evidence
    local_availability = $localSnapshot
    cooldown_state = $cooldownState
    deepseek_gate = $deepseekGateInfo
    checked_at = $checkedAt
}
Emit-Result $result
exit 0
