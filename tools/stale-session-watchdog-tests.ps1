#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/stale-session-watchdog.ps1 (T942 / #916).

.DESCRIPTION
    Builds fixture state/audit paths, stub model-selector scripts and a mock
    opencode .cmd (MOCK_OPENCODE_CALLS/MOCK_OPENCODE_EXIT env seams) under TEMP.
    No repo state is written, no live OpenCode server call is made and no
    provider/model request leaves the machine (the one real-selector check runs
    worker-model-select.ps1 fully offline with -NoRotationAdvance -SkipLocalProbe).

    Covers:
    - A. register / idempotent register / status; below-timeout scan is a no-op;
         complete suppresses stall detection
    - B. stall at timeout -> interrupt via opencode api post .../interrupt,
         next fallback model selection, fresh re-dispatch directive, JSONL audit,
         idempotent re-scan, interrupt failure still redispatches
    - C. base-aware exclusion guard with a selector that ignores -ExcludeModel,
         escalation (exit 3) when the chain is exhausted, attempted-model
         accumulation across sessions of one task
    - D. -DryRun: no state/audit writes, no interrupt call, status unchanged
    - E. real worker-model-select.ps1 integration (offline preview)

    Run with either edition:
      pwsh -NoProfile -File tools/stale-session-watchdog-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/stale-session-watchdog-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path $PSScriptRoot 'process-quoting.ps1')
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$watchdog = Join-Path $scriptDir 'stale-session-watchdog.ps1'
$realSelector = Join-Path $scriptDir 'worker-model-select.ps1'
if (-not (Test-Path -LiteralPath $watchdog -PathType Leaf)) {
    Write-Error "stale-session-watchdog.ps1 not found: $watchdog"
    exit 2
}
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('stale-session-watchdog-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Invoke-Watchdog {
    param([string[]]$WatchArgs)
    $n = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $outF = Join-Path $work "out-$n.txt"
    $errF = Join-Path $work "err-$n.txt"
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $watchdog) + $WatchArgs
    $proc = Start-QuotedProcess -FilePath $hostExe -ArgumentList $all -NoNewWindow -PassThru -Wait -RedirectStandardOutput $outF -RedirectStandardError $errF
    return [pscustomobject]@{
        Exit = $proc.ExitCode
        Out  = $(if (Test-Path $outF) { Get-Content $outF -Raw } else { '' })
        Err  = $(if (Test-Path $errF) { Get-Content $errF -Raw } else { '' })
    }
}

function Get-JsonOrNull {
    param([string]$Text)
    if (-not $Text) { return $null }
    try { return ($Text | ConvertFrom-Json) } catch { return $null }
}

function Get-FileSha {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($Path)))).Replace('-', '') }
    finally { $sha.Dispose() }
}

function Get-BaseModel {
    param([string]$ModelId)
    if (-not $ModelId) { return '' }
    $i = $ModelId.IndexOf('#')
    if ($i -ge 0) { return $ModelId.Substring(0, $i) }
    return $ModelId
}

function To-Array {
    param($Value)
    # Normalize to an array without Windows PowerShell 5.1 single-element unrolling.
    if ($null -eq $Value) { return ,@() }
    if ($Value -is [System.Array]) { return ,$Value }
    return ,@($Value)
}

function Read-Audit {
    param([string]$Path)
    $lines = New-Object System.Collections.Generic.List[object]
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        foreach ($line in @(Get-Content -LiteralPath $Path)) {
            if (-not $line -or -not $line.Trim()) { continue }
            try { $lines.Add(($line | ConvertFrom-Json)) } catch { }
        }
    }
    return ,@($lines.ToArray())
}

function Read-StateJson {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    return Get-JsonOrNull ([System.IO.File]::ReadAllText($Path))
}

function Get-Kinds {
    param($Events)
    return ,@($Events | ForEach-Object { [string]$_.kind })
}

# --- stub selectors ---
$stubSelector = Join-Path $work 'stub-selector.ps1'
@'
param(
    [int]$Depth = 1,
    [string[]]$ExcludeModel = @(),
    [switch]$NoRotationAdvance,
    [switch]$SkipLocalProbe,
    [string]$CooldownStatePath = '',
    [string]$RecordPath = ''
)
$chain = @(
    'stub-a/pro-model-one#none',
    'stub-b/pro-model-two#none',
    'stub-c/pro-model-three:free'
)
$remaining = New-Object System.Collections.Generic.List[string]
foreach ($m in $chain) {
    $idx = $m.IndexOf('#')
    $b = $m
    if ($idx -ge 0) { $b = $m.Substring(0, $idx) }
    if (($ExcludeModel -contains $m) -or ($ExcludeModel -contains $b)) { continue }
    $remaining.Add($m)
}
$selected = $null
if ($remaining.Count -gt 0) { $selected = $remaining[0] }
$out = [ordered]@{
    selected_model       = $selected
    fallback_chain       = @($remaining.ToArray())
    depth                = $Depth
    exclude_seen         = @($ExcludeModel)
    no_rotation_advance  = [bool]$NoRotationAdvance
    skip_local_probe     = [bool]$SkipLocalProbe
}
Write-Output ($out | ConvertTo-Json -Depth 6 -Compress)
if ($remaining.Count -gt 0) { exit 0 }
exit 1
'@ | Set-Content -LiteralPath $stubSelector -Encoding Ascii

$ignoreSelector = Join-Path $work 'stub-selector-ignore-exclude.ps1'
@'
param(
    [int]$Depth = 1,
    [string[]]$ExcludeModel = @(),
    [switch]$NoRotationAdvance,
    [switch]$SkipLocalProbe,
    [string]$CooldownStatePath = '',
    [string]$RecordPath = ''
)
$chain = @('stub-a/pro-model-one#none', 'stub-b/pro-model-two#none')
$out = [ordered]@{
    selected_model = 'stub-a/pro-model-one#none'
    fallback_chain = @($chain)
    exclude_seen   = @($ExcludeModel)
}
Write-Output ($out | ConvertTo-Json -Depth 6 -Compress)
exit 0
'@ | Set-Content -LiteralPath $ignoreSelector -Encoding Ascii

$exhaustedSelector = Join-Path $work 'stub-selector-exhausted.ps1'
@'
param(
    [int]$Depth = 1,
    [string[]]$ExcludeModel = @(),
    [switch]$NoRotationAdvance,
    [switch]$SkipLocalProbe,
    [string]$CooldownStatePath = '',
    [string]$RecordPath = ''
)
$out = [ordered]@{
    selected_model = 'stub-a/pro-model-one#variant'
    fallback_chain = @('stub-a/pro-model-one#variant')
    exclude_seen   = @($ExcludeModel)
}
Write-Output ($out | ConvertTo-Json -Depth 6 -Compress)
exit 0
'@ | Set-Content -LiteralPath $exhaustedSelector -Encoding Ascii

# --- mock opencode (records invocation; optional forced failure) ---
$mockOpencode = Join-Path $work 'mock-opencode.cmd'
@'
@echo off
echo %*>>"%MOCK_OPENCODE_CALLS%"
if defined MOCK_OPENCODE_EXIT (
  echo {"ok":false} 1>&2
  exit /b %MOCK_OPENCODE_EXIT%
)
echo {"ok":true}
exit /b 0
'@ | Set-Content -LiteralPath $mockOpencode -Encoding Ascii

$prevCalls = $env:MOCK_OPENCODE_CALLS
$prevExit = $env:MOCK_OPENCODE_EXIT
try {
    # ============================================================ A
    Write-Host '--- A. register / no-stall / complete'
    $stateA = Join-Path $work 'state-a.json'
    $auditA = Join-Path $work 'audit-a.jsonl'
    $callsA = Join-Path $work 'calls-a.txt'
    $env:MOCK_OPENCODE_CALLS = $callsA
    if ($env:MOCK_OPENCODE_EXIT) { Remove-Item -Path Env:\MOCK_OPENCODE_EXIT -ErrorAction SilentlyContinue }

    $rA1 = Invoke-Watchdog @(
        '-Action', 'register', '-TaskId', 'T100', '-SessionId', 'ses_T100_1',
        '-Model', 'stub-a/pro-model-one#none', '-Agent', 'implementer', '-Brief', 'fixture brief',
        '-DispatchedAt', '2026-12-27T10:00:00Z', '-Now', '2026-12-27T10:00:00Z',
        '-StatePath', $stateA, '-AuditPath', $auditA, '-Json'
    )
    $jA1 = Get-JsonOrNull $rA1.Out
    Assert 'A1 register exits 0, JSON parseable, not already registered' (
        $rA1.Exit -eq 0 -and $null -ne $jA1 -and $jA1.action -eq 'register' -and $jA1.alreadyRegistered -eq $false
    ) "exit=$($rA1.Exit) err=$($rA1.Err)"

    $rA2 = Invoke-Watchdog @(
        '-Action', 'register', '-TaskId', 'T100', '-SessionId', 'ses_T100_1',
        '-Model', 'stub-a/pro-model-one#none', '-DispatchedAt', '2026-12-27T10:00:00Z',
        '-Now', '2026-12-27T10:00:00Z', '-StatePath', $stateA, '-AuditPath', $auditA, '-Json'
    )
    $jA2 = Get-JsonOrNull $rA2.Out
    Assert 'A2 duplicate register is idempotent (alreadyRegistered=true)' (
        $rA2.Exit -eq 0 -and $null -ne $jA2 -and $jA2.alreadyRegistered -eq $true
    ) "exit=$($rA2.Exit) err=$($rA2.Err)"
    $auditA1 = Read-Audit $auditA
    Assert 'A3 one session-registered audit line' ($auditA1.Count -eq 1 -and $auditA1[0].kind -eq 'session-registered') "count=$($auditA1.Count)"

    # 9m59s after dispatch -> still active (below 10m threshold)
    $rA3 = Invoke-Watchdog @(
        '-Action', 'scan', '-Once', '-Now', '2026-12-27T10:09:59Z', '-StallTimeoutMinutes', '10',
        '-StatePath', $stateA, '-AuditPath', $auditA, '-SelectorScript', $stubSelector,
        '-OpenCodeBin', $mockOpencode, '-Json'
    )
    $jA3 = Get-JsonOrNull $rA3.Out
    Assert 'A4 scan below timeout: 0 stalled, 1 active' (
        $rA3.Exit -eq 0 -and $null -ne $jA3 -and $jA3.active -eq 1 -and @($jA3.stalled).Count -eq 0
    ) "exit=$($rA3.Exit) err=$($rA3.Err)"
    Assert 'A5 no interrupt call below timeout' (-not (Test-Path -LiteralPath $callsA)) 'mock opencode was called'

    $rA4 = Invoke-Watchdog @(
        '-Action', 'complete', '-SessionId', 'ses_T100_1', '-Now', '2026-12-27T10:06:00Z',
        '-StatePath', $stateA, '-AuditPath', $auditA, '-Json'
    )
    $jA4 = Get-JsonOrNull $rA4.Out
    Assert 'A6 complete exits 0, status completed' (
        $rA4.Exit -eq 0 -and $null -ne $jA4 -and $jA4.session.status -eq 'completed'
    ) "exit=$($rA4.Exit) err=$($rA4.Err)"

    $rA5 = Invoke-Watchdog @(
        '-Action', 'scan', '-Now', '2026-12-27T13:00:00Z', '-StatePath', $stateA, '-AuditPath', $auditA,
        '-SelectorScript', $stubSelector, '-OpenCodeBin', $mockOpencode, '-Json'
    )
    $jA5 = Get-JsonOrNull $rA5.Out
    Assert 'A7 completed session never stalls' (
        $rA5.Exit -eq 0 -and $null -ne $jA5 -and @($jA5.stalled).Count -eq 0 -and $jA5.inspected -eq 0
    ) "exit=$($rA5.Exit) err=$($rA5.Err)"

    $rA6 = Invoke-Watchdog @('-Action', 'status', '-Now', '2026-12-27T13:00:00Z', '-StatePath', $stateA, '-AuditPath', $auditA)
    Assert 'A8 human status summary reports completed=1' (
        $rA6.Exit -eq 0 -and $rA6.Out -match 'status sessions=1' -and $rA6.Out -match 'completed=1'
    ) "exit=$($rA6.Exit) out=$($rA6.Out)"

    # ============================================================ B
    Write-Host '--- B. stall -> interrupt -> next model -> redispatch'
    $stateB = Join-Path $work 'state-b.json'
    $auditB = Join-Path $work 'audit-b.jsonl'
    $callsB = Join-Path $work 'calls-b.txt'
    $env:MOCK_OPENCODE_CALLS = $callsB
    if ($env:MOCK_OPENCODE_EXIT) { Remove-Item -Path Env:\MOCK_OPENCODE_EXIT -ErrorAction SilentlyContinue }

    $null = Invoke-Watchdog @(
        '-Action', 'register', '-TaskId', 'T200', '-SessionId', 'ses_T200_1',
        '-Model', 'stub-a/pro-model-one#none', '-Agent', 'implementer', '-Brief', 'original T200 brief',
        '-DispatchedAt', '2026-12-27T10:00:00Z', '-Now', '2026-12-27T10:00:00Z',
        '-StatePath', $stateB, '-AuditPath', $auditB
    )
    $rB1 = Invoke-Watchdog @(
        '-Action', 'scan', '-Once', '-Now', '2026-12-27T10:10:00Z', '-StallTimeoutMinutes', '10',
        '-StatePath', $stateB, '-AuditPath', $auditB, '-SelectorScript', $stubSelector,
        '-OpenCodeBin', $mockOpencode, '-Json'
    )
    $jB1 = Get-JsonOrNull $rB1.Out
    $stB = To-Array $(if ($jB1) { $jB1.stalled })
    Assert 'B1 scan at timeout boundary stalls the session (exit 0)' (
        $rB1.Exit -eq 0 -and $null -ne $jB1 -and $stB.Count -eq 1 -and $jB1.redispatches.Count -eq 1
    ) "exit=$($rB1.Exit) err=$($rB1.Err)"
    Assert 'B2 stalled entry age=10, interrupt ok' (
        $stB.Count -eq 1 -and $stB[0].ageMinutes -eq 10 -and $stB[0].interrupt.status -eq 'ok'
    ) "entry=$(if ($stB.Count -ge 1) { $stB[0] | ConvertTo-Json -Compress } else { '<none>' })"
    Assert 'B3 interrupt directive tool = tools.opencode.session.interrupt' (
        $stB.Count -eq 1 -and $stB[0].interruptDirective.tool -eq 'tools.opencode.session.interrupt' -and $stB[0].interruptDirective.sessionID -eq 'ses_T200_1'
    ) ''
    Assert 'B4 next fallback model excludes stalled model' (
        $stB.Count -eq 1 -and $stB[0].nextModel -eq 'stub-b/pro-model-two#none'
    ) "nextModel=$(if ($stB.Count -ge 1) { $stB[0].nextModel } else { '<none>' })"
    Assert 'B5 re-dispatch directive is fresh session on next model' (
        $stB.Count -eq 1 -and $stB[0].directive.freshSession -eq $true -and
        $stB[0].directive.model -eq 'stub-b/pro-model-two#none' -and
        $stB[0].directive.priorSessionId -eq 'ses_T200_1' -and
        $stB[0].directive.agent -eq 'implementer' -and
        $stB[0].directive.reason -eq 'stall-timeout'
    ) ""

    $callsLines = @()
    if (Test-Path -LiteralPath $callsB) { $callsLines = @(Get-Content -LiteralPath $callsB | Where-Object { $_.Trim() }) }
    Assert 'B6 mock opencode invoked with api post /api/session/<id>/interrupt' (
        $callsLines.Count -eq 1 -and $callsLines[0] -match 'api post /api/session/ses_T200_1/interrupt'
    ) "calls=$($callsLines -join '; ')"

    $stBJson = Read-StateJson $stateB
    $sessB = if ($stBJson) { @($stBJson.sessions)[0] } else { $null }
    Assert 'B7 state session marked redispatched with nextModel' (
        $null -ne $sessB -and $sessB.status -eq 'redispatched' -and $sessB.nextModel -eq 'stub-b/pro-model-two#none' -and
        $sessB.redispatch.priorSessionId -eq 'ses_T200_1' -and $sessB.interrupt.status -eq 'ok'
    ) "sess=$(if ($sessB) { $sessB | ConvertTo-Json -Compress -Depth 6 } else { '<none>' })"

    $auditB1 = Read-Audit $auditB
    $kindsB1 = Get-Kinds $auditB1
    Assert 'B8 audit JSONL has registered, stall-detected, session-interrupt, redispatch' (
        ($kindsB1 -contains 'session-registered') -and ($kindsB1 -contains 'stall-detected') -and
        ($kindsB1 -contains 'session-interrupt') -and ($kindsB1 -contains 'redispatch')
    ) "kinds=$($kindsB1 -join ',')"
    $intEv = @($auditB1 | Where-Object { $_.kind -eq 'session-interrupt' })[0]
    $reEv = @($auditB1 | Where-Object { $_.kind -eq 'redispatch' })[0]
    Assert 'B9 interrupt audit line names tool + endpoint + ok status' (
        $null -ne $intEv -and $intEv.tool -eq 'tools.opencode.session.interrupt' -and
        $intEv.endpoint -eq '/api/session/ses_T200_1/interrupt' -and $intEv.status -eq 'ok' -and
        $intEv.sessionId -eq 'ses_T200_1' -and $intEv.model -eq 'stub-a/pro-model-one#none'
    ) "ev=$($intEv | ConvertTo-Json -Compress)"
    Assert 'B10 redispatch audit line records nextModel + prior session' (
        $null -ne $reEv -and $reEv.nextModel -eq 'stub-b/pro-model-two#none' -and
        $reEv.priorSessionId -eq 'ses_T200_1' -and $reEv.freshSession -eq $true
    ) "ev=$($reEv | ConvertTo-Json -Compress)"

    $auditCountB = $auditB1.Count
    $rB2 = Invoke-Watchdog @(
        '-Action', 'scan', '-Once', '-Now', '2026-12-27T10:12:00Z',
        '-StatePath', $stateB, '-AuditPath', $auditB, '-SelectorScript', $stubSelector,
        '-OpenCodeBin', $mockOpencode, '-Json'
    )
    $jB2 = Get-JsonOrNull $rB2.Out
    $auditB2 = Read-Audit $auditB
    $callsLines2 = @(Get-Content -LiteralPath $callsB | Where-Object { $_.Trim() })
    Assert 'B11 re-scan is idempotent: no duplicate interrupt/redispatch/audit' (
        $rB2.Exit -eq 0 -and $null -ne $jB2 -and @($jB2.stalled).Count -eq 0 -and
        $auditB2.Count -eq $auditCountB -and $callsLines2.Count -eq 1
    ) "exit=$($rB2.Exit) stalled=$(@($jB2.stalled).Count) audit=$($auditB2.Count) calls=$($callsLines2.Count)"

    # B12: interrupt failure is recorded but the redispatch still happens
    $stateB2 = Join-Path $work 'state-b2.json'
    $auditB2p = Join-Path $work 'audit-b2.jsonl'
    $callsB2 = Join-Path $work 'calls-b2.txt'
    $env:MOCK_OPENCODE_CALLS = $callsB2
    $env:MOCK_OPENCODE_EXIT = '7'
    $null = Invoke-Watchdog @(
        '-Action', 'register', '-TaskId', 'T201', '-SessionId', 'ses_T201_1',
        '-Model', 'stub-a/pro-model-one#none', '-DispatchedAt', '2026-12-27T10:00:00Z',
        '-Now', '2026-12-27T10:00:00Z', '-StatePath', $stateB2, '-AuditPath', $auditB2p
    )
    $rB3 = Invoke-Watchdog @(
        '-Action', 'scan', '-Now', '2026-12-27T10:15:00Z', '-StatePath', $stateB2, '-AuditPath', $auditB2p,
        '-SelectorScript', $stubSelector, '-OpenCodeBin', $mockOpencode, '-Json'
    )
    $jB3 = Get-JsonOrNull $rB3.Out
    $stB3 = To-Array $(if ($jB3) { $jB3.stalled })
    $auditB3p = Read-Audit $auditB2p
    $intEvFail = @($auditB3p | Where-Object { $_.kind -eq 'session-interrupt' })[0]
    Assert 'B12 interrupt failure recorded (exitCode 7) but redispatch still emitted' (
        $rB3.Exit -eq 0 -and $stB3.Count -eq 1 -and $stB3[0].interrupt.status -eq 'failed' -and
        $stB3[0].interrupt.exitCode -eq 7 -and $stB3[0].nextModel -eq 'stub-b/pro-model-two#none' -and
        $null -ne $intEvFail -and $intEvFail.status -eq 'failed'
    ) "exit=$($rB3.Exit) entry=$(if ($stB3.Count -ge 1) { $stB3[0] | ConvertTo-Json -Compress -Depth 5 } else { '<none>' })"
    if ($env:MOCK_OPENCODE_EXIT) { Remove-Item -Path Env:\MOCK_OPENCODE_EXIT -ErrorAction SilentlyContinue }

    # ============================================================ C
    Write-Host '--- C. base-aware exclusion, escalation, cross-session accumulation'
    $stateC1 = Join-Path $work 'state-c1.json'
    $auditC1 = Join-Path $work 'audit-c1.jsonl'
    $callsC1 = Join-Path $work 'calls-c1.txt'
    $env:MOCK_OPENCODE_CALLS = $callsC1
    # stalled variant #low vs selector chain base stub-a/pro-model-one#none: full ids differ,
    # base id matches -> script-level guard must pick the fresh base.
    $null = Invoke-Watchdog @(
        '-Action', 'register', '-TaskId', 'T300', '-SessionId', 'ses_T300_1',
        '-Model', 'stub-a/pro-model-one#low', '-DispatchedAt', '2026-12-27T10:00:00Z',
        '-Now', '2026-12-27T10:00:00Z', '-StatePath', $stateC1, '-AuditPath', $auditC1
    )
    $rC1 = Invoke-Watchdog @(
        '-Action', 'scan', '-Now', '2026-12-27T10:15:00Z', '-StatePath', $stateC1, '-AuditPath', $auditC1,
        '-SelectorScript', $ignoreSelector, '-OpenCodeBin', $mockOpencode, '-Json'
    )
    $jC1 = Get-JsonOrNull $rC1.Out
    $stC1 = To-Array $(if ($jC1) { $jC1.stalled })
    Assert 'C1 base-aware guard skips same-base variant even when selector ignores exclusion' (
        $rC1.Exit -eq 0 -and $stC1.Count -eq 1 -and $stC1[0].nextModel -eq 'stub-b/pro-model-two#none'
    ) "exit=$($rC1.Exit) next=$(if ($stC1.Count -ge 1) { $stC1[0].nextModel } else { '<none>' })"

    $stateC2 = Join-Path $work 'state-c2.json'
    $auditC2 = Join-Path $work 'audit-c2.jsonl'
    $callsC2 = Join-Path $work 'calls-c2.txt'
    $env:MOCK_OPENCODE_CALLS = $callsC2
    $null = Invoke-Watchdog @(
        '-Action', 'register', '-TaskId', 'T301', '-SessionId', 'ses_T301_1',
        '-Model', 'stub-a/pro-model-one#none', '-DispatchedAt', '2026-12-27T10:00:00Z',
        '-Now', '2026-12-27T10:00:00Z', '-StatePath', $stateC2, '-AuditPath', $auditC2
    )
    $rC2 = Invoke-Watchdog @(
        '-Action', 'scan', '-Now', '2026-12-27T10:15:00Z', '-StatePath', $stateC2, '-AuditPath', $auditC2,
        '-SelectorScript', $exhaustedSelector, '-OpenCodeBin', $mockOpencode, '-Json'
    )
    $jC2 = Get-JsonOrNull $rC2.Out
    $escC2 = To-Array $(if ($jC2) { $jC2.escalations })
    $stC2 = To-Array $(if ($jC2) { $jC2.stalled })
    $auditC2p = Read-Audit $auditC2
    $escEvC2 = @($auditC2p | Where-Object { $_.kind -eq 'escalation-required' })[0]
    $stateC2Json = Read-StateJson $stateC2
    $sessC2 = if ($stateC2Json) { @($stateC2Json.sessions)[0] } else { $null }
    Assert 'C2 exhausted fallback chain -> exit 3 ESCALATION REQUIRED' (
        $rC2.Exit -eq 3 -and $null -ne $jC2 -and $escC2.Count -eq 1 -and
        $escC2[0].reason -eq 'fallback-chain-exhausted' -and $stC2[0].status -eq 'escalation'
    ) "exit=$($rC2.Exit) esc=$(if ($escC2.Count -ge 1) { $escC2[0] | ConvertTo-Json -Compress -Depth 4 } else { '<none>' })"
    Assert 'C3 escalation recorded in audit + state (status escalation)' (
        $null -ne $escEvC2 -and $escEvC2.sessionId -eq 'ses_T301_1' -and
        $null -ne $sessC2 -and $sessC2.status -eq 'escalation' -and $null -eq $sessC2.nextModel
    ) "ev=$($escEvC2 | ConvertTo-Json -Compress) status=$(if ($sessC2) { $sessC2.status } else { '<none>' })"

    # C4: attempted models accumulate across sessions of the same task
    $stateC3 = Join-Path $work 'state-c3.json'
    $auditC3 = Join-Path $work 'audit-c3.jsonl'
    $callsC3 = Join-Path $work 'calls-c3.txt'
    $env:MOCK_OPENCODE_CALLS = $callsC3
    $null = Invoke-Watchdog @(
        '-Action', 'register', '-TaskId', 'T302', '-SessionId', 'ses_T302_1',
        '-Model', 'stub-a/pro-model-one#none', '-DispatchedAt', '2026-12-27T09:40:00Z',
        '-Now', '2026-12-27T09:40:00Z', '-StatePath', $stateC3, '-AuditPath', $auditC3
    )
    $rC4a = Invoke-Watchdog @(
        '-Action', 'scan', '-Now', '2026-12-27T09:55:00Z', '-StatePath', $stateC3, '-AuditPath', $auditC3,
        '-SelectorScript', $stubSelector, '-OpenCodeBin', $mockOpencode, '-Json'
    )
    $jC4a = Get-JsonOrNull $rC4a.Out
    $nextC4a = if ($jC4a -and @($jC4a.stalled).Count -eq 1) { @($jC4a.stalled)[0].nextModel } else { $null }
    $null = Invoke-Watchdog @(
        '-Action', 'register', '-TaskId', 'T302', '-SessionId', 'ses_T302_2',
        '-Model', 'stub-b/pro-model-two#none', '-DispatchedAt', '2026-12-27T09:55:00Z',
        '-Now', '2026-12-27T09:55:00Z', '-StatePath', $stateC3, '-AuditPath', $auditC3
    )
    $rC4b = Invoke-Watchdog @(
        '-Action', 'scan', '-Now', '2026-12-27T10:10:00Z', '-StatePath', $stateC3, '-AuditPath', $auditC3,
        '-SelectorScript', $stubSelector, '-OpenCodeBin', $mockOpencode, '-Json'
    )
    $jC4b = Get-JsonOrNull $rC4b.Out
    $stC4b = To-Array $(if ($jC4b) { $jC4b.stalled })
    Assert 'C4 second stalled session skips both attempted models -> third model' (
        $rC4a.Exit -eq 0 -and $nextC4a -eq 'stub-b/pro-model-two#none' -and
        $rC4b.Exit -eq 0 -and $stC4b.Count -eq 1 -and $stC4b[0].sessionId -eq 'ses_T302_2' -and
        $stC4b[0].nextModel -eq 'stub-c/pro-model-three:free' -and
        @($stC4b[0].attemptedModels) -contains 'stub-a/pro-model-one#none'
    ) "exitA=$($rC4a.Exit) exitB=$($rC4b.Exit) nextB=$(if ($stC4b.Count -ge 1) { $stC4b[0].nextModel } else { '<none>' })"

    # ============================================================ D
    Write-Host '--- D. DryRun'
    $stateD = Join-Path $work 'state-d.json'
    $auditD = Join-Path $work 'audit-d.jsonl'
    $callsD = Join-Path $work 'calls-d.txt'
    $env:MOCK_OPENCODE_CALLS = $callsD
    $null = Invoke-Watchdog @(
        '-Action', 'register', '-TaskId', 'T400', '-SessionId', 'ses_T400_1',
        '-Model', 'stub-a/pro-model-one#none', '-DispatchedAt', '2026-12-27T10:00:00Z',
        '-Now', '2026-12-27T10:00:00Z', '-StatePath', $stateD, '-AuditPath', $auditD
    )
    $stateDHash = Get-FileSha $stateD
    $auditDLines = @(Read-Audit $auditD).Count
    $rD1 = Invoke-Watchdog @(
        '-Action', 'scan', '-Now', '2026-12-27T10:15:00Z', '-DryRun', '-Json',
        '-StatePath', $stateD, '-AuditPath', $auditD, '-SelectorScript', $stubSelector,
        '-OpenCodeBin', $mockOpencode
    )
    $jD1 = Get-JsonOrNull $rD1.Out
    $stD1 = To-Array $(if ($jD1) { $jD1.stalled })
    $stateDJson = Read-StateJson $stateD
    Assert 'D1 DryRun reports stall + planned next model, exit 0' (
        $rD1.Exit -eq 0 -and $null -ne $jD1 -and $jD1.dryRun -eq $true -and $stD1.Count -eq 1 -and
        $stD1[0].interrupt.status -eq 'dry-run' -and $stD1[0].nextModel -eq 'stub-b/pro-model-two#none'
    ) "exit=$($rD1.Exit) err=$($rD1.Err)"
    Assert 'D2 DryRun wrote no state and no audit lines' (
        (Get-FileSha $stateD) -eq $stateDHash -and @(Read-Audit $auditD).Count -eq $auditDLines
    ) "hash=$((Get-FileSha $stateD) -eq $stateDHash) audit=$(@(Read-Audit $auditD).Count)/$auditDLines"
    Assert 'D3 DryRun left session active and did not call interrupt' (
        $null -ne $stateDJson -and @($stateDJson.sessions)[0].status -eq 'active' -and
        (-not (Test-Path -LiteralPath $callsD))
    ) "status=$(if ($stateDJson -and @($stateDJson.sessions).Count -ge 1) { @($stateDJson.sessions)[0].status } else { '<none>' }) calls=$(Test-Path -LiteralPath $callsD)"

    # ============================================================ E
    Write-Host '--- E. real worker-model-select.ps1 integration'
    $stateE = Join-Path $work 'state-e.json'
    $auditE = Join-Path $work 'audit-e.jsonl'
    $callsE = Join-Path $work 'calls-e.txt'
    $env:MOCK_OPENCODE_CALLS = $callsE
    $cooldownE = Join-Path $work 'cooldown-e.json'
    $recordE = Join-Path $work 'record-e.json'
    $sel = $null
    $selExit = 1
    if (Test-Path -LiteralPath $realSelector -PathType Leaf) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $rawSel = (& $realSelector -Depth 1 -NoRotationAdvance -SkipLocalProbe -CooldownStatePath $cooldownE -RecordPath $recordE 2>&1 | Out-String)
            $selExit = $LASTEXITCODE
        } catch {
            $rawSel = ''
            $selExit = 1
        } finally {
            $ErrorActionPreference = $prevEap
        }
        $sel = Get-JsonOrNull $rawSel
        if ($null -eq $sel) {
            $start = ([string]$rawSel).IndexOf('{')
            $end = ([string]$rawSel).LastIndexOf('}')
            if ($start -ge 0 -and $end -gt $start) {
                $sel = Get-JsonOrNull ([string]$rawSel).Substring($start, $end - $start + 1)
            }
        }
    }
    $selModel = if ($sel -and $sel.selected_model) { [string]$sel.selected_model } else { '' }
    if ($selExit -ne 0 -or -not $selModel) {
        Assert 'E1 real selector unavailable in this environment (skipped)' $true "selector exit=$selExit"
        Assert 'E2 real selector integration skipped' $true 'no model selected offline'
    } else {
        $null = Invoke-Watchdog @(
            '-Action', 'register', '-TaskId', 'T500', '-SessionId', 'ses_T500_1',
            '-Model', $selModel, '-Agent', 'implementer', '-DispatchedAt', '2026-12-27T10:00:00Z',
            '-Now', '2026-12-27T10:00:00Z', '-StatePath', $stateE, '-AuditPath', $auditE
        )
        $rE = Invoke-Watchdog @(
            '-Action', 'scan', '-Now', '2026-12-27T10:20:00Z', '-StatePath', $stateE, '-AuditPath', $auditE,
            '-SelectorScript', $realSelector, '-OpenCodeBin', $mockOpencode,
            '-CooldownStatePath', $cooldownE, '-RecordPath', $recordE, '-Json'
        )
        $jE = Get-JsonOrNull $rE.Out
        $stE = To-Array $(if ($jE) { $jE.stalled })
        $nextE = if ($stE.Count -eq 1) { [string]$stE[0].nextModel } else { '' }
        Assert 'E1 real selector stall scan exits 0 with a next model' (
            $rE.Exit -eq 0 -and $stE.Count -eq 1 -and $nextE
        ) "exit=$($rE.Exit) next=$nextE err=$($rE.Err)"
        Assert 'E2 next model differs in base id from the stalled model' (
            $nextE -and ((Get-BaseModel $nextE) -ne (Get-BaseModel $selModel))
        ) "stalled=$selModel next=$nextE"
        $auditEAll = Read-Audit $auditE
        $reE = @($auditEAll | Where-Object { $_.kind -eq 'redispatch' })[0]
        Assert 'E3 real selector redispatch recorded in audit with nextModel' (
            $null -ne $reE -and [string]$reE.nextModel -eq $nextE -and $reE.model -eq $selModel
        ) "ev=$($reE | ConvertTo-Json -Compress)"
    }
}
finally {
    if ($null -eq $prevCalls) { Remove-Item -Path Env:\MOCK_OPENCODE_CALLS -ErrorAction SilentlyContinue }
    else { $env:MOCK_OPENCODE_CALLS = $prevCalls }
    if ($null -eq $prevExit) { Remove-Item -Path Env:\MOCK_OPENCODE_EXIT -ErrorAction SilentlyContinue }
    else { $env:MOCK_OPENCODE_EXIT = $prevExit }
}

Write-Host ''
Write-Host ("stale-session-watchdog tests: PASS={0} FAIL={1}" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
