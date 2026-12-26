<#
.SYNOPSIS
    Dispatch-time selector for worker model allocation (T075 #161; depth-based
    rotation/fallback policy; owner routing policy 2026-12-19, T140/#261).

.DESCRIPTION
    Owner policy (current harness, 2026-12-19; supersedes the 2026-12-18 order):

      Depth 1 (subagent dispatched by the orchestrator / top level):
        free opencode-go models in rotation
          -> paid fallback: commandcode/z-ai/glm-5.3-flash (peak) OR
             commandcode/deepseek/deepseek-v4.1-flash (off-peak / holiday-exempt,
             owner directive 2026-12-26, T903/#812; the DeepSeek gate schedule in
             tools\deepseek-gate\gate-config.json decides; gate unreadable fails
             open to the peak model glm-5.3-flash)

      Depth 2 (child spawned by a level-1 worker):
        free opencode-go models in rotation
          -> paid fallback (same peak/off-peak paid model rule as depth 1)

      Escalation (-Escalation; hard engineering only, orchestrator-requested,
      never automatic):
        the same single paid model (peak: commandcode/z-ai/glm-5.3-flash;
        off-peak: commandcode/deepseek/deepseek-v4.1-flash)
        (opencode-go/deepseek-v4.1-flash removed from all chains,
        owner directive 2026-12-26)

      Local llama.cpp workers (llama-local/qwen3.5-4b) are no longer in any
      dispatch chain (owner directive 2026-12-20): the free opencode-go stack
      is the sole worker pool.

      INTERPRETATION DECISION (T006 / issue #649, owner directive 2026-12-24):
      "Desktop off -> opencode-go chain works; desktop on -> local models
      reachable" postdates the 2026-12-20 "local not in any chain" directive.
      Preserve the owner policy strictly: the free opencode-go rotation and
      commandcode/z-ai/glm-5.3-flash remain FIRST and unchanged. Before any local-model
      consideration, probe the desktop-local inference endpoints (basalt 8080,
      llama-swap 8090) — localhost on the desktop, or 127.0.0.1 via the reverse
      SSH tunnel on the laptop. When the tunnel probe succeeds, append local
      candidates (llama-local/*, basalt/* as configured in -TunnelLocalModels)
      at the TAIL of the fallback chain, after every opencode-go entry; when it
      fails (desktop off / tunnel down), the chain stays opencode-go-only.
      The probe result is reported under local_availability.tunnel.

    Prints JSON with an ordered candidate chain. `selected_model` is the first
    candidate (pass it as the subagent tool's `model`); on a rate limit
    (429/quota) or model/provider failure the orchestrator swaps to the next
    entry in `fallback_chain` and retries the same brief. `-ExcludeModel`
    removes already rate-limited/failed models from the chain.

    In-flight lease (T843/#941): when a free-rotation model is handed out
    (selected and not a read-only preview), the selector records a short-lived
    lease for it in the durable lease state (default
    orchestration/state/worker-model-lease.json, -LeaseTtlMinutes default 10,
    0 disables). Leased models are omitted from the free rotation exactly like
    cooling models, so two concurrent dispatches inside the cooldown-write lag
    cannot receive the same in-flight free model. `-NoRotationAdvance`
    (read-only preview) never writes leases.

    Chain shape (owner directive 2026-12-26, T903/#812): depth-1/depth-2 chains are the
    free opencode-go rotation followed by the paid fallback model —
    `commandcode/z-ai/glm-5.3-flash` during DeepSeek peak windows and
    `commandcode/deepseek/deepseek-v4.1-flash` off-peak / holiday-exempt
    (gate-unreadable fails open to glm-5.3-flash).
    `opencode-go/deepseek-v4.1-flash` has been REMOVED from every chain
    (subagent rotation, escalation, and automatic last-resort). The
    `-Escalation` chain is the single paid model (same peak/off-peak rule).

    Free models are the eligible + fresh entries of the infinite-quota
    registry, cycled by a durable rotation cursor (default
    orchestration/state/worker-model-rotation.json, gitignored).

    Exits non-zero with tier 'none' when the chain is empty -> escalate.
#>
[CmdletBinding()]
param(
    [ValidateSet(1, 2)]
    [int]$Depth = 1,
    [switch]$Escalation,                                  # hard-engineering escalation chain (orchestrator-requested; never automatic)
    [string]$RegistryDir = 'docs/registries/worker-models',
    [string]$Now = $null,
    [string]$BasaltUrl = 'http://127.0.0.1:8080',        # deprecated: Basalt is not part of the current chain
    [string]$WorkerUrl = 'http://127.0.0.1:8090',        # local llama-swap (llama.cpp) base URL, read-only health probe
    [int]$TimeoutSec = 5,
    [string]$ApiKeyFile = 'C:\Users\Blu\AppData\Local\Basalt-Ada\api-key.txt',  # deprecated (unused)
    [string]$BasaltModelsFixturePath = $null,            # deprecated (accepted for caller compatibility)
    [string]$BasaltStatusFixturePath = $null,            # deprecated (accepted for caller compatibility)
    [string]$WorkerHealthFixturePath = $null,
    [string]$TunnelFixturePath = $null,            # desktop-local/tunnel probe fixture (JSON or UNREACHABLE text)
    [string[]]$TunnelLocalModels = @('llama-local/qwen3.5-4b', 'llama-local/qwen3.5-9b', 'basalt/qwen4-local'), # as configured in desktop opencode.json
    [string]$RecordPath = $null,
    [string]$RotationStatePath = $null,
    [string]$CooldownStatePath = $null,   # default orchestration/state/worker-model-cooldown.json (rate-limit cool-off)
    [string]$LeaseStatePath = $null,      # default orchestration/state/worker-model-lease.json (in-flight lease, T843)
    [int]$LeaseTtlMinutes = 10,           # in-flight lease TTL; 0 disables lease read/write
    [switch]$NoRotationAdvance,           # read-only preview: do not advance the rotation cursor or acquire a lease
    [switch]$SkipLocalProbe,              # skip the advisory llama.cpp /health probe
    [string[]]$ExcludeModel = @(),
    # Owner directive 2026-12-26 (T903/#812): off-peak DeepSeek takeover of the
    # commandcode paid fallback/escalation role. 'auto' (default) evaluates the
    # DeepSeek gate schedule (tools\deepseek-gate\gate-config.json) at $Now:
    # off_peak/holiday_exempt -> $OffPeakPaidModel, peak_window -> $PeakPaidModel,
    # gate unreadable -> fail open to the peak model. Any other value pins the
    # paid model explicitly (deterministic tests / operator override).
    [string]$PaidModel = 'auto',
    [string]$OffPeakPaidModel = 'commandcode/deepseek/deepseek-v4.1-flash',
    [string]$PeakPaidModel = 'commandcode/z-ai/glm-5.3-flash',
    [string]$GateConfigPath = ''
)

$ErrorActionPreference = 'Stop'

function Get-UtcNow {
    if ($Now) { return [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) }
    return [DateTime]::UtcNow
}
function Iso([DateTime]$d) { $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }

$PaidWeekdayNames = @('Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun')

function Get-DeepseekGateDecision {
    # Mirror of tools\model-schedule\set-time-routed-model.ps1 / gate.py evaluate():
    # holiday exemption first, then peak windows (start-inclusive, end-exclusive).
    # Returns 'peak_window' | 'off_peak' | 'holiday_exempt', or $null on any
    # unreadable/invalid input (fail open to the peak paid model).
    param([string]$ConfigPath, [DateTime]$Utc)
    try {
        if (-not $ConfigPath -or -not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) { return $null }
        $gateObj = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
        if ($null -eq $gateObj -or -not $gateObj.peakWindowsUtc) { return $null }
        $holidayExempt = [bool]$gateObj.holidayExempt
        if ($holidayExempt) {
            $holDir = Split-Path -Parent (Resolve-Path -LiteralPath $ConfigPath).Path
            $holPath = [string]$gateObj.holidaysPath
            if (-not $holPath.Trim()) { return $null }
            if (-not [System.IO.Path]::IsPathRooted($holPath)) { $holPath = Join-Path $holDir $holPath }
            $holObj = Get-Content -LiteralPath $holPath -Raw | ConvertFrom-Json
            $year = $Utc.ToString('yyyy')
            $day = $Utc.ToString('yyyy-MM-dd')
            $cov = $holObj.coverage.PSObject.Properties[$year]
            if ($cov -and @($cov.Value) -contains $day) { return 'holiday_exempt' }
        }
        $weekday = $PaidWeekdayNames[((([int]$Utc.DayOfWeek) + 6) % 7)]
        $sec = [int]$Utc.TimeOfDay.TotalSeconds
        foreach ($w in $gateObj.peakWindowsUtc) {
            $s = $w.startUtc.Split(':'); $e = $w.endUtc.Split(':')
            $startSec = ([int]$s[0]) * 3600 + ([int]$s[1]) * 60
            $endSec = ([int]$e[0]) * 3600 + ([int]$e[1]) * 60
            if (@($w.days) -contains $weekday -and $sec -ge $startSec -and $sec -lt $endSec) { return 'peak_window' }
        }
        return 'off_peak'
    } catch { return $null }
}

function Get-PaidModel {
    # Resolve the commandcode paid fallback/escalation model for this instant.
    param([DateTime]$NowUtc)
    if ($PaidModel -and $PaidModel -ne 'auto') {
        $reasons.Add("paid model pinned by -PaidModel: $PaidModel")
        return $PaidModel
    }
    if (-not $GateConfigPath) {
        $gateCandidates = @(Join-Path (Join-Path $PSScriptRoot 'deepseek-gate') 'gate-config.json')
    } else {
        $gateCandidates = @($GateConfigPath)
    }
    $gatePath = $null
    foreach ($c in $gateCandidates) { if (Test-Path -LiteralPath $c -PathType Leaf) { $gatePath = $c; break } }
    if (-not $gatePath) {
        $reasons.Add('deepseek gate config not found; fail open to peak paid model ' + $PeakPaidModel)
        return $PeakPaidModel
    }
    $decision = Get-DeepseekGateDecision -ConfigPath $gatePath -Utc $NowUtc
    switch ($decision) {
        'peak_window' {
            $reasons.Add("deepseek gate: peak window ($gatePath); paid fallback stays $PeakPaidModel")
            return $PeakPaidModel
        }
        'holiday_exempt' {
            $reasons.Add("deepseek gate: holiday exemption (off-peak); paid fallback $OffPeakPaidModel ($gatePath)")
            return $OffPeakPaidModel
        }
        'off_peak' {
            $reasons.Add("deepseek gate: off-peak; paid fallback $OffPeakPaidModel ($gatePath)")
            return $OffPeakPaidModel
        }
        default {
            $reasons.Add('deepseek gate unreadable/invalid; fail open to peak paid model ' + $PeakPaidModel)
            return $PeakPaidModel
        }
    }
}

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
if (-not $RotationStatePath) { $RotationStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-rotation.json' }
if (-not $LeaseStatePath) { $LeaseStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-lease.json' }
if ($LeaseTtlMinutes -lt 0) { $LeaseTtlMinutes = 0 }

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

# --- in-flight lease state (T843: prevents duplicate free-model handout inside cooldown lag) ---
$leases = @{}
$leaseEnabled = ($LeaseTtlMinutes -gt 0 -and -not $NoRotationAdvance)
if ($LeaseTtlMinutes -gt 0) {
    try {
        if (Test-Path -LiteralPath $LeaseStatePath) {
            $lsRaw = [System.IO.File]::ReadAllText($LeaseStatePath)
            if (-not [string]::IsNullOrWhiteSpace($lsRaw)) {
                $lsObj = $lsRaw | ConvertFrom-Json
                if ($lsObj.leases) {
                    foreach ($p in $lsObj.leases.PSObject.Properties) {
                        $until = ConvertTo-UtcOrNull $p.Value.expires_at
                        if ($until -and $until -gt $utc) { $leases[[string]$p.Name] = $until }
                    }
                }
            }
        }
    } catch {
        $leases = @{}
        $reasons.Add("lease state unreadable; ignored ($LeaseStatePath)")
    }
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
# --- desktop-local / reverse-SSH-tunnel reachability probe (T006) ---
# Runs before local-model considerations. TCP connect to the two desktop-local
# inference endpoints (127.0.0.1:8080 basalt, 127.0.0.1:8090 llama-swap); on the
# laptop these are reached over the reverse SSH tunnel when the desktop is on.
# Fixture-testable via -TunnelFixturePath (JSON {"basalt":bool,"llama_swap":bool}
# or text containing UNREACHABLE / "basalt=..." / "llama_swap=...").
# Backward compatibility: in fixture mode (-WorkerHealthFixturePath supplied,
# used by the existing test suites) the tunnel probe defaults to unreachable
# unless -TunnelFixturePath is explicitly provided, so legacy chain assertions
# remain deterministic without depending on live localhost services.
function Test-TcpEndpoint {
    param([string]$Url, [int]$TimeoutMs)
    $client = $null
    try {
        $uri = [Uri]$Url
        $port = if ($uri.IsDefaultPort) { if ($uri.Scheme -eq 'https') { 443 } else { 80 } } else { $uri.Port }
        $client = New-Object System.Net.Sockets.TcpClient
        if (-not $client.ConnectAsync($uri.Host, $port).Wait($TimeoutMs)) { return $false }
        return $client.Connected
    } catch { return $false }
    finally { if ($client) { $client.Dispose() } }
}
function Get-FixtureEndpointFlag {
    param([object]$Fixture, [string]$Key, [bool]$Default)
    if ($null -eq $Fixture -or -not $Fixture.PSObject.Properties.Name -contains $Key) { return $Default }
    $v = $Fixture.$Key
    if ($v -is [bool]) { return $v }
    if ($v -is [System.Management.Automation.PSCustomObject] -and $v.PSObject.Properties.Name -contains 'reachable') {
        return [bool]$v.reachable
    }
    $s = ([string]$v).Trim().ToLowerInvariant()
    if ($s -eq 'false' -or $s -eq '0' -or $s -match 'unreach') { return $false }
    if ($s -eq 'true' -or $s -eq '1' -or $s -match 'reach|ok|healthy') { return $true }
    return $Default
}

$tunnelBasaltReachable = $null
$tunnelLlamaReachable = $null
$tunnelProbeMode = 'live'
if ($SkipLocalProbe) {
    $tunnelProbeMode = 'skipped'
    $reasons.Add('desktop-local/tunnel probe skipped (-SkipLocalProbe)')
} elseif ($TunnelFixturePath) {
    $tunnelProbeMode = "fixture:$TunnelFixturePath"
    $tfRaw = [System.IO.File]::ReadAllText($TunnelFixturePath)
    $tfObj = $null
    try { $tfObj = $tfRaw | ConvertFrom-Json } catch { $tfObj = $null }
    if ($tfObj -and ($tfObj.PSObject.Properties.Name -contains 'basalt' -or $tfObj.PSObject.Properties.Name -contains 'llama_swap')) {
        $tunnelBasaltReachable = Get-FixtureEndpointFlag -Fixture $tfObj -Key 'basalt' -Default $false
        $tunnelLlamaReachable = Get-FixtureEndpointFlag -Fixture $tfObj -Key 'llama_swap' -Default $false
    } else {
        $bothDown = ($tfRaw -match 'UNREACHABLE')
        $tunnelBasaltReachable = -not $bothDown
        $tunnelLlamaReachable = -not $bothDown
        foreach ($line in ($tfRaw -split "`r?`n")) {
            if ($line -match '^\s*basalt\s*=\s*(.+?)\s*$') {
                $tunnelBasaltReachable = -not ($Matches[1] -match 'unreach|false|0')
            } elseif ($line -match '^\s*llama_swap\s*=\s*(.+?)\s*$') {
                $tunnelLlamaReachable = -not ($Matches[1] -match 'unreach|false|0')
            }
        }
    }
} elseif ($WorkerHealthFixturePath) {
    # Legacy fixture mode: isolated from live desktop-local endpoints.
    $tunnelProbeMode = 'fixture:legacy-unreachable'
    $tunnelBasaltReachable = $false
    $tunnelLlamaReachable = $false
} else {
    $probeMs = [Math]::Max(200, [Math]::Min($TimeoutSec, 2) * 1000)
    $tunnelBasaltReachable = Test-TcpEndpoint -Url $BasaltUrl -TimeoutMs $probeMs
    $tunnelLlamaReachable = Test-TcpEndpoint -Url $WorkerUrl -TimeoutMs $probeMs
}

$tunnelReachable = if ($null -eq $tunnelBasaltReachable -and $null -eq $tunnelLlamaReachable) {
    $null
} else {
    [bool]($tunnelBasaltReachable -or $tunnelLlamaReachable)
}
if ($tunnelReachable) {
    $reasons.Add('desktop-local/tunnel probe reachable; local candidates appended at tail after opencode-go chain')
} elseif ($null -ne $tunnelReachable) {
    $reasons.Add('desktop-local/tunnel probe unreachable; chain stays opencode-go-only')
}

$localSnapshot = [ordered]@{
    llama = [ordered]@{ url = $WorkerUrl; reachable = $llamaReachable }
    tunnel = [ordered]@{
        probed_at = $checkedAt
        mode = $tunnelProbeMode
        reachable = $tunnelReachable
        endpoints = [ordered]@{
            basalt = [ordered]@{ url = $BasaltUrl; reachable = $tunnelBasaltReachable }
            llama_swap = [ordered]@{ url = $WorkerUrl; reachable = $tunnelLlamaReachable }
        }
    }
}

# --- depth 1 free opencode-go models (eligible + fresh), rotated ---
$freeCandidates = New-Object System.Collections.Generic.List[string]
$freeEvidence = $null
$freeEligibleTotal = 0
if (-not $Escalation -and $infReg -and $infReg.entries) {
    foreach ($e in $infReg.entries) {
        if ($e.eligibility_status -ne 'eligible') { continue }
        if ($e.provider -and $e.provider -ne 'opencode-go') { continue }
        $mid = [string]$e.model_id
        if (-not $mid) { continue }
        $id = "opencode-go/$mid"
        $ts = $e.last_verified_at
        if (-not $ts) { $ts = $e.retrieved_at }
        if (-not (Test-Fresh -Timestamp $ts -NowUtc $utc -MaxAgeDays $maxAge)) { continue }
        $freeEligibleTotal++
        if ($ExcludeModel -contains $id) { continue }
        if ($cooling.ContainsKey($id)) { $reasons.Add("$id cooling off until $(Iso $cooling[$id]) (rate limited); omitted from rotation"); continue }
        if ($leases.ContainsKey($id)) { $reasons.Add("$id leased until $(Iso $leases[$id]) (in flight); omitted from rotation"); continue }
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
$paidModel = Get-PaidModel -NowUtc $utc
if ($Escalation) {
    $reasons.Add('escalation: hard-engineering escalation chain (-Escalation; orchestrator-requested, never automatic)')
    Add-ChainCandidate $paidModel
} elseif ($Depth -eq 1) {
    foreach ($m in $freeOrdered) { $chain.Add($m) }
    if ($freeOrdered.Count -gt 0) {
        $reasons.Add("depth 1: free opencode-go models in rotation (cursor $rotationIndex of $($freeOrdered.Count)): $($freeOrdered -join ' -> ')")
    } else {
        $reasons.Add('depth 1: no eligible+fresh (non-cooling, non-leased) free opencode-go model available in the infinite-quota registry')
    }
    Add-ChainCandidate $paidModel
} else {
    $reasons.Add('depth 2: free opencode-go models in rotation')
    foreach ($m in $freeOrdered) { $chain.Add($m) }
    Add-ChainCandidate $paidModel
}

# --- tail-only local candidates when desktop-local/tunnel probe succeeds (T006) ---
# Never displace or precede any opencode-go entry; only appended after the full
# opencode-go chain (rotation -> commandcode/z-ai/glm-5.3-flash -> escalation, or -Escalation chain).
if ($tunnelReachable) {
    $tailAdded = New-Object System.Collections.Generic.List[string]
    foreach ($m in $TunnelLocalModels) {
        if ($m -like 'llama-local/*' -and -not $tunnelLlamaReachable) { continue }
        if ($m -like 'basalt/*' -and -not $tunnelBasaltReachable) { continue }
        $before = $chain.Count
        Add-ChainCandidate $m
        if ($chain.Count -gt $before) { $tailAdded.Add($m) }
    }
    if ($tailAdded.Count -gt 0) {
        $reasons.Add("desktop-local/tunnel tail candidates appended: $($tailAdded -join ' -> ')")
    }
}

# dedupe preserving order (defensive)
$seen = @{}
$ordered = New-Object System.Collections.Generic.List[string]
foreach ($m in $chain) { if (-not $seen.ContainsKey($m)) { $seen[$m] = $true; $ordered.Add($m) } }

function Get-Tier {
    param([string]$ModelId)
    if (-not $ModelId) { return 'none' }
    if ($ModelId -eq 'commandcode/z-ai/glm-5.3-flash') { return 'glm-5.3-flash' }
    if ($ModelId -eq 'commandcode/deepseek/deepseek-v4.1-flash') { return 'deepseek-flash' }
    if ($ModelId -like 'llama-local/*' -or $ModelId -like 'basalt/*') { return 'local' }
    if ($ModelId -like 'opencode-go/*') { return 'free-rotation' }
    return 'none'
}

$evidence = [ordered]@{ infinite_quota = $null; cheaper_audit = $null }
if ($infReg) { $evidence.infinite_quota = if ($freeEvidence) { $freeEvidence } else { $infReg.retrieved_at } }
if ($cheapReg) { $evidence.cheaper_audit = $cheapReg.audit_at }
$cooldownState = [ordered]@{ path = $CooldownStatePath; active = @($cooling.Keys | Sort-Object) }
$leaseState = [ordered]@{
    path = $LeaseStatePath
    enabled = $leaseEnabled
    ttl_minutes = $LeaseTtlMinutes
    active = @($leases.Keys | Sort-Object)
    acquired = $null
}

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
        lease_state = $leaseState
        checked_at = $checkedAt
    }
    Emit-Result $result
    exit 1
}

# advance rotation cursor when a free model leads the depth-1 chain
if ($NoRotationAdvance) {
    $reasons.Add('rotation cursor not advanced (-NoRotationAdvance)')
} elseif ($Depth -eq 1 -and -not $Escalation -and $freeOrdered.Count -gt 0 -and $nextCursor -ne $null) {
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

# --- in-flight lease acquisition for a handed-out free-rotation model ---
# Read-only previews (-NoRotationAdvance) and -LeaseTtlMinutes 0 never write leases.
if ($leaseEnabled -and (Get-Tier $selected) -eq 'free-rotation') {
    $leaseExpires = $utc.AddMinutes($LeaseTtlMinutes)
    $leases[$selected] = $leaseExpires
    $leaseState.active = @($leases.Keys | Sort-Object)
    try {
        $leaseDir = Split-Path -Parent $LeaseStatePath
        if ($leaseDir -and -not (Test-Path -LiteralPath $leaseDir)) { New-Item -ItemType Directory -Force -Path $leaseDir | Out-Null }
        $leaseObj = [ordered]@{ schema_version = '1.0'; updated_at = $checkedAt; leases = [ordered]@{} }
        foreach ($lk in ($leases.Keys | Sort-Object)) {
            $leaseObj.leases[$lk] = [ordered]@{
                model = $lk
                leased_at = $checkedAt
                expires_at = (Iso $leases[$lk])
                ttl_minutes = $LeaseTtlMinutes
            }
        }
        $leaseTmp = "$LeaseStatePath.tmp-$PID"
        [System.IO.File]::WriteAllText($leaseTmp, ($leaseObj | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $leaseTmp -Destination $LeaseStatePath -Force
        $leaseState.acquired = $selected
        $reasons.Add("leased $selected until $(Iso $leaseExpires) (in-flight, ttl ${LeaseTtlMinutes}m)")
    } catch {
        $reasons.Add("lease state not persisted: $($_.Exception.Message)")
    }
}

$result = [ordered]@{
    depth = $Depth
    selected_model = $selected
    fallback_chain = @($ordered)
    tier = Get-Tier $selected
    paid_model = $paidModel
    rotation_index = $rotationIndex
    rotation_count = $freeCandidates.Count
    reasons = @($reasons)
    registry_evidence_timestamps = $evidence
    local_availability = $localSnapshot
    cooldown_state = $cooldownState
    lease_state = $leaseState
    checked_at = $checkedAt
}
Emit-Result $result
exit 0
