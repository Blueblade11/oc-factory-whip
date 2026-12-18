<#
.SYNOPSIS
    Dispatch-time selector for worker model allocation (T075 #161; depth-based
    rotation/fallback policy, owner directive 2026-12-18).

.DESCRIPTION
    Owner policy (current harness, 2026-12-18; supersedes the 2026-12-17 strict
    tier order):

      Depth 1 (subagent dispatched by the orchestrator / top level):
        free opencode-go models in rotation
          -> opencode-go/hy4-flash
          -> llama-local/qwen3.5-4b (local llama.cpp)

      Depth 2 (child spawned by a level-1 worker):
        opencode-go/hy4-flash
          -> llama-local/qwen3.5-4b (local llama.cpp)

    Prints JSON with an ordered candidate chain. `selected_model` is the first
    candidate (pass it as the subagent tool's `model`); on a rate limit
    (429/quota) or model/provider failure the orchestrator swaps to the next
    entry in `fallback_chain` and retries the same brief. `-ExcludeModel`
    removes already rate-limited/failed models from the chain.

    Free models are the eligible + fresh entries of the infinite-quota
    registry, cycled by a durable rotation cursor (default
    orchestration/state/worker-model-rotation.json, gitignored).

    Exits non-zero with tier 'none' when the chain is empty -> escalate.
#>
[CmdletBinding()]
param(
    [ValidateSet(1, 2)]
    [int]$Depth = 1,
    [string]$RegistryDir = 'docs/registries/worker-models',
    [string]$Now = $null,
    [string]$BasaltUrl = 'http://127.0.0.1:8080',        # deprecated: Basalt is not part of the current chain
    [string]$WorkerUrl = 'http://10.0.0.18:8080',        # llama-local (llama.cpp) base URL, read-only health probe
    [int]$TimeoutSec = 5,
    [string]$ApiKeyFile = 'C:\Users\Blu\AppData\Local\Basalt-Ada\api-key.txt',  # deprecated (unused)
    [string]$BasaltModelsFixturePath = $null,            # deprecated (accepted for caller compatibility)
    [string]$BasaltStatusFixturePath = $null,            # deprecated (accepted for caller compatibility)
    [string]$WorkerHealthFixturePath = $null,
    [string]$RecordPath = $null,
    [string]$RotationStatePath = $null,
    [string]$CooldownStatePath = $null,   # default orchestration/state/worker-model-cooldown.json (rate-limit cool-off)
    [switch]$NoRotationAdvance,           # read-only preview: do not advance the rotation cursor
    [switch]$SkipLocalProbe,              # skip the advisory llama.cpp /health probe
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

# --- local llama.cpp reachability (read-only probe; advisory - dispatch attempt is final) ---
$llamaReachable = $null
if ($SkipLocalProbe) {
    $reasons.Add('local llama.cpp health probe skipped (-SkipLocalProbe)')
} else {
    $llamaReachable = $false
    try {
        if ($WorkerHealthFixturePath) {
            $wRaw = [System.IO.File]::ReadAllText($WorkerHealthFixturePath)
            if ($wRaw -match 'UNREACHABLE') { throw 'unreachable' }
            $llamaReachable = $true
        } else {
            $wResp = Invoke-WebRequest -Uri "$($WorkerUrl.TrimEnd('/'))/health" -UseBasicParsing -TimeoutSec $TimeoutSec
            if ($wResp.StatusCode -ge 200 -and $wResp.StatusCode -lt 300) { $llamaReachable = $true }
        }
    } catch { $llamaReachable = $false }
}
$localSnapshot = [ordered]@{
    llama = [ordered]@{ url = $WorkerUrl; reachable = $llamaReachable }
}

# --- depth 1 free opencode-go models (eligible + fresh), rotated ---
$freeCandidates = New-Object System.Collections.Generic.List[string]
$freeEvidence = $null
if ($Depth -eq 1 -and $infReg -and $infReg.entries) {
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
function Add-ChainCandidate {
    param([string]$ModelId)
    if ($ExcludeModel -contains $ModelId) { $reasons.Add("$ModelId excluded by -ExcludeModel"); return }
    if ($cooling.ContainsKey($ModelId)) { $reasons.Add("$ModelId cooling off until $(Iso $cooling[$ModelId]) (rate limited); skipped"); return }
    $chain.Add($ModelId)
}
if ($Depth -eq 1) {
    foreach ($m in $freeOrdered) { $chain.Add($m) }
    if ($freeOrdered.Count -gt 0) {
        $reasons.Add("depth 1: free opencode-go models in rotation (cursor $rotationIndex of $($freeOrdered.Count)): $($freeOrdered -join ' -> ')")
    } else {
        $reasons.Add('depth 1: no eligible+fresh (non-cooling) free opencode-go model in the infinite-quota registry')
    }
    Add-ChainCandidate 'opencode-go/hy4-flash'
} else {
    $reasons.Add('depth 2: free-model rotation is not used at depth 2')
    Add-ChainCandidate 'opencode-go/hy4-flash'
}
Add-ChainCandidate 'llama-local/qwen3.5-4b'

# dedupe preserving order (defensive)
$seen = @{}
$ordered = New-Object System.Collections.Generic.List[string]
foreach ($m in $chain) { if (-not $seen.ContainsKey($m)) { $seen[$m] = $true; $ordered.Add($m) } }

function Get-Tier {
    param([string]$ModelId)
    if (-not $ModelId) { return 'none' }
    if ($ModelId -eq 'opencode-go/hy4-flash') { return 'hy4-flash' }
    if ($ModelId -like 'opencode-go/*') { return 'free-rotation' }
    if ($ModelId -like 'llama-local/*') { return 'local' }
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
        selected_model = $null
        fallback_chain = @()
        tier = 'none'
        rotation_index = $null
        rotation_count = 0
        reasons = @($reasons)
        registry_evidence_timestamps = $evidence
        local_availability = $localSnapshot
        cooldown_state = $cooldownState
        checked_at = $checkedAt
    }
    Emit-Result $result
    exit 1
}

# advance rotation cursor when a free model leads the depth-1 chain
if ($NoRotationAdvance) {
    $reasons.Add('rotation cursor not advanced (-NoRotationAdvance)')
} elseif ($Depth -eq 1 -and $freeOrdered.Count -gt 0 -and $nextCursor -ne $null) {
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
elseif ($llamaReachable) { $reasons.Add('local llama.cpp health probe reachable') }
else { $reasons.Add('local llama.cpp health probe unreachable (final fallback remains in chain; dispatch attempt decides)') }

$result = [ordered]@{
    depth = $Depth
    selected_model = $selected
    fallback_chain = @($ordered)
    tier = Get-Tier $selected
    rotation_index = $rotationIndex
    rotation_count = $freeCandidates.Count
    reasons = @($reasons)
    registry_evidence_timestamps = $evidence
    local_availability = $localSnapshot
    cooldown_state = $cooldownState
    checked_at = $checkedAt
}
Emit-Result $result
exit 0
