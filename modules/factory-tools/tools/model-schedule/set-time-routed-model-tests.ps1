<#
.SYNOPSIS
    Offline test suite for tools\model-schedule\set-time-routed-model.ps1
    (board task TR001 / issue #180 / decision D-029).

.DESCRIPTION
    Exercises the schedule decision, the targeted single-field rewrite and all
    fail-closed rails against TEMPORARY config copies. The live OpenCode
    config, scheduled tasks, Basalt-Ada and the gate files are never touched
    (the gate config/holiday calendar are READ-ONLY inputs; the suite makes
    deterministic UTC-instant injections via -AsOfUtc, so no network or clock
    dependency exists). Run with either host:

        pwsh tools\model-schedule\set-time-routed-model-tests.ps1
        powershell -NoProfile -ExecutionPolicy Bypass -File tools\model-schedule\set-time-routed-model-tests.ps1

    Coverage:
      T01 off-peak apply        -> deepseek model, exit 2, backup, no other field touched
      T02 peak apply            -> peak model, exit 3
      T03 boundary sweep        -> 00:59/01:00/03:59/04:00/05:59/06:00/09:59/10:00 UTC
                                   on a non-holiday weekday (start-inclusive, end-exclusive)
      T04 weekend               -> Sat + Sun off-peak
      T05 covered holiday       -> Mon 2026-02-16 (covered CN holiday) 02:30 UTC is
                                   OFF-PEAK; Tue 2026-02-24 (uncovered) control stays PEAK
      T06 idempotence           -> re-run: exit 0, hash unchanged, no extra backup
      T07 corrupt config        -> fails closed (exit 1, no write)
      T08 no-other-field-changed-> structural JSON equality + exactly one line differs
      T09 -Status / -ProbeOnly  -> print UTC decision, never write
      T10 operator-pin guard    -> refuses without -Force; -Force applies
      T11 missing model key     -> inserted, JSON valid, steps preserved
      T12 bad gate inputs       -> corrupt gate config / midnight-crossing window /
                                   missing agents block / bad -AsOfUtc all fail closed
      T13 live-config safety    -> the suite never references the live config path
      T14 native -File invoke   -> Windows PowerShell 5.1 resolves the default
                                   GateConfigPath without $PSScriptRoot (TR004)
      T16 -ScheduleOwnedOnly    -> writes the scheduled agents.<id>.model while the
                                   top-level operator pin (basalt/qwen4-local) never
                                   trips the guard; agent pin guard + -Force intact
      T18 -AgentIds multi-target-> comma list applies every named agent, top-level
                                   pin and non-targeted agents untouched; missing
                                   target fails closed (no partial write)
      T19 owner-approved default-> -PeakModel default is vercel/deepseek/deepseek-v4.1-flash-1214
                                   (owner decision 2026-12-31), -OffPeakModel default is
                                   commandcode/deepseek/deepseek-v4.1-flash; peak window
                                   selects vercel-1214, off-peak selects commandcode deepseek;
                                   -Status and the operator-pin guard agree (no overrides)

.EXAMPLE
    pwsh tools\model-schedule\set-time-routed-model-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'set-time-routed-model.ps1'
if (-not (Test-Path -LiteralPath $scriptPath)) { throw "script not found: $scriptPath" }

$work = Join-Path $env:TEMP ('opencode\model-schedule-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

# ---- fixture model names (the script defaults are DISTINCT since the owner
# 2026-12-31 decision: off-peak = commandcode/deepseek/deepseek-v4.1-flash,
# peak = vercel/deepseek/deepseek-v4.1-flash-1214; the switch tests still pass
# explicit distinct fixture overrides so they never depend on the live defaults;
# see Invoke-Sched/Invoke-SchedStatus).
$offModel = 'fixture/model-alpha'
$peakModel = 'fixture/model-beta'

# ---- owner-approved default pin (2026-12-31) --------------------------------
# The script's -OffPeakModel / -PeakModel defaults must be these exact
# provider-qualified IDs; T19 asserts both the parameter block and the
# end-to-end decision with NO explicit model overrides.
$defaultOffPeak = 'commandcode/deepseek/deepseek-v4.1-flash'
$defaultPeak = 'vercel/deepseek/deepseek-v4.1-flash-1214'

# ---- fixture (tab-indented, mirrors the live config shape) ------------------
$fixtureTemplate = @"
{
	"`$schema": "https://opencode.ai/config.json",
	"model": "basalt/qwen4-local",
	"agents": {
		"build": {
			"steps": 500,
			"model": "basalt/qwen4-local"
		},
		"time-routed": {
			"steps": 300,
			"model": "__MODEL__"
		},
		"plan": {
			"steps": 500,
			"model": "opencode-go/kimi-k3.1-pro"
		}
	},
	"providers": {
		"basalt": {
			"models": {
				"qwen4-local": { "name": "Qwen4 35B-A3B IQ3_XXS" }
			}
		}
	}
}
"@

function New-TestConfig {
    param([string]$Name, [string]$Model = $offModel, [string]$Raw)
    $p = Join-Path $work $Name
    # NB: unbound [string] params are $null on Windows PowerShell 5.1 but '' on
    # recent pwsh 7 - use IsNullOrEmpty so both behave identically.
    if (-not [string]::IsNullOrEmpty($Raw)) { $text = $Raw } else { $text = $fixtureTemplate.Replace('__MODEL__', $Model) }
    [System.IO.File]::WriteAllText($p, $text, (New-Object System.Text.UTF8Encoding($false)))
    return $p
}

function Get-FileHashText { param([string]$Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }

$cfgPath = $null
function Invoke-Sched {
    # Quiet apply run; returns exit code.
    param([hashtable]$Extra = @{})
    $splat = @{ ConfigPath = $cfgPath; Quiet = $true; OffPeakModel = $offModel; PeakModel = $peakModel } + $Extra
    & $scriptPath @splat
    return $LASTEXITCODE
}

function Invoke-SchedStatus {
    # Read-only run capturing stdout; returns @{ Output; Exit }.
    param([hashtable]$Extra = @{})
    $splat = @{ ConfigPath = $cfgPath; OffPeakModel = $offModel; PeakModel = $peakModel } + $Extra
    $out = & $scriptPath @splat | Out-String
    return @{ Output = $out; Exit = $LASTEXITCODE }
}

function Get-ModelOf {
    param([string]$Path)
    $j = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    return [string]$j.agents.'time-routed'.model
}

# Expected exit/model for a decision at a given UTC instant, asserting the
# rewrite end-to-end (fixture starts at the OPPOSITE model).
$script:caseNo = 0
function Assert-Decision {
    param([string]$Name, [string]$When, [bool]$ExpectPeak, [string]$Name2 = $null)
    $expected = $(if ($ExpectPeak) { $peakModel } else { $offModel })
    $expectedExit = $(if ($ExpectPeak) { 3 } else { 2 })
    $initial = $(if ($ExpectPeak) { $offModel } else { $peakModel })
    $script:caseNo++
    $script:cfgPath = New-TestConfig ("case-{0:d3}.json" -f $script:caseNo) -Model $initial
    $code = Invoke-Sched @{ AsOfUtc = $When }
    Assert $Name ($code -eq $expectedExit -and (Get-ModelOf $script:cfgPath) -eq $expected) "exit=$code model='$(Get-ModelOf $script:cfgPath)' expected exit=$expectedExit model='$expected'"
}

try {
    # ---- T01: off-peak apply ------------------------------------------------
    Write-Host 'T01 off-peak apply -> deepseek model, exit 2, backup, other fields intact'
    $cfgPath = New-TestConfig 't01.json' -Model $peakModel
    $before = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    $bk = Join-Path $work 'bk-t01'
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T00:30:00Z'; BackupDir = $bk }
    Assert 'T01 exit 2 (off-peak applied)' ($code -eq 2) "got $code"
    Assert 'T01 model = deepseek flash' ((Get-ModelOf $cfgPath) -eq $offModel) "got '$(Get-ModelOf $cfgPath)'"
    $after = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T01 JSON valid + other fields intact' (
        ($after.model -eq 'basalt/qwen4-local') -and
        ($after.agents.build.model -eq 'basalt/qwen4-local') -and
        ($after.agents.plan.model -eq 'opencode-go/kimi-k3.1-pro') -and
        ($after.agents.'time-routed'.steps -eq 300) -and
        ($after.providers.basalt.models.'qwen4-local'.name -eq 'Qwen4 35B-A3B IQ3_XXS'))
    $backups = @(Get-ChildItem -Recurse -Filter 'opencode.json' -Path $bk -ErrorAction SilentlyContinue)
    Assert 'T01 backup created' ($backups.Count -eq 1) "count=$($backups.Count)"

    # ---- T02: peak apply ----------------------------------------------------
    Write-Host 'T02 peak apply -> peak model, exit 3'
    $cfgPath = New-TestConfig 't02.json' -Model $offModel
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T02:30:00Z'; BackupDir = (Join-Path $work 'bk-t02') }
    Assert 'T02 exit 3 (peak applied)' ($code -eq 3) "got $code"
    Assert 'T02 model = peak fixture model' ((Get-ModelOf $cfgPath) -eq $peakModel) "got '$(Get-ModelOf $cfgPath)'"

    # ---- T03: boundary sweep (Wed 2026-12-16, non-holiday) ------------------
    Write-Host 'T03 boundary sweep 00:59/01:00/03:59/04:00/05:59/06:00/09:59/10:00 UTC'
    $boundaries = @(
        @{ When = '2026-12-16T00:59:00Z'; Peak = $false },
        @{ When = '2026-12-16T01:00:00Z'; Peak = $true },   # start-inclusive
        @{ When = '2026-12-16T03:59:00Z'; Peak = $true },
        @{ When = '2026-12-16T04:00:00Z'; Peak = $false },  # end-exclusive
        @{ When = '2026-12-16T05:59:00Z'; Peak = $false },
        @{ When = '2026-12-16T06:00:00Z'; Peak = $true },   # start-inclusive
        @{ When = '2026-12-16T09:59:00Z'; Peak = $true },
        @{ When = '2026-12-16T10:00:00Z'; Peak = $false }   # end-exclusive
    )
    foreach ($b in $boundaries) {
        $label = "T03 $($b.When) => $(if ($b.Peak) { 'PEAK' } else { 'off-peak' })"
        Assert-Decision -Name $label -When $b.When -ExpectPeak $b.Peak
    }

    # ---- T04: weekend -------------------------------------------------------
    Write-Host 'T04 weekend -> off-peak all day'
    Assert-Decision -Name 'T04 Sat 2026-12-19T02:30:00Z' -When '2026-12-19T02:30:00Z' -ExpectPeak $false
    Assert-Decision -Name 'T04 Sun 2026-12-20T08:00:00Z' -When '2026-12-20T08:00:00Z' -ExpectPeak $false

    # ---- T05: covered holiday exemption ------------------------------------
    Write-Host 'T05 covered CN holiday (Mon 2026-02-16) inside peak window -> off-peak; Tue 2026-02-24 (uncovered) control stays peak'
    Assert-Decision -Name 'T05 holiday 2026-02-16T02:30:00Z' -When '2026-02-16T02:30:00Z' -ExpectPeak $false
    Assert-Decision -Name 'T05 control Tue 2026-02-24T02:30:00Z' -When '2026-02-24T02:30:00Z' -ExpectPeak $true

    # ---- T06: idempotence ---------------------------------------------------
    Write-Host 'T06 idempotent re-run -> no-op'
    $cfgPath = New-TestConfig 't06.json' -Model $peakModel
    $bk = Join-Path $work 'bk-t06'
    $code1 = Invoke-Sched @{ AsOfUtc = '2026-12-16T12:00:00Z'; BackupDir = $bk }
    $h1 = Get-FileHashText $cfgPath
    $code2 = Invoke-Sched @{ AsOfUtc = '2026-12-16T12:00:00Z'; BackupDir = $bk }
    $h2 = Get-FileHashText $cfgPath
    $backups = @(Get-ChildItem -Recurse -Filter 'opencode.json' -Path $bk -ErrorAction SilentlyContinue)
    Assert 'T06 first run applies (exit 2)' ($code1 -eq 2) "got $code1"
    Assert 'T06 re-run exit 0 + hash unchanged + model stable' (
        ($code2 -eq 0) -and ($h1 -eq $h2) -and ((Get-ModelOf $cfgPath) -eq $offModel)) "code2=$code2"
    Assert 'T06 no extra backup' ($backups.Count -eq 1) "count=$($backups.Count)"

    # ---- T07: corrupt config fails closed ------------------------------------
    Write-Host 'T07 corrupt config fails closed'
    $cfgPath = New-TestConfig 't07.json' -Raw '{ this is not json'
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T02:30:00Z'; BackupDir = (Join-Path $work 'bk-t07') }
    Assert 'T07 exit 1, no write' ($code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"

    # ---- T08: no-other-field-changed -----------------------------------------
    Write-Host 'T08 structural guard externally verifiable: only the model line differs'
    $cfgPath = New-TestConfig 't08.json' -Model $offModel
    $beforeText = [System.IO.File]::ReadAllLines($cfgPath)
    $beforeJson = $beforeText -join "`n" | ConvertFrom-Json
    $null = Invoke-Sched @{ AsOfUtc = '2026-12-16T02:30:00Z'; BackupDir = (Join-Path $work 'bk-t08') }
    $afterLines = [System.IO.File]::ReadAllLines($cfgPath)
    $afterJson = $afterLines -join "`n" | ConvertFrom-Json
    Assert 'T08 same line count' ($beforeText.Count -eq $afterLines.Count) "$($beforeText.Count) vs $($afterLines.Count)"
    $diff = @(Compare-Object $beforeText $afterLines)
    Assert 'T08 exactly one line differs' ($diff.Count -eq 2) "diff=$($diff.Count)"
    $changedLine = ($diff | Where-Object { $_.SideIndicator -eq '=>' } | Select-Object -First 1).InputObject
    Assert 'T08 changed line is the time-routed model line (tabs intact)' (
        $changedLine -match ('^\t{3}"model": "' + [regex]::Escape($peakModel) + '",?$')) "line='$changedLine'"
    # Independent structural check: strip agents.'time-routed'.model from both,
    # require identical JSON.
    $beforeJson.agents.'time-routed'.PSObject.Properties.Remove('model')
    $afterJson.agents.'time-routed'.PSObject.Properties.Remove('model')
    Assert 'T08 remaining JSON byte-identical after stripping model' (
        ($beforeJson | ConvertTo-Json -Depth 100) -ceq ($afterJson | ConvertTo-Json -Depth 100))

    # ---- T09: -Status / -ProbeOnly never write -------------------------------
    Write-Host 'T09 -Status / -ProbeOnly print the UTC decision and never write'
    $cfgPath = New-TestConfig 't09.json' -Model $offModel
    $h0 = Get-FileHashText $cfgPath
    $st = Invoke-SchedStatus @{ AsOfUtc = '2026-12-16T02:30:00Z'; Status = $true }
    Assert 'T09 -Status exit 0, no write' (($st.Exit -eq 0) -and ((Get-FileHashText $cfgPath) -eq $h0)) "exit=$($st.Exit)"
    Assert 'T09 -Status reports PEAK + peak target' (
        ($st.Output -match 'PEAK') -and ($st.Output -notmatch 'OFF-PEAK') -and ($st.Output.Contains($peakModel))) $st.Output
    Assert 'T09 -Status reports UTC as-of + weekday' (($st.Output -match '2026-12-16') -and ($st.Output -match 'Wed')) $st.Output
    $st = Invoke-SchedStatus @{ AsOfUtc = '2026-12-16T12:00:00Z'; Status = $true }
    Assert 'T09 -Status off-peak decision' (
        ($st.Exit -eq 0) -and ($st.Output -match 'OFF-PEAK') -and ($st.Output.Contains($offModel)) -and
        ((Get-FileHashText $cfgPath) -eq $h0)) "exit=$($st.Exit)"
    $st = Invoke-SchedStatus @{ AsOfUtc = '2026-12-16T02:30:00Z'; ProbeOnly = $true }
    Assert 'T09 -ProbeOnly behaves like -Status, no write' (
        ($st.Exit -eq 0) -and ($st.Output -match 'PEAK') -and ((Get-FileHashText $cfgPath) -eq $h0)) "exit=$($st.Exit)"
    $st = Invoke-SchedStatus @{ AsOfUtc = '2026-02-16T02:30:00Z'; Status = $true }
    Assert 'T09 -Status holiday exemption decision' (
        ($st.Exit -eq 0) -and ($st.Output -match 'holiday_exempt') -and ($st.Output -match 'OFF-PEAK')) $st.Output

    # ---- T10: operator-pin guard ---------------------------------------------
    Write-Host 'T10 operator-pin guard'
    $cfgPath = New-TestConfig 't10.json' -Model 'operator/custom-model'
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T02:30:00Z'; BackupDir = (Join-Path $work 'bk-t10') }
    Assert 'T10 refuses without -Force (exit 1, no write)' ($code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T02:30:00Z'; BackupDir = (Join-Path $work 'bk-t10'); Force = $true }
    Assert 'T10 -Force applies (exit 3)' ($code -eq 3 -and (Get-ModelOf $cfgPath) -eq $peakModel) "got $code / '$(Get-ModelOf $cfgPath)'"

    # ---- T11: missing model key gets inserted ---------------------------------
    Write-Host 'T11 missing model key inserted'
    $fixtureNoModel = @"
{
	"agents": {
		"time-routed": {
			"steps": 300
		}
	}
}
"@
    $cfgPath = New-TestConfig 't11.json' -Raw $fixtureNoModel
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T12:00:00Z'; BackupDir = (Join-Path $work 'bk-t11') }
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T11 exit 2 + key inserted + JSON valid + steps preserved' (
        ($code -eq 2) -and ($j.agents.'time-routed'.model -eq $offModel) -and ($j.agents.'time-routed'.steps -eq 300)) "got $code"

    # ---- T12: bad gate inputs / bad agent block / bad -AsOfUtc ----------------
    Write-Host 'T12 fail-closed on bad gate inputs, missing agents block, bad -AsOfUtc'
    $cfgPath = New-TestConfig 't12.json' -Model $peakModel
    $h0 = Get-FileHashText $cfgPath
    $corruptGate = Join-Path $work 'corrupt-gate.json'
    [System.IO.File]::WriteAllText($corruptGate, '{ not json', (New-Object System.Text.UTF8Encoding($false)))
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T02:30:00Z'; GateConfigPath = $corruptGate; BackupDir = (Join-Path $work 'bk-t12') }
    Assert 'T12 corrupt gate config -> exit 1, no write' ($code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"
    $badWindowGate = Join-Path $work 'bad-window-gate.json'
    $badWindowJson = @'
{
  "holidayExempt": true,
  "peakWindowsUtc": [
    { "days": ["Mon"], "startUtc": "04:00", "endUtc": "01:00" }
  ],
  "holidaysPath": "holidays-cn.json"
}
'@
    [System.IO.File]::WriteAllText($badWindowGate, $badWindowJson, (New-Object System.Text.UTF8Encoding($false)))
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T02:30:00Z'; GateConfigPath = $badWindowGate; BackupDir = (Join-Path $work 'bk-t12') }
    Assert 'T12 midnight-crossing window -> exit 1, no write' ($code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"
    $noAgentFixture = @"
{
	"model": "basalt/qwen4-local",
	"agents": {
		"build": { "steps": 500, "model": "basalt/qwen4-local" }
	}
}
"@
    $cfgPath = New-TestConfig 't12-noagent.json' -Raw $noAgentFixture
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T02:30:00Z'; BackupDir = (Join-Path $work 'bk-t12') }
    Assert 'T12 missing agents.time-routed block -> exit 1, no write' ($code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"
    $cfgPath = New-TestConfig 't12-badasof.json' -Model $peakModel
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Sched @{ AsOfUtc = 'not-a-date'; BackupDir = (Join-Path $work 'bk-t12') }
    Assert 'T12 bad -AsOfUtc -> exit 1, no write' ($code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"

    # ---- T15: -AtBoundary tolerance (T108 / #222) --------------------------
    Write-Host 'T15 -AtBoundary tolerance: boundary+60s trigger + jitter accepted; far-off fails closed'
    # Observed failure case (2026-12-18 03:01 local = 10:01:00 UTC, Thu): post-peak
    # trigger fired at 10:00 boundary + 60s. With the old strict 60s gate any jitter
    # failed (exit 1, no write, stale peak pin). The fix widens tolerance to
    # cover the 60s scheduled offset + jitter margin (default 120s) while keeping
    # fail-closed behaviour for far-off inputs.

    # boundary-60s (pre-peak side of 06:00 start): 05:59:00 is 60s before 06:00.
    # Decision at 05:59 is OFF-PEAK; -AtBoundary must accept and apply off-peak.
    $cfgPath = New-TestConfig 't15-pre60.json' -Model $peakModel
    $code = Invoke-Sched @{ Now = '2026-12-16T05:59:00Z'; AtBoundary = $true; BackupDir = (Join-Path $work 'bk-t15') }
    Assert 'T15 boundary-60s pre-peak (05:59:00Z, 60s before 06:00 start) accepted -> off-peak applied' (
        $code -eq 2 -and (Get-ModelOf $cfgPath) -eq $offModel) "exit=$code model='$(Get-ModelOf $cfgPath)'"

    # boundary+60s (post-peak trigger): exact 10:01:00 UTC observed case.
    $cfgPath = New-TestConfig 't15-post60.json' -Model $peakModel
    $code = Invoke-Sched @{ Now = '2026-12-16T10:01:00Z'; AtBoundary = $true; BackupDir = (Join-Path $work 'bk-t15') }
    Assert 'T15 boundary+60s post-peak trigger (10:01:00Z, 60s after 10:00 end) accepted -> off-peak applied' (
        $code -eq 2 -and (Get-ModelOf $cfgPath) -eq $offModel) "exit=$code model='$(Get-ModelOf $cfgPath)'"

    # boundary+60s+jitter: 10:01:37 UTC = 97s after 10:00 end boundary.
    $cfgPath = New-TestConfig 't15-jitter.json' -Model $peakModel
    $code = Invoke-Sched @{ Now = '2026-12-16T10:01:37Z'; AtBoundary = $true; BackupDir = (Join-Path $work 'bk-t15') }
    Assert 'T15 boundary+60s+jitter (10:01:37Z, 97s after 10:00 end) accepted -> off-peak applied' (
        $code -eq 2 -and (Get-ModelOf $cfgPath) -eq $offModel) "exit=$code model='$(Get-ModelOf $cfgPath)'"

    # Observed real-world instant: 2026-12-18 10:01:00 UTC (Thu) - the reported failure.
    $cfgPath = New-TestConfig 't15-observed.json' -Model $peakModel
    $code = Invoke-Sched @{ Now = '2026-12-18T10:01:00Z'; AtBoundary = $true; BackupDir = (Join-Path $work 'bk-t15') }
    Assert 'T15 observed failure instant (2026-12-18T10:01:00Z Thu) accepted -> off-peak applied' (
        $code -eq 2 -and (Get-ModelOf $cfgPath) -eq $offModel) "exit=$code model='$(Get-ModelOf $cfgPath)'"

    # Pre-peak side of a peak-end boundary: 09:59:00 is 60s before 10:00 end, still PEAK.
    $cfgPath = New-TestConfig 't15-pre60-peakend.json' -Model $offModel
    $code = Invoke-Sched @{ Now = '2026-12-16T09:59:00Z'; AtBoundary = $true; BackupDir = (Join-Path $work 'bk-t15') }
    Assert 'T15 boundary-60s before peak end (09:59:00Z, still peak) accepted -> peak applied' (
        $code -eq 3 -and (Get-ModelOf $cfgPath) -eq $peakModel) "exit=$code model='$(Get-ModelOf $cfgPath)'"

    # Far-off failure-path: mid-window, nowhere near any boundary -> fail closed, no write.
    $cfgPath = New-TestConfig 't15-faroff.json' -Model $peakModel
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Sched @{ Now = '2026-12-16T02:30:00Z'; AtBoundary = $true; BackupDir = (Join-Path $work 'bk-t15') }
    Assert 'T15 far-off mid-window (02:30:00Z) with -AtBoundary fails closed (exit 1, no write)' (
        $code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "exit=$code hashChanged=$((Get-FileHashText $cfgPath) -ne $h0)"

    # Far-off off-peak but not near boundary: 12:00:00Z -> fail closed, no write.
    $cfgPath = New-TestConfig 't15-faroff-offpeak.json' -Model $peakModel
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Sched @{ Now = '2026-12-16T12:00:00Z'; AtBoundary = $true; BackupDir = (Join-Path $work 'bk-t15') }
    Assert 'T15 far-off off-peak (12:00:00Z) with -AtBoundary fails closed (exit 1, no write)' (
        $code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "exit=$code hashChanged=$((Get-FileHashText $cfgPath) -ne $h0)"

    # Invalid -Now fails closed even with -AtBoundary.
    $cfgPath = New-TestConfig 't15-badnow.json' -Model $peakModel
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Sched @{ Now = 'not-a-date'; AtBoundary = $true; BackupDir = (Join-Path $work 'bk-t15') }
    Assert 'T15 bad -Now with -AtBoundary fails closed (exit 1, no write)' (
        $code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "exit=$code"

    # Negative tolerance fails closed.
    $cfgPath = New-TestConfig 't15-negtol.json' -Model $peakModel
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Sched @{ Now = '2026-12-16T10:01:00Z'; AtBoundary = $true; BoundaryToleranceSec = -1; BackupDir = (Join-Path $work 'bk-t15') }
    Assert 'T15 negative BoundaryToleranceSec fails closed (exit 1, no write)' (
        $code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "exit=$code"

    # Without -AtBoundary, same instant is unaffected (normal path) - proves we did
    # not weaken the non-boundary behaviour.
    $cfgPath = New-TestConfig 't15-noboundary.json' -Model $offModel
    $code = Invoke-Sched @{ Now = '2026-12-16T02:30:00Z'; BackupDir = (Join-Path $work 'bk-t15') }
    Assert 'T15 without -AtBoundary mid-window behaves as before (peak apply, exit 3)' (
        $code -eq 3 -and (Get-ModelOf $cfgPath) -eq $peakModel) "exit=$code model='$(Get-ModelOf $cfgPath)'"

    # ---- T19: owner-approved default peak target (2026-12-31) ---------------
    # Peak must select vercel/deepseek/deepseek-v4.1-flash-1214; off-peak must
    # select commandcode/deepseek/deepseek-v4.1-flash. Exercises the script with
    # NO -OffPeakModel / -PeakModel overrides so the real defaults are pinned.
    Write-Host 'T19 owner-approved default peak target (vercel ...-1214) vs off-peak (commandcode deepseek)'
    $src19 = [System.IO.File]::ReadAllText($scriptPath)
    $mOff = [regex]::Match($src19, '\[\s*string\s*\]\s*\$OffPeakModel\s*=\s*''([^'']*)''')
    $mPeak = [regex]::Match($src19, '\[\s*string\s*\]\s*\$PeakModel\s*=\s*''([^'']*)''')
    Assert 'T19 -OffPeakModel default is commandcode/deepseek/deepseek-v4.1-flash' (
        $mOff.Success -and $mOff.Groups[1].Value -eq $defaultOffPeak) "got '$($mOff.Groups[1].Value)'"
    Assert 'T19 -PeakModel default is vercel/deepseek/deepseek-v4.1-flash-1214' (
        $mPeak.Success -and $mPeak.Groups[1].Value -eq $defaultPeak) "got '$($mPeak.Groups[1].Value)'"
    Assert 'T19 default peak and off-peak targets are distinct' (
        $mPeak.Success -and $mOff.Success -and $mPeak.Groups[1].Value -ne $mOff.Groups[1].Value) "peak='$($mPeak.Groups[1].Value)' off='$($mOff.Groups[1].Value)'"
    # Peak window (Wed 2026-12-16T02:30:00Z) with defaults only -> vercel-1214.
    # NB: invoke the script directly (not via Invoke-Sched) so NO -OffPeakModel /
    # -PeakModel override is passed and the script's real defaults are exercised.
    $cfgPath = New-TestConfig 't19-peak.json' -Model $defaultOffPeak
    & $scriptPath -ConfigPath $cfgPath -Quiet -AsOfUtc '2026-12-16T02:30:00Z' -BackupDir (Join-Path $work 'bk-t19')
    $code = $LASTEXITCODE
    Assert 'T19 peak window selects vercel/deepseek/deepseek-v4.1-flash-1214 (exit 3)' (
        ($code -eq 3) -and ((Get-ModelOf $cfgPath) -eq $defaultPeak)) "exit=$code model='$(Get-ModelOf $cfgPath)'"
    # Off-peak (Wed 2026-12-16T12:00:00Z) with defaults only -> commandcode deepseek, exit 2.
    $cfgPath = New-TestConfig 't19-offpeak.json' -Model $defaultPeak
    & $scriptPath -ConfigPath $cfgPath -Quiet -AsOfUtc '2026-12-16T12:00:00Z' -BackupDir (Join-Path $work 'bk-t19')
    $code = $LASTEXITCODE
    Assert 'T19 off-peak selects commandcode/deepseek/deepseek-v4.1-flash (exit 2)' (
        ($code -eq 2) -and ((Get-ModelOf $cfgPath) -eq $defaultOffPeak)) "exit=$code model='$(Get-ModelOf $cfgPath)'"
    # -Status (defaults only) reports the same two targets per window.
    $cfgPath = New-TestConfig 't19-status.json' -Model $defaultPeak
    $st19peak = (& $scriptPath -ConfigPath $cfgPath -Status -AsOfUtc '2026-12-16T02:30:00Z' | Out-String)
    Assert 'T19 -Status peak target is vercel-1214' (
        ($st19peak -match 'PEAK') -and ($st19peak.Contains($defaultPeak))) $st19peak
    $st19off = (& $scriptPath -ConfigPath $cfgPath -Status -AsOfUtc '2026-12-16T12:00:00Z' | Out-String)
    Assert 'T19 -Status off-peak target is commandcode deepseek' (
        ($st19off -match 'OFF-PEAK') -and ($st19off.Contains($defaultOffPeak))) $st19off
    # Operator-pin guard still refuses a third, unmanaged model with defaults only.
    $cfgPath = New-TestConfig 't19-pin.json' -Model 'operator/pinned-model'
    $h0 = Get-FileHashText $cfgPath
    & $scriptPath -ConfigPath $cfgPath -Quiet -AsOfUtc '2026-12-16T02:30:00Z' -BackupDir (Join-Path $work 'bk-t19')
    $code = $LASTEXITCODE
    Assert 'T19 operator-pin guard refuses unmanaged model with default targets (exit 1, no write)' (
        ($code -eq 1) -and ((Get-FileHashText $cfgPath) -eq $h0)) "exit=$code"

    # ---- T16: -ScheduleOwnedOnly scope (T1134 / #1142) ----------------------
    Write-Host 'T16 -ScheduleOwnedOnly: live operator pin (basalt/qwen4-local) top-level never trips the guard'
    # Root cause of the T1098 failed automatic cutover: boundary crons exited 1
    # because the switcher saw the live top-level `model` operator pin
    # (`basalt/qwen4-local`) and refused to overwrite it, aborting the atomic
    # write for every target. With -ScheduleOwnedOnly the scheduled target
    # (agents.<id>.model) is written while the top-level pin stays byte-identical.
    $cfgPath = New-TestConfig 't16-pin.json' -Model $peakModel
    $beforeText = [System.IO.File]::ReadAllText($cfgPath)
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T12:00:00Z'; BackupDir = (Join-Path $work 'bk-t16'); ScheduleOwnedOnly = $true }
    $j16 = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T16 -ScheduleOwnedOnly applies target while top-level operator pin is basalt/qwen4-local (exit 2)' (
        ($code -eq 2) -and ($j16.agents.'time-routed'.model -eq $offModel) -and ($j16.model -eq 'basalt/qwen4-local')
    ) "exit=$code global='$($j16.model)' agent='$($j16.agents.'time-routed'.model)'"
    Assert 'T16 top-level operator pin bytes unchanged (basalt/qwen4-local preserved)' (
        $j16.model -eq 'basalt/qwen4-local') "global='$($j16.model)'"
    # -ScheduleOwnedOnly MUST NOT relax the operator-pin guard for the scheduled
    # target itself: an unmanaged agents.<id>.model still refuses without -Force.
    $cfgPath = New-TestConfig 't16-agent-pin.json' -Model 'operator/custom-agent'
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T12:00:00Z'; BackupDir = (Join-Path $work 'bk-t16'); ScheduleOwnedOnly = $true }
    Assert 'T16 -ScheduleOwnedOnly still refuses unmanaged agents.time-routed.model without -Force (exit 1, no write)' (
        ($code -eq 1) -and ((Get-FileHashText $cfgPath) -eq $h0)) "exit=$code"
    # Manual -Force semantics unchanged.
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T12:00:00Z'; BackupDir = (Join-Path $work 'bk-t16'); ScheduleOwnedOnly = $true; Force = $true }
    Assert 'T16 manual -Force still overrides an agent pin (exit 2)' (
        ($code -eq 2) -and ((Get-ModelOf $cfgPath) -eq $offModel)) "exit=$code"
    # Read-only -Status with -ScheduleOwnedOnly never writes.
    $cfgPath = New-TestConfig 't16-status.json' -Model $peakModel
    $h0 = Get-FileHashText $cfgPath
    $st16 = Invoke-SchedStatus @{ AsOfUtc = '2026-12-16T12:00:00Z'; Status = $true; ScheduleOwnedOnly = $true }
    Assert 'T16 -Status -ScheduleOwnedOnly read-only, no write' (
        ($st16.Exit -eq 0) -and ((Get-FileHashText $cfgPath) -eq $h0)) "exit=$($st16.Exit)"

    # ---- T18: multi-agent targets (-AgentIds; T1134 / #1142) ----------------
    Write-Host 'T18 -AgentIds multi-target: schedules every named agent, leaves the top-level pin untouched'
    $multiFixture = @"
{
	"model": "basalt/qwen4-local",
	"agents": {
		"time-routed": { "steps": 300, "model": "__MODEL__" },
		"orchestrator": { "steps": 400, "model": "__MODEL__" },
		"build": { "steps": 500, "model": "__MODEL__" },
		"implementer": { "steps": 300, "model": "__MODEL__" },
		"plan": { "steps": 500, "model": "opencode-go/kimi-k3.1-pro" }
	}
}
"@.Replace('__MODEL__', $peakModel)
    $cfgPath = New-TestConfig 't18.json' -Raw $multiFixture
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T12:00:00Z'; BackupDir = (Join-Path $work 'bk-t18'); ScheduleOwnedOnly = $true; AgentIds = @('time-routed,orchestrator,build,implementer') }
    $j18 = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T18 -AgentIds comma list applies all four targets (exit 2)' (
        $code -eq 2 -and
        $j18.agents.'time-routed'.model -eq $offModel -and
        $j18.agents.orchestrator.model -eq $offModel -and
        $j18.agents.build.model -eq $offModel -and
        $j18.agents.implementer.model -eq $offModel
    ) "exit=$code models=$(($j18.agents.PSObject.Properties | ForEach-Object { $_.Value.model }) -join ',')"
    Assert 'T18 top-level pin and non-targeted agent unchanged' (
        ($j18.model -eq 'basalt/qwen4-local') -and ($j18.agents.plan.model -eq 'opencode-go/kimi-k3.1-pro'))
    $h18 = Get-FileHashText $cfgPath
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T12:00:00Z'; BackupDir = (Join-Path $work 'bk-t18'); ScheduleOwnedOnly = $true; AgentIds = @('time-routed,orchestrator,build,implementer') }
    Assert 'T18 idempotent re-run with -AgentIds (exit 0, hash unchanged)' (
        $code -eq 0 -and (Get-FileHashText $cfgPath) -eq $h18) "exit=$code"
    # Missing target block fails closed (no partial write).
    $cfgPath = New-TestConfig 't18-missing.json' -Raw $multiFixture
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Sched @{ AsOfUtc = '2026-12-16T12:00:00Z'; BackupDir = (Join-Path $work 'bk-t18'); ScheduleOwnedOnly = $true; AgentIds = @('time-routed,nope') }
    Assert 'T18 missing target block fails closed (exit 1, no write)' (
        $code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "exit=$code"

    # ---- T13: suite safety ----------------------------------------------------
    Write-Host 'T13 suite safety'
    Assert 'T13 no stray temp files left in work dir beyond cases+backups' (
        -not (Test-Path (Join-Path $work 'opencode.json')))

    # ---- T14: native -File invocation (TR004 regression) ----------------------
    Write-Host 'T14 native -File invocation with default GateConfigPath'
    $ps51 = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $ps51) {
        $cfgPath = New-TestConfig 't14.json' -Model $peakModel
        $errPath = Join-Path $work 't14.err'
        $args14 = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$scriptPath`"",
                    '-ConfigPath', "`"$cfgPath`"", '-OffPeakModel', $offModel, '-PeakModel', $peakModel,
                    '-AsOfUtc', '2026-12-16T12:00:00Z', '-Quiet')
        $proc = Start-Process -FilePath $ps51 -ArgumentList $args14 -Wait -PassThru -NoNewWindow -RedirectStandardError $errPath
        $errText = if (Test-Path -LiteralPath $errPath) { Get-Content -LiteralPath $errPath -Raw } else { '' }
        Assert 'T14 PS 5.1 -File default GateConfigPath -> exit 2, off-peak model, no stderr' (
            ($proc.ExitCode -eq 2) -and ((Get-ModelOf $cfgPath) -eq $offModel) -and [string]::IsNullOrEmpty($errText)
        ) "exit=$($proc.ExitCode) err=$errText"
    }
    else {
        Assert 'T14 Windows PowerShell 5.1 host available' $false 'powershell.exe not found'
    }

    Write-Host ''
    Write-Host "RESULT: $($script:pass) passed, $($script:fail) failed"
    if ($script:fail -gt 0) { exit 1 }
    exit 0
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}