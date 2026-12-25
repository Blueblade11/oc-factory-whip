<#
.SYNOPSIS
    Periodic audit tool for the worker model allocation registries (T075, #161).

.DESCRIPTION
    Refreshes docs/registries/worker-models/{infinite-quota-registry.json,cheaper-models-audit.json}
    from a provider models endpoint (+ docs page), writes a timestamped
    snapshot under snapshots/, atomically. Also supports -Check/-Status read-only
    freshness reports.

    Portable by default: this tool names NO provider, endpoint or model. The
    endpoint comes from -ModelsUrl/-DocsUrl (or the host profile keys
    registry.models_url / registry.docs_url / registry.provider), and entries
    are labelled with -ProviderId (entries without one fall back to the
    registry-level "provider").

.PARAMETER RegistryDir
    Registry directory. Default: docs/registries/worker-models (repo-relative).

.PARAMETER ModelsUrl
    Models endpoint (e.g. https://<provider-host>/v1/models). Required for a
    live refresh unless -ModelsFixturePath is given; also recorded in the
    registry source_urls.

.PARAMETER DocsUrl
    Docs page used for best-effort corroboration (optional).

.PARAMETER ProviderId
    Provider label written on each entry and at registry level (e.g. the
    provider id used in "<provider>/<model>" dispatch ids). Optional.

.PARAMETER HostProfilePath
    Host profile JSON supplying registry.models_url / registry.docs_url /
    registry.provider when the explicit parameters are omitted. Same
    resolution order as worker-model-select.ps1 (-HostProfilePath,
    $env:OPENCODE_FACTORY_HOST_PROFILE, docs/host-profiles, live state,
    installed adapter).

.PARAMETER Now
    Injectable UTC time (ISO) for tests.

.PARAMETER TimeoutSec
    HTTP timeout. Default 30.

.PARAMETER MaxAgeDays
    Override max age (0 = use registry/existing or 7).

.PARAMETER ModelsFixturePath
    Offline fixture for models JSON.

.PARAMETER DocsFixturePath
    Offline fixture for docs HTML.

.PARAMETER Check
    Read-only freshness report.

.PARAMETER Status
    Alias of -Check.
#>
[CmdletBinding()]
param(
    [string]$RegistryDir = 'docs/registries/worker-models',
    [string]$ModelsUrl = '',
    [string]$DocsUrl = '',
    [string]$ProviderId = '',
    [string]$HostProfilePath = $null,
    [string]$Now = $null,
    [int]$TimeoutSec = 30,
    [int]$MaxAgeDays = 0,
    [string]$ModelsFixturePath = $null,
    [string]$DocsFixturePath = $null,
    [switch]$Check,
    [switch]$Status
)

$ErrorActionPreference = 'Stop'

function Get-UtcNow {
    if ($Now) {
        return [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    }
    return [DateTime]::UtcNow
}

function Iso([DateTime]$d) { $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }

function Read-JsonFile([string]$p) {
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    $raw = [System.IO.File]::ReadAllText($p)
    return $raw | ConvertFrom-Json
}

function Write-AtomicJson([string]$path, $obj) {
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = Join-Path $dir (".tmp-" + [guid]::NewGuid().ToString('N') + ".json")
    $json = $obj | ConvertTo-Json -Depth 20
    # validate
    $json | ConvertFrom-Json | Out-Null
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

# resolve registry dir relative to CWD if needed
if (-not [System.IO.Path]::IsPathRooted($RegistryDir)) {
    $RegistryDir = Join-Path (Get-Location).Path $RegistryDir
}
$infPath = Join-Path $RegistryDir 'infinite-quota-registry.json'
$cheapPath = Join-Path $RegistryDir 'cheaper-models-audit.json'
$snapDir = Join-Path $RegistryDir 'snapshots'

# host profile: supplies the provider/endpoint identity when not passed explicitly
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
$profilePath = $HostProfilePath
if (-not $profilePath -and $env:OPENCODE_FACTORY_HOST_PROFILE) { $profilePath = [string]$env:OPENCODE_FACTORY_HOST_PROFILE }
if (-not $profilePath) {
    $homeDir = $HOME
    if ([string]::IsNullOrWhiteSpace($homeDir)) { $homeDir = [Environment]::GetFolderPath('UserProfile') }
    $profileCandidates = @((Join-Path $repoRoot 'docs\host-profiles\host-profile.json'), (Join-Path $repoRoot 'orchestration\state\host-profile.json'))
    if (-not [string]::IsNullOrWhiteSpace($homeDir)) {
        $profileCandidates += (Join-Path $homeDir '.config\opencode\adapters\worker-model-host-profile.json')
    }
    foreach ($candidate in $profileCandidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { $profilePath = $candidate; break }
    }
}
if ($profilePath -and (Test-Path -LiteralPath $profilePath -PathType Leaf) -and (-not $ModelsUrl -or -not $DocsUrl -or -not $ProviderId)) {
    try {
        $hostProfile = [System.IO.File]::ReadAllText($profilePath) | ConvertFrom-Json
        $registryCfg = $hostProfile.registry
        if ($registryCfg) {
            if (-not $ModelsUrl -and $registryCfg.models_url) { $ModelsUrl = [string]$registryCfg.models_url }
            if (-not $DocsUrl -and $registryCfg.docs_url) { $DocsUrl = [string]$registryCfg.docs_url }
            if (-not $ProviderId -and $registryCfg.provider) { $ProviderId = [string]$registryCfg.provider }
        }
    } catch {
        Write-Warning "host profile unreadable ($profilePath): $($_.Exception.Message)"
    }
}
$sourceUrls = @($ModelsUrl, $DocsUrl) | Where-Object { $_ }

$utc = Get-UtcNow
$stamp = $utc.ToString('yyyyMMddTHHmmssZ')

# load existing for max age default
$existingInf = Read-JsonFile $infPath
$existingCheap = Read-JsonFile $cheapPath
if ($MaxAgeDays -le 0) {
    if ($existingInf -and $existingInf.max_age_days) { $MaxAgeDays = [int]$existingInf.max_age_days }
    elseif ($existingCheap -and $existingCheap.max_age_days) { $MaxAgeDays = [int]$existingCheap.max_age_days }
    else { $MaxAgeDays = 7 }
}

# --- CHECK mode ---
if ($Check -or $Status) {
    $report = [ordered]@{}
    $report.checked_at = Iso $utc
    $report.max_age_days = $MaxAgeDays
    $stale = $false
    if ($existingInf) {
        $infEntries = @($existingInf.entries)
        $freshCount = 0
        foreach ($e in $infEntries) {
            $ts = $e.last_verified_at
            if (-not $ts) { $ts = $e.retrieved_at }
            $age = if ($ts) { ($utc - [DateTime]::Parse($ts, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)).TotalDays } else { 9999 }
            if ($age -le $MaxAgeDays -and $e.eligibility_status -eq 'eligible') { $freshCount++ }
            if ($age -gt $MaxAgeDays) { $stale = $true }
        }
        $report.infinite_quota = [ordered]@{ entries = $infEntries.Count; fresh_eligible = $freshCount; stale = $stale }
    } else {
        $report.infinite_quota = [ordered]@{ entries = 0; fresh_eligible = 0; stale = $true; missing = $true }
        $stale = $true
    }
    if ($existingCheap) {
        $auditTs = $existingCheap.audit_at
        $age = if ($auditTs) { ($utc - [DateTime]::Parse($auditTs, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)).TotalDays } else { 9999 }
        $cheapStale = $age -gt $MaxAgeDays
        if ($cheapStale) { $stale = $true }
        $report.cheaper_audit = [ordered]@{ audit_at = $auditTs; age_days = [math]::Round($age,2); stale = $cheapStale; top_three = @($existingCheap.top_three).Count }
    } else {
        $report.cheaper_audit = [ordered]@{ missing = $true; stale = $true }
        $stale = $true
    }
    $report.stale = $stale
    $report | ConvertTo-Json -Depth 10
    if ($stale) { exit 2 } else { exit 0 }
}

# --- REFRESH mode ---
# fetch models
try {
    if ($ModelsFixturePath) {
        $modelsRaw = [System.IO.File]::ReadAllText($ModelsFixturePath)
    } elseif ($ModelsUrl) {
        $resp = Invoke-WebRequest -Uri $ModelsUrl -UseBasicParsing -TimeoutSec $TimeoutSec
        $modelsRaw = $resp.Content
    } else {
        throw "no models endpoint configured: pass -ModelsUrl, a host profile registry.models_url, or -ModelsFixturePath"
    }
    $modelsObj = $modelsRaw | ConvertFrom-Json
} catch {
    Write-Error "Failed to fetch models: $_"
    exit 1
}
if (-not $modelsObj.data) {
    Write-Error "Invalid models payload: missing data"
    exit 1
}

# fetch docs (best effort for corroboration)
$docsText = ''
try {
    if ($DocsFixturePath) {
        $docsText = [System.IO.File]::ReadAllText($DocsFixturePath)
    } elseif ($DocsUrl) {
        $dresp = Invoke-WebRequest -Uri $DocsUrl -UseBasicParsing -TimeoutSec $TimeoutSec
        $docsText = $dresp.Content
    }
} catch {
    $docsText = ''
}

$retrievedIso = Iso $utc

# Build infinite quota entries
$infEntries = @()
foreach ($m in $modelsObj.data) {
    $id = $m.id
    $type = $m.type
    $inPrice = $null
    $outPrice = $null
    function Get-Nested($obj, [string[]]$path) {
        $cur = $obj
        foreach ($p in $path) {
            if ($null -eq $cur) { return $null }
            if ($cur.PSObject.Properties.Name -contains $p) { $cur = $cur.$p } else { return $null }
        }
        return $cur
    }
    $inNode = Get-Nested $m @('cost','text','input')
    $hasIn = ($null -ne $inNode) -and ($inNode.PSObject.Properties.Name -contains 'price')
    $inPrice = if ($hasIn) { [double]$inNode.price } else { $null }
    $outNode = Get-Nested $m @('cost','text','output')
    $hasOut = ($null -ne $outNode) -and ($outNode.PSObject.Properties.Name -contains 'price')
    $outPrice = if ($hasOut) { [double]$outNode.price } else { $null }
    $goNode = Get-Nested $m @('go')
    $hasMu = ($null -ne $goNode) -and ($goNode.PSObject.Properties.Name -contains 'monthly_usage')
    $mu = if ($hasMu) { $goNode.monthly_usage } else { 'MISSING' }

    $isChat = ($type -eq 'chat')
    $free = $false
    $reason = ''
    if (-not $isChat) {
        $reason = "non-chat type ($type) - not eligible for worker grunt work"
    } elseif ($null -eq $inPrice -or $null -eq $outPrice) {
        $reason = "missing pricing - fail closed"
    } elseif ($inPrice -ne 0 -or $outPrice -ne 0) {
        $reason = "non-zero cost (input=$inPrice output=$outPrice per 1M) - limited/paid"
    } elseif ($null -ne $mu) {
        $reason = "finite monthly_usage allowance - limited quota"
    } else {
        $free = $true
    }

    # docs corroboration (optional, not required for eligibility)
    $docQuote = $null
    if ($docsText -and $docsText -match [regex]::Escape($m.name)) {
        # attempt to capture a nearby 'Free' mention; best-effort
        $docQuote = "docs mention $($m.name)"
    }

    $eligStatus = if ($free) { 'eligible' } else { 'ineligible' }
    $caveats = @()
    if ($m.go.training -eq $true) { $caveats += 'training may use request data' }
    if ($m.go.zdr -eq $false) { $caveats += 'not zero-data-retention' }
    if ($m.go.limited_regions) { $caveats += "limited_regions: $($m.go.limited_regions -join ',')" }
    if ($m.status) { $caveats += "status: $($m.status)" }
    if ($reason) { $caveats += $reason }

    $entry = [ordered]@{
        model_id = $id
        provider = $(if ($ProviderId) { $ProviderId } else { $null })
        type = $type
        eligibility_status = $eligStatus
        cost_input_per_1m = $inPrice
        cost_output_per_1m = $outPrice
        monthly_usage = $mu
        source_urls = @($sourceUrls)
        evidence = if ($free) { "cost.text.input.price=$inPrice, cost.text.output.price=$outPrice, go.monthly_usage=null (unlimited/free tier)" } else { $reason }
        retrieved_at = $retrievedIso
        last_verified_at = $retrievedIso
        caveats = $caveats
        docs_corroboration = $docQuote
    }
    $infEntries += $entry
}

$infReg = [ordered]@{
    schema_version = '1.0'
    provider = $(if ($ProviderId) { $ProviderId } else { $null })
    generated_at = $retrievedIso
    retrieved_at = $retrievedIso
    max_age_days = $MaxAgeDays
    source_urls = @($sourceUrls)
    entries = $infEntries
}

# Build cheaper ranking (paid chat models only)
$candidates = @()
foreach ($m in $modelsObj.data) {
    if ($m.type -ne 'chat') { continue }
    $inPrice = $null; $outPrice = $null
    function Get-Nested($obj, [string[]]$path) {
        $cur = $obj
        foreach ($p in $path) {
            if ($null -eq $cur) { return $null }
            if ($cur.PSObject.Properties.Name -contains $p) { $cur = $cur.$p } else { return $null }
        }
        return $cur
    }
    $inNode = Get-Nested $m @('cost','text','input')
    $hasIn = ($null -ne $inNode) -and ($inNode.PSObject.Properties.Name -contains 'price')
    $inPrice = if ($hasIn) { [double]$inNode.price } else { $null }
    $outNode = Get-Nested $m @('cost','text','output')
    $hasOut = ($null -ne $outNode) -and ($outNode.PSObject.Properties.Name -contains 'price')
    $outPrice = if ($hasOut) { [double]$outNode.price } else { $null }
    $goNode = Get-Nested $m @('go')
    $hasMu = ($null -ne $goNode) -and ($goNode.PSObject.Properties.Name -contains 'monthly_usage')
    $mu = if ($hasMu) { $goNode.monthly_usage } else { 'MISSING' }
    # exclude free tier-1
    $isFree = ($inPrice -eq 0 -and $outPrice -eq 0 -and $null -eq $mu)
    if ($isFree) { continue }
    # exclude contradictory/ambiguous zero-cost limited models
    if ($inPrice -eq 0 -and $outPrice -eq 0) { continue }
    if ($null -eq $inPrice -or $null -eq $outPrice) { continue }
    # exclude ambiguous (null monthly_usage but non-zero price? treat as paid-without-allowance; keep? spec says exclude non-zero ambiguous pricing; monthly_usage null with price>0 is ambiguous -> exclude)
    if ($null -eq $mu) { continue }
    $candidates += [ordered]@{
        model_id = $m.id
        provider = $(if ($ProviderId) { $ProviderId } else { $null })
        in_price = $inPrice
        out_price = $outPrice
        context = [int]$m.limit.context
        tools = [bool]$m.capabilities.tools.supported
        reasoning = [bool]$m.capabilities.reasoning
        structured = [bool]$m.capabilities.structured_output
        monthly_usage = $mu
        training = $m.go.training
        zdr = $m.go.zdr
        limited_regions = $m.go.limited_regions
        status = $m.status
    }
}

# score: lower cost better; capability/context/reliability boost
# composite sort key: cost (in+3*out) asc, then context desc, then monthly_usage (go) desc, then tools/reasoning
$ranked = $candidates | Sort-Object -Property @{Expression={ $_.in_price + 3*$_.out_price }; Ascending=$true}, @{Expression={ -$_.context }; Ascending=$true}, @{Expression={ -($_.monthly_usage.go) }; Ascending=$true}

$top3 = @()
$rank = 1
foreach ($c in $ranked | Select-Object -First 3) {
    $top3 += [ordered]@{
        rank = $rank++
        model_id = $c.model_id
        provider = $c.provider
        pricing_evidence = [ordered]@{
            input_per_1m = $c.in_price
            output_per_1m = $c.out_price
            source_url = $ModelsUrl
        }
        capability_assessment = [ordered]@{
            tools = $c.tools
            reasoning = $c.reasoning
            structured_output = $c.structured
        }
        context_capacity = $c.context
        reliability_notes = "monthly_usage allowance: go=$($c.monthly_usage.go), go-plus=$($c.monthly_usage.'go-plus'), go-teams=$($c.monthly_usage.'go-teams'); training=$($c.training); zdr=$($c.zdr); limited_regions=$($c.limited_regions); status=$($c.status)"
        source_urls = @($sourceUrls)
        audited_at = $retrievedIso
    }
}

$cheapReg = [ordered]@{
    schema_version = '1.0'
    audit_at = $retrievedIso
    max_age_days = $MaxAgeDays
    criteria = [ordered]@{
        rubric = 'Paid chat models only; exclude free (tier-1) models, decision/embedding types, and models with missing/ambiguous pricing or monthly_usage. Ranked by composite: cost (input + 3*output per 1M) ascending, then context capacity descending, then monthly usage allowance descending, then tool/reasoning/structured capability. Top 3 selected.'
    }
    top_three = $top3
    considered_count = $candidates.Count
}

# write atomically
Write-AtomicJson $infPath $infReg
Write-AtomicJson $cheapPath $cheapReg

# snapshot (never overwrite)
if (-not (Test-Path -LiteralPath $snapDir)) { New-Item -ItemType Directory -Force -Path $snapDir | Out-Null }
$snapInf = Join-Path $snapDir "$stamp-infinite-quota.json"
$snapCheap = Join-Path $snapDir "$stamp-cheaper-models.json"
if (-not (Test-Path -LiteralPath $snapInf)) { Write-AtomicJson $snapInf $infReg }
if (-not (Test-Path -LiteralPath $snapCheap)) { Write-AtomicJson $snapCheap $cheapReg }

Write-Output (ConvertTo-Json -InputObject @{ status='refreshed'; snapshot_stamp=$stamp; infinite_entries=$infEntries.Count; cheaper_top3=@($top3 | ForEach-Object { $_.model_id }) } -Compress)
exit 0
