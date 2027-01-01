#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for the model-pin cooldown gate (T1147 / #1274):
    helper + guard cooldown awareness + every model-pin writer's gate.

.DESCRIPTION
    Fixture configs + fixture cooldown registry ONLY: the live opencode.json
    is NEVER read or written by these tests (its SHA-256 is hashed
    before/after to prove the suite did not touch it). Every writer is
    invoked as a child process with injected fixture paths (-ConfigPath,
    -StatePath, -CooldownRegistryPath, -AdapterPath, -BackupDir), so no
    test ever depends on host state, network reachability or the clock
    (registry timestamps are computed relative to UtcNow at suite start).

    Covers:
      A. helper model-pin-cooldown.ps1 (Get-ModelPinCooldownState /
         Test-ModelPinCooldown): absent / ok / hard future+past / soft
         blocks-selection true+false+default+past / case-insensitive pin
         match / malformed+empty+array-root unreadable / local-Now
         normalization
      B. Invoke-PinCooldownGate: proceed (clean + absent) / skip (hard +
         soft-default) / refuse (unreadable, fail closed)
      C. guard check-agent-model-pins.ps1 cooldown awareness: absent
         registry PASS, active cooldown on an allow-listed pin FAIL with
         violation + cooldown JSON block, -Fix removes the cooled pin with
         backup, expired cooldown PASS, corrupt registry FAIL + -Fix
         refuses with byte-identical config
      D. writer gates (skip = WARN + exit 0 + config untouched; refuse =
         non-zero exit + config untouched; healthy = write proceeds):
         set-time-routed-model, perry-fallback, orchestrator-fallback,
         orchestrator-escalate (incl. the -Restore warn-and-proceed
         exemption), overnight-oscar, toggle-local-remote (module AND
         deployed layouts), profile-render
      E. live config untouched across the suite

    Run with either edition:
      pwsh -NoProfile -File tools/model-pin-cooldown-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/model-pin-cooldown-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$helperModule = Join-Path $repoRoot 'modules\factory-tools\tools\model-pin-cooldown.ps1'
$guard = Join-Path $PSScriptRoot 'check-agent-model-pins.ps1'
$shim = Join-Path $PSScriptRoot 'model-pin-cooldown.ps1'
$schedScript = Join-Path $repoRoot 'modules\factory-tools\tools\model-schedule\set-time-routed-model.ps1'
$perryScript = Join-Path $repoRoot 'modules\factory-tools\tools\perry-fallback.ps1'
$orchFbScript = Join-Path $PSScriptRoot 'orchestrator-fallback.ps1'
$escalateScript = Join-Path $PSScriptRoot 'orchestrator-escalate.ps1'
$overnightScript = Join-Path $PSScriptRoot 'overnight-oscar.ps1'
$toggleModuleScript = Join-Path $repoRoot 'modules\factory-skills\skills\local-remote-toggle\toggle-local-remote.ps1'
$toggleDeployedScript = Join-Path $repoRoot 'skills\local-remote-toggle\toggle-local-remote.ps1'
$profileRenderScript = Join-Path $repoRoot 'modules\factory-tools\tools\profile-render.ps1'

foreach ($req in @($helperModule, $guard, $shim, $schedScript, $perryScript, $orchFbScript, $escalateScript, $overnightScript, $toggleModuleScript, $toggleDeployedScript, $profileRenderScript)) {
    if (-not (Test-Path -LiteralPath $req -PathType Leaf)) { throw "required file not found: $req" }
}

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

function Get-Sha256 { param([string]$Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
function Write-Fixture {
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllBytes($Path, $utf8NoBom.GetBytes($Text))
}

# Invoke a repo script as a child process with fixture-only arguments.
# Switch values ($true) are passed as bare flags; everything else as
# "-Name value". stdout and stderr are captured to separate files so JSON
# consumers get clean stdout (the guard -Json mode writes its human summary
# to stderr); All = stdout + stderr for WARN-text assertions (writers emit
# via Write-Host / Write-Warning, which may land on either stream).
function Invoke-Script {
    param([string]$Script, [hashtable]$Splat = @{})
    $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script)
    foreach ($k in @($Splat.Keys | Sort-Object)) {
        $v = $Splat[$k]
        $argv += "-$k"
        if (-not (($v -is [switch]) -or ($v -eq $true))) { $argv += [string]$v }
    }
    $stamp = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $outFile = Join-Path $work ('stdout-' + $stamp + '.txt')
    $errFile = Join-Path $work ('stderr-' + $stamp + '.txt')
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $hostExe @argv 1>$outFile 2>$errFile | Out-Null
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $eap }
    $out = ''
    if (Test-Path -LiteralPath $outFile) { $out = [System.IO.File]::ReadAllText($outFile) }
    $err = ''
    if (Test-Path -LiteralPath $errFile) { $err = [System.IO.File]::ReadAllText($errFile) }
    return @{ Output = [string]$out; Err = [string]$err; All = ([string]$out + "`n" + [string]$err); Exit = [int]$code }
}

# ---- live config: hash only (proof of non-interference), never read/write ----
$liveConfig = $null
$liveHome = $HOME
if ([string]::IsNullOrEmpty($liveHome)) { $liveHome = [Environment]::GetFolderPath('UserProfile') }
$liveConfigPath = Join-Path $liveHome '.config\opencode\opencode.json'
$liveBefore = $null
if (Test-Path -LiteralPath $liveConfigPath -PathType Leaf) { $liveConfig = $liveConfigPath; $liveBefore = Get-Sha256 $liveConfig }

$work = Join-Path $env:TEMP ('model-pin-cooldown-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# ---- fixture registry timestamps (relative to now: future = active) ----------
$inv = [System.Globalization.CultureInfo]::InvariantCulture
$utcStyle = [System.Globalization.DateTimeStyles]::AdjustToUniversal
$nowUtc = [datetime]::UtcNow
$coolFuture = $nowUtc.AddYears(1).ToString('yyyy-MM-ddTHH:mm:ssZ', $inv)
$coolPast = '2020-01-01T00:00:00Z'

function Write-Registry {
    # $Kind: 'clean' | 'cool:<pin>' | 'soft:<pin>' | 'expired:<pin>' | 'corrupt' | 'absent'
    param([string]$Path, [string]$Spec)
    $kind, $pin = $Spec -split ':', 2
    switch ($kind) {
        'absent' { if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }; return }
        'corrupt' { Write-Fixture $Path '{not json' ; return }
        'clean' { Write-Fixture $Path '{"models":{"demo/other-model":{"cool_off_until":"2099-01-01T00:00:00Z"}},"soft_backoffs":{}}'; return }
        'cool' { Write-Fixture $Path ('{"models":{"' + $pin + '":{"cool_off_until":"' + $coolFuture + '"}},"soft_backoffs":{}}'); return }
        'soft' { Write-Fixture $Path ('{"models":{},"soft_backoffs":{"' + $pin + '":{"soft_backoff_until":"' + $coolFuture + '"}}}'); return }
        'expired' { Write-Fixture $Path ('{"models":{"' + $pin + '":{"cool_off_until":"' + $coolPast + '"}},"soft_backoffs":{}}'); return }
    }
    throw "unknown registry spec: $Spec"
}

# =============================================================================
# A. helper unit tests (dot-source the canonical module helper; pure functions)
# =============================================================================
Write-Host 'A. helper model-pin-cooldown.ps1'
. $helperModule

Assert 'A01 default registry path shape' ((Resolve-ModelPinCooldownRegistryPath) -like '*orchestration\state\worker-model-cooldown.json') "got $(Resolve-ModelPinCooldownRegistryPath)"
Assert 'A02 override wins' ((Resolve-ModelPinCooldownRegistryPath -Override 'x\y.json') -eq 'x\y.json')

$regA = Join-Path $work 'helper-a.json'
$s = Get-ModelPinCooldownState -Pin 'demo/x' -RegistryPath (Join-Path $work 'nope.json') -Now $nowUtc
Assert 'A03 absent registry' ($s.Status -eq 'absent' -and -not $s.Active) "got $($s.Status)"

Write-Fixture $regA '{"models":{},"soft_backoffs":{}}'
$s = Get-ModelPinCooldownState -Pin 'demo/x' -RegistryPath $regA -Now $nowUtc
Assert 'A04 ok empty registry' ($s.Status -eq 'ok' -and -not $s.Active) "got $($s.Status)"

Write-Fixture $regA ('{"models":{"demo/x":{"cool_off_until":"' + $coolFuture + '"},"demo/past":{"cool_off_until":"' + $coolPast + '"}},"soft_backoffs":{}}')
$s = Get-ModelPinCooldownState -Pin 'demo/x' -RegistryPath $regA -Now $nowUtc
Assert 'A05 hard future active' ($s.Active -and $s.Kind -eq 'hard') "got $($s.Active)/$($s.Kind)"
$s = Get-ModelPinCooldownState -Pin 'demo/past' -RegistryPath $regA -Now $nowUtc
Assert 'A06 hard past inactive' (-not $s.Active) "got $($s.Active)"

Write-Fixture $regA ('{"models":{},"soft_backoffs":{' +
    '"demo/s1":{"soft_backoff_until":"' + $coolFuture + '","blocks_selection":true},' +
    '"demo/s2":{"soft_backoff_until":"' + $coolFuture + '","blocks_selection":false},' +
    '"demo/s3":{"soft_backoff_until":"' + $coolFuture + '"},' +
    '"demo/s4":{"soft_backoff_until":"' + $coolPast + '","blocks_selection":true}}}')
$s = Get-ModelPinCooldownState -Pin 'demo/s1' -RegistryPath $regA -Now $nowUtc
Assert 'A07 soft blocks=true active' ($s.Active -and $s.Kind -eq 'soft') "got $($s.Active)/$($s.Kind)"
$s = Get-ModelPinCooldownState -Pin 'demo/s2' -RegistryPath $regA -Now $nowUtc
Assert 'A08 soft blocks=false inactive' (-not $s.Active) "got $($s.Active)"
$s = Get-ModelPinCooldownState -Pin 'demo/s3' -RegistryPath $regA -Now $nowUtc
Assert 'A09 soft blocks default true' ($s.Active) "got $($s.Active)"
$s = Get-ModelPinCooldownState -Pin 'demo/s4' -RegistryPath $regA -Now $nowUtc
Assert 'A10 soft past inactive' (-not $s.Active) "got $($s.Active)"

Write-Fixture $regA ('{"models":{"demo/x":{"cool_off_until":"' + $coolFuture + '"}},"soft_backoffs":{}}')
$s = Get-ModelPinCooldownState -Pin 'Demo/X' -RegistryPath $regA -Now $nowUtc
Assert 'A11 case-insensitive pin match' ($s.Active -and $s.Kind -eq 'hard') "got $($s.Active)"

Write-Fixture $regA '{not json'
$s = Get-ModelPinCooldownState -Pin 'demo/x' -RegistryPath $regA -Now $nowUtc
Assert 'A12 malformed unreadable' ($s.Status -eq 'unreadable' -and -not $s.Active) "got $($s.Status)"
$threw = $false
try { $null = Test-ModelPinCooldown -Pin 'demo/x' -RegistryPath $regA -Now $nowUtc } catch { $threw = $true }
Assert 'A13 Test- throws on unreadable' $threw

Write-Fixture $regA ''
$s = Get-ModelPinCooldownState -Pin 'demo/x' -RegistryPath $regA -Now $nowUtc
Assert 'A14 empty file unreadable' ($s.Status -eq 'unreadable') "got $($s.Status)"

Write-Fixture $regA '[1,2]'
$s = Get-ModelPinCooldownState -Pin 'demo/x' -RegistryPath $regA -Now $nowUtc
Assert 'A15 array root unreadable' ($s.Status -eq 'unreadable') "got $($s.Status)"

$regA2 = Join-Path $work 'helper-a2.json'
Write-Fixture $regA2 ('{"models":{"demo/y":{"cool_off_until":"' + $coolFuture + '"}},"soft_backoffs":{}}')
Assert 'A16 Test- true on active' (Test-ModelPinCooldown -Pin 'demo/y' -RegistryPath $regA2 -Now $nowUtc)
Assert 'A17 Test- false on inactive' (-not (Test-ModelPinCooldown -Pin 'demo/z' -RegistryPath $regA2 -Now $nowUtc))

$localNow = [datetime]'2026-12-31T12:00:00'
if ($localNow.Kind -eq [System.DateTimeKind]::Unspecified) { $localNow = [datetime]::SpecifyKind($localNow, [System.DateTimeKind]::Local) }
$s = Get-ModelPinCooldownState -Pin 'demo/y' -RegistryPath $regA2 -Now $localNow
Assert 'A18 local Now normalized' ($s.Active) "got $($s.Active)"

# =============================================================================
# B. Invoke-PinCooldownGate decisions
# =============================================================================
Write-Host 'B. Invoke-PinCooldownGate'
$regB = Join-Path $work 'gate-b.json'
Write-Registry $regB 'clean'
$g = Invoke-PinCooldownGate -Model 'demo/target' -RegistryPath $regB
Assert 'B01 clean -> proceed' ($g.Action -eq 'proceed') "got $($g.Action)"
$g = Invoke-PinCooldownGate -Model 'demo/target' -RegistryPath (Join-Path $work 'nope.json')
Assert 'B02 absent -> proceed' ($g.Action -eq 'proceed') "got $($g.Action)"
Write-Registry $regB 'cool:demo/target'
$g = Invoke-PinCooldownGate -Model 'demo/target' -RegistryPath $regB
Assert 'B03 hard cooldown -> skip' ($g.Action -eq 'skip' -and $g.Message -match 'cooling/exhausted') "got $($g.Action)"
Write-Registry $regB 'soft:demo/target'
$g = Invoke-PinCooldownGate -Model 'demo/target' -RegistryPath $regB
Assert 'B04 soft default-blocks -> skip' ($g.Action -eq 'skip') "got $($g.Action)"
Write-Registry $regB 'corrupt'
$g = Invoke-PinCooldownGate -Model 'demo/target' -RegistryPath $regB
Assert 'B05 corrupt -> refuse (fail closed)' ($g.Action -eq 'refuse' -and $g.Message -match 'unreadable') "got $($g.Action)"
Write-Registry $regB 'expired:demo/target'
$g = Invoke-PinCooldownGate -Model 'demo/target' -RegistryPath $regB
Assert 'B06 expired -> proceed' ($g.Action -eq 'proceed') "got $($g.Action)"

# =============================================================================
# C. guard cooldown awareness (child process, -Json)
# =============================================================================
Write-Host 'C. guard check-agent-model-pins.ps1 cooldown awareness'
$allowReg = Join-Path $work 'allowlist.json'
Write-Fixture $allowReg '{"entries":[{"agent":"orchestrator","model":"demo/cool","reason":"fixture","owner_date":"2026-01-01"},{"agent":"orchestrator","model":"demo/warm","reason":"fixture","owner_date":"2026-01-01"},{"agent":"orchestrator","model":"demo/soft","reason":"fixture","owner_date":"2026-01-01"}]}'

function New-GuardConfig {
    param([string]$Name, [string]$Model)
    $p = Join-Path $work $Name
    Write-Fixture $p ('{"agents":{"orchestrator":{"model":"' + $Model + '"}}}')
    return $p
}
function Invoke-Guard {
    param([string]$Config, [string]$CooldownReg, [switch]$Fix)
    $spl = @{ ConfigPath = $Config; RegistryPath = $allowReg; CooldownRegistryPath = $CooldownReg; Json = $true }
    if ($Fix) { $spl.Fix = $true }
    $r = Invoke-Script -Script $guard -Splat $spl
    $j = $null
    try { $j = $r.Output | ConvertFrom-Json } catch { $j = $null }
    return @{ Exit = $r.Exit; Json = $j; Output = $r.Output }
}

$guardCfg1 = New-GuardConfig 'guard-c1.json' 'demo/cool'
$regC = Join-Path $work 'guard-cooldown.json'
Write-Registry $regC 'absent'
$r = Invoke-Guard -Config $guardCfg1 -CooldownReg (Join-Path $work 'nope.json')
Assert 'C01 absent cooldown registry -> PASS' ($r.Exit -eq 0 -and $r.Json.verdict -eq 'PASS') "exit=$($r.Exit) verdict=$($r.Json.verdict)"

Write-Registry $regC ('cool:demo/cool')
$r = Invoke-Guard -Config $guardCfg1 -CooldownReg $regC
Assert 'C02 hard cooldown on allow-listed pin -> FAIL' ($r.Exit -eq 1 -and $r.Json.verdict -eq 'FAIL') "exit=$($r.Exit) verdict=$($r.Json.verdict)"
Assert 'C03 violation carries cooldown fields' ($r.Json.violations.Count -eq 1 -and $r.Json.violations[0].cooldownActive -eq $true -and $r.Json.violations[0].cooldownKind -eq 'hard') "viol=$($r.Json.violations | ConvertTo-Json -Compress)"
Assert 'C04 cooldown JSON block ok/activeCount' ($r.Json.cooldown.status -eq 'ok' -and $r.Json.cooldown.activeCount -eq 1) "cd=$($r.Json.cooldown | ConvertTo-Json -Compress)"
Assert 'C05 reason mentions cooling' ($r.Json.reason -match 'cooling/exhausted') "reason=$($r.Json.reason)"

$beforeFix = Get-Content -Raw $guardCfg1
$r = Invoke-Guard -Config $guardCfg1 -CooldownReg $regC -Fix
$afterFix = Get-Content -Raw $guardCfg1
Assert 'C06 -Fix removes cooled pin + backup' ($r.Exit -eq 0 -and $r.Json.fixed -eq $true -and $afterFix -notmatch 'demo/cool' -and ($beforeFix -ne $afterFix)) "exit=$($r.Exit) fixed=$($r.Json.fixed)"
$backupDir = Join-Path $work 'backups\check-agent-model-pins'
Assert 'C07 -Fix backup created' ((Test-Path $backupDir) -and @(Get-ChildItem $backupDir -Filter '*.bak' -ErrorAction SilentlyContinue).Count -ge 1)

$guardCfg2 = New-GuardConfig 'guard-c2.json' 'demo/cool'
Write-Registry $regC 'expired:demo/cool'
$r = Invoke-Guard -Config $guardCfg2 -CooldownReg $regC
Assert 'C08 expired cooldown -> PASS' ($r.Exit -eq 0 -and $r.Json.verdict -eq 'PASS' -and $r.Json.cooldown.pins[0].active -eq $false) "exit=$($r.Exit)"

$guardCfg3 = New-GuardConfig 'guard-c3.json' 'demo/soft'
Write-Registry $regC 'soft:demo/soft'
$r = Invoke-Guard -Config $guardCfg3 -CooldownReg $regC
Assert 'C09 soft default-blocks -> FAIL (kind soft)' ($r.Exit -eq 1 -and $r.Json.violations[0].cooldownKind -eq 'soft') "exit=$($r.Exit)"

$guardCfg4 = New-GuardConfig 'guard-c4.json' 'demo/warm'
Write-Registry $regC 'corrupt'
$r = Invoke-Guard -Config $guardCfg4 -CooldownReg $regC
Assert 'C10 corrupt registry -> FAIL unreadable' ($r.Exit -eq 1 -and $r.Json.cooldown.status -eq 'unreadable') "exit=$($r.Exit) status=$($r.Json.cooldown.status)"
$beforeRefuse = Get-Content -Raw $guardCfg4
$r = Invoke-Guard -Config $guardCfg4 -CooldownReg $regC -Fix
$afterRefuse = Get-Content -Raw $guardCfg4
Assert 'C11 -Fix refuses on corrupt registry (bytes identical)' ($r.Exit -eq 1 -and $r.Json.fixed -eq $false -and ($beforeRefuse -eq $afterRefuse)) "exit=$($r.Exit) fixed=$($r.Json.fixed)"

# =============================================================================
# D. writer gates (child process; fixture config/state/registry/adapter only)
# =============================================================================
Write-Host 'D. writer cooldown gates'

# ---- D1. set-time-routed-model ------------------------------------------------
Write-Host 'D1 set-time-routed-model'
$schedOff = 'fixture/model-alpha'
$schedPeak = 'fixture/model-beta'
# Saturday 2026-12-19 noon: off-peak on any weekday peak-window config.
$schedWhen = '2026-12-19T12:00:00Z'
function New-SchedConfig {
    param([string]$Name, [string]$Model)
    $p = Join-Path $work $Name
    Write-Fixture $p ('{"model":"fixture/top","agents":{"time-routed":{"steps":300,"model":"' + $Model + '"}}}')
    return $p
}
$schedCfg = New-SchedConfig 'd1-sched.json' $schedPeak   # would change to alpha on apply
$schedH0 = Get-Sha256 $schedCfg
$regD1 = Join-Path $work 'd1-cooldown.json'
Write-Registry $regD1 ('cool:' + $schedOff)
$r = Invoke-Script $schedScript @{ ConfigPath = $schedCfg; OffPeakModel = $schedOff; PeakModel = $schedPeak; AsOfUtc = $schedWhen; CooldownRegistryPath = $regD1; Quiet = $true }
Assert 'D1a cooled target -> exit 0, config untouched' ($r.Exit -eq 0 -and (Get-Sha256 $schedCfg) -eq $schedH0 -and $r.All -match 'cooling/exhausted') "exit=$($r.Exit) out=$($r.Output.Substring(0, [Math]::Min(160, $r.Output.Length)))"
Write-Registry $regD1 'corrupt'
$r = Invoke-Script $schedScript @{ ConfigPath = $schedCfg; OffPeakModel = $schedOff; PeakModel = $schedPeak; AsOfUtc = $schedWhen; CooldownRegistryPath = $regD1; Quiet = $true }
Assert 'D1b corrupt registry -> exit 1, config untouched' ($r.Exit -eq 1 -and (Get-Sha256 $schedCfg) -eq $schedH0) "exit=$($r.Exit)"
Write-Registry $regD1 'clean'
$r = Invoke-Script $schedScript @{ ConfigPath = $schedCfg; OffPeakModel = $schedOff; PeakModel = $schedPeak; AsOfUtc = $schedWhen; CooldownRegistryPath = $regD1; Quiet = $true }
$j = Get-Content -Raw $schedCfg | ConvertFrom-Json
Assert 'D1c healthy registry -> applies (exit 2, model switched)' ($r.Exit -eq 2 -and [string]$j.agents.'time-routed'.model -eq $schedOff) "exit=$($r.Exit) model=$($j.agents.'time-routed'.model)"

# ---- D2. perry-fallback --------------------------------------------------------
Write-Host 'D2 perry-fallback'
$perryPrimary = 'demo/primary-planner'
$perryFallback = 'demo/fallback-planner'
$perryDefault = 'demo/default-model'
$perryFixture = @"
{
	"`$schema": "https://opencode.ai/config.json",
	"model": "$perryDefault",
	"agents": {
		"plan": {
			"steps": 500,
			"model": "$perryPrimary"
		}
	}
}
"@
function New-PerryConfig {
    param([string]$Name)
    $p = Join-Path $work $Name
    Write-Fixture $p $perryFixture
    return $p
}
# closed port (no listener) => connection refused => probe unreachable, no network dependency
function Get-FreePort {
    $l = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 0
    $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
    return $port
}
$deadUrl = "http://127.0.0.1:$(Get-FreePort)/"
$perryCfg = New-PerryConfig 'd2-perry.json'
$perryH0 = Get-Sha256 $perryCfg
$regD2 = Join-Path $work 'd2-cooldown.json'
Write-Registry $regD2 ('cool:' + $perryFallback)
$r = Invoke-Script $perryScript @{ ConfigPath = $perryCfg; ExternalModel = $perryPrimary; FallbackModel = $perryFallback; ProbeUrl = $deadUrl; TimeoutSec = 5; CooldownRegistryPath = $regD2; Quiet = $true }
Assert 'D2a cooled fallback -> exit 0, config untouched' ($r.Exit -eq 0 -and (Get-Sha256 $perryCfg) -eq $perryH0 -and $r.All -match 'cooling/exhausted') "exit=$($r.Exit)"
Write-Registry $regD2 'corrupt'
$r = Invoke-Script $perryScript @{ ConfigPath = $perryCfg; ExternalModel = $perryPrimary; FallbackModel = $perryFallback; ProbeUrl = $deadUrl; TimeoutSec = 5; CooldownRegistryPath = $regD2; Quiet = $true }
Assert 'D2b corrupt registry -> exit 1, config untouched' ($r.Exit -eq 1 -and (Get-Sha256 $perryCfg) -eq $perryH0) "exit=$($r.Exit)"
Write-Registry $regD2 'clean'
$r = Invoke-Script $perryScript @{ ConfigPath = $perryCfg; ExternalModel = $perryPrimary; FallbackModel = $perryFallback; ProbeUrl = $deadUrl; TimeoutSec = 5; CooldownRegistryPath = $regD2; Quiet = $true; BackupDir = (Join-Path $work 'bk-d2') }
$j = Get-Content -Raw $perryCfg | ConvertFrom-Json
Assert 'D2c healthy registry -> fallback applied (exit 2)' ($r.Exit -eq 2 -and [string]$j.agents.plan.model -eq $perryFallback) "exit=$($r.Exit) model=$($j.agents.plan.model)"

# ---- D3. orchestrator-fallback --------------------------------------------------
Write-Host 'D3 orchestrator-fallback'
$orchPrimary = 'demo/primary-orchestrator'
$orchFallback = 'demo/fallback-orchestrator'
$orchFixture = @"
{
	"`$schema": "https://opencode.ai/config.json",
	"model": "demo/default-model",
	"agents": {
		"orchestrator": {
			"steps": 500,
			"model": "$orchPrimary"
		}
	}
}
"@
$orchCfg = Join-Path $work 'd3-orch.json'
Write-Fixture $orchCfg $orchFixture
$orchH0 = Get-Sha256 $orchCfg
$regD3 = Join-Path $work 'd3-cooldown.json'
Write-Registry $regD3 ('cool:' + $orchFallback)
$r = Invoke-Script $orchFbScript @{ ConfigPath = $orchCfg; PrimaryModel = $orchPrimary; FallbackModel = $orchFallback; ProbeUrl = $deadUrl; TimeoutSec = 5; CooldownRegistryPath = $regD3; Quiet = $true }
Assert 'D3a cooled fallback -> exit 0, config untouched' ($r.Exit -eq 0 -and (Get-Sha256 $orchCfg) -eq $orchH0 -and $r.All -match 'cooling/exhausted') "exit=$($r.Exit)"
Write-Registry $regD3 'corrupt'
$r = Invoke-Script $orchFbScript @{ ConfigPath = $orchCfg; PrimaryModel = $orchPrimary; FallbackModel = $orchFallback; ProbeUrl = $deadUrl; TimeoutSec = 5; CooldownRegistryPath = $regD3; Quiet = $true }
Assert 'D3b corrupt registry -> exit 1, config untouched' ($r.Exit -eq 1 -and (Get-Sha256 $orchCfg) -eq $orchH0) "exit=$($r.Exit)"
Write-Registry $regD3 'clean'
$r = Invoke-Script $orchFbScript @{ ConfigPath = $orchCfg; PrimaryModel = $orchPrimary; FallbackModel = $orchFallback; ProbeUrl = $deadUrl; TimeoutSec = 5; CooldownRegistryPath = $regD3; Quiet = $true; BackupDir = (Join-Path $work 'bk-d3') }
$j = Get-Content -Raw $orchCfg | ConvertFrom-Json
Assert 'D3c healthy registry -> fallback applied (exit 2)' ($r.Exit -eq 2 -and [string]$j.agents.orchestrator.model -eq $orchFallback) "exit=$($r.Exit) model=$($j.agents.orchestrator.model)"

# ---- D4. orchestrator-escalate ---------------------------------------------------
Write-Host 'D4 orchestrator-escalate'
$escBase = 'demo/base-pin'
$escTarget = 'demo/cool-esc'
function New-EscConfig {
    param([string]$Name)
    $p = Join-Path $work $Name
    Write-Fixture $p ('{"model":"demo/top","agents":{"orchestrator":{"model":"' + $escBase + '"}}}')
    return $p
}
$regD4 = Join-Path $work 'd4-cooldown.json'
# healthy escalate
$escCfg = New-EscConfig 'd4-esc-ok.json'
$escState = Join-Path $work 'd4-state-ok.json'
Write-Registry $regD4 'clean'
$r = Invoke-Script $escalateScript @{ ConfigPath = $escCfg; StatePath = $escState; EscalateModel = $escTarget; CooldownRegistryPath = $regD4; Quiet = $true; Escalate = $true }
$j = Get-Content -Raw $escCfg | ConvertFrom-Json
$st = Get-Content -Raw $escState | ConvertFrom-Json
Assert 'D4a healthy -> escalated (exit 2, pin + state)' ($r.Exit -eq 2 -and [string]$j.agents.orchestrator.model -eq $escTarget -and $st.escalated -eq $true -and [string]$st.saved_model -eq $escBase) "exit=$($r.Exit) model=$($j.agents.orchestrator.model) escalated=$($st.escalated)"
# cooled escalate target
$escCfg2 = New-EscConfig 'd4-esc-cool.json'
$escState2 = Join-Path $work 'd4-state-cool.json'
$escH0 = Get-Sha256 $escCfg2
Write-Registry $regD4 ('cool:' + $escTarget)
$r = Invoke-Script $escalateScript @{ ConfigPath = $escCfg2; StatePath = $escState2; EscalateModel = $escTarget; CooldownRegistryPath = $regD4; Quiet = $true; Escalate = $true }
Assert 'D4b cooled escalate target -> exit 0, config + state untouched' ($r.Exit -eq 0 -and (Get-Sha256 $escCfg2) -eq $escH0 -and -not (Test-Path $escState2) -and $r.All -match 'cooling/exhausted') "exit=$($r.Exit)"
# corrupt registry
$escCfg3 = New-EscConfig 'd4-esc-corrupt.json'
$escState3 = Join-Path $work 'd4-state-corrupt.json'
$escH1 = Get-Sha256 $escCfg3
Write-Registry $regD4 'corrupt'
$r = Invoke-Script $escalateScript @{ ConfigPath = $escCfg3; StatePath = $escState3; EscalateModel = $escTarget; CooldownRegistryPath = $regD4; Quiet = $true; Escalate = $true }
Assert 'D4c corrupt registry -> exit 1 (fail closed), config untouched' ($r.Exit -eq 1 -and (Get-Sha256 $escCfg3) -eq $escH1 -and -not (Test-Path $escState3)) "exit=$($r.Exit)"
# restore exemption: saved model is cooling, restore still proceeds with WARN
$escCfg4 = New-EscConfig 'd4-restore.json'
# put the config into the escalated state first
Write-Fixture $escCfg4 ('{"model":"demo/top","agents":{"orchestrator":{"model":"' + $escTarget + '"}}}')
$escState4 = Join-Path $work 'd4-state-restore.json'
$stSeed = '{"failures":1,"first_failure_at":null,"escalated":true,"saved_model":"' + $escBase + '","escalated_at":null}'
Write-Fixture $escState4 $stSeed
Write-Registry $regD4 ('cool:' + $escBase)
$r = Invoke-Script $escalateScript @{ ConfigPath = $escCfg4; StatePath = $escState4; EscalateModel = $escTarget; CooldownRegistryPath = $regD4; Quiet = $true; Restore = $true }
$j = Get-Content -Raw $escCfg4 | ConvertFrom-Json
Assert 'D4d cooled restore target -> restores anyway + WARN (exit 0)' ($r.Exit -eq 0 -and [string]$j.agents.orchestrator.model -eq $escBase -and $r.All -match 'WARN') "exit=$($r.Exit) model=$($j.agents.orchestrator.model)"

# ---- D5. overnight-oscar ----------------------------------------------------------
Write-Host 'D5 overnight-oscar'
$onBase = 'demo/base'
$onTarget = 'demo/cool'
function New-OvernightConfig {
    param([string]$Name)
    $p = Join-Path $work $Name
    Write-Fixture $p ('{"model":"' + $onBase + '","agents":{"orchestrator":{"model":"' + $onBase + '"}},"providers":{"demo":{"models":{"base":{"name":"Demo Base"},"cool":{"name":"Demo Cool"}}}}}')
    return $p
}
$regD5 = Join-Path $work 'd5-cooldown.json'
# healthy enable
$onCfg = New-OvernightConfig 'd5-enable-ok.json'
$onState = Join-Path $work 'd5-state-ok.json'
Write-Registry $regD5 'clean'
$r = Invoke-Script $overnightScript @{ ConfigPath = $onCfg; StatePath = $onState; Model = $onTarget; CooldownRegistryPath = $regD5; SkipHealthCheck = $true; Enable = $true }
$j = Get-Content -Raw $onCfg | ConvertFrom-Json
Assert 'D5a healthy -> enabled (exit 0, both pins switched)' ($r.Exit -eq 0 -and [string]$j.model -eq $onTarget -and [string]$j.agents.orchestrator.model -eq $onTarget) "exit=$($r.Exit) model=$($j.model)"
# cooled enable
$onCfg2 = New-OvernightConfig 'd5-enable-cool.json'
$onState2 = Join-Path $work 'd5-state-cool.json'
$onH0 = Get-Sha256 $onCfg2
Write-Registry $regD5 ('cool:' + $onTarget)
$r = Invoke-Script $overnightScript @{ ConfigPath = $onCfg2; StatePath = $onState2; Model = $onTarget; CooldownRegistryPath = $regD5; SkipHealthCheck = $true; Enable = $true }
Assert 'D5b cooled target -> exit 0, config + state untouched' ($r.Exit -eq 0 -and (Get-Sha256 $onCfg2) -eq $onH0 -and -not (Test-Path $onState2) -and $r.All -match 'cooling/exhausted') "exit=$($r.Exit)"
# corrupt registry
$onCfg3 = New-OvernightConfig 'd5-enable-corrupt.json'
$onState3 = Join-Path $work 'd5-state-corrupt.json'
$onH1 = Get-Sha256 $onCfg3
Write-Registry $regD5 'corrupt'
$r = Invoke-Script $overnightScript @{ ConfigPath = $onCfg3; StatePath = $onState3; Model = $onTarget; CooldownRegistryPath = $regD5; SkipHealthCheck = $true; Enable = $true }
Assert 'D5c corrupt registry -> exit 1 (fail closed), config untouched' ($r.Exit -eq 1 -and (Get-Sha256 $onCfg3) -eq $onH1 -and -not (Test-Path $onState3)) "exit=$($r.Exit)"

# ---- D6. toggle-local-remote (module + deployed layouts) ---------------------------
Write-Host 'D6 toggle-local-remote'
$toggleFixture = @"
{
	"`$schema": "https://opencode.ai/config.json",
	"model": "demo/remote",
	"agents": {
		"orchestrator": {
			"model": "demo/remote"
		}
	}
}
"@
$adapterPath = Join-Path $work 'd6-adapter.json'
Write-Fixture $adapterPath '{"remoteModel":"demo/remote","localModel":"demo/local"}'
function New-ToggleConfig {
    param([string]$Name)
    $p = Join-Path $work $Name
    Write-Fixture $p $toggleFixture
    return $p
}
$regD6 = Join-Path $work 'd6-cooldown.json'
# healthy Local switch (module copy)
$togCfg = New-ToggleConfig 'd6-toggle-ok.json'
Write-Registry $regD6 'clean'
$r = Invoke-Script $toggleModuleScript @{ ConfigPath = $togCfg; AdapterPath = $adapterPath; BackupDir = (Join-Path $work 'bk-d6'); CooldownRegistryPath = $regD6; Mode = 'Local' }
$j = Get-Content -Raw $togCfg | ConvertFrom-Json
Assert 'D6a healthy -> switched Local (exit 0, both pins)' ($r.Exit -eq 0 -and [string]$j.model -eq 'demo/local' -and [string]$j.agents.orchestrator.model -eq 'demo/local') "exit=$($r.Exit) model=$($j.model)"
# cooled target (module copy)
$togCfg2 = New-ToggleConfig 'd6-toggle-cool.json'
$togH0 = Get-Sha256 $togCfg2
Write-Registry $regD6 'cool:demo/local'
$r = Invoke-Script $toggleModuleScript @{ ConfigPath = $togCfg2; AdapterPath = $adapterPath; BackupDir = (Join-Path $work 'bk-d6b'); CooldownRegistryPath = $regD6; Mode = 'Local' }
Assert 'D6b cooled target -> exit 0, config untouched + WARN' ($r.Exit -eq 0 -and (Get-Sha256 $togCfg2) -eq $togH0 -and $r.All -match 'cooling/exhausted') "exit=$($r.Exit)"
# corrupt registry (module copy)
Write-Registry $regD6 'corrupt'
$r = Invoke-Script $toggleModuleScript @{ ConfigPath = $togCfg2; AdapterPath = $adapterPath; BackupDir = (Join-Path $work 'bk-d6c'); CooldownRegistryPath = $regD6; Mode = 'Local' }
Assert 'D6c corrupt registry -> exit 1 (fail closed), config untouched' ($r.Exit -eq 1 -and (Get-Sha256 $togCfg2) -eq $togH0) "exit=$($r.Exit)"
# deployed layout resolves the shared helper too (candidate path ..\..\modules\...)
$togCfg3 = New-ToggleConfig 'd6-toggle-deployed.json'
$togH1 = Get-Sha256 $togCfg3
Write-Registry $regD6 'cool:demo/local'
$r = Invoke-Script $toggleDeployedScript @{ ConfigPath = $togCfg3; AdapterPath = $adapterPath; BackupDir = (Join-Path $work 'bk-d6d'); CooldownRegistryPath = $regD6; Mode = 'Local' }
Assert 'D6d deployed copy: cooled target -> exit 0, config untouched' ($r.Exit -eq 0 -and (Get-Sha256 $togCfg3) -eq $togH1 -and $r.All -match 'cooling/exhausted') "exit=$($r.Exit)"
# Bootstrap-deployed live layout (T1147 corrective #1274): <live>/skills/
# local-remote-toggle with the helper deployed by factory-tools into the
# sibling <live>/tools/. No repo modules/ layout exists here, so the
# installed-layout candidate (..\..\tools\model-pin-cooldown.ps1) must win.
$d6Live = Join-Path $work 'd6-live'
$d6SkillsDir = Join-Path $d6Live 'skills\local-remote-toggle'
New-Item -ItemType Directory -Force -Path $d6SkillsDir | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $d6Live 'tools') | Out-Null
$d6Script = Join-Path $d6SkillsDir 'toggle-local-remote.ps1'
Copy-Item -LiteralPath $toggleDeployedScript -Destination $d6Script
$d6Helper = Join-Path $d6Live 'tools\model-pin-cooldown.ps1'
Copy-Item -LiteralPath $helperModule -Destination $d6Helper
$togCfg4 = New-ToggleConfig 'd6-toggle-installed.json'
Write-Registry $regD6 'clean'
$r = Invoke-Script $d6Script @{ ConfigPath = $togCfg4; AdapterPath = $adapterPath; BackupDir = (Join-Path $work 'bk-d6e'); CooldownRegistryPath = $regD6; Mode = 'Local' }
$j4 = Get-Content -Raw $togCfg4 | ConvertFrom-Json
Assert 'D6e installed layout: healthy -> switched Local (exit 0, both pins)' ($r.Exit -eq 0 -and [string]$j4.model -eq 'demo/local' -and [string]$j4.agents.orchestrator.model -eq 'demo/local') "exit=$($r.Exit) model=$($j4.model)"
$togCfg5 = New-ToggleConfig 'd6-toggle-installed-cool.json'
$togH2 = Get-Sha256 $togCfg5
Write-Registry $regD6 'cool:demo/local'
$r = Invoke-Script $d6Script @{ ConfigPath = $togCfg5; AdapterPath = $adapterPath; BackupDir = (Join-Path $work 'bk-d6f'); CooldownRegistryPath = $regD6; Mode = 'Local' }
Assert 'D6f installed layout: cooled target -> exit 0, config untouched + WARN' ($r.Exit -eq 0 -and (Get-Sha256 $togCfg5) -eq $togH2 -and $r.All -match 'cooling/exhausted') "exit=$($r.Exit)"

# ---- D7. profile-render --------------------------------------------------------------
Write-Host 'D7 profile-render'
$profilePath = Join-Path $work 'd7-profile.json'
Write-Fixture $profilePath '{"schema":1,"providers":{},"model":"demo/cool","agents":{"orchestrator":{"model":"demo/warm"}}}'
$regD7 = Join-Path $work 'd7-cooldown.json'
# healthy render (registry absent)
$outOk = Join-Path $work 'd7-out-ok.json'
Write-Registry $regD7 'absent'
$r = Invoke-Script $profileRenderScript @{ RenderProfile = $profilePath; RenderOutPath = $outOk; CooldownRegistryPath = (Join-Path $work 'nope.json') }
Assert 'D7a healthy (registry absent) -> renders out file (exit 0)' ($r.Exit -eq 0 -and (Test-Path $outOk) -and ((Get-Content -Raw $outOk) -match 'demo/cool')) "exit=$($r.Exit) out=$(Test-Path $outOk)"
# cooled pin -> skip render
$outCool = Join-Path $work 'd7-out-cool.json'
Write-Registry $regD7 'cool:demo/cool'
$r = Invoke-Script $profileRenderScript @{ RenderProfile = $profilePath; RenderOutPath = $outCool; CooldownRegistryPath = $regD7 }
Assert 'D7b cooled pin -> exit 0, no out file + WARN' ($r.Exit -eq 0 -and -not (Test-Path $outCool) -and $r.All -match 'cooling/exhausted') "exit=$($r.Exit) out=$(Test-Path $outCool)"
# cooled agent pin (agents section, not top-level)
Write-Registry $regD7 'cool:demo/warm'
$r = Invoke-Script $profileRenderScript @{ RenderProfile = $profilePath; RenderOutPath = $outCool; CooldownRegistryPath = $regD7 }
Assert 'D7c cooled agents pin -> exit 0, no out file' ($r.Exit -eq 0 -and -not (Test-Path $outCool)) "exit=$($r.Exit) out=$(Test-Path $outCool)"
# corrupt registry -> refuse (fresh out path: independent of D7c's outcome)
Write-Registry $regD7 'corrupt'
$outCorrupt = Join-Path $work 'd7-out-corrupt.json'
$r = Invoke-Script $profileRenderScript @{ RenderProfile = $profilePath; RenderOutPath = $outCorrupt; CooldownRegistryPath = $regD7 }
Assert 'D7d corrupt registry -> exit 1 (fail closed), no out file' ($r.Exit -eq 1 -and -not (Test-Path $outCorrupt)) "exit=$($r.Exit) out=$(Test-Path $outCorrupt)"

# =============================================================================
# E. non-interference proof + cleanup
# =============================================================================
Write-Host 'E. non-interference'
if ($null -ne $liveConfig) {
    Assert 'E01 live opencode.json unchanged (SHA-256 identical)' ((Get-Sha256 $liveConfig) -eq $liveBefore)
}
else {
    Assert 'E01 live opencode.json absent on this host (nothing to compare; skip)' $true
}

Write-Host ''
Write-Host ("model-pin-cooldown-tests: pass={0} fail={1} (host={2})" -f $script:pass, $script:fail, $PSVersionTable.PSVersion.ToString())
if ($script:fail -gt 0) {
    Write-Host ('FAILURES: ' + ($script:failures.ToArray() -join '; ')) -ForegroundColor Red
    exit 1
}
try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
exit 0
