<#
.SYNOPSIS
    Offline tests for tools/worker-model-availability-probe.ps1 (T229, #316).

.DESCRIPTION
    Hermetic: every case runs the probe with -Transport mock against temp
    registry / cooldown / audit fixtures - no CLI, no network, no inference.
    Covers: fresh registry rewrite (surgical, untouched entries byte-identical),
    rate limit -> cooldown (schema, clamp, preservation, pruning), provider
    error -> ineligible, provider-wide guard, model-gone confirmation, corrupt
    registry fail-closed, cooling skip / -IgnoreCooldown, local-provider guard,
    dry run, raw CLI-output parsing, corrupt cooldown tolerance, selector
    schema compatibility, and a static no-server-control guard.

    Run with either edition:
      pwsh tools/worker-model-availability-probe-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/worker-model-availability-probe-tests.ps1
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$probeScript = Join-Path $PSScriptRoot 'worker-model-availability-probe.ps1'
$selectScript = Join-Path $PSScriptRoot 'worker-model-select.ps1'

$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'tests\fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$providerRemote = [string]$hostAdapter.providers.remote
$localFull = [string]$hostAdapter.models.resident
$localProvider = ($localFull -split '/')[0]
$localId = ($localFull -split '/')[-1]
function Mid { param([string]$Id) return ($providerRemote + '/' + $Id) }

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function IsoStr($V) {
    if ($V -is [datetime]) { return ([datetime]$V).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
    return [string]$V
}

$work = Join-Path $env:TEMP ('wmap-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$now = '2026-12-21T12:00:00Z'

# Hermetic configured-provider fixture (T1116/#1099): worker-model-select
# validates emitted candidates against opencode.json providers/models and fails
# closed without a usable config. Keep this suite independent of the host config.
$prevModelConfig = $env:OPENCODE_FACTORY_MODEL_CONFIG
$modelCfgFixture = Join-Path $work 'opencode-model-config.json'
$modelCfgObj = @{
    providers = @{
        'opencode-go' = @{ models = @{} }
        'basalt' = @{ models = @{ 'qwen4-local' = @{} } }
        'llama-local' = @{ models = @{ 'qwen3.5-4b' = @{} } }
    }
}
foreach ($mm in @('ok-a','rl-a','cool-a','expired','mg-flaky','mg-gone','other','paid-x','probe-a','qwen4-local','raw-a','raw-b','rl-big','rl-c','rl-keep','rl-none','rl-small')) {
    $modelCfgObj.providers.'opencode-go'.models[$mm] = @{}
}
[System.IO.File]::WriteAllText($modelCfgFixture, ($modelCfgObj | ConvertTo-Json -Depth 10))
$env:OPENCODE_FACTORY_MODEL_CONFIG = $modelCfgFixture
# Hermetic home fixture: keep paid-routing guard budget lookups (opencode sqlite DB)
# away from the real user profile.
$prevUserProfile = $env:USERPROFILE
$env:USERPROFILE = Join-Path $work 'fake-home'
New-Item -ItemType Directory -Force -Path $env:USERPROFILE | Out-Null
$oldVerified = '2026-12-18T00:02:10Z'

function New-EntryBlock {
    param(
        [string]$ModelId,
        [string]$Status = 'eligible',
        [string]$Provider = $providerRemote,
        [string]$Verified = $oldVerified
    )
    return @"
                    {
                        "model_id":  "$ModelId",
                        "provider":  "$Provider",
                        "eligibility_status":  "$Status",
                        "last_verified_at":  "$Verified"
                    }
"@
}

function New-RegistryText {
    param([string[]]$EntryBlocks)
    $joined = $EntryBlocks -join ",`n"
    return @"
{
    "schema_version":  "1.0",
    "generated_at":  "2026-12-18T00:02:10Z",
    "retrieved_at":  "2026-12-18T00:02:10Z",
    "max_age_days":  7,
    "entries":  [
$joined
    ]
}
"@
}

function Write-Registry {
    param([string]$Path, [string[]]$EntryBlocks)
    [System.IO.File]::WriteAllText($Path, (New-RegistryText -EntryBlocks $EntryBlocks))
}

function Write-Mock {
    param([string]$Dir, [string]$ModelId, $Fixture)
    if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Force -Path $Dir | Out-Null }
    [System.IO.File]::WriteAllText((Join-Path $Dir "$ModelId.json"), ($Fixture | ConvertTo-Json -Depth 10 -Compress))
}

function Invoke-ProbeTool {
    param([string[]]$ProbeArgs)
    # convert "-Name value" pairs (and trailing switches) to a splatting hashtable
    $probeParams = @{}
    $i = 0
    while ($i -lt $ProbeArgs.Count) {
        $token = $ProbeArgs[$i]
        if ($token -match '^-(.+)$') {
            $key = $Matches[1]
            if (($i + 1) -lt $ProbeArgs.Count -and $ProbeArgs[$i + 1] -notmatch '^-') {
                $probeParams[$key] = $ProbeArgs[$i + 1]
                $i += 2
            }
            else {
                $probeParams[$key] = $true
                $i += 1
            }
        }
        else { $i += 1 }
    }
    $raw = & $probeScript @probeParams 2>&1 | Out-String
    $code = $LASTEXITCODE
    $json = $null
    try { $json = $raw | ConvertFrom-Json } catch { $json = $null }
    return @{ exit = $code; raw = $raw; json = $json }
}

function Get-ResultFor {
    param($Json, [string]$Model)
    if (-not $Json -or -not $Json.results) { return $null }
    return @($Json.results | Where-Object { $_.model -eq $Model })[0]
}

try {
    # ========================================================================
    Write-Host 'T01. success refreshes last_verified_at; untouched entries keep their bytes'
    $d = Join-Path $work 't01'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $mock = Join-Path $d 'mock'
    $cd = Join-Path $d 'cooldown.json'
    $audit = Join-Path $d 'audit.jsonl'
    $paidBlock = (New-EntryBlock 'paid-x' 'ineligible').TrimEnd()
    Write-Registry $reg @((New-EntryBlock 'probe-a'), (New-EntryBlock 'paid-x' 'ineligible'))
    Write-Mock $mock 'probe-a' @{ outcome = 'ok' }
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', $reg, '-CooldownStatePath', $cd, '-AuditLogPath', $audit, '-Now', $now)
    $regObj = Get-Content -LiteralPath $reg -Raw | ConvertFrom-Json
    $regText = Get-Content -LiteralPath $reg -Raw
    $probeA = @($regObj.entries | Where-Object { $_.model_id -eq 'probe-a' })[0]
    $paid = @($regObj.entries | Where-Object { $_.model_id -eq 'paid-x' })[0]
    Assert 'T01 exit 0' ($r.exit -eq 0) "exit=$($r.exit) out=$($r.raw)"
    Assert 'T01 status ok' ($r.json.status -eq 'ok')
    Assert 'T01 last_verified_at refreshed to now' ((IsoStr $probeA.last_verified_at) -eq $now) "got=$(IsoStr $probeA.last_verified_at)"
    Assert 'T01 ineligible entry untouched' ((IsoStr $paid.last_verified_at) -eq $oldVerified -and $paid.eligibility_status -eq 'ineligible')
    Assert 'T01 untouched entry bytes preserved' ($regText.Contains($paidBlock))
    Assert 'T01 max_age_days preserved' ($regObj.max_age_days -eq 7)
    Assert 'T01 no cooldown file (nothing to cool)' (-not (Test-Path -LiteralPath $cd))
    $auditLines = @(Get-Content -LiteralPath $audit)
    Assert 'T01 audit has model record + run summary' ($auditLines.Count -eq 2) "lines=$($auditLines.Count)"
    $am = $auditLines[0] | ConvertFrom-Json
    $as = $auditLines[1] | ConvertFrom-Json
    Assert 'T01 audit model record' ($am.type -eq 'model_probe' -and $am.model -eq (Mid 'probe-a') -and $am.outcome -eq 'ok' -and $am.action -eq 'registry_refreshed')
    Assert 'T01 audit run summary' ($as.type -eq 'run_summary' -and $as.status -eq 'ok' -and $as.counts.ok -eq 1)

    # ========================================================================
    Write-Host 'T02. rate limit -> cooldown (schema, preservation, pruning)'
    $d = Join-Path $work 't02'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $mock = Join-Path $d 'mock'
    $cd = Join-Path $d 'cooldown.json'
    $audit = Join-Path $d 'audit.jsonl'
    Write-Registry $reg @((New-EntryBlock 'ok-a'), (New-EntryBlock 'rl-a'))
    Write-Mock $mock 'ok-a' @{ outcome = 'ok' }
    Write-Mock $mock 'rl-a' @{ outcome = 'rate_limit'; retry_after_ms = 600000; status = 429; message = 'slow down' }
    [System.IO.File]::WriteAllText($cd, ('{ "schema_version":"1.0","models": { "PROV/other": { "rate_limited_at":"2026-12-21T11:00:00Z","cool_off_until":"2026-12-21T13:30:00Z","source":"session:x","retry_after_ms":0 }, "PROV/expired": { "rate_limited_at":"2026-12-21T10:00:00Z","cool_off_until":"2026-12-21T11:00:00Z","source":"session:y" } } }').Replace('PROV', $providerRemote))
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', $reg, '-CooldownStatePath', $cd, '-AuditLogPath', $audit, '-Now', $now)
    $cdObj = Get-Content -LiteralPath $cd -Raw | ConvertFrom-Json
    $regObj = Get-Content -LiteralPath $reg -Raw | ConvertFrom-Json
    $rlEntry = $cdObj.models."$providerRemote/rl-a"
    $rlReg = @($regObj.entries | Where-Object { $_.model_id -eq 'rl-a' })[0]
    Assert 'T02 exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    Assert 'T02 rl-a cooled 10 min (12:10Z)' ((IsoStr $rlEntry.cool_off_until) -eq '2026-12-21T12:10:00Z') "got=$(IsoStr $rlEntry.cool_off_until)"
    Assert 'T02 cooldown source availability-probe' ($rlEntry.source -eq 'availability-probe')
    Assert 'T02 cooldown retry_after_ms recorded' ([long]$rlEntry.retry_after_ms -eq 600000)
    Assert 'T02 cooldown last_status 429' ([string]$rlEntry.last_status -eq '429')
    Assert 'T02 existing later cooldown preserved' ((IsoStr $cdObj.models."$providerRemote/other".cool_off_until) -eq '2026-12-21T13:30:00Z')
    Assert 'T02 expired cooldown pruned on write' ($null -eq $cdObj.models."$providerRemote/expired")
    Assert 'T02 rate-limited entry last_verified_at unchanged' ((IsoStr $rlReg.last_verified_at) -eq $oldVerified) "got=$(IsoStr $rlReg.last_verified_at)"
    $am = @(Get-Content -LiteralPath $audit)[1] | ConvertFrom-Json
    Assert 'T02 audit records cooldown_marked' ($am.model -eq (Mid 'rl-a') -and $am.outcome -eq 'rate_limited' -and $am.action -eq 'cooldown_marked')

    # ========================================================================
    Write-Host 'T03. rate-limit duration clamp + existing later expiry for the same model'
    $d = Join-Path $work 't03'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $mock = Join-Path $d 'mock'
    $cd = Join-Path $d 'cooldown.json'
    Write-Registry $reg @((New-EntryBlock 'rl-big'), (New-EntryBlock 'rl-small'), (New-EntryBlock 'rl-none'), (New-EntryBlock 'rl-keep'))
    Write-Mock $mock 'rl-big' @{ outcome = 'rate_limit'; retry_after_ms = 99999999 }
    Write-Mock $mock 'rl-small' @{ outcome = 'rate_limit'; retry_after_ms = 5000 }
    Write-Mock $mock 'rl-none' @{ outcome = 'rate_limit' }
    Write-Mock $mock 'rl-keep' @{ outcome = 'rate_limit'; retry_after_ms = 120000 }
    [System.IO.File]::WriteAllText($cd, ('{ "schema_version":"1.0","models": { "PROV/rl-keep": { "rate_limited_at":"2026-12-21T11:45:00Z","cool_off_until":"2026-12-21T13:30:00Z","source":"test","retry_after_ms":0 } } }').Replace('PROV', $providerRemote))
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', $reg, '-CooldownStatePath', $cd, '-AuditLogPath', (Join-Path $d 'audit.jsonl'), '-Now', $now)
    $cdObj = Get-Content -LiteralPath $cd -Raw | ConvertFrom-Json
    Assert 'T03 exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    Assert 'T03 huge retry-after clamped to 1h (13:00Z)' ((IsoStr $cdObj.models."$providerRemote/rl-big".cool_off_until) -eq '2026-12-21T13:00:00Z')
    Assert 'T03 tiny retry-after floors at 60s (12:01Z)' ((IsoStr $cdObj.models."$providerRemote/rl-small".cool_off_until) -eq '2026-12-21T12:01:00Z')
    Assert 'T03 no retry-after => 60 min (13:00Z)' ((IsoStr $cdObj.models."$providerRemote/rl-none".cool_off_until) -eq '2026-12-21T13:00:00Z')
    Assert 'T03 existing later expiry preserved (13:30Z)' ((IsoStr $cdObj.models."$providerRemote/rl-keep".cool_off_until) -eq '2026-12-21T13:30:00Z')

    # ========================================================================
    Write-Host 'T04. provider error -> ineligible; model gone confirmed before condemning'
    $d = Join-Path $work 't04'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $mock = Join-Path $d 'mock'
    Write-Registry $reg @((New-EntryBlock 'pe-ok'), (New-EntryBlock 'pe-bad'), (New-EntryBlock 'mg-gone'), (New-EntryBlock 'mg-flaky'), (New-EntryBlock 'paid-x' 'ineligible'))
    Write-Mock $mock 'pe-ok' @{ outcome = 'ok' }
    Write-Mock $mock 'pe-bad' @{ outcome = 'provider_error'; status = 500; message = 'boom' }
    Write-Mock $mock 'mg-gone' @{ outcome = 'model_gone' }
    Write-Mock $mock 'mg-flaky' @(@{ outcome = 'model_gone' }, @{ outcome = 'ok' })
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', $reg, '-CooldownStatePath', (Join-Path $d 'cooldown.json'), '-AuditLogPath', (Join-Path $d 'audit.jsonl'), '-Now', $now)
    $regObj = Get-Content -LiteralPath $reg -Raw | ConvertFrom-Json
    $byId = @{}
    foreach ($e in $regObj.entries) { $byId[$e.model_id] = $e }
    Assert 'T04 exit 0' ($r.exit -eq 0) "exit=$($r.exit) out=$($r.raw)"
    Assert 'T04 provider-error model marked ineligible' ($byId['pe-bad'].eligibility_status -eq 'ineligible')
    Assert 'T04 provider-error model not refreshed' ((IsoStr $byId['pe-bad'].last_verified_at) -eq $oldVerified)
    Assert 'T04 model-gone marked ineligible after confirmation' ($byId['mg-gone'].eligibility_status -eq 'ineligible')
    $gone = Get-ResultFor $r.json (Mid 'mg-gone')
    Assert 'T04 model-gone attempts = 2' ($gone.attempts -eq 2) "attempts=$($gone.attempts)"
    Assert 'T04 transient 404 then OK stays eligible' ($byId['mg-flaky'].eligibility_status -eq 'eligible' -and (IsoStr $byId['mg-flaky'].last_verified_at) -eq $now)
    $flaky = Get-ResultFor $r.json (Mid 'mg-flaky')
    Assert 'T04 transient 404 attempts = 2' ($flaky.attempts -eq 2) "attempts=$($flaky.attempts)"
    Assert 'T04 ineligible entry never probed' ($null -eq (Get-ResultFor $r.json (Mid 'paid-x')))

    # ========================================================================
    Write-Host 'T05. provider-wide failure leaves the registry alone (fail safe)'
    $d = Join-Path $work 't05'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $mock = Join-Path $d 'mock'
    Write-Registry $reg @((New-EntryBlock 'pw-a'), (New-EntryBlock 'pw-b'))
    Write-Mock $mock 'pw-a' @{ outcome = 'provider_error'; status = 500 }
    Write-Mock $mock 'pw-b' @{ outcome = 'provider_error'; status = 500 }
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', $reg, '-CooldownStatePath', (Join-Path $d 'cooldown.json'), '-AuditLogPath', (Join-Path $d 'audit.jsonl'), '-Now', $now)
    $regObj = Get-Content -LiteralPath $reg -Raw | ConvertFrom-Json
    Assert 'T05 exit 3 (run failed)' ($r.exit -eq 3) "exit=$($r.exit)"
    Assert 'T05 status failed' ($r.json.status -eq 'failed')
    Assert 'T05 registry unchanged (both still eligible)' (@($regObj.entries | Where-Object { $_.eligibility_status -ne 'eligible' }).Count -eq 0)
    Assert 'T05 provider-wide note recorded' ((@($r.json.notes) -join ' ') -match 'provider-wide')

    # ========================================================================
    Write-Host 'T06. corrupt / missing registry fails closed (nothing written)'
    $d = Join-Path $work 't06'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $cd = Join-Path $d 'cooldown.json'
    $audit = Join-Path $d 'audit.jsonl'
    [System.IO.File]::WriteAllText($reg, 'not-json { broken')
    [System.IO.File]::WriteAllText($cd, '{ "sentinel": true }')
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', (Join-Path $d 'mock'), '-RegistryPath', $reg, '-CooldownStatePath', $cd, '-AuditLogPath', $audit, '-Now', $now)
    Assert 'T06 exit 2 (fail closed)' ($r.exit -eq 2) "exit=$($r.exit)"
    Assert 'T06 reason registry_corrupt' ($r.json.reason -eq 'registry_corrupt')
    Assert 'T06 registry text untouched' (([System.IO.File]::ReadAllText($reg)) -eq 'not-json { broken')
    Assert 'T06 cooldown untouched' (([System.IO.File]::ReadAllText($cd)) -eq '{ "sentinel": true }')
    Assert 'T06 no audit record written' (-not (Test-Path -LiteralPath $audit))
    $missing = Join-Path $d 'missing.json'
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', (Join-Path $d 'mock'), '-RegistryPath', $missing, '-CooldownStatePath', $cd, '-AuditLogPath', $audit, '-Now', $now)
    Assert 'T06 missing registry exit 2' ($r.exit -eq 2 -and $r.json.reason -eq 'registry_missing')

    # ========================================================================
    Write-Host 'T07. cooling model skipped; -IgnoreCooldown probes and clears on success'
    $d = Join-Path $work 't07'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $mock = Join-Path $d 'mock'
    $cd = Join-Path $d 'cooldown.json'
    Write-Registry $reg @((New-EntryBlock 'cool-a'))
    [System.IO.File]::WriteAllText($cd, ('{ "schema_version":"1.0","models": { "PROV/cool-a": { "rate_limited_at":"2026-12-21T11:30:00Z","cool_off_until":"2026-12-21T13:00:00Z","source":"test","retry_after_ms":0 } } }').Replace('PROV', $providerRemote))
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', $reg, '-CooldownStatePath', $cd, '-AuditLogPath', (Join-Path $d 'audit.jsonl'), '-Now', $now)
    $regObj = Get-Content -LiteralPath $reg -Raw | ConvertFrom-Json
    $res = Get-ResultFor $r.json (Mid 'cool-a')
    Assert 'T07 exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    Assert 'T07 cooling model skipped (not probed)' ($res.outcome -eq 'skipped_cooling' -and $res.attempts -eq 0) "outcome=$($res.outcome)"
    Assert 'T07 cooling model last_verified_at unchanged' ((IsoStr $regObj.entries[0].last_verified_at) -eq $oldVerified)
    Write-Mock $mock 'cool-a' @{ outcome = 'ok' }
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', $reg, '-CooldownStatePath', $cd, '-AuditLogPath', (Join-Path $d 'audit2.jsonl'), '-Now', $now, '-IgnoreCooldown')
    $regObj = Get-Content -LiteralPath $reg -Raw | ConvertFrom-Json
    $cdObj = Get-Content -LiteralPath $cd -Raw | ConvertFrom-Json
    Assert 'T07 -IgnoreCooldown probes ok' ((Get-ResultFor $r.json (Mid 'cool-a')).outcome -eq 'ok')
    Assert 'T07 success refreshes last_verified_at' ((IsoStr $regObj.entries[0].last_verified_at) -eq $now)
    Assert 'T07 success clears the cooldown entry' ($null -eq $cdObj.models."$providerRemote/cool-a")

    # ========================================================================
    Write-Host 'T08. local-provider entries are never probed'
    $d = Join-Path $work 't08'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $mock = Join-Path $d 'mock'
    Write-Registry $reg @((New-EntryBlock $localId 'eligible' $localProvider), (New-EntryBlock 'go-ok'))
    Write-Mock $mock 'go-ok' @{ outcome = 'ok' }
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', $reg, '-CooldownStatePath', (Join-Path $d 'cooldown.json'), '-AuditLogPath', (Join-Path $d 'audit.jsonl'), '-Now', $now)
    $regObj = @(Get-Content -LiteralPath $reg -Raw | ConvertFrom-Json).entries
    $local = @($regObj | Where-Object { $_.model_id -eq $localId })[0]
    $res = Get-ResultFor $r.json (Mid $localId)
    Assert 'T08 exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    Assert 'T08 local model skipped' ($res.outcome -eq 'skipped_local' -and $res.action -eq 'none')
    Assert 'T08 local model last_verified_at unchanged' ((IsoStr $local.last_verified_at) -eq $oldVerified)

    # ========================================================================
    Write-Host 'T09. -DryRun writes nothing'
    $d = Join-Path $work 't09'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $mock = Join-Path $d 'mock'
    $cd = Join-Path $d 'cooldown.json'
    $audit = Join-Path $d 'audit.jsonl'
    Write-Registry $reg @((New-EntryBlock 'dry-a'))
    Write-Mock $mock 'dry-a' @{ outcome = 'ok' }
    $before = [System.IO.File]::ReadAllText($reg)
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', $reg, '-CooldownStatePath', $cd, '-AuditLogPath', $audit, '-Now', $now, '-DryRun')
    Assert 'T09 exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    Assert 'T09 dry_run reported' ($r.json.dry_run -eq $true)
    Assert 'T09 registry unchanged' (([System.IO.File]::ReadAllText($reg)) -eq $before)
    Assert 'T09 no cooldown written' (-not (Test-Path -LiteralPath $cd))
    Assert 'T09 no audit written' (-not (Test-Path -LiteralPath $audit))

    # ========================================================================
    Write-Host 'T10. raw CLI output parsing (HTTP line prefix, status-only 429, garbage)'
    $d = Join-Path $work 't10'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $mock = Join-Path $d 'mock'
    Write-Registry $reg @((New-EntryBlock 'raw-a'), (New-EntryBlock 'raw-b'))
    $rawBody = ('HTTP 429 Too Many Requests' + "`n" + '{"_tag":"ProviderRequestError","providerID":"PROV","reason":"unknown","message":"Too many requests","status":429}').Replace('PROV', $providerRemote)
    Write-Mock $mock 'raw-a' @{ output = $rawBody; exit_code = 1 }
    Write-Mock $mock 'raw-b' @{ output = 'opencode.exe : something exploded'; exit_code = 1 }
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', $reg, '-CooldownStatePath', (Join-Path $d 'cooldown.json'), '-AuditLogPath', (Join-Path $d 'audit.jsonl'), '-Now', $now)
    Assert 'T10 status-only 429 -> rate_limited' ((Get-ResultFor $r.json (Mid 'raw-a')).outcome -eq 'rate_limited')
    Assert 'T10 garbage output -> transport_error' ((Get-ResultFor $r.json (Mid 'raw-b')).outcome -eq 'transport_error')
    Assert 'T10 partial run exit 1' ($r.exit -eq 1 -and $r.json.status -eq 'partial') "exit=$($r.exit) status=$($r.json.status)"

    # ========================================================================
    Write-Host 'T11. no eligible targets: clean no-op run'
    $d = Join-Path $work 't11'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $cd = Join-Path $d 'cooldown.json'
    $audit = Join-Path $d 'audit.jsonl'
    Write-Registry $reg @((New-EntryBlock 'paid-x' 'ineligible'))
    $before = [System.IO.File]::ReadAllText($reg)
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', (Join-Path $d 'mock'), '-RegistryPath', $reg, '-CooldownStatePath', $cd, '-AuditLogPath', $audit, '-Now', $now)
    Assert 'T11 exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    Assert 'T11 zero targets' ($r.json.counts.targets -eq 0)
    Assert 'T11 registry unchanged' (([System.IO.File]::ReadAllText($reg)) -eq $before)
    Assert 'T11 no cooldown written' (-not (Test-Path -LiteralPath $cd))
    Assert 'T11 audit has only the run summary' (@(Get-Content -LiteralPath $audit).Count -eq 1)

    # ========================================================================
    Write-Host 'T12. corrupt cooldown state is tolerated (reset, then rewritten)'
    $d = Join-Path $work 't12'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $reg = Join-Path $d 'registry.json'
    $mock = Join-Path $d 'mock'
    $cd = Join-Path $d 'cooldown.json'
    Write-Registry $reg @((New-EntryBlock 'rl-c'))
    Write-Mock $mock 'rl-c' @{ outcome = 'rate_limit'; retry_after_ms = 60000 }
    [System.IO.File]::WriteAllText($cd, 'not-json')
    $r = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', $reg, '-CooldownStatePath', $cd, '-AuditLogPath', (Join-Path $d 'audit.jsonl'), '-Now', $now)
    $cdObj = Get-Content -LiteralPath $cd -Raw | ConvertFrom-Json
    Assert 'T12 exit 0' ($r.exit -eq 0) "exit=$($r.exit)"
    Assert 'T12 cooldown warning noted' ((@($r.json.notes) -join ' ') -match 'unreadable')
    Assert 'T12 cooldown rewritten with the new entry' ((IsoStr $cdObj.models."$providerRemote/rl-c".cool_off_until) -eq '2026-12-21T12:01:00Z')

    # ========================================================================
    Write-Host 'T13. selector honors the probe-written cooldown (schema compatibility)'
    $d = Join-Path $work 't13'; New-Item -ItemType Directory -Force -Path $d | Out-Null
    $regDir = Join-Path $d 'reg'
    New-Item -ItemType Directory -Force -Path $regDir | Out-Null
    Write-Registry (Join-Path $regDir 'infinite-quota-registry.json') @((New-EntryBlock 'ok-a'), (New-EntryBlock 'rl-a'))
    [System.IO.File]::WriteAllText((Join-Path $regDir 'cheaper-models-audit.json'), '{ "schema_version":"1.0","audit_at":"2026-12-18T00:02:10Z","max_age_days":7,"top_three":[] }')
    $mock = Join-Path $d 'mock'
    $cd = Join-Path $d 'cooldown.json'
    Write-Mock $mock 'ok-a' @{ outcome = 'ok' }
    Write-Mock $mock 'rl-a' @{ outcome = 'rate_limit'; retry_after_ms = 600000 }
    $null = Invoke-ProbeTool @('-Transport', 'mock', '-MockDir', $mock, '-RegistryPath', (Join-Path $regDir 'infinite-quota-registry.json'), '-CooldownStatePath', $cd, '-AuditLogPath', (Join-Path $d 'audit.jsonl'), '-Now', $now)
    $selRaw = & $selectScript -RegistryDir $regDir -CooldownStatePath $cd -RotationStatePath (Join-Path $d 'rot.json') -SkipLocalProbe -Now $now 2>&1 | Out-String
    $sel = $selRaw | ConvertFrom-Json
    Assert 'T13 selector runs' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE out=$selRaw"
    Assert 'T13 selector selects the non-cooled model' ($sel.selected_model -eq (Mid 'ok-a')) "got=$($sel.selected_model)"
    Assert 'T13 cooled model absent from chain' ((@($sel.fallback_chain) -join ',') -notmatch 'rl-a')
    Assert 'T13 selector reports the active cooldown' (@($sel.cooldown_state.active) -contains (Mid 'rl-a'))

    # ========================================================================
    Write-Host 'T14. static guard: the probe never controls inference servers'
    $probeText = [System.IO.File]::ReadAllText($probeScript)
    $residentServiceName = (@('Bas', 'alt') -join '') + '-Ada'
    foreach ($forbidden in @('8080', '/v1/load', '/v1/unload', 'Stop-Process', 'Stop-Service', 'Restart-Service', $residentServiceName)) {
        Assert "T14 no '$forbidden' in the probe" (-not $probeText.Contains($forbidden))
    }
}
finally {
    $env:OPENCODE_FACTORY_MODEL_CONFIG = $prevModelConfig
    $env:USERPROFILE = $prevUserProfile
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "PASS=$($script:Pass) FAIL=$($script:Fail)"
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }
