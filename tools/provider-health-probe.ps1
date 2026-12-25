<#
.SYNOPSIS
    T331 (#399): parallel, cached provider liveness probes for dispatch-time
    worker-model selection.

.DESCRIPTION
    Probes the two dispatch-relevant provider endpoints with a 1-2 s timeout:

      local_llama -> GET http://127.0.0.1:8090/health                    (2xx)
      opencode_go -> GET https://opencode.ai/inference/go/openai/v1/models (2xx,
                     public catalog endpoint; no credentials are sent)

    Both probes run in parallel (HttpClient async tasks + shared cancellation
    token), so a cold probe costs <=2 s and a cache hit does no network I/O
    at all. Results are cached in orchestration/state/worker-model-health.json
    with a positive TTL (default 30 s) and a negative TTL (default 60 s), using
    an atomic temp-file + rename write. Existing `circuits` entries in that
    state file are preserved verbatim.

    This tool NEVER reads, logs or sends any API key or credential, NEVER
    touches Basalt-Ada on :8080, and never starts, stops, loads or unloads an
    inference server. Probe failures are data (exit 0), not exceptions.

    Dot-sourcing defines Invoke-ProviderHealthProbe without running a probe,
    so worker-model-select.ps1 can share the exact same cache/probe logic in
    process (cache hit ~0 ms, no child PowerShell startup).

.PARAMETER HealthStatePath
    Health cache / circuit state JSON. Default:
    orchestration/state/worker-model-health.json (gitignored).

.PARAMETER HealthTimeoutSec
    Per-probe timeout, clamped to 1..2 s (default 1; bounded so a cold probe
    stays <=2 s wall time including PowerShell startup).

.PARAMETER HealthPositiveTtlSec
    Cache TTL for healthy results (default 30 s).

.PARAMETER HealthNegativeTtlSec
    Cache TTL for unhealthy results (default 60 s).

.PARAMETER HealthLocalUrl
    Local llama.cpp health URL (default http://127.0.0.1:8090/health).

.PARAMETER HealthRemoteUrl
    Public opencode-go catalog URL (default
    https://opencode.ai/inference/go/openai/v1/models).

.PARAMETER HealthNow
    Injectable UTC instant (ISO) for tests.

.PARAMETER HealthForce
    Bypass cache and re-probe all providers.

.PARAMETER HealthNoWrite
    Do not write the state file (read-only preview).

.PARAMETER HealthFixturePath
    Deterministic test fixture JSON (no network). Shape:
    { "local_llama": { "healthy": false, "http_status": null, "reason": "connection_refused" },
      "opencode_go": { "healthy": true, "http_status": 200, "reason": "ok" } }
    A nested { "providers": { ... } } shape is also accepted.

.EXAMPLE
    pwsh tools/provider-health-probe.ps1
    pwsh tools/provider-health-probe.ps1 -HealthForce
    pwsh tools/provider-health-probe.ps1 -HealthFixturePath <fixture.json> -HealthNoWrite
#>
[CmdletBinding()]
param(
    [string]$HealthStatePath = $null,
    [int]$HealthTimeoutSec = 1,
    [int]$HealthPositiveTtlSec = 30,
    [int]$HealthNegativeTtlSec = 60,
    [string]$HealthLocalUrl = 'http://127.0.0.1:8090/health',
    [string]$HealthRemoteUrl = 'https://opencode.ai/inference/go/openai/v1/models',
    [string]$HealthNow = $null,
    [switch]$HealthForce,
    [switch]$HealthNoWrite,
    [string]$HealthFixturePath = $null
)

$ErrorActionPreference = 'Stop'

function Invoke-ProviderHealthProbe {
    [CmdletBinding()]
    param(
        [string]$StatePath = $null,
        [int]$TimeoutSec = 1,
        [int]$PositiveTtlSec = 30,
        [int]$NegativeTtlSec = 60,
        [string]$LocalUrl = 'http://127.0.0.1:8090/health',
        [string]$RemoteUrl = 'https://opencode.ai/inference/go/openai/v1/models',
        [string]$Now = $null,
        [switch]$Force,
        [switch]$NoWrite,
        [string]$FixturePath = $null,
        [string]$RepoRoot = $null
    )

    function ConvertTo-HealthUtcOrNull {
        param($Value)
        if (-not $Value) { return $null }
        try {
            if ($Value -is [datetime]) { return ([datetime]$Value).ToUniversalTime() }
            return [DateTime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
        } catch { return $null }
    }
    function Get-HealthIso {
        param([DateTime]$D)
        $D.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    function Write-HealthAtomicJson {
        param([string]$Path, [string]$Text)
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }
        $tmp = "$Path.tmp-$PID"
        [System.IO.File]::WriteAllText($tmp, $Text, (New-Object System.Text.UTF8Encoding($false)))
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    }
    function Get-HealthReason {
        # Never echo response bodies, headers, URLs with queries or credentials.
        param($Exception)
        $text = New-Object System.Text.StringBuilder
        $cur = $Exception
        if ($cur -is [System.Management.Automation.ErrorRecord]) { $cur = $cur.Exception }
        elseif ($cur -and $cur.PSObject.Properties.Name -contains 'Exception') { $cur = $cur.Exception }
        $depth = 0
        while ($null -ne $cur -and $depth -lt 5) {
            [void]$text.Append([string]$cur.GetType().Name).Append(' ').Append([string]$cur.Message).Append(' ')
            $cur = $cur.InnerException
            $depth++
        }
        $msg = $text.ToString()
        if ($msg -match 'ECONNREFUSED|Connection refused|refused') { return 'connection_refused' }
        if ($msg -match 'ENOTFOUND|EAI_AGAIN|No such host|name resolution|host could not be resolved') { return 'dns_unavailable' }
        if ($msg -match 'TaskCanceled|OperationCanceled|cancel|timeout|timed out') { return 'timeout' }
        if ($msg -match 'SSL|TLS|trust|certificate') { return 'tls_error' }
        return 'transport_error'
    }
    function Invoke-ParallelGetProbe {
        param([string[]]$Urls, [int]$Timeout)
        $result = @{}
        if ($Urls.Count -eq 0) { return $result }
        if ($PSVersionTable.PSEdition -eq 'Desktop') {
            try { Add-Type -AssemblyName System.Net.Http } catch { }
            try { [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12 } catch { }
        }
        $client = New-Object System.Net.Http.HttpClient
        $cts = New-Object System.Threading.CancellationTokenSource([TimeSpan]::FromSeconds($Timeout))
        try {
            $client.Timeout = [TimeSpan]::FromSeconds($Timeout)
            $tasks = New-Object 'System.Collections.Generic.List[System.Threading.Tasks.Task[System.Net.Http.HttpResponseMessage]]'
            foreach ($u in $Urls) { $tasks.Add($client.GetAsync($u, $cts.Token)) }
            $all = [System.Threading.Tasks.Task[]]$tasks.ToArray()
            try { [System.Threading.Tasks.Task]::WaitAll($all) } catch { }  # per-task faults handled below
            for ($i = 0; $i -lt $Urls.Count; $i++) {
                $task = $tasks[$i]
                try {
                    if ($task.IsCanceled) { throw 'timeout' }
                    if ($task.IsFaulted) { throw $task.Exception.InnerException }
                    $resp = $task.Result
                    $status = [int]$resp.StatusCode
                    $healthy = ($status -ge 200 -and $status -lt 300)
                    $resp.Dispose()
                    $result[$Urls[$i]] = [ordered]@{
                        healthy     = $healthy
                        http_status = $status
                        reason      = $(if ($healthy) { 'ok' } else { "http_$status" })
                    }
                } catch {
                    $result[$Urls[$i]] = [ordered]@{
                        healthy     = $false
                        http_status = $null
                        reason      = (Get-HealthReason -Exception $_)
                    }
                }
            }
        } finally {
            $cts.Dispose()
            $client.Dispose()
        }
        return $result
    }

    if (-not $RepoRoot) {
        $RepoRoot = Split-Path -Parent $PSScriptRoot
        if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot 'orchestration'))) {
            # module-style layout: <repo>/modules/factory-tools/tools -> <repo>
            $RepoRoot = Split-Path -Parent (Split-Path -Parent $RepoRoot)
        }
    }
    if (-not $StatePath) {
        $StatePath = Join-Path $RepoRoot 'orchestration\state\worker-model-health.json'
    } elseif (-not [System.IO.Path]::IsPathRooted($StatePath)) {
        $cwdCandidate = Join-Path (Get-Location).Path $StatePath
        if (Test-Path -LiteralPath $cwdCandidate) { $StatePath = $cwdCandidate }
        else { $StatePath = Join-Path $RepoRoot $StatePath }
    }
    $Timeout = [Math]::Max(1, [Math]::Min(2, $TimeoutSec))
    $PosTtl = [Math]::Max(1, $PositiveTtlSec)
    $NegTtl = [Math]::Max(1, $NegativeTtlSec)

    $utc = if ($Now) {
        [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    } else { [DateTime]::UtcNow }
    $nowIso = Get-HealthIso $utc

    # Load state but preserve unknown/circuit sections (corrupt state -> fresh).
    $state = [ordered]@{ schema_version = '1.0'; updated_at = $nowIso; providers = [ordered]@{}; circuits = [ordered]@{} }
    if (Test-Path -LiteralPath $StatePath) {
        try {
            $raw = [System.IO.File]::ReadAllText($StatePath)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $parsed = $raw | ConvertFrom-Json
                if ($parsed.providers) {
                    foreach ($p in $parsed.providers.PSObject.Properties) {
                        $state.providers[[string]$p.Name] = $p.Value
                    }
                }
                if ($parsed.circuits) {
                    foreach ($c in $parsed.circuits.PSObject.Properties) {
                        $state.circuits[[string]$c.Name] = $c.Value
                    }
                }
            }
        } catch {
            # corrupt cache: a fresh probe will repopulate it
        }
    }

    $fixtures = $null
    if ($FixturePath) {
        $fxRaw = [System.IO.File]::ReadAllText($FixturePath)
        $fxObj = $fxRaw | ConvertFrom-Json
        if ($fxObj.providers) { $fixtures = $fxObj.providers } else { $fixtures = $fxObj }
    }

    $defs = [ordered]@{
        local_llama = [ordered]@{ provider = 'llama-local'; url = $LocalUrl; maps_to = 'llama-local/*' }
        opencode_go = [ordered]@{ provider = 'opencode-go'; url = $RemoteUrl; maps_to = 'opencode-go/*' }
    }

    $providersOut = [ordered]@{}
    $cacheHits = New-Object System.Collections.Generic.List[string]
    $probed = New-Object System.Collections.Generic.List[string]
    $urlsToProbe = New-Object System.Collections.Generic.List[string]
    $urlToKey = @{}

    foreach ($key in $defs.Keys) {
        $def = $defs[$key]
        $cached = $null
        if ($state.providers.Contains($key)) { $cached = $state.providers[$key] }
        $expires = ConvertTo-HealthUtcOrNull $cached.expires_at
        $fresh = ($null -ne $expires -and $expires -gt $utc)

        if ($null -ne $fixtures -and $fixtures.PSObject.Properties.Name -contains $key) {
            $fx = $fixtures.$key
            $healthy = [bool]$fx.healthy
            $status = if ($null -ne $fx.http_status) { [int]$fx.http_status } else { $null }
            $reason = if ($fx.reason) { [string]$fx.reason } else { $(if ($healthy) { 'ok' } else { 'unhealthy_fixture' }) }
            $ttl = $(if ($healthy) { $PosTtl } else { $NegTtl })
            $entry = [ordered]@{
                provider       = $def.provider
                maps_to        = $def.maps_to
                url            = $def.url
                healthy        = $healthy
                http_status    = $status
                reason         = $reason
                checked_at     = $nowIso
                expires_at     = (Get-HealthIso $utc.AddSeconds($ttl))
                ttl_sec        = $ttl
                cache          = 'fixture'
            }
            $providersOut[$key] = $entry
            $state.providers[$key] = $entry
            $probed.Add($key)
            continue
        }

        if ($null -ne $fixtures) {
            # fixture mode: do not touch the network for omitted providers
            $entry = [ordered]@{
                provider    = $def.provider
                maps_to     = $def.maps_to
                url         = $def.url
                healthy     = $null
                http_status = $null
                reason      = 'omitted_from_fixture'
                checked_at  = $nowIso
                expires_at  = $null
                ttl_sec     = 0
                cache       = 'fixture'
            }
            $providersOut[$key] = $entry
            continue
        }

        if ($fresh -and -not $Force) {
            $cachedChecked = ConvertTo-HealthUtcOrNull $cached.checked_at
            $checkedIso = $(if ($cachedChecked) { Get-HealthIso $cachedChecked } else { [string]$cached.checked_at })
            $entry = [ordered]@{
                provider       = $def.provider
                maps_to        = $def.maps_to
                url            = [string]$cached.url
                healthy        = $(if ($null -ne $cached.healthy) { [bool]$cached.healthy } else { $false })
                http_status    = $cached.http_status
                reason         = $(if ($cached.reason) { [string]$cached.reason } else { 'cached' })
                checked_at     = $checkedIso
                expires_at     = (Get-HealthIso $expires)
                ttl_sec        = $(if ($null -ne $cached.ttl_sec) { [int]$cached.ttl_sec } else { 0 })
                cache          = 'hit'
            }
            $providersOut[$key] = $entry
            $cacheHits.Add($key)
            continue
        }

        $urlToKey[$def.url] = $key
        $urlsToProbe.Add($def.url)
    }

    if ($urlsToProbe.Count -gt 0) {
        $probeResults = Invoke-ParallelGetProbe -Urls $urlsToProbe.ToArray() -Timeout $Timeout
        foreach ($url in $urlsToProbe) {
            $key = $urlToKey[$url]
            $def = $defs[$key]
            $res = $probeResults[$url]
            $healthy = [bool]$res.healthy
            $ttl = $(if ($healthy) { $PosTtl } else { $NegTtl })
            $entry = [ordered]@{
                provider       = $def.provider
                maps_to        = $def.maps_to
                url            = $def.url
                healthy        = $healthy
                http_status    = $res.http_status
                reason         = [string]$res.reason
                checked_at     = $nowIso
                expires_at     = (Get-HealthIso $utc.AddSeconds($ttl))
                ttl_sec        = $ttl
                cache          = 'miss'
            }
            $providersOut[$key] = $entry
            $state.providers[$key] = $entry
            $probed.Add($key)
        }
    }

    $state.updated_at = $nowIso
    if (-not $NoWrite) {
        try {
            Write-HealthAtomicJson -Path $StatePath -Text ($state | ConvertTo-Json -Depth 20)
        } catch {
            # cache write failure never blocks dispatch; output carries the live result
        }
    }

    return [ordered]@{
        checked_at          = $nowIso
        state_path          = $StatePath
        timeout_sec         = $Timeout
        positive_ttl_sec    = $PosTtl
        negative_ttl_sec    = $NegTtl
        providers           = $providersOut
        cache_hits          = @($cacheHits.ToArray())
        probed              = @($probed.ToArray())
    }
}

if ($MyInvocation.InvocationName -ne '.') {
    $out = Invoke-ProviderHealthProbe `
        -StatePath $HealthStatePath `
        -TimeoutSec $HealthTimeoutSec `
        -PositiveTtlSec $HealthPositiveTtlSec `
        -NegativeTtlSec $HealthNegativeTtlSec `
        -LocalUrl $HealthLocalUrl `
        -RemoteUrl $HealthRemoteUrl `
        -Now $HealthNow `
        -Force:$HealthForce `
        -NoWrite:$HealthNoWrite `
        -FixturePath $HealthFixturePath
    Write-Output ($out | ConvertTo-Json -Depth 20)
    exit 0
}
