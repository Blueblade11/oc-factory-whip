<#
.SYNOPSIS
    Daily availability probe for the free opencode-go worker models (T229, #316).

.DESCRIPTION
    The cost-first dispatch policy relies on the infinite-quota free-model
    registry (docs/registries/worker-models/infinite-quota-registry.json).
    worker-model-select.ps1 treats entries older than max_age_days (default 7)
    as stale/ineligible, so without periodic re-verification the free rotation
    silently shrinks to the paid fallback. This tool probes every eligible free
    opencode-go registry entry once per scheduled run (a once-daily task in
    deployment) and keeps registry freshness and cooldown state accurate:

      ok            -> the entry's last_verified_at is refreshed to now
      rate limit    -> the model is cooled off in the shared cooldown state
                       (orchestration/state/worker-model-cooldown.json, the same
                       schema worker-model-select.ps1 already honors), with the
                       retry-after clamped to 60s..CooldownMinutes*60
      provider err  -> the entry is marked ineligible in the registry
      model gone    -> the entry is marked ineligible (after a confirmation
                       attempt, ModelGoneAttempts default 2)
      auth/transport-> no registry/cooldown change; the run fails (exit 3)

    Probe transport (-Transport):
      api   (default) a cheap inference probe through the running OpenCode
            server: POST /api/experimental/generate/text with the minimal
            prompt and the model ref. Provider credentials stay inside the
            OpenCode credential store - this tool never reads, prints or
            copies any secret. It authenticates to the local OpenCode server
            through the `opencode api` CLI, which owns that authentication.
      scan  models-endpoint presence check (opencode models, or
            -ModelsFixturePath) composed with the shared cooldown state that
            worker-rate-limit-check.ps1 maintains from session errors. Weaker
            evidence - a present model refreshes last_verified_at, an absent one
            is marked ineligible. Documented downgrade for environments where
            the server generate endpoint is unavailable.
      mock  offline fixtures for tests (-MockDir; no CLI, no network).

    Never starts, stops, unloads or restarts any inference server, and never
    performs inference against the local Basalt model - only opencode-go
    registry entries are probed (local-provider entries are skipped and
    recorded). Registry edits are surgical text patches (untouched entries keep
    their exact bytes) written atomically; corrupt/missing registry fails closed
    (exit 2, nothing written). Every per-model result is appended to a JSONL
    audit log.

.PARAMETER RegistryPath
    Infinite-quota registry file. Default:
    docs/registries/worker-models/infinite-quota-registry.json (repo-relative).

.PARAMETER CooldownStatePath
    Shared cooldown state. Default:
    orchestration/state/worker-model-cooldown.json (gitignored).

.PARAMETER AuditLogPath
    JSONL audit log. Default:
    orchestration/state/worker-model-availability-audit.jsonl (gitignored).

.PARAMETER Transport
    api (default) | scan | mock.

.PARAMETER MockDir
    Directory of mock fixtures for -Transport mock: <model_id>.json or
    default.json with either raw { output, exit_code } or a convenience
    { outcome, message, status, retry_after_ms }.

.PARAMETER ModelsFixturePath
    File with `opencode models`-style output for -Transport scan (tests).

.PARAMETER OpenCodeBin
    opencode executable. Default: `opencode` on PATH, then
    %USERPROFILE%\.opencode\bin\opencode.exe.

.PARAMETER Now
    Injectable UTC time (ISO) for tests.

.PARAMETER CooldownMinutes
    Cooldown cap in minutes (default 60, clamped to 1..60).

.PARAMETER ModelGoneAttempts
    Attempts before a model-not-found result marks the entry ineligible
    (default 2: one confirmation probe).

.PARAMETER IgnoreCooldown
    Probe models even while a cooldown is active (a success clears the entry).

.PARAMETER NoAudit
    Do not append to the audit log.

.PARAMETER DryRun
    Probe but write nothing (no registry, cooldown or audit writes).

.EXAMPLE
    pwsh tools/worker-model-availability-probe.ps1
    pwsh tools/worker-model-availability-probe.ps1 -Transport scan
    pwsh tools/worker-model-availability-probe-tests.ps1
#>
[CmdletBinding()]
param(
    [string]$RegistryPath = $null,
    [string]$CooldownStatePath = $null,
    [string]$AuditLogPath = $null,
    [ValidateSet('api', 'scan', 'mock')]
    [string]$Transport = 'api',
    [string]$MockDir = $null,
    [string]$ModelsFixturePath = $null,
    [string]$OpenCodeBin = $null,
    [string]$Now = $null,
    [int]$CooldownMinutes = 60,
    [int]$ModelGoneAttempts = 2,
    [switch]$IgnoreCooldown,
    [switch]$NoAudit,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
function Get-UtcNow {
    if ($Now) {
        return [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    }
    return [DateTime]::UtcNow
}
function Iso([DateTime]$d) { $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
function ConvertTo-UtcOrNull {
    param($Value)
    if (-not $Value) { return $null }
    try {
        if ($Value -is [datetime]) { return ([datetime]$Value).ToUniversalTime() }
        return [DateTime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    }
    catch { return $null }
}
function Resolve-RepoPath {
    param([string]$Path, [string]$DefaultRelative)
    if (-not $Path) { return (Join-Path $repoRoot $DefaultRelative) }
    if ([System.IO.Path]::IsPathRooted($Path)) { return $Path }
    $cwdCandidate = Join-Path (Get-Location).Path $Path
    if (Test-Path -LiteralPath $cwdCandidate) { return $cwdCandidate }
    return (Join-Path $repoRoot $Path)
}
function Write-AtomicText {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = "$Path.tmp-$PID"
    [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}
function Get-JsonPayload {
    # Extract the JSON body from CLI output that may also carry an "HTTP <code>"
    # line and PowerShell error-record decoration.
    param([string]$Output)
    if (-not $Output) { return $null }
    $start = $Output.IndexOf('{')
    $end = $Output.LastIndexOf('}')
    if ($start -lt 0 -or $end -le $start) { return $null }
    $jsonText = $Output.Substring($start, $end - $start + 1)
    try { return ($jsonText | ConvertFrom-Json) } catch { return $null }
}

# ---------------------------------------------------------------------------
# environment / paths
# ---------------------------------------------------------------------------
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    # module-style layout: <repo>/modules/<module>/tools -> <repo>
    $candidate = Split-Path -Parent (Split-Path -Parent $repoRoot)
    if ($candidate -and (Test-Path -LiteralPath (Join-Path $candidate 'orchestration'))) { $repoRoot = $candidate }
}

$utc = Get-UtcNow
$checkedAt = Iso $utc
if ($CooldownMinutes -lt 1) { $CooldownMinutes = 1 }
if ($CooldownMinutes -gt 60) { $CooldownMinutes = 60 }
$maxCoolSeconds = $CooldownMinutes * 60
if ($ModelGoneAttempts -lt 1) { $ModelGoneAttempts = 1 }

$RegistryPath = Resolve-RepoPath -Path $RegistryPath -DefaultRelative 'docs/registries/worker-models/infinite-quota-registry.json'
$CooldownStatePath = Resolve-RepoPath -Path $CooldownStatePath -DefaultRelative 'orchestration/state/worker-model-cooldown.json'
$AuditLogPath = Resolve-RepoPath -Path $AuditLogPath -DefaultRelative 'orchestration/state/worker-model-availability-audit.jsonl'

$notes = New-Object System.Collections.Generic.List[string]
$results = New-Object System.Collections.Generic.List[object]

function Write-FailureAndExit {
    param([string]$Reason, [int]$Code, [string]$Detail = '')
    $failure = [ordered]@{
        status          = 'failed'
        reason          = $Reason
        detail          = $Detail
        checked_at      = $checkedAt
        transport       = $Transport
        registry_path   = $RegistryPath
        cooldown_state_path = $CooldownStatePath
        audit_log_path  = $AuditLogPath
        notes           = @($notes)
    }
    Write-Output ($failure | ConvertTo-Json -Depth 10)
    exit $Code
}

if ($Transport -eq 'mock' -and -not $MockDir) {
    Write-FailureAndExit -Reason 'mock_dir_required' -Code 3 -Detail '-MockDir is required for -Transport mock'
}

# ---------------------------------------------------------------------------
# load registry (fail closed: nothing is written on corrupt/missing input)
# ---------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $RegistryPath)) {
    Write-FailureAndExit -Reason 'registry_missing' -Code 2 -Detail "registry not found: $RegistryPath"
}
$registryText = [System.IO.File]::ReadAllText($RegistryPath)
try {
    $registry = $registryText | ConvertFrom-Json
}
catch {
    Write-FailureAndExit -Reason 'registry_corrupt' -Code 2 -Detail "registry is not valid JSON: $($_.Exception.Message)"
}
if ($null -eq $registry -or $null -eq $registry.entries) {
    Write-FailureAndExit -Reason 'registry_corrupt' -Code 2 -Detail 'registry has no entries array'
}
$registryEntries = @($registry.entries)

# ---------------------------------------------------------------------------
# load cooldown state (tolerant, same schema as worker-rate-limit-check.ps1)
# ---------------------------------------------------------------------------
$coolModels = @{}
if (Test-Path -LiteralPath $CooldownStatePath) {
    try {
        $cdRaw = [System.IO.File]::ReadAllText($CooldownStatePath)
        if (-not [string]::IsNullOrWhiteSpace($cdRaw)) {
            $cdObj = $cdRaw | ConvertFrom-Json
            if ($cdObj.models) {
                foreach ($p in $cdObj.models.PSObject.Properties) {
                    $until = ConvertTo-UtcOrNull $p.Value.cool_off_until
                    $at = ConvertTo-UtcOrNull $p.Value.rate_limited_at
                    if ($until -and $at) {
                        $coolModels[[string]$p.Name] = [ordered]@{
                            model           = [string]$p.Name
                            rate_limited_at = Iso $at
                            cool_off_until  = Iso $until
                            source          = $p.Value.source
                            retry_after_ms  = $p.Value.retry_after_ms
                            last_status     = $p.Value.last_status
                        }
                    }
                }
            }
        }
    }
    catch {
        $coolModels = @{}
        $notes.Add("cooldown state unreadable; reset ($CooldownStatePath)")
    }
}
$activeCooling = @{}
foreach ($k in $coolModels.Keys) {
    $u = ConvertTo-UtcOrNull $coolModels[$k].cool_off_until
    if ($u -and $u -gt $utc) { $activeCooling[$k] = $u }
}

# ---------------------------------------------------------------------------
# probe transports
# ---------------------------------------------------------------------------
function Resolve-OpenCodeBin {
    if ($OpenCodeBin) { return $OpenCodeBin }
    $cmd = Get-Command opencode -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $fallback = Join-Path (Join-Path $env:USERPROFILE '.opencode') 'bin\opencode.exe'
    if (Test-Path -LiteralPath $fallback) { return $fallback }
    throw 'opencode CLI not found (pass -OpenCodeBin)'
}

function Invoke-ApiProbeRaw {
    # Cheap inference probe via the running OpenCode server. The server holds
    # the provider credentials; this tool never reads or prints them. The
    # `opencode api` CLI owns the local-server authentication.
    param([string]$ModelId)
    $bin = Resolve-OpenCodeBin
    $body = [ordered]@{
        prompt = 'Reply with exactly: OK'
        model  = [ordered]@{ providerID = 'opencode-go'; id = $ModelId }
    } | ConvertTo-Json -Depth 5 -Compress
    $argBody = $body
    if ($PSVersionTable.PSEdition -eq 'Desktop') {
        # Windows PowerShell 5.1 does not escape embedded quotes for native
        # commands; escaping them preserves a valid JSON argv for opencode.exe.
        $argBody = $body -replace '"', '\"'
    }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $raw = & $bin api post /api/experimental/generate/text -d $argBody 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prevEap }
    return @{ output = $raw; exit_code = $code }
}

function Invoke-ScanProbeRaw {
    # Models-endpoint presence check. Never performs inference.
    param([string]$ModelId)
    if ($null -eq $script:modelsListCache) {
        $text = ''
        if ($ModelsFixturePath) {
            $text = [System.IO.File]::ReadAllText($ModelsFixturePath)
        }
        else {
            $bin = Resolve-OpenCodeBin
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try { $text = & $bin models 2>&1 | Out-String }
            finally { $ErrorActionPreference = $prevEap }
            if (-not $text -or $text -notmatch 'opencode-go/') {
                return @{ output = $text; exit_code = 1; scan_failed = $true }
            }
        }
        $script:modelsListCache = @($text -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    $full = "opencode-go/$ModelId"
    if ($script:modelsListCache -contains $full) {
        return @{ output = ('{"data":{"text":"presence","model":"' + $full + '"}}'); exit_code = 0 }
    }
    return @{ output = ('{"_tag":"ModelNotFoundError","providerID":"opencode-go","modelID":"' + $ModelId + '","message":"Model not listed by the models endpoint"}'); exit_code = 1 }
}

function Invoke-MockProbeRaw {
    param([string]$ModelId)
    if (-not $MockDir) { throw '-MockDir is required for -Transport mock' }
    $fixturePath = Join-Path $MockDir "$ModelId.json"
    if (-not (Test-Path -LiteralPath $fixturePath)) { $fixturePath = Join-Path $MockDir 'default.json' }
    if (-not (Test-Path -LiteralPath $fixturePath)) {
        return @{ output = "no mock fixture for $ModelId"; exit_code = 1; mock_missing = $true }
    }
    $fx = [System.IO.File]::ReadAllText($fixturePath) | ConvertFrom-Json
    if ($fx -is [array]) {
        # a fixture array is consumed per call (tests the confirmation retry)
        $idx = 0
        if ($script:mockCallCounts.ContainsKey($ModelId)) { $idx = [int]$script:mockCallCounts[$ModelId] }
        $script:mockCallCounts[$ModelId] = $idx + 1
        if ($idx -ge $fx.Count) { $idx = $fx.Count - 1 }
        $fx = $fx[$idx]
    }
    $props = @($fx.PSObject.Properties.Name)
    if ($props -contains 'output' -and $null -ne $fx.output) {
        $code = 0
        if ($props -contains 'exit_code') { $code = [int]$fx.exit_code }
        return @{ output = [string]$fx.output; exit_code = $code }
    }
    $outcome = [string]$fx.outcome
    $msg = if ($props -contains 'message' -and $fx.message) { [string]$fx.message } else { "mock $outcome" }
    $status = if ($props -contains 'status' -and $null -ne $fx.status) { [int]$fx.status } else { $null }
    $retry = if ($props -contains 'retry_after_ms' -and $null -ne $fx.retry_after_ms) { [long]$fx.retry_after_ms } else { $null }
    switch ($outcome) {
        'ok' { return @{ output = '{"data":{"text":"OK"}}'; exit_code = 0 } }
        'rate_limit' {
            if ($null -eq $status) { $status = 429 }
            $b = [ordered]@{ _tag = 'ProviderRequestError'; providerID = 'opencode-go'; reason = 'rate_limit'; message = $msg; status = $status; retryAfterMs = $retry }
            return @{ output = ($b | ConvertTo-Json -Compress); exit_code = 1 }
        }
        'provider_error' {
            if ($null -eq $status) { $status = 500 }
            $b = [ordered]@{ _tag = 'ProviderRequestError'; providerID = 'opencode-go'; reason = 'provider'; message = $msg; status = $status; retryAfterMs = $retry }
            return @{ output = ($b | ConvertTo-Json -Compress); exit_code = 1 }
        }
        'auth_error' {
            if ($null -eq $status) { $status = 401 }
            $b = [ordered]@{ _tag = 'ProviderRequestError'; providerID = 'opencode-go'; reason = 'authentication'; message = $msg; status = $status; retryAfterMs = $retry }
            return @{ output = ($b | ConvertTo-Json -Compress); exit_code = 1 }
        }
        'model_gone' {
            if ($null -eq $status) { $status = 404 }
            $b = [ordered]@{ _tag = 'ModelNotFoundError'; providerID = 'opencode-go'; modelID = $ModelId; message = $msg; status = $status }
            return @{ output = ($b | ConvertTo-Json -Compress); exit_code = 1 }
        }
        'server_unavailable' {
            $b = [ordered]@{ _tag = 'ServiceUnavailableError'; message = $msg }
            return @{ output = ($b | ConvertTo-Json -Compress); exit_code = 1 }
        }
        'transport_error' { return @{ output = $msg; exit_code = 1 } }
        default { return @{ output = $msg; exit_code = 1 } }
    }
}

function Invoke-ProbeRaw {
    param([string]$ModelId, [string]$Kind)
    switch ($Kind) {
        'mock' { return Invoke-MockProbeRaw -ModelId $ModelId }
        'scan' { return Invoke-ScanProbeRaw -ModelId $ModelId }
        default { return Invoke-ApiProbeRaw -ModelId $ModelId }
    }
}

# ---------------------------------------------------------------------------
# classify one probe response
# ---------------------------------------------------------------------------
function Get-ProbeClassification {
    param([string]$Output, [int]$ExitCode)
    $obj = Get-JsonPayload -Output $Output
    $base = [ordered]@{ outcome = 'transport_error'; reason = $null; status = $null; retry_after_ms = $null; message = $null }
    if ($null -eq $obj) {
        $base.reason = "unparseable probe output (exit=$ExitCode)"
        $preview = ([string]$Output).Trim()
        if ($preview.Length -gt 160) { $preview = $preview.Substring(0, 160) }
        $base.message = $preview
        return $base
    }
    if ($obj.data -and (@($obj.data.PSObject.Properties.Name) -contains 'text')) {
        $base.outcome = 'ok'
        $base.status = 200
        return $base
    }
    $tag = [string]$obj._tag
    if (@($obj.PSObject.Properties.Name) -contains 'status' -and $null -ne $obj.status) { $base.status = $obj.status }
    if (@($obj.PSObject.Properties.Name) -contains 'retryAfterMs' -and $null -ne $obj.retryAfterMs) { $base.retry_after_ms = $obj.retryAfterMs }
    if (@($obj.PSObject.Properties.Name) -contains 'message') { $base.message = [string]$obj.message }
    if ($tag -eq 'ProviderRequestError') {
        $reason = [string]$obj.reason
        $msg = [string]$base.message
        $isRate = ($reason -eq 'rate_limit') -or ($base.status -eq 429) -or ($msg -match 'rate.?limit|too many requests|quota')
        if ($reason -eq 'overloaded') { $isRate = $true }
        if ($reason -eq 'authentication') { $base.outcome = 'auth_error'; $base.reason = 'authentication'; return $base }
        if ($isRate) { $base.outcome = 'rate_limited'; $base.reason = if ($reason) { $reason } else { 'rate_limit' }; return $base }
        $base.outcome = 'provider_error'
        $base.reason = if ($reason) { $reason } else { 'provider' }
        return $base
    }
    if ($tag -eq 'ModelNotFoundError') { $base.outcome = 'model_gone'; $base.reason = 'model_not_found'; return $base }
    if ($tag -eq 'ProviderNotFoundError') { $base.outcome = 'provider_error'; $base.reason = 'provider_not_found'; return $base }
    if ($tag -eq 'ServiceUnavailableError') { $base.outcome = 'server_unavailable'; $base.reason = 'service_unavailable'; return $base }
    if ($tag -eq 'UnauthorizedError') { $base.outcome = 'auth_error'; $base.reason = 'unauthorized'; return $base }
    if ($tag -eq 'InvalidRequestError') { $base.outcome = 'transport_error'; $base.reason = 'invalid_request'; return $base }
    $base.reason = if ($tag) { "unrecognized response: $tag" } else { 'unrecognized response' }
    return $base
}

# ---------------------------------------------------------------------------
# registry surgical patch (untouched entries keep their exact bytes)
# ---------------------------------------------------------------------------
function Get-JsonObjectSpan {
    param([string]$Text, [int]$IndexInside)
    $open = $Text.LastIndexOf('{', $IndexInside)
    if ($open -lt 0) { return $null }
    $depth = 0; $inString = $false; $escaped = $false
    for ($i = $open; $i -lt $Text.Length; $i++) {
        $ch = $Text[$i]
        if ($inString) {
            if ($escaped) { $escaped = $false }
            elseif ($ch -eq '\') { $escaped = $true }
            elseif ($ch -eq '"') { $inString = $false }
        }
        else {
            if ($ch -eq '"') { $inString = $true }
            elseif ($ch -eq '{') { $depth++ }
            elseif ($ch -eq '}') {
                $depth--
                if ($depth -eq 0) { return @{ start = $open; length = ($i - $open + 1) } }
            }
        }
    }
    return $null
}

function Set-RegistryEntryField {
    param([string]$Text, [string]$ModelId, [string]$Field, [string]$Value)
    $modelMatch = [regex]::Match($Text, '"model_id"\s*:\s*"' + [regex]::Escape($ModelId) + '"')
    if (-not $modelMatch.Success) { return $null }
    $span = Get-JsonObjectSpan -Text $Text -IndexInside $modelMatch.Index
    if (-not $span) { return $null }
    $block = $Text.Substring($span.start, $span.length)
    $fieldRegex = [regex]('("' + [regex]::Escape($Field) + '"\s*:\s*)"[^"]*"')
    if (-not $fieldRegex.IsMatch($block)) { return $null }
    $newBlock = $fieldRegex.Replace($block, ('${1}"' + $Value + '"'), 1)
    return $Text.Substring(0, $span.start) + $newBlock + $Text.Substring($span.start + $span.length)
}

# ---------------------------------------------------------------------------
# main probe loop
# ---------------------------------------------------------------------------
$script:modelsListCache = $null
$script:mockCallCounts = @{}
$registryUpdates = New-Object System.Collections.Generic.List[object]
$cooldownChanged = $false

$targets = New-Object System.Collections.Generic.List[object]
foreach ($e in $registryEntries) {
    if ($null -eq $e) { continue }
    if ([string]$e.eligibility_status -ne 'eligible') { continue }
    $mid = [string]$e.model_id
    if (-not $mid) { continue }
    $targets.Add($e)
}

foreach ($e in $targets) {
    $mid = [string]$e.model_id
    $provider = [string]$e.provider
    $fullId = "opencode-go/$mid"
    $r = [ordered]@{
        model          = $fullId
        model_id       = $mid
        provider       = $provider
        outcome        = 'none'
        action         = 'none'
        reason         = $null
        http_status    = $null
        retry_after_ms = $null
        attempts       = 0
    }

    # never probe a local inference provider (no inference against Basalt)
    if ($provider -in @('basalt', 'llama-local') -or $mid -match '^(basalt|llama-local)/') {
        $r.outcome = 'skipped_local'
        $r.reason = 'local-provider model is never probed'
        $results.Add($r)
        continue
    }
    if ($provider -and $provider -ne 'opencode-go') {
        $r.outcome = 'skipped_provider'
        $r.reason = "provider '$provider' is not opencode-go"
        $results.Add($r)
        continue
    }
    if (-not $IgnoreCooldown -and $activeCooling.ContainsKey($fullId)) {
        $r.outcome = 'skipped_cooling'
        $r.reason = "cooling off until $(Iso $activeCooling[$fullId])"
        $results.Add($r)
        continue
    }

    $attempt = 0
    $maxAttempts = $ModelGoneAttempts
    if ($maxAttempts -lt 1) { $maxAttempts = 1 }
    $cls = $null
    while ($attempt -lt $maxAttempts) {
        $attempt++
        try {
            $raw = Invoke-ProbeRaw -ModelId $mid -Kind $Transport
        }
        catch {
            $cls = [ordered]@{ outcome = 'transport_error'; reason = 'probe_invocation_failed'; status = $null; retry_after_ms = $null; message = $_.Exception.Message }
            break
        }
        if ($raw.mock_missing) {
            $cls = [ordered]@{ outcome = 'transport_error'; reason = 'mock_fixture_missing'; status = $null; retry_after_ms = $null; message = $raw.output }
            break
        }
        if ($raw.scan_failed) {
            $cls = [ordered]@{ outcome = 'transport_error'; reason = 'models_endpoint_unavailable'; status = $null; retry_after_ms = $null; message = ([string]$raw.output).Trim() }
            break
        }
        $cls = Get-ProbeClassification -Output $raw.output -ExitCode $raw.exit_code
        if ($cls.outcome -eq 'model_gone' -and $attempt -lt $maxAttempts) { continue }   # confirm before condemning
        break
    }
    $r.attempts = $attempt
    $r.outcome = [string]$cls.outcome
    $r.reason = $cls.reason
    $r.http_status = $cls.status
    $r.retry_after_ms = $cls.retry_after_ms

    switch ($r.outcome) {
        'ok' {
            $r.action = 'registry_refreshed'
            $registryUpdates.Add([ordered]@{ model_id = $mid; field = 'last_verified_at'; value = $checkedAt; result = $r })
            if ($IgnoreCooldown -and $coolModels.ContainsKey($fullId)) {
                $coolModels.Remove($fullId)
                $cooldownChanged = $true
            }
        }
        'rate_limited' {
            $r.action = 'cooldown_marked'
            $retryMs = 0.0
            if ($null -ne $r.retry_after_ms) { $retryMs = [double]$r.retry_after_ms }
            $seconds = $maxCoolSeconds
            if ($retryMs -gt 0) { $seconds = [Math]::Ceiling($retryMs / 1000.0) }
            if ($seconds -lt 60) { $seconds = 60 }
            if ($seconds -gt $maxCoolSeconds) { $seconds = $maxCoolSeconds }
            $until = $utc.AddSeconds($seconds)
            $rateAt = $utc
            if ($coolModels.ContainsKey($fullId)) {
                $existingUntil = ConvertTo-UtcOrNull $coolModels[$fullId].cool_off_until
                if ($existingUntil -and $existingUntil -gt $until) { $until = $existingUntil }
                $existingAt = ConvertTo-UtcOrNull $coolModels[$fullId].rate_limited_at
                if ($existingAt -and $existingAt -lt $rateAt) { $rateAt = $existingAt }
            }
            $retryVal = $null
            if ($retryMs -gt 0) { $retryVal = [long][Math]::Round($retryMs) }
            $coolModels[$fullId] = [ordered]@{
                model           = $fullId
                rate_limited_at = Iso $rateAt
                cool_off_until  = Iso $until
                source          = 'availability-probe'
                retry_after_ms  = $retryVal
                last_status     = $r.http_status
            }
            $cooldownChanged = $true
        }
        'provider_error' {
            $r.action = 'registry_ineligible_pending'
            $registryUpdates.Add([ordered]@{ model_id = $mid; field = 'eligibility_status'; value = 'ineligible'; result = $r })
        }
        'model_gone' {
            $r.action = 'registry_ineligible'
            $registryUpdates.Add([ordered]@{ model_id = $mid; field = 'eligibility_status'; value = 'ineligible'; result = $r })
        }
        default {
            $r.action = 'none'
        }
    }
    $results.Add($r)
}

# ---------------------------------------------------------------------------
# provider-wide guard: a provider_error is only model-specific when at least
# one model was verified OK in this run; otherwise the registry is left alone.
# ---------------------------------------------------------------------------
$okCount = @($results | Where-Object { $_.outcome -eq 'ok' }).Count
if ($okCount -eq 0) {
    foreach ($u in $registryUpdates) {
        if ($u.field -eq 'eligibility_status' -and $u.result.outcome -eq 'provider_error') {
            $u.result.action = 'none'
            $u.result.reason = "$($u.result.reason) (provider-wide failure: registry left unchanged)"
            $u.model_id = $null
        }
    }
    $registryUpdates = @($registryUpdates | Where-Object { $_.model_id })
}

# ---------------------------------------------------------------------------
# persist registry (surgical patch, validated before write)
# ---------------------------------------------------------------------------
$updatedText = $registryText
$registryError = $null
foreach ($u in $registryUpdates) {
    $patched = Set-RegistryEntryField -Text $updatedText -ModelId $u.model_id -Field $u.field -Value $u.value
    if ($null -eq $patched) {
        $notes.Add("registry not updated (entry or field missing): $($u.model_id).$($u.field)")
        $u.result.action = 'none'
    }
    else {
        $updatedText = $patched
    }
}
if ($updatedText -ne $registryText) {
    try { $null = $updatedText | ConvertFrom-Json }
    catch {
        $registryError = "patched registry failed validation: $($_.Exception.Message)"
        $notes.Add($registryError)
        foreach ($u in $registryUpdates) { if ($u.result.action -ne 'none') { $u.result.action = 'none' } }
        $updatedText = $registryText
    }
    if (-not $DryRun -and -not $registryError) {
        try { Write-AtomicText -Path $RegistryPath -Text $updatedText }
        catch {
            $registryError = "registry write failed: $($_.Exception.Message)"
            $notes.Add($registryError)
            foreach ($u in $registryUpdates) { if ($u.result.action -ne 'none') { $u.result.action = 'none' } }
        }
    }
}
# normalize pending action names after the guard/patch phases
foreach ($r in $results) { if ($r.action -eq 'registry_ineligible_pending') { $r.action = 'registry_ineligible' } }

# ---------------------------------------------------------------------------
# persist cooldown state (atomic; expired entries pruned, others preserved)
# ---------------------------------------------------------------------------
$cooldownError = $null
if ($cooldownChanged) {
    $modelsOut = [ordered]@{}
    foreach ($k in ($coolModels.Keys | Sort-Object)) {
        $u = ConvertTo-UtcOrNull $coolModels[$k].cool_off_until
        if ($u -and $u -gt $utc) { $modelsOut[$k] = $coolModels[$k] }
    }
    $stateObj = [ordered]@{
        schema_version = '1.0'
        updated_at     = $checkedAt
        last_check     = [ordered]@{
            checked_at = $checkedAt
            source     = 'availability-probe'
            transport  = $Transport
            cooled     = @($results | Where-Object { $_.action -eq 'cooldown_marked' } | ForEach-Object { $_.model })
        }
        models         = $modelsOut
    }
    if (-not $DryRun) {
        try { Write-AtomicText -Path $CooldownStatePath -Text ($stateObj | ConvertTo-Json -Depth 20) }
        catch {
            $cooldownError = "cooldown write failed: $($_.Exception.Message)"
            $notes.Add($cooldownError)
            foreach ($r in $results) { if ($r.action -eq 'cooldown_marked') { $r.action = 'none' } }
        }
    }
}

# ---------------------------------------------------------------------------
# run status
# ---------------------------------------------------------------------------
$runLevelOutcomes = @('auth_error', 'server_unavailable', 'transport_error')
$runErrors = @($results | Where-Object { $runLevelOutcomes -contains $_.outcome })
$definitive = @($results | Where-Object { @('ok', 'rate_limited', 'provider_error', 'model_gone') -contains $_.outcome })
$status = 'ok'
$exitCode = 0
if ($registryError -or $cooldownError) { $status = 'failed'; $exitCode = 3 }
elseif ($runErrors.Count -gt 0 -and $definitive.Count -eq 0) { $status = 'failed'; $exitCode = 3 }
elseif ($runErrors.Count -gt 0) { $status = 'partial'; $exitCode = 1 }
if ($okCount -eq 0 -and $definitive.Count -gt 0 -and @($definitive | Where-Object { $_.outcome -eq 'provider_error' }).Count -eq $definitive.Count) {
    $status = 'failed'
    $exitCode = 3
    $notes.Add('provider-wide failure: no model verified OK; registry left unchanged')
}

$counts = [ordered]@{
    targets       = $targets.Count
    ok            = @($results | Where-Object { $_.outcome -eq 'ok' }).Count
    rate_limited  = @($results | Where-Object { $_.outcome -eq 'rate_limited' }).Count
    provider_error= @($results | Where-Object { $_.outcome -eq 'provider_error' }).Count
    model_gone    = @($results | Where-Object { $_.outcome -eq 'model_gone' }).Count
    skipped       = @($results | Where-Object { $_.outcome -like 'skipped_*' }).Count
    errors        = $runErrors.Count
}

$summary = [ordered]@{
    status              = $status
    checked_at          = $checkedAt
    transport           = $Transport
    dry_run             = [bool]$DryRun
    registry_path       = $RegistryPath
    cooldown_state_path = $CooldownStatePath
    audit_log_path      = $AuditLogPath
    counts              = $counts
    results             = $results.ToArray()
    notes               = @($notes)
}

# ---------------------------------------------------------------------------
# audit log (JSONL: one record per model + a run summary)
# ---------------------------------------------------------------------------
if (-not $NoAudit -and -not $DryRun) {
    try {
        $records = New-Object System.Collections.Generic.List[object]
        foreach ($r in $results) {
            $records.Add([ordered]@{
                type           = 'model_probe'
                run_at         = $checkedAt
                transport      = $Transport
                model          = $r.model
                outcome        = $r.outcome
                action         = $r.action
                reason         = $r.reason
                http_status    = $r.http_status
                retry_after_ms = $r.retry_after_ms
                attempts       = $r.attempts
            })
        }
        $records.Add([ordered]@{
            type    = 'run_summary'
            run_at  = $checkedAt
            status  = $status
            transport = $Transport
            counts  = $counts
            notes   = @($notes)
        })
        $dir = Split-Path -Parent $AuditLogPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $sb = New-Object System.Text.StringBuilder
        foreach ($rec in $records) { [void]$sb.AppendLine(($rec | ConvertTo-Json -Depth 10 -Compress)) }
        [System.IO.File]::AppendAllText($AuditLogPath, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))
    }
    catch { $notes.Add("audit log not written: $($_.Exception.Message)"); $summary.notes = @($notes) }
}

Write-Output ($summary | ConvertTo-Json -Depth 20)
exit $exitCode
