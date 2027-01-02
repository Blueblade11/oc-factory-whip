<#
.SYNOPSIS
    Periodic (10-minute) subagent rate-limit check + model cool-off (T097, issue #204).

.DESCRIPTION
    Inspects subagent OpenCode sessions (sessions carrying a parentID) for
    provider rate-limit errors (HTTP 429 / provider.rate-limit / "rate limit")
    on messages inside the lookback window. Each affected model
    (providerID/modelID) is cooled off in the durable cooldown state
    (default orchestration/state/worker-model-cooldown.json) for up to 1 hour:

        duration = clamp(retryAfterMs/1000, 60s, CooldownMinutes*60)
        (no retry-after => CooldownMinutes, default 60 min)

    worker-model-select.ps1 omits cooling models from selection/fallback_chain;
    the orchestrator retries the SAME brief with the next model priority from
    the selector chain (the host profile defines the depth chains; free models
    rotate first at depth 1). A model that was rate-limited or timed out is
    NEVER retried in the same rotation: it stays cooled off here and is skipped
    by the selector until expiry. The swap happens INSIDE the same subagent
    session (D-224): resume the child with its recorded sessionID and the next
    chain entry; spawn a fresh worker only when resumption is impossible.

    -MarkRateLimited <model...> marks models immediately (e.g. on a dispatch
    failure) for the same cool-off cap. -MarkTimeout <model...> marks dispatch
    timeouts (source 'timeout', default 5 minutes, -MarkTimeoutMinutes, clamped
    to [1, CooldownMinutes]). -SkipDetection disables the session scan (manual
    marking / tests).

    Free-tier timeout monitoring (owner 2026-12-19): running subagent sessions
    on eligible+free registry models whose last message/tool activity is
    older than -TimeoutMinutes (default 20; 0 disables) are cooled off for
    -CooldownMinutes and omitted from the next selector chain, so sequential
    dispatch rotates to the next free model. Only free-tier models from the
    infinite-quota eligibility registry are time-monitored; explicit 429
    detection still covers all models. A stalled free-tier session is not
    killed or interrupted by the timeout monitor itself.

    Outputs a JSON summary (checked_at, sessions_scanned, detected models,
    cooled models, active cooldowns, and next_selection - a selector preview
    invoked with -NoRotationAdvance -SkipLocalProbe showing the next-priority
    model/chain after cooldown; pass -ExcludeLocalModels to preview the
    local-maintenance chain).

    Resume directives (D-224, issue #342): every subagent session with a
    detected rate-limit error also yields a resume_directives entry - a
    read-only handoff object (sessionID, task, brief reference, failed_model,
    next_model/next_selection, chain_source, chain_exhausted/escalate,
    retry_key, mode). mode 'resume-in-session' means the orchestrator continues
    the SAME child via the subagent tool with sessionID and next_model (D-224);
    'spawn-fallback' is used only when resumption is impossible. Sessions that
    are already running, completed, or already retried (retry_key recorded) are
    listed in suppressed_resume_directives with a suppression_reason instead of
    being emitted twice. The checker never modifies sessions: it only emits the
    directive and the orchestrator performs the resume.

    Provider error classes and stuck children (D-224, issue #1064): besides
    HTTP 429 / rate-limit signals, provider errors classified as swap-eligible
    - provider.go-active ("OpenCode Go is active"), provider.rejected
    ("Provider rejected this request"), provider.unavailable ("Upstream model
    provider is temporarily unavailable") and provider.health-probe-skipped
    ("provider health probe skipped") - cool the model and emit a directive on
    the same path (error_class + reason). A session still listed running whose
    LATEST message carries a swap-eligible error is STUCK (time_busy child
    stuck after its 429) and emits its directive instead of being suppressed;
    a running session with newer non-error activity stays suppressed as
    session-running. Each emitted directive also yields a swap_audit entry
    (model, reason, timestamp) for the D-224 swap log.

    Weekly/plan caps (T1148, issue #1248): weekly usage-cap error text
    (e.g. "You've reached your weekly usage limit for your plan ... resets at
    2027-01-02T02:22:06Z") is classified distinctly from minute-scale 429s as
    error_class 'quota.weekly-cap'. The stated reset timestamp ("resets at
    <ISO>", "resets <ISO>", optional fractional seconds / timezone offsets) is
    parsed and the model is cooled off until that reset - never shortened by
    CooldownMinutes/MaxRetryAfterMinutes and not gated by corroboration (the
    reset window is explicit). A weekly-cap message without a parseable future
    reset fails closed: a conservative -WeeklyCapFallbackMinutes cooldown
    (default 72h) plus a warning note.

    -DispatchLedgerPath <file> optionally points at the orchestrator's
    dispatch/retry ledger (JSON, read-only; schema in
    docs/workflow/worker-model-allocation.md). Per sessionID it supplies the
    recorded fallback_chain, attempted models, retry keys, task id, brief
    reference and resumability; without it the directive uses the selector
    preview for the chain and the session's first user message for the brief.

    Scheduled every 10 minutes as Windows task "OpenCode Worker Rate-Limit
    Check". Never modifies OpenCode sessions, inference servers or live config;
    writes only the cooldown state (atomic temp+rename) and optional
    -RecordPath log line.
#>
[CmdletBinding()]
param(
    [string]$CooldownStatePath = $null,
    [int]$CooldownMinutes = 60,
    [int]$LookbackMinutes = 15,
    [int]$TimeoutMinutes = 20,            # free-tier no-progress timeout (0 disables)
    [int]$CorroborateSessions = 2,        # T1104: distinct sessions required for a hard 429 cooldown
    [int]$MaxRetryAfterMinutes = 15,      # T1104: plausible provider retry_after ceiling (clamped + logged)
    [int]$SoftBackoffMinutes = 5,         # T1104: soft/one-shot backoff window for non-corroborated 429s
    [int]$WeeklyCapFallbackMinutes = 4320, # T1148 (#1248): conservative weekly-cap cooldown when the stated reset is unparseable or already past
    [string]$Now = $null,
    [string]$OpenCodeBin = $null,
    [string]$SessionsFixturePath = $null,
    [string]$ActiveFixturePath = $null,
    [string]$MessagesFixtureDir = $null,
    [string]$DispatchLedgerPath = $null,   # optional orchestrator dispatch/retry ledger (read-only)
    [string[]]$MarkRateLimited = @(),
    [double]$MarkRetryAfterMs = 0,
    [string[]]$MarkTimeout = @(),
    [int]$MarkTimeoutMinutes = 5,
    [string]$RegistryDir = $null,
    [string]$RotationStatePath = $null,
    [string]$HostProfilePath = $null,      # forwarded to the selector preview (host chains/tiers)
    [string]$SelectScript = $null,
    [string]$RecordExhaustionScript = $null,  # T1200 (#1129): daily free-quota exhaustion recorder (same cooldown state)
    [switch]$ExcludeLocalModels,
    [switch]$SkipDetection,
    [switch]$NoNextSelection,
    [string]$RecordPath = $null,
    # T1089 (#1065): deterministic guard for explicit -CooldownStatePath
    # overrides that point off the canonical cooldown root. The default emits a
    # warning (never blocks dispatch); -StrictCooldownStatePath fails closed with
    # exit 2 on an off-canonical override. -AllowOffCanonicalCooldownPath is the
    # explicit opt-out for hermetic test fixtures that intentionally use a temp
    # cooldown file.
    [switch]$StrictCooldownStatePath,
    [switch]$AllowOffCanonicalCooldownPath
)

$ErrorActionPreference = 'Stop'

function Get-UtcNow {
    if ($Now) { return [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) }
    return [DateTime]::UtcNow
}
function Iso([DateTime]$d) { $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
function ConvertTo-UtcOrNull {
    param($Value)
    if (-not $Value) { return $null }
    try {
        if ($Value -is [datetime]) { return ([datetime]$Value).ToUniversalTime() }
        return [DateTime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    } catch { return $null }
}
function ConvertFrom-EpochMs {
    param($Value)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    try {
        $ms = [double]$Value
        if ($ms -le 0) { return $null }
        return [DateTimeOffset]::FromUnixTimeMilliseconds([long]$ms).UtcDateTime
    } catch { return $null }
}

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    # module source layout: <repo>/modules/factory-tools/tools -> <repo>
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
$utc = Get-UtcNow
$checkedAt = Iso $utc
if ($CooldownMinutes -lt 1) { $CooldownMinutes = 1 }
if ($CooldownMinutes -gt 60) { $CooldownMinutes = 60 }
$maxCoolSeconds = $CooldownMinutes * 60
if ($MarkTimeoutMinutes -lt 1) { $MarkTimeoutMinutes = 1 }
if ($MarkTimeoutMinutes -gt $CooldownMinutes) { $MarkTimeoutMinutes = $CooldownMinutes }
if ($LookbackMinutes -lt 1) { $LookbackMinutes = 1 }
if ($TimeoutMinutes -lt 0) { $TimeoutMinutes = 0 }
if ($CorroborateSessions -lt 1) { $CorroborateSessions = 1 }
if ($MaxRetryAfterMinutes -lt 1) { $MaxRetryAfterMinutes = 1 }
if ($MaxRetryAfterMinutes -gt $CooldownMinutes) { $MaxRetryAfterMinutes = $CooldownMinutes }
if ($SoftBackoffMinutes -lt 1) { $SoftBackoffMinutes = 1 }
if ($WeeklyCapFallbackMinutes -lt 1) { $WeeklyCapFallbackMinutes = 1 }
$maxProviderRetryMs = [double]$MaxRetryAfterMinutes * 60.0 * 1000.0
$lookbackStart = $utc.AddMinutes(-1 * $LookbackMinutes)
$timeoutStart = $utc.AddMinutes(-1 * $TimeoutMinutes)
# T1089 (#1065): canonical cooldown root = <repoRoot>/orchestration/state (the
# same default the writer and selector derive). An EXPLICIT -CooldownStatePath
# that resolves outside that root is a split-brain hazard (a stale worktree or
# hard-coded override bypasses T991's single canonical state root). Detect the
# explicit override by remembering the value BEFORE the default is applied.
$explicitCooldownStatePath = $CooldownStatePath
$canonicalStateRoot = Join-Path $repoRoot 'orchestration\state'
if (-not $CooldownStatePath) { $CooldownStatePath = Join-Path $canonicalStateRoot 'worker-model-cooldown.json' }
$cooldownPathGuard = [ordered]@{
    status = 'canonical'
    explicit_override = $false
    cooldown_state_path = $CooldownStatePath
    canonical_state_root = $canonicalStateRoot
    reason = $null
}
if ($explicitCooldownStatePath) {
    $cooldownPathGuard.explicit_override = $true
    $resolvedPath = $null
    try { $resolvedPath = [System.IO.Path]::GetFullPath($explicitCooldownStatePath) } catch { $resolvedPath = $explicitCooldownStatePath }
    $resolvedRoot = [System.IO.Path]::GetFullPath($canonicalStateRoot).TrimEnd('\', '/')
    $resolvedRootWithSep = $resolvedRoot + [System.IO.Path]::DirectorySeparatorChar
    $onCanonicalRoot = $resolvedPath.StartsWith($resolvedRootWithSep, [System.StringComparison]::OrdinalIgnoreCase)
    if (-not $onCanonicalRoot) {
        $cooldownPathGuard.cooldown_state_path = $resolvedPath
        if ($AllowOffCanonicalCooldownPath) {
            $cooldownPathGuard.status = 'off-canonical-root-allowed'
            $cooldownPathGuard.reason = 'off-canonical -CooldownStatePath allowed by -AllowOffCanonicalCooldownPath (T1089/#1065)'
        } elseif ($StrictCooldownStatePath) {
            $cooldownPathGuard.status = 'off-canonical-root-rejected'
            $cooldownPathGuard.reason = "explicit -CooldownStatePath '$resolvedPath' is outside the canonical cooldown root '$resolvedRoot' (T1089/#1065, -StrictCooldownStatePath fails closed)"
            $failJson = [ordered]@{
                checked_at = $checkedAt
                cooldown_state_path_guard = $cooldownPathGuard
                error = 'cooldown_state_path_off_canonical_root'
            } | ConvertTo-Json -Depth 10
            Write-Output $failJson
            exit 2
        } else {
            $cooldownPathGuard.status = 'off-canonical-root-warning'
            $cooldownPathGuard.reason = "explicit -CooldownStatePath '$resolvedPath' is outside the canonical cooldown root '$resolvedRoot'; a split-brain cooldown may result (T1089/#1065). Pass -StrictCooldownStatePath to fail closed or -AllowOffCanonicalCooldownPath to silence."
        }
    }
}
if (-not $SelectScript) { $SelectScript = Join-Path $PSScriptRoot 'worker-model-select.ps1' }
if (-not $RecordExhaustionScript) { $RecordExhaustionScript = Join-Path $PSScriptRoot 'worker-model-record-exhaustion.ps1' }
# Default registry path so the scheduled task (which passes no -RegistryDir)
# still discovers the eligible+free tier for timeout monitoring. Tests pass an
# explicit hermetic fixture directory.
if (-not $RegistryDir) {
    $defaultRegDir = Join-Path $repoRoot 'docs\registries\worker-models'
    if (Test-Path -LiteralPath (Join-Path $defaultRegDir 'infinite-quota-registry.json')) { $RegistryDir = $defaultRegDir }
}

# --- load existing cooldown state (tolerant; corrupt resets to empty) ---
$models = @{}
$sessionEvents = @{}   # T1104: model -> @{ sessionID -> ISO at } within lookback (corroboration)
$softBackoffs = @{}    # T1104: model -> soft/one-shot backoff record (never a hard cooldown)
$loadWarnings = New-Object System.Collections.Generic.List[string]
if (Test-Path -LiteralPath $CooldownStatePath) {
    try {
        $raw = [System.IO.File]::ReadAllText($CooldownStatePath)
        if (-not [string]::IsNullOrWhiteSpace($raw)) {
            $obj = $raw | ConvertFrom-Json
            if ($obj.models) {
                foreach ($p in $obj.models.PSObject.Properties) {
                    $name = [string]$p.Name
                    if (-not $name) { continue }
                    $until = ConvertTo-UtcOrNull $p.Value.cool_off_until
                    $at = ConvertTo-UtcOrNull $p.Value.rate_limited_at
                    if ($until -and $at) {
                        $sessArr = @()
                        if ($p.Value.PSObject.Properties['sessions']) {
                            $sessArr = @($p.Value.sessions | Where-Object { $_ } | ForEach-Object { [string]$_ })
                        }
                        $corr = $true   # legacy/manual/timeout entries are hard cooldowns
                        if ($p.Value.PSObject.Properties['corroborated']) { $corr = [bool]$p.Value.corroborated }
                        $clamped = $false
                        if ($p.Value.PSObject.Properties['retry_after_clamped']) { $clamped = [bool]$p.Value.retry_after_clamped }
                        $weeklyResetAtVal = $null
                        if ($p.Value.PSObject.Properties['weekly_cap_reset_at']) { $weeklyResetAtVal = $p.Value.weekly_cap_reset_at }
                        $models[$name] = [ordered]@{
                            model = $name
                            rate_limited_at = (Iso $at)
                            cool_off_until = (Iso $until)
                            source = $p.Value.source
                            retry_after_ms = $p.Value.retry_after_ms
                            last_status = $p.Value.last_status
                            corroborated = $corr
                            sessions = @($sessArr)
                            retry_after_clamped = $clamped
                            weekly_cap_reset_at = $weeklyResetAtVal
                        }
                        # T1200 (#1129): preserve quota-exhaustion metadata when
                        # re-saving state so a quota entry is never downgraded to
                        # a generic cooldown record.
                        if ($p.Value.PSObject.Properties['quota_reset_at']) { $models[$name].quota_reset_at = $p.Value.quota_reset_at }
                        if ($p.Value.PSObject.Properties['blocks_selection']) { $models[$name].blocks_selection = [bool]$p.Value.blocks_selection }
                        if ($p.Value.PSObject.Properties['quota_used']) { $models[$name].quota_used = $p.Value.quota_used }
                    }
                }
            }
            if ($obj.session_events) {
                foreach ($p in $obj.session_events.PSObject.Properties) {
                    $mname = [string]$p.Name
                    if (-not $mname -or -not $p.Value) { continue }
                    $map = @{}
                    foreach ($sp in $p.Value.PSObject.Properties) {
                        $sid = [string]$sp.Name
                        $t = ConvertTo-UtcOrNull $sp.Value
                        if ($sid -and $t -and $t -ge $lookbackStart) { $map[$sid] = (Iso $t) }
                    }
                    if ($map.Count -gt 0) { $sessionEvents[$mname] = $map }
                }
            }
            if ($obj.soft_backoffs) {
                foreach ($p in $obj.soft_backoffs.PSObject.Properties) {
                    $mname = [string]$p.Name
                    if (-not $mname -or -not $p.Value) { continue }
                    $su = ConvertTo-UtcOrNull $p.Value.soft_backoff_until
                    if ($su -and $su -gt $utc) {
                        $softBackoffs[$mname] = [ordered]@{
                            model = $mname
                            soft_backoff_until = (Iso $su)
                            rate_limited_at = $p.Value.rate_limited_at
                            sessions = @($p.Value.sessions | Where-Object { $_ } | ForEach-Object { [string]$_ })
                            session_count = $p.Value.session_count
                            retry_after_ms = $p.Value.retry_after_ms
                            retry_after_clamped = [bool]$p.Value.retry_after_clamped
                            last_status = $p.Value.last_status
                            source = $p.Value.source
                            blocks_selection = $(if ($p.Value.PSObject.Properties['blocks_selection']) { [bool]$p.Value.blocks_selection } else { $true })
                            reason = $p.Value.reason
                        }
                    }
                }
            }
        }
    } catch {
        $models = @{}
        $sessionEvents = @{}
        $softBackoffs = @{}
        $loadWarnings.Add("cooldown state unreadable; reset ($CooldownStatePath)")
    }
}

$newCooledKeys = New-Object System.Collections.Generic.List[string]
$newSoftKeys = New-Object System.Collections.Generic.List[string]
$notes = New-Object System.Collections.Generic.List[string]
if ($cooldownPathGuard -and $cooldownPathGuard.status -eq 'off-canonical-root-warning') {
    $notes.Add([string]$cooldownPathGuard.reason)
} elseif ($cooldownPathGuard -and $cooldownPathGuard.status -eq 'off-canonical-root-allowed') {
    $notes.Add([string]$cooldownPathGuard.reason)
}

# --- eligible+free models from the registry (tier-derived, never hard-coded) ---
$freeTierModels = @{}
if ($RegistryDir) {
    $regPath = Join-Path $RegistryDir 'infinite-quota-registry.json'
    if (Test-Path -LiteralPath $regPath) {
        $maxRegistryAge = 7
        $cheapAudit = Join-Path $RegistryDir 'cheaper-models-audit.json'
        if (Test-Path -LiteralPath $cheapAudit) {
            try { $maxRegistryAge = [int]([System.IO.File]::ReadAllText($cheapAudit) | ConvertFrom-Json).max_age_days } catch { }
        }
        try {
            $regObj = [System.IO.File]::ReadAllText($regPath) | ConvertFrom-Json
            if ($regObj.max_age_days) { $maxRegistryAge = [int]$regObj.max_age_days }
            foreach ($e in @($regObj.entries)) {
                if ($e.eligibility_status -ne 'eligible') { continue }
                if ($e.type -and $e.type -ne 'chat') { continue }
                $mid = [string]$e.model_id
                $prov = [string]$e.provider
                if (-not $mid -or -not $prov) { continue }
                $ts = $e.last_verified_at
                if (-not $ts) { $ts = $e.retrieved_at }
                $verified = ConvertTo-UtcOrNull $ts
                if (-not $verified) { continue }
                # eligible+fresh only (same freshness rule as the selector)
                if ($verified -lt $utc.AddDays(-1 * $maxRegistryAge)) { continue }
                $freeTierModels["$prov/$mid"] = $true
            }
        } catch {
            $notes.Add("free-tier registry unreadable; timeout monitor disabled ($regPath)")
        }
    }
}

# --- T1104: category candidates for the last-routable-model guard ---
# Map routable model base ids to category memberships so a hard cooldown can
# never empty a category (data-driven: model-category-buckets.json when present
# under RegistryDir + eligible free registry entries).
$categoryCandidates = @{}   # category -> List[string] base model ids
$modelCategories = @{}      # base model id -> List[string] categories
$quarantineModels = @{}
$bucketsGuardPath = $null
if ($RegistryDir) {
    $candidateBuckets = Join-Path $RegistryDir 'model-category-buckets.json'
    if (Test-Path -LiteralPath $candidateBuckets) { $bucketsGuardPath = $candidateBuckets }
}
if ($bucketsGuardPath) {
    try {
        $bObj = [System.IO.File]::ReadAllText($bucketsGuardPath) | ConvertFrom-Json
        if ($bObj.worker_quarantine -and $bObj.worker_quarantine.models) {
            foreach ($q in @($bObj.worker_quarantine.models)) {
                $qid = [string]$q.model
                if (-not $qid -and ($q -is [string])) { $qid = [string]$q }
                if ($qid) { $quarantineModels[$qid] = $true }
            }
        }
        foreach ($cat in @('free', 'local', 'cheap')) {
            $bucket = $null
            if ($bObj.buckets) { $bucket = $bObj.buckets.$cat }
            if (-not $bucket -or -not $bucket.entries) { continue }
            foreach ($e in @($bucket.entries)) {
                $em = [string]$e.model
                if (-not $em) { continue }
                $base = ($em -split '#')[0]
                if ($quarantineModels.ContainsKey($base)) { continue }
                if (-not $categoryCandidates.ContainsKey($cat)) { $categoryCandidates[$cat] = New-Object System.Collections.Generic.List[string] }
                if (-not ($categoryCandidates[$cat] -contains $base)) { $categoryCandidates[$cat].Add($base) }
                if (-not $modelCategories.ContainsKey($base)) { $modelCategories[$base] = New-Object System.Collections.Generic.List[string] }
                if (-not ($modelCategories[$base] -contains $cat)) { $modelCategories[$base].Add($cat) }
            }
        }
    } catch {
        $notes.Add("category buckets unreadable for last-routable guard; guard limited to registry free entries ($bucketsGuardPath)")
    }
}
foreach ($fk in @($freeTierModels.Keys)) {
    $base = ([string]$fk -split '#')[0]
    if ($quarantineModels.ContainsKey($base)) { continue }
    if (-not $categoryCandidates.ContainsKey('free')) { $categoryCandidates['free'] = New-Object System.Collections.Generic.List[string] }
    if (-not ($categoryCandidates['free'] -contains $base)) { $categoryCandidates['free'].Add($base) }
    if (-not $modelCategories.ContainsKey($base)) { $modelCategories[$base] = New-Object System.Collections.Generic.List[string] }
    if (-not ($modelCategories[$base] -contains 'free')) { $modelCategories[$base].Add('free') }
}

function Test-LastRoutableBlocked {
    # T1104: never hard-cool the last routable model of a category. Returns the
    # category name when cooling $ModelId would empty it, otherwise $null.
    param([string]$ModelId)
    if (-not $ModelId) { return $null }
    $base = ($ModelId -split '#')[0]
    # already actively cooled: re-marking does not reduce routable candidates
    foreach ($ck in @($ModelId, $base)) {
        if ($models.ContainsKey($ck)) {
            $cur = ConvertTo-UtcOrNull $models[$ck].cool_off_until
            if ($cur -and $cur -gt $utc) { return $null }
        }
    }
    if (-not $modelCategories.ContainsKey($base)) { return $null }
    foreach ($cat in $modelCategories[$base]) {
        $keys = $categoryCandidates[$cat]
        if (-not $keys) { continue }
        $othersAvailable = $false
        foreach ($k in $keys) {
            $kb = ([string]$k -split '#')[0]
            if ($kb -eq $base) { continue }
            $cooled = $false
            if ($models.ContainsKey($kb)) {
                $u = ConvertTo-UtcOrNull $models[$kb].cool_off_until
                if ($u -and $u -gt $utc) { $cooled = $true }
            }
            if (-not $cooled) { $othersAvailable = $true; break }
        }
        if (-not $othersAvailable) { return $cat }
    }
    return $null
}

function Get-CoolSeconds {
    param([double]$RetryMs)
    $seconds = $maxCoolSeconds
    if ($RetryMs -gt 0) { $seconds = [Math]::Ceiling($RetryMs / 1000.0) }
    if ($seconds -lt 60) { $seconds = 60 }
    if ($seconds -gt $maxCoolSeconds) { $seconds = $maxCoolSeconds }
    return [int]$seconds
}

function Add-Cooldown {
    param([string]$ModelId, [double]$RetryAfterMs, [string]$Source, [object]$Status = $null, [int]$DurationSeconds = 0,
          [string[]]$Sessions = @(), [bool]$Corroborated = $true, [bool]$RetryClamped = $false,
          # NOTE: named $CoolUntil (not $Until) - PowerShell variable names are
          # case-insensitive, so an $Until parameter would collide with the $until
          # local computed below and be clobbered before the override is read (T1148).
          [object]$CoolUntil = $null, [string]$WeeklyResetAt = $null)
    if (-not $ModelId) { return $false }
    $blockedCat = Test-LastRoutableBlocked $ModelId
    if ($blockedCat) {
        $notes.Add("last-routable guard: cooldown skipped for $ModelId (last routable model in category '$blockedCat'; T1104)")
        $softBackoffs[$ModelId] = [ordered]@{
            model = $ModelId
            soft_backoff_until = (Iso ($utc.AddMinutes($SoftBackoffMinutes)))
            rate_limited_at = (Iso $utc)
            sessions = @($Sessions)
            session_count = @($Sessions).Count
            retry_after_ms = $(if ($RetryAfterMs -gt 0) { [long][Math]::Round($RetryAfterMs) } else { $null })
            retry_after_clamped = [bool]$RetryClamped
            last_status = $Status
            source = $Source
            blocks_selection = $false
            reason = "last-routable guard ($blockedCat; T1104)"
        }
        if (-not ($newSoftKeys -contains $ModelId)) { $newSoftKeys.Add($ModelId) }
        return $false
    }
    $dur = Get-CoolSeconds $RetryAfterMs
    if ($DurationSeconds -gt 0) { $dur = [Math]::Min($DurationSeconds, $maxCoolSeconds) }
    $until = $utc.AddSeconds($dur)
    # T1148 (#1248): an explicit cool-off-until (weekly-cap reset) is NEVER
    # shortened by the CooldownMinutes/MaxRetryAfterMinutes clamps; it only ever
    # extends the cooldown (an existing later expiry still wins below).
    $untilOverride = ConvertTo-UtcOrNull $CoolUntil
    if ($untilOverride -and $untilOverride -gt $until) { $until = $untilOverride }
    $rateAt = $utc
    $prevSessions = New-Object System.Collections.Generic.List[string]
    if ($models.ContainsKey($ModelId)) {
        $existingUntil = ConvertTo-UtcOrNull $models[$ModelId].cool_off_until
        if ($existingUntil -and $existingUntil -gt $until) { $until = $existingUntil }
        $existingAt = ConvertTo-UtcOrNull $models[$ModelId].rate_limited_at
        if ($existingAt -and $existingAt -lt $rateAt) { $rateAt = $existingAt }
        foreach ($s in @($models[$ModelId].sessions)) { if ($s -and -not ($prevSessions -contains [string]$s)) { $prevSessions.Add([string]$s) } }
    }
    foreach ($s in @($Sessions)) { if ($s -and -not ($prevSessions -contains [string]$s)) { $prevSessions.Add([string]$s) } }
    $retryVal = $null
    if ($RetryAfterMs -gt 0) { $retryVal = [long][Math]::Round($RetryAfterMs) }
    $models[$ModelId] = [ordered]@{
        model = $ModelId
        rate_limited_at = (Iso $rateAt)
        cool_off_until = (Iso $until)
        source = $Source
        retry_after_ms = $retryVal
        last_status = $Status
        corroborated = [bool]$Corroborated
        sessions = @($prevSessions.ToArray())
        retry_after_clamped = [bool]$RetryClamped
        weekly_cap_reset_at = $WeeklyResetAt
    }
    if (-not ($newCooledKeys -contains $ModelId)) { $newCooledKeys.Add($ModelId) }
    # hard cooldown supersedes any soft backoff record for the same model
    if ($softBackoffs.ContainsKey($ModelId)) { $softBackoffs.Remove($ModelId) | Out-Null }
    while ($newSoftKeys -contains $ModelId) { $newSoftKeys.Remove($ModelId) | Out-Null }
    return $true
}

function Add-SoftBackoff {
    # T1104: single-session / non-corroborated 429 records a short soft backoff
    # instead of a hard cooldown, so one bogus provider retry_after can never
    # starve the rotation.
    param([string]$ModelId, [double]$RetryAfterMs, [string]$Source, [string[]]$Sessions = @(), [bool]$RetryClamped = $false,
          [string]$Reason = 'single-session 429 not corroborated; soft backoff only')
    if (-not $ModelId) { return }
    $prev = New-Object System.Collections.Generic.List[string]
    if ($softBackoffs.ContainsKey($ModelId)) {
        foreach ($s in @($softBackoffs[$ModelId].sessions)) { if ($s -and -not ($prev -contains [string]$s)) { $prev.Add([string]$s) } }
    }
    foreach ($s in @($Sessions)) { if ($s -and -not ($prev -contains [string]$s)) { $prev.Add([string]$s) } }
    $until = $utc.AddMinutes($SoftBackoffMinutes)
    $rateAt = $utc
    if ($softBackoffs.ContainsKey($ModelId)) {
        $existingUntil = ConvertTo-UtcOrNull $softBackoffs[$ModelId].soft_backoff_until
        if ($existingUntil -and $existingUntil -gt $until) { $until = $existingUntil }
        $existingAt = ConvertTo-UtcOrNull $softBackoffs[$ModelId].rate_limited_at
        if ($existingAt -and $existingAt -lt $rateAt) { $rateAt = $existingAt }
    }
    $retryVal = $null
    if ($RetryAfterMs -gt 0) { $retryVal = [long][Math]::Round($RetryAfterMs) }
    $softBackoffs[$ModelId] = [ordered]@{
        model = $ModelId
        soft_backoff_until = (Iso $until)
        rate_limited_at = (Iso $rateAt)
        sessions = @($prev.ToArray())
        session_count = $prev.Count
        retry_after_ms = $retryVal
        retry_after_clamped = [bool]$RetryClamped
        last_status = 429
        source = $Source
        blocks_selection = $true
        reason = $Reason
    }
    if (-not ($newSoftKeys -contains $ModelId)) { $newSoftKeys.Add($ModelId) }
}

# --- manual rate-limit marks (immediate dispatch-failure path) ---
foreach ($m in $MarkRateLimited) {
    $mid = ([string]$m).Trim()
    if (-not $mid) { continue }
    Add-Cooldown -ModelId $mid -RetryAfterMs $MarkRetryAfterMs -Source 'manual' -Status 429 | Out-Null
}

# --- manual timeout marks (dispatch timeout: rotate, never retry the same model) ---
foreach ($m in $MarkTimeout) {
    $mid = ([string]$m).Trim()
    if (-not $mid) { continue }
    Add-Cooldown -ModelId $mid -RetryAfterMs 0 -Source 'timeout' -Status 'timeout' -DurationSeconds ($MarkTimeoutMinutes * 60) | Out-Null
}

# --- OpenCode API access (or fixtures for hermetic tests) ---
function Resolve-OpenCodeBin {
    if ($OpenCodeBin) { return $OpenCodeBin }
    $cmd = Get-Command opencode -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $fallback = Join-Path (Join-Path $env:USERPROFILE '.opencode') 'bin\opencode.exe'
    if (Test-Path -LiteralPath $fallback) { return $fallback }
    throw 'opencode CLI not found (pass -OpenCodeBin)'
}
function Get-ApiJson {
    param([string]$Path, [string[]]$ExtraArgs = @())
    $bin = Resolve-OpenCodeBin
    $out = & $bin api get $Path @ExtraArgs 2>&1 | Out-String
    $trim = $out.Trim()
    if (-not ($trim.StartsWith('{') -or $trim.StartsWith('['))) {
        throw "opencode api failed for $Path (exit=$LASTEXITCODE): $($trim.Substring(0, [Math]::Min(200, $trim.Length)))"
    }
    return ($trim | ConvertFrom-Json)
}

function Get-MessageField {
    # Message payloads are read flat (fixtures, current API shape) with a
    # nested `info` fallback; only fields the API already returns are read.
    param($Msg, [string]$Name)
    if ($null -eq $Msg) { return $null }
    $v = $Msg.$Name
    if ($null -ne $v) { return $v }
    if ($Msg.info) { return $Msg.info.$Name }
    return $null
}
function Get-MessageRole {
    param($Msg)
    $role = [string](Get-MessageField $Msg 'role')
    if (-not $role) {
        $type = [string](Get-MessageField $Msg 'type')
        if ($type -eq 'user' -or $type -eq 'assistant') { $role = $type }
    }
    return $role
}
function Get-MessageText {
    # Text parts only (tool/reasoning parts are never interpreted).
    param($Msg)
    $chunks = New-Object System.Collections.Generic.List[string]
    $parts = $null
    if ($Msg.parts) { $parts = $Msg.parts }
    elseif ($Msg.info -and $Msg.info.parts) { $parts = $Msg.info.parts }
    if ($parts) {
        foreach ($p in @($parts)) {
            if (-not $p) { continue }
            if ($p.type -and [string]$p.type -ne 'text') { continue }
            if ($p.text) { $chunks.Add([string]$p.text) }
        }
    }
    if ($chunks.Count -eq 0) {
        $direct = Get-MessageField $Msg 'text'
        if (-not $direct) { $direct = Get-MessageField $Msg 'content' }
        if ($direct -is [string] -and $direct) { $chunks.Add($direct) }
    }
    return ($chunks -join "`n")
}
function Get-MessageId {
    param($Msg)
    $id = [string](Get-MessageField $Msg 'id')
    return $id
}

$sessionsScanned = 0
$rateLimitsDetected = 0
$weeklyCapsDetected = 0
$quotaExhaustionsDetected = 0   # T1200 (#1129): daily free-quota exhaustion wording detected
$quotaExhaustionEvents = New-Object System.Collections.Generic.List[object]
$timeoutsDetected = 0
$stalledSessions = New-Object System.Collections.Generic.List[object]
$scannedIds = New-Object System.Collections.Generic.List[string]
$activeIds = @()
# Read-only directive inputs (D-224 / #342): rate-limit events + first user
# message (the brief) per session. Nothing here mutates a session.
$rateLimitEvents = New-Object System.Collections.Generic.List[object]
$briefBySession = @{}
$sessionById = @{}
# D-224 (#1064): latest message still carrying a swap-eligible provider error
# per session (stuck detection). Cleared when a newer non-error message exists.
$stuckBySession = @{}

# D-224 (#1064): swap-triggering provider errors, same path as HTTP 429.
# Deterministic case-insensitive match on type/status/message; unknown errors
# return $null and are ignored (existing non-429 behaviour unchanged).
function Get-WeeklyCapReset {
    # T1148 (#1248): parse the stated reset timestamp out of weekly-cap text.
    # Robust to the observed variants: "resets at <ISO>" and "resets <ISO>",
    # with optional fractional seconds and Z or +/-HH[:]?mm offsets. Returns
    # $null when no parseable timestamp is present (caller fails closed).
    param([string]$ErrMessage)
    if ([string]::IsNullOrWhiteSpace($ErrMessage)) { return $null }
    $rm = [regex]::Match($ErrMessage, '(?i)resets?(?:\s+(?:at|on)?\s*)(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2}))')
    if (-not $rm.Success) { return $null }
    return (ConvertTo-UtcOrNull $rm.Groups[1].Value)
}
function Get-SwapErrorClass {
    param([string]$ErrType, [string]$ErrStatus, [string]$ErrMessage)
    $t = [string]$ErrType
    $s = [string]$ErrStatus
    $m = [string]$ErrMessage
    # T1148 (#1248): weekly/plan usage caps are a distinct quota class from
    # minute-scale 429s - the message states a reset window. Checked BEFORE the
    # generic rate-limit match (weekly-cap text also contains "usage limit").
    if ($m -match '(?i)\bweekly\b' -and $m -match '(?i)\b(limit|quota|cap|usage)\b') {
        return [pscustomobject]@{ error_class = 'quota.weekly-cap'; reason = 'weekly/plan usage cap' }
    }
    if ($s -eq '429' -or $t -match '(?i)rate.?limit' -or $m -match '(?i)\b429\b|rate.?limit|too many requests|quota exceeded|usage limit') {
        return [pscustomobject]@{ error_class = 'rate-limit'; reason = 'HTTP 429 / rate limit' }
    }
    if ($t -match '(?i)go-active' -or $m -match '(?i)opencode\s+go\s+is\s+active') {
        return [pscustomobject]@{ error_class = 'provider.go-active'; reason = 'OpenCode Go is active (switch to an OpenCode Go model)' }
    }
    if ($m -match '(?i)provider\s+rejected\s+this\s+request') {
        return [pscustomobject]@{ error_class = 'provider.rejected'; reason = 'Provider rejected this request' }
    }
    if ($m -match '(?i)upstream\s+model\s+provider\s+is\s+temporarily\s+unavailable') {
        return [pscustomobject]@{ error_class = 'provider.unavailable'; reason = 'Upstream model provider is temporarily unavailable' }
    }
    if ($m -match '(?i)provider\s+health\s+probe\s+skipped') {
        return [pscustomobject]@{ error_class = 'provider.health-probe-skipped'; reason = 'provider health probe skipped' }
    }
    return $null
}

if (-not $SkipDetection) {
    $fixtureMode = [bool]($SessionsFixturePath -or $ActiveFixturePath -or $MessagesFixtureDir)

    # sessions list
    if ($SessionsFixturePath) {
        $sessionsResp = [System.IO.File]::ReadAllText($SessionsFixturePath) | ConvertFrom-Json
    } else {
        $sessionsResp = Get-ApiJson -Path '/api/session' -ExtraArgs @('--param', 'limit=100')
    }
    # active session ids (running)
    if ($ActiveFixturePath) {
        $activeResp = [System.IO.File]::ReadAllText($ActiveFixturePath) | ConvertFrom-Json
    } else {
        $activeResp = Get-ApiJson -Path '/api/session/active'
    }
    $activeIds = @()
    if ($activeResp -and $activeResp.data) {
        foreach ($p in $activeResp.data.PSObject.Properties) { $activeIds += [string]$p.Name }
    }

    $sessionList = New-Object System.Collections.Generic.List[object]
    $byId = @{}
    if ($sessionsResp -and $sessionsResp.data) {
        foreach ($s in @($sessionsResp.data)) {
            if ($s -and $s.id) {
                $sid = [string]$s.id
                if (-not $byId.ContainsKey($sid)) { $byId[$sid] = $s; $sessionList.Add($s) }
            }
        }
    }
    # include active sessions missing from the list (API mode only)
    if (-not $fixtureMode) {
        foreach ($aid in $activeIds) {
            if (-not $byId.ContainsKey($aid)) {
                try {
                    $one = Get-ApiJson -Path "/api/session/$aid"
                    if ($one -and $one.data -and $one.data.id) { $byId[$aid] = $one.data; $sessionList.Add($one.data) }
                } catch { $notes.Add("active session not readable: $aid") }
            }
        }
    }

    foreach ($s in $sessionList) {
        $sid = [string]$s.id
        if (-not $sid) { continue }
        if (-not $s.parentID) { continue }   # subagents only (sessions with a parent)
        $isActive = ($activeIds -contains $sid)
        $updated = $null
        if ($s.time -and $s.time.updated) { $updated = ConvertFrom-EpochMs $s.time.updated }
        $recent = ($updated -and $updated -ge $lookbackStart)
        if (-not ($isActive -or $recent)) { continue }

        # messages
        $msgResp = $null
        if ($fixtureMode) {
            if (-not $MessagesFixtureDir) { continue }
            $mf = Join-Path $MessagesFixtureDir "$sid.json"
            if (-not (Test-Path -LiteralPath $mf)) { continue }
            $msgResp = [System.IO.File]::ReadAllText($mf) | ConvertFrom-Json
        } else {
            try { $msgResp = Get-ApiJson -Path "/api/session/$sid/message" }
            catch { $notes.Add("messages not readable for $sid"); continue }
        }
        $sessionsScanned++
        $scannedIds.Add($sid)
        $sessionById[$sid] = $s

        # --- free-tier no-progress timeout: cool a stalled free model so the
        #     selector rotates to the next one; no session is killed or interrupted. ---
        if ($TimeoutMinutes -gt 0 -and $freeTierModels.Count -gt 0 -and $isActive -and $s.parentID) {
            $tMid = $null; $tPid = $null
            if ($s.model) { $tMid = [string]$s.model.id; $tPid = [string]$s.model.providerID }
            $tModelKey = "$tPid/$tMid"
            if ($freeTierModels.ContainsKey($tModelKey)) {
                $alreadyCooled = $false
                if ($models.ContainsKey($tModelKey)) {
                    $existingUntil = ConvertTo-UtcOrNull $models[$tModelKey].cool_off_until
                    if ($existingUntil -and $existingUntil -gt $utc) { $alreadyCooled = $true }
                }
                if (-not $alreadyCooled) {
                    # latest activity = newest message time, else session.time.updated
                    $lastActivity = $null
                    if ($msgResp -and $msgResp.data) {
                        foreach ($tm in @($msgResp.data)) {
                            if ($tm -and $tm.time) {
                                foreach ($tk in @('completed', 'streamed', 'firstToken', 'updated', 'created')) {
                                    $tv = ConvertFrom-EpochMs $tm.time.$tk
                                    if ($tv -and (-not $lastActivity -or $tv -gt $lastActivity)) { $lastActivity = $tv }
                                }
                            }
                        }
                    }
                    if (-not $lastActivity -and $s.time -and $s.time.updated) { $lastActivity = ConvertFrom-EpochMs $s.time.updated }
                    if (-not $lastActivity) { $lastActivity = $utc }
                    if ($lastActivity -lt $timeoutStart) {
                        Add-Cooldown -ModelId $tModelKey -RetryAfterMs 0 -Source "timeout:$sid" -Status $null | Out-Null
                        $timeoutsDetected++
                        $stalledSessions.Add([pscustomobject]@{
                            session = $sid
                            model = $tModelKey
                            last_activity = (Iso $lastActivity)
                            timeout_minutes = $TimeoutMinutes
                        })
                        $notes.Add("free-tier timeout: $sid on $tModelKey idle since $(Iso $lastActivity); cooled for rotation (session untouched)")
                    }
                }
            }
        }

        if (-not $msgResp -or -not $msgResp.data) { continue }

        $lastOrderTs = $null
        foreach ($msg in @($msgResp.data)) {
            if (-not $msg) { continue }
            # capture the brief once: first user message text (read-only)
            if (-not $briefBySession.ContainsKey($sid)) {
                if ((Get-MessageRole $msg) -eq 'user') {
                    $briefText = Get-MessageText $msg
                    if ($briefText) {
                        $briefBySession[$sid] = [ordered]@{ message_id = (Get-MessageId $msg); text = $briefText }
                    }
                }
            }
            $err = $null
            $atMs = $null
            if ($msg.retry -and $msg.retry.error) {
                $err = $msg.retry.error
                if ($msg.retry.at) { $atMs = $msg.retry.at }
            } elseif ($msg.error) {
                $err = $msg.error
                if ($msg.time -and $msg.time.updated) { $atMs = $msg.time.updated }
            }
            $swapClass = $null
            if ($err) {
                $swapClass = Get-SwapErrorClass -ErrType ([string]$err.type) -ErrStatus ([string]$err.status) -ErrMessage ([string]$err.message)
            }

            # D-224 (#1064): track the session's LATEST message (timestamp,
            # ties -> later array position). A latest message that still
            # carries a swap-eligible provider error marks the session STUCK.
            $orderTs = $null
            if ($msg.time) {
                foreach ($tk in @('updated', 'completed', 'created')) {
                    $tv = ConvertFrom-EpochMs $msg.time.$tk
                    if ($tv) { $orderTs = $tv; break }
                }
            }
            if (-not $orderTs -and $atMs) { $orderTs = ConvertFrom-EpochMs $atMs }
            if (($null -eq $lastOrderTs) -or ($null -eq $orderTs) -or ($orderTs -ge $lastOrderTs)) {
                $lastOrderTs = $orderTs
                if ($swapClass) {
                    $stuckTs = $utc
                    if ($orderTs) { $stuckTs = $orderTs }
                    $stuckBySession[$sid] = [ordered]@{
                        error_class = $swapClass.error_class
                        reason = $swapClass.reason
                        message_id = (Get-MessageId $msg)
                        at = (Iso $stuckTs)
                        at_ms = $atMs
                    }
                } elseif ($stuckBySession.ContainsKey($sid)) {
                    $stuckBySession.Remove($sid)
                }
            }

            if (-not $err) { continue }
            # T1200 (#1129): daily free-quota exhaustion wording is not a generic
            # 429; detect it before the swap error-class filter and record it via
            # the canonical helper (after this script's own state save so the two
            # writes never clobber each other).
            $errMsgText = [string]$err.message
            $isDailyQuotaExhaustion = ($errMsgText -match '(?i)\bused\s+all\s+\d+\s+free(?:\s+\S+)?\s+requests?\s+for\s+today\b')
            if (-not $swapClass -and -not $isDailyQuotaExhaustion) { continue }

            $evtUtc = ConvertFrom-EpochMs $atMs
            if (-not $evtUtc) {
                if ($msg.time -and $msg.time.created) { $evtUtc = ConvertFrom-EpochMs $msg.time.created }
                elseif ($msg.time -and $msg.time.updated) { $evtUtc = ConvertFrom-EpochMs $msg.time.updated }
            }
            if (-not $evtUtc) { $evtUtc = $utc }
            if ($evtUtc -lt $lookbackStart) { continue }   # stale error outside the lookback window

            $mid = $null
            $pid2 = $null
            if ($msg.model) { $mid = [string]$msg.model.id; $pid2 = [string]$msg.model.providerID }
            if ((-not $mid -or -not $pid2) -and $s.model) { $mid = [string]$s.model.id; $pid2 = [string]$s.model.providerID }
            if (-not $mid -or -not $pid2) { $notes.Add("swap-eligible error message without model in $sid"); continue }

            $modelKey = "$pid2/$mid"
            if ($isDailyQuotaExhaustion) {
                $quotaExhaustionsDetected++
                $quotaExhaustionEvents.Add([ordered]@{
                    session = $sid
                    model = $modelKey
                    message_id = (Get-MessageId $msg)
                    message = $errMsgText
                    at = (Iso $evtUtc)
                })
                $notes.Add("daily free-quota exhaustion detected for ${modelKey} in ${sid}; recorded via worker-model-record-exhaustion (T1200/#1129)")
                continue
            }
            $rawRetryMs = 0.0
            if ($err.retryAfterMs) { $rawRetryMs = [double]$err.retryAfterMs }
            elseif ($msg.retry -and $msg.retry.retryAfterMs) { $rawRetryMs = [double]$msg.retry.retryAfterMs }
            $retryMs = $rawRetryMs
            $retryClamped = $false
            if ($retryMs -gt $maxProviderRetryMs) {
                $retryClamped = $true
                $notes.Add("retry_after clamped for ${modelKey}: $([long][Math]::Round($rawRetryMs))ms exceeds ceiling $([long]$maxProviderRetryMs)ms (T1104)")
                $retryMs = $maxProviderRetryMs
            }

            # T1104: corroborate across distinct sessions within the lookback
            # window (live events + active hard cooldown + active soft backoff).
            # D-224 (#1064): swap-eligible provider error classes ride the same
            # corroboration path with their classified status.
            if (-not $sessionEvents.ContainsKey($modelKey)) { $sessionEvents[$modelKey] = @{} }
            $sessionEvents[$modelKey][$sid] = (Iso $evtUtc)
            $corrSessions = New-Object System.Collections.Generic.List[string]
            foreach ($ks in @($sessionEvents[$modelKey].Keys)) {
                if ($ks -and -not ($corrSessions -contains [string]$ks)) { $corrSessions.Add([string]$ks) }
            }
            if ($models.ContainsKey($modelKey)) {
                $cu = ConvertTo-UtcOrNull $models[$modelKey].cool_off_until
                if ($cu -and $cu -gt $utc) {
                    foreach ($s in @($models[$modelKey].sessions)) {
                        if ($s -and -not ($corrSessions -contains [string]$s)) { $corrSessions.Add([string]$s) }
                    }
                }
            }
            if ($softBackoffs.ContainsKey($modelKey)) {
                $su = ConvertTo-UtcOrNull $softBackoffs[$modelKey].soft_backoff_until
                if ($su -and $su -gt $utc) {
                    foreach ($s in @($softBackoffs[$modelKey].sessions)) {
                        if ($s -and -not ($corrSessions -contains [string]$s)) { $corrSessions.Add([string]$s) }
                    }
                }
            }
            $statusVal = 429
            if ($swapClass.error_class -ne 'rate-limit') { $statusVal = $swapClass.error_class }
            # T1148 (#1248): weekly/plan caps carry an explicit reset window.
            # They hard-cool DIRECTLY (no corroboration gate) until the stated
            # reset - never shortened by MaxRetryAfterMinutes. An unparseable or
            # already-past reset fails closed with a conservative fallback + warning.
            $isWeeklyCap = ($swapClass.error_class -eq 'quota.weekly-cap')
            $weeklyResetAt = $null
            $weeklyResetIso = $null
            $weeklyUntil = $null
            if ($isWeeklyCap) {
                $weeklyCapsDetected++
                $weeklyResetAt = Get-WeeklyCapReset -ErrMessage ([string]$err.message)
                if ($weeklyResetAt) { $weeklyResetIso = (Iso $weeklyResetAt) }
                if ($weeklyResetAt -and $weeklyResetAt -gt $utc) {
                    $weeklyUntil = $weeklyResetAt
                    $notes.Add("weekly-cap detected for ${modelKey}; cooled off until stated reset $weeklyResetIso (T1148/#1248)")
                } else {
                    $weeklyUntil = $utc.AddMinutes($WeeklyCapFallbackMinutes)
                    if ($weeklyResetAt) {
                        $notes.Add("weekly-cap reset in the past for ${modelKey} ($weeklyResetIso); conservative ${WeeklyCapFallbackMinutes}-minute cooldown recorded (T1148/#1248)")
                    } else {
                        $notes.Add("weekly-cap reset unparseable for ${modelKey}; conservative ${WeeklyCapFallbackMinutes}-minute cooldown recorded (T1148/#1248)")
                    }
                }
            }
            if ($isWeeklyCap) {
                $null = Add-Cooldown -ModelId $modelKey -RetryAfterMs 0 -Source "session:$sid" -Status $statusVal -Sessions $corrSessions.ToArray() -Corroborated $true -CoolUntil $weeklyUntil -WeeklyResetAt $weeklyResetIso
            } elseif ($corrSessions.Count -ge $CorroborateSessions) {
                $cooled = Add-Cooldown -ModelId $modelKey -RetryAfterMs $retryMs -Source "session:$sid" -Status $statusVal -Sessions $corrSessions.ToArray() -Corroborated $true -RetryClamped $retryClamped
                if ($cooled) { $notes.Add("$($swapClass.error_class) corroborated for $modelKey ($($corrSessions.Count) sessions >= $CorroborateSessions); hard cooldown recorded (T1104)") }
            } else {
                Add-SoftBackoff -ModelId $modelKey -RetryAfterMs $retryMs -Source "session:$sid" -Sessions $corrSessions.ToArray() -RetryClamped $retryClamped -Reason "single-session $($swapClass.error_class) not corroborated ($($corrSessions.Count)/$CorroborateSessions sessions); soft backoff only (T1104)" | Out-Null
                $notes.Add("$($swapClass.error_class) for $modelKey not corroborated ($($corrSessions.Count)/$CorroborateSessions sessions); soft backoff only (T1104)")
            }
            $rateLimitsDetected++
            $rateLimitEvents.Add([ordered]@{
                session = $sid
                model = $modelKey
                message_id = (Get-MessageId $msg)
                at = (Iso $evtUtc)
                retry_after_ms = $(if ($rawRetryMs -gt 0) { [long][Math]::Round($rawRetryMs) } else { $null })
                retry_after_clamped = $retryClamped
                error_class = $swapClass.error_class
                reason = $swapClass.reason
                weekly_reset_at = $weeklyResetIso
            })
        }
    }
}

# --- persist state (atomic temp+rename; only active entries retained) ---
$activeNow = @{}
$modelsOut = [ordered]@{}
foreach ($k in ($models.Keys | Sort-Object)) {
    $u = ConvertTo-UtcOrNull $models[$k].cool_off_until
    if ($u -and $u -gt $utc) {
        $activeNow[$k] = $u
        $modelsOut[$k] = $models[$k]
    }
}

$cooledThis = @()
foreach ($k in ($newCooledKeys | Select-Object -Unique | Sort-Object)) {
    if ($modelsOut.Contains($k)) {
        $cooledThis += [ordered]@{
            model = $k
            cool_off_until = $modelsOut[$k].cool_off_until
            source = $modelsOut[$k].source
            retry_after_ms = $modelsOut[$k].retry_after_ms
        }
    }
}

$softOut = [ordered]@{}
foreach ($k in ($softBackoffs.Keys | Sort-Object)) {
    if ($modelsOut.Contains($k)) { continue }
    $su = ConvertTo-UtcOrNull $softBackoffs[$k].soft_backoff_until
    if ($su -and $su -gt $utc) { $softOut[$k] = $softBackoffs[$k] }
}
$sessionEventsOut = [ordered]@{}
foreach ($k in ($sessionEvents.Keys | Sort-Object)) {
    $map = [ordered]@{}
    foreach ($sk in ($sessionEvents[$k].Keys | Sort-Object)) {
        $tv = ConvertTo-UtcOrNull $sessionEvents[$k][$sk]
        if ($sk -and $tv -and $tv -ge $lookbackStart) { $map[$sk] = (Iso $tv) }
    }
    if ($map.Count -gt 0) { $sessionEventsOut[$k] = $map }
}

$softThis = @()
foreach ($k in ($newSoftKeys | Select-Object -Unique | Sort-Object)) {
    if ($softOut.Contains($k)) {
        $softThis += [ordered]@{
            model = $k
            soft_backoff_until = $softOut[$k].soft_backoff_until
            source = $softOut[$k].source
            reason = $softOut[$k].reason
            session_count = $softOut[$k].session_count
            retry_after_ms = $softOut[$k].retry_after_ms
            retry_after_clamped = $softOut[$k].retry_after_clamped
            blocks_selection = $(if ($softOut[$k].Contains('blocks_selection')) { [bool]$softOut[$k].blocks_selection } else { $true })
        }
    }
}

$stateObj = [ordered]@{
    schema_version = '1.0'
    updated_at = $checkedAt
    last_check = [ordered]@{
        checked_at = $checkedAt
        lookback_minutes = $LookbackMinutes
        timeout_minutes = $TimeoutMinutes
        corroborate_sessions = $CorroborateSessions
        max_retry_after_minutes = $MaxRetryAfterMinutes
        soft_backoff_minutes = $SoftBackoffMinutes
        sessions_scanned = $sessionsScanned
        rate_limits_detected = $rateLimitsDetected
        weekly_caps_detected = $weeklyCapsDetected
        quota_exhaustions_detected = $quotaExhaustionsDetected
        weekly_cap_fallback_minutes = $WeeklyCapFallbackMinutes
        timeouts_detected = $timeoutsDetected
        stalled_sessions = $stalledSessions.ToArray()
        cooled_this_check = $cooledThis
        soft_backoffs_this_check = $softThis
    }
    models = $modelsOut
    soft_backoffs = $softOut
    session_events = $sessionEventsOut
}
try {
    $stateDir = Split-Path -Parent $CooldownStatePath
    if ($stateDir -and -not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Force -Path $stateDir | Out-Null }
    $stateJson = $stateObj | ConvertTo-Json -Depth 20
    $tmp = "$CooldownStatePath.tmp-$PID"
    [System.IO.File]::WriteAllText($tmp, $stateJson, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $CooldownStatePath -Force
} catch {
    $notes.Add("could not persist cooldown state: $($_.Exception.Message)")
}

# T1200 (#1129): record detected daily free-quota exhaustions in the SAME
# cooldown state via the canonical helper (helper owns exit-code contract, the
# state merge, and the atomic write; other models/top-level fields are kept).
$quotaExhaustionRecords = @()
foreach ($qe in $quotaExhaustionEvents) {
    $recOk = $false
    $recDetail = $null
    if (Test-Path -LiteralPath $RecordExhaustionScript -PathType Leaf) {
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $recOut = & $RecordExhaustionScript -Text $qe.message -Model $qe.model -StatePath $CooldownStatePath 2>&1 | Out-String
            if ($LASTEXITCODE -eq 0) { $recOk = $true }
            else { $recDetail = "exit=$LASTEXITCODE $($recOut.Trim())" }
        } catch {
            $recDetail = $_.Exception.Message
        } finally {
            $ErrorActionPreference = $prevEap
        }
    } else {
        $recDetail = "recorder not found: $RecordExhaustionScript"
    }
    if (-not $recOk) { $notes.Add("quota exhaustion not recorded for $($qe.model): $recDetail") }
    $quotaExhaustionRecords += [ordered]@{
        session = $qe.session
        model = $qe.model
        message_id = $qe.message_id
        at = $qe.at
        recorded = $recOk
        error = $recDetail
    }
}

# --- next-priority preview (selector, read-only: no rotation advance, no probe) ---
$nextSelection = $null
if (-not $NoNextSelection) {
    if (Test-Path -LiteralPath $SelectScript) {
        $selParams = @{ Depth = 1; CooldownStatePath = $CooldownStatePath; NoRotationAdvance = $true; SkipLocalProbe = $true }
        if ($Now) { $selParams['Now'] = $Now }
        if ($RegistryDir) { $selParams['RegistryDir'] = $RegistryDir }
        if ($RotationStatePath) { $selParams['RotationStatePath'] = $RotationStatePath }
        if ($HostProfilePath) { $selParams['HostProfilePath'] = $HostProfilePath }
        if ($ExcludeLocalModels) { $selParams['ExcludeLocalModels'] = $true }
        try {
            $selRaw = & $SelectScript @selParams 2>&1 | Out-String
            $selObj = $selRaw | ConvertFrom-Json
            $nextSelection = [ordered]@{
                depth = $selObj.depth
                selected_model = $selObj.selected_model
                fallback_chain = @($selObj.fallback_chain)
                tier = $selObj.tier
            }
        } catch {
            $nextSelection = [ordered]@{ error = "$($_.Exception.Message)" }
        }
    } else {
        $nextSelection = [ordered]@{ error = "selector not found: $SelectScript" }
    }
}

$activeList = @()
foreach ($k in ($activeNow.Keys | Sort-Object)) {
    $activeList += [ordered]@{
        model = $k
        rate_limited_at = $modelsOut[$k].rate_limited_at
        cool_off_until = $modelsOut[$k].cool_off_until
        source = $modelsOut[$k].source
    }
}
$softList = @()
foreach ($k in ($softOut.Keys | Sort-Object)) {
    $softList += [ordered]@{
        model = $k
        rate_limited_at = $softOut[$k].rate_limited_at
        soft_backoff_until = $softOut[$k].soft_backoff_until
        source = $softOut[$k].source
        session_count = $softOut[$k].session_count
        reason = $softOut[$k].reason
        blocks_selection = $(if ($softOut[$k].Contains('blocks_selection')) { [bool]$softOut[$k].blocks_selection } else { $true })
    }
}

# --- resume directives (D-224 / issue #342): read-only handoff, never a session write ---
# One directive per session with a detected rate-limit event. The directive only
# describes the resume; the orchestrator performs it (subagent tool, sessionID +
# next_model). Idempotency: retry_key = sessionID|next_model; a session already
# running, completed, or with that key recorded in the dispatch ledger is
# suppressed (never emitted twice).
$dispatchLedger = $null
if ($DispatchLedgerPath) {
    try {
        if (Test-Path -LiteralPath $DispatchLedgerPath) {
            $ledgerRaw = [System.IO.File]::ReadAllText($DispatchLedgerPath)
            if (-not [string]::IsNullOrWhiteSpace($ledgerRaw)) { $dispatchLedger = $ledgerRaw | ConvertFrom-Json }
        }
    } catch {
        $dispatchLedger = $null
        $notes.Add("dispatch ledger unreadable; directives fall back to the selector preview ($DispatchLedgerPath)")
    }
}
function Get-LedgerSession {
    param($Ledger, [string]$Sid)
    if (-not $Ledger -or -not $Ledger.sessions) { return $null }
    $prop = $Ledger.sessions.PSObject.Properties[$Sid]
    if ($prop) { return $prop.Value }
    return $null
}
function Get-TaskLabel {
    param([string]$Text)
    if (-not $Text) { return $null }
    $m = [regex]::Match($Text, '\bT\d{2,4}\b|#\d+')
    if ($m.Success) { return $m.Value }
    return $null
}

$resumeDirectives = New-Object System.Collections.Generic.List[object]
$suppressedDirectives = New-Object System.Collections.Generic.List[object]
$swapAudit = New-Object System.Collections.Generic.List[object]
$eventsBySession = @{}
foreach ($ev in $rateLimitEvents) {
    if (-not $eventsBySession.ContainsKey($ev.session)) { $eventsBySession[$ev.session] = New-Object System.Collections.Generic.List[object] }
    $eventsBySession[$ev.session].Add($ev)
}
foreach ($sid in ($eventsBySession.Keys | Sort-Object)) {
    $evts = $eventsBySession[$sid]
    $latest = $evts[0]
    foreach ($ev in $evts) { if ([string]$ev.at -ge [string]$latest.at) { $latest = $ev } }
    $sessObj = $sessionById[$sid]
    $ledgerEntry = Get-LedgerSession $dispatchLedger $sid

    # models already tried for this session: this session's 429 models, every
    # model this session cooled off, and the ledger's attempted list
    $attempted = New-Object System.Collections.Generic.List[string]
    foreach ($ev in $evts) { if ($ev.model -and -not ($attempted -contains [string]$ev.model)) { $attempted.Add([string]$ev.model) } }
    foreach ($k in $modelsOut.Keys) {
        if ([string]$modelsOut[$k].source -eq "session:$sid" -and -not ($attempted -contains $k)) { $attempted.Add($k) }
    }
    if ($ledgerEntry -and $ledgerEntry.attempted_models) {
        foreach ($am in @($ledgerEntry.attempted_models)) {
            $amId = [string]$am
            if ($amId -and -not ($attempted -contains $amId)) { $attempted.Add($amId) }
        }
    }

    # ordered chain: the dispatch's recorded fallback_chain when the ledger has
    # it, otherwise the existing selector preview (same logic, no new chain)
    $chain = New-Object System.Collections.Generic.List[string]
    $chainSource = 'unavailable'
    if ($ledgerEntry -and $ledgerEntry.fallback_chain) {
        foreach ($cm in @($ledgerEntry.fallback_chain)) {
            $cmId = [string]$cm
            if ($cmId -and -not ($chain -contains $cmId)) { $chain.Add($cmId) }
        }
        if ($chain.Count -gt 0) { $chainSource = 'dispatch-ledger' }
    }
    if ($chainSource -eq 'unavailable' -and $nextSelection -and -not $nextSelection.error -and $nextSelection.fallback_chain) {
        foreach ($cm in @($nextSelection.fallback_chain)) {
            $cmId = [string]$cm
            if ($cmId -and -not ($chain -contains $cmId)) { $chain.Add($cmId) }
        }
        if ($chain.Count -gt 0) { $chainSource = 'selector' }
    }

    $remaining = New-Object System.Collections.Generic.List[string]
    foreach ($cm in $chain) {
        if ($attempted -contains $cm) { continue }      # never retry a failed/attempted model
        if ($activeNow.ContainsKey($cm)) { continue }   # never repeat a cooled model
        if (-not ($remaining -contains $cm)) { $remaining.Add($cm) }
    }
    $nextModel = $null
    if ($remaining.Count -gt 0) { $nextModel = $remaining[0] }
    $chainExhausted = ($chainSource -ne 'unavailable' -and $remaining.Count -eq 0)
    $escalate = ($chainExhausted -or -not $nextModel)
    $retryKey = "$sid|exhausted"
    if ($nextModel) { $retryKey = "$sid|$nextModel" }

    # D-224: in-session resume is the default; spawn-fallback only when the
    # ledger says the child cannot be resumed (gone/compacted/different parent)
    $resumable = $true
    $ledgerStatus = ''
    if ($ledgerEntry) {
        $ledgerStatus = [string]$ledgerEntry.status
        if ($ledgerEntry.PSObject.Properties['resumable'] -and $ledgerEntry.resumable -eq $false) { $resumable = $false }
        if (@('gone', 'compacted', 'unresumable') -contains $ledgerStatus) { $resumable = $false }
    }
    $mode = 'resume-in-session'
    if (-not $resumable) { $mode = 'spawn-fallback' }

    $suppress = $null
    if ($activeIds -contains $sid) { $suppress = 'session-running' }
    elseif (@('completed', 'done') -contains $ledgerStatus) { $suppress = 'session-completed' }
    elseif ($ledgerStatus -eq 'running') { $suppress = 'session-running' }
    elseif ($ledgerEntry -and $ledgerEntry.retry_keys -and (@($ledgerEntry.retry_keys) -contains $retryKey)) { $suppress = 'retry-recorded' }
    # D-224 (#1064): running is only "progressing" when the child's latest
    # message is NOT a swap-eligible provider error. A stuck time_busy child
    # emits the directive so the orchestrator can resume it in-session.
    $stuckEntry = $null
    if ($stuckBySession.ContainsKey($sid)) { $stuckEntry = $stuckBySession[$sid] }
    $isStuck = ($null -ne $stuckEntry)
    if ($suppress -eq 'session-running' -and $isStuck) { $suppress = $null }

    # brief reference: ledger path/text wins; else the session's first user message
    $brief = [ordered]@{ source = 'unavailable'; message_id = $null; path = $null; text = $null }
    if ($ledgerEntry -and $ledgerEntry.brief) {
        $brief.source = 'dispatch-ledger'; $brief.path = [string]$ledgerEntry.brief
    } elseif ($ledgerEntry -and $ledgerEntry.brief_text) {
        $brief.source = 'dispatch-ledger'; $brief.text = [string]$ledgerEntry.brief_text
    } elseif ($briefBySession.ContainsKey($sid)) {
        $brief.source = 'session-message'
        $brief.message_id = $briefBySession[$sid].message_id
        $brief.text = $briefBySession[$sid].text
    }

    $task = $null
    if ($ledgerEntry -and $ledgerEntry.task) { $task = [string]$ledgerEntry.task }
    if (-not $task -and $sessObj -and $sessObj.title) { $task = Get-TaskLabel ([string]$sessObj.title) }
    if (-not $task -and $brief.text) { $task = Get-TaskLabel ([string]$brief.text) }

    $agentName = $null
    $parentId = $null
    if ($sessObj) { $agentName = [string]$sessObj.agent; $parentId = [string]$sessObj.parentID }

    $errorClass = [string]$latest.error_class
    $reasonText = [string]$latest.reason
    if (-not $errorClass -and $stuckEntry) { $errorClass = [string]$stuckEntry.error_class }
    if (-not $reasonText -and $stuckEntry) { $reasonText = [string]$stuckEntry.reason }

    $directive = [ordered]@{
        sessionID = $sid
        task = $task
        agent = $agentName
        parentID = $parentId
        failed_model = [string]$latest.model
        failed_message_id = [string]$latest.message_id
        rate_limited_at = [string]$latest.at
        error_class = $errorClass
        reason = $reasonText
        stuck = [bool]$isStuck
        mode = $mode
        next_model = $nextModel
        next_selection = [ordered]@{
            depth = $null
            selected_model = $nextModel
            fallback_chain = @($remaining)
        }
        chain_source = $chainSource
        chain_remaining = @($remaining)
        chain_exhausted = [bool]$chainExhausted
        escalate = [bool]$escalate
        retry_key = $retryKey
        brief = $brief
        suppressed = $false
        suppression_reason = $null
    }
    if ($nextSelection) { $directive.next_selection.depth = $nextSelection.depth }
    if ($suppress) {
        $directive.suppressed = $true
        $directive.suppression_reason = $suppress
        $suppressedDirectives.Add($directive)
    } else {
        $resumeDirectives.Add($directive)
        # D-224 (#1064): audit-log each emitted swap (model, reason, timestamp).
        $swapAudit.Add([ordered]@{
            timestamp = $checkedAt
            sessionID = $sid
            task = $task
            failed_model = [string]$latest.model
            next_model = $nextModel
            error_class = $errorClass
            reason = $reasonText
            retry_key = $retryKey
        })
    }
}

$result = [ordered]@{
    checked_at = $checkedAt
    cooldown_state_path_guard = $cooldownPathGuard
    cooldown_minutes = $CooldownMinutes
    lookback_minutes = $LookbackMinutes
    timeout_minutes = $TimeoutMinutes
    sessions_scanned = $sessionsScanned
    scanned_sessions = @($scannedIds)
    rate_limits_detected = $rateLimitsDetected
    weekly_caps_detected = $weeklyCapsDetected
    quota_exhaustions_detected = $quotaExhaustionsDetected
    quota_exhaustion_events = $quotaExhaustionEvents.ToArray()
    quota_exhaustion_records = @($quotaExhaustionRecords)
    weekly_cap_fallback_minutes = $WeeklyCapFallbackMinutes
    timeouts_detected = $timeoutsDetected
    stalled_sessions = $stalledSessions.ToArray()
    cooled_this_check = $cooledThis
    soft_backoffs_this_check = $softThis
    active_cooldowns = $activeList
    active_soft_backoffs = $softList
    corroborate_sessions = $CorroborateSessions
    max_retry_after_minutes = $MaxRetryAfterMinutes
    soft_backoff_minutes = $SoftBackoffMinutes
    next_selection = $nextSelection
    resume_directives = $resumeDirectives.ToArray()
    suppressed_resume_directives = $suppressedDirectives.ToArray()
    swap_audit = $swapAudit.ToArray()
    notes = @($loadWarnings) + @($notes)
}
$json = $result | ConvertTo-Json -Depth 20
Write-Output $json
if ($RecordPath) {
    try {
        $rdir = Split-Path -Parent $RecordPath
        if ($rdir -and -not (Test-Path -LiteralPath $rdir)) { New-Item -ItemType Directory -Force -Path $rdir | Out-Null }
        Add-Content -LiteralPath $RecordPath -Value ($json -replace "`r?`n", ' ')
    } catch { }
}
exit 0
