<#
.SYNOPSIS
    Offline test suite for deepseek-peak-gate.ps1 and its dispatch-layer wiring
    into worker-model-select.ps1 (#304).

.DESCRIPTION
    Exercises the DeepSeek UTC peak-price gate against HERMETIC fixtures: the
    gate config, the CN holiday calendar and every evaluation instant are
    injected (ISO-8601 UTC), so the suite has no network, clock, Basalt-Ada or
    live-config dependency. It covers:

      A. schedule decisions incl. boundary times (start-INCLUSIVE,
         end-EXCLUSIVE), weekends and both peak windows;
      B. CN holiday exemption (and holidayExempt:false controlling it);
      C. model-specific checks - a manual/direct DeepSeek pin is blocked at
         peak, non-DeepSeek models are never affected;
      D. fail-closed rails: corrupt/missing gate config, corrupt/missing
         holiday calendar, midnight-crossing window, bad instant;
      E. single source of truth: the schedule is read from gate-config.json at
         runtime (custom windows/days change the decision; nothing hard-coded)
         and the real repo gate config loads;
      F. selector integration: DeepSeek is omitted from EVERY emitted chain
         (free rotation, depth 1, depth 2, escalation) during peak, off-peak
         keeps it, holiday keeps it, corrupt config blocks it;
      G. drift guard: the gate and set-time-routed-model.ps1 (the existing
         mirror of gate.py) agree on every tested instant;
      H. static safety: no server-control code path, dot-sourcing contract.

    Run with either edition:
      pwsh modules\factory-tools\tools\model-schedule\deepseek-peak-gate-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File modules\factory-tools\tools\model-schedule\deepseek-peak-gate-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$gateScript = Join-Path $PSScriptRoot 'deepseek-peak-gate.ps1'
$schedScript = Join-Path $PSScriptRoot 'set-time-routed-model.ps1'
$selectScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'worker-model-select.ps1'
foreach ($p in @($gateScript, $schedScript, $selectScript)) {
    if (-not (Test-Path -LiteralPath $p)) { throw "required script not found: $p" }
}

# Repo root: walk up from the module tools dir to the marker (source checkout)
# or fall back to the module layout <repo>/modules/factory-tools/tools/model-schedule.
$repoRoot = $PSScriptRoot
while ($repoRoot -and -not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) { $repoRoot = Split-Path -Parent $repoRoot }
if (-not $repoRoot) { $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) }
$realGateConfig = Join-Path $repoRoot 'tools\deepseek-gate\gate-config.json'

$work = Join-Path $env:TEMP ('deepseek-peak-gate-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

# --------------------------------------------------------------- fixtures ----

$holidaysFixture = @'
{
  "coverage": {
    "2026": ["2026-02-16", "2026-02-17", "2026-02-18"]
  },
  "sources": { "2026": "hermetic test fixture" }
}
'@
$holidaysPath = Join-Path $work 'holidays-cn.json'
[System.IO.File]::WriteAllText($holidaysPath, $holidaysFixture, (New-Object System.Text.UTF8Encoding($false)))

$gateFixture = @'
{
  "enabled": true,
  "listenHost": "127.0.0.1",
  "listenPort": 8791,
  "upstreamBaseUrl": "https://api.deepseek.com",
  "holidayExempt": true,
  "exemptProviders": ["vercel"],
  "peakWindowsUtc": [
    { "days": ["Mon", "Tue", "Wed", "Thu", "Fri"], "startUtc": "01:00", "endUtc": "04:00" },
    { "days": ["Mon", "Tue", "Wed", "Thu", "Fri"], "startUtc": "06:00", "endUtc": "10:00" }
  ],
  "maxBodyBytes": 67108864,
  "logPath": "logs/gate.jsonl",
  "holidaysPath": "holidays-cn.json",
  "scheduleSource": "hermetic test fixture"
}
'@
$gateConfig = Join-Path $work 'gate-config.json'
[System.IO.File]::WriteAllText($gateConfig, $gateFixture, (New-Object System.Text.UTF8Encoding($false)))

function New-GateFixture {
    param([string]$Name, [string]$Content)
    $p = Join-Path $work $Name
    [System.IO.File]::WriteAllText($p, $Content, (New-Object System.Text.UTF8Encoding($false)))
    return $p
}

# corrupt / invalid schedule fixtures
$gateCorrupt = New-GateFixture 'gate-corrupt.json' '{ this is not json'
$gateCrossMidnight = New-GateFixture 'gate-cross-midnight.json' ($gateFixture.Replace('"startUtc": "01:00", "endUtc": "04:00"', '"startUtc": "22:00", "endUtc": "02:00"'))
$gateMissingHolidays = New-GateFixture 'gate-missing-holidays.json' ($gateFixture.Replace('"holidaysPath": "holidays-cn.json"', '"holidaysPath": "no-such-holidays.json"'))
$badHolidaysPath = Join-Path $work 'holidays-bad.json'
[System.IO.File]::WriteAllText($badHolidaysPath, 'not json at all', (New-Object System.Text.UTF8Encoding($false)))
$gateBadHolidays = New-GateFixture 'gate-bad-holidays.json' ($gateFixture.Replace('"holidaysPath": "holidays-cn.json"', '"holidaysPath": "holidays-bad.json"'))
$gateNoHolidayExempt = New-GateFixture 'gate-no-holiday-exempt.json' ($gateFixture.Replace('"holidayExempt": true', '"holidayExempt": false'))
# custom schedule proves nothing is hard-coded: one Monday-only window 12:00-13:00
$gateCustom = New-GateFixture 'gate-custom.json' @'
{
  "holidayExempt": true,
  "exemptProviders": ["vercel"],
  "peakWindowsUtc": [
    { "days": ["Mon"], "startUtc": "12:00", "endUtc": "13:00" }
  ],
  "holidaysPath": "holidays-cn.json"
}
'@

# --------------------------------------------------------------- helpers -----

function Invoke-Gate {
    # Runs the gate CLI; returns @{ Exit; Json; Raw }.
    param([string]$ConfigPath = $gateConfig, [string]$When, [string[]]$Models = @())
    $splat = @{ GateConfigPath = $ConfigPath; AsOfUtc = $When }
    if ($Models.Count -gt 0) { $splat['Model'] = $Models }
    $out = & $gateScript @splat 2>&1
    $code = $LASTEXITCODE
    $raw = ($out | Out-String)
    $json = $null
    try { $json = $raw | ConvertFrom-Json } catch { $json = $null }
    return @{ Exit = $code; Json = $json; Raw = $raw }
}

function Assert-GateDecision {
    param([string]$Name, [string]$When, [bool]$Allowed, [string]$ReasonCode, [string]$ConfigPath = $gateConfig)
    $r = Invoke-Gate -ConfigPath $ConfigPath -When $When
    $ok = ($r.Exit -eq $(if ($Allowed) { 0 } else { 3 })) -and
          ($null -ne $r.Json) -and
          ([bool]$r.Json.allowed -eq $Allowed) -and
          ($r.Json.reason_code -eq $ReasonCode)
    Assert $Name $ok "exit=$($r.Exit) allowed=$($r.Json.allowed) reason=$($r.Json.reason_code) expected allowed=$Allowed reason=$ReasonCode"
}

# selector fixture registry: one eligible free model
$regDir = Join-Path $work 'reg'
New-Item -ItemType Directory -Force -Path $regDir | Out-Null
$regFixture = @'
{
  "schema_version": "1.0",
  "retrieved_at": "2026-12-17T12:00:00Z",
  "max_age_days": 7,
  "entries": [
    { "model_id": "free-a", "provider": "opencode-go", "eligibility_status": "eligible", "last_verified_at": "2026-12-17T12:00:00Z" }
  ]
}
'@
[System.IO.File]::WriteAllText((Join-Path $regDir 'infinite-quota-registry.json'), $regFixture, (New-Object System.Text.UTF8Encoding($false)))
# registry variant where DeepSeek is itself a free-rotation entry
$regDeepseek = Join-Path $work 'reg-deepseek'
New-Item -ItemType Directory -Force -Path $regDeepseek | Out-Null
[System.IO.File]::WriteAllText((Join-Path $regDeepseek 'infinite-quota-registry.json'), @'
{
  "schema_version": "1.0",
  "retrieved_at": "2026-12-17T12:00:00Z",
  "max_age_days": 7,
  "entries": [
    { "model_id": "deepseek-v4.1-flash", "provider": "opencode-go", "eligibility_status": "eligible", "last_verified_at": "2026-12-17T12:00:00Z" }
  ]
}
'@, (New-Object System.Text.UTF8Encoding($false)))
$noCooldown = Join-Path $work 'cooldown-none.json'

# host profile fixture mirroring the historical local-host chains (the selector
# itself ships with no host identity; host slots come from the profile).
$hostProfile = Join-Path $work 'host-profile.json'
[System.IO.File]::WriteAllText($hostProfile, @'
{
  "schema_version": "1.0",
  "name": "test-host",
  "free_rotation": { "providers": ["opencode-go"] },
  "chains": {
    "depth1": ["basalt/qwen4-local", "opencode-go/hy4-flash"],
    "depth2": ["basalt/qwen4-local", "opencode-go/hy4-flash"],
    "escalation": ["opencode-go/deepseek-v4.1-flash", "opencode-go/hy4-flash", "basalt/qwen4-local"]
  },
  "tiers": {
    "basalt/qwen4-local": "qwen4-local",
    "opencode-go/hy4-flash": "hy4-flash",
    "opencode-go/deepseek-v4.1-flash": "deepseek-escalation"
  },
  "local": { "providers": ["basalt", "llama-local"] }
}
'@, (New-Object System.Text.UTF8Encoding($false)))

function Invoke-Selector {
    # Runs worker-model-select.ps1; returns @{ Exit; Json; Raw }.
    param([hashtable]$Extra = @{}, [string]$Registry = $regDir)
    $splat = @{
        RegistryDir       = $Registry
        HostProfilePath   = $hostProfile
        Now               = '2026-12-16T12:00:00Z'
        SkipLocalProbe    = $true
        CooldownStatePath = $noCooldown
        RotationStatePath = (Join-Path $work ('rot-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json'))
        GateConfigPath    = $gateConfig
    }
    foreach ($k in $Extra.Keys) { $splat[$k] = $Extra[$k] }
    $out = & $selectScript @splat 2>&1
    $code = $LASTEXITCODE
    $raw = ($out | Out-String)
    $json = $null
    try { $json = $raw | ConvertFrom-Json } catch { $json = $null }
    return @{ Exit = $code; Json = $json; Raw = $raw }
}

function Get-Chain {
    param($SelectorResult)
    if ($null -eq $SelectorResult.Json) { return '' }
    return (@($SelectorResult.Json.fallback_chain) -join ',')
}

try {
    # ========================================================================
    Write-Host 'A. schedule decisions: boundary times (start-inclusive, end-exclusive), weekends'
    $cases = @(
        @{ When = '2026-12-16T00:59:00Z'; Allowed = $true;  Code = 'off_peak' },     # Wed before window 1
        @{ When = '2026-12-16T01:00:00Z'; Allowed = $false; Code = 'peak_window' },  # start INCLUSIVE
        @{ When = '2026-12-16T03:59:59Z'; Allowed = $false; Code = 'peak_window' },
        @{ When = '2026-12-16T04:00:00Z'; Allowed = $true;  Code = 'off_peak' },     # end EXCLUSIVE
        @{ When = '2026-12-16T05:59:00Z'; Allowed = $true;  Code = 'off_peak' },
        @{ When = '2026-12-16T06:00:00Z'; Allowed = $false; Code = 'peak_window' },  # window 2 start
        @{ When = '2026-12-16T09:59:59Z'; Allowed = $false; Code = 'peak_window' },
        @{ When = '2026-12-16T10:00:00Z'; Allowed = $true;  Code = 'off_peak' }      # window 2 end
    )
    foreach ($c in $cases) {
        Assert-GateDecision -Name "A $($c.When) => $($c.Code)" -When $c.When -Allowed $c.Allowed -ReasonCode $c.Code
    }
    Assert-GateDecision -Name 'A Sat 2026-12-19T02:30:00Z => off-peak' -When '2026-12-19T02:30:00Z' -Allowed $true -ReasonCode 'off_peak'
    Assert-GateDecision -Name 'A Sun 2026-12-20T08:00:00Z => off-peak' -When '2026-12-20T08:00:00Z' -Allowed $true -ReasonCode 'off_peak'

    # ========================================================================
    Write-Host 'B. CN holiday exemption'
    Assert-GateDecision -Name 'B covered holiday Mon 2026-02-16T02:30:00Z => holiday_exempt' -When '2026-02-16T02:30:00Z' -Allowed $true -ReasonCode 'holiday_exempt'
    Assert-GateDecision -Name 'B control Tue 2026-02-24T02:30:00Z (not a holiday) => peak' -When '2026-02-24T02:30:00Z' -Allowed $false -ReasonCode 'peak_window'
    Assert-GateDecision -Name 'B holidayExempt:false => holiday date is PEAK again' -When '2026-02-16T02:30:00Z' -Allowed $false -ReasonCode 'peak_window' -ConfigPath $gateNoHolidayExempt
    $r = Invoke-Gate -When '2026-02-16T02:30:00Z'
    Assert 'B decision reports holiday calendar path' (($r.Json.holidays_path -like '*holidays-cn.json') -and ($r.Json.holiday_exempt -eq $true)) $r.Raw

    # ========================================================================
    Write-Host 'C. model-specific check: direct/manual DeepSeek pin is hard-blocked at peak'
    $r = Invoke-Gate -When '2026-12-16T02:30:00Z' -Models @('opencode-go/deepseek-v4.1-flash')
    Assert 'C DeepSeek pin at peak => exit 3, blocked' (($r.Exit -eq 3) -and ($r.Json.allowed -eq $false) -and ($r.Json.reason_code -eq 'peak_window')) "exit=$($r.Exit)"
    $r = Invoke-Gate -When '2026-12-16T12:00:00Z' -Models @('opencode-go/deepseek-v4.1-flash')
    Assert 'C DeepSeek pin off-peak => exit 0, allowed' (($r.Exit -eq 0) -and ($r.Json.allowed -eq $true)) "exit=$($r.Exit)"
    $r = Invoke-Gate -When '2026-12-16T02:30:00Z' -Models @('opencode-go/hy4-flash')
    Assert 'C non-DeepSeek model at peak => exit 0 (gate governs DeepSeek only)' (($r.Exit -eq 0) -and ($r.Json.allowed -eq $true)) "exit=$($r.Exit)"
    $r = Invoke-Gate -When '2026-12-16T02:30:00Z' -Models @('deepseek/deepseek-chat')
    Assert 'C provider-qualified deepseek/deepseek-chat at peak => blocked' (($r.Exit -eq 3) -and ($r.Json.allowed -eq $false)) "exit=$($r.Exit)"
    $r = Invoke-Gate -When '2026-12-16T02:30:00Z' -Models @('opencode-go/deepseek-v4.1-flash', 'opencode-go/hy4-flash')
    Assert 'C mixed pin list containing DeepSeek at peak => blocked' (($r.Exit -eq 3) -and (@($r.Json.deepseek_models) -contains 'opencode-go/deepseek-v4.1-flash')) "exit=$($r.Exit)"

    # ========================================================================
    Write-Host 'C2. provider exemption (#998): vercel DeepSeek exempt at peak; others blocked'
    # vercel-routed DeepSeek is allowed at peak (billed via Vercel, not DeepSeek API peak pricing).
    $r = Invoke-Gate -When '2026-12-16T02:30:00Z' -Models @('vercel/deepseek/deepseek-v4.1-flash-1214')
    Assert 'C2 vercel DeepSeek at peak => allowed (provider_exempt)' (($r.Exit -eq 0) -and ($r.Json.allowed -eq $true) -and ($r.Json.reason_code -eq 'provider_exempt')) "exit=$($r.Exit) allowed=$($r.Json.allowed) reason=$($r.Json.reason_code)"
    Assert 'C2 vercel exemption surfaces exempt_providers' ((@($r.Json.exempt_providers) -contains 'vercel') -and (@($r.Json.exempt_deepseek_models) -contains 'vercel/deepseek/deepseek-v4.1-flash-1214')) "exempt_providers=$($r.Json.exempt_providers)"
    Assert 'C2 vercel exemption reason names exempt provider' ($r.Json.reason -match 'exempt provider') "reason=$($r.Json.reason)"

    # commandcode/opencode-go DeepSeek still blocked at peak.
    $r = Invoke-Gate -When '2026-12-16T02:30:00Z' -Models @('commandcode/deepseek/deepseek-v4.1-flash')
    Assert 'C2 commandcode DeepSeek at peak => blocked' (($r.Exit -eq 3) -and ($r.Json.allowed -eq $false) -and ($r.Json.reason_code -eq 'peak_window')) "exit=$($r.Exit) reason=$($r.Json.reason_code)"
    $r = Invoke-Gate -When '2026-12-16T02:30:00Z' -Models @('opencode-go/deepseek-v4.1-flash')
    Assert 'C2 opencode-go DeepSeek at peak => blocked (unchanged)' (($r.Exit -eq 3) -and ($r.Json.allowed -eq $false) -and ($r.Json.reason_code -eq 'peak_window')) "exit=$($r.Exit) reason=$($r.Json.reason_code)"

    # Mixed model lists: exempt + non-exempt DeepSeek => blocked (non-exempt still subject to schedule).
    $r = Invoke-Gate -When '2026-12-16T02:30:00Z' -Models @('vercel/deepseek/deepseek-v4.1-flash-1214', 'opencode-go/deepseek-v4.1-flash')
    Assert 'C2 mixed vercel+opencode-go at peak => blocked (non-exempt governs)' (($r.Exit -eq 3) -and ($r.Json.allowed -eq $false)) "exit=$($r.Exit) allowed=$($r.Json.allowed) reason=$($r.Json.reason_code)"
    Assert 'C2 mixed list classifies exempt vs non-exempt' ((@($r.Json.exempt_deepseek_models) -contains 'vercel/deepseek/deepseek-v4.1-flash-1214') -and (@($r.Json.non_exempt_deepseek_models) -contains 'opencode-go/deepseek-v4.1-flash')) "exempt=$($r.Json.exempt_deepseek_models) nonexempt=$($r.Json.non_exempt_deepseek_models)"

    # Mixed: exempt DeepSeek + non-DeepSeek => allowed (no non-exempt DeepSeek).
    $r = Invoke-Gate -When '2026-12-16T02:30:00Z' -Models @('vercel/deepseek/deepseek-v4.1-flash-1214', 'opencode-go/hy4-flash')
    Assert 'C2 mixed vercel+non-deepseek at peak => allowed' (($r.Exit -eq 0) -and ($r.Json.allowed -eq $true) -and ($r.Json.reason_code -eq 'provider_exempt')) "exit=$($r.Exit) reason=$($r.Json.reason_code)"

    # Off-peak: vercel DeepSeek still allowed (no regression).
    $r = Invoke-Gate -When '2026-12-16T12:00:00Z' -Models @('vercel/deepseek/deepseek-v4.1-flash-1214')
    Assert 'C2 vercel DeepSeek off-peak => allowed' (($r.Exit -eq 0) -and ($r.Json.allowed -eq $true)) "exit=$($r.Exit)"

    # Config-driven: exempt list honored/ignored correctly.
    $gateNoVercelExempt = New-GateFixture 'gate-no-vercel-exempt.json' ($gateFixture.Replace('"exemptProviders": ["vercel"],', '"exemptProviders": [],'))
    $r = Invoke-Gate -ConfigPath $gateNoVercelExempt -When '2026-12-16T02:30:00Z' -Models @('vercel/deepseek/deepseek-v4.1-flash-1214')
    Assert 'C2 config exemptProviders empty => vercel blocked at peak' (($r.Exit -eq 3) -and ($r.Json.allowed -eq $false) -and ($r.Json.reason_code -eq 'peak_window')) "exit=$($r.Exit) reason=$($r.Json.reason_code)"
    $gateCommandcodeExempt = New-GateFixture 'gate-commandcode-exempt.json' ($gateFixture.Replace('"exemptProviders": ["vercel"],', '"exemptProviders": ["commandcode"],'))
    $r = Invoke-Gate -ConfigPath $gateCommandcodeExempt -When '2026-12-16T02:30:00Z' -Models @('commandcode/deepseek/deepseek-v4.1-flash')
    Assert 'C2 config-driven: commandcode exempt when configured => allowed at peak' (($r.Exit -eq 0) -and ($r.Json.reason_code -eq 'provider_exempt')) "exit=$($r.Exit) reason=$($r.Json.reason_code)"
    $r = Invoke-Gate -ConfigPath $gateCommandcodeExempt -When '2026-12-16T02:30:00Z' -Models @('vercel/deepseek/deepseek-v4.1-flash-1214')
    Assert 'C2 config-driven: vercel NOT exempt when not in list => blocked at peak' (($r.Exit -eq 3) -and ($r.Json.reason_code -eq 'peak_window')) "exit=$($r.Exit) reason=$($r.Json.reason_code)"
    $r = Invoke-Gate -When '2026-12-16T02:30:00Z' -Models @('Vercel/deepseek/deepseek-v4.1-flash-1214')
    Assert 'C2 provider matching is case-insensitive' (($r.Exit -eq 0) -and ($r.Json.reason_code -eq 'provider_exempt')) "exit=$($r.Exit) reason=$($r.Json.reason_code)"

    # ========================================================================
    Write-Host 'D. fail closed: never silently allow DeepSeek when the schedule is unusable'
    $r = Invoke-Gate -ConfigPath $gateCorrupt -When '2026-12-16T02:30:00Z'
    Assert 'D corrupt gate config => exit 3 gate_error' (($r.Exit -eq 3) -and ($r.Json.allowed -eq $false) -and ($r.Json.reason_code -eq 'gate_error')) "exit=$($r.Exit)"
    $r = Invoke-Gate -ConfigPath (Join-Path $work 'does-not-exist.json') -When '2026-12-16T02:30:00Z'
    Assert 'D missing gate config => exit 3 gate_error' (($r.Exit -eq 3) -and ($r.Json.reason_code -eq 'gate_error')) "exit=$($r.Exit)"
    $r = Invoke-Gate -ConfigPath $gateMissingHolidays -When '2026-12-16T02:30:00Z'
    Assert 'D missing holiday calendar => exit 3 gate_error' (($r.Exit -eq 3) -and ($r.Json.reason_code -eq 'gate_error')) "exit=$($r.Exit)"
    $r = Invoke-Gate -ConfigPath $gateBadHolidays -When '2026-12-16T02:30:00Z'
    Assert 'D corrupt holiday calendar => exit 3 gate_error' (($r.Exit -eq 3) -and ($r.Json.reason_code -eq 'gate_error')) "exit=$($r.Exit)"
    $r = Invoke-Gate -ConfigPath $gateCrossMidnight -When '2026-12-16T02:30:00Z'
    Assert 'D midnight-crossing window => exit 3 gate_error' (($r.Exit -eq 3) -and ($r.Json.reason_code -eq 'gate_error')) "exit=$($r.Exit)"
    # bad exemptProviders config (missing/malformed must NOT silently exempt) (#998)
    $gateMissingExempt = New-GateFixture 'gate-missing-exempt.json' (($gateFixture -replace '(?m)^\s*"exemptProviders"\s*:\s*\[[^\]]*\]\s*,\s*\r?\n', ''))
    $r = Invoke-Gate -ConfigPath $gateMissingExempt -When '2026-12-16T02:30:00Z' -Models @('vercel/deepseek/deepseek-v4.1-flash-1214')
    Assert 'D missing exemptProviders => exit 3 gate_error (no silent exempt)' (($r.Exit -eq 3) -and ($r.Json.reason_code -eq 'gate_error')) "exit=$($r.Exit) reason=$($r.Json.reason_code)"
    $gateBadExemptType = New-GateFixture 'gate-bad-exempt-type.json' ($gateFixture.Replace('"exemptProviders": ["vercel"],', '"exemptProviders": "vercel",'))
    $r = Invoke-Gate -ConfigPath $gateBadExemptType -When '2026-12-16T02:30:00Z' -Models @('vercel/deepseek/deepseek-v4.1-flash-1214')
    Assert 'D malformed exemptProviders (string not array) => gate_error' (($r.Exit -eq 3) -and ($r.Json.reason_code -eq 'gate_error')) "exit=$($r.Exit) reason=$($r.Json.reason_code)"
    $gateBadExemptEntry = New-GateFixture 'gate-bad-exempt-entry.json' ($gateFixture.Replace('"exemptProviders": ["vercel"],', '"exemptProviders": [""],'))
    $r = Invoke-Gate -ConfigPath $gateBadExemptEntry -When '2026-12-16T02:30:00Z' -Models @('vercel/deepseek/deepseek-v4.1-flash-1214')
    Assert 'D malformed exemptProviders (empty entry) => gate_error' (($r.Exit -eq 3) -and ($r.Json.reason_code -eq 'gate_error')) "exit=$($r.Exit) reason=$($r.Json.reason_code)"
    $gateDupExemptEntry = New-GateFixture 'gate-dup-exempt-entry.json' ($gateFixture.Replace('"exemptProviders": ["vercel"],', '"exemptProviders": ["vercel", "Vercel"],'))
    $r = Invoke-Gate -ConfigPath $gateDupExemptEntry -When '2026-12-16T02:30:00Z'
    Assert 'D duplicate exemptProviders entry => gate_error' (($r.Exit -eq 3) -and ($r.Json.reason_code -eq 'gate_error')) "exit=$($r.Exit) reason=$($r.Json.reason_code)"
    $r = Invoke-Gate -When 'not-a-datetime'
    Assert 'D unparseable instant => exit 3 gate_error' (($r.Exit -eq 3) -and ($r.Json.reason_code -eq 'gate_error')) "exit=$($r.Exit)"
    $r = Invoke-Gate -ConfigPath $gateCorrupt -When '2026-12-16T02:30:00Z' -Models @('opencode-go/deepseek-v4.1-flash')
    Assert 'D corrupt config + DeepSeek pin => blocked (fail closed)' (($r.Exit -eq 3) -and ($r.Json.allowed -eq $false)) "exit=$($r.Exit)"
    $r = Invoke-Gate -ConfigPath $gateCorrupt -When '2026-12-16T02:30:00Z' -Models @('opencode-go/hy4-flash')
    Assert 'D corrupt config + non-DeepSeek pin => allowed (only DeepSeek is governed)' (($r.Exit -eq 0) -and ($r.Json.allowed -eq $true)) "exit=$($r.Exit)"

    # ========================================================================
    Write-Host 'E. single source of truth: schedule comes from gate-config.json at runtime'
    Assert-GateDecision -Name 'E custom Mon-only 12:00-13:00 window: Mon 12:30 => peak' -When '2026-12-21T12:30:00Z' -Allowed $false -ReasonCode 'peak_window' -ConfigPath $gateCustom
    Assert-GateDecision -Name 'E custom window: Mon 02:30 => off-peak (old 01-04 window gone)' -When '2026-12-21T02:30:00Z' -Allowed $true -ReasonCode 'off_peak' -ConfigPath $gateCustom
    Assert-GateDecision -Name 'E custom days: Tue 12:30 => off-peak (Mon only)' -When '2026-12-22T12:30:00Z' -Allowed $true -ReasonCode 'off_peak' -ConfigPath $gateCustom
    $r = Invoke-Gate -ConfigPath $realGateConfig -When '2026-12-16T02:30:00Z'
    Assert 'E real repo gate config loads (never gate_error)' (($null -ne $r.Json) -and ($r.Json.reason_code -ne 'gate_error')) $r.Raw
    $r = Invoke-Gate -ConfigPath $realGateConfig -When '2026-02-16T02:30:00Z'
    Assert 'E real repo gate config: 2026-02-16 CN holiday exempt' (($null -ne $r.Json) -and ($r.Json.allowed -eq $true)) $r.Raw
    $r = Invoke-Gate -ConfigPath $realGateConfig -When '2026-12-19T02:30:00Z'
    Assert 'E real repo gate config: Saturday off-peak' (($null -ne $r.Json) -and ($r.Json.allowed -eq $true)) $r.Raw

    # ========================================================================
    Write-Host 'F. selector integration: DeepSeek omitted from ALL chains during peak'
    $offPeak = '2026-12-16T12:00:00Z'
    $peak = '2026-12-16T02:30:00Z'

    $s = Invoke-Selector -Extra @{ Escalation = $true; Now = $peak }
    Assert 'F escalation at peak: no DeepSeek in chain' (-not ((Get-Chain $s) -match 'deepseek')) "chain=$(Get-Chain $s)"
    Assert 'F escalation at peak: hy4 leads, basalt fallback' ((Get-Chain $s) -eq 'opencode-go/hy4-flash,basalt/qwen4-local') "chain=$(Get-Chain $s)"
    Assert 'F escalation at peak: deepseek_gate blocked reported' (($s.Json.deepseek_gate.allowed -eq $false) -and ($s.Json.deepseek_gate.reason_code -eq 'peak_window')) "gate=$($s.Json.deepseek_gate.reason_code)"
    Assert 'F escalation at peak: reason records the omission' ((@($s.Json.reasons) -join ' ') -match 'DeepSeek peak-price gate') ''

    $s = Invoke-Selector -Extra @{ Escalation = $true; Now = $offPeak }
    Assert 'F escalation off-peak: DeepSeek allowed and preferred' ((Get-Chain $s) -eq 'opencode-go/deepseek-v4.1-flash,opencode-go/hy4-flash,basalt/qwen4-local') "chain=$(Get-Chain $s)"
    Assert 'F escalation off-peak: deepseek_gate allowed reported' ($s.Json.deepseek_gate.allowed -eq $true) "gate=$($s.Json.deepseek_gate.reason_code)"

    $s = Invoke-Selector -Extra @{ Escalation = $true; Now = '2026-02-16T02:30:00Z' }
    Assert 'F escalation on CN holiday: DeepSeek allowed' ((Get-Chain $s) -like 'opencode-go/deepseek-v4.1-flash*') "chain=$(Get-Chain $s)"

    $s = Invoke-Selector -Extra @{ Depth = 1; Now = $peak }
    Assert 'F depth 1 at peak: chain free-a,basalt,hy4 (no DeepSeek)' ((Get-Chain $s) -eq 'opencode-go/free-a,basalt/qwen4-local,opencode-go/hy4-flash') "chain=$(Get-Chain $s)"
    Assert 'F depth 1 at peak: gate reported blocked' ($s.Json.deepseek_gate.allowed -eq $false) ''

    $s = Invoke-Selector -Extra @{ Depth = 2; Now = $peak }
    Assert 'F depth 2 at peak: chain basalt,hy4' ((Get-Chain $s) -eq 'basalt/qwen4-local,opencode-go/hy4-flash') "chain=$(Get-Chain $s)"

    $s = Invoke-Selector -Extra @{ Escalation = $true; Now = $peak; ExcludeLocalModels = $true }
    Assert 'F escalation at peak + local excluded: hy4 only' ((Get-Chain $s) -eq 'opencode-go/hy4-flash') "chain=$(Get-Chain $s)"

    $s = Invoke-Selector -Extra @{ Now = $peak } -Registry $regDeepseek
    Assert 'F free rotation at peak: DeepSeek free entry omitted' (-not ((Get-Chain $s) -match 'deepseek')) "chain=$(Get-Chain $s)"
    $s = Invoke-Selector -Extra @{ Now = $offPeak } -Registry $regDeepseek
    Assert 'F free rotation off-peak: DeepSeek free entry kept' ((Get-Chain $s) -like 'opencode-go/deepseek-v4.1-flash*') "chain=$(Get-Chain $s)"

    $s = Invoke-Selector -Extra @{ Escalation = $true; Now = $peak; GateConfigPath = $gateCorrupt }
    Assert 'F corrupt gate config: escalation drops DeepSeek (fail closed), selector still exits 0' (($s.Exit -eq 0) -and (-not ((Get-Chain $s) -match 'deepseek'))) "exit=$($s.Exit) chain=$(Get-Chain $s)"
    Assert 'F corrupt gate config: gate_error reported' ($s.Json.deepseek_gate.reason_code -eq 'gate_error') "gate=$($s.Json.deepseek_gate.reason_code)"

    # ========================================================================
    Write-Host 'G. drift guard: gate and set-time-routed-model.ps1 agree on every instant'
    $trConfig = New-GateFixture 'time-routed-config.json' '{ "agents": { "time-routed": { "model": "opencode-go/hy4-flash" } } }'
    $matrix = @(
        '2026-12-16T00:59:00Z', '2026-12-16T01:00:00Z', '2026-12-16T02:30:00Z', '2026-12-16T03:59:59Z', '2026-12-16T04:00:00Z',
        '2026-12-16T06:00:00Z', '2026-12-16T09:59:00Z', '2026-12-16T10:00:00Z', '2026-12-16T12:00:00Z',
        '2026-12-19T02:30:00Z',  # Saturday
        '2026-02-16T02:30:00Z',  # covered CN holiday
        '2026-02-24T02:30:00Z'   # uncovered control
    )
    foreach ($when in $matrix) {
        $gate = Invoke-Gate -When $when
        $schedOut = & $schedScript -ConfigPath $trConfig -GateConfigPath $gateConfig -AsOfUtc $when -Status 2>&1 | Out-String
        $schedCode = $LASTEXITCODE
        $m = [regex]::Match($schedOut, 'decision\s*:\s*(OFF-PEAK|PEAK)')
        $schedPeak = $(if ($m.Success -and $m.Groups[1].Value -eq 'PEAK') { $true } else { $false })
        $gatePeak = -not [bool]$gate.Json.allowed
        Assert "G $when gate==scheduler (peak=$gatePeak)" (($schedCode -eq 0) -and $m.Success -and ($gatePeak -eq $schedPeak)) "gate=$gatePeak scheduler=$schedPeak exit=$schedCode out=$schedOut"
    }

    # ========================================================================
    Write-Host 'H. static safety: no server-control code, dot-source contract'
    function Get-CodeLines { param([string]$Path) @(Get-Content -LiteralPath $Path | Where-Object { $_ -notmatch '^\s*#' }) }
    $serverControl = '(/v1/(load|unload))|(Stop-Process)|(Start-Process)|(Stop-Service)|(Start-Service)|(Restart-Service)|(taskkill)'
    $hits = @(Get-CodeLines $gateScript | Select-String -Pattern $serverControl)
    Assert 'H no server-control code path in the gate' ($hits.Count -eq 0) "hits=$($hits.Count)"
    $hits = @(Get-CodeLines $gateScript | Select-String -Pattern '\b(01|06):00\b')
    Assert 'H no hard-coded peak window literals in gate code' ($hits.Count -eq 0) "hits=$($hits.Count)"

    $dot = & {
        . $gateScript
        [pscustomobject]@{
            ModelFn = [bool](Get-Command Test-DeepSeekModelId -ErrorAction SilentlyContinue)
            ScheduleFn = [bool](Get-Command Get-DeepSeekGateSchedule -ErrorAction SilentlyContinue)
            DecisionFn = [bool](Get-Command Get-DeepSeekGateDecisionSafe -ErrorAction SilentlyContinue)
        }
    }
    Assert 'H dot-source exports the gate functions' ($dot.ModelFn -and $dot.ScheduleFn -and $dot.DecisionFn) ''
}
finally {
    Write-Host ''
    Write-Host ("PASS={0} FAIL={1}" -f $script:pass, $script:fail)
}
if ($script:fail -gt 0) { exit 1 }
exit 0
