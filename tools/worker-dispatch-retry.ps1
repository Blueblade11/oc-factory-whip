<#
.SYNOPSIS
    Transport-failure recovery for worker dispatch (T332 / #400, Q2 recommendation
    #2 from T330/#398): classify dispatch failures, record provider transport
    failures for the health/circuit state, re-select a healthy model excluding the
    failed provider, and re-queue affected Ready/AwaitingVerification tasks with
    bounded exponential backoff.

.DESCRIPTION
    Invoked by the orchestrator dispatch loop and/or the 10-minute scheduled
    check. Inputs are failure texts/JSON/files, OpenCode session_message-shaped
    fixtures (or live API when no fixtures are supplied), and the target project's
    harness board (<harnessDir>/tasks.json + journal.jsonl).

    Classification (first matching authoritative signal wins):
      provider.rate-limit : HTTP 429 / provider.rate-limit / rate limit / quota
                            -> existing model-level cooldown path ONLY; this tool
                               never writes a provider circuit or double-cools.
      client.abort        : abort / cancel / ECONNABORTED / ERR_CANCELED
                            -> no circuit, no re-queue (caller cancelled).
      provider.transport  : ECONNREFUSED / ENOTFOUND / EAI_AGAIN / ECONNRESET /
                            EPIPE / EHOSTUNREACH / ENETUNREACH / fetch failed /
                            socket hang up / getaddrinfo / HTTP 5xx
                            -> health/circuit failure record, re-selection
                               excluding the failed provider, bounded re-queue.
      unknown             : anything else -> no mutation (escalate if persistent).

    On provider.transport:
      1. Atomically record the failure in the health/circuit state
         (default orchestration/state/worker-model-health.json, companion T331/#399)
         as additive fields under providers.<provider>; >=2 consecutive
         connection-level failures within 5 minutes open the provider circuit.
      2. Re-run tools/worker-model-select.ps1 twice (read-only previews:
         -NoRotationAdvance -SkipLocalProbe): first to enumerate the chain, then
         with -ExcludeModel for every candidate of the failed provider.
      3. Re-queue ONLY harness tasks in state Ready or AwaitingVerification into
         a bounded retry queue (default <harnessDir>/dispatch-retry-queue.json)
         with backoff 30s / 2m / 5m / 10m / 15m (cap 15m), default max 5 retries.
         Already-running tasks (Assigned / InProgress) and active OpenCode
         sessions are never duplicated; a repeated failure fingerprint while a
         queue entry exists is idempotent (no duplicate task ID).
      4. Emit one journal-only 'event' line to <harnessDir>/journal.jsonl
         (schema compatible with harness.ps1 journal-derived rebuild) and one
         JSON evidence file in the evidence dir.

    HARD SAFETY RULES: never kill/restart OpenCode sessions or inference
    processes; never call Basalt-Ada :8080 or /v1/load; never modify tasks.json;
    never write anything in -DryRun / -Diagnose mode.

    Outputs a JSON summary on stdout. Exit 0 on success (including when no
    transport failure was found), exit 2 when the harness lock cannot be acquired
    or state is unwritable (fail closed, no partial writes).
#>
[CmdletBinding()]
param(
    [string]$HarnessDir = $null,               # target project .harness dir (tasks.json + journal.jsonl)
    [string]$Now = $null,                      # ISO-8601 UTC override (tests)
    [switch]$DryRun,                           # read-only rehearsal: zero file writes
    [switch]$Diagnose,                         # alias for -DryRun (read-only diagnostic)
    [string[]]$FailureText = @(),              # raw failure text(s) to classify
    [string]$ErrorJson = $null,                # structured error JSON (OpenCode session_message.error / retry.error)
    [string]$ErrorFile = $null,                # file containing raw text or JSON error
    [string[]]$Task = @(),                     # explicit task id(s) to re-queue
    [string]$SessionID = $null,                # originating OpenCode session id
    [string]$FailedProvider = $null,           # explicit provider id (e.g. llama-local)
    [string]$FailedModel = $null,              # explicit provider/model id
    [string]$ActiveSessionId = $null,          # session known to be running (suppresses re-queue)

    # OpenCode session_message-shaped inputs (hermetic fixtures for tests)
    [string]$SessionsFixturePath = $null,
    [string]$ActiveFixturePath = $null,
    [string]$MessagesFixtureDir = $null,
    [string]$OpenCodeBin = $null,
    [int]$LookbackMinutes = 15,
    [switch]$ScanSessions,                     # opt in to live OpenCode /api/session scan (fixtures always scan)
    [switch]$ScanJournal,                      # also classify transport failures in <harnessDir>/journal.jsonl

    [string]$RetryStatePath = $null,
    [string]$HealthStatePath = $null,
    [string]$EvidenceDir = $null,
    [string]$RecordPath = $null,               # optional JSONL audit sink
    [string]$SelectScript = $null,
    [string]$RegistryDir = $null,
    [string]$CooldownStatePath = $null,
    [string]$RotationStatePath = $null,
    [string]$DuplicateGuardStatePath = $null,
    [string]$DuplicateGuardScriptPath = $null,
    [string]$DuplicateGuardGateVerdictFixture = $null,
    [int]$Depth = 1,
    [int]$MaxRetries = 5,
    [switch]$ExcludeLocalModels
)

$ErrorActionPreference = 'Stop'

function Get-UtcNow {
    if ($Now) {
        return [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    }
    return [DateTime]::UtcNow
}
function Iso([DateTime]$d) { $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
function IsoPrecise([DateTime]$d) { $d.ToUniversalTime().ToString('o') }
function ConvertTo-UtcOrNull {
    param($Value)
    if ($null -eq $Value) { return $null }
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
function Sanitize-Text {
    param([string]$Text)
    if (-not $Text) { return '' }
    $s = [string]$Text
    $s = [regex]::Replace($s, '(?i)(bearer\s+)\S+', '$1[REDACTED]')
    $s = [regex]::Replace($s, '(?i)([a-z][a-z0-9+.-]*://)[^\s/@]+:[^\s/@]+@', '$1[REDACTED]@')
    $s = [regex]::Replace($s, '(?i)((?:api[_-]?key|token|authorization|password)\s*[=:]\s*)\S+', '$1[REDACTED]')
    $s = $s -replace "`r?`n", ' '
    if ($s.Length -gt 600) { $s = $s.Substring(0, 600) + '...' }
    return $s
}
function Sha-Short {
    param([string]$Text)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').Substring(0, 12).ToLowerInvariant() }
    finally { $sha.Dispose() }
}

$repoRoot = Split-Path -Parent $PSScriptRoot
$utc = Get-UtcNow
$checkedAt = Iso $utc
$readOnly = [bool]($DryRun -or $Diagnose)
if ($MaxRetries -lt 1) { $MaxRetries = 1 }
if ($MaxRetries -gt 10) { $MaxRetries = 10 }
if ($LookbackMinutes -lt 1) { $LookbackMinutes = 1 }
if (-not $HealthStatePath) { $HealthStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-health.json' }
if (-not $RetryStatePath) {
    if ($HarnessDir) { $RetryStatePath = Join-Path $HarnessDir 'dispatch-retry-queue.json' }
    else { $RetryStatePath = Join-Path $repoRoot 'orchestration\state\worker-dispatch-retry.json' }
}
if (-not $EvidenceDir) { $EvidenceDir = Join-Path (Split-Path -Parent $RetryStatePath) 'dispatch-retry-evidence' }
if (-not $SelectScript) { $SelectScript = Join-Path $PSScriptRoot 'worker-model-select.ps1' }
if (-not $RegistryDir) { $RegistryDir = Join-Path $repoRoot 'docs\registries\worker-models' }
if (-not $CooldownStatePath) { $CooldownStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-cooldown.json' }
if (-not $RotationStatePath) { $RotationStatePath = Join-Path $repoRoot 'orchestration\state\worker-model-rotation.json' }
$journalPath = if ($HarnessDir) { Join-Path $HarnessDir 'journal.jsonl' } else { $null }
$tasksPath = if ($HarnessDir) { Join-Path $HarnessDir 'tasks.json' } else { $null }

$notes = New-Object System.Collections.Generic.List[string]
$actionLog = New-Object System.Collections.Generic.List[object]

# ------------------------------------------------------------------ serialization
$script:LockStream = $null
function Enter-StateLock {
    # Timeout must comfortably exceed the slowest lock holder's critical section:
    # the holder runs selector + duplicate-guard + agent-budget child processes
    # while holding state.lock (seconds on a loaded CI runner). A short timeout
    # made a concurrent contender give up and drop its enqueue (T1171).
    param([string]$LockPath, [int]$TimeoutSec = 120)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        try {
            $dir = Split-Path -Parent $LockPath
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            $script:LockStream = [System.IO.File]::Open($LockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None)
            return $true
        } catch {
            if ((Get-Date) -ge $deadline) { return $false }
            Start-Sleep -Milliseconds 100
        }
    }
}
function Exit-StateLock {
    if ($script:LockStream) {
        try { $script:LockStream.Dispose() } catch { }
        $script:LockStream = $null
    }
}
function Write-JsonAtomic {
    param([string]$Path, $Object)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $json = $Object | ConvertTo-Json -Depth 25
    $tmp = "$Path.tmp-$PID"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    try { Move-Item -LiteralPath $tmp -Destination $Path -Force }
    catch {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        throw
    }
}
function ConvertTo-Mutable {
    param($Value)
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($p in $Value.PSObject.Properties) { $h[$p.Name] = ConvertTo-Mutable $p.Value }
        return $h
    }
    if ($Value -is [System.Collections.IDictionary]) {
        $h = [ordered]@{}
        foreach ($k in $Value.Keys) { $h[[string]$k] = ConvertTo-Mutable $Value[$k] }
        return $h
    }
    if ($Value -is [System.Array]) {
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in $Value) { $list.Add((ConvertTo-Mutable $item)) }
        return $list.ToArray()
    }
    return $Value
}
function Read-JsonOrNull {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch {
        $notes.Add("unreadable JSON ($Path): $($_.Exception.Message)")
        return $null
    }
}

# ------------------------------------------------------------------ classification
function Classify-Failure {
    param($Err)
    $status = ''
    $type = ''
    $message = ''
    $provider = ''
    $model = ''
    if ($Err -is [string]) {
        $message = [string]$Err
    } elseif ($null -ne $Err) {
        $status = [string](Get-AnyField $Err 'status')
        $type = [string](Get-AnyField $Err 'type')
        $name = [string](Get-AnyField $Err 'name')
        $code = [string](Get-AnyField $Err 'code')
        $message = [string](Get-AnyField $Err 'message')
        $provider = [string](Get-AnyField $Err 'providerID')
        if (-not $provider) { $provider = [string](Get-AnyField $Err 'provider') }
        $model = [string](Get-AnyField $Err 'model')
        if (-not $type) { $type = $name }
        if (-not $type) { $type = $code }
        if ($Err.error) {
            $inner = Classify-Failure $Err.error
            if (-not $status) { $status = $inner.status }
            if (-not $type) { $type = $inner.type }
            if (-not $message) { $message = $inner.message }
            if (-not $provider) { $provider = $inner.provider }
            if (-not $model) { $model = $inner.model }
        }
    }
    $corpus = "$status $type $message"
    $classification = 'unknown'
    $reason = 'no transport/rate-limit/abort signal'
    if ($status -eq '429' -or $type -match 'rate.?limit' -or $corpus -match '(?i)\b429\b|rate.?limit|too many requests|quota exceeded|usage limit') {
        $classification = 'provider.rate-limit'
        $reason = 'HTTP 429 / quota signal (existing cooldown path; no provider circuit)'
        try {
            . (Join-Path $PSScriptRoot 'worker-429-detect.ps1')
            if (Test-Worker429Response -Response $Err -Body $corpus) {
                $m = [string](Get-AnyField $Err 'model')
                Record-Worker429Event -TaskId '' -SessionId '' -Model $m -Worktree '' -Source 'worker-dispatch-retry' | Out-Null
                # Sanctioned swap-model path (D-224): rotate away from the failing model.
                try {
                    $selectorPath = if ($env:WORKER_SWAP_SELECTOR) { $env:WORKER_SWAP_SELECTOR } else { Join-Path $PSScriptRoot 'worker-model-select.ps1' }
                    $selArgs = @('-ExcludeModel', $m)
                    if ($env:WORKER_ROTATION_STATE_PATH) { $selArgs += @('-RotationStatePath', $env:WORKER_ROTATION_STATE_PATH) }
                    $selOut = & $selectorPath @selArgs 2>&1
                    $rotated = $null
                    try {
                        $parsed = ($selOut | Out-String) | ConvertFrom-Json
                        if ($parsed.selected_model) { $rotated = [string]$parsed.selected_model }
                    } catch { }
                    if (-not $rotated) { $rotated = ($selOut | Out-String).Trim() }
                    Record-Worker429Event -TaskId '' -SessionId '' -Model $rotated -Worktree '' -Source 'swap-model' | Out-Null
                } catch { }
            }
        } catch { }
    } elseif ($corpus -match '(?i)aborterror|client.?abort|request.?aborted|\bcancelled\b|\bcanceled\b|econnaborted|err_canceled|promptaborted|operation was canceled') {
        $classification = 'client.abort'
        $reason = 'client/user cancellation or abort'
    } elseif ($corpus -match '(?i)econnrefused|enotfound|eai_again|econnreset|epipe|ehostunreach|enetunreach|provider\.transport|fetch failed|socket hang up|getaddrinfo|connection refused|bad gateway|service unavailable|gateway timeout|internal server error|upstream connect error|\b5\d{2}\b') {
        $classification = 'provider.transport'
        $reason = 'connection-level / 5xx transport failure'
    }
    return [pscustomobject]@{
        classification = $classification
        reason         = $reason
        status         = $status
        type           = $type
        message        = (Sanitize-Text $message)
        provider       = $provider
        model          = $model
    }
}
function Get-AnyField {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    $v = $Obj.$Name
    if ($null -ne $v) { return $v }
    if ($Obj.info) { return $Obj.info.$Name }
    return $null
}
function Get-MessageText {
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
        $direct = Get-AnyField $Msg 'text'
        if (-not $direct) { $direct = Get-AnyField $Msg 'content' }
        if ($direct -is [string] -and $direct) { $chunks.Add($direct) }
    }
    return ($chunks -join "`n")
}
function Get-TaskIdFromText {
    param([string]$Text)
    if (-not $Text) { return $null }
    $m = [regex]::Match($Text, '\bT\d{2,4}\b')
    if ($m.Success) { return $m.Value }
    return $null
}
function Get-ProviderFromModel {
    param([string]$ModelId)
    if (-not $ModelId) { return $null }
    $parts = $ModelId -split '/', 2
    if ($parts.Count -eq 2 -and $parts[0] -and $parts[1]) { return $parts[0] }
    return $null
}
function Get-BackoffSeconds {
    param([int]$Attempt)
    # 30s / 2m / 5m / 10m / 15m, capped at 15m (900s)
    $schedule = @(30, 120, 300, 600, 900)
    if ($Attempt -lt 1) { $Attempt = 1 }
    $idx = [Math]::Min($Attempt - 1, $schedule.Count - 1)
    return [int][Math]::Min($schedule[$idx], 900)
}

# ------------------------------------------------------------------ selector preview
function Invoke-Selector {
    param([string[]]$Exclude = @())
    if (-not (Test-Path -LiteralPath $SelectScript -PathType Leaf)) {
        $notes.Add("selector not found: $SelectScript")
        return $null
    }
    $p = @{
        Depth              = $Depth
        NoRotationAdvance  = $true
        SkipLocalProbe     = $true
        CooldownStatePath  = $CooldownStatePath
        RotationStatePath  = $RotationStatePath
        RegistryDir        = $RegistryDir
    }
    if ($Now) { $p['Now'] = $Now }
    if ($ExcludeLocalModels) { $p['ExcludeLocalModels'] = $true }
    if ($Exclude -and $Exclude.Count -gt 0) { $p['ExcludeModel'] = @($Exclude) }
    try {
        $raw = & $SelectScript @p 2>&1 | Out-String
        $trim = $raw.Trim()
        $obj = $trim | ConvertFrom-Json
        return [pscustomobject]@{
            selected_model = $obj.selected_model
            fallback_chain = @($obj.fallback_chain)
            tier           = $obj.tier
            reasons        = @($obj.reasons)
            exit_code      = $LASTEXITCODE
        }
    } catch {
        $notes.Add("selector error: $($_.Exception.Message)")
        return $null
    }
}
function Invoke-SelectorExcludingProvider {
    param([string]$Provider, [string]$FailedModelId = $null)
    $preview = Invoke-Selector -Exclude @()
    $exclude = New-Object System.Collections.Generic.List[string]
    if ($preview) {
        foreach ($m in $preview.fallback_chain) {
            $mid = [string]$m
            if ((Get-ProviderFromModel $mid) -eq $Provider) { $exclude.Add($mid) }
        }
    }
    if ($FailedModelId -and -not ($exclude -contains $FailedModelId)) { $exclude.Add($FailedModelId) }
    if ($exclude.Count -eq 0 -and $Provider) { $notes.Add("no candidate of provider '$Provider' in selector chain; excluding failed model only") }
    $reselected = Invoke-Selector -Exclude $exclude.ToArray()
    $providerStillPresent = $false
    if ($reselected) {
        foreach ($m in $reselected.fallback_chain) {
            if ((Get-ProviderFromModel ([string]$m)) -eq $Provider) { $providerStillPresent = $true }
        }
    }
    $selModel = $null
    $selChain = @()
    if ($reselected) { $selModel = $reselected.selected_model; $selChain = @($reselected.fallback_chain) }
    return [pscustomobject]@{
        excluded_models      = @($exclude.ToArray())
        preview              = $preview
        selection            = $reselected
        selected_model       = $selModel
        fallback_chain       = $selChain
        provider_still_present = $providerStillPresent
    }
}

# ------------------------------------------------------------------ health/circuit state
function Add-HealthTransportFailure {
    param([string]$Provider, [string]$FailedModelId, [string]$Message, [string]$AtIso)
    $state = ConvertTo-Mutable (Read-JsonOrNull $HealthStatePath)
    if ($null -eq $state) { $state = [ordered]@{} }
    if (-not $state.Contains('schema_version')) { $state['schema_version'] = '1.0' }
    $state['updated_at'] = $AtIso
    if (-not $state.Contains('providers')) { $state['providers'] = [ordered]@{} }
    if (-not $state['providers']) { $state['providers'] = [ordered]@{} }
    $p = $null
    if ($state['providers'].Contains($Provider) -and $state['providers'][$Provider]) {
        $p = ConvertTo-Mutable $state['providers'][$Provider]
    }
    if ($null -eq $p) { $p = [ordered]@{} }
    $lastAt = ConvertTo-UtcOrNull $(if ($p.Contains('last_transport_failure_at')) { $p['last_transport_failure_at'] } else { $null })
    $nowDt = ConvertTo-UtcOrNull $AtIso
    $consecutive = 0
    if ($lastAt -and $nowDt -and (($nowDt - $lastAt).TotalSeconds -le 300)) {
        $consecutive = [int](Get-FieldOrDefault $p 'consecutive_transport_failures' 0)
    }
    $consecutive++
    $circuitOpen = ($consecutive -ge 2)
    $p['consecutive_transport_failures'] = $consecutive
    $p['last_transport_failure_at'] = $AtIso
    $p['last_failure_model'] = $FailedModelId
    $p['last_error'] = (Sanitize-Text $Message)
    $p['last_error_class'] = 'provider.transport'
    $p['circuit_open'] = [bool]$circuitOpen
    $p['circuit_state'] = if ($circuitOpen) { 'open' } else { 'closed' }
    if ($circuitOpen) { $p['circuit_open_until'] = Iso $nowDt.AddMinutes(5) }
    $p['source'] = 'worker-dispatch-retry'
    $state['providers'][$Provider] = $p
    Write-JsonAtomic -Path $HealthStatePath -Object $state
    return [ordered]@{
        provider = $Provider
        consecutive_transport_failures = $consecutive
        circuit_open = [bool]$circuitOpen
        circuit_state = $p['circuit_state']
        health_state_path = $HealthStatePath
    }
}
function Get-FieldOrDefault {
    param($Map, [string]$Key, $Default)
    if ($Map -and $Map.Contains($Key) -and $null -ne $Map[$Key]) { return $Map[$Key] }
    return $Default
}

# ------------------------------------------------------------------ retry queue state
function Read-RetryQueue {
    $obj = Read-JsonOrNull $RetryStatePath
    $entries = New-Object System.Collections.Generic.List[object]
    if ($obj -and $obj.entries) {
        foreach ($e in @($obj.entries)) { if ($e -and $e.task) { $entries.Add($e) } }
    }
    return $entries
}
function Write-RetryQueue {
    param($Entries)
    $state = [ordered]@{
        schema_version = '1.0'
        updated_at     = $checkedAt
        max_retries    = $MaxRetries
        entries        = @($Entries)
    }
    Write-JsonAtomic -Path $RetryStatePath -Object $state
}
function Read-TaskStates {
    $map = @{}
    if (-not $tasksPath -or -not (Test-Path -LiteralPath $tasksPath -PathType Leaf)) {
        $notes.Add("tasks.json not found; task-state guard skipped ($tasksPath)")
        return $map
    }
    try {
        $obj = [System.IO.File]::ReadAllText($tasksPath) | ConvertFrom-Json
        foreach ($t in @($obj.tasks)) {
            if ($t -and $t.id) { $map[[string]$t.id] = [string]$t.status }
        }
    } catch {
        $notes.Add("tasks.json unreadable; task-state guard fails closed ($tasksPath)")
    }
    return $map
}

# ------------------------------------------------------------------ collect failure events
$failures = New-Object System.Collections.Generic.List[object]
function Add-FailureEvent {
    param($Err, [string]$TaskId = $null, [string]$Session = $null, [string]$AtIso = $null, [string]$Source = 'input')
    $c = Classify-Failure $Err
    $rawKey = "$($c.classification)|$($c.status)|$($c.type)|$($c.message)|$TaskId|$Session|$AtIso"
    $ev = [ordered]@{
        fingerprint   = Sha-Short $rawKey
        classification = $c.classification
        reason        = $c.reason
        status        = $c.status
        type          = $c.type
        message       = $c.message
        provider      = $c.provider
        model         = $c.model
        task          = $TaskId
        session       = $Session
        at            = $(if ($AtIso) { $AtIso } else { $checkedAt })
        source        = $Source
    }
    $failures.Add($ev)
}

$explicitTask = if ($Task.Count -gt 0) { [string]$Task[0] } else { $null }
if ($ErrorJson) {
    try { Add-FailureEvent ($ErrorJson | ConvertFrom-Json) -TaskId $explicitTask -Session $SessionID -Source 'error-json' }
    catch { $notes.Add("ErrorJson unparseable: $($_.Exception.Message)") }
}
if ($ErrorFile) {
    if (Test-Path -LiteralPath $ErrorFile -PathType Leaf) {
        $raw = [System.IO.File]::ReadAllText($ErrorFile)
        $parsed = $null
        try { $parsed = $raw | ConvertFrom-Json } catch { }
        $errPayload = $raw
        if ($null -ne $parsed) { $errPayload = $parsed }
        Add-FailureEvent $errPayload -TaskId $explicitTask -Session $SessionID -Source 'error-file'
    } else { $notes.Add("ErrorFile not found: $ErrorFile") }
}
foreach ($t in $FailureText) {
    $taskFromText = Get-TaskIdFromText $t
    $evTask = $taskFromText
    if (-not $evTask) { $evTask = $explicitTask }
    Add-FailureEvent $t -TaskId $evTask -Session $SessionID -Source 'failure-text'
}

# OpenCode session_message-shaped detection (fixtures or live API, same contract as worker-rate-limit-check)
$activeIds = @()
if ($ActiveSessionId) { $activeIds += $ActiveSessionId }
$fixtureMode = [bool]($SessionsFixturePath -or $ActiveFixturePath -or $MessagesFixtureDir)
function Get-ApiJson {
    param([string]$Path)
    $bin = $OpenCodeBin
    if (-not $bin) {
        $cmd = Get-Command opencode -ErrorAction SilentlyContinue
        if ($cmd) { $bin = $cmd.Source }
        else { $bin = Join-Path (Join-Path $env:USERPROFILE '.opencode') 'bin\opencode.exe' }
    }
    $out = & $bin api get $Path 2>&1 | Out-String
    $trim = $out.Trim()
    if (-not ($trim.StartsWith('{') -or $trim.StartsWith('['))) { throw "opencode api failed for $Path (exit=$LASTEXITCODE)" }
    return ($trim | ConvertFrom-Json)
}
if ($fixtureMode -or $ScanSessions) {
    $sessionsResp = $null
    $activeResp = $null
    try {
        if ($SessionsFixturePath) { $sessionsResp = [System.IO.File]::ReadAllText($SessionsFixturePath) | ConvertFrom-Json }
        else { $sessionsResp = Get-ApiJson '/api/session?limit=100' }
        if ($ActiveFixturePath) { $activeResp = [System.IO.File]::ReadAllText($ActiveFixturePath) | ConvertFrom-Json }
        elseif (-not $fixtureMode) { $activeResp = Get-ApiJson '/api/session/active' }
    } catch {
        if ($SessionsFixturePath -or $MessagesFixtureDir) { throw }
        $notes.Add("OpenCode API unavailable; skipping session scan: $($_.Exception.Message)")
    }
    if ($activeResp -and $activeResp.data) {
        foreach ($p in $activeResp.data.PSObject.Properties) { $activeIds += [string]$p.Name }
    }
    $lookbackStart = $utc.AddMinutes(-1 * $LookbackMinutes)
    $sessionList = New-Object System.Collections.Generic.List[object]
    if ($sessionsResp -and $sessionsResp.data) {
        foreach ($s in @($sessionsResp.data)) { if ($s -and $s.id) { $sessionList.Add($s) } }
    }
    foreach ($s in $sessionList) {
        $sid = [string]$s.id
        if ($fixtureMode -and -not $s.parentID) { continue }   # subagents only (fixtures)
        $updated = $null
        if ($s.time -and $s.time.updated) { $updated = ConvertFrom-EpochMs $s.time.updated }
        $isActive = ($activeIds -contains $sid)
        if (-not ($isActive -or ($updated -and $updated -ge $lookbackStart))) { continue }
        $msgResp = $null
        if ($fixtureMode) {
            if (-not $MessagesFixtureDir) { continue }
            $mf = Join-Path $MessagesFixtureDir "$sid.json"
            if (-not (Test-Path -LiteralPath $mf)) { continue }
            $msgResp = [System.IO.File]::ReadAllText($mf) | ConvertFrom-Json
        } else {
            try { $msgResp = Get-ApiJson "/api/session/$sid/message" }
            catch { $notes.Add("messages not readable for $sid"); continue }
        }
        if (-not $msgResp -or -not $msgResp.data) { continue }
        $firstBrief = $null
        foreach ($msg in @($msgResp.data)) {
            if (-not $msg) { continue }
            if (-not $firstBrief -and (Get-AnyField $msg 'role') -eq 'user') {
                $firstBrief = Get-MessageText $msg
            }
            $err = $null
            $atMs = $null
            if ($msg.retry -and $msg.retry.error) { $err = $msg.retry.error; $atMs = $msg.retry.at }
            elseif ($msg.error) { $err = $msg.error; if ($msg.time -and $msg.time.updated) { $atMs = $msg.time.updated } }
            if (-not $err) { continue }
            $evtUtc = ConvertFrom-EpochMs $atMs
            if (-not $evtUtc) { $evtUtc = $utc }
            if ($evtUtc -lt $lookbackStart) { continue }
            $mid = $null; $pid2 = $null
            if ($msg.model) { $mid = [string]$msg.model.id; $pid2 = [string]$msg.model.providerID }
            $c = Classify-Failure $err
            if ($c.classification -ne 'provider.transport') {
                Add-FailureEvent $err -TaskId $explicitTask -Session $sid -AtIso (Iso $evtUtc) -Source 'session-message'
                continue
            }
            $taskLabel = Get-TaskIdFromText "$firstBrief $($s.title) $(Get-AnyField $err 'message')"
            if (-not $taskLabel -and $Task.Count -gt 0) { $taskLabel = $Task[0] }
            $ev = [ordered]@{
                fingerprint = Sha-Short "$($c.classification)|$($c.status)|$($c.type)|$($c.message)|$taskLabel|$sid|$(Iso $evtUtc)"
                classification = $c.classification
                reason = $c.reason
                status = $c.status
                type = $c.type
                message = $c.message
                provider = $(if ($pid2) { $pid2 } else { $c.provider })
                model = $(if ($mid) { "$pid2/$mid" } else { $c.model })
                task = $taskLabel
                session = $sid
                at = (Iso $evtUtc)
                source = 'session-message'
            }
            $failures.Add($ev)
        }
    }
} else {
    $notes.Add('session scan skipped (pass -ScanSessions or session fixtures)')
}

# Optional harness journal scan for transport failures recorded by dispatch loops
if ($ScanJournal -and $journalPath -and (Test-Path -LiteralPath $journalPath -PathType Leaf)) {
    foreach ($line in @(Get-Content -LiteralPath $journalPath -Encoding UTF8)) {
        if (-not $line.Trim()) { continue }
        $e = $null
        try { $e = $line | ConvertFrom-Json } catch { continue }
        if ($e.cmd -ne 'event') { continue }
        $detail = [string]$e.detail
        if ($detail -notmatch '(?i)econnrefused|enotfound|eai_again|provider\.transport|\b5\d{2}\b') { continue }
        $parsedAt = ConvertTo-UtcOrNull $e.at
        $atIso = if ($parsedAt) { Iso $parsedAt } else { $checkedAt }
        $c = Classify-Failure $detail
        if ($c.classification -ne 'provider.transport') { continue }
        $taskLabel = $(if ($e.task) { [string]$e.task } else { Get-TaskIdFromText $detail })
        $failures.Add([ordered]@{
            fingerprint = Sha-Short "journal|$taskLabel|$atIso|$detail"
            classification = 'provider.transport'
            reason = $c.reason
            status = $c.status
            type = $c.type
            message = (Sanitize-Text $detail)
            provider = $(if ($detail -match '(?i)provider=(\S+)') { $Matches[1] } else { $null })
            model = $(if ($detail -match '(?i)model=([\w.\-/]+)') { $Matches[1] } else { $null })
            task = $taskLabel
            session = $null
            at = $atIso
            source = 'journal'
        })
    }
}

$classificationCounts = [ordered]@{
    'provider.transport'  = @($failures | Where-Object { $_.classification -eq 'provider.transport' }).Count
    'provider.rate-limit' = @($failures | Where-Object { $_.classification -eq 'provider.rate-limit' }).Count
    'client.abort'        = @($failures | Where-Object { $_.classification -eq 'client.abort' }).Count
    'unknown'             = @($failures | Where-Object { $_.classification -eq 'unknown' }).Count
}

# ------------------------------------------------------------------ process transport failures
# D1 (#400): acquire state.lock BEFORE reading tasks.json / the retry queue so
# the entire read-modify-write of the queue + journal is serialized across
# concurrent dispatch-loop / scheduled-check invocations. Dry runs never lock.
$lockPath = if ($HarnessDir) { Join-Path $HarnessDir 'state.lock' } else { Join-Path (Split-Path -Parent $RetryStatePath) 'worker-dispatch-retry.lock' }
$lockAcquired = $false
$transportEvents = @($failures | Where-Object { $_.classification -eq 'provider.transport' })
$transportEvents = @($transportEvents | Sort-Object at -Descending)

if ($transportEvents.Count -gt 0 -and -not $readOnly) {
    $lockAcquired = Enter-StateLock $lockPath
    if (-not $lockAcquired) {
        Write-Output ([ordered]@{
            checked_at = $checkedAt
            dry_run = $false
            error = "could not acquire state lock: $lockPath (no writes performed)"
        } | ConvertTo-Json -Depth 10)
        exit 2
    }
}

try {
    $taskStates = Read-TaskStates
    $queue = Read-RetryQueue
    $seenFingerprints = @{}
    $queueDirty = $false
    foreach ($ev in $transportEvents) {
        $fp = [string]$ev.fingerprint
        if ($seenFingerprints.ContainsKey($fp)) { continue }
        $seenFingerprints[$fp] = $true
        $evModel = [string]$ev.model
        if (-not $evModel -and $FailedModel) { $evModel = $FailedModel }
        $provider = $(if ($FailedProvider) { $FailedProvider } elseif ($ev.provider) { [string]$ev.provider } else { Get-ProviderFromModel $evModel })
        $taskId = $(if ($ev.task) { [string]$ev.task } elseif ($Task.Count -gt 0) { [string]$Task[0] } else { $null })

        $decision = [ordered]@{
            fingerprint = $fp
            classification = 'provider.transport'
            task = $taskId
            provider = $provider
            failed_model = $evModel
            session = $ev.session
            at = $ev.at
            action = 'skipped'
            reason = $null
            retry_key = $null
            backoff_seconds = $null
            next_retry_at = $null
            selected_model = $null
            fallback_chain = @()
            circuit = $null
            evidence = $null
            escalated = $false
            escalation_reason = $null
        }

        if (-not $taskId) {
            $decision.reason = 'no-task-id'
            $notes.Add("transport failure without task id ($($ev.source)); cannot re-queue")
            $actionLog.Add($decision)
            continue
        }
        $state = $(if ($taskStates.ContainsKey($taskId)) { $taskStates[$taskId] } else { $null })
        if ($state -and $state -notin @('Ready', 'AwaitingVerification')) {
            $decision.reason = "task-not-retryable:$state"
            $notes.Add("task $taskId is '$state' (not Ready/AwaitingVerification); no duplicate dispatch")
            $actionLog.Add($decision)
            continue
        }
        if ($ev.session -and ($activeIds -contains $ev.session)) {
            $decision.reason = 'session-running'
            $notes.Add("session $($ev.session) is active; no duplicate dispatch for $taskId")
            $actionLog.Add($decision)
            continue
        }

        # D-224 / T578: deterministic duplicate-dispatch guard at the real
        # re-queue acquisition point - UNCONDITIONAL on every non-read-only
        # dispatch acquisition. -DuplicateGuardStatePath / -DuplicateGuardScriptPath
        # are OVERRIDES for hermetic tests, never an enable switch. Default state
        # path is derived from the active retry/harness state directory so a
        # production-form invocation (no guard params) still has concrete paths.
        $guardScript = if ($DuplicateGuardScriptPath) { $DuplicateGuardScriptPath } else { Join-Path $PSScriptRoot 'duplicate-dispatch-guard.ps1' }
        $guardState = if ($DuplicateGuardStatePath) { $DuplicateGuardStatePath } else { Join-Path (Split-Path -Parent $RetryStatePath) 'dispatch-inflight.json' }
        $guardBudgetState = if ($HarnessDir) { Join-Path (Split-Path -Parent $RetryStatePath) 'agent-budget.json' } else { $null }
        if ($DuplicateGuardStatePath) { $guardBudgetState = Join-Path (Split-Path -Parent $DuplicateGuardStatePath) 'agent-budget.json' }
        if (-not $readOnly) {
            $gArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$guardScript,'-TaskId',$taskId,'-Owner','worker-dispatch-retry','-StatePath',$guardState)
            if ($ev.session) { $gArgs += @('-SessionId',[string]$ev.session) }
            if ($guardBudgetState) { $gArgs += @('-BudgetStatePath',$guardBudgetState) }
            $gateFixture = if ($DuplicateGuardGateVerdictFixture) { $DuplicateGuardGateVerdictFixture } else { $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE }
            if ($gateFixture) { $gArgs += @('-GateVerdictFixture',$gateFixture) }
            # #1279/#1256: Start-Process joins -ArgumentList tokens WITHOUT quoting,
            # so space-bearing tokens (e.g. paths under "...\Opencode Projects\...")
            # split the child's -File/-StatePath args and the guard never starts.
            # Quote them (non-zero guard exits still fail closed below).
            $gArgs = @($gArgs | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
            $psExeGuard = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
            $go = [System.IO.Path]::GetTempFileName()
            $ge = [System.IO.Path]::GetTempFileName()
            try {
                $gProc = Start-Process -FilePath $psExeGuard -ArgumentList $gArgs -Wait -PassThru -NoNewWindow -RedirectStandardOutput $go -RedirectStandardError $ge
            } finally {
                Remove-Item -LiteralPath $go,$ge -Force -ErrorAction SilentlyContinue
            }
            if ($gProc.ExitCode -eq 2) {
                $decision.action = 'duplicate-refused'
                $decision.reason = 'duplicate-in-flight-dispatch'
                $notes.Add("task $taskId duplicate in-flight dispatch refused by D-224 guard; no slot consumed")
                $actionLog.Add($decision)
                continue
            }
            if ($gProc.ExitCode -ne 0) {
                $decision.action = 'guard-error'
                $decision.reason = "duplicate-guard-exit-$($gProc.ExitCode)"
                $notes.Add("task $taskId D-224 guard failed closed (exit $($gProc.ExitCode)); no re-queue")
                $actionLog.Add($decision)
                continue
            }
        }

        $existing = @($queue | Where-Object { $_.task -eq $taskId -and $_.state -eq 'queued' })
        if ($existing.Count -gt 0) {
            $q = $existing[0]
            $decision.action = 'already-queued'
            $decision.reason = 'idempotent-existing-queue-entry'
            $decision.retry_key = $q.retry_key
            $decision.backoff_seconds = $q.backoff_seconds
            $decision.next_retry_at = $q.next_retry_at
            $decision.selected_model = $q.selected_model
            $decision.fallback_chain = @($q.fallback_chain)
            $notes.Add("task $taskId already queued ($($q.retry_key)); no duplicate entry")
            $actionLog.Add($decision)
            continue
        }

        $attempt = 1
        $prior = @($queue | Where-Object { $_.task -eq $taskId })
        if ($prior.Count -gt 0) {
            $attempt = [int](($prior | Measure-Object -Property attempts -Maximum).Maximum) + 1
        }
        if ($attempt -gt $MaxRetries) {
            $decision.action = 'exhausted'
            $decision.reason = "max-retries-exceeded:$MaxRetries"
            $decision.retry_key = "$taskId|exhausted"
            $decision.escalated = $true
            $decision.escalation_reason = 'max-retries-exceeded'
            $notes.Add("task $taskId exhausted $MaxRetries transport retries; escalate to Oscar/owner")
            $actionLog.Add($decision)
            if (-not $readOnly) {
                $entry = [ordered]@{
                    task = $taskId
                    retry_key = $decision.retry_key
                    state = 'exhausted'
                    status_at_failure = $state
                    attempts = ($attempt - 1)
                    failures = ($attempt - 1)
                    next_retry_at = $null
                    backoff_seconds = $null
                    failed_provider = $provider
                    failed_model = $evModel
                    classification = 'provider.transport'
                    selected_model = $null
                    fallback_chain = @()
                    last_error = $ev.message
                    last_failure_fingerprint = $fp
                    escalated = $true
                    created_at = $checkedAt
                    updated_at = $checkedAt
                }
                $queue = @($queue | Where-Object { $_.task -ne $taskId }) + @($entry)
                $queueDirty = $true
            }
            continue
        }

        $backoff = Get-BackoffSeconds $attempt
        $nextRetryAt = Iso $utc.AddSeconds($backoff)
        $selection = Invoke-SelectorExcludingProvider -Provider $provider -FailedModelId $evModel
        $retryKey = "$taskId|$attempt|$provider|$fp"
        $evidenceFile = Join-Path $EvidenceDir ("$taskId-$($fp)-$attempt.json")

        $decision.action = 'requeued'
        $decision.reason = 'provider.transport-retry'
        $decision.retry_key = $retryKey
        $decision.attempt = $attempt
        $decision.backoff_seconds = $backoff
        $decision.next_retry_at = $nextRetryAt
        $decision.selected_model = $selection.selected_model
        $decision.fallback_chain = @($selection.fallback_chain)
        $decision.excluded_models = @($selection.excluded_models)
        $decision.evidence = $evidenceFile
        # Empty / unsafe selector chain (tier none) must be explicitly flagged
        # for owner escalation instead of being enqueued with a null model.
        $escalationReason = $null
        if (-not $selection -or -not $selection.selected_model) { $escalationReason = 'no-healthy-candidate' }
        elseif ($selection.provider_still_present) { $escalationReason = 'failed-provider-not-excluded' }
        $decision.escalated = [bool]$escalationReason
        $decision.escalation_reason = $escalationReason
        if ($escalationReason) {
            $notes.Add("task $taskId queued with escalation ($escalationReason): Oscar/owner review required")
        }

        if (-not $readOnly) {
            $circuit = Add-HealthTransportFailure -Provider $provider -FailedModelId $evModel -Message $ev.message -AtIso $ev.at
            $decision.circuit = $circuit
            $entry = [ordered]@{
                task = $taskId
                retry_key = $retryKey
                state = 'queued'
                status_at_failure = $state
                attempts = $attempt
                failures = $attempt
                next_retry_at = $nextRetryAt
                backoff_seconds = $backoff
                failed_provider = $provider
                failed_model = $evModel
                classification = 'provider.transport'
                selected_model = $selection.selected_model
                fallback_chain = @($selection.fallback_chain)
                excluded_models = @($selection.excluded_models)
                last_error = $ev.message
                last_failure_fingerprint = $fp
                escalated = [bool]$escalationReason
                escalation_reason = $escalationReason
                created_at = $checkedAt
                updated_at = $checkedAt
            }
            $queue = @($queue | Where-Object { $_.task -ne $taskId }) + @($entry)
            $queueDirty = $true

            # Journal-only 'event' line: compatible with harness.ps1 journal-derived rebuild.
            if ($journalPath -and (Test-Path -LiteralPath $journalPath -PathType Leaf)) {
                $detail = "type=dispatch-retry action=requeued classification=provider.transport provider=$provider model=$evModel task=$taskId retry_key=$retryKey attempt=$attempt backoff_seconds=$backoff next_retry_at=$nextRetryAt selected_model=$($selection.selected_model) escalated=$([bool]$escalationReason) evidence=$evidenceFile"
                $jEntry = [ordered]@{
                    at = (IsoPrecise $utc)
                    cmd = 'event'
                    task = $taskId
                    detail = (Sanitize-Text $detail)
                }
                $jLine = $jEntry | ConvertTo-Json -Compress -Depth 5
                $bytes = [System.IO.File]::ReadAllBytes($journalPath)
                $needsNewline = ($bytes.Length -gt 0 -and $bytes[$bytes.Length - 1] -ne 10)
                $prefix = if ($needsNewline) { "`n" } else { '' }
                Add-Content -LiteralPath $journalPath -Value ($prefix + $jLine) -Encoding utf8
            } else {
                $notes.Add('journal.jsonl not present; audit line not appended')
            }
            $evidenceObj = [ordered]@{
                checked_at = $checkedAt
                dry_run = $false
                decision = $decision
                failure = $ev
                selection_excluded_models = @($selection.excluded_models)
                preview_chain = $(if ($selection.preview) { @($selection.preview.fallback_chain) } else { @() })
                notes = @($notes)
            }
            Write-JsonAtomic -Path $evidenceFile -Object $evidenceObj
        } else {
            $decision.planned = $true
            $notes.Add("DRY RUN: no writes for $taskId (planned backoff ${backoff}s, selection=$($selection.selected_model))")
        }
        $actionLog.Add($decision)
    }

    if (-not $readOnly -and $queueDirty) {
        Write-RetryQueue $queue
    }
} finally {
    if ($lockAcquired) { Exit-StateLock }
}

$dueEntries = @()
foreach ($q in $queue) {
    if ([string]$q.state -ne 'queued') { continue }
    $dueAt = ConvertTo-UtcOrNull $q.next_retry_at
    if ($dueAt -and $dueAt -le $utc) {
        $dueEntries += [ordered]@{
            task = $q.task
            retry_key = $q.retry_key
            attempts = $q.attempts
            selected_model = $q.selected_model
            next_retry_at = $q.next_retry_at
            failed_provider = $q.failed_provider
        }
    }
}
$queuedEntries = @($queue | Where-Object { $_.state -eq 'queued' })

$result = [ordered]@{
    checked_at = $checkedAt
    dry_run = $readOnly
    diagnostics = [bool]$Diagnose
    classifications = $classificationCounts
    failures_seen = $failures.Count
    actions = $actionLog.ToArray()
    queued_count = $queuedEntries.Count
    due_retries = @($dueEntries)
    queue_state_path = $RetryStatePath
    health_state_path = $HealthStatePath
    notes = @($notes)
}
$json = $result | ConvertTo-Json -Depth 20
Write-Output $json
if ($RecordPath -and -not $readOnly) {
    try {
        $rdir = Split-Path -Parent $RecordPath
        if ($rdir -and -not (Test-Path -LiteralPath $rdir)) { New-Item -ItemType Directory -Force -Path $rdir | Out-Null }
        Add-Content -LiteralPath $RecordPath -Value ($json -replace "`r?`n", ' ') -Encoding utf8
    } catch { }
}
exit 0
