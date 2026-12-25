<#
.SYNOPSIS
    Hermetic tests for tools/model-drift-guard.ps1 (T501 / #646).

.DESCRIPTION
    Every guard invocation uses a TEMP fixture config; no test writes to the
    live OpenCode config. The live config SHA256 is snapshotted before and after
    the suite and asserted unchanged (skipped gracefully if absent), so the
    suite itself proves it never touched the live user config.

    Coverage:
      T01 Remote OK (both fields = opencode-go/hy4-flash) -> PASS / exit 0
      T02 Local OK (both fields = basalt/qwen4-local) -> PASS / exit 0
      T03 Mixed (Remote + Local, and Local + Remote) -> FAIL / exit 1
      T04 Unmanaged pin (llama-local/qwen3.5-9b in both, and in one field) -> FAIL
      T05 Missing keys (top-level model, agents, orchestrator, orch.model) -> FAIL
      T06 Duplicate/ambiguous keys (model, agents, orchestrator, orch.model) -> FAIL
      T07 Malformed JSON / non-object root / non-string value -> FAIL
      T08 -Mode mismatch (Remote expected, Local config; Local expected, Remote config) -> FAIL
      T09 -Mode match (Remote/Remote and Local/Local) -> PASS
      T10 Usage-parse errors (invalid -Mode, unknown switch) -> exit 2
      T11 Human + machine-readable output (GUARD_JSON line; -Json pure JSON)
      T12 Read-only: fixture bytes and SHA256 unchanged after every guard call
      T13 Live config SHA256 unchanged across the whole suite
      T14 Pre-dispatch dispatch-gate WARN wiring: drift warns but stays GO;
          clean config silent; missing/failing guard fails OPEN

    Run with either edition:
      pwsh tools/model-drift-guard-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/model-drift-guard-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$guard = Join-Path $PSScriptRoot 'model-drift-guard.ps1'
if (-not (Test-Path -LiteralPath $guard -PathType Leaf)) { throw "guard not found: $guard" }
$hostExe = (Get-Process -Id $PID).Path
if ([string]::IsNullOrWhiteSpace($hostExe)) { throw 'cannot determine current PowerShell host executable' }

$remoteModel = 'opencode-go/hy4-flash'
$localModel = 'basalt/qwen4-local'
$pinModel = 'llama-local/qwen3.5-9b'

$work = Join-Path $env:TEMP ('model-drift-guard-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Get-Sha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

$liveConfig = $null
$liveHome = $HOME
if ([string]::IsNullOrEmpty($liveHome)) { $liveHome = [Environment]::GetFolderPath('UserProfile') }
$liveCandidate = Join-Path $liveHome '.config/opencode/opencode.json'
if (Test-Path -LiteralPath $liveCandidate -PathType Leaf) { $liveConfig = $liveCandidate }
$liveBefore = $null
if ($null -ne $liveConfig) { $liveBefore = Get-Sha256 $liveConfig }

$fixtureTemplate = @'
{
  "$schema": "https://opencode.ai/config.json",
  "default_agent": "orchestrator",
  "model": "__TOP__",
  "agents": {
    "build": { "model": "example/build-model" },
    "orchestrator": {
      "model": "__ORCH__"
    }
  }
}
'@

$script:fixtureSeq = 0
function New-Fixture {
    param([string]$Top = $remoteModel, [string]$Orch = $remoteModel, [string]$Raw = '')
    $script:fixtureSeq++
    $p = Join-Path $work ("fixture-{0:D2}.json" -f $script:fixtureSeq)
    if (-not [string]::IsNullOrEmpty($Raw)) { $text = $Raw }
    else { $text = $fixtureTemplate.Replace('__TOP__', $Top).Replace('__ORCH__', $Orch) }
    $text = $text.Replace("`r`n", "`n")
    [System.IO.File]::WriteAllText($p, $text, (New-Object System.Text.UTF8Encoding($false)))
    return $p
}

function Invoke-Guard {
    param([string]$ConfigPath, [string]$Mode = '', [switch]$Json, [string[]]$RawArgs = @())
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guard)
    if (-not [string]::IsNullOrEmpty($ConfigPath)) { $argList += @('-ConfigPath', $ConfigPath) }
    if (-not [string]::IsNullOrEmpty($Mode)) { $argList += @('-Mode', $Mode) }
    if ($Json) { $argList += '-Json' }
    if ($RawArgs.Count -gt 0) { $argList += $RawArgs }
    $script:fixtureSeq++
    $errPath = Join-Path $work ("stderr-{0:D2}.txt" -f $script:fixtureSeq)
    # PS5.1 with $ErrorActionPreference='Stop' turns native stderr into a
    # terminating NativeCommandError even when redirected; scope it to Continue.
    $savedEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $stdout = & $hostExe @argList 2> $errPath | Out-String }
    finally { $ErrorActionPreference = $savedEap }
    $stderr = if (Test-Path -LiteralPath $errPath) { [System.IO.File]::ReadAllText($errPath) } else { '' }
    Remove-Item -LiteralPath $errPath -Force -ErrorAction SilentlyContinue
    return @{ Exit = $LASTEXITCODE; Out = $stdout; Err = $stderr }
}

function Check-Case {
    param(
        [string]$Name,
        [string]$ConfigPath,
        [int]$ExpectedExit,
        [string]$ExpectedVerdict,
        [string]$ExpectedMode = '',
        [string]$Mode = '',
        [string[]]$RawArgs = @()
    )
    $before = Get-Sha256 $ConfigPath
    $r = Invoke-Guard -ConfigPath $ConfigPath -Mode $Mode -RawArgs $RawArgs
    $after = Get-Sha256 $ConfigPath
    $ok = ($r.Exit -eq $ExpectedExit)
    $j = $null
    if ($r.Out -match '(^|\r?\n)GUARD_JSON=(\{.*\})(\r?\n|$)') {
        try { $j = $Matches[2] | ConvertFrom-Json } catch { $j = $null }
    }
    if ($null -eq $j -or [string]$j.verdict -ne $ExpectedVerdict) { $ok = $false }
    if ($ExpectedMode -ne '' -and [string]$j.detectedMode -ne $ExpectedMode) { $ok = $false }
    if ($before -cne $after) { $ok = $false }
    Assert $Name $ok "exit=$($r.Exit) expected=$ExpectedExit verdict=$($j.verdict) out=$($r.Out.Trim())"
}

try {
    Write-Host 'T501 model-drift-guard hermetic suite'

    # ---- human + machine-readable output (T11) ----
    $human = Invoke-Guard -ConfigPath (New-Fixture)
    Assert 'T11a default output has PASS line' ($human.Exit -eq 0 -and $human.Out -match '\[PASS\] model-drift-guard:')
    Assert 'T11b default output has parseable GUARD_JSON' ($human.Out -match 'GUARD_JSON=(\{.*\})' -and
        (($Matches[1] | ConvertFrom-Json).verdict -eq 'PASS'))
    $jsonOnly = Invoke-Guard -ConfigPath (New-Fixture) -Json
    $parsedJson = $null
    try { $parsedJson = $jsonOnly.Out.Trim() | ConvertFrom-Json } catch { $parsedJson = $null }
    Assert 'T11c -Json emits pure machine-readable JSON' ($jsonOnly.Exit -eq 0 -and
        $null -ne $parsedJson -and $parsedJson.verdict -eq 'PASS' -and
        $parsedJson.topModel -eq $remoteModel -and
        $parsedJson.orchestratorModel -eq $remoteModel)

    # ---- consistent managed states (T01, T02) ----
    Check-Case 'T01 Remote OK' (New-Fixture $remoteModel $remoteModel) 0 'PASS' 'Remote'
    Check-Case 'T02 Local OK' (New-Fixture $localModel $localModel) 0 'PASS' 'Local'

    # ---- disagreeing fields (T03) ----
    Check-Case 'T03a mixed Remote+Local' (New-Fixture $remoteModel $localModel) 1 'FAIL'
    Check-Case 'T03b mixed Local+Remote' (New-Fixture $localModel $remoteModel) 1 'FAIL'

    # ---- unmanaged pins (T04) ----
    Check-Case 'T04a unmanaged pin in both' (New-Fixture $pinModel $pinModel) 1 'FAIL'
    Check-Case 'T04b unmanaged pin top only' (New-Fixture $pinModel $remoteModel) 1 'FAIL'
    Check-Case 'T04c unmanaged pin orchestrator only' (New-Fixture $remoteModel $pinModel) 1 'FAIL'

    # ---- missing keys (T05) ----
    Check-Case 'T05a missing top-level model' (New-Fixture -Raw '{"agents":{"orchestrator":{"model":"opencode-go/hy4-flash"}}}') 1 'FAIL'
    Check-Case 'T05b missing agents' (New-Fixture -Raw '{"model":"opencode-go/hy4-flash"}') 1 'FAIL'
    Check-Case 'T05c missing orchestrator' (New-Fixture -Raw '{"model":"opencode-go/hy4-flash","agents":{"build":{"model":"x"}}}') 1 'FAIL'
    Check-Case 'T05d missing orchestrator.model' (New-Fixture -Raw '{"model":"opencode-go/hy4-flash","agents":{"orchestrator":{}}}') 1 'FAIL'

    # ---- duplicate / ambiguous structure (T06) ----
    Check-Case 'T06a duplicate top-level model' (New-Fixture -Raw @'
{"model":"opencode-go/hy4-flash","model":"basalt/qwen4-local","agents":{"orchestrator":{"model":"opencode-go/hy4-flash"}}}
'@) 1 'FAIL'
    Check-Case 'T06b duplicate agents' (New-Fixture -Raw @'
{"model":"opencode-go/hy4-flash","agents":{"orchestrator":{"model":"opencode-go/hy4-flash"}},"agents":{"orchestrator":{"model":"opencode-go/hy4-flash"}}}
'@) 1 'FAIL'
    Check-Case 'T06c duplicate orchestrator' (New-Fixture -Raw @'
{"model":"opencode-go/hy4-flash","agents":{"orchestrator":{"model":"opencode-go/hy4-flash"},"orchestrator":{"model":"opencode-go/hy4-flash"}}}
'@) 1 'FAIL'
    Check-Case 'T06d duplicate orchestrator.model' (New-Fixture -Raw @'
{"model":"opencode-go/hy4-flash","agents":{"orchestrator":{"model":"opencode-go/hy4-flash","model":"basalt/qwen4-local"}}}
'@) 1 'FAIL'

    # ---- malformed JSON / wrong types (T07) ----
    Check-Case 'T07a malformed JSON' (New-Fixture -Raw '{"model": "opencode-go/hy4-flash",') 1 'FAIL'
    Check-Case 'T07b non-object root' (New-Fixture -Raw '["opencode-go/hy4-flash"]') 1 'FAIL'
    Check-Case 'T07c non-string top-level model' (New-Fixture -Raw '{"model": 42, "agents": {"orchestrator": {"model": "opencode-go/hy4-flash"}}}') 1 'FAIL'
    Check-Case 'T07d agents not an object' (New-Fixture -Raw '{"model": "opencode-go/hy4-flash", "agents": null}') 1 'FAIL'

    # ---- optional -Mode expectation (T08, T09) ----
    Check-Case 'T08a -Mode Remote vs Local config FAIL' (New-Fixture $localModel $localModel) 1 'FAIL' 'Local' -Mode 'Remote'
    Check-Case 'T08b -Mode Local vs Remote config FAIL' (New-Fixture $remoteModel $remoteModel) 1 'FAIL' 'Remote' -Mode 'Local'
    Check-Case 'T09a -Mode Remote vs Remote config PASS' (New-Fixture $remoteModel $remoteModel) 0 'PASS' 'Remote' -Mode 'Remote'
    Check-Case 'T09b -Mode Local vs Local config PASS' (New-Fixture $localModel $localModel) 0 'PASS' 'Local' -Mode 'Local'

    # ---- usage / parse errors (T10) ----
    $badMode = Invoke-Guard -ConfigPath (New-Fixture) -Mode 'Bogus'
    Assert 'T10a invalid -Mode exits 2' ($badMode.Exit -eq 2 -and $badMode.Err -match '\[USAGE\]')
    $badSwitch = Invoke-Guard -ConfigPath (New-Fixture) -RawArgs @('-NotARealSwitch')
    Assert 'T10b unknown switch exits 2' ($badSwitch.Exit -eq 2 -and $badSwitch.Err -match '\[USAGE\]')
    $missingValue = Invoke-Guard -ConfigPath (New-Fixture) -RawArgs @('-Mode')
    Assert 'T10c -Mode without value exits 2' ($missingValue.Exit -eq 2)

    # ---- pre-dispatch WARN wiring in dispatch-gate (T14) ----
    $gate = Join-Path $PSScriptRoot 'dispatch-gate.ps1'
    $ownerMissing = Join-Path $work 'no-owner-lease.json'
    function Invoke-GateDrift {
        param([string]$ConfigPath, [string]$GuardPath)
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $gate,
            '-DispatchExempt', '-Json',
            '-ModelDriftGuardPath', $GuardPath,
            '-ModelDriftConfigPath', $ConfigPath,
            '-OwnerStatePath', $ownerMissing)
        $script:fixtureSeq++
        $errPath = Join-Path $work ("gate-stderr-{0:D2}.txt" -f $script:fixtureSeq)
        $savedEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $stdout = & $hostExe @argList 2> $errPath | Out-String }
        finally { $ErrorActionPreference = $savedEap }
        $stderr = if (Test-Path -LiteralPath $errPath) { [System.IO.File]::ReadAllText($errPath) } else { '' }
        Remove-Item -LiteralPath $errPath -Force -ErrorAction SilentlyContinue
        return @{ Exit = $LASTEXITCODE; Out = $stdout; Err = $stderr }
    }
    $driftFixture = New-Fixture $pinModel $pinModel
    $gWarn = Invoke-GateDrift -ConfigPath $driftFixture -GuardPath $guard
    $gWarnObj = $null
    try { $gWarnObj = $gWarn.Out.Trim() | ConvertFrom-Json } catch { $gWarnObj = $null }
    Assert 'T14a drift emits non-blocking WARN with GO' ($gWarn.Exit -eq 0 -and
        $null -ne $gWarnObj -and $gWarnObj.verdict -eq 'GO' -and
        $gWarn.Err -match '\[WARN\] MODEL-DRIFT-WARN' -and
        [string]$gWarnObj.modelDriftWarn -match 'MODEL-DRIFT-WARN' -and
        [string]$gWarnObj.modelDriftWarn -match '\-Mode Remote') `
        "exit=$($gWarn.Exit) stderr=$($gWarn.Err.Trim()) out=$($gWarn.Out.Trim())"
    $gClean = Invoke-GateDrift -ConfigPath (New-Fixture $remoteModel $remoteModel) -GuardPath $guard
    $gCleanObj = $null
    try { $gCleanObj = $gClean.Out.Trim() | ConvertFrom-Json } catch { $gCleanObj = $null }
    Assert 'T14b clean config emits no WARN' ($gClean.Exit -eq 0 -and
        $null -ne $gCleanObj -and $gCleanObj.verdict -eq 'GO' -and
        $gClean.Err -notmatch 'MODEL-DRIFT-WARN' -and
        [string]::IsNullOrEmpty([string]$gCleanObj.modelDriftWarn)) `
        "exit=$($gClean.Exit) stderr=$($gClean.Err.Trim())"
    $gMissing = Invoke-GateDrift -ConfigPath $driftFixture -GuardPath (Join-Path $work 'missing-guard.ps1')
    $gMissingObj = $null
    try { $gMissingObj = $gMissing.Out.Trim() | ConvertFrom-Json } catch { $gMissingObj = $null }
    Assert 'T14c guard error fails OPEN (no block, no WARN)' ($gMissing.Exit -eq 0 -and
        $null -ne $gMissingObj -and $gMissingObj.verdict -eq 'GO' -and
        $gMissing.Err -notmatch 'MODEL-DRIFT-WARN' -and
        [string]::IsNullOrEmpty([string]$gMissingObj.modelDriftWarn)) `
        "exit=$($gMissing.Exit) stderr=$($gMissing.Err.Trim())"

    # ---- live config untouched (T13) ----
    if ($null -eq $liveConfig) {
        Write-Host '  SKIP  T13 live config absent (snapshot check skipped)'
    } else {
        $liveAfter = Get-Sha256 $liveConfig
        Assert 'T13 live config SHA256 unchanged' ($liveBefore -ceq $liveAfter) "before=$liveBefore after=$liveAfter"
    }
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ("T501 model-drift-guard: pass={0} fail={1}" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
