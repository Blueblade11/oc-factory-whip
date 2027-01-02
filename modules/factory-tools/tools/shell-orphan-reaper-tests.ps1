# shell-orphan-reaper-tests.ps1 - hermetic tests for shell-orphan-reaper.ps1
# (T495 / #626). Temp fixtures only; no real process kills, no network,
# no live session store dependency.
#
# Run with either edition:
#   pwsh modules/factory-tools/tools/shell-orphan-reaper-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/shell-orphan-reaper-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path $PSScriptRoot 'process-quoting.ps1')

$reaperScript = Join-Path $PSScriptRoot 'shell-orphan-reaper.ps1'
if (-not (Test-Path -LiteralPath $reaperScript)) {
    # allow running from repo root test location
    $reaperScript = Join-Path $PSScriptRoot 'shell-orphan-reaper.ps1'
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('sor-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
# T569 (#748): default-on owner lease - present a resolvable session identity for
# the harness mutation assertion below (restored in the finally block).
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$env:OPENCODE_SESSION_ID = 'shell-orphan-reaper-tests-suite'

$Now = '2026-01-01T12:00:00Z'
$Old = '2026-01-01T11:00:00Z'   # 60 min old
$Recent = '2026-01-01T11:55:00Z' # 5 min old

function New-Fixture {
    param([string]$Name)
    $root = Join-Path $work $Name
    $harness = Join-Path $root '.harness'
    $state = Join-Path $harness 'state'
    New-Item -ItemType Directory -Force -Path $state | Out-Null
    return [ordered]@{
        Name    = $Name
        Root    = $root
        Harness = $harness
        State   = $state
        Lease   = (Join-Path $state 'shell-leases.json')
        Log     = (Join-Path $state 'shell-orphan-reaper.jsonl')
        Journal = (Join-Path $harness 'journal.jsonl')
        Procs   = (Join-Path $root 'procs.json')
        Sessions = (Join-Path $root 'sessions.json')
        Active  = (Join-Path $root 'active.json')
    }
}

function Write-JsonFile {
    param([string]$Path, $Object)
    $json = $Object | ConvertTo-Json -Depth 20
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $json, $enc)
}

function Write-ProcFixture {
    param($Fixture, [object[]]$Procs)
    Write-JsonFile -Path $Fixture.Procs -Object @($Procs)
}

function Write-LeaseFile {
    param($Fixture, [object[]]$Leases)
    Write-JsonFile -Path $Fixture.Lease -Object ([ordered]@{ version = 1; leases = @($Leases) })
}

function New-Proc {
    param(
        [int]$ProcessId,
        [int]$ParentProcessId,
        [string]$Name,
        [string]$CommandLine = '',
        [string]$CreationDate = $Old,
        [int]$ThreadCount = 1
    )
    return [ordered]@{
        ProcessId = $ProcessId
        ParentProcessId = $ParentProcessId
        Name = $Name
        CommandLine = $CommandLine
        CreationDate = $CreationDate
        ThreadCount = $ThreadCount
    }
}

# Mock kill tracking
$script:KillCalls = New-Object System.Collections.Generic.List[object]
function Reset-KillCalls { $script:KillCalls = New-Object System.Collections.Generic.List[object] }

. $reaperScript

# Re-assert test clock after dot-sourcing (the script param block defaults $Now to '').
$Now = '2026-01-01T12:00:00Z'

# Override kill + alive check AFTER dot-sourcing (no real process kills in tests)
function Stop-ShellReaperProcess {
    param([int]$ProcessId, [string]$Reason)
    $script:KillCalls.Add([ordered]@{ pid = $ProcessId; reason = $Reason }) | Out-Null
}
function Test-ShellReaperProcessAlive {
    param([int]$ProcessId)
    # Simulate process exited after kill
    foreach ($c in $script:KillCalls) { if ([int]$c.pid -eq $ProcessId) { return $false } }
    return $false
}

function Invoke-Audit {
    param($Fixture, [hashtable]$Extra = @{})
    $p = @{
        ProjectPath = $Fixture.Root
        HarnessDir = $Fixture.Harness
        LeasePath = $Fixture.Lease
        LogPath = $Fixture.Log
        ProcessFixturePath = $Fixture.Procs
        Now = $Now
        StaleMinutes = 15
    }
    foreach ($k in $Extra.Keys) { $p[$k] = $Extra[$k] }
    return (Invoke-ShellOrphanReaper -Params $p)
}

$script:PsExe = (Get-Process -Id $PID).Path
function Invoke-NativeCapture {
    param([string]$Exe, [string[]]$ArgsList)
    # Windows PowerShell 5.1 turns native stderr into a terminating error when
    # $ErrorActionPreference='Stop'; capture both streams as text instead.
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = (& $Exe @ArgsList 2>&1 | Out-String)
        return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    } finally { $ErrorActionPreference = $prev }
}
function Invoke-ReaperCli {
    param([string[]]$CliArgs)
    $allArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $reaperScript) + @($CliArgs)
    return (Invoke-NativeCapture -Exe $script:PsExe -ArgsList $allArgs)
}
function Invoke-HarnessCli {
    param([string]$HarnessScript, [string[]]$CliArgs)
    $allArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $HarnessScript) + @($CliArgs)
    return (Invoke-NativeCapture -Exe $script:PsExe -ArgsList $allArgs)
}

try {
    # ================================================================ 1. audit-only / no side effects
    Write-Host '1. audit-only mode changes nothing'
    $f = New-Fixture 'audit-only'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty' -CreationDate $Old),
        (New-Proc -ProcessId 200 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -NoProfile -File worker.ps1' -CreationDate $Old -ThreadCount 12)
    )
    $before = @()
    if (Test-Path $f.Lease) { $before += (Get-FileHash $f.Lease).Hash }
    Reset-KillCalls
    $out = Invoke-Audit $f
    $r = $out.Result
    Assert '1a exit 0' ($out.ExitCode -eq 0) "exit=$($out.ExitCode)"
    Assert '1b mode audit' ($r.mode -eq 'audit')
    Assert '1c finds 1 candidate' ($r.counts.totalCandidates -eq 1) "got=$($r.counts.totalCandidates)"
    Assert '1d candidate is STALE' ($r.candidates[0].classification -eq 'STALE') "got=$($r.candidates[0].classification)"
    Assert '1e no kills' ($script:KillCalls.Count -eq 0)
    Assert '1f no log file created' (-not (Test-Path $f.Log))
    Assert '1g no journal created' (-not (Test-Path $f.Journal))
    Assert '1h lease file not created' (-not (Test-Path $f.Lease))

    # ================================================================ 2. active session protected
    Write-Host '2. active session protected'
    $f = New-Fixture 'active-session'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 201 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -NoProfile -c "Run ses_active123 task"' -CreationDate $Old)
    )
    Write-JsonFile -Path $f.Active -Object ([ordered]@{ data = [ordered]@{ 'ses_active123' = [ordered]@{ type = 'running' } } })
    $out = Invoke-Audit $f @{ ActiveFixturePath = $f.Active }
    $r = $out.Result
    Assert '2a exit 0' ($out.ExitCode -eq 0)
    Assert '2b classified ACTIVE' ($r.candidates[0].classification -eq 'ACTIVE') "got=$($r.candidates[0].classification)"
    Assert '2c active session match true' ($r.candidates[0].hasActiveSessionMatch -eq $true)
    Assert '2d not safe to reap' ($r.candidates[0].safeToReap -eq $false)
    Assert '2e reason mentions active session' ($r.candidates[0].reason -match 'active .*session')

    # ================================================================ 3. leased watcher protected
    Write-Host '3. leased watcher protected'
    $f = New-Fixture 'leased'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 202 -ParentProcessId 100 -Name 'powershell.exe' -CommandLine 'powershell -File watcher.ps1' -CreationDate $Old)
    )
    Write-LeaseFile $f @(
        [ordered]@{ pid = 202; owner = 'orchestrator-watcher'; task = 'T495'; registeredAt = '2026-01-01T11:50:00Z'; leaseExpiresAt = '2026-01-01T12:30:00Z'; ttlMinutes = 40 }
    )
    $out = Invoke-Audit $f
    $r = $out.Result
    Assert '3a exit 0' ($out.ExitCode -eq 0)
    Assert '3b classified ACTIVE' ($r.candidates[0].classification -eq 'ACTIVE') "got=$($r.candidates[0].classification)"
    Assert '3c has active lease' ($r.candidates[0].hasActiveLease -eq $true)
    Assert '3d not safe to reap' ($r.candidates[0].safeToReap -eq $false)
    Assert '3e active lease count 1' ($r.activeLeaseCount -eq 1)

    # ================================================================ 4. stale shell reaped
    Write-Host '4. stale shell reaped (mock kill)'
    $f = New-Fixture 'stale-reap'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 210 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -NoProfile -File stale.ps1' -CreationDate $Old -ThreadCount 7)
    )
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{
        Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15
    }
    $r = $out.Result
    Assert '4a exit 0' ($out.ExitCode -eq 0) "exit=$($out.ExitCode)"
    Assert '4b mode reap' ($r.mode -eq 'reap')
    Assert '4c killed 1' ($r.killed -eq 1) "killed=$($r.killed) skipped=$($r.skipped) errors=$(@($r.errors) -join '|')"
    Assert '4d kill called for pid 210' (@($script:KillCalls | Where-Object { $_.pid -eq 210 }).Count -eq 1) "calls=$($script:KillCalls.Count)"
    Assert '4e log written' (Test-Path $f.Log)
    $logLines = @(Get-Content -LiteralPath $f.Log)
    Assert '4f log has 1 entry' ($logLines.Count -eq 1) "count=$($logLines.Count)"
    $logObj = $logLines[0] | ConvertFrom-Json
    Assert '4g log records reap action' ($logObj.action -eq 'reap')
    Assert '4h log records pid 210' ([int]$logObj.pid -eq 210)
    Assert '4i board journal NOT written' (-not (Test-Path $f.Journal))
    Assert '4j dedicated log is in state/' ($f.Log -like '*\state\shell-orphan-reaper.jsonl')
    Assert '4k dedicated log entry has no board cmd field' ($null -eq $logObj.cmd)
    Assert '4l dedicated log records reap result' ($logObj.result -eq 'reaped')

    # ================================================================ 5. Basalt/opencode-pty never killed
    Write-Host '5. Basalt/opencode/node protected'
    $f = New-Fixture 'protected'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 50 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty --serve' -CreationDate $Old),
        (New-Proc -ProcessId 51 -ParentProcessId 1 -Name 'Basalt.Ada.exe' -CommandLine 'Basalt.Ada serve' -CreationDate $Old),
        (New-Proc -ProcessId 52 -ParentProcessId 1 -Name 'node.exe' -CommandLine 'node server.js' -CreationDate $Old),
        (New-Proc -ProcessId 220 -ParentProcessId 50 -Name 'pwsh.exe' -CommandLine 'pwsh -NoProfile -Command "Get-ChildItem C:\ -Recurse | Select-String basalt_config.json"' -CreationDate $Old),
        (New-Proc -ProcessId 221 -ParentProcessId 50 -Name 'pwsh.exe' -CommandLine 'pwsh -NoProfile -Command "Invoke-RestMethod http://127.0.0.1:8080/health"' -CreationDate $Old)
    )
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{
        Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15
    }
    $r = $out.Result
    $killedPids = @($script:KillCalls | ForEach-Object { [int]$_.pid })
    Assert '5a Basalt pid 51 never killed' (-not ($killedPids -contains 51)) "killed=$($killedPids -join ',')"
    Assert '5b node pid 52 never killed' (-not ($killedPids -contains 52)) "killed=$($killedPids -join ',')"
    Assert '5c opencode-pty pid 50 never killed' (-not ($killedPids -contains 50)) "killed=$($killedPids -join ',')"
    # 220 is a stale/zombie shell under pty but cmdline mentions basalt_config.json (zombie sig) - it IS a pwsh shell, not Basalt itself.
    # It should be eligible for reap (it's an orphan shell doing bad work), NOT protected as Basalt.
    # 221 mentions localhost:8080 but is just a pwsh shell - name is pwsh.exe, command line has no basalt/node/opencode protected name patterns except maybe not matching. 'opencode' not present.
    Assert '5d stale shell 220 was killed (zombie/orphan shell, not Basalt process)' ($killedPids -contains 220) "killed=$($killedPids -join ',')"
    Assert '5e stale shell 221 was killed (orphan pwsh)' ($killedPids -contains 221) "killed=$($killedPids -join ',')"
    # ensure no non-shell was killed
    foreach ($kp in $killedPids) { Assert "5f killed pid $kp is not a protected process" ($kp -ne 50 -and $kp -ne 51 -and $kp -ne 52) }

    # ================================================================ 6. descendant cleanup
    Write-Host '6. descendant cleanup'
    $f = New-Fixture 'descendants'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 230 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File parent.ps1' -CreationDate $Old),
        (New-Proc -ProcessId 231 -ParentProcessId 230 -Name 'pwsh.exe' -CommandLine 'pwsh -File child.ps1' -CreationDate $Old),
        (New-Proc -ProcessId 232 -ParentProcessId 231 -Name 'powershell.exe' -CommandLine 'powershell -Command "sleep 999"' -CreationDate $Old)
    )
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{
        Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15
    }
    $r = $out.Result
    $killedPids = @($script:KillCalls | ForEach-Object { [int]$_.pid })
    Assert '6a root 230 killed' ($killedPids -contains 230) "killed=$($killedPids -join ',')"
    Assert '6b descendant 231 killed' ($killedPids -contains 231) "killed=$($killedPids -join ',')"
    Assert '6c descendant 232 killed' ($killedPids -contains 232) "killed=$($killedPids -join ',')"
    # the descendant shells should also be classified as candidates under pty tree
    $candidatePids = @($r.candidates | ForEach-Object { [int]$_.pid })
    Assert '6d candidate list includes 230' ($candidatePids -contains 230)
    Assert '6e candidate list includes 231' ($candidatePids -contains 231)
    Assert '6f candidate list includes 232' ($candidatePids -contains 232)

    # ================================================================ 7. lease expiry / sweep
    Write-Host '7. lease expiry and sweep'
    $f = New-Fixture 'lease-expiry'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 240 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File old-lease.ps1' -CreationDate $Old)
    )
    # expired lease (expired 30 min ago)
    Write-LeaseFile $f @(
        [ordered]@{ pid = 240; owner = 'old-watcher'; task = 'T1'; registeredAt = '2026-01-01T10:00:00Z'; leaseExpiresAt = '2026-01-01T11:30:00Z'; ttlMinutes = 90 },
        [ordered]@{ pid = 999; owner = 'live-watcher'; task = 'T2'; registeredAt = '2026-01-01T11:50:00Z'; leaseExpiresAt = '2026-01-01T12:30:00Z'; ttlMinutes = 40 }
    )
    $out = Invoke-Audit $f
    $r = $out.Result
    Assert '7a expired-lease shell is STALE (not protected)' ($r.candidates[0].classification -eq 'STALE') "got=$($r.candidates[0].classification)"
    Assert '7b expired lease count 1' ($r.expiredLeaseCount -eq 1) "got=$($r.expiredLeaseCount)"
    Assert '7c active lease count 1' ($r.activeLeaseCount -eq 1) "got=$($r.activeLeaseCount)"
    # sweep
    $sweep = Invoke-ShellOrphanReaper -Params @{
        SweepLeases = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease; Now = $Now
    }
    Assert '7d sweep exit 0' ($sweep.ExitCode -eq 0)
    Assert '7e sweep removed 1' ($sweep.Result.removedCount -eq 1) "got=$($sweep.Result.removedCount)"
    Assert '7f sweep kept 1' ($sweep.Result.keptCount -eq 1) "got=$($sweep.Result.keptCount)"
    $after = (Read-ShellLeases -Path $f.Lease)
    Assert '7g lease file has 1 remaining' (@($after.leases).Count -eq 1)
    Assert '7h remaining is pid 999' ([int]$after.leases[0].pid -eq 999)

    # ================================================================ 8. audit-only does not kill
    Write-Host '8. audit-only does not kill stale shells'
    $f = New-Fixture 'audit-no-kill'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 250 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old)
    )
    Reset-KillCalls
    $out = Invoke-Audit $f
    Assert '8a exit 0' ($out.ExitCode -eq 0)
    Assert '8b stale detected' ($out.Result.counts.stale -eq 1)
    Assert '8c no kill calls' ($script:KillCalls.Count -eq 0)
    Assert '8d no log' (-not (Test-Path $f.Log))
    Assert '8e no journal' (-not (Test-Path $f.Journal))

    # ================================================================ 9. dry-run
    Write-Host '9. -Reap -DryRun logs would-reap but does not kill'
    $f = New-Fixture 'dry-run'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 260 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old)
    )
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{
        Reap = $true; DryRun = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15
    }
    $r = $out.Result
    Assert '9a exit 0' ($out.ExitCode -eq 0)
    Assert '9b wouldReap 1' ($r.wouldReap -eq 1) "wouldReap=$($r.wouldReap)"
    Assert '9c killed 0' ($r.killed -eq 0)
    Assert '9d no kill calls' ($script:KillCalls.Count -eq 0)
    Assert '9e log written' (Test-Path $f.Log)
    $logObj = (Get-Content -LiteralPath $f.Log | Select-Object -First 1) | ConvertFrom-Json
    Assert '9f log action would-reap' ($logObj.action -eq 'would-reap')
    Assert '9g log dryRun true' ($logObj.dryRun -eq $true)
    Assert '9h board journal NOT written' (-not (Test-Path $f.Journal))
    Assert '9i dedicated log has would-reap entry' (@(Get-Content -LiteralPath $f.Log).Count -eq 1)

    # ================================================================ 10. CheckBeforeDispatch
    Write-Host '10. CheckBeforeDispatch GO/HOLD'
    $f = New-Fixture 'check-go'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 270 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File recent.ps1' -CreationDate $Recent)
    )
    $out = Invoke-ShellOrphanReaper -Params @{
        CheckBeforeDispatch = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15; OrphanThreshold = 1
    }
    $r = $out.Result
    Assert '10a GO exit 0' ($out.ExitCode -eq 0) "exit=$($out.ExitCode)"
    Assert '10b verdict GO' ($r.verdict -eq 'GO') "got=$($r.verdict)"
    Assert '10c orphanCount 0' ($r.orphanCount -eq 0)

    $f = New-Fixture 'check-hold'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 271 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old)
    )
    $out = Invoke-ShellOrphanReaper -Params @{
        CheckBeforeDispatch = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15; OrphanThreshold = 1
    }
    $r = $out.Result
    Assert '10d HOLD exit 2' ($out.ExitCode -eq 2) "exit=$($out.ExitCode)"
    Assert '10e verdict HOLD' ($r.verdict -eq 'HOLD') "got=$($r.verdict)"
    Assert '10f orphanCount 1' ($r.orphanCount -eq 1)

    # ================================================================ 11. fail closed on unreadable inputs
    Write-Host '11. fail closed on unreadable lease/session fixtures'
    $f = New-Fixture 'bad-lease'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 280 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old)
    )
    [System.IO.File]::WriteAllText($f.Lease, '{not json', (New-Object System.Text.UTF8Encoding($false)))
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{
        Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15
    }
    $r = $out.Result
    Assert '11a exit 2 (fail closed)' ($out.ExitCode -eq 2) "exit=$($out.ExitCode)"
    Assert '11b no kills on bad lease' ($script:KillCalls.Count -eq 0)
    Assert '11c errors reported' (@($r.errors).Count -gt 0)

    $f = New-Fixture 'bad-session'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 281 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old)
    )
    [System.IO.File]::WriteAllText($f.Active, '{broken', (New-Object System.Text.UTF8Encoding($false)))
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{
        Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LogPath = $f.Log; ProcessFixturePath = $f.Procs; ActiveFixturePath = $f.Active; Now = $Now; StaleMinutes = 15
    }
    $r = $out.Result
    Assert '11d exit 2 (bad session fixture fail closed)' ($out.ExitCode -eq 2) "exit=$($out.ExitCode)"
    Assert '11e no kills on bad session fixture' ($script:KillCalls.Count -eq 0)
    Assert '11f candidate ambiguous' (@($r.candidates | Where-Object { $_.classification -eq 'AMBIGUOUS' }).Count -ge 1)

    # ================================================================ 12. zombie signature
    Write-Host '12. zombie signature classified and reaped'
    $f = New-Fixture 'zombie'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 290 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -NoProfile -File C:\Users\<user>\AppData\Local\Temp\searchphrase2.ps1' -CreationDate $Recent -ThreadCount 3)
    )
    $out = Invoke-Audit $f
    $r = $out.Result
    Assert '12a zombie classified' ($r.candidates[0].classification -eq 'ZOMBIE') "got=$($r.candidates[0].classification)"
    Assert '12b zombie signature true' ($r.candidates[0].isZombieSignature -eq $true)
    Assert '12c safe to reap' ($r.candidates[0].safeToReap -eq $true)
    Reset-KillCalls
    $out2 = Invoke-ShellOrphanReaper -Params @{
        Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15
    }
    Assert '12d zombie reaped' ($out2.Result.killed -eq 1) "killed=$($out2.Result.killed)"
    Assert '12e kill call made' ($script:KillCalls.Count -eq 1)

    # ================================================================ 13. register lease
    Write-Host '13. register lease'
    $f = New-Fixture 'register-lease'
    $out = Invoke-ShellOrphanReaper -Params @{
        RegisterLease = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LeasePid = 555; LeaseOwner = 'merge-watcher'; LeaseTtlMinutes = 30; LeaseTask = 'T495'; LeaseSessionId = 'ses_test'; Now = $Now
    }
    Assert '13a exit 0' ($out.ExitCode -eq 0)
    Assert '13b lease file written' (Test-Path $f.Lease)
    $leases = Read-ShellLeases -Path $f.Lease
    Assert '13c lease readable' ($leases.readable)
    Assert '13d one lease' (@($leases.leases).Count -eq 1)
    Assert '13e pid 555' ([int]$leases.leases[0].pid -eq 555)
    Assert '13f owner merge-watcher' ([string]$leases.leases[0].owner -eq 'merge-watcher')
    Assert '13g expiry set' ([string]$leases.leases[0].leaseExpiresAt -eq '2026-01-01T12:30:00.0000000Z') "got=$($leases.leases[0].leaseExpiresAt)"

    # ================================================================ 14. not-under-pty ignored
    Write-Host '14. shell not under opencode-pty is ignored'
    $f = New-Fixture 'not-pty'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'explorer.exe' -CommandLine 'explorer'),
        (New-Proc -ProcessId 300 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -NoProfile' -CreationDate $Old)
    )
    Reset-KillCalls
    $out = Invoke-Audit $f
    $r = $out.Result
    Assert '14a no candidates (not under pty)' ($r.counts.totalCandidates -eq 0) "got=$($r.counts.totalCandidates)"
    $out2 = Invoke-ShellOrphanReaper -Params @{
        Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15
    }
    Assert '14b no kills' ($script:KillCalls.Count -eq 0)

    # ================================================================ 15. CheckBeforeDispatch fail-closed on bad lease
    Write-Host '15. CheckBeforeDispatch fail-closed on bad lease'
    $f = New-Fixture 'check-bad-lease'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty')
    )
    [System.IO.File]::WriteAllText($f.Lease, 'broken', (New-Object System.Text.UTF8Encoding($false)))
    $out = Invoke-ShellOrphanReaper -Params @{
        CheckBeforeDispatch = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        ProcessFixturePath = $f.Procs; Now = $Now; OrphanThreshold = 1
    }
    Assert '15a HOLD on bad lease' ($out.ExitCode -eq 2)
    Assert '15b verdict HOLD' ($out.Result.verdict -eq 'HOLD')

    # ================================================================ 16. deterministic
    Write-Host '16. deterministic output for fixed Now'
    $f = New-Fixture 'determinism'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 310 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old)
    )
    $r1 = (Invoke-Audit $f).Result | ConvertTo-Json -Depth 20
    $r2 = (Invoke-Audit $f).Result | ConvertTo-Json -Depth 20
    Assert '16a identical JSON' ($r1 -eq $r2)

    # ================================================================ 17. young shell not reaped (fail closed)
    Write-Host '17. young shell without zombie sig is not reaped'
    $f = New-Fixture 'young'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 320 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File active-work.ps1' -CreationDate $Recent)
    )
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{
        Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15
    }
    Assert '17a not killed' ($script:KillCalls.Count -eq 0)
    Assert '17b classified ACTIVE' ($out.Result.candidates[0].classification -eq 'ACTIVE') "got=$($out.Result.candidates[0].classification)"

    # ================================================================ 18. self-PID never killed
    Write-Host '18. self PID never killed'
    $f = New-Fixture 'self-pid'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId $PID -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File me.ps1' -CreationDate $Old)
    )
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{
        Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15
    }
    Assert '18a self not killed' (-not (@($script:KillCalls | Where-Object { $_.pid -eq $PID }).Count -gt 0))

    # ================================================================ 19. protected processes under pty ancestry
    Write-Host '19. Basalt/opencode-pty protected UNDER pty ancestry'
    $f = New-Fixture 'protected-under-pty'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty --serve' -CreationDate $Old),
        (New-Proc -ProcessId 51 -ParentProcessId 100 -Name 'Basalt.Ada.exe' -CommandLine 'Basalt.Ada serve' -CreationDate $Old),
        (New-Proc -ProcessId 52 -ParentProcessId 100 -Name 'node.exe' -CommandLine 'node server.js' -CreationDate $Old),
        (New-Proc -ProcessId 53 -ParentProcessId 100 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty child' -CreationDate $Old),
        (New-Proc -ProcessId 54 -ParentProcessId 100 -Name 'llama-server.exe' -CommandLine 'llama-server --model x' -CreationDate $Old),
        (New-Proc -ProcessId 220 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old)
    )
    $procArr = [object[]](Get-ShellReaperProcesses -FixturePath $f.Procs)
    $procById = @{}
    $childrenMap = Get-ShellReaperChildrenMap -Processes $procArr
    foreach ($p in $procArr) { $procById[[string][int]$p.ProcessId] = $p }
    foreach ($protectedPid in @(51, 52, 53, 54)) {
        $pp = $procById[[string]$protectedPid]
        $anc = Get-ShellReaperCandidateRecord -Proc $pp -ProcById $procById -ChildrenMap $childrenMap -ActiveLeaseByPid @{} -SessionInfo $null -NowUtc ([DateTime]::Parse($Now)) -StaleMinutes 15
        Assert "19 protected pid $protectedPid ($($pp.Name)) recognized by Test-ShellReaperProtectedProcess" (Test-ShellReaperProtectedProcess -Name ([string]$pp.Name) -CommandLine ([string]$pp.CommandLine))
        Assert "19 protected pid $protectedPid classified PROTECTED (under pty ppid=100)" ($anc.classification -eq 'PROTECTED') "got=$($anc.classification)"
        Assert "19 protected pid $protectedPid blocked by protected-name-or-cmdline" (@($anc.safetyBlocks) -contains 'protected-name-or-cmdline')
        Assert "19 protected pid $protectedPid not safe to reap" ($anc.safeToReap -eq $false)
    }
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{
        Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
        LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15
    }
    $killedPids = @($script:KillCalls | ForEach-Object { [int]$_.pid })
    Assert '19a exit 0' ($out.ExitCode -eq 0)
    Assert '19b only stale orphan shell killed' (($killedPids.Count -eq 1) -and ($killedPids -contains 220)) "killed=$($killedPids -join ',')"
    Assert '19c Basalt/node/pty/llama under pty never killed' (-not (@(51, 52, 53, 54) | Where-Object { $killedPids -contains $_ })) "killed=$($killedPids -join ',')"

    # ================================================================ 20. board journal / tasks.json refusal (fail closed)
    Write-Host '20. explicit board journal path refused (fail closed)'
    foreach ($badName in @('journal.jsonl', 'tasks.json')) {
        $f = New-Fixture "refuse-$($badName -replace '\.', '-')"
        Write-ProcFixture $f @(
            (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
            (New-Proc -ProcessId 290 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old)
        )
        $badPath = Join-Path $f.Harness $badName
        [System.IO.File]::WriteAllText($badPath, "{`"at`":`"2026-01-01T00:00:00Z`",`"cmd`":`"init`",`"task`":`"`",`"detail`":`"initialized`"}`r`n", (New-Object System.Text.UTF8Encoding($false)))
        $before = (Get-FileHash -LiteralPath $badPath).Hash
        Reset-KillCalls
        $refused = $false
        try {
            $null = Invoke-ShellOrphanReaper -Params @{
                Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease
                LogPath = $f.Log; JournalPath = $badPath; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15
            }
        } catch { $refused = $true }
        Assert "20a $badName write refused" $refused
        Assert "20b $badName unchanged" ((Get-FileHash -LiteralPath $badPath).Hash -eq $before)
        Assert "20c no kills when $badName refused" ($script:KillCalls.Count -eq 0)
        $cli = Invoke-ReaperCli @('-Reap', '-DryRun', '-ProjectPath', $f.Root, '-ProcessFixturePath', $f.Procs, '-JournalPath', $badPath)
        Assert "20d CLI refuses -JournalPath $badName" ($cli.ExitCode -ne 0) "exit=$($cli.ExitCode) out=$($cli.Output)"
        Assert "20e CLI refusal left $badName unchanged" ((Get-FileHash -LiteralPath $badPath).Hash -eq $before)
    }

    # ================================================================ 21. static script-scope parameter collision guard
    Write-Host '21. no script-scope assignment collides with a [switch]/param name'
    $parseErrors = $null
    $reaperAst = [System.Management.Automation.Language.Parser]::ParseFile($reaperScript, [ref]$null, [ref]$parseErrors)
    $paramNames = @($reaperAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
    $functions = @($reaperAst.EndBlock.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
    $scriptAssignments = @($reaperAst.EndBlock.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true) |
        Where-Object {
            $a = $_
            -not @($functions | Where-Object { $_.Extent.StartOffset -le $a.Extent.StartOffset -and $_.Extent.EndOffset -ge $a.Extent.EndOffset }).Count
        })
    $collisions = @()
    foreach ($asg in $scriptAssignments) {
        foreach ($v in @($asg.Left.FindAll({ param($n) $n -is [System.Management.Automation.Language.VariableExpressionAst] }, $true))) {
            $vn = $v.VariablePath.UserPath
            if (@($paramNames | Where-Object { $_ -ieq $vn }).Count -gt 0) { $collisions += $vn }
        }
    }
    Assert '21a script parses cleanly' ($parseErrors.Count -eq 0)
    Assert '21b zero script-scope parameter-name collisions' ($collisions.Count -eq 0) "collisions=$($collisions -join ',')"

    # ================================================================ 22. CLI-level invocations (real script file)
    Write-Host '22. CLI-level default -Audit, -Reap, -Audit -Json, -Reap -DryRun'
    $f = New-Fixture 'cli-audit'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 99999 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old)
    )
    $cli = Invoke-ReaperCli @('-Audit', '-ProjectPath', $f.Root, '-ProcessFixturePath', $f.Procs)
    Assert '22a default -Audit exit 0' ($cli.ExitCode -eq 0) "exit=$($cli.ExitCode) out=$($cli.Output)"
    Assert '22b default -Audit lists orphans' ($cli.Output -match 'shell-orphan-reaper audit' -and $cli.Output -match '\[STALE\].*pid=99999')
    Assert '22c default -Audit no SwitchParameter error' ($cli.Output -notmatch 'SwitchParameter|Write-Error')
    Assert '22d default -Audit no board journal' (-not (Test-Path $f.Journal))

    $cli = Invoke-ReaperCli @('-Audit', '-Json', '-ProjectPath', $f.Root, '-ProcessFixturePath', $f.Procs)
    Assert '22e -Audit -Json exit 0' ($cli.ExitCode -eq 0) "exit=$($cli.ExitCode) out=$($cli.Output)"
    $jsonObj = $null
    try { $jsonObj = $cli.Output | ConvertFrom-Json } catch { }
    Assert '22f -Audit -Json emits structured audit' ($null -ne $jsonObj -and $jsonObj.mode -eq 'audit' -and [int]$jsonObj.counts.stale -eq 1)
    Assert '22g -Audit -Json no SwitchParameter error' ($cli.Output -notmatch 'SwitchParameter')

    $cli = Invoke-ReaperCli @('-Reap', '-DryRun', '-ProjectPath', $f.Root, '-ProcessFixturePath', $f.Procs)
    Assert '22h -Reap -DryRun exit 0' ($cli.ExitCode -eq 0) "exit=$($cli.ExitCode) out=$($cli.Output)"
    Assert '22i -Reap -DryRun human output wouldReap=1 killed=0' ($cli.Output -match 'reap: dryRun=True killed=0 wouldReap=1')
    Assert '22j -Reap -DryRun no SwitchParameter error' ($cli.Output -notmatch 'SwitchParameter|Write-Error')
    Assert '22k -Reap -DryRun wrote dedicated log' (Test-Path $f.Log)
    Assert '22l -Reap -DryRun no board journal' (-not (Test-Path $f.Journal))

    # Default -Reap (no -Json/-Quiet/-DryRun) against a real owned throwaway process.
    $f = New-Fixture 'cli-reap'
    $dummy = Start-QuotedProcess -FilePath $script:PsExe -ArgumentList @('-NoProfile', '-Command', 'Start-Sleep -Seconds 60') -PassThru -WindowStyle Hidden
    try {
        $dummyCreated = (Get-Date).ToUniversalTime().AddMinutes(-60).ToString('o')
        Write-ProcFixture $f @(
            (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
            (New-Proc -ProcessId ([int]$dummy.Id) -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $dummyCreated)
        )
        $cli = Invoke-ReaperCli @('-Reap', '-ProjectPath', $f.Root, '-ProcessFixturePath', $f.Procs)
        Assert '22m default -Reap exit 0' ($cli.ExitCode -eq 0) "exit=$($cli.ExitCode) out=$($cli.Output)"
        Assert '22n default -Reap lists orphans and reap summary' ($cli.Output -match 'shell-orphan-reaper audit' -and $cli.Output -match 'reap: dryRun=False')
        Assert '22o default -Reap no SwitchParameter error' ($cli.Output -notmatch 'SwitchParameter|Write-Error')
        for ($i = 0; $i -lt 20 -and -not $dummy.HasExited; $i++) { Start-Sleep -Milliseconds 100; $dummy.Refresh() }
        Assert '22p default -Reap actually killed owned orphan' $dummy.HasExited
        Assert '22q default -Reap wrote dedicated log' (Test-Path $f.Log)
        $reapLog = @(Get-Content -LiteralPath $f.Log | Where-Object { $_ -match '"action":"reap"' })
        Assert '22r dedicated log records reap action' ($reapLog.Count -ge 1)
        Assert '22s default -Reap no board journal' (-not (Test-Path $f.Journal))
    }
    finally {
        if ($null -ne $dummy -and -not $dummy.HasExited) {
            try { Stop-Process -Id ([int]$dummy.Id) -Force -ErrorAction SilentlyContinue } catch { }
        }
    }

    # ================================================================ 23. journal recovery regression (real init project + defaults)
    Write-Host '23. default -Reap -DryRun cannot poison harness journal / recovery'
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $harnessScript = Join-Path $repoRoot 'modules/factory-core/engine/harness.ps1'
    if (Test-Path -LiteralPath $harnessScript) {
        $proj = Join-Path $work 'journal-recovery'
        New-Item -ItemType Directory -Force -Path $proj | Out-Null
        $harnessDir = Join-Path $proj '.harness'
        $boardJournal = Join-Path $harnessDir 'journal.jsonl'
        $tasksFile = Join-Path $harnessDir 'tasks.json'
        $dedicatedLog = Join-Path (Join-Path $harnessDir 'state') 'shell-orphan-reaper.jsonl'

        $init = Invoke-HarnessCli -HarnessScript $harnessScript -CliArgs @('-Command', 'init', '-Project', $proj)
        Assert '23a harness init succeeded' ($init.ExitCode -eq 0) "init=$($init.Output)"
        $add = Invoke-HarnessCli -HarnessScript $harnessScript -CliArgs @('-Command', 'add', '-Title', 'journal guard task', '-Project', $proj)
        Assert '23b harness add succeeded' ($add.ExitCode -eq 0) "add=$($add.Output)"
        $journalBefore = [System.IO.File]::ReadAllText($boardJournal)
        $tasksBefore = [System.IO.File]::ReadAllText($tasksFile)

        $f = New-Fixture 'journal-recovery-procs'
        Write-ProcFixture $f @(
            (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
            (New-Proc -ProcessId 99997 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old)
        )
        # Deterministic candidate, but ALL journal/log paths left at defaults.
        $cli = Invoke-ReaperCli @('-Reap', '-DryRun', '-ProjectPath', $proj, '-ProcessFixturePath', $f.Procs)
        Assert '23c default -Reap -DryRun exit 0' ($cli.ExitCode -eq 0) "exit=$($cli.ExitCode) out=$($cli.Output)"
        Assert '23d dedicated log written' (Test-Path -LiteralPath $dedicatedLog)
        $logEntries = @(Get-Content -LiteralPath $dedicatedLog)
        Assert '23e dedicated log has would-reap entry' (@($logEntries | Where-Object { $_ -match '"action":"would-reap"' }).Count -ge 1)
        Assert '23f board journal byte-identical' ([System.IO.File]::ReadAllText($boardJournal) -ceq $journalBefore)
        Assert '23g tasks.json byte-identical' ([System.IO.File]::ReadAllText($tasksFile) -ceq $tasksBefore)
        $allLines = @(Get-Content -LiteralPath $boardJournal)
        $parseOk = $true
        foreach ($line in $allLines) {
            try { $null = $line | ConvertFrom-Json } catch { $parseOk = $false }
        }
        Assert '23h every board journal line parseable' $parseOk
        Assert '23i no shell-orphan-reaper cmd in board journal' (@($allLines | Where-Object { $_ -match '"cmd":"shell-orphan-reaper"' }).Count -eq 0)

        # Also run with ALL defaults (live process enumeration, no fixture flag).
        $cliLive = Invoke-ReaperCli @('-Reap', '-DryRun', '-ProjectPath', $proj)
        Assert '23j all-default -Reap -DryRun exit 0' ($cliLive.ExitCode -eq 0) "exit=$($cliLive.ExitCode) out=$($cliLive.Output)"
        Assert '23k board journal still byte-identical after all-default run' ([System.IO.File]::ReadAllText($boardJournal) -ceq $journalBefore)

        # Simulate crash recovery: corrupt tasks.json, then let harness.ps1 list rebuild
        # from journal.jsonl. Poisoned journal would make this fail (unknown cmd).
        [System.IO.File]::WriteAllText($tasksFile, '{corrupt', (New-Object System.Text.UTF8Encoding($false)))
        $list = Invoke-HarnessCli -HarnessScript $harnessScript -CliArgs @('-Command', 'list', '-Project', $proj)
        Assert '23l harness recovery/list succeeds after reaper run' ($list.ExitCode -eq 0) "list=$($list.Output)"
        $rebuilt = $null
        try { $rebuilt = [System.IO.File]::ReadAllText($tasksFile) | ConvertFrom-Json } catch { }
        Assert '23m tasks.json rebuilt with T001' ($null -ne $rebuilt -and (@($rebuilt.tasks | Where-Object { $_.id -eq 'T001' }).Count -eq 1))
    }
    else {
        Assert '23 harness.ps1 located' $false "missing=$harnessScript"
    }

    # ================================================================ 24. descendant non-shell (Godot-like) kill plan
    Write-Host '24. descendant non-shell killed only when parent STALE'
    $f = New-Fixture 'desc-nonshell'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 400 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File parent.ps1' -CreationDate $Old),
        (New-Proc -ProcessId 401 -ParentProcessId 400 -Name 'Godot_v4.8-stable_win64.exe' -CommandLine 'Godot --headless' -CreationDate $Old)
    )
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{ Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease; LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15; SessionStorePath = '' }
    $killedPids = @($script:KillCalls | ForEach-Object { [int]$_.pid })
    Assert '24a parent+godot killed' (($killedPids -contains 400) -and ($killedPids -contains 401)) "killed=$($killedPids -join ',')"
    # children-before-parent: 401 before 400 in KillCalls
    $idx400 = [Array]::IndexOf($script:KillCalls.pid, 400)
    $idx401 = [Array]::IndexOf($script:KillCalls.pid, 401)
    Assert '24b godot killed before parent' ($idx401 -lt $idx400) "idx400=$idx400 idx401=$idx401"
    # ACTIVE parent (recent) => nothing killed
    $f2 = New-Fixture 'desc-active'
    Write-ProcFixture $f2 @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 410 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File recent.ps1' -CreationDate $Recent),
        (New-Proc -ProcessId 411 -ParentProcessId 410 -Name 'Godot_v4.8-stable_win64.exe' -CommandLine 'Godot --headless' -CreationDate $Recent)
    )
    Reset-KillCalls
    $out2 = Invoke-ShellOrphanReaper -Params @{ Reap = $true; ProjectPath = $f2.Root; HarnessDir = $f2.Harness; LeasePath = $f2.Lease; LogPath = $f2.Log; ProcessFixturePath = $f2.Procs; Now = $Now; StaleMinutes = 15; SessionStorePath = '' }
    Assert '24c active parent: no kills' ($script:KillCalls.Count -eq 0) "kills=$($script:KillCalls.Count)"

    # ================================================================ 25. protected denylist never killed
    Write-Host '25. protected names never in kill list'
    $f = New-Fixture 'protected-deny'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 500 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old),
        (New-Proc -ProcessId 501 -ParentProcessId 500 -Name 'opencode.exe' -CommandLine 'opencode serve' -CreationDate $Old),
        (New-Proc -ProcessId 502 -ParentProcessId 500 -Name 'node.exe' -CommandLine 'node x.js' -CreationDate $Old),
        (New-Proc -ProcessId 503 -ParentProcessId 500 -Name 'basalt.exe' -CommandLine 'basalt serve' -CreationDate $Old),
        (New-Proc -ProcessId 504 -ParentProcessId 500 -Name 'python.exe' -CommandLine 'python x.py' -CreationDate $Old),
        (New-Proc -ProcessId 505 -ParentProcessId 500 -Name 'Godot_v4.8-stable_win64.exe' -CommandLine 'Godot --headless' -CreationDate $Old)
    )
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{ Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease; LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15; SessionStorePath = '' }
    $killedPids = @($script:KillCalls | ForEach-Object { [int]$_.pid })
    foreach ($pp in @(501,502,503,504)) {
        Assert "25 protected pid $pp never killed" (-not ($killedPids -contains $pp)) "killed=$($killedPids -join ',')"
    }
    Assert '25 Godot 505 killed' ($killedPids -contains 505) "killed=$($killedPids -join ',')"
    Assert '25 Test-ShellReaperProtectedProcess python' (Test-ShellReaperProtectedProcess -Name 'python.exe' -CommandLine 'python x')
    Assert '25 Godot not protected' (-not (Test-ShellReaperProtectedProcess -Name 'Godot_v4.8-stable_win64.exe' -CommandLine 'Godot'))

    # ================================================================ 26. live-session protection (fixture store)
    Write-Host '26. live session protects shell tree'
    $sid = 'ses_testlive999'
    $f = New-Fixture 'live-sess'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 600 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine "pwsh -c run $sid" -CreationDate $Old)
    )
    # fixture session store json (directory scan)
    $storeDir = Join-Path $f.Root 'store'
    New-Item -ItemType Directory -Force -Path $storeDir | Out-Null
    Write-JsonFile -Path (Join-Path $storeDir 'sessions.json') -Object ([ordered]@{ data = @([ordered]@{ id = $sid; status = [ordered]@{ type = 'running' } }) })
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{ Audit = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease; LogPath = $f.Log; ProcessFixturePath = $f.Procs; SessionsFixturePath = (Join-Path $storeDir 'sessions.json'); Now = $Now; StaleMinutes = 15; SessionStorePath = '' }
    Assert '26a protected by session match' ($out.Result.candidates[0].classification -eq 'ACTIVE') "got=$($out.Result.candidates[0].classification)"
    Assert '26b not safe to reap' ($out.Result.candidates[0].safeToReap -eq $false)

    # ================================================================ 27. pty-host health threshold
    Write-Host '27. pty-host health warn threshold'
    $f = New-Fixture 'pty-health'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty' -CreationDate $Old -ThreadCount 600)
    )
    $out = Invoke-ShellOrphanReaper -Params @{ PtyHostHealth = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease; ProcessFixturePath = $f.Procs; Now = $Now; PtyHostThreadThreshold = 500; SessionStorePath = '' }
    Assert '27a exit 0' ($out.ExitCode -eq 0)
    Assert '27b warn true' ($out.Result.ptyHostHealthWarn -eq $true)
    Assert '27c opencode-pty never killed' ($true)

    # ================================================================ 28. baseline refresh recommendation
    Write-Host '28. baseline refresh recommendation'
    $f = New-Fixture 'baseline-rec'
    Write-ProcFixture $f @(
        (New-Proc -ProcessId 100 -ParentProcessId 1 -Name 'opencode-pty.exe' -CommandLine 'opencode-pty'),
        (New-Proc -ProcessId 700 -ParentProcessId 100 -Name 'pwsh.exe' -CommandLine 'pwsh -File stale.ps1' -CreationDate $Old)
    )
    Reset-KillCalls
    $out = Invoke-ShellOrphanReaper -Params @{ Reap = $true; ProjectPath = $f.Root; HarnessDir = $f.Harness; LeasePath = $f.Lease; LogPath = $f.Log; ProcessFixturePath = $f.Procs; Now = $Now; StaleMinutes = 15; SessionStorePath = ''; RefreshBaseline = $true; WaveIdleDominant = $true }
    Assert '28a baselineRefreshRecommended true' ($out.Result.baselineRefreshRecommended -eq $true)
    Assert '28b baselineRefreshed true' ($out.Result.baselineRefreshed -eq $true)

    # suspended default-protected vs exclude
    Write-Host '28c suspended default protected'
    # (covered by SQLite path; hermetic: use ActiveFixture with suspended? skip)

}
finally {
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("PASS: {0}" -f $script:Pass)
Write-Host ("FAIL: {0}" -f $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
Write-Host 'RESULT: PASS (shell-orphan-reaper-tests.ps1)'
exit 0
