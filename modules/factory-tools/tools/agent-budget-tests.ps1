#Requires -Version 7.0
# Hermetic tests for tools/agent-budget.ps1 (PowerShell 7 only, T402/#494)
$ErrorActionPreference = 'Stop'
$script:Pass = 0; $script:Fail = 0; $script:Failures = @()
function Assert-True { param($name,$cond) if ($cond) { $script:Pass++; Write-Host "PASS  $name" } else { $script:Fail++; $script:Failures += $name; Write-Host "FAIL  $name" } }
$tool = Join-Path $PSScriptRoot 'agent-budget.ps1'
function New-TempState { $p = Join-Path $env:TEMP "ab-$([guid]::NewGuid()).json"; return $p }

# T1396 (#1408): hermetic board fixture so maxTotal and the board-scoped state
# path never depend on the live board or the caller's cwd.
$script:TestBoard = Join-Path ([System.IO.Path]::GetTempPath()) "ab-board-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path (Join-Path $script:TestBoard '.harness') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $script:TestBoard '.harness\tasks.json') -Value '{"maxParallel":20}' -Encoding UTF8

# Mock gate scripts (hermetic, no CIM). T446 / #540.
function New-MockGate {
    param([string]$Verdict, [string]$Reason, [int]$ExitCode)
    $p = Join-Path $env:TEMP "ab-gate-$([guid]::NewGuid()).ps1"
    $content = @"
param([switch]`$Json,[switch]`$NoRecord,[switch]`$DispatchExempt)
`$v = '$Verdict'
`$r = '$Reason'
if (`$Json) { [ordered]@{ verdict = `$v; reason = `$r } | ConvertTo-Json -Compress } else { "[$v] $Reason" }
exit $ExitCode
"@
    Set-Content -LiteralPath $p -Value $content -Encoding UTF8
    return $p
}
$script:MockGateGo = New-MockGate -Verdict 'GO' -Reason 'ok' -ExitCode 0
$script:MockGateHold = New-MockGate -Verdict 'HOLD' -Reason 'host saturated' -ExitCode 2

function Invoke-Budget {
    param([string[]]$A, [string]$GateScript = $script:MockGateGo)
    $psExe = 'pwsh'
    $o = [System.IO.Path]::GetTempFileName()
    $e = [System.IO.Path]::GetTempFileName()
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$tool) + $A
    $hasGate = $false
    foreach ($a in $A) { if ($a -eq '-GateScriptPath') { $hasGate = $true; break } }
    if (-not $hasGate -and $GateScript) { $argList += @('-GateScriptPath', $GateScript) }
    $hasBoardArg = $false
    foreach ($argItem in $argList) { if ($argItem -eq '-Project' -or $argItem -eq '-OwnerStatePath') { $hasBoardArg = $true; break } }
    if (-not $hasBoardArg) { $argList += @('-Project', $script:TestBoard) }
    $argString = ($argList | ForEach-Object { if ($_ -match '\s') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
    $proc = Start-Process -FilePath $psExe -ArgumentList $argString -Wait -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e
    $out = (Get-Content $o -Raw) -split "`r?`n"
    $err = (Get-Content $e -Raw)
    if ($err) { $out = $out + ($err -split "`r?`n") }
    Remove-Item $o,$e -Force -ErrorAction SilentlyContinue
    return @{ Out=$out; Code=$proc.ExitCode; Err=$err }
}

# 1. basic acquire/release
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T1','-StatePath',$sp)
Assert-True 'acquire returns slot' ($r.Code -eq 0 -and $r.Out -match '^slot-')
$slot = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r2 = Invoke-Budget @('-Release','-Slot',$slot,'-StatePath',$sp)
Assert-True 'release ok' ($r2.Code -eq 0)
$r3 = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'status empty after release' (($r3.Out | ConvertFrom-Json).activeCount -eq 0)

# 2. capacity exhaustion
$sp = New-TempState
$slots = @()
for ($i=0;$i -lt 6;$i++) {
  $r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner',"o$i",'-TaskId',"T$i",'-StatePath',$sp,'-MaxTotal','6')
  $slots += ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
}
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','x','-TaskId','Tx','-StatePath',$sp,'-MaxTotal','6')
Assert-True 'capacity exhausted nonzero' ($r.Code -ne 0 -and ($r.Out -join ' ') -match 'capacity exhausted')

# 3. child cap 2 -> third refused
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','p','-TaskId','T','-StatePath',$sp)
$parent = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
for ($i=0;$i -lt 2;$i++) {
  $r = Invoke-Budget @('-Acquire','-Kind','child','-ParentSlot',$parent,'-Owner',"c$i",'-TaskId','T','-StatePath',$sp)
  Assert-True "child $i acquired" ($r.Code -eq 0)
}
$r = Invoke-Budget @('-Acquire','-Kind','child','-ParentSlot',$parent,'-Owner','c3','-TaskId','T','-StatePath',$sp)
Assert-True 'third child refused' ($r.Code -ne 0 -and ($r.Out -join ' ') -match 'capacity exhausted')

# 4. child cannot parent
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','p','-TaskId','T','-StatePath',$sp)
$parent = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r = Invoke-Budget @('-Acquire','-Kind','child','-ParentSlot',$parent,'-Owner','c','-TaskId','T','-StatePath',$sp)
$child = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r = Invoke-Budget @('-Acquire','-Kind','child','-ParentSlot',$child,'-Owner','g','-TaskId','T','-StatePath',$sp)
Assert-True 'grandchild refused' ($r.Code -ne 0)

# 5. idempotency
$sp = New-TempState
$r1 = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T1','-StatePath',$sp)
$s1 = ($r1.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r2 = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T1','-StatePath',$sp)
$s2 = ($r2.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Assert-True 'idempotent slot id' ($s1 -eq $s2)

# 6. reap stale
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T1','-StatePath',$sp,'-LeaseSeconds','1')
Start-Sleep -Seconds 2
$r = Invoke-Budget @('-Reap','-StatePath',$sp)
Assert-True 'reap removes expired' ([int](($r.Out | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1)) -ge 1)
$r = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'status empty after reap' (($r.Out | ConvertFrom-Json).activeCount -eq 0)

# 7. corrupt state fail-closed
$sp = New-TempState
Set-Content -LiteralPath $sp -Value '{ broken' -Encoding UTF8
$r = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'corrupt state fails' ($r.Code -ne 0)

# C1: concurrency
$sp = New-TempState
$procs = @()
for ($i=0;$i -lt 4;$i++) {
    $o=[System.IO.Path]::GetTempFileName()
    $psExe = 'pwsh'
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$tool,'-Acquire','-Kind','top-level','-Owner',"o$i",'-TaskId',"T$i",'-StatePath',$sp,'-MaxTotal','2','-GateScriptPath',$script:MockGateGo,'-Project',$script:TestBoard)
    $argString = ($argList | ForEach-Object { if ($_ -match '\s') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
    $procs += Start-Process -FilePath $psExe -ArgumentList $argString -PassThru -NoNewWindow -RedirectStandardOutput $o
}
$procs | Wait-Process
$ok = 0
foreach ($pr in $procs) {
    if ($pr.ExitCode -eq 0) { $ok++ }
}
$bs = Invoke-Budget @('-Status','-StatePath',$sp)
$active = (($bs.Out | Where-Object { $_ -notmatch '^WARNING:' }) | ConvertFrom-Json).activeCount
Assert-True 'C1 concurrency success<=2' ($ok -le 2 -and $active -le 2)

# C2: renew
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T','-StatePath',$sp,'-LeaseSeconds','1')
$slot = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Start-Sleep -Seconds 1
$r = Invoke-Budget @('-Renew','-Slot',$slot,'-StatePath',$sp,'-LeaseSeconds','60')
Assert-True 'C2 renew ok' ($r.Code -eq 0)
Start-Sleep -Seconds 2
$r = Invoke-Budget @('-Reap','-StatePath',$sp)
$bs = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'C2 slot survives after renew' (($bs.Out | ConvertFrom-Json).activeCount -ge 1)

# C3: idempotent release unknown
$sp = New-TempState
$r = Invoke-Budget @('-Release','-Slot','slot-doesnotexist','-StatePath',$sp)
Assert-True 'C3 idempotent release unknown' ($r.Code -eq 0)

# C4: child of expired parent refused
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','p','-TaskId','T','-StatePath',$sp,'-LeaseSeconds','1')
$parent = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Start-Sleep -Seconds 2
$r = Invoke-Budget @('-Reap','-StatePath',$sp)
$r = Invoke-Budget @('-Acquire','-Kind','child','-ParentSlot',$parent,'-Owner','c','-TaskId','T','-StatePath',$sp)
Assert-True 'C4 child of expired parent refused' ($r.Code -ne 0)

# C5: verify-session pattern
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','verifier-x','-TaskId','TV','-StatePath',$sp)
$slot = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Invoke-Budget @('-Release','-Slot',$slot,'-StatePath',$sp) | Out-Null
$bs = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'C5 verify session released' (($bs.Out | ConvertFrom-Json).activeCount -eq 0)

# C6: ReleaseAll without Force refused
$sp = New-TempState
Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T','-StatePath',$sp) | Out-Null
$r = Invoke-Budget @('-ReleaseAll','-StatePath',$sp)
Assert-True 'C6 ReleaseAll without Force refused' ($r.Code -ne 0)

# C7: board-scoped default state path + board-derived maxTotal (T1396 / #1408).
# Exercise the SHIPPED module path against a hermetic explicit -Project board so
# neither the live board nor the caller cwd is touched.
function Invoke-DefaultStatus {
    param([string]$ScriptPath, [string]$Project = '')
    $o = [System.IO.Path]::GetTempFileName()
    $e = [System.IO.Path]::GetTempFileName()
    $psExe = 'pwsh'
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$ScriptPath,'-Status')
    if ($Project) { $argList += @('-Project', $Project) }
    $argString = ($argList | ForEach-Object { if ($_ -match '\s') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
    $proc = Start-Process -FilePath $psExe -ArgumentList $argString -Wait -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e
    $statusPath = $null
    $maxTotal = $null
    try {
        $raw = Get-Content $o -Raw
        $jsonLines = @(($raw -split "`r?`n") | Where-Object { $_ -notmatch '^WARNING:' -and $_.Trim() -ne '' })
        $parsed = ($jsonLines -join "`n") | ConvertFrom-Json
        $statusPath = $parsed.statePath
        $maxTotal = $parsed.maxTotal
    } catch { }
    Remove-Item $o,$e -Force -ErrorAction SilentlyContinue
    return @{ Code = $proc.ExitCode; StatePath = $statusPath; MaxTotal = $maxTotal }
}

$c7Board = Join-Path ([System.IO.Path]::GetTempPath()) "ab-c7-board-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path (Join-Path $c7Board '.harness') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $c7Board '.harness\tasks.json') -Value '{"maxParallel":7}' -Encoding UTF8
try {
    $r = Invoke-DefaultStatus $tool $c7Board
    $expected = Join-Path $c7Board 'orchestration\state\agent-budget.json'
    Assert-True 'C7 board-scoped default state path (shipped module path)' ($r.Code -eq 0 -and $r.StatePath -eq $expected)
    Assert-True 'C7 -Status maxTotal follows board maxParallel' ([int]$r.MaxTotal -eq 7)
}
finally {
    Remove-Item -LiteralPath $c7Board -Recurse -Force -ErrorAction SilentlyContinue
}

# C7b: legacy install layout (<root>\tools\agent-budget.ps1) with NO board
# resolves <root> for state and falls back to maxTotal 20. The orchestration/
# marker is what distinguishes the two layouts.
$root = Join-Path ([System.IO.Path]::GetTempPath()) "ab-default-$([guid]::NewGuid())"
$rootTools = Join-Path $root 'tools'
New-Item -ItemType Directory -Path $rootTools -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $root 'orchestration') -Force | Out-Null
Copy-Item -LiteralPath $tool -Destination (Join-Path $rootTools 'agent-budget.ps1')
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'board-max-parallel.ps1') -Destination (Join-Path $rootTools 'board-max-parallel.ps1')
$r = Invoke-DefaultStatus (Join-Path $rootTools 'agent-budget.ps1')
$expectedLegacy = Join-Path $root 'orchestration\state\agent-budget.json'
Assert-True 'C7b default state path matches engine (legacy tools/ layout)' ($r.Code -eq 0 -and $r.StatePath -eq $expectedLegacy)
Assert-True 'C7b no-board fallback maxTotal 20' ([int]$r.MaxTotal -eq 20)
Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue

# T446 / #540: dispatch gate enforcement at acquire/renew chokepoint

# T446-1: GO-pass (mock gate returns GO) -> acquire succeeds
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','g1','-TaskId','TG1','-StatePath',$sp) $script:MockGateGo
Assert-True 'T446 GO-pass acquire succeeds' ($r.Code -eq 0 -and ($r.Out -join "`n") -match 'slot-')

# T446-2: HOLD-refuse -> acquire fails exit 2 with gate reason surfaced
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','h1','-TaskId','TH1','-StatePath',$sp) $script:MockGateHold
$joined = ($r.Out -join "`n")
Assert-True 'T446 HOLD-refuse acquire exit 2' ($r.Code -eq 2)
Assert-True 'T446 HOLD-refuse reason surfaced' ($joined -match 'host saturated')
# no slot granted
$bs = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'T446 HOLD-refuse no slot granted' (($bs.Out | ConvertFrom-Json).activeCount -eq 0)

# T446-3: exempt-pass -> explicit -DispatchExempt passthrough bypasses HOLD gate
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','e1','-TaskId','TE1','-StatePath',$sp,'-DispatchExempt','-GateScriptPath',$script:MockGateHold)
Assert-True 'T446 exempt-pass acquire succeeds despite HOLD gate' ($r.Code -eq 0 -and ($r.Out -join "`n") -match 'slot-')

# T446-4: renew-refuse -> Renew re-checks gate and refuses on HOLD
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','r1','-TaskId','TR1','-StatePath',$sp) $script:MockGateGo
$slot = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Assert-True 'T446 renew setup acquired' ($r.Code -eq 0 -and $slot -match '^slot-')
$r2 = Invoke-Budget @('-Renew','-Slot',$slot,'-StatePath',$sp,'-LeaseSeconds','300') $script:MockGateHold
$joined2 = ($r2.Out -join "`n")
Assert-True 'T446 renew-refuse exit 2' ($r2.Code -eq 2)
Assert-True 'T446 renew-refuse reason surfaced' ($joined2 -match 'host saturated')

# T446-5: exempt-pass on renew (passthrough) -> renew succeeds despite HOLD gate
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','r2','-TaskId','TR2','-StatePath',$sp) $script:MockGateGo
$slot = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r2 = Invoke-Budget @('-Renew','-Slot',$slot,'-StatePath',$sp,'-LeaseSeconds','300','-DispatchExempt','-GateScriptPath',$script:MockGateHold)
Assert-True 'T446 exempt-pass renew succeeds despite HOLD gate' ($r2.Code -eq 0)

# T446-6: missing gate script fails closed (no -DispatchExempt)
$sp = New-TempState
$missingGate = Join-Path $env:TEMP "ab-gate-missing-$([guid]::NewGuid()).ps1"
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','m1','-TaskId','TM1','-StatePath',$sp,'-GateScriptPath',$missingGate)
$joinedM = ($r.Out -join "`n")
Assert-True 'T446 missing gate fails closed exit 2' ($r.Code -eq 2)
Assert-True 'T446 missing gate reason surfaced' ($joinedM -match 'gate script not found')

# T446-7 (corrective): engine invocation pattern - -StatePath passed, NO -GateScriptPath.
# Root cause: repoRoot was computed only when -StatePath was absent, so default gate
# path resolved to Join-Path $null -> ParameterBindingException. Hermetic via temp repo layout.
$root = Join-Path ([System.IO.Path]::GetTempPath()) "ab-engine-$([guid]::NewGuid())"
$rootTools = Join-Path $root 'tools'
New-Item -ItemType Directory -Path $rootTools -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $root 'orchestration') -Force | Out-Null
Copy-Item -LiteralPath $tool -Destination (Join-Path $rootTools 'agent-budget.ps1')
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'board-max-parallel.ps1') -Destination (Join-Path $rootTools 'board-max-parallel.ps1')
# mock GO gate at the default-resolved location (<root>\tools\dispatch-gate.ps1)
$goGate = @'
param([switch]$Json,[switch]$NoRecord,[switch]$DispatchExempt)
if ($Json) { [ordered]@{ verdict = 'GO'; reason = 'ok-mock' } | ConvertTo-Json -Compress } else { '[GO] ok-mock' }
exit 0
'@
Set-Content -LiteralPath (Join-Path $rootTools 'dispatch-gate.ps1') -Value $goGate -Encoding UTF8
$psExe = 'pwsh'
$spEngine = Join-Path $root 'state.json'
$o=[System.IO.Path]::GetTempFileName(); $e=[System.IO.Path]::GetTempFileName()
$proc = Start-Process -FilePath $psExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $rootTools 'agent-budget.ps1'),'-Acquire','-Kind','top-level','-Owner','engine','-TaskId','T-ENG','-StatePath',$spEngine) -Wait -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e
$outE = (Get-Content $o -Raw) -split "`r?`n"
$errE = Get-Content $e -Raw
Remove-Item $o,$e -Force -ErrorAction SilentlyContinue
$slotE = ($outE | Where-Object { $_ -match '^slot-' } | Select-Object -First 1)
Assert-True 'T446-7 engine-pattern acquire (StatePath set, no GateScriptPath) exits 0' ($proc.ExitCode -eq 0)
Assert-True 'T446-7 engine-pattern acquire grants slot' ($null -ne $slotE -and $slotE.ToString().Trim() -match '^slot-')
Assert-True 'T446-7 no ParameterBindingException' (-not ($errE -match "Cannot bind argument to parameter 'Path'"))

# T446-8: same engine pattern but HOLD gate -> fail-closed exit 2, no slot created
$holdGate = @'
param([switch]$Json,[switch]$NoRecord,[switch]$DispatchExempt)
if ($Json) { [ordered]@{ verdict = 'HOLD'; reason = 'saturated-mock' } | ConvertTo-Json -Compress } else { '[HOLD] saturated-mock' }
exit 2
'@
Set-Content -LiteralPath (Join-Path $rootTools 'dispatch-gate.ps1') -Value $holdGate -Encoding UTF8
$spEngine2 = Join-Path $root 'state2.json'
$o=[System.IO.Path]::GetTempFileName(); $e=[System.IO.Path]::GetTempFileName()
$proc2 = Start-Process -FilePath $psExe -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $rootTools 'agent-budget.ps1'),'-Acquire','-Kind','top-level','-Owner','engine2','-TaskId','T-ENG2','-StatePath',$spEngine2) -Wait -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e
$outH = ((Get-Content $o -Raw) + "`n" + (Get-Content $e -Raw))
Remove-Item $o,$e -Force -ErrorAction SilentlyContinue
$stateAfter = $null
if (Test-Path $spEngine2) { try { $stateAfter = Get-Content $spEngine2 -Raw | ConvertFrom-Json } catch {} }
$slotsAfter = if ($stateAfter -and $stateAfter.slots) { @($stateAfter.slots).Count } else { 0 }
Assert-True 'T446-8 engine-pattern HOLD fail-closed exit 2' ($proc2.ExitCode -eq 2)
Assert-True 'T446-8 engine-pattern HOLD reason surfaced' ($outH -match 'saturated-mock')
Assert-True 'T446-8 engine-pattern HOLD no slot created' ($slotsAfter -eq 0)
Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue

# T503 / #650: hermetic verdict-fixture hook (no gate subprocess, no host probe)

# T503-1: GO verdict fixture allows acquire
$sp = New-TempState
$goFixture = Join-Path $env:TEMP "ab-gate-fixture-go-$([guid]::NewGuid()).json"
@{ verdict = 'GO'; reason = 'fixture-go' } | ConvertTo-Json | Set-Content -LiteralPath $goFixture -Encoding UTF8
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','fx1','-TaskId','TFX1','-StatePath',$sp,'-GateVerdictFixture',$goFixture) $null
Assert-True 'T503-1 GO verdict fixture allows acquire' ($r.Code -eq 0 -and ($r.Out -join "`n") -match 'slot-')

# T503-2: HOLD verdict fixture refuses acquire (fail-closed) and surfaces reason
$sp = New-TempState
$holdFixture = Join-Path $env:TEMP "ab-gate-fixture-hold-$([guid]::NewGuid()).json"
@{ verdict = 'HOLD'; reason = 'fixture-saturated' } | ConvertTo-Json | Set-Content -LiteralPath $holdFixture -Encoding UTF8
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','fx2','-TaskId','TFX2','-StatePath',$sp,'-GateVerdictFixture',$holdFixture) $null
$joinedFx = ($r.Out -join "`n")
Assert-True 'T503-2 HOLD verdict fixture refuses acquire exit 2' ($r.Code -eq 2)
Assert-True 'T503-2 HOLD verdict fixture reason surfaced' ($joinedFx -match 'fixture-saturated')
$bs = Invoke-Budget @('-Status','-StatePath',$sp)
Assert-True 'T503-2 HOLD verdict fixture grants no slot' (($bs.Out | ConvertFrom-Json).activeCount -eq 0)

# T503-3: missing verdict fixture fails closed
$sp = New-TempState
$missingFixture = Join-Path $env:TEMP "ab-gate-fixture-missing-$([guid]::NewGuid()).json"
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','fx3','-TaskId','TFX3','-StatePath',$sp,'-GateVerdictFixture',$missingFixture) $null
$joinedFxM = ($r.Out -join "`n")
Assert-True 'T503-3 missing verdict fixture fails closed exit 2' ($r.Code -eq 2)
Assert-True 'T503-3 missing verdict fixture reason surfaced' ($joinedFxM -match 'fixture not found')

# T503-4: verdict fixture also governs renew
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','fx4','-TaskId','TFX4','-StatePath',$sp,'-GateVerdictFixture',$goFixture) $null
$slotFx = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r2 = Invoke-Budget @('-Renew','-Slot',$slotFx,'-StatePath',$sp,'-LeaseSeconds','300','-GateVerdictFixture',$holdFixture) $null
Assert-True 'T503-4 HOLD verdict fixture refuses renew exit 2' ($r2.Code -eq 2)
$r3 = Invoke-Budget @('-Renew','-Slot',$slotFx,'-StatePath',$sp,'-LeaseSeconds','300','-GateVerdictFixture',$goFixture) $null
Assert-True 'T503-4 GO verdict fixture allows renew' ($r3.Code -eq 0)

# T503-5: env var AGENT_BUDGET_GATE_VERDICT_FIXTURE is honored (harness-tests pattern)
$sp = New-TempState
$oldFx = $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE
$oldGs = $env:AGENT_BUDGET_GATE_SCRIPT_PATH
try {
    $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE = $goFixture
    $env:AGENT_BUDGET_GATE_SCRIPT_PATH = $null
    # No -GateVerdictFixture, no -GateScriptPath: env fixture must be used.
    $r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','fx5','-TaskId','TFX5','-StatePath',$sp) $null
    Assert-True 'T503-5 env verdict fixture allows acquire' ($r.Code -eq 0 -and ($r.Out -join "`n") -match 'slot-')
} finally {
    $env:AGENT_BUDGET_GATE_VERDICT_FIXTURE = $oldFx
    $env:AGENT_BUDGET_GATE_SCRIPT_PATH = $oldGs
}

# T503-6: explicit -DispatchExempt still wins over HOLD fixture (passthrough contract)
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','fx6','-TaskId','TFX6','-StatePath',$sp,'-DispatchExempt','-GateVerdictFixture',$holdFixture) $null
Assert-True 'T503-6 DispatchExempt wins over HOLD fixture' ($r.Code -eq 0 -and ($r.Out -join "`n") -match 'slot-')

Remove-Item -LiteralPath $goFixture,$holdFixture -Force -ErrorAction SilentlyContinue

# T948/#875: metadata pass-through to gate + reservation capture/release on slot lifecycle
$sp = New-TempState
$gateLog = Join-Path $env:TEMP "ab-gate-log-$([guid]::NewGuid()).txt"
$gateScript = Join-Path $env:TEMP "ab-gate-meta-$([guid]::NewGuid()).ps1"
$gateScriptContent = @"
param([switch]`$Json,[switch]`$NoRecord,[switch]`$DispatchExempt,[string]`$ReleaseReservation,[string]`$TaskJson,[string]`$ModelLocalityJson,[string]`$Agent,[string]`$TaskKind,[string]`$Locality,[string]`$RequestedModel,[string]`$RequestedProvider)
Add-Content -LiteralPath '$gateLog' -Value ((`$PSBoundParameters.Keys | Sort-Object) -join ',')
if (`$ReleaseReservation) {
  if (`$Json) { [ordered]@{ verdict='HOLD'; released=`$true; reservationId=`$ReleaseReservation } | ConvertTo-Json -Compress } else { "released=$ReleaseReservation" }
  exit 0
}
`$rid = ''
if (`$TaskJson) { `$rid = 'hr-test-1' }
if (`$Json) { [ordered]@{ verdict='GO'; reason='ok-meta'; reservationId=`$rid } | ConvertTo-Json -Compress } else { '[GO] ok-meta' }
exit 0
"@
Set-Content -LiteralPath $gateScript -Value $gateScriptContent -Encoding UTF8
$taskJson = '{"id":"T948","agent":"implementer","files":["tools/agent-budget.ps1"],"taskKind":"harness"}'
$modelLoc = '{"selected_model":"opencode-go/kimi-k2.5","selected_category":"free"}'
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','w1','-TaskId','T948','-StatePath',$sp,'-GateScriptPath',$gateScript,'-TaskJson',$taskJson,'-ModelLocalityJson',$modelLoc,'-AgentRole','implementer','-TaskKind','harness')
Assert-True 'T948 acquire with metadata exits 0' ($r.Code -eq 0)
$slot948 = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Assert-True 'T948 acquire returns slot id' ($slot948 -match '^slot-')
$st948 = (Invoke-Budget @('-Status','-StatePath',$sp) $null).Out | ConvertFrom-Json
$rec948 = @($st948.slots | Where-Object { $_.slot_id -eq $slot948 } | Select-Object -First 1)[0]
Assert-True 'T948 slot records reservation_id' ($null -ne $rec948 -and $rec948.reservation_id -eq 'hr-test-1')
$log948 = if (Test-Path $gateLog) { Get-Content -LiteralPath $gateLog -Raw } else { '' }
Assert-True 'T948 gate received TaskJson' ($log948 -match 'TaskJson')
Assert-True 'T948 gate received Agent/ModelLocality/TaskKind' ($log948 -match 'Agent' -and $log948 -match 'ModelLocalityJson' -and $log948 -match 'TaskKind')
# Release should call gate with -ReleaseReservation
$rRel = Invoke-Budget @('-Release','-Slot',$slot948,'-StatePath',$sp,'-GateScriptPath',$gateScript)
Assert-True 'T948 release exits 0' ($rRel.Code -eq 0)
$log948b = if (Test-Path $gateLog) { Get-Content -LiteralPath $gateLog -Raw } else { '' }
Assert-True 'T948 release invoked gate ReleaseReservation' ($log948b -match 'ReleaseReservation')
Remove-Item -LiteralPath $gateLog,$gateScript -Force -ErrorAction SilentlyContinue

# T948 corrective: reservation released on idempotent re-acquire / capacity / child-validation / renew
function New-ReservationGate {
    param([string]$LogPath)
    $p = Join-Path $env:TEMP "ab-gate-res-$([guid]::NewGuid()).ps1"
    $content = @"
param([switch]`$Json,[switch]`$NoRecord,[switch]`$DispatchExempt,[string]`$ReleaseReservation,[string]`$TaskJson,[string]`$ModelLocalityJson,[string]`$Agent,[string]`$TaskKind,[string]`$Locality,[string]`$RequestedModel,[string]`$RequestedProvider)
Add-Content -LiteralPath '$LogPath' -Value ((`$PSBoundParameters.GetEnumerator() | Sort-Object Key | ForEach-Object { "{0}={1}" -f `$_.Key,`$_.Value }) -join ';')
if (`$ReleaseReservation) {
  if (`$Json) { [ordered]@{ verdict='HOLD'; released=`$true; reservationId=`$ReleaseReservation } | ConvertTo-Json -Compress } else { "released=$ReleaseReservation" }
  exit 0
}
`$rid = ''
if (`$TaskJson) { `$rid = 'hr-test-res' }
if (`$Json) { [ordered]@{ verdict='GO'; reason='ok-meta'; reservationId=`$rid } | ConvertTo-Json -Compress } else { '[GO] ok-meta' }
exit 0
"@
    Set-Content -LiteralPath $p -Value $content -Encoding UTF8
    return $p
}

# idempotent re-acquire releases newly-returned reservation
$sp = New-TempState
$log = Join-Path $env:TEMP "ab-log-idem-$([guid]::NewGuid()).txt"
$g = New-ReservationGate -LogPath $log
$taskJson = '{"id":"T948","agent":"implementer","files":["tools/agent-budget.ps1"],"taskKind":"harness"}'
$r1 = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','w1','-TaskId','T948','-StatePath',$sp,'-GateScriptPath',$g,'-TaskJson',$taskJson,'-AgentRole','implementer')
$s1 = ($r1.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r2 = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','w1','-TaskId','T948','-StatePath',$sp,'-GateScriptPath',$g,'-TaskJson',$taskJson,'-AgentRole','implementer')
$s2 = ($r2.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$logTxt = if (Test-Path $log) { Get-Content -LiteralPath $log -Raw } else { '' }
Assert-True 'T948-corrective idempotent returns same slot' ($s1 -eq $s2 -and $s1 -match '^slot-')
Assert-True 'T948-corrective idempotent releases reservation' ($logTxt -match 'ReleaseReservation=hr-test-res')
Remove-Item -LiteralPath $log,$g -Force -ErrorAction SilentlyContinue

# capacity exhausted releases reservation
$sp = New-TempState
$log = Join-Path $env:TEMP "ab-log-cap-$([guid]::NewGuid()).txt"
$g = New-ReservationGate -LogPath $log
$r0 = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','a','-TaskId','T1','-StatePath',$sp,'-MaxTotal','1','-GateScriptPath',$g)
Assert-True 'T948-corrective cap setup acquired' ($r0.Code -eq 0)
$rCap = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','b','-TaskId','T2','-StatePath',$sp,'-MaxTotal','1','-GateScriptPath',$g,'-TaskJson',$taskJson,'-AgentRole','implementer')
$logTxt = if (Test-Path $log) { Get-Content -LiteralPath $log -Raw } else { '' }
Assert-True 'T948-corrective capacity exhausted exits nonzero' ($rCap.Code -ne 0)
Assert-True 'T948-corrective capacity exhausted releases reservation' ($logTxt -match 'ReleaseReservation=hr-test-res')
Remove-Item -LiteralPath $log,$g -Force -ErrorAction SilentlyContinue

# child-validation failure releases reservation
$sp = New-TempState
$log = Join-Path $env:TEMP "ab-log-child-$([guid]::NewGuid()).txt"
$g = New-ReservationGate -LogPath $log
$rChild = Invoke-Budget @('-Acquire','-Kind','child','-Owner','c1','-TaskId','Tchild','-StatePath',$sp,'-GateScriptPath',$g,'-TaskJson',$taskJson,'-AgentRole','implementer')
$logTxt = if (Test-Path $log) { Get-Content -LiteralPath $log -Raw } else { '' }
Assert-True 'T948-corrective child-validation fails without parent' ($rChild.Code -ne 0)
Assert-True 'T948-corrective child-validation releases reservation' ($logTxt -match 'ReleaseReservation=hr-test-res')
Remove-Item -LiteralPath $log,$g -Force -ErrorAction SilentlyContinue

# renew releases returned reservation (no admission leak)
$sp = New-TempState
$log = Join-Path $env:TEMP "ab-log-renew-$([guid]::NewGuid()).txt"
$g = New-ReservationGate -LogPath $log
$rA = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','w1','-TaskId','T948','-StatePath',$sp,'-GateScriptPath',$g)
$slot = ($rA.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
# renew with metadata-capable gate (returns reservation) should release it
$rRen = Invoke-Budget @('-Renew','-Slot',$slot,'-StatePath',$sp,'-LeaseSeconds','300','-GateScriptPath',$g,'-TaskJson',$taskJson,'-AgentRole','implementer')
$logTxt = if (Test-Path $log) { Get-Content -LiteralPath $log -Raw } else { '' }
Assert-True 'T948-corrective renew exits 0' ($rRen.Code -eq 0)
Assert-True 'T948-corrective renew releases reservation' ($logTxt -match 'ReleaseReservation=hr-test-res')
Remove-Item -LiteralPath $log,$g -Force -ErrorAction SilentlyContinue

# T948 corrective (attempt 3): acquire success-path write failure releases reservation and propagates error
$sp = New-TempState
# Seed valid state so Read-StateFile succeeds; hold a read-only share lock so
# Write-StateFile fails on Remove-Item/Move-Item (deterministic I/O fault).
'{"maxTotal":20,"maxChildrenPerParent":2,"slots":[]}' | Set-Content -LiteralPath $sp -Encoding UTF8
$log = Join-Path $env:TEMP "ab-log-writefail-$([guid]::NewGuid()).txt"
$g = New-ReservationGate -LogPath $log
$taskJson = '{"id":"T948","agent":"implementer","files":["tools/agent-budget.ps1"],"taskKind":"harness"}'
$fs = [System.IO.File]::Open($sp, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
try {
    $rW = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','wfail','-TaskId','TWF','-StatePath',$sp,'-GateScriptPath',$g,'-TaskJson',$taskJson,'-AgentRole','implementer')
} finally {
    $fs.Close(); $fs.Dispose()
}
$logTxt = if (Test-Path $log) { Get-Content -LiteralPath $log -Raw } else { '' }
Assert-True 'T948-corrective write-failure propagates error' ($rW.Code -ne 0)
Assert-True 'T948-corrective write-failure releases reservation' ($logTxt -match 'ReleaseReservation=hr-test-res')
Remove-Item -LiteralPath $log,$g,$sp -Force -ErrorAction SilentlyContinue

# Regression #1126: gate script path containing spaces survives (Start-Process quoting).
# Without quoting, -ArgumentList truncates at the space and every acquire fails
# with exit code -196608.
$spacedDir = Join-Path $env:TEMP "ab spaced dir $([guid]::NewGuid())"
New-Item -ItemType Directory -Path $spacedDir -Force | Out-Null
$spacedGate = Join-Path $spacedDir 'mock gate.ps1'
$spacedGateContent = @'
param([switch]$Json,[switch]$NoRecord,[switch]$DispatchExempt)
if ($Json) { [ordered]@{ verdict = 'GO'; reason = 'spaced-ok' } | ConvertTo-Json -Compress } else { '[GO] spaced-ok' }
exit 0
'@
Set-Content -LiteralPath $spacedGate -Value $spacedGateContent -Encoding UTF8
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','spaced','-TaskId','TS','-StatePath',$sp,'-GateScriptPath',$spacedGate)
Assert-True 'regression #1126 acquire with spaced gate path exits 0' ($r.Code -eq 0)
Assert-True 'regression #1126 acquire with spaced gate path grants slot' (($r.Out -join ' ') -match 'slot-')
Remove-Item -LiteralPath $spacedDir -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $sp -Force -ErrorAction SilentlyContinue

# Regression #1126 (follow-up): TaskJson containing BOTH \" and \\ sequences must
# survive the real Invoke-AgentBudget -> tools/agent-budget.ps1 shim -> module
# agent-budget -> gate chain. Start-Process -ArgumentList (even quoted) routes
# through the PowerShell 5.1 native-argument escaper, which mangles these bytes
# and causes gate arg-binding failures / silent exit 2. Splatting + pwsh-preferred
# invocation keeps them intact.
$argGate = Join-Path $env:TEMP "ab-gate-argquote-$([guid]::NewGuid()).ps1"
$argLog = Join-Path $env:TEMP "ab-log-argquote-$([guid]::NewGuid()).txt"
$argGateContent = @"
param([switch]`$Json,[switch]`$NoRecord,[switch]`$DispatchExempt,[string]`$TaskJson,[string]`$ModelLocalityJson,[string]`$Agent,[string]`$TaskKind,[string]`$Locality,[string]`$RequestedModel,[string]`$RequestedProvider)
Set-Content -LiteralPath '$argLog' -Value `$TaskJson -Encoding UTF8 -NoNewline
if (`$Json) { [ordered]@{ verdict='GO'; reason='argquote-ok'; reservationId='hr-argquote' } | ConvertTo-Json -Compress }
exit 0
"@
Set-Content -LiteralPath $argGate -Value $argGateContent -Encoding UTF8
# Drive the chain from a pwsh child via a config file so the test does not depend
# on the caller's native-argument escaper mangling the quoted TaskJson before the
# child ever sees it (PS7-only, T402/#494).
$argDriver = Join-Path $env:TEMP "ab-argquote-driver-$([guid]::NewGuid()).ps1"
$argCfg = Join-Path $env:TEMP "ab-argquote-cfg-$([guid]::NewGuid()).json"
$argRes = Join-Path $env:TEMP "ab-argquote-res-$([guid]::NewGuid()).json"
$argDriverContent = @'
param([string]$ConfigPath)
$ErrorActionPreference = 'Stop'
$cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile([string]$cfg.HarnessSrc, [ref]$null, [ref]$parseErrors)
$fn = @($ast.EndBlock.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-AgentBudget' }, $true)) | Select-Object -First 1
if ($null -eq $fn) { exit 3 }
$script:AgentBudgetScript = [string]$cfg.BudgetScript
. ([scriptblock]::Create($fn.Extent.Text))
$r = Invoke-AgentBudget -Arguments @('-Acquire','-Kind','top-level','-Owner','aq','-TaskId','T1126','-StatePath',[string]$cfg.StatePath,'-TaskJson',[string]$cfg.TaskJson,'-GateScriptPath',[string]$cfg.GatePath,'-Project',[string]$cfg.Project)
[ordered]@{ ExitCode = $r.ExitCode; Output = @($r.Output | ForEach-Object { [string]$_ }) } | ConvertTo-Json -Compress | Set-Content -LiteralPath ([string]$cfg.ResultPath) -Encoding UTF8
exit 0
'@
Set-Content -LiteralPath $argDriver -Value $argDriverContent -Encoding UTF8
$argTaskJson = '{"id":"T1126","desc":"(1) \"no cron/Task Scheduler\" false","target":"C:\\Users\\path"}'
$sp = New-TempState
@{ HarnessSrc = (Join-Path $PSScriptRoot '..\..\factory-core\engine\harness.ps1')
   BudgetScript = (Join-Path $PSScriptRoot '..\..\..\tools\agent-budget.ps1')
   StatePath = $sp; TaskJson = $argTaskJson; GatePath = $argGate; ResultPath = $argRes; Project = $script:TestBoard } | ConvertTo-Json | Set-Content -LiteralPath $argCfg -Encoding UTF8
$argExe = 'pwsh'
& $argExe -NoProfile -ExecutionPolicy Bypass -File $argDriver -ConfigPath $argCfg
$argDriverExit = $LASTEXITCODE
$argResult = $null
if (Test-Path -LiteralPath $argRes) { try { $argResult = Get-Content -LiteralPath $argRes -Raw | ConvertFrom-Json } catch { } }
$argGot = if (Test-Path -LiteralPath $argLog) { Get-Content -LiteralPath $argLog -Raw } else { '' }
$argParsed = $null
try { $argParsed = $argGot | ConvertFrom-Json } catch { }
Assert-True 'regression #1126 chain driver exits 0' ($argDriverExit -eq 0)
Assert-True 'regression #1126 chain acquire exits 0' ($null -ne $argResult -and $argResult.ExitCode -eq 0)
Assert-True 'regression #1126 chain acquire grants slot' ($null -ne $argResult -and (@($argResult.Output) -join ' ') -match 'slot-')
Assert-True 'regression #1126 TaskJson with \" and \\ survives chain byte-for-byte' ($argGot -eq $argTaskJson)
Assert-True 'regression #1126 gate parsed quoted phrase intact' ($null -ne $argParsed -and $argParsed.desc -eq '(1) "no cron/Task Scheduler" false')
Assert-True 'regression #1126 gate parsed backslash path intact' ($null -ne $argParsed -and $argParsed.target -eq 'C:\Users\path')
Remove-Item -LiteralPath $argGate,$argLog,$argDriver,$argCfg,$argRes,$sp -Force -ErrorAction SilentlyContinue

# T1107 (#1083) / D-249: host-local worker cap (local=2, remote untouched)
$sp = New-TempState
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','l1','-TaskId','TL1','-StatePath',$sp,'-Locality','local')
$l1 = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Assert-True 'D249 local acquire 1 ok' ($r.Code -eq 0 -and $l1 -match '^slot-')
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','l2','-TaskId','TL2','-StatePath',$sp,'-RequestedModel','basalt/qwen4-local')
$l2 = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Assert-True 'D249 local acquire 2 ok (requested local model)' ($r.Code -eq 0 -and $l2 -match '^slot-')
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','l3','-TaskId','TL3','-StatePath',$sp,'-Locality','local')
Assert-True 'D249 third local acquire refused' ($r.Code -ne 0 -and ($r.Out -join ' ') -match 'local worker cap')
# remote dispatch is NOT throttled by the local cap
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','r1','-TaskId','TR1','-StatePath',$sp,'-RequestedModel','vercel/deepseek/deepseek-v4.1-flash-1214')
$r1 = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
Assert-True 'D249 remote acquire allowed while local cap full' ($r.Code -eq 0 -and $r1 -match '^slot-')
$bs = Invoke-Budget @('-Status','-StatePath',$sp)
$st = $bs.Out | ConvertFrom-Json
$localSlots = @($st.slots | Where-Object { $_.locality -eq 'local' })
$remoteSlots = @($st.slots | Where-Object { $_.locality -eq 'remote' })
Assert-True 'D249 status telemetry maxLocal=2 localActiveCount=2 activeCount=3' ([int]$st.maxLocal -eq 2 -and [int]$st.localActiveCount -eq 2 -and [int]$st.activeCount -eq 3)
Assert-True 'D249 slot locality recorded (2 local, 1 remote)' ($localSlots.Count -eq 2 -and $remoteSlots.Count -eq 1)
# releasing a local slot frees local capacity; remote slot release does not
$r = Invoke-Budget @('-Release','-Slot',$r1,'-StatePath',$sp)
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','l3','-TaskId','TL3','-StatePath',$sp,'-Locality','local')
Assert-True 'D249 releasing remote slot does not free local cap' ($r.Code -ne 0 -and ($r.Out -join ' ') -match 'local worker cap')
$r = Invoke-Budget @('-Release','-Slot',$l1,'-StatePath',$sp)
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','l3','-TaskId','TL3','-StatePath',$sp,'-Locality','local')
Assert-True 'D249 releasing local slot frees local cap' ($r.Code -eq 0 -and ($r.Out -join ' ') -match 'slot-')

# D249: model locality JSON classifies local and is capped
$sp = New-TempState
$locLocalFile = Join-Path $env:TEMP "ab-loc-local-$([guid]::NewGuid()).json"
$locRemoteFile = Join-Path $env:TEMP "ab-loc-remote-$([guid]::NewGuid()).json"
Set-Content -LiteralPath $locLocalFile -Value '{"selected_model":"basalt/qwen4-local"}' -Encoding UTF8
Set-Content -LiteralPath $locRemoteFile -Value '{"selected_model":"vercel/deepseek/deepseek-v4.1-flash-1214"}' -Encoding UTF8
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','m1','-TaskId','TM1','-StatePath',$sp,'-ModelLocalityJson',$locLocalFile)
$m1 = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','m2','-TaskId','TM2','-StatePath',$sp,'-ModelLocalityJson',$locLocalFile)
$m2 = ($r.Out | Where-Object { $_ -match '^slot-' } | Select-Object -First 1).ToString().Trim()
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','m3','-TaskId','TM3','-StatePath',$sp,'-ModelLocalityJson',$locLocalFile)
Assert-True 'D249 model-locality JSON local acquire capped at 2' ($m1 -match '^slot-' -and $m2 -match '^slot-' -and $r.Code -ne 0 -and ($r.Out -join ' ') -match 'local worker cap')
# remote model-locality JSON stays allowed
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','m4','-TaskId','TM4','-StatePath',$sp,'-ModelLocalityJson',$locRemoteFile)
Assert-True 'D249 remote model-locality JSON not throttled' ($r.Code -eq 0 -and ($r.Out -join ' ') -match 'slot-')
Remove-Item -LiteralPath $locLocalFile,$locRemoteFile -Force -ErrorAction SilentlyContinue

# D249: explicit -MaxLocal override (persisted cap honoured)
$sp = New-TempState
$ok3 = $true
for ($i=0;$i -lt 3;$i++) {
    $r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner',"x$i",'-TaskId',"TX$i",'-StatePath',$sp,'-Locality','local','-MaxLocal','3')
    if ($r.Code -ne 0) { $ok3 = $false }
}
Assert-True 'D249 -MaxLocal 3 allows three local acquires' $ok3
$r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','x3','-TaskId','TX3','-StatePath',$sp,'-Locality','local')
Assert-True 'D249 persisted maxLocal=3 refuses fourth local acquire' ($r.Code -ne 0 -and ($r.Out -join ' ') -match 'local worker cap')

# T1396 (#1408): board .harness/tasks.json maxParallel is the single source of
# truth for the global cap. Board X => status maxTotal X, state file mirrors X.
$bX = Join-Path ([System.IO.Path]::GetTempPath()) "ab-board-x-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path (Join-Path $bX '.harness') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $bX '.harness\tasks.json') -Value '{"maxParallel":9}' -Encoding UTF8
try {
    $sp = New-TempState
    $r = Invoke-Budget @('-Status','-StatePath',$sp,'-Project',$bX)
    $st = ((($r.Out | Where-Object { $_ -notmatch '^WARNING:' -and $_.Trim() -ne '' }) -join "`n") | ConvertFrom-Json)
    Assert-True 'T1396 board maxParallel 9 => status maxTotal 9' ($r.Code -eq 0 -and [int]$st.maxTotal -eq 9)
    Assert-True 'T1396 status state file mirrors board maxTotal 9' ([int](Get-Content -LiteralPath $sp -Raw | ConvertFrom-Json).maxTotal -eq 9)

    # conflicting stored maxTotal => board wins and a warning is emitted
    Set-Content -LiteralPath $sp -Value '{"version":1,"maxTotal":3,"maxChildrenPerParent":2,"slots":[]}' -Encoding UTF8
    $r = Invoke-Budget @('-Status','-StatePath',$sp,'-Project',$bX)
    $joined = ($r.Out -join "`n")
    Assert-True 'T1396 conflicting stored maxTotal warns' ($joined -match 'WARNING: stored maxTotal 3 != board maxParallel 9; board wins')
    $st = ((($r.Out | Where-Object { $_ -notmatch '^WARNING:' -and $_.Trim() -ne '' }) -join "`n") | ConvertFrom-Json)
    Assert-True 'T1396 conflicting stored maxTotal: board wins in status + file' ([int]$st.maxTotal -eq 9 -and [int](Get-Content -LiteralPath $sp -Raw | ConvertFrom-Json).maxTotal -eq 9)

    # explicit positive -MaxTotal is a non-persistent capacity override
    $sp2 = New-TempState
    $r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','ov1','-TaskId','TOV1','-StatePath',$sp2,'-Project',$bX,'-MaxTotal','1')
    Assert-True 'T1396 explicit -MaxTotal 1 allows first acquire' ($r.Code -eq 0 -and ($r.Out -join ' ') -match 'slot-')
    $r = Invoke-Budget @('-Acquire','-Kind','top-level','-Owner','ov2','-TaskId','TOV2','-StatePath',$sp2,'-Project',$bX,'-MaxTotal','1')
    Assert-True 'T1396 explicit -MaxTotal 1 exhausts at 1 (override honoured for capacity)' ($r.Code -ne 0 -and ($r.Out -join ' ') -match 'capacity exhausted: global active-agent budget \(1\) full')
    $stored = Get-Content -LiteralPath $sp2 -Raw | ConvertFrom-Json
    Assert-True 'T1396 explicit -MaxTotal never persisted (state maxTotal mirrors board 9)' ([int]$stored.maxTotal -eq 9)
}
finally { Remove-Item -LiteralPath $bX -Recurse -Force -ErrorAction SilentlyContinue }

# missing board file => documented fallback 20
$bMissing = Join-Path ([System.IO.Path]::GetTempPath()) "ab-board-missing-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path $bMissing -Force | Out-Null
try {
    $sp = New-TempState
    $r = Invoke-Budget @('-Status','-StatePath',$sp,'-Project',$bMissing)
    $st = ((($r.Out | Where-Object { $_ -notmatch '^WARNING:' -and $_.Trim() -ne '' }) -join "`n") | ConvertFrom-Json)
    Assert-True 'T1396 missing board file => fallback maxTotal 20' ($r.Code -eq 0 -and [int]$st.maxTotal -eq 20)
}
finally { Remove-Item -LiteralPath $bMissing -Recurse -Force -ErrorAction SilentlyContinue }

# garbled / missing maxParallel => fail closed (never silently falls back)
$bGarbled = Join-Path ([System.IO.Path]::GetTempPath()) "ab-board-garbled-$([guid]::NewGuid())"
New-Item -ItemType Directory -Path (Join-Path $bGarbled '.harness') -Force | Out-Null
try {
    Set-Content -LiteralPath (Join-Path $bGarbled '.harness\tasks.json') -Value '{"maxParallel":"abc"}' -Encoding UTF8
    $sp = New-TempState
    $r = Invoke-Budget @('-Status','-StatePath',$sp,'-Project',$bGarbled)
    Assert-True 'T1396 garbled maxParallel fails closed' ($r.Code -ne 0 -and ($r.Out -join ' ') -match 'board maxParallel invalid')
    Set-Content -LiteralPath (Join-Path $bGarbled '.harness\tasks.json') -Value '{"tasks":[]}' -Encoding UTF8
    $sp = New-TempState
    $r = Invoke-Budget @('-Status','-StatePath',$sp,'-Project',$bGarbled)
    Assert-True 'T1396 missing maxParallel fails closed' ($r.Code -ne 0 -and ($r.Out -join ' ') -match 'board maxParallel invalid')
    Set-Content -LiteralPath (Join-Path $bGarbled '.harness\tasks.json') -Value '{ broken' -Encoding UTF8
    $sp = New-TempState
    $r = Invoke-Budget @('-Status','-StatePath',$sp,'-Project',$bGarbled)
    Assert-True 'T1396 garbled tasks.json fails closed' ($r.Code -ne 0 -and ($r.Out -join ' ') -match 'board maxParallel invalid')
}
finally { Remove-Item -LiteralPath $bGarbled -Recurse -Force -ErrorAction SilentlyContinue }

# cleanup mock gates and board fixture
Remove-Item -LiteralPath $script:MockGateGo,$script:MockGateHold -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $script:TestBoard -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "Results: $script:Pass passed, $script:Fail failed"
if ($script:Fail -gt 0) { $script:Failures | ForEach-Object { Write-Host "  - $_" }; exit 1 } else { exit 0 }