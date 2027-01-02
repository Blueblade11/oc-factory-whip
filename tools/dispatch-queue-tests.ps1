#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for the deterministic FIFO dispatch queue (T366 / #453).

.DESCRIPTION
    Drives queue behavior with an injected clock, temp state/queue files and
    injected load samples: FIFO order, priority ordering with stable tie-break,
    GO vs HOLD enqueue, no duplicate tickets, dequeue only on GO, no lease on
    QUEUED, -NoRecord no writes, corrupt-state fail-closed, restart resilience,
    and PS5.1 == PS7 byte-identical JSON output. Every gate invocation receives
    an explicit -TurboPolicyPath pointing at a temp turbo-OFF fixture so results
    never depend on a repo-committed or host-runtime turbo toggle.

    Run with either edition:
      pwsh -NoProfile -File tools/dispatch-queue-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/dispatch-queue-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$throttle = Join-Path $PSScriptRoot 'dispatch-throttle.ps1'
$queueHelper = Join-Path $PSScriptRoot 'dispatch-queue.ps1'
$gate = Join-Path $PSScriptRoot 'dispatch-gate.ps1'
if (-not (Test-Path -LiteralPath $throttle)) { Write-Error "missing $throttle"; exit 2 }
if (-not (Test-Path -LiteralPath $queueHelper)) { Write-Error "missing $queueHelper"; exit 2 }
if (-not (Test-Path -LiteralPath $gate)) { Write-Error "missing $gate"; exit 2 }
. $throttle
. $queueHelper

$hostExe = (Get-Process -Id $PID).Path
$pass = 0
$fail = 0
$failures = @()
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; $script:failures += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('dispatch-queue-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
# T1160 (#665): hermetic home. The agent-pin override guard (D-254) resolves a
# DEFAULT config at <home>/.config/opencode/opencode.json when the caller passes
# no -AgentPinConfigPath; on a host with a local-model pin that hard-BLOCKS every
# gate CLI call. Point USERPROFILE at an empty temp home so the default config is
# absent -> "no agents => no pins => PASS" regardless of host pins (env restored
# in the finally block).
$prevUserProfile = $env:USERPROFILE
$fakeHome = Join-Path $work 'fake-home'
New-Item -ItemType Directory -Force -Path $fakeHome | Out-Null
$env:USERPROFILE = $fakeHome
# Hermetic turbo-OFF fixture: never inherit tools/dispatch-turbo.json (repo or host
# runtime state), which would short-circuit every HOLD to GO (T499 / #642).
$turboOff = Join-Path $work 'dispatch-turbo-off.json'
[System.IO.File]::WriteAllText($turboOff, "{`n  `"turbo_enabled`": false,`n  `"reason`": `"hermetic queue test fixture`",`n  `"set_at`": null`n}`n", (New-Object System.Text.UTF8Encoding($false)))
# T569 (#748): default-on owner lease - the gate fails closed with verdict
# NO-OWNER (exit 2) when no live lease exists. Pin a hermetic live owner fixture
# matching the caller identity so the queue assertions below still exercise
# their branches (env restored in the finally block).
$prevOwnerStatePath = $env:HARNESS_OWNER_STATE_PATH
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$ownerFixture = Join-Path $work 'owner-live.json'
$ownerNow = (Get-Date).ToUniversalTime().ToString('o')
$ownerFixtureJson = [ordered]@{ sessionID = 'dispatch-queue-tests-suite'; host = [System.Environment]::MachineName; pid = 0; acquiredAt = $ownerNow; heartbeatAt = $ownerNow } | ConvertTo-Json
[System.IO.File]::WriteAllText($ownerFixture, $ownerFixtureJson, (New-Object System.Text.UTF8Encoding($false)))
$env:HARNESS_OWNER_STATE_PATH = $ownerFixture
$env:OPENCODE_SESSION_ID = 'dispatch-queue-tests-suite'
$now = '2026-12-22T10:00:00Z'
$nowT = ConvertTo-DispatchTime $now
$seq = 0
function New-StatePath { param([string]$Label) $script:seq++; return (Join-Path $work ("state-{0}-{1}.json" -f $script:seq, $Label)) }
function New-QueuePath { param([string]$Label) $script:seq++; return (Join-Path $work ("queue-{0}-{1}.json" -f $script:seq, $Label)) }
function Get-ClockSec { param([int]$Seconds) return (Format-DispatchTimestamp $nowT.AddSeconds($Seconds)) }

try {
    # ========================================================================
    Write-Host 'A. helper read/write + canonical'
    $qp = New-QueuePath 'empty'
    $qs = Read-DispatchQueue -Path $qp
    Assert 'A1 missing queue -> empty, not corrupt' ((-not $qs.Exists) -and @($qs.Tickets).Count -eq 0 -and (-not $qs.Corrupt))
    # corrupt
    [System.IO.File]::WriteAllText($qp, 'not-json')
    $qs = Read-DispatchQueue -Path $qp
    Assert 'A2 corrupt queue -> Corrupt=$true, empty' ($qs.Corrupt -and @($qs.Tickets).Count -eq 0)
    # write + read roundtrip
    $qp2 = New-QueuePath 'rw'
    $st = [pscustomobject]@{ SchemaVersion = 1; Sequence = 0; Tickets = @() }
    $t = Add-DispatchQueueTicket -State $st -Id 'T1' -Ticket 'TK1' -ChildKind 'godot' -Priority 5 -Now $now
    Write-DispatchQueue -Path $qp2 -State $st
    $bytes = [System.IO.File]::ReadAllBytes($qp2)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [System.IO.File]::ReadAllText($qp2)
    $hasCr = $text.Contains("`r")
    $qs2 = Read-DispatchQueue -Path $qp2
    Assert 'A3 write/read roundtrip + no BOM + LF-only' ((-not $hasBom) -and (-not $hasCr) -and @($qs2.Tickets).Count -eq 1 -and $qs2.Tickets[0].id -eq 'T1' -and $qs2.Sequence -eq 1) "bom=$hasBom cr=$hasCr count=$(@($qs2.Tickets).Count)"

    # ========================================================================
    Write-Host 'B. FIFO + priority + stable tie-break'
    $st = [pscustomobject]@{ SchemaVersion = 1; Sequence = 0; Tickets = @() }
    $null = Add-DispatchQueueTicket -State $st -Id 'a' -Priority 1 -Now $now
    $null = Add-DispatchQueueTicket -State $st -Id 'b' -Priority 5 -Now $now
    $null = Add-DispatchQueueTicket -State $st -Id 'c' -Priority 5 -Now $now
    $null = Add-DispatchQueueTicket -State $st -Id 'd' -Priority 3 -Now $now
    $sorted = @(Get-DispatchQueueSortedTickets -Tickets $st.Tickets)
    $order = (($sorted | ForEach-Object { $_.id }) -join ',')
    Assert 'B1 priority desc then seq asc' ($order -eq 'b,c,d,a') "order=$order"
    # stable tie-break: b before c (seq asc)
    Assert 'B2 tie-break b before c' ($sorted[0].id -eq 'b' -and $sorted[1].id -eq 'c')

    # ========================================================================
    Write-Host 'C. duplicate prevention'
    $dup = Add-DispatchQueueTicket -State $st -Id 'a' -Priority 1 -Now $now
    Assert 'C1 duplicate id returns null' ($null -eq $dup)
    Assert 'C2 no duplicate added' (@($st.Tickets).Count -eq 4)

    # ========================================================================
    Write-Host 'D. GO vs HOLD enqueue via CLI'
    $sp = New-StatePath 'go'
    $qp = New-QueuePath 'goq'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp -QueuePath $qp -Now $now -Enqueue -Ticket 'GO1' -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'D1 GO enqueue -> exit 0, verdict GO' ($code -eq 0 -and $j.verdict -eq 'GO') "exit=$code verdict=$($j.verdict)"
    Assert 'D2 GO does not create queue file' (-not (Test-Path -LiteralPath $qp))

    $sp2 = New-StatePath 'hold'
    $qp2 = New-QueuePath 'holdq'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp2 -QueuePath $qp2 -Now $now -Enqueue -Ticket 'HOLD1' -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'D3 HOLD enqueue -> exit 3, verdict QUEUED' ($code -eq 3 -and $j.verdict -eq 'QUEUED') "exit=$code verdict=$($j.verdict)"
    Assert 'D4 queue file created with ticket' (Test-Path -LiteralPath $qp2)
    $qs = Read-DispatchQueue -Path $qp2
    Assert 'D5 queue depth 1' (@($qs.Tickets).Count -eq 1 -and $qs.Tickets[0].id -eq 'HOLD1')
    Assert 'D6 position 1' ($j.queuePosition -eq 1)

    # no lease on QUEUED
    $throttleState = Get-Content -LiteralPath $sp2 -Raw | ConvertFrom-Json
    Assert 'D7 no lease recorded on QUEUED' (@($throttleState.leases).Count -eq 0) "leases=$(@($throttleState.leases).Count)"

    # ========================================================================
    Write-Host 'E. no duplicate ticket via CLI'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp2 -QueuePath $qp2 -Now $now -Enqueue -Ticket 'HOLD1' -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    $qs = Read-DispatchQueue -Path $qp2
    Assert 'E1 duplicate enqueue -> still exit 3 QUEUED' ($code -eq 3 -and $j.verdict -eq 'QUEUED')
    Assert 'E2 no duplicate in queue' (@($qs.Tickets).Count -eq 1)

    # ========================================================================
    Write-Host 'F. priority enqueue + position'
    $qp3 = New-QueuePath 'priq'
    $sp3 = New-StatePath 'pri'
    # enqueue two holds with priorities
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp3 -QueuePath $qp3 -Now $now -Enqueue -Ticket 'LOW' -Priority 1 -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp3 -QueuePath $qp3 -Now $now -Enqueue -Ticket 'HIGH' -Priority 10 -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp3 -QueuePath $qp3 -Now $now -QueueStatus -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'F1 QueueStatus exit 0' ($code -eq 0)
    Assert 'F2 depth 2' ($j.queueDepth -eq 2)
    Assert 'F3 high priority first' ($j.tickets[0].ticket -eq 'HIGH' -and $j.tickets[1].ticket -eq 'LOW') "first=$($j.tickets[0].ticket)"

    # ========================================================================
    Write-Host 'G. dequeue only on GO'
    $qp4 = New-QueuePath 'dq'
    $sp4 = New-StatePath 'dqstate'
    # seed a queued ticket
    $st4 = Read-DispatchQueue -Path $qp4
    # ensure file exists by writing empty then enqueue via HOLD
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp4 -QueuePath $qp4 -Now $now -Enqueue -Ticket 'Q1' -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    # dequeue while HOLD (CPU saturation) -> no mutation
    $before = (Get-Content -LiteralPath $qp4 -Raw)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp4 -QueuePath $qp4 -Now $now -Dequeue -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $after = (Get-Content -LiteralPath $qp4 -Raw)
    Assert 'G1 dequeue on HOLD -> exit 2' ($code -eq 2)
    Assert 'G2 no mutation on HOLD dequeue' ($before -eq $after)
    # dequeue when GO -> releases
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp4 -QueuePath $qp4 -Now $now -Dequeue -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'G3 dequeue on GO -> exit 0' ($code -eq 0)
    Assert 'G4 released Q1' (@($j.released) -contains 'Q1')
    $qs = Read-DispatchQueue -Path $qp4
    Assert 'G5 queue empty after dequeue' (@($qs.Tickets).Count -eq 0)

    # ========================================================================
    Write-Host 'H. CancelTicket safe removal'
    $qp5 = New-QueuePath 'cancelq'
    $sp5 = New-StatePath 'cancelstate'
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp5 -QueuePath $qp5 -Now $now -Enqueue -Ticket 'C1' -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp5 -QueuePath $qp5 -Now $now -Enqueue -Ticket 'C2' -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -QueuePath $qp5 -CancelTicket 'C1' -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'H1 CancelTicket exit 0' ($code -eq 0)
    Assert 'H2 removed 1' ($j.removed -eq 1)
    $qs = Read-DispatchQueue -Path $qp5
    Assert 'H3 C1 gone, C2 remains' (@($qs.Tickets).Count -eq 1 -and $qs.Tickets[0].id -eq 'C2')

    # ========================================================================
    Write-Host 'I. -NoRecord no writes'
    $qp6 = New-QueuePath 'norecordq'
    $sp6 = New-StatePath 'norecordstate'
    $beforeFiles = @(Get-ChildItem -LiteralPath $work -Recurse -Force).Count
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp6 -QueuePath $qp6 -Now $now -Enqueue -Ticket 'NR1' -NoRecord -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'I1 -NoRecord enqueue -> exit 3 QUEUED' ($code -eq 3 -and $j.verdict -eq 'QUEUED')
    Assert 'I2 -NoRecord writes no queue file' (-not (Test-Path -LiteralPath $qp6))
    Assert 'I3 -NoRecord writes no state file' (-not (Test-Path -LiteralPath $sp6))

    # ========================================================================
    Write-Host 'J. corrupt-state fail-closed'
    $qp7 = New-QueuePath 'corruptq'
    [System.IO.File]::WriteAllText($qp7, 'not-json')
    $sp7 = New-StatePath 'corruptstate'
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp7 -QueuePath $qp7 -Now $now -Enqueue -Ticket 'CR1' -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'J1 corrupt queue enqueue -> exit 3 QUEUED' ($code -eq 3 -and $j.verdict -eq 'QUEUED')
    $qs = Read-DispatchQueue -Path $qp7
    Assert 'J2 queue rewritten valid' ((-not $qs.Corrupt) -and @($qs.Tickets).Count -eq 1)

    # ========================================================================
    Write-Host 'K. restart resilience'
    $qp8 = New-QueuePath 'restartq'
    $sp8 = New-StatePath 'restartstate'
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp8 -QueuePath $qp8 -Now $now -Enqueue -Ticket 'R1' -Priority 7 -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    # read in a fresh process via a second invocation of QueueStatus
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -QueuePath $qp8 -QueueStatus -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'K1 restart: ticket survives' ($code -eq 0 -and $j.queueDepth -eq 1 -and $j.tickets[0].ticket -eq 'R1' -and $j.tickets[0].priority -eq 7)

    # ========================================================================
    Write-Host 'L. NextQueued alias'
    $qp9 = New-QueuePath 'aliasq'
    $sp9 = New-StatePath 'aliasstate'
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp9 -QueuePath $qp9 -Now $now -Enqueue -Ticket 'AL1' -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp9 -QueuePath $qp9 -Now $now -NextQueued -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'L1 -NextQueued releases ticket' ($code -eq 0 -and (@($j.released) -contains 'AL1'))

    # ========================================================================
    Write-Host 'M. MaxQueue enforcement'
    $qp10 = New-QueuePath 'maxq'
    $sp10 = New-StatePath 'maxstate'
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp10 -QueuePath $qp10 -Now $now -Enqueue -Ticket 'M1' -MaxQueue 1 -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $sp10 -QueuePath $qp10 -Now $now -Enqueue -Ticket 'M2' -MaxQueue 1 -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'M1 queue full -> exit 2 HOLD' ($code -eq 2 -and $j.verdict -eq 'HOLD')

    # ========================================================================
    Write-Host 'N. PS5.1 == PS7 byte-identical JSON'
    $otherHost = $null
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $c = Get-Command powershell -ErrorAction SilentlyContinue
        if ($c) { $otherHost = $c.Source }
    } else {
        $c = Get-Command pwsh -ErrorAction SilentlyContinue
        if ($c) { $otherHost = $c.Source }
    }
    if ($otherHost) {
        $qpN = New-QueuePath 'psq'
        $spN = New-StatePath 'psstate'
        $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $spN -QueuePath $qpN -Now $now -Enqueue -Ticket 'PS1' -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
        $baseArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$gate,'-TurboPolicyPath',$turboOff,'-QueuePath',$qpN,'-QueueStatus','-Now',$now,'-Json')
        function Invoke-Raw { param([string]$Exe,[string[]]$ArgList)
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $Exe
            $psi.Arguments = (($ArgList | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"','\"') + '"' } else { $_ } }) -join ' ')
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
            $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
            $psi.CreateNoWindow = $true
            $p = New-Object System.Diagnostics.Process
            $p.StartInfo = $psi
            [void]$p.Start()
            $stdout = $p.StandardOutput.ReadToEnd()
            $stderr = $p.StandardError.ReadToEnd()
            $p.WaitForExit()
            return [pscustomobject]@{ ExitCode = $p.ExitCode; Stdout = $stdout; Stderr = $stderr }
        }
        $r1 = Invoke-Raw -Exe $hostExe -ArgList $baseArgs
        $r2 = Invoke-Raw -Exe $otherHost -ArgList $baseArgs
        if ($PSVersionTable.PSEdition -eq 'Core') {
            # PS7-only policy (T400/#492): dispatch-gate requires PS7, so Windows PowerShell 5.1 must reject it.
            Assert 'N1 PS5.1 host rejects PS7-only gate (#Requires)' ($r2.ExitCode -ne 0 -and ($r2.Stdout + $r2.Stderr) -match 'requires|7\.0|version') "hostExit=$($r1.ExitCode) otherExit=$($r2.ExitCode) otherOut=$($r2.Stdout)"
        } else {
            Assert 'N1 PS editions byte-identical QueueStatus JSON' ($r1.ExitCode -eq $r2.ExitCode -and $r1.Stdout -eq $r2.Stdout -and $r1.Stdout.Length -gt 0) "hostExit=$($r1.ExitCode) otherExit=$($r2.ExitCode)"
        }
    } else {
        Write-Host '  SKIP  N1 other PowerShell edition (not installed)'
    }

    # ========================================================================
    Write-Host 'P. orchestrator-loop-level (T459 / #573): auto-enqueue + drain'
    $spP = New-StatePath 'loopstate'
    $qpP = New-QueuePath 'loopq'
    $readyIds = @('T10', 'T11', 'T12')
    $prioMap = @{ 'T10' = 5; 'T11' = 10; 'T12' = 1 }
    foreach ($rid in $readyIds) {
        $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $spP -QueuePath $qpP -Now $now -Enqueue -Ticket "$rid`:1" -ChildKind standard -Priority $prioMap[$rid] -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
        $code = $LASTEXITCODE
        $j = $out | ConvertFrom-Json
        Assert "P1 auto-enqueue $rid on HOLD -> QUEUED" ($code -eq 3 -and $j.verdict -eq 'QUEUED') "exit=$code verdict=$($j.verdict)"
    }
    $qs = Read-DispatchQueue -Path $qpP
    Assert 'P2 queue depth matches ready work (no silent drops)' (@($qs.Tickets).Count -eq $readyIds.Count) "depth=$(@($qs.Tickets).Count)"
    $queuedIds = @($qs.Tickets | ForEach-Object { [string]$_.id })
    $allQueued = $true
    foreach ($rid in $readyIds) { if ($queuedIds -notcontains "$rid`:1") { $allQueued = $false } }
    Assert 'P3 every ready task has a ticket (no silent drops)' $allQueued "ids=$($queuedIds -join ',')"
    # duplicate prevention under loop re-enqueue
    foreach ($rid in $readyIds) {
        $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $spP -QueuePath $qpP -Now $now -Enqueue -Ticket "$rid`:1" -ChildKind standard -Priority $prioMap[$rid] -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
        $code = $LASTEXITCODE
        $j = $out | ConvertFrom-Json
        Assert "P4 duplicate re-enqueue $rid stays QUEUED" ($code -eq 3 -and $j.verdict -eq 'QUEUED') "exit=$code verdict=$($j.verdict)"
    }
    $qs = Read-DispatchQueue -Path $qpP
    Assert 'P5 no duplicate tickets after re-enqueue' (@($qs.Tickets).Count -eq $readyIds.Count) "depth=$(@($qs.Tickets).Count)"

    # gate bypass prevention: dequeue under HOLD must not mutate/release
    $beforeP = (Get-Content -LiteralPath $qpP -Raw)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $spP -QueuePath $qpP -Now $now -Dequeue -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $afterP = (Get-Content -LiteralPath $qpP -Raw)
    $j = $out | ConvertFrom-Json
    Assert 'P6 dequeue under HOLD -> exit 2 (no bypass)' ($code -eq 2) "exit=$code"
    Assert 'P7 no queue mutation/release on HOLD dequeue' ($beforeP -eq $afterP) "mutated=$($beforeP -ne $afterP)"
    Assert 'P8 released empty on HOLD' (@($j.released).Count -eq 0) "released=$(@($j.released) -join ',')"

    # QueueStatus summary (HOLD): fields present
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $spP -QueuePath $qpP -Now $now -QueueStatus -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'P9 QueueStatus exit 0 on HOLD' ($code -eq 0)
    Assert 'P10 QueueStatus depth matches' ($j.queueDepth -eq $readyIds.Count) "depth=$($j.queueDepth)"
    Assert 'P11 QueueStatus tickets present' (@($j.tickets).Count -eq $readyIds.Count)
    Assert 'P12 QueueStatus releaseReady false on HOLD' ($j.releaseReady -eq $false)
    Assert 'P13 QueueStatus oldestAgeSec present' ($null -ne $j.oldestAgeSec)

    # auto-drain under GO preserves FIFO+priority order
    $drained = @()
    for ($i = 0; $i -lt $readyIds.Count; $i++) {
        $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $spP -QueuePath $qpP -Now $now -Dequeue -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
        $code = $LASTEXITCODE
        $j = $out | ConvertFrom-Json
        Assert "P14 drain #$($i+1) on GO -> exit 0" ($code -eq 0) "exit=$code"
        if (@($j.released).Count -gt 0) { $drained += [string]$j.released[0] }
    }
    $qs = Read-DispatchQueue -Path $qpP
    Assert 'P15 queue empty after drain' (@($qs.Tickets).Count -eq 0) "depth=$(@($qs.Tickets).Count)"
    $expectedDrain = @('T11:1', 'T10:1', 'T12:1')
    Assert 'P16 drain order = FIFO+priority' (($drained -join ',') -eq ($expectedDrain -join ',')) "drained=$($drained -join ',')"

    # QueueStatus releaseReady true on GO (seed one)
    $spQ = New-StatePath 'loopqstate2'
    $qpQ = New-QueuePath 'loopq2'
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $spQ -QueuePath $qpQ -Now $now -Enqueue -Ticket 'REL1:1' -Priority 3 -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $spQ -QueuePath $qpQ -Now $now -QueueStatus -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $j = $out | ConvertFrom-Json
    Assert 'P17 QueueStatus releaseReady true on GO' ($j.releaseReady -eq $true) "releaseReady=$($j.releaseReady)"

    # -Wait/-Dequeue combined drains without bypass
    $spW = New-StatePath 'loopwait'
    $qpW = New-QueuePath 'loopwaitq'
    $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 90 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $spW -QueuePath $qpW -Now $now -Enqueue -Ticket 'WAIT1:1' -Priority 2 -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $gate -TurboPolicyPath $turboOff -CpuPercent 10 -WaveThreads 10 -WaveProcs 1 -LogicalCpus 16 -StatePath $spW -QueuePath $qpW -Now $now -StaggerSec 0 -Wait -Dequeue -ModelDriftGuardPath "C:\__no_guard__.ps1" -Json 2>&1 | Out-String
    $code = $LASTEXITCODE
    $j = $out | ConvertFrom-Json
    Assert 'P18 -Wait/-Dequeue drains on GO' ($code -eq 0 -and (@($j.released) -contains 'WAIT1:1')) "exit=$code released=$(@($j.released) -join ',')"
    $qs = Read-DispatchQueue -Path $qpW
    Assert 'P19 queue empty after -Wait/-Dequeue' (@($qs.Tickets).Count -eq 0) "depth=$(@($qs.Tickets).Count)"

    # parse checks
    Write-Host 'O. parse checks'
    foreach ($f in @($gate, $throttle, $queueHelper, $PSCommandPath)) {
        $tokens = $null; $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tokens, [ref]$errors)
        Assert "O parses: $(Split-Path -Leaf $f)" (@($errors).Count -eq 0) ((@($errors) | ForEach-Object { $_.Message }) -join '; ')
    }
}
finally {
    $env:HARNESS_OWNER_STATE_PATH = $prevOwnerStatePath
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    $env:USERPROFILE = $prevUserProfile
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $pass, $fail)
if ($fail -gt 0) {
    Write-Host ("Failed: " + ($failures -join ', '))
    exit 1
}
exit 0
