<#
.SYNOPSIS
Opt-in decision-model gate for cheap harness routing/escalation (T300 / #325).

.DESCRIPTION
Calls an OpenCode Go decision endpoint with a stable typed schema and returns a
structured decision result. DEFAULT OFF: when not explicitly enabled, performs
no network call and returns gate_enabled=false (zero behavior change).

Safety / policy:
- No API keys/tokens are logged, printed, or committed. Credentials are read at
  runtime from env vars or a local key file path; errors redact secret values.
- Never swaps inference-server models, never calls /v1/load or /v1/unload, no
  server control.
- Safe fallback on 401/403/429 (and transport errors): returns fallback_used=true
  with a redacted reason; caller decides whether to proceed (fail-open default).

Hermetic testing:
- -FixtureResponsePath / -FixtureStatusCode inject a response without network.
- -UsageLogPath overrides the usage JSONL location (tests use a temp file).
#>
[CmdletBinding()]
param(
    [switch]$Enabled,
    [ValidateSet('yes_no','choice','score')]
    [string]$Kind = 'yes_no',
    [string]$Question = '',
    [string[]]$Options = @(),
    [string]$State = '',
    [string]$Model = 'jev-1.16',
    [ValidateSet('openai','systemone')]
    [string]$EndpointStyle = 'openai',
    [string]$Endpoint = '',
    [string]$KeyEnv = 'OPENCODE_GO_API_KEY',
    [string]$KeyFileEnv = 'OPENCODE_GO_API_KEY_FILE',
    [string]$KeyFile = '',
    [string]$UsageLogPath = '',
    [string]$FixtureResponsePath = '',
    [int]$FixtureStatusCode = 0,
    [ValidateSet('open','closed')]
    [string]$FailMode = 'open',
    [int]$TimeoutSec = 15,
    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-RedactedError {
    param([string]$Message, [string[]]$Secrets)
    $out = [string]$Message
    foreach ($s in @($Secrets)) {
        if (-not [string]::IsNullOrEmpty($s)) {
            $out = $out.Replace($s, '[REDACTED]')
        }
    }
    # Redact common bearer/token patterns defensively.
    $out = [regex]::Replace($out, '(?i)(Bearer\s+)[A-Za-z0-9._\-]+', '$1[REDACTED]')
    $out = [regex]::Replace($out, '(?i)(api[_-]?key["\s:=]+)[A-Za-z0-9._\-]+', '$1[REDACTED]')
    $out = [regex]::Replace($out, '(?i)(sk-[A-Za-z0-9]+)', '[REDACTED]')
    return $out
}

function Get-DecisionEndpoint {
    param([string]$Style, [string]$Override)
    if (-not [string]::IsNullOrWhiteSpace($Override)) { return $Override.Trim() }
    switch ($Style) {
        'systemone' { return 'https://opencode.ai/inference/go/systemone/v1/systemone' }
        default     { return 'https://opencode.ai/inference/go/openai/v1/decisions' }
    }
}

function Get-EndpointHost {
    param([string]$Uri)
    try { return ([uri]$Uri).Host } catch { return '' }
}

function Read-ApiKey {
    param([string]$PrimaryEnv, [string]$FileEnv, [string]$ExplicitFile)
    $key = [Environment]::GetEnvironmentVariable($PrimaryEnv)
    if ([string]::IsNullOrWhiteSpace($key)) { $key = [Environment]::GetEnvironmentVariable('OPENCODE_API_KEY') }
    if (-not [string]::IsNullOrWhiteSpace($key)) { return $key.Trim() }

    $file = $ExplicitFile
    if ([string]::IsNullOrWhiteSpace($file)) { $file = [Environment]::GetEnvironmentVariable($FileEnv) }
    if (-not [string]::IsNullOrWhiteSpace($file)) {
        if (-not (Test-Path -LiteralPath $file)) {
            throw "Key file not found: $file"
        }
        $raw = Get-Content -LiteralPath $file -Raw -ErrorAction Stop
        $trimmed = $raw.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed)) { throw "Key file is empty: $file" }
        return $trimmed
    }
    return $null
}

function New-GateResult {
    param(
        [bool]$GateEnabled,
        [string]$Model,
        [string]$Kind,
        [string]$Question,
        [object]$Decision,
        [object]$Confidence,
        [bool]$FallbackUsed,
        [string]$FallbackReason,
        [int]$StatusCode,
        [string]$Endpoint,
        [object]$Usage,
        [string]$RawId
    )
    return [ordered]@{
        gate_enabled    = $GateEnabled
        model           = $Model
        kind            = $Kind
        question        = $Question
        decision        = $Decision
        confidence      = $Confidence
        fallback_used   = $FallbackUsed
        fallback_reason = $FallbackReason
        status_code     = $StatusCode
        endpoint_host   = (Get-EndpointHost $Endpoint)
        usage           = $Usage
        raw_id          = $RawId
    }
}

function Write-UsageLog {
    param([string]$Path, [object]$Record)
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $line = ($Record | ConvertTo-Json -Depth 10 -Compress)
    Add-Content -LiteralPath $Path -Value $line -Encoding UTF8
}

function Parse-DecisionResponse {
    param([object]$Body, [string]$Kind)

    # Tolerant parsing: accept a few plausible shapes.
    $rawId = $null
    foreach ($name in @('id','request_id','requestId')) {
        if ($Body.PSObject.Properties[$name]) { $rawId = [string]$Body.$name; break }
    }

    $container = $Body
    foreach ($name in @('result','output','decision_result','data')) {
        if ($Body.PSObject.Properties[$name] -and $null -ne $Body.$name) { $container = $Body.$name; break }
    }
    # Some formats nest as output[0].content or choices[0]
    if ($container -is [System.Array] -and $container.Count -gt 0) { $container = $container[0] }
    if ($container.PSObject.Properties['choices'] -and $container.choices -is [System.Array] -and $container.choices.Count -gt 0) {
        $choice = $container.choices[0]
        if ($choice.PSObject.Properties['message'] -and $choice.message.PSObject.Properties['content']) {
            $content = $choice.message.content
            if ($content -is [string]) {
                try { $container = $content | ConvertFrom-Json } catch { $container = [pscustomobject]@{ decision = $content } }
            } elseif ($null -ne $content) {
                $container = $content
            }
        }
    }

    $decision = $null
    foreach ($name in @('decision','answer','value','result','label')) {
        if ($container.PSObject.Properties[$name]) { $decision = $container.$name; break }
    }
    if ($null -eq $decision -and $Body.PSObject.Properties['decision']) { $decision = $Body.decision }

    $confidence = $null
    foreach ($name in @('confidence','score_confidence','probability')) {
        if ($container.PSObject.Properties[$name]) { $confidence = $container.$name; break }
        if ($Body.PSObject.Properties[$name]) { $confidence = $Body.$name; break }
    }

    $usage = $null
    if ($Body.PSObject.Properties['usage']) { $usage = $Body.usage }

    # Type normalization
    $normalized = $decision
    switch ($Kind) {
        'yes_no' {
            if ($decision -is [bool]) { $normalized = [bool]$decision }
            elseif ($decision -is [string]) {
                $v = $decision.Trim().ToLowerInvariant()
                if ($v -in @('yes','y','true','1')) { $normalized = $true }
                elseif ($v -in @('no','n','false','0')) { $normalized = $false }
                else { $normalized = $decision }
            }
        }
        'score' {
            if ($decision -is [string]) {
                $n = 0.0
                if ([double]::TryParse($decision, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) {
                    $normalized = $n
                }
            } elseif ($decision -is [int] -or $decision -is [long] -or $decision -is [double] -or $decision -is [decimal]) {
                $normalized = [double]$decision
            }
        }
        default {
            if ($null -ne $decision) { $normalized = [string]$decision }
        }
    }

    $confNorm = $null
    if ($null -ne $confidence) {
        $n = 0.0
        if ($confidence -is [double] -or $confidence -is [int] -or $confidence -is [long] -or $confidence -is [decimal]) { $confNorm = [double]$confidence }
        elseif ([double]::TryParse([string]$confidence, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { $confNorm = $n }
    }

    return [ordered]@{
        decision   = $normalized
        confidence = $confNorm
        usage      = $usage
        raw_id     = $rawId
    }
}

function Invoke-DecisionHttp {
    param(
        [string]$Uri,
        [string]$BodyJson,
        [string]$Key,
        [int]$TimeoutSec,
        [string]$FixtureResponsePath,
        [int]$FixtureStatusCode
    )
    # Hermetic test hook: no network.
    if (-not [string]::IsNullOrWhiteSpace($FixtureResponsePath) -or $FixtureStatusCode -gt 0) {
        $status = $FixtureStatusCode
        $content = ''
        if (-not [string]::IsNullOrWhiteSpace($FixtureResponsePath)) {
            $content = Get-Content -LiteralPath $FixtureResponsePath -Raw -ErrorAction Stop
        }
        if ($status -le 0) { $status = 200 }
        return [ordered]@{ status = $status; body = $content; transport_error = $null }
    }

    $headers = @{ 'Content-Type' = 'application/json' }
    if (-not [string]::IsNullOrWhiteSpace($Key)) {
        $headers['Authorization'] = "Bearer $Key"
    }

    try {
        # Windows PowerShell 5.1 / PowerShell 7 compatible.
        $resp = Invoke-WebRequest -Uri $Uri -Method Post -Headers $headers -Body $BodyJson -TimeoutSec $TimeoutSec -UseBasicParsing -ErrorAction Stop
        return [ordered]@{ status = [int]$resp.StatusCode; body = [string]$resp.Content; transport_error = $null }
    }
    catch {
        $ex = $_.Exception
        $status = 0
        $body = ''
        # Try to extract HTTP status/body for non-2xx responses.
        if ($ex.PSObject.Properties['Response'] -and $null -ne $ex.Response) {
            try {
                $r = $ex.Response
                if ($r.PSObject.Properties['StatusCode']) {
                    $status = [int]$r.StatusCode
                } elseif ($r.PSObject.Methods.Name -contains 'get_StatusCode') {
                    $status = [int]$r.StatusCode
                }
            } catch { }
            try {
                $stream = $ex.Response.GetResponseStream()
                if ($null -ne $stream) {
                    $reader = New-Object System.IO.StreamReader($stream)
                    try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
                }
            } catch { }
        }
        # PowerShell 7 often puts status in ErrorDetails/Exception.Response.StatusCode differently.
        if ($status -eq 0) {
            try {
                if ($_.Exception.PSObject.Properties['StatusCode'] -and $null -ne $_.Exception.StatusCode) { $status = [int]$_.Exception.StatusCode }
            } catch { }
        }
        if ($status -gt 0) {
            return [ordered]@{ status = $status; body = $body; transport_error = $null }
        }
        return [ordered]@{ status = 0; body = $body; transport_error = [string]$ex.Message }
    }
}
# --- main ---

$endpoint = Get-DecisionEndpoint -Style $EndpointStyle -Override $Endpoint
$questionTrimmed = [string]$Question
$usageLog = $UsageLogPath
if ([string]::IsNullOrWhiteSpace($usageLog)) {
    $usageLog = [Environment]::GetEnvironmentVariable('HARNESS_DECISION_GATE_USAGE_LOG')
}

# Default OFF: no network call, no behavior change.
$enabledEffective = [bool]$Enabled
if (-not $enabledEffective) {
    $envFlag = [Environment]::GetEnvironmentVariable('HARNESS_DECISION_GATE')
    if ($envFlag -match '^(1|true|yes|on)$') { $enabledEffective = $true }
}

if (-not $enabledEffective) {
    $result = New-GateResult -GateEnabled $false -Model $Model -Kind $Kind -Question $questionTrimmed -Decision $null -Confidence $null -FallbackUsed $true -FallbackReason 'disabled' -StatusCode 0 -Endpoint $endpoint -Usage $null -RawId $null
    if ($Json) { $result | ConvertTo-Json -Depth 10 -Compress } else { [pscustomobject]$result }
    exit 0
}

# Enabled path: require a question.
if ([string]::IsNullOrWhiteSpace($questionTrimmed)) {
    $result = New-GateResult -GateEnabled $true -Model $Model -Kind $Kind -Question $questionTrimmed -Decision $null -Confidence $null -FallbackUsed $true -FallbackReason 'missing_question' -StatusCode 0 -Endpoint $endpoint -Usage $null -RawId $null
    if ($Json) { $result | ConvertTo-Json -Depth 10 -Compress } else { [pscustomobject]$result }
    if ($FailMode -eq 'closed') { exit 2 } else { exit 0 }
}

# Resolve credential (runtime only, never logged).
# Hermetic fixture mode does not require a real key.
$key = $null
$keyError = $null
$usingFixture = (-not [string]::IsNullOrWhiteSpace($FixtureResponsePath)) -or ($FixtureStatusCode -gt 0)
if (-not $usingFixture) {
    try {
        $key = Read-ApiKey -PrimaryEnv $KeyEnv -FileEnv $KeyFileEnv -ExplicitFile $KeyFile
    } catch {
        $keyError = Get-RedactedError -Message $_.Exception.Message -Secrets @()
    }

    if ([string]::IsNullOrWhiteSpace($key)) {
        $reason = 'missing_api_key'
        if ($keyError) { $reason = "missing_api_key: $keyError" }
        $result = New-GateResult -GateEnabled $true -Model $Model -Kind $Kind -Question $questionTrimmed -Decision $null -Confidence $null -FallbackUsed $true -FallbackReason $reason -StatusCode 0 -Endpoint $endpoint -Usage $null -RawId $null
        Write-UsageLog -Path $usageLog -Record ([ordered]@{ ts = (Get-Date).ToUniversalTime().ToString('o'); model=$Model; kind=$Kind; endpoint_host=(Get-EndpointHost $endpoint); status_code=0; fallback_reason=$reason; decision=$null })
        if ($Json) { $result | ConvertTo-Json -Depth 10 -Compress } else { [pscustomobject]$result }
        if ($FailMode -eq 'closed') { exit 2 } else { exit 0 }
    }
}

# Build request body (stable typed schema). The wire envelope is intentionally
# small and explicit; the parser tolerates a few plausible response shapes.
$stateObj = $null
if (-not [string]::IsNullOrWhiteSpace($State)) {
    try { $stateObj = $State | ConvertFrom-Json -ErrorAction Stop } catch { $stateObj = $State }
}
$inputObj = [ordered]@{
    question = $questionTrimmed
    kind     = $Kind
}
if ($Options -and @($Options).Count -gt 0) { $inputObj['options'] = @($Options) }
if ($null -ne $stateObj) { $inputObj['state'] = $stateObj }

$bodyObj = [ordered]@{
    model = $Model
    input = $inputObj
}
$bodyJson = $bodyObj | ConvertTo-Json -Depth 20 -Compress

$http = Invoke-DecisionHttp -Uri $endpoint -BodyJson $bodyJson -Key $key -TimeoutSec $TimeoutSec -FixtureResponsePath $FixtureResponsePath -FixtureStatusCode $FixtureStatusCode

# Transport / HTTP errors -> safe fallback.
if ($http.status -eq 0 -and $http.transport_error) {
    $reason = 'transport_error: ' + (Get-RedactedError -Message $http.transport_error -Secrets @($key))
    $result = New-GateResult -GateEnabled $true -Model $Model -Kind $Kind -Question $questionTrimmed -Decision $null -Confidence $null -FallbackUsed $true -FallbackReason $reason -StatusCode 0 -Endpoint $endpoint -Usage $null -RawId $null
    Write-UsageLog -Path $usageLog -Record ([ordered]@{ ts = (Get-Date).ToUniversalTime().ToString('o'); model=$Model; kind=$Kind; endpoint_host=(Get-EndpointHost $endpoint); status_code=0; fallback_reason='transport_error'; decision=$null })
    if ($Json) { $result | ConvertTo-Json -Depth 10 -Compress } else { [pscustomobject]$result }
    if ($FailMode -eq 'closed') { exit 2 } else { exit 0 }
}

$status = [int]$http.status
if ($status -eq 401 -or $status -eq 403 -or $status -eq 429) {
    $reason = "http_$status"
    $result = New-GateResult -GateEnabled $true -Model $Model -Kind $Kind -Question $questionTrimmed -Decision $null -Confidence $null -FallbackUsed $true -FallbackReason $reason -StatusCode $status -Endpoint $endpoint -Usage $null -RawId $null
    Write-UsageLog -Path $usageLog -Record ([ordered]@{ ts = (Get-Date).ToUniversalTime().ToString('o'); model=$Model; kind=$Kind; endpoint_host=(Get-EndpointHost $endpoint); status_code=$status; fallback_reason=$reason; decision=$null })
    if ($Json) { $result | ConvertTo-Json -Depth 10 -Compress } else { [pscustomobject]$result }
    if ($FailMode -eq 'closed') { exit 2 } else { exit 0 }
}

if ($status -lt 200 -or $status -ge 300) {
    $reason = "http_$status"
    $result = New-GateResult -GateEnabled $true -Model $Model -Kind $Kind -Question $questionTrimmed -Decision $null -Confidence $null -FallbackUsed $true -FallbackReason $reason -StatusCode $status -Endpoint $endpoint -Usage $null -RawId $null
    Write-UsageLog -Path $usageLog -Record ([ordered]@{ ts = (Get-Date).ToUniversalTime().ToString('o'); model=$Model; kind=$Kind; endpoint_host=(Get-EndpointHost $endpoint); status_code=$status; fallback_reason=$reason; decision=$null })
    if ($Json) { $result | ConvertTo-Json -Depth 10 -Compress } else { [pscustomobject]$result }
    if ($FailMode -eq 'closed') { exit 2 } else { exit 0 }
}

# Parse success response.
$parsed = $null
$parseError = $null
try {
    $bodyObjResp = $http.body | ConvertFrom-Json -ErrorAction Stop
    $parsed = Parse-DecisionResponse -Body $bodyObjResp -Kind $Kind
} catch {
    $parseError = Get-RedactedError -Message $_.Exception.Message -Secrets @($key)
}

if ($null -eq $parsed) {
    $reason = 'parse_error'
    if ($parseError) { $reason = "parse_error: $parseError" }
    $result = New-GateResult -GateEnabled $true -Model $Model -Kind $Kind -Question $questionTrimmed -Decision $null -Confidence $null -FallbackUsed $true -FallbackReason $reason -StatusCode $status -Endpoint $endpoint -Usage $null -RawId $null
    Write-UsageLog -Path $usageLog -Record ([ordered]@{ ts = (Get-Date).ToUniversalTime().ToString('o'); model=$Model; kind=$Kind; endpoint_host=(Get-EndpointHost $endpoint); status_code=$status; fallback_reason='parse_error'; decision=$null })
    if ($Json) { $result | ConvertTo-Json -Depth 10 -Compress } else { [pscustomobject]$result }
    if ($FailMode -eq 'closed') { exit 2 } else { exit 0 }
}

$result = New-GateResult -GateEnabled $true -Model $Model -Kind $Kind -Question $questionTrimmed -Decision $parsed.decision -Confidence $parsed.confidence -FallbackUsed $false -FallbackReason $null -StatusCode $status -Endpoint $endpoint -Usage $parsed.usage -RawId $parsed.raw_id
Write-UsageLog -Path $usageLog -Record ([ordered]@{ ts = (Get-Date).ToUniversalTime().ToString('o'); model=$Model; kind=$Kind; endpoint_host=(Get-EndpointHost $endpoint); status_code=$status; fallback_reason=$null; decision=$parsed.decision; confidence=$parsed.confidence })
if ($Json) { $result | ConvertTo-Json -Depth 10 -Compress } else { [pscustomobject]$result }
exit 0
