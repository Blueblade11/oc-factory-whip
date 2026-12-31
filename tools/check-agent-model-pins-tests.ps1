#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/check-agent-model-pins.ps1 + dispatch-gate.ps1
    agent-pin override integration (T1115 / #1098, D-254).

.DESCRIPTION
    Fixture configs + fixture registry only: the live opencode.json is NEVER
    read or written by these tests (its SHA-256 is only hashed before/after to
    prove the suite did not touch it), and the gate is always invoked with
    injected fixture paths + hermetic owner/turbo/load fixtures.

    Covers:
      A. committed allow-list registry (docs/registries/agent-model-pins-allowlist.json)
      B. check mode: clean exit 0, allow-listed exit 0, non-allow-listed exit 1,
         malformed JSON / duplicate keys / non-string model exit 1 (fail closed),
         registry missing/malformed exit 1, usage exit 2, read-only
      C. -Fix / --Fix: removes offending model keys with timestamped backup +
         valid JSON + read-back; idempotent no-op on clean config; refuses
         malformed/duplicate configs
      D. dispatch-gate integration: fail-closed BLOCK (exit 3) while a
         non-allow-listed pin exists (even with -DispatchExempt), BLOCK on
         malformed config / missing guard / missing registry, GO on clean
         fixture, advisory (non-blocking) when an allow-listed pin differs
         from the requested dispatch model

    Run with either edition:
      pwsh -NoProfile -File tools/check-agent-model-pins-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/check-agent-model-pins-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$guard = Join-Path $PSScriptRoot 'check-agent-model-pins.ps1'
$gate = Join-Path $PSScriptRoot 'dispatch-gate.ps1'
$repoRegistry = Join-Path (Split-Path -Parent $PSScriptRoot) 'docs/registries/agent-model-pins-allowlist.json'
if (-not (Test-Path -LiteralPath $guard -PathType Leaf)) { throw "guard not found: $guard" }
if (-not (Test-Path -LiteralPath $gate -PathType Leaf)) { throw "gate not found: $gate" }

$hostExe = (Get-Process -Id $PID).Path
if ([string]::IsNullOrWhiteSpace($hostExe)) { throw 'cannot determine current PowerShell host executable' }

$script:pass = 0
$script:fail = 0
$script:failures = New-Object System.Collections.Generic.List[string]
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else {
        $script:fail++
        $script:failures.Add($Name) | Out-Null
        Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red
    }
}

function Get-Sha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
function Write-Fixture {
    param([string]$Path, [string]$Text, [switch]$Bom)
    $bytes = if ($Bom) { (New-Object System.Text.UTF8Encoding($true)).GetBytes($Text) } else { $utf8NoBom.GetBytes($Text) }
    [System.IO.File]::WriteAllBytes($Path, $bytes)
}

$work = Join-Path $env:TEMP ('check-agent-model-pins-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# -------------------------------------------------------------------------
# Live config: hash only (proof of non-interference), never read/write it.
# -------------------------------------------------------------------------
$liveConfig = $null
$liveHome = $HOME
if ([string]::IsNullOrEmpty($liveHome)) { $liveHome = [Environment]::GetFolderPath('UserProfile') }
$liveCandidate = Join-Path $liveHome '.config/opencode/opencode.json'
if (Test-Path -LiteralPath $liveCandidate -PathType Leaf) { $liveConfig = $liveCandidate }
$liveBefore = if ($null -ne $liveConfig) { Get-Sha256 $liveConfig } else { $null }

# -------------------------------------------------------------------------
# Fixture allow-list registry (hermetic; matches the fixture config pins).
# -------------------------------------------------------------------------
$fixtureRegistry = Join-Path $work 'fixture-registry.json'
$fixtureRegistryJson = @'
{
  "schema": 1,
  "description": "hermetic fixture registry for check-agent-model-pins-tests",
  "entries": [
    { "agent": "build", "model": "commandcode/deepseek/deepseek-v4.1-flash", "reason": "fixture approved", "owner_date": "2026-12-30", "approved_by": "fixture" },
    { "agent": "title", "model": "commandcode/recursive/flint-v1.1:free", "reason": "fixture approved", "owner_date": "2026-12-30", "approved_by": "fixture" }
  ]
}
'@
Write-Fixture -Path $fixtureRegistry -Text $fixtureRegistryJson

function Invoke-Guard {
    param([string[]]$ArgList, [string]$StderrFile = '')
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        if ([string]::IsNullOrWhiteSpace($StderrFile)) {
            $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard @ArgList 2>$null | Out-String
        }
        else {
            $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard @ArgList 2>$StderrFile | Out-String
        }
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $eap }
    $parsed = $null
    if (-not [string]::IsNullOrWhiteSpace($out)) {
        try { $parsed = $out | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null }
    }
    return @{ Code = [int]$code; Out = $out; Json = $parsed }
}

function Invoke-GuardJson {
    # Uses -Json (pure JSON stdout, human summary on stderr).
    param([string]$ConfigPath, [string]$RegistryPath, [switch]$Fix)
    $a = @('-ConfigPath', $ConfigPath, '-RegistryPath', $RegistryPath, '-Json')
    if ($Fix) { $a += '-Fix' }
    return (Invoke-Guard -ArgList $a)
}

$script:fixtureSeq = 0
function New-FixtureFile {
    param([string]$Text, [switch]$Bom, [string]$Label = 'cfg')
    $script:fixtureSeq++
    $p = Join-Path $work ("{0}-{1:D2}.json" -f $Label, $script:fixtureSeq)
    Write-Fixture -Path $p -Text $Text -Bom:$Bom
    return $p
}

function Invoke-Gate {
    param([string[]]$ArgList)
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $errFile = Join-Path $work ("gate-stderr-{0}.txt" -f ([guid]::NewGuid().ToString('N').Substring(0, 6)))
    try {
        $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate @ArgList 2>$errFile | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $eap }
    $parsed = $null
    if (-not [string]::IsNullOrWhiteSpace($out)) {
        try { $parsed = $out | ConvertFrom-Json -ErrorAction Stop } catch { $parsed = $null }
    }
    $err = ''
    if (Test-Path -LiteralPath $errFile) {
        try { $err = [System.IO.File]::ReadAllText($errFile) } catch { $err = '' }
    }
    return @{ Code = [int]$code; Out = $out; Json = $parsed; Err = $err }
}

# ---- gate hermetic fixtures (owner lease + turbo OFF + injected load) ----
$prevOwnerStatePath = $env:HARNESS_OWNER_STATE_PATH
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$ownerFixture = Join-Path $work 'owner-live.json'
$ownerNow = (Get-Date).ToUniversalTime().ToString('o')
$ownerJson = [ordered]@{ sessionID = 'check-agent-model-pins-tests'; host = [System.Environment]::MachineName; pid = 0; acquiredAt = $ownerNow; heartbeatAt = $ownerNow } | ConvertTo-Json
Write-Fixture -Path $ownerFixture -Text $ownerJson
$env:HARNESS_OWNER_STATE_PATH = $ownerFixture
$env:OPENCODE_SESSION_ID = 'check-agent-model-pins-tests'
$turboOff = Join-Path $work 'dispatch-turbo-off.json'
Write-Fixture -Path $turboOff -Text "{`n  `"turbo_enabled`": false,`n  `"reason`": `"hermetic check-agent-model-pins test fixture`",`n  `"set_at`": null`n}`n"
$noDriftGuard = Join-Path $work 'no-such-drift-guard.ps1'
$gateNow = '2026-12-30T10:00:00Z'
$script:gateSeq = 0

function Invoke-GateFixture {
    param(
        [string]$ConfigPath,
        [string]$RegistryPath = $fixtureRegistry,
        [string]$GuardPath = $guard,
        [string[]]$Extra = @(),
        [switch]$OmitRegistry,
        [switch]$OmitConfig
    )
    $script:gateSeq++
    $statePath = Join-Path $work ("gate-state-{0:D3}.json" -f $script:gateSeq)
    $a = @(
        '-ModelDriftGuardPath', $noDriftGuard,
        '-TurboPolicyPath', $turboOff,
        '-AgentPinGuardPath', $GuardPath,
        '-StatePath', $statePath, '-NoRecord',
        '-Now', $gateNow,
        '-CpuPercent', '10', '-WaveThreads', '10', '-WaveProcs', '1', '-LogicalCpus', '16',
        '-Json'
    )
    if (-not $OmitConfig) { $a += @('-AgentPinConfigPath', $ConfigPath) }
    if ($OmitRegistry) {
        $a += @('-AgentPinRegistryPath', (Join-Path $work 'no-such-registry.json'))
    }
    else {
        $a += @('-AgentPinRegistryPath', $RegistryPath)
    }
    if (@($Extra).Count -gt 0) { $a += $Extra }
    return (Invoke-Gate -ArgList $a)
}

# ---- config text templates ----
$cfgCleanTwo = @'
{
  "$schema": "https://opencode.ai/config.json",
  "default_agent": "orchestrator",
  "model": "basalt/qwen4-local",
  "agents": {
    "build": { "description": "build agent", "model": "commandcode/deepseek/deepseek-v4.1-flash" },
    "general": { "description": "no pin here" },
    "title": { "model": "commandcode/recursive/flint-v1.1:free" }
  }
}
'@

$cfgCleanNoAgents = @'
{
  "model": "basalt/qwen4-local",
  "small_model": "commandcode/recursive/flint-v1.1:free"
}
'@

$cfgViolating = @'
{
  "$schema": "https://opencode.ai/config.json",
  "model": "basalt/qwen4-local",
  "agents": {
    "build": { "model": "commandcode/deepseek/deepseek-v4.1-flash" },
    "general": { "description": "general agent", "model": "opencode-go/iceman-contributor-free" },
    "explore": { "model": "opencode-go/iceman-contributor-free" }
  }
}
'@

$cfgMalformed = @'
{
  "model": "basalt/qwen4-local",
  "agents": {
    "general": { "model": "opencode-go/iceman-contributor-free"
  }
'@

$cfgDupModel = @'
{
  "model": "basalt/qwen4-local",
  "agents": {
    "general": { "model": "a/one", "model": "b/two" }
  }
}
'@

$cfgDupAgent = @'
{
  "model": "basalt/qwen4-local",
  "agents": {
    "general": { "model": "a/one" },
    "general": { "model": "b/two" }
  }
}
'@

$cfgDupAgentsKey = @'
{
  "model": "basalt/qwen4-local",
  "agents": { "general": { "model": "a/one" } },
  "agents": { "explore": { "model": "b/two" } }
}
'@

$cfgNonStringModel = @'
{
  "model": "basalt/qwen4-local",
  "agents": {
    "general": { "model": 42 }
  }
}
'@

$cfgRootArray = @'
[
  { "agents": { "general": { "model": "a/one" } } }
]
'@

try {
    # =====================================================================
    Write-Host 'A. committed allow-list registry'
    # =====================================================================
    $regObj = $null
    $regParseOk = $false
    try { $regObj = [System.IO.File]::ReadAllText($repoRegistry) | ConvertFrom-Json -ErrorAction Stop; $regParseOk = $true } catch { $regParseOk = $false }
    Assert 'A1 committed registry exists and parses as JSON' ($regParseOk -and $null -ne $regObj)
    $regEntries = @()
    if ($regParseOk -and $null -ne $regObj) { $regEntries = @($regObj.entries) }
    $requiredPins = @(
        @{ agent = 'build'; model = 'commandcode/deepseek/deepseek-v4.1-flash' },
        @{ agent = 'plan'; model = 'vercel/deepseek/deepseek-v4.1-flash-1214' },
        @{ agent = 'implementer'; model = 'commandcode/deepseek/deepseek-v4.1-flash' },
        @{ agent = 'orchestrator'; model = 'commandcode/deepseek/deepseek-v4.1-flash' },
        @{ agent = 'time-routed'; model = 'commandcode/deepseek/deepseek-v4.1-flash' },
        @{ agent = 'title'; model = 'commandcode/recursive/flint-v1.1:free' }
    )
    foreach ($rp in $requiredPins) {
        $hit = @($regEntries | Where-Object { ([string]$_.agent) -ieq $rp.agent -and ([string]$_.model) -ieq $rp.model })
        Assert "A2 owner-approved pin seeded: $($rp.agent)=$($rp.model)" ($hit.Count -eq 1)
        if ($hit.Count -ge 1) {
            Assert "A2b entry has reason/owner_date/approved_by: $($rp.agent)" (
                ($hit[0].reason -is [string] -and -not [string]::IsNullOrWhiteSpace($hit[0].reason)) -and
                ([string]$hit[0].owner_date -eq '2026-12-30') -and
                ($hit[0].approved_by -is [string] -and -not [string]::IsNullOrWhiteSpace($hit[0].approved_by)))
        }
    }
    $localOrch = @($regEntries | Where-Object { ([string]$_.agent) -ieq 'orchestrator' -and ([string]$_.model) -ieq 'basalt/qwen4-local' })
    Assert 'A3 local-mode orchestrator pin documented (local-remote-toggle writes basalt/qwen4-local)' (
        $localOrch.Count -eq 1 -and $localOrch[0].owner_date -eq '2026-12-30' -and -not [string]::IsNullOrWhiteSpace($localOrch[0].reason))
    $allFieldsOk = $true
    foreach ($e in $regEntries) {
        foreach ($f in @('agent', 'model', 'reason', 'owner_date', 'approved_by')) {
            $p = $e.PSObject.Properties[$f]
            if ($null -eq $p -or $p.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($p.Value)) { $allFieldsOk = $false }
        }
    }
    Assert "A4 every registry entry has agent/model/reason/owner_date/approved_by ($($regEntries.Count) entries)" $allFieldsOk
    Assert 'A5 registry pins are unique (agent,model) pairs' (@($regEntries | Group-Object { ("{0}|{1}" -f ([string]$_.agent).ToLowerInvariant(), ([string]$_.model).ToLowerInvariant()) } | Where-Object { $_.Count -gt 1 }).Count -eq 0)

    # =====================================================================
    Write-Host 'B. check-agent-model-pins check mode'
    # =====================================================================
    $pClean = New-FixtureFile -Text $cfgCleanTwo -Label 'clean'
    $h0 = Get-Sha256 $pClean
    $r = Invoke-GuardJson -ConfigPath $pClean -RegistryPath $fixtureRegistry
    Assert 'B1 clean allow-listed config -> exit 0, verdict PASS' ($r.Code -eq 0 -and $null -ne $r.Json -and $r.Json.verdict -eq 'PASS' -and @($r.Json.violations).Count -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'B2 pinCount/pins reported with allowListed=true' ($null -ne $r.Json -and [int]$r.Json.pinCount -eq 2 -and @($r.Json.pins | Where-Object { $_.allowListed -eq $true }).Count -eq 2)
    Assert 'B18a read-only check leaves fixture bytes unchanged (clean)' ((Get-Sha256 $pClean) -eq $h0)

    $pNoAgents = New-FixtureFile -Text $cfgCleanNoAgents -Label 'noagents'
    $r = Invoke-GuardJson -ConfigPath $pNoAgents -RegistryPath $fixtureRegistry
    Assert 'B3 config without agents key -> exit 0 (no pins)' ($r.Code -eq 0 -and $r.Json.verdict -eq 'PASS' -and [int]$r.Json.pinCount -eq 0) "exit=$($r.Code) out=$($r.Out)"

    $pViol = New-FixtureFile -Text $cfgViolating -Label 'violating'
    $hViol = Get-Sha256 $pViol
    $r = Invoke-GuardJson -ConfigPath $pViol -RegistryPath $fixtureRegistry
    Assert 'B4 non-allow-listed pin -> exit 1, verdict FAIL' ($r.Code -eq 1 -and $null -ne $r.Json -and $r.Json.verdict -eq 'FAIL') "exit=$($r.Code) out=$($r.Out)"
    $vio = @()
    if ($null -ne $r.Json) { $vio = @($r.Json.violations) }
    Assert 'B5 violations list both non-allow-listed pins (general, explore)' (
        @($vio | Where-Object { $_.agent -eq 'general' -and $_.model -eq 'opencode-go/iceman-contributor-free' }).Count -eq 1 -and
        @($vio | Where-Object { $_.agent -eq 'explore' -and $_.model -eq 'opencode-go/iceman-contributor-free' }).Count -eq 1) "violations=$($vio | ConvertTo-Json -Compress)"
    Assert 'B6 allow-listed pins (build) NOT in violations' (@($vio | Where-Object { $_.agent -eq 'build' }).Count -eq 0)
    Assert 'B7 reason carries remediation pointer' ($null -ne $r.Json -and [string]$r.Json.reason -match 'check-agent-model-pins\.ps1 -Fix' -and [string]$r.Json.reason -match 'agent-model-pins-allowlist')
    $pinBuild = @($r.Json.pins | Where-Object { $_.agent -eq 'build' })
    Assert 'B8 pins report marks build allowListed / general not allowListed' (
        $pinBuild.Count -eq 1 -and $pinBuild[0].allowListed -eq $true -and @($r.Json.pins | Where-Object { $_.agent -eq 'general' -and $_.allowListed -eq $false }).Count -eq 1)
    Assert 'B18b read-only check (violating fixture) leaves bytes unchanged' ((Get-Sha256 $pViol) -eq $hViol)

    # human (non -Json) output lists violations
    $rHuman = Invoke-Guard -ArgList @('-ConfigPath', $pViol, '-RegistryPath', $fixtureRegistry)
    Assert 'B9 human output exit 1 + lists VIOLATION agents.general.model' ($rHuman.Code -eq 1 -and $rHuman.Out -match 'VIOLATION agents\.general\.model = opencode-go/iceman-contributor-free' -and $rHuman.Out -match 'GUARD_JSON=') "exit=$($rHuman.Code)"

    # human output for clean config
    $rHumanClean = Invoke-Guard -ArgList @('-ConfigPath', $pClean, '-RegistryPath', $fixtureRegistry)
    Assert 'B10 human output clean exit 0 + PASS line' ($rHumanClean.Code -eq 0 -and $rHumanClean.Out -match '\[PASS\] check-agent-model-pins') "exit=$($rHumanClean.Code)"

    # malformed / duplicates / non-string / root
    $pMal = New-FixtureFile -Text $cfgMalformed -Label 'malformed'
    $r = Invoke-GuardJson -ConfigPath $pMal -RegistryPath $fixtureRegistry
    Assert 'B11 malformed JSON -> exit 1 fail closed (error mentions malformed)' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL' -and [string]$r.Json.reason -match 'malformed JSON') "exit=$($r.Code) reason=$($r.Json.reason)"
    $hMal = Get-Sha256 $pMal
    $rFixMal = Invoke-GuardJson -ConfigPath $pMal -RegistryPath $fixtureRegistry -Fix
    Assert 'B11b -Fix refuses malformed config (exit 1, bytes unchanged, no backup dir)' (
        $rFixMal.Code -eq 1 -and (Get-Sha256 $pMal) -eq $hMal -and -not (Test-Path -LiteralPath (Join-Path $work 'backups'))) "exit=$($rFixMal.Code)"

    $pDupModel = New-FixtureFile -Text $cfgDupModel -Label 'dupmodel'
    $r = Invoke-GuardJson -ConfigPath $pDupModel -RegistryPath $fixtureRegistry
    Assert 'B12 duplicate agents.general.model key -> exit 1 (fail closed)' ($r.Code -eq 1 -and [string]$r.Json.reason -match 'duplicate agents\.general\.model') "exit=$($r.Code) reason=$($r.Json.reason)"

    $pDupAgent = New-FixtureFile -Text $cfgDupAgent -Label 'dupagent'
    $r = Invoke-GuardJson -ConfigPath $pDupAgent -RegistryPath $fixtureRegistry
    Assert 'B13 duplicate agents.general key -> exit 1 (fail closed)' ($r.Code -eq 1 -and [string]$r.Json.reason -match 'duplicate agents\.general') "exit=$($r.Code) reason=$($r.Json.reason)"

    $pDupAgentsKey = New-FixtureFile -Text $cfgDupAgentsKey -Label 'dupagentskey'
    $r = Invoke-GuardJson -ConfigPath $pDupAgentsKey -RegistryPath $fixtureRegistry
    Assert 'B14 duplicate top-level agents key -> exit 1 (fail closed)' ($r.Code -eq 1 -and [string]$r.Json.reason -match 'duplicate top-level agents key') "exit=$($r.Code) reason=$($r.Json.reason)"

    $pNonString = New-FixtureFile -Text $cfgNonStringModel -Label 'nonstring'
    $r = Invoke-GuardJson -ConfigPath $pNonString -RegistryPath $fixtureRegistry
    Assert 'B15 non-string model value -> exit 1 (fail closed)' ($r.Code -eq 1 -and [string]$r.Json.reason -match 'not a JSON string') "exit=$($r.Code) reason=$($r.Json.reason)"

    $pRootArr = New-FixtureFile -Text $cfgRootArray -Label 'rootarray'
    $r = Invoke-GuardJson -ConfigPath $pRootArr -RegistryPath $fixtureRegistry
    Assert 'B16 non-object root -> exit 1 (fail closed)' ($r.Code -eq 1 -and [string]$r.Json.reason -match 'root is not a JSON object') "exit=$($r.Code) reason=$($r.Json.reason)"

    # registry fail-closed conditions
    $r = Invoke-GuardJson -ConfigPath $pClean -RegistryPath (Join-Path $work 'missing-registry.json')
    Assert 'B17 missing registry -> exit 1 fail closed' ($r.Code -eq 1 -and $r.Json.verdict -eq 'FAIL' -and [string]$r.Json.reason -match 'registry not found') "exit=$($r.Code) reason=$($r.Json.reason)"

    $pRegMal = Join-Path $work 'reg-malformed.json'
    Write-Fixture -Path $pRegMal -Text '{ "entries": [ '
    $r = Invoke-GuardJson -ConfigPath $pClean -RegistryPath $pRegMal
    Assert 'B19 malformed registry -> exit 1 fail closed' ($r.Code -eq 1 -and [string]$r.Json.reason -match 'registry malformed JSON') "exit=$($r.Code)"

    $pRegIncomplete = Join-Path $work 'reg-incomplete.json'
    Write-Fixture -Path $pRegIncomplete -Text '{ "entries": [ { "agent": "build", "model": "commandcode/deepseek/deepseek-v4.1-flash" } ] }'
    $r = Invoke-GuardJson -ConfigPath $pClean -RegistryPath $pRegIncomplete
    Assert 'B20 registry entry missing reason/owner_date -> exit 1 fail closed' ($r.Code -eq 1 -and [string]$r.Json.reason -match "missing/invalid 'reason'") "exit=$($r.Code) reason=$($r.Json.reason)"

    $r = Invoke-GuardJson -ConfigPath (Join-Path $work 'no-such-config.json') -RegistryPath $fixtureRegistry
    Assert 'B21 explicit missing config -> exit 1 fail closed' ($r.Code -eq 1 -and [string]$r.Json.reason -match 'config not found') "exit=$($r.Code)"

    # BOM fixture
    $pBom = New-FixtureFile -Text $cfgCleanTwo -Bom -Label 'bom'
    $r = Invoke-GuardJson -ConfigPath $pBom -RegistryPath $fixtureRegistry
    Assert 'B22 UTF-8 BOM config -> exit 0' ($r.Code -eq 0 -and $r.Json.verdict -eq 'PASS') "exit=$($r.Code) out=$($r.Out)"

    # committed registry with default resolution: fixture config carrying the
    # owner-approved pins, explicit -RegistryPath pointed at the committed file
    # (the default resolution is exercised too by omitting -RegistryPath below).
    $cfgOwner = @'
{
  "model": "basalt/qwen4-local",
  "agents": {
    "build": { "model": "commandcode/deepseek/deepseek-v4.1-flash" },
    "plan": { "model": "vercel/deepseek/deepseek-v4.1-flash-1214" },
    "implementer": { "model": "commandcode/deepseek/deepseek-v4.1-flash" },
    "orchestrator": { "model": "commandcode/deepseek/deepseek-v4.1-flash" },
    "time-routed": { "model": "commandcode/deepseek/deepseek-v4.1-flash" },
    "title": { "model": "commandcode/recursive/flint-v1.1:free" },
    "general": { "description": "unpinned" }
  }
}
'@
    $pOwner = New-FixtureFile -Text $cfgOwner -Label 'ownerpins'
    $r = Invoke-Guard -ArgList @('-ConfigPath', $pOwner, '-Json')
    Assert 'B23 committed registry (default path) accepts the 6 owner-approved pins -> exit 0' ($r.Code -eq 0 -and $null -ne $r.Json -and $r.Json.verdict -eq 'PASS' -and [int]$r.Json.pinCount -eq 6) "exit=$($r.Code) out=$($r.Out)"

    $cfgLocal = @'
{
  "model": "basalt/qwen4-local",
  "agents": {
    "orchestrator": { "model": "basalt/qwen4-local" },
    "general": { "description": "unpinned" }
  }
}
'@
    $pLocal = New-FixtureFile -Text $cfgLocal -Label 'localorc'
    $r = Invoke-Guard -ArgList @('-ConfigPath', $pLocal, '-Json')
    Assert 'B24 committed registry accepts Local-mode orchestrator pin basalt/qwen4-local -> exit 0' ($r.Code -eq 0 -and $null -ne $r.Json -and $r.Json.verdict -eq 'PASS') "exit=$($r.Code) out=$($r.Out)"

    $cfgIce = @'
{
  "model": "basalt/qwen4-local",
  "agents": {
    "general": { "model": "opencode-go/iceman-contributor-free" }
  }
}
'@
    $pIce = New-FixtureFile -Text $cfgIce -Label 'iceman'
    $r = Invoke-Guard -ArgList @('-ConfigPath', $pIce, '-Json')
    Assert 'B25 committed registry rejects the removed iceman pin -> exit 1' ($r.Code -eq 1 -and $null -ne $r.Json -and @($r.Json.violations).Count -eq 1 -and $r.Json.violations[0].agent -eq 'general') "exit=$($r.Code)"

    # usage errors
    $r = Invoke-Guard -ArgList @('-BogusSwitch')
    Assert 'B26 unknown switch -> exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    $r = Invoke-Guard -ArgList @('-ConfigPath')
    Assert 'B27 -ConfigPath without value -> exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    $r = Invoke-Guard -ArgList @('-ConfigPath', $pClean, '-RegistryPath', $fixtureRegistry, '--bogus')
    Assert 'B28 malformed -- switch -> exit 2' ($r.Code -eq 2) "exit=$($r.Code)"

    # =====================================================================
    Write-Host 'C. -Fix mode (backup + atomic write + read-back)'
    # =====================================================================
    $pFix = New-FixtureFile -Text $cfgViolating -Label 'fixme'
    $fixOriginalBytes = [System.IO.File]::ReadAllBytes($pFix)
    $r = Invoke-GuardJson -ConfigPath $pFix -RegistryPath $fixtureRegistry -Fix
    Assert 'C1 -Fix removes offending pins -> exit 0, fixed=true, zero violations' ($r.Code -eq 0 -and $null -ne $r.Json -and $r.Json.verdict -eq 'PASS' -and $r.Json.fixed -eq $true -and @($r.Json.violations).Count -eq 0) "exit=$($r.Code) out=$($r.Out)"
    $fixedText = [System.IO.File]::ReadAllText($pFix)
    $fixedObj = $null
    $fixedParse = $false
    try { $fixedObj = $fixedText | ConvertFrom-Json -ErrorAction Stop; $fixedParse = $true } catch { $fixedParse = $false }
    Assert 'C2 config after -Fix is valid JSON' $fixedParse
    Assert 'C3 offending agents.general.model and agents.explore.model removed' (
        $fixedParse -and $null -eq $fixedObj.agents.general.PSObject.Properties['model'] -and $null -eq $fixedObj.agents.explore.PSObject.Properties['model'])
    Assert 'C4 allow-listed pin agents.build.model preserved' ($fixedParse -and $fixedObj.agents.build.model -eq 'commandcode/deepseek/deepseek-v4.1-flash')
    Assert 'C5 unrelated fields preserved (top-level model, description, general entry)' (
        $fixedParse -and $fixedObj.model -eq 'basalt/qwen4-local' -and $fixedObj.agents.general.description -eq 'general agent' -and $null -ne $fixedObj.agents.general)
    $backup = [string]$r.Json.backupPath
    Assert 'C6 backup created under <config dir>\backups\check-agent-model-pins\*.bak' (
        -not [string]::IsNullOrWhiteSpace($backup) -and (Test-Path -LiteralPath $backup -PathType Leaf) -and
        ($backup -like (Join-Path $work 'backups\check-agent-model-pins\opencode.json.*.bak'))) "backup=$backup"
    $backupBytes = [System.IO.File]::ReadAllBytes($backup)
    $backupIdentical = ($backupBytes.Length -eq $fixOriginalBytes.Length)
    if ($backupIdentical) {
        for ($bi = 0; $bi -lt $backupBytes.Length; $bi++) { if ($backupBytes[$bi] -ne $fixOriginalBytes[$bi]) { $backupIdentical = $false; break } }
    }
    Assert 'C7 backup bytes identical to pre-fix config' $backupIdentical
    $rAfter = Invoke-GuardJson -ConfigPath $pFix -RegistryPath $fixtureRegistry
    Assert 'C8 re-check after -Fix -> exit 0 PASS (read-back clean)' ($rAfter.Code -eq 0 -and $rAfter.Json.verdict -eq 'PASS' -and [int]$rAfter.Json.pinCount -eq 1) "exit=$($rAfter.Code) out=$($rAfter.Out)"

    # --Fix alias + structural variants: first member, middle member, last member
    $cfgVariants = @'
{
  "model": "basalt/qwen4-local",
  "agents": {
    "general": {
      "model": "bad/first"
    },
    "build": {
      "description": "build agent",
      "model": "commandcode/deepseek/deepseek-v4.1-flash"
    },
    "explore": {
      "description": "explore agent",
      "model": "bad/middle",
      "temperature": 0.1
    },
    "verifier": {
      "model": "bad/last"
    }
  }
}
'@
    $pVar = New-FixtureFile -Text $cfgVariants -Label 'variants'
    $r = Invoke-GuardJson -ConfigPath $pVar -RegistryPath $fixtureRegistry -Fix
    Assert 'C9 --Fix-style variants: first/middle/last offending pins removed -> exit 0' ($r.Code -eq 0 -and $r.Json.fixed -eq $true) "exit=$($r.Code) out=$($r.Out)"
    $varObj = $null
    $varOk = $false
    try { $varObj = [System.IO.File]::ReadAllText($pVar) | ConvertFrom-Json -ErrorAction Stop; $varOk = $true } catch { $varOk = $false }
    Assert 'C10 variants: result valid JSON; build pin + explore.temperature + descriptions preserved' (
        $varOk -and $varObj.agents.build.model -eq 'commandcode/deepseek/deepseek-v4.1-flash' -and
        $varObj.agents.build.description -eq 'build agent' -and
        $varObj.agents.explore.PSObject.Properties['model'] -eq $null -and
        $varObj.agents.explore.temperature -eq 0.1 -and
        $varObj.agents.general.PSObject.Properties['model'] -eq $null -and
        $varObj.agents.verifier.PSObject.Properties['model'] -eq $null -and
        $varObj.model -eq 'basalt/qwen4-local')
    $rVarCheck = Invoke-GuardJson -ConfigPath $pVar -RegistryPath $fixtureRegistry
    Assert 'C11 variants: re-check exit 0 PASS' ($rVarCheck.Code -eq 0 -and $rVarCheck.Json.verdict -eq 'PASS') "exit=$($rVarCheck.Code) out=$($rVarCheck.Out)"

    # --Fix (double dash) alias on its own fixture
    $pFixAlias = New-FixtureFile -Text $cfgIce -Label 'fixalias'
    $rAlias = Invoke-Guard -ArgList @('-ConfigPath', $pFixAlias, '-RegistryPath', $fixtureRegistry, '--Fix', '-Json')
    Assert 'C12 --Fix alias accepted: removes pin -> exit 0 fixed=true' ($rAlias.Code -eq 0 -and $null -ne $rAlias.Json -and $rAlias.Json.fixed -eq $true) "exit=$($rAlias.Code) out=$($rAlias.Out)"

    # idempotent no-op on clean config: no write, no backup
    $pCleanFix = New-FixtureFile -Text $cfgCleanTwo -Label 'cleanfix'
    $hCleanFix = Get-Sha256 $pCleanFix
    $backupsDir = Join-Path $work 'backups'
    $hadBackups = Test-Path -LiteralPath $backupsDir
    # use a separate directory so backup absence can be asserted cleanly
    $isolated = Join-Path $work 'idempotent-dir'
    New-Item -ItemType Directory -Force -Path $isolated | Out-Null
    $pIdem = Join-Path $isolated 'opencode.json'
    Write-Fixture -Path $pIdem -Text $cfgCleanTwo
    $hIdem = Get-Sha256 $pIdem
    $rIdem = Invoke-GuardJson -ConfigPath $pIdem -RegistryPath $fixtureRegistry -Fix
    Assert 'C13 -Fix on clean config is a no-op: exit 0, fixed=false, bytes unchanged, no backup dir' (
        $rIdem.Code -eq 0 -and $rIdem.Json.fixed -eq $false -and (Get-Sha256 $pIdem) -eq $hIdem -and
        -not (Test-Path -LiteralPath (Join-Path $isolated 'backups'))) "exit=$($rIdem.Code) fixed=$($rIdem.Json.fixed)"

    # -Fix refuses duplicate-key config (fail closed, no write)
    $pDupFix = New-FixtureFile -Text $cfgDupModel -Label 'dupfix'
    $hDupFix = Get-Sha256 $pDupFix
    $rDupFix = Invoke-GuardJson -ConfigPath $pDupFix -RegistryPath $fixtureRegistry -Fix
    Assert 'C14 -Fix refuses duplicate-key config: exit 1, bytes unchanged' ($rDupFix.Code -eq 1 -and (Get-Sha256 $pDupFix) -eq $hDupFix -and $rDupFix.Json.fixed -eq $false) "exit=$($rDupFix.Code)"

    # =====================================================================
    Write-Host 'D. dispatch-gate integration (fail-closed proof + advisory)'
    # =====================================================================
    $gClean = New-FixtureFile -Text $cfgCleanTwo -Label 'gateclean'
    $hGateClean = Get-Sha256 $gClean
    $gViol = New-FixtureFile -Text $cfgViolating -Label 'gateviol'
    $hGateViol = Get-Sha256 $gViol
    $gMal = New-FixtureFile -Text $cfgMalformed -Label 'gatemal'

    $g = Invoke-GateFixture -ConfigPath $gViol -Extra @('-Agent', 'general')
    Assert 'D1 gate BLOCKS on non-allow-listed pin: exit 3, verdict BLOCK' ($g.Code -eq 3 -and $null -ne $g.Json -and $g.Json.verdict -eq 'BLOCK') "exit=$($g.Code) out=$($g.Out)"
    Assert 'D2 BLOCK reason: AGENT-PIN-OVERRIDE + offending agent/model + remediation' (
        $null -ne $g.Json -and [string]$g.Json.reason -match 'AGENT-PIN-OVERRIDE' -and
        [string]$g.Json.reason -match 'agents\.general\.model' -and
        [string]$g.Json.reason -match 'check-agent-model-pins\.ps1 -Fix') "reason=$($g.Json.reason)"
    Assert 'D3 BLOCK JSON carries agentPinStatus=BLOCK' ($null -ne $g.Json -and [string]$g.Json.agentPinStatus -eq 'BLOCK')

    # fail-closed proof: -DispatchExempt (D-238 exemption) cannot bypass the pin guard
    $gExempt = Invoke-GateFixture -ConfigPath $gViol -Extra @('-DispatchExempt')
    Assert 'D4 fail-closed proof: -DispatchExempt still BLOCKS on non-allow-listed pin (exit 3)' ($gExempt.Code -eq 3 -and $null -ne $gExempt.Json -and $gExempt.Json.verdict -eq 'BLOCK') "exit=$($gExempt.Code) out=$($gExempt.Out)"

    $gMal2 = Invoke-GateFixture -ConfigPath $gMal
    Assert 'D5 gate BLOCKS on malformed config (exit 3, fail closed)' ($gMal2.Code -eq 3 -and $null -ne $gMal2.Json -and $gMal2.Json.verdict -eq 'BLOCK' -and [string]$gMal2.Json.reason -match 'AGENT-PIN-OVERRIDE') "exit=$($gMal2.Code) reason=$($gMal2.Json.reason)"

    $gMissingGuard = Invoke-GateFixture -ConfigPath $gClean -GuardPath (Join-Path $work 'no-such-agent-pin-guard.ps1')
    Assert 'D6 gate BLOCKS when agent-pin guard script is missing (exit 3, fail closed)' ($gMissingGuard.Code -eq 3 -and $null -ne $gMissingGuard.Json -and $gMissingGuard.Json.verdict -eq 'BLOCK' -and [string]$gMissingGuard.Json.reason -match 'guard missing') "exit=$($gMissingGuard.Code) reason=$($gMissingGuard.Json.reason)"

    $gMissingReg = Invoke-GateFixture -ConfigPath $gClean -OmitRegistry
    Assert 'D7 gate BLOCKS when allow-list registry is missing (exit 3, fail closed)' ($gMissingReg.Code -eq 3 -and $null -ne $gMissingReg.Json -and $gMissingReg.Json.verdict -eq 'BLOCK') "exit=$($gMissingReg.Code) reason=$($gMissingReg.Json.reason)"

    $gCleanRes = Invoke-GateFixture -ConfigPath $gClean
    Assert 'D8 gate GO (exit 0) with clean allow-listed fixture config' ($gCleanRes.Code -eq 0 -and $null -ne $gCleanRes.Json -and $gCleanRes.Json.verdict -eq 'GO') "exit=$($gCleanRes.Code) out=$($gCleanRes.Out)"
    Assert 'D9 clean gate JSON: agentPinStatus=PASS, agentPinAdvisory empty' ($null -ne $gCleanRes.Json -and [string]$gCleanRes.Json.agentPinStatus -eq 'PASS' -and [string]::IsNullOrEmpty([string]$gCleanRes.Json.agentPinAdvisory))

    # advisory: dispatched agent carries an allow-listed pin that differs from the requested model
    $gAdv = Invoke-GateFixture -ConfigPath $gClean -Extra @('-Agent', 'build', '-SelectedModel', 'commandcode/some-other-model')
    Assert 'D10 advisory is non-blocking: exit 0, verdict GO with differing allow-listed pin' ($gAdv.Code -eq 0 -and $null -ne $gAdv.Json -and $gAdv.Json.verdict -eq 'GO') "exit=$($gAdv.Code) out=$($gAdv.Out)"
    Assert 'D11 advisory surfaced in JSON (agentPinAdvisory mentions build pin + requested model)' (
        $null -ne $gAdv.Json -and [string]$gAdv.Json.agentPinStatus -eq 'ADVISORY' -and
        [string]$gAdv.Json.agentPinAdvisory -match 'build' -and
        [string]$gAdv.Json.agentPinAdvisory -match 'commandcode/deepseek/deepseek-v4\.1-flash' -and
        [string]$gAdv.Json.agentPinAdvisory -match 'commandcode/some-other-model') "advisory=$($gAdv.Json.agentPinAdvisory)"
    Assert 'D12 advisory also written to stderr ([WARN] AGENT-PIN-ADVISORY)' ($gAdv.Err -match 'AGENT-PIN-ADVISORY') "err=$($gAdv.Err)"

    $gAdvSame = Invoke-GateFixture -ConfigPath $gClean -Extra @('-Agent', 'build', '-SelectedModel', 'commandcode/deepseek/deepseek-v4.1-flash')
    Assert 'D13 no advisory when requested model equals the allow-listed pin' ($gAdvSame.Code -eq 0 -and [string]::IsNullOrEmpty([string]$gAdvSame.Json.agentPinAdvisory)) "advisory=$($gAdvSame.Json.agentPinAdvisory)"

    $gAdvUnpinned = Invoke-GateFixture -ConfigPath $gClean -Extra @('-Agent', 'general', '-SelectedModel', 'commandcode/some-other-model')
    Assert 'D14 no advisory for an unpinned agent' ($gAdvUnpinned.Code -eq 0 -and [string]::IsNullOrEmpty([string]$gAdvUnpinned.Json.agentPinAdvisory)) "advisory=$($gAdvUnpinned.Json.agentPinAdvisory)"

    # advisory via -RequestedModel (residency-model channel) as well
    $gAdvReq = Invoke-GateFixture -ConfigPath $gClean -Extra @('-Agent', 'title', '-RequestedModel', 'commandcode/other/free-model')
    Assert 'D15 advisory fires from -RequestedModel too (exit 0 non-blocking)' ($gAdvReq.Code -eq 0 -and [string]$gAdvReq.Json.agentPinAdvisory -match 'title' -and [string]$gAdvReq.Json.agentPinAdvisory -match 'commandcode/other/free-model') "exit=$($gAdvReq.Code) advisory=$($gAdvReq.Json.agentPinAdvisory)"

    # gate never mutates fixtures
    Assert 'D16 gate did not modify config fixtures (clean + violating hashes unchanged)' ((Get-Sha256 $gClean) -eq $hGateClean -and (Get-Sha256 $gViol) -eq $hGateViol)

    # live config untouched across suite
    if ($null -ne $liveConfig) {
        Assert 'D17 live opencode.json unchanged (SHA-256 identical before/after suite)' ((Get-Sha256 $liveConfig) -eq $liveBefore)
    }
    else {
        Assert 'D17 live opencode.json absent on this host (nothing to compare; skip)' $true
    }
}
finally {
    if ($null -ne $prevOwnerStatePath) { $env:HARNESS_OWNER_STATE_PATH = $prevOwnerStatePath }
    else { Remove-Item Env:HARNESS_OWNER_STATE_PATH -ErrorAction SilentlyContinue }
    if ($null -ne $prevOpenCodeSessionId) { $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId }
    else { Remove-Item Env:OPENCODE_SESSION_ID -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host ("check-agent-model-pins-tests: pass={0} fail={1} (host={2})" -f $script:pass, $script:fail, $PSVersionTable.PSVersion.ToString())
if ($script:fail -gt 0) {
    Write-Host ('FAILURES: ' + ($script:failures.ToArray() -join '; ')) -ForegroundColor Red
    exit 1
}
try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
exit 0
