# harness-tests.ps1 — deterministic self-tests for harness.ps1.
# Run after any engine change:  pwsh harness-tests.ps1
# Exit code 0 = all pass, 1 = at least one failure.

$ErrorActionPreference = 'Stop'
$script:Harness = Join-Path $PSScriptRoot 'harness.ps1'
$script:Pass = 0
$script:Fail = 0
$script:Failures = @()
$script:TmpRoot = Join-Path $env:TEMP ("harness-tests-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $script:TmpRoot | Out-Null

function New-TestProject {
    param([string]$Name)
    $p = Join-Path $script:TmpRoot $Name
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    return $p
}

function ConvertTo-HarnessParams {
    # Turns @('cmd', '-Key', 'value', ['-Switch']) into a splat hashtable.
    param([string[]]$Cmd)
    $params = @{ Command = $Cmd[0] }
    for ($i = 1; $i -lt $Cmd.Count; $i++) {
        $tok = $Cmd[$i]
        if ($tok.StartsWith('-')) {
            $name = $tok.TrimStart('-')
            if (($i + 1) -lt $Cmd.Count -and -not $Cmd[$i + 1].StartsWith('-')) {
                $params[$name] = $Cmd[$i + 1]; $i++
            }
            else { $params[$name] = $true }
        }
        else { throw "ConvertTo-HarnessParams: unexpected positional token '$tok'" }
    }
    return $params
}

function Assert-Throws {
    # The command must be REFUSED by the engine (throw -> terminating error).
    param([string]$Name, [string]$Proj, [string[]]$Cmd)
    $refused = $false
    try {
        $params = ConvertTo-HarnessParams $Cmd
        $params['Project'] = $Proj
        $null = & $script:Harness @params 2>&1
    } catch { $refused = $true }
    if ($refused) { $script:Pass++; Write-Host "PASS  $Name" }
    else { $script:Fail++; $script:Failures += $Name; Write-Host "FAIL  $Name (expected refusal, command succeeded)" }
}

function Assert-Ok {
    # The command must succeed and its output must contain $MustContain.
    param([string]$Name, [string]$Proj, [string[]]$Cmd, [string]$MustContain = '')
    try {
        $params = ConvertTo-HarnessParams $Cmd
        $params['Project'] = $Proj
        $out = & $script:Harness @params 2>&1 | Out-String
        if ($MustContain -and $out -notlike "*$MustContain*") { throw "output missing '$MustContain':`n$out" }
        $script:Pass++; Write-Host "PASS  $Name"
    }
    catch {
        $script:Fail++; $script:Failures += $Name; Write-Host "FAIL  $Name — $_"
    }
}

function Assert-Status {
    # Status assertion read straight from tasks.json (cross-process persistence).
    param([string]$Name, [string]$Proj, [string]$TaskId, [string]$Expected)
    $state = Get-Content (Join-Path $Proj '.harness\tasks.json') -Raw | ConvertFrom-Json
    $t = $state.tasks | Where-Object { $_.id -eq $TaskId }
    $actual = if ($t) { $t.status } else { '<missing>' }
    if ($actual -eq $Expected) { $script:Pass++; Write-Host "PASS  $Name" }
    else { $script:Fail++; $script:Failures += $Name; Write-Host "FAIL  $Name (expected $Expected, got $actual)" }
}

function Run-H {
    param([string]$Proj, [string[]]$Cmd)
    $params = ConvertTo-HarnessParams $Cmd
    $params['Project'] = $Proj
    & $script:Harness @params | Out-Null
}

function Read-StateJson {
    # tasks.json reader for rebuild tests: returns $null when the file is
    # unparseable, so a pre-rebuild engine FAILS assertions instead of
    # aborting the suite under $ErrorActionPreference='Stop'.
    param([string]$Path)
    try { return (Get-Content $Path -Raw | ConvertFrom-Json) } catch { return $null }
}

function Invoke-HFile {
    # Native -File invocation of the engine (an in-process & does NOT set
    # $LASTEXITCODE). Captures stdout/stderr separately and returns
    # @{ Exit; Out; Err }. Runs under the same host edition as the suite.
    # File redirection is byte-transparent; PS 5.1's `2>file` on a native call
    # would instead wrap stderr lines in console-formatted ErrorRecords.
    param([string]$Proj, [string[]]$Cmd)
    $n = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $outF = Join-Path $script:TmpRoot "hfile-$n.out"
    $errF = Join-Path $script:TmpRoot "hfile-$n.err"
    $exe = (Get-Process -Id $PID).Path
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:Harness) + $Cmd + @('-Project', $Proj)
    # PS 5.1 joins ArgumentList without quoting space-bearing tokens: quote them.
    $argList = @($all | ForEach-Object { if ("$_" -match '\s') { "`"$_`"" } else { "$_" } })
    $proc = Start-Process -FilePath $exe -ArgumentList $argList -NoNewWindow -PassThru -Wait -RedirectStandardOutput $outF -RedirectStandardError $errF
    [pscustomobject]@{
        Exit = $proc.ExitCode
        Out  = $(if (Test-Path $outF) { Get-Content $outF -Raw } else { '' })
        Err  = $(if (Test-Path $errF) { Get-Content $errF -Raw } else { '' })
    }
}

Write-Host "harness.ps1 self-tests  (temp root: $script:TmpRoot)"
Write-Host ''

# ---------------------------------------------------------------- T-01 init
$p = New-TestProject 'proj-init'
Assert-Ok 'T-01a init creates state' $p @('init')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
if ($st.version -eq 1 -and $st.maxParallel -eq 3) { $script:Pass++; Write-Host 'PASS  T-01b state shape (version, maxParallel)' }
else { $script:Fail++; $script:Failures += 'T-01b'; Write-Host 'FAIL  T-01b state shape' }
$missing = @('PROJECT.md', 'DECISIONS.md', 'TEST_RESULTS.md', 'CHANGELOG.md', 'evidence') |
    Where-Object { -not (Test-Path (Join-Path $p ".harness\$_")) }
if (-not $missing) { $script:Pass++; Write-Host 'PASS  T-01c templates + evidence dir seeded' }
else { $script:Fail++; $script:Failures += 'T-01c'; Write-Host "FAIL  T-01c missing: $($missing -join ',')" }
Assert-Throws 'T-01d re-init without -Force refused' $p @('init')
Assert-Ok 'T-01e re-init with -Force preserves state' $p @('init', '-Force')
if ((Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json).tasks.Count -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-01f -Force did not destroy state'
} else { $script:Fail++; $script:Failures += 'T-01f'; Write-Host 'FAIL  T-01f' }

# ---------------------------------------------------------------- T-02 add / validation
$p = New-TestProject 'proj-add'
Run-H $p @('init')
Assert-Ok 'T-02a add T1 (no deps) -> Ready' $p @('add', '-Title', 'first task', '-Files', 'a.txt') 'T001 -> Ready'
Assert-Throws 'T-02b duplicate id refused' $p @('add', '-Id', 'T001', '-Title', 'dup')
Assert-Throws 'T-02c unknown dependency refused' $p @('add', '-Title', 'x', '-Deps', 'T999')
Assert-Ok 'T-02d dependent task stays Pending' $p @('add', '-Title', 'second task', '-Deps', 'T001', '-Files', 'b.txt') 'T002 -> Pending'
Assert-Status 'T-02e T002 persisted Pending' $p 'T002' 'Pending'

# ---------------------------------------------------------------- T-03 full lifecycle + dependency release
Assert-Throws 'T-03a complete before verification refused' $p @('complete', '-Id', 'T001')
Assert-Ok 'T-03b claim T001' $p @('claim', '-Id', 'T001', '-Agent', 'implementer') 'T001 -> Assigned'
Assert-Throws 'T-03c claim twice refused' $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Assert-Throws 'T-03d impl-done before start refused' $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Assert-Ok 'T-03e start T001' $p @('start', '-Id', 'T001') 'T001 -> InProgress'
Assert-Ok 'T-03f impl-done T001' $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green') 'T001 -> AwaitingVerification'
Assert-Ok 'T-03g verify stage 1 pass' $p @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass') 'stage 1 recorded'
for ($s = 2; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass') }
Assert-Status 'T-03h all stages resolved -> Verified' $p 'T001' 'Verified'
Assert-Ok 'T-03i complete T001' $p @('complete', '-Id', 'T001', '-Note', 'done', '-Files', 'a.txt') 'T001 -> Completed'
Assert-Status 'T-03j dependency released: T002 Ready' $p 'T002' 'Ready'
$state = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t1 = $state.tasks | Where-Object { $_.id -eq 'T001' }
if (@($t1.deliverables) -contains 'a.txt') { $script:Pass++; Write-Host 'PASS  T-03k deliverable reference recorded' }
else { $script:Fail++; $script:Failures += 'T-03k'; Write-Host 'FAIL  T-03k deliverables' }

# ---------------------------------------------------------------- T-04 verification gating details
$p = New-TestProject 'proj-verify'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'verify task', '-Verify', '1,3', '-Files', 'x.txt')   # T001 declares stages 1,3
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Assert-Throws 'T-04a undeclared stage refused' $p @('verify', '-Id', 'T001', '-Stage', '5', '-Result', 'pass')
Assert-Throws 'T-04b skip without justification refused' $p @('verify', '-Id', 'T001', '-Stage', '3', '-Result', 'skip')
Assert-Ok 'T-04c skip with justification accepted' $p @('verify', '-Id', 'T001', '-Stage', '3', '-Result', 'skip', '-Note', 'no test framework in project') 'stage 3 recorded'
Assert-Ok 'T-04d verify fail -> Failed' $p @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'fail', '-Note', 'broken') 'Failed'
Assert-Status 'T-04e Failed persisted' $p 'T001' 'Failed'
$state = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
if ([int]($state.tasks | Where-Object { $_.id -eq 'T001' }).attempts -eq 1) { $script:Pass++; Write-Host 'PASS  T-04f attempt counter incremented' }
else { $script:Fail++; $script:Failures += 'T-04f'; Write-Host 'FAIL  T-04f attempts' }
Assert-Throws 'T-04g verify on Failed task refused' $p @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass')
Assert-Ok 'T-04h reopen after 1 attempt' $p @('reopen', '-Id', 'T001') 'T001 -> Ready'
$state = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
if (@($state.tasks | Where-Object { $_.id -eq 'T001' }).verification.Count -eq 0) { $script:Pass++; Write-Host 'PASS  T-04i reopen clears verification records' }
else { $script:Fail++; $script:Failures += 'T-04i'; Write-Host 'FAIL  T-04i' }

# ---------------------------------------------------------------- T-05 escalation at attempt limit
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'still broken', '-Note', 'second root cause')   # attempts=2
Assert-Ok 'T-05a reopen after 2 attempts' $p @('reopen', '-Id', 'T001') 'T001 -> Ready'
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'third failure')   # attempts=3 = maxAttempts
Assert-Throws 'T-05b reopen at attempt limit escalates to Blocked' $p @('reopen', '-Id', 'T001')
Assert-Status 'T-05c escalated task is Blocked' $p 'T001' 'Blocked'

# ---------------------------------------------------------------- T-06 file-ownership conflicts
$p = New-TestProject 'proj-conflict'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'A', '-Files', 'src/a.txt')            # T001
Run-H $p @('add', '-Title', 'B same file', '-Files', 'src/a.txt')  # T002
Run-H $p @('add', '-Title', 'C dir overlap', '-Files', 'src')      # T003
Run-H $p @('add', '-Title', 'D other file', '-Files', 'docs/d.md') # T004
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Assert-Throws 'T-06a claim overlapping file refused' $p @('claim', '-Id', 'T002', '-Agent', 'implementer')
Assert-Throws 'T-06b claim overlapping directory refused' $p @('claim', '-Id', 'T003', '-Agent', 'implementer')
Assert-Ok 'T-06c disjoint file claim allowed' $p @('claim', '-Id', 'T004', '-Agent', 'documenter') 'T004 -> Assigned'
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')   # T001 releases claims (leaves InProgress window)
Assert-Ok 'T-06d claim allowed after release' $p @('claim', '-Id', 'T002', '-Agent', 'implementer') 'T002 -> Assigned'
Assert-Ok 'T-06e -Force override allowed (journalled)' $p @('claim', '-Id', 'T003', '-Agent', 'implementer', '-Force') 'T003 -> Assigned'

# ---------------------------------------------------------------- T-07 next / parallelism budget
$p = New-TestProject 'proj-next'
Run-H $p @('init', '-MaxParallel', '1')
Run-H $p @('add', '-Title', 'n1', '-Files', 'a.txt')
Run-H $p @('add', '-Title', 'n2', '-Files', 'b.txt')
Run-H $p @('add', '-Title', 'n3', '-Deps', 'T001', '-Files', 'c.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
$out = & $script:Harness next -Project $p 2>&1 | Out-String
if ($out -like '*No dispatchable tasks*') { $script:Pass++; Write-Host 'PASS  T-07a maxParallel=1: no free slots' }
else { $script:Fail++; $script:Failures += 'T-07a'; Write-Host "FAIL  T-07a — $out" }
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
$out = & $script:Harness next -Project $p 2>&1 | Out-String
if ($out -like '*T002*' -and $out -notlike '*T003*') { $script:Pass++; Write-Host 'PASS  T-07b slot freed -> T002 dispatchable, T003 dep-blocked' }
else { $script:Fail++; $script:Failures += 'T-07b'; Write-Host "FAIL  T-07b — $out" }

# ---------------------------------------------------------------- T-08 block / unblock
$p = New-TestProject 'proj-block'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'bk', '-Files', 'a.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Assert-Ok 'T-08a block' $p @('block', '-Id', 'T001', '-Reason', 'waiting on user') 'Blocked'
Assert-Status 'T-08b Blocked persisted' $p 'T001' 'Blocked'
Assert-Ok 'T-08c unblock' $p @('unblock', '-Id', 'T001', '-Note', 'resolved') 'T001 -> Ready'
Assert-Throws 'T-08d unblock twice refused' $p @('unblock', '-Id', 'T001')

# ---------------------------------------------------------------- T-09 report + journal + resume
$p = New-TestProject 'proj-report'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'r1', '-Files', 'a.txt')
Run-H $p @('add', '-Title', 'r2', '-Deps', 'T001', '-Files', 'b.txt')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '1', '-Result', 'pass')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '2', '-Result', 'skip', '-Note', 'no linter')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '3', '-Result', 'pass')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '4', '-Result', 'skip', '-Note', 'no build')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '5', '-Result', 'skip', '-Note', 'library only')
Run-H $p @('verify', '-Id', 'T001', '-Stage', '6', '-Result', 'pass')
Run-H $p @('complete', '-Id', 'T001', '-Files', 'a.txt', '-Note', 'shipped')
Assert-Ok 'T-09a report renders' $p @('report') 'Report rendered'
$tasksMd = Get-Content (Join-Path $p '.harness\TASKS.md') -Raw
$stateMd = Get-Content (Join-Path $p '.harness\PROJECT_STATE.md') -Raw
$delivMd = Get-Content (Join-Path $p '.harness\DELIVERABLES.md') -Raw
if ($tasksMd -like '*T001*' -and $tasksMd -like '*Completed*') { $script:Pass++; Write-Host 'PASS  T-09b TASKS.md content' }
else { $script:Fail++; $script:Failures += 'T-09b'; Write-Host 'FAIL  T-09b' }
if ($stateMd -like '*Completed milestones*' -and $stateMd -like '*T001*') { $script:Pass++; Write-Host 'PASS  T-09c PROJECT_STATE.md content' }
else { $script:Fail++; $script:Failures += 'T-09c'; Write-Host 'FAIL  T-09c' }
if ($delivMd -like '*a.txt*' -and $delivMd -like '*Verified*') { $script:Pass++; Write-Host 'PASS  T-09d DELIVERABLES.md content' }
else { $script:Fail++; $script:Failures += 'T-09d'; Write-Host 'FAIL  T-09d' }
$journal = Get-Content (Join-Path $p '.harness\journal.jsonl')
if ($journal.Count -ge 10) { $script:Pass++; Write-Host "PASS  T-09e journal audit trail ($($journal.Count) entries)" }
else { $script:Fail++; $script:Failures += 'T-09e'; Write-Host 'FAIL  T-09e journal' }
# resume: fresh process (this call IS one) sees persisted state after "interruption"
Run-H $p @('add', '-Title', 'interrupted-work', '-Files', 'z.txt')
$out = & $script:Harness list -Project $p 2>&1 | Out-String
if ($out -like '*Completed*' -and $out -like '*T003*') { $script:Pass++; Write-Host 'PASS  T-09f cross-process resume: statuses persisted' }
else { $script:Fail++; $script:Failures += 'T-09f'; Write-Host "FAIL  T-09f — $out" }

# ---------------------------------------------------------------- T-10 atomic state writes
$p = New-TestProject 'proj-atomic'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'atomic check', '-Files', 'a.txt')
$tmpLeft = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.tmp-*' -ErrorAction SilentlyContinue)
if ($tmpLeft.Count -eq 0) { $script:Pass++; Write-Host 'PASS  T-10a no temp files left after writes' }
else { $script:Fail++; $script:Failures += 'T-10a'; Write-Host 'FAIL  T-10a temp files left behind' }
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
if ($st.tasks.Count -eq 1) { $script:Pass++; Write-Host 'PASS  T-10b state parses after atomic rename' }
else { $script:Fail++; $script:Failures += 'T-10b'; Write-Host 'FAIL  T-10b' }
Set-Content (Join-Path $p '.harness\tasks.json') -Value 'not-valid-json{{{' -Encoding utf8
# IMP-005: a corrupted snapshot is no longer a dead end - the next command
# rebuilds it from journal.jsonl (corrupt snapshot preserved as tasks.json.corrupt-*).
$rebuilt = $false
try { $null = & $script:Harness list -Project $p 2>&1 | Out-String; $rebuilt = $true } catch { }
$stAfter = Read-StateJson (Join-Path $p '.harness\tasks.json')
$kept = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
if ($rebuilt -and $stAfter -and @($stAfter.tasks).Count -eq 1 -and $kept -ge 1) {
    $script:Pass++; Write-Host 'PASS  T-10c corrupted state auto-rebuilt from journal (snapshot preserved)'
}
else { $script:Fail++; $script:Failures += 'T-10c'; Write-Host "FAIL  T-10c — rebuilt=$rebuilt tasks=$(@($stAfter.tasks).Count) kept=$kept" }

# ---------------------------------------------------------------- T-11 reap: stale claim recovery
$p = New-TestProject 'proj-reap'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'reap A', '-Files', 'a.txt')
Run-H $p @('add', '-Title', 'reap B', '-Files', 'b.txt')
Run-H $p @('add', '-Title', 'reap C', '-Files', 'c.txt')
Run-H $p @('add', '-Title', 'reap D', '-Files', 'd.txt')
Run-H $p @('add', '-Title', 'reap E', '-Files', 'e.txt')

# E: completed task must never be touched by reap
Run-H $p @('claim', '-Id', 'T005', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T005')
Run-H $p @('impl-done', '-Id', 'T005', '-Files', 'src/x.ps1', '-Tests', 'suite green')
for ($s = 1; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T005', '-Stage', "$s", '-Result', 'pass') }
Run-H $p @('complete', '-Id', 'T005')

# A: claimed with a DEAD worker pid -> conclusively abandoned -> requeued
$dead = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 30' -PassThru -WindowStyle Hidden
$deadPid = $dead.Id; $dead.Kill(); $dead.WaitForExit()
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer', '-WorkerPid', "$deadPid")
Run-H $p @('start', '-Id', 'T001')
$out = & $script:Harness reap -Project $p 2>&1 | Out-String
if ($out -like '*T001*' -and $out -like '*Reaped*') { $script:Pass++; Write-Host 'PASS  T-11a dead worker pid -> requeued' }
else { $script:Fail++; $script:Failures += 'T-11a'; Write-Host "FAIL  T-11a — $out" }
Assert-Status 'T-11b requeued task is Ready' $p 'T001' 'Ready'
$journal = Get-Content (Join-Path $p '.harness\journal.jsonl')
if (($journal | Where-Object { $_ -like '*"cmd":"reap"*' -and $_ -like '*T001*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-11c reap decision journalled' }
else { $script:Fail++; $script:Failures += 'T-11c'; Write-Host 'FAIL  T-11c journal' }

# B: claimed with a LIVE worker pid -> held, never touched
$live = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -PassThru -WindowStyle Hidden
try {
    Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer', '-WorkerPid', "$($live.Id)")
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -notlike '*T002*') { $script:Pass++; Write-Host 'PASS  T-11d live worker pid -> held' }
    else { $script:Fail++; $script:Failures += 'T-11d'; Write-Host "FAIL  T-11d — $out" }
    Assert-Status 'T-11e live-pid task stays Assigned' $p 'T002' 'Assigned'
} finally { $live.Kill(); $live.WaitForExit() }

# C: no pid + young -> held; D: no pid + old -> reaped
Run-H $p @('claim', '-Id', 'T003', '-Agent', 'implementer')
Run-H $p @('claim', '-Id', 'T004', '-Agent', 'implementer')
$out = & $script:Harness reap -Project $p -ThresholdMinutes 60 2>&1 | Out-String
if ($out -notlike '*T003*' -and $out -notlike '*T004*') { $script:Pass++; Write-Host 'PASS  T-11f no-pid young claims held' }
else { $script:Fail++; $script:Failures += 'T-11f'; Write-Host "FAIL  T-11f — $out" }
# backdate T004 claim past the threshold
$statePath = Join-Path $p '.harness\tasks.json'
$st = Get-Content $statePath -Raw | ConvertFrom-Json
foreach ($t in $st.tasks) { if ($t.id -eq 'T004') { $t.claimedAt = (Get-Date).AddHours(-3).ToUniversalTime().ToString('o') } }
$st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
$out = & $script:Harness reap -Project $p -ThresholdMinutes 60 2>&1 | Out-String
if ($out -like '*T004*') { $script:Pass++; Write-Host 'PASS  T-11g no-pid aged claim reaped' }
else { $script:Fail++; $script:Failures += 'T-11g'; Write-Host "FAIL  T-11g — $out" }
Assert-Status 'T-11h aged claim requeued to Ready' $p 'T004' 'Ready'
$out2 = & $script:Harness reap -Project $p -ThresholdMinutes 60 2>&1 | Out-String
if ($out2 -like '*No stale tasks*') { $script:Pass++; Write-Host 'PASS  T-11i reap is idempotent' }
else { $script:Fail++; $script:Failures += 'T-11i'; Write-Host "FAIL  T-11i — $out2" }
Assert-Status 'T-11j completed task untouched by reap' $p 'T005' 'Completed'

# ---------------------------------------------------------------- T-12 reaped task claimable again (no duplicate dispatch)
$out = & $script:Harness claim -Project $p -Id T001 -Agent verifier 2>&1 | Out-String
if ($out -like '*Assigned*') { $script:Pass++; Write-Host 'PASS  T-12a reaped task re-claimable' }
else { $script:Fail++; $script:Failures += 'T-12a'; Write-Host "FAIL  T-12a — $out" }
$refused = $false
try { $null = & $script:Harness claim -Project $p -Id T001 -Agent verifier 2>&1 | Out-Null } catch { $refused = $true }
if ($refused) { $script:Pass++; Write-Host 'PASS  T-12b double claim after re-reap refused' }
else { $script:Fail++; $script:Failures += 'T-12b'; Write-Host 'FAIL  T-12b' }

# ---------------------------------------------------------------- T-13 health-aware admission
# find a closed loopback port (must bind+release to get a real ephemeral port)
$l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$l.Start()
$closedPort = $l.LocalEndpoint.Port
$l.Stop()
$closedUrl = "http://127.0.0.1:$closedPort/v1/models"

# failOpen=false: dispatch refused, work stays queued
$p = New-TestProject 'proj-health-refuse'
Run-H $p @('init', '-HealthUrl', $closedUrl)
Run-H $p @('add', '-Title', 'queued work', '-Files', 'a.txt')
$out = & $script:Harness next -Project $p 2>&1 | Out-String
if ($out -like '*Dispatch paused*') { $script:Pass++; Write-Host 'PASS  T-13a unreachable service + failOpen=false -> dispatch paused' }
else { $script:Fail++; $script:Failures += 'T-13a'; Write-Host "FAIL  T-13a — $out" }
Assert-Status 'T-13b refused work stays Ready (queued, not lost)' $p 'T001' 'Ready'

# failOpen=true: dispatch proceeds with a warning
$p = New-TestProject 'proj-health-open'
Run-H $p @('init', '-HealthUrl', $closedUrl, '-HealthFailOpen')
Run-H $p @('add', '-Title', 'warned work', '-Files', 'a.txt')
$out = & $script:Harness next -Project $p 2>&1 | Out-String
if ($out -like '*failOpen=true*' -and $out -like '*T001*') { $script:Pass++; Write-Host 'PASS  T-13c failOpen=true -> dispatch proceeds with warning' }
else { $script:Fail++; $script:Failures += 'T-13c'; Write-Host "FAIL  T-13c — $out" }

# reachable service: admission granted (any HTTP answer counts as up)
$listenerOut = Join-Path $env:TEMP "listener-$([Guid]::NewGuid().ToString('N').Substring(0,6)).txt"
$listenerErr = Join-Path $env:TEMP "listener-err-$([Guid]::NewGuid().ToString('N').Substring(0,6)).txt"
$listenerCmd = "`$l=[System.Net.HttpListener]::new();`$l.Prefixes.Add('http://127.0.0.1:$closedPort/');`$l.Start();while(`$l.IsListening){`$c=`$l.GetContext();`$c.Response.StatusCode=401;`$c.Response.Close()}"
$listener = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', $listenerCmd -PassThru -WindowStyle Hidden -RedirectStandardOutput $listenerOut -RedirectStandardError $listenerErr
$upPort = $closedPort
try {
    $p = New-TestProject 'proj-health-up'
    Run-H $p @('init', '-HealthUrl', "http://127.0.0.1:$upPort/v1/models", '-HealthTtlSec', '1')
    Run-H $p @('add', '-Title', 'admitted work', '-Files', 'a.txt')
    # wait for the listener to actually answer before the first probe (short TTL
    # keeps any early cached result from poisoning later admissions)
    $up = $false
    for ($i = 0; $i -lt 20; $i++) {
        try { $null = Invoke-WebRequest "http://127.0.0.1:$upPort/v1/models" -TimeoutSec 2 -ErrorAction Stop; $up = $true; break }
        catch { if ($_.Exception.Response) { $up = $true; break }; Start-Sleep -Milliseconds 500 }
    }
    if (-not $up) {
        Write-Host "      listener stdout: $(Get-Content $listenerOut -ErrorAction SilentlyContinue)"
        Write-Host "      listener stderr: $(Get-Content $listenerErr -ErrorAction SilentlyContinue | Select-Object -First 2)"
        throw 'test listener never came up'
    }
    $dispatched = $false
    for ($i = 0; $i -lt 20; $i++) {
        $out = & $script:Harness next -Project $p 2>&1 | Out-String
        if ($out -like '*T001*' -and $out -notlike '*paused*') { $dispatched = $true; break }
        Start-Sleep -Milliseconds 500
    }
    if ($dispatched) { $script:Pass++; Write-Host 'PASS  T-13d reachable service (even 401) -> admission granted' }
    else { $script:Fail++; $script:Failures += 'T-13d'; Write-Host "FAIL  T-13d — $out" }
} finally { $listener.Kill(); $listener.WaitForExit() }

# ---------------------------------------------------------------- T-14 scripted E2E: sequential + parallel + failure + crash recovery
$p = New-TestProject 'proj-e2e'
$sw = [System.Diagnostics.Stopwatch]::StartNew()
Run-H $p @('init', '-MaxParallel', '2')
Run-H $p @('add', '-Title', 'e2e seq-1', '-Files', 'a.txt')                                   # T001
Run-H $p @('add', '-Title', 'e2e seq-2', '-Deps', 'T001', '-Files', 'b.txt')                  # T002
Run-H $p @('add', '-Title', 'e2e par-1', '-Files', 'c.txt')                                   # T003
Run-H $p @('add', '-Title', 'e2e par-2', '-Files', 'd.txt')                                   # T004
Run-H $p @('add', '-Title', 'e2e crash', '-Files', 'e.txt')                                   # T005
Run-H $p @('add', '-Title', 'e2e failtask', '-Verify', '1', '-Files', 'f.txt')                # T006

# sequential: T002 blocked until T001 completes
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
for ($s = 1; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass') }
Run-H $p @('complete', '-Id', 'T001')
Assert-Status 'T-14a dependency released after completion' $p 'T002' 'Ready'

# parallel: T003 + T004 both dispatchable with 2 free slots
$out = & $script:Harness next -Project $p -Json 2>&1 | Out-String | ConvertFrom-Json
$ids = @($out.tasks | ForEach-Object { $_.id })
if (($ids -contains 'T002') -and (($ids -contains 'T003') -or ($ids -contains 'T004'))) { $script:Pass++; Write-Host 'PASS  T-14b parallel admission within budget' }
else { $script:Fail++; $script:Failures += 'T-14b'; Write-Host "FAIL  T-14b — $($ids -join ',')" }

# worker crash: T005 claimed with dead pid, then reaped
$dead2 = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 30' -PassThru -WindowStyle Hidden
$dead2Pid = $dead2.Id; $dead2.Kill(); $dead2.WaitForExit()
Run-H $p @('claim', '-Id', 'T005', '-Agent', 'implementer', '-WorkerPid', "$dead2Pid")
Run-H $p @('start', '-Id', 'T005')
Run-H $p @('reap')
Assert-Status 'T-14c crashed worker task recovered to Ready' $p 'T005' 'Ready'

# verification failure -> reopen -> clean pass
Run-H $p @('claim', '-Id', 'T006', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T006')
Run-H $p @('impl-done', '-Id', 'T006', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Run-H $p @('verify', '-Id', 'T006', '-Stage', '1', '-Result', 'fail', '-Note', 'first attempt broken')
Assert-Status 'T-14d verify failure blocks completion' $p 'T006' 'Failed'
Run-H $p @('reopen', '-Id', 'T006')
Run-H $p @('claim', '-Id', 'T006', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T006')
Run-H $p @('impl-done', '-Id', 'T006', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Run-H $p @('verify', '-Id', 'T006', '-Stage', '1', '-Result', 'pass')
Run-H $p @('complete', '-Id', 'T006')
Assert-Status 'T-14e recovery path completes cleanly' $p 'T006' 'Completed'
$sw.Stop()
Write-Host "      (E2E scenario elapsed: $([int]$sw.Elapsed.TotalSeconds)s — simulated infrastructure, no live model calls)"

# ---------------------------------------------------------------- T-15 PID-reuse hardening
$p = New-TestProject 'proj-pidreuse'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'reuse A', '-Files', 'a.txt')   # T001
Run-H $p @('add', '-Title', 'reuse B', '-Files', 'b.txt')   # T002
Run-H $p @('add', '-Title', 'reuse C', '-Files', 'c.txt')   # T003
Run-H $p @('add', '-Title', 'reuse D', '-Files', 'd.txt')   # T004

$sleeper = Start-Process pwsh -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -PassThru -WindowStyle Hidden
try {
    # A: live pid, identity auto-recorded -> held (identity verified)
    Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer', '-WorkerPid', "$($sleeper.Id)")
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -notlike '*T001*') { $script:Pass++; Write-Host 'PASS  T-15a live pid + verified identity -> held' }
    else { $script:Fail++; $script:Failures += 'T-15a'; Write-Host "FAIL  T-15a — $out" }

    # B: pid alive but recorded start-time mismatched (simulated pid reuse) -> requeued
    $statePath = Join-Path $p '.harness\tasks.json'
    $st = Get-Content $statePath -Raw | ConvertFrom-Json
    foreach ($t in $st.tasks) { if ($t.id -eq 'T001') { $t.workerPidStart = (Get-Date).AddHours(-1).ToUniversalTime().ToString('o') } }
    $st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -like '*T001*') { $script:Pass++; Write-Host 'PASS  T-15b start-time mismatch (pid reuse) -> requeued' }
    else { $script:Fail++; $script:Failures += 'T-15b'; Write-Host "FAIL  T-15b — $out" }
    Assert-Status 'T-15b2 reuse-detected task is Ready' $p 'T001' 'Ready'

    # C: legacy record (no start time) + live pid -> held (fail-safe, identity unconfirmable)
    Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer', '-WorkerPid', "$($sleeper.Id)")
    $st = Get-Content $statePath -Raw | ConvertFrom-Json
    foreach ($t in $st.tasks) { if ($t.id -eq 'T002') { $t.workerPidStart = $null } }
    $st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -notlike '*T002*') { $script:Pass++; Write-Host 'PASS  T-15c legacy no-start-time + live pid -> held (fail-safe)' }
    else { $script:Fail++; $script:Failures += 'T-15c'; Write-Host "FAIL  T-15c — $out" }

    # D: pid that never existed -> conclusively abandoned -> requeued
    Run-H $p @('claim', '-Id', 'T003', '-Agent', 'implementer', '-WorkerPid', '999999')
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -like '*T003*') { $script:Pass++; Write-Host 'PASS  T-15d missing process -> requeued' }
    else { $script:Fail++; $script:Failures += 'T-15d'; Write-Host "FAIL  T-15d — $out" }

    # E: repeated reaps stay idempotent (concurrent-reap safety proxy)
    $out2 = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out2 -like '*No stale tasks*') { $script:Pass++; Write-Host 'PASS  T-15e repeated reap idempotent after reuse recovery' }
    else { $script:Fail++; $script:Failures += 'T-15e'; Write-Host "FAIL  T-15e — $out2" }

    # F: recorded start time corrupt/unparseable -> identity unknown -> held (fail-safe)
    Run-H $p @('claim', '-Id', 'T004', '-Agent', 'implementer', '-WorkerPid', "$($sleeper.Id)")
    $st = Get-Content $statePath -Raw | ConvertFrom-Json
    foreach ($t in $st.tasks) { if ($t.id -eq 'T004') { $t.workerPidStart = 'not-a-date' } }
    $st | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
    $out = & $script:Harness reap -Project $p 2>&1 | Out-String
    if ($out -notlike '*T004*') { $script:Pass++; Write-Host 'PASS  T-15f corrupt start time -> held (fail-safe, no requeue on unknown identity)' }
    else { $script:Fail++; $script:Failures += 'T-15f'; Write-Host "FAIL  T-15f — $out" }
    Assert-Status 'T-15f2 corrupt-identity task stays Assigned' $p 'T004' 'Assigned'
} finally { $sleeper.Kill(); $sleeper.WaitForExit() }

# ---------------------------------------------------------------- T-16 failure-kind annotation (IMP-006)
$p = New-TestProject 'proj-fkind'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'kind A')   # T001
Run-H $p @('add', '-Title', 'kind B')   # T002
Run-H $p @('add', '-Title', 'kind C')   # T003

# a: fail -Kind transient -> recorded in state, journal, and surfaced on reopen
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'transient infra blip', '-Kind', 'transient')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t1 = $st.tasks | Where-Object { $_.id -eq 'T001' }
if ($t1.lastFailureKind -eq 'transient') { $script:Pass++; Write-Host 'PASS  T-16a fail -Kind transient recorded in state' }
else { $script:Fail++; $script:Failures += 'T-16a'; Write-Host "FAIL  T-16a — got '$($t1.lastFailureKind)'" }
$jrn = Get-Content (Join-Path $p '.harness\journal.jsonl')
# NB: PS5.1 ConvertTo-Json escapes single quotes as \u0027 — match kind tolerantly.
if (@($jrn | Where-Object { $_ -like '*"cmd":"fail"*' -and $_ -like '*kind=*transient*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-16a2 fail journalled with kind' }
else { $script:Fail++; $script:Failures += 'T-16a2'; Write-Host 'FAIL  T-16a2 — journal' }
$rp = & $script:Harness reopen -Project $p -Id T001 2>&1 | Out-String
if ($rp -like '*previous failure kind: transient*') { $script:Pass++; Write-Host 'PASS  T-16a3 reopen surfaces previous failure kind' }
else { $script:Fail++; $script:Failures += 'T-16a3'; Write-Host "FAIL  T-16a3 — $rp" }

# b: fail without kind -> null (backwards compatible)
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('fail', '-Id', 'T002', '-Reason', 'bad logic')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t2 = $st.tasks | Where-Object { $_.id -eq 'T002' }
if ($null -eq $t2.lastFailureKind) { $script:Pass++; Write-Host 'PASS  T-16b fail without kind stays null (compat)' }
else { $script:Fail++; $script:Failures += 'T-16b'; Write-Host "FAIL  T-16b — got '$($t2.lastFailureKind)'" }

# c: invalid kind rejected
$err = ''
try { & $script:Harness fail -Project $p -Id T003 -Reason 'x' -Kind 'bogus' 2>&1 | Out-Null } catch { $err = $_.Exception.Message }
if ($err -like '*transient|permanent*') { $script:Pass++; Write-Host 'PASS  T-16c invalid -Kind rejected' }
else { $script:Fail++; $script:Failures += 'T-16c'; Write-Host "FAIL  T-16c — '$err'" }

# d: verify-fail -Kind permanent recorded
Run-H $p @('claim', '-Id', 'T003', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T003')
Run-H $p @('impl-done', '-Id', 'T003', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Run-H $p @('verify', '-Id', 'T003', '-Stage', '1', '-Result', 'fail', '-Kind', 'permanent')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$t3 = $st.tasks | Where-Object { $_.id -eq 'T003' }
if ($t3.lastFailureKind -eq 'permanent') { $script:Pass++; Write-Host 'PASS  T-16d verify-fail -Kind permanent recorded' }
else { $script:Fail++; $script:Failures += 'T-16d'; Write-Host "FAIL  T-16d — got '$($t3.lastFailureKind)'" }

# ---------------------------------------------------------------- T-17 hardening (audit D1/D11/D12/F1, issue #20)
$hostPath = (Get-Process -Id $PID).Path

# a: concurrent claims — two processes race for one Ready task; exactly one wins
$p = New-TestProject 'proj-race'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'race target')   # T001 -> Ready
$outA = Join-Path $script:TmpRoot 'raceA.out'; $errA = Join-Path $script:TmpRoot 'raceA.err'
$outB = Join-Path $script:TmpRoot 'raceB.out'; $errB = Join-Path $script:TmpRoot 'raceB.err'
$procA = Start-Process -FilePath $hostPath -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:Harness, 'claim', '-Project', $p, '-Id', 'T001', '-Agent', 'implA') -NoNewWindow -PassThru -RedirectStandardOutput $outA -RedirectStandardError $errA
$procB = Start-Process -FilePath $hostPath -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:Harness, 'claim', '-Project', $p, '-Id', 'T001', '-Agent', 'implB') -NoNewWindow -PassThru -RedirectStandardOutput $outB -RedirectStandardError $errB
$procA.WaitForExit(); $procB.WaitForExit()
# Judge by output content (PS 5.1 ExitCode reads are unreliable after -PassThru):
# exactly one child may print the success line; the other must be refused.
$winCount = 0
foreach ($o in @($outA, $outB)) {
    $txt = if ((Test-Path $o)) { Get-Content $o -Raw } else { '' }
    if ($txt -match '-> Assigned') { $winCount++ }
}
if ($winCount -eq 1) { $script:Pass++; Write-Host 'PASS  T-17a concurrent claim: exactly one winner (state lock)' }
else { $script:Fail++; $script:Failures += 'T-17a'; Write-Host "FAIL  T-17a — winners=$winCount (lost claim / double-dispatch)" }
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$tr = $st.tasks | Where-Object { $_.id -eq 'T001' }
if ($tr.status -eq 'Assigned' -and $tr.assignedAgent) { $script:Pass++; Write-Host 'PASS  T-17a2 winner claim persisted coherently' }
else { $script:Fail++; $script:Failures += 'T-17a2'; Write-Host "FAIL  T-17a2 — status=$($tr.status)" }

# b: paused task survives reap (ThresholdMinutes 0); resume re-enables reaping
$p = New-TestProject 'proj-pause'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'paused worker')   # T001
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('pause', '-Id', 'T001', '-Reason', 'deliberate hold')
Run-H $p @('reap', '-ThresholdMinutes', '0')
Assert-Status 'T-17b paused task untouched by reap' $p 'T001' 'InProgress'
Run-H $p @('resume', '-Id', 'T001')
Run-H $p @('reap', '-ThresholdMinutes', '0')
Assert-Status 'T-17b2 resumed task requeueable' $p 'T001' 'Ready'
$jrn = Get-Content (Join-Path $p '.harness\journal.jsonl')
if (@($jrn | Where-Object { $_ -like '*"cmd":"pause"*' }).Count -ge 1 -and @($jrn | Where-Object { $_ -like '*"cmd":"resume"*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-17b3 pause/resume journalled' }
else { $script:Fail++; $script:Failures += 'T-17b3'; Write-Host 'FAIL  T-17b3 — journal' }

# c: unknown command exits non-zero (D12)
$p = New-TestProject 'proj-exit'
Run-H $p @('init')
$null = & $script:Harness 'bogus-command' -Project $p 2>&1
if ($LASTEXITCODE -ne 0) { $script:Pass++; Write-Host 'PASS  T-17c unknown command exit code non-zero' }
else { $script:Fail++; $script:Failures += 'T-17c'; Write-Host "FAIL  T-17c — exit=$LASTEXITCODE" }

# d: stale orphan tmp files GC'd; fresh tmp untouched (F1)
$tmpOld = Join-Path $p '.harness\tasks.json.tmp-orphan'
Set-Content -Path $tmpOld -Value 'x'
(Get-Item $tmpOld).LastWriteTime = (Get-Date).AddHours(-2)
Run-H $p @('list')
if (-not (Test-Path $tmpOld)) { $script:Pass++; Write-Host "PASS  T-17d stale orphan tmp GC'd" }
else { $script:Fail++; $script:Failures += 'T-17d'; Write-Host 'FAIL  T-17d — tmp still present' }

# e: add -Paused seeds the marker; pause on Completed refused
$p = New-TestProject 'proj-pausedadd'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'born paused', '-Paused')   # T001 (stays Pending; pause marker only matters once claimed)
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$tp = $st.tasks | Where-Object { $_.id -eq 'T001' }
if ($tp.paused) { $script:Pass++; Write-Host 'PASS  T-17e add -Paused seeds marker' }
else { $script:Fail++; $script:Failures += 'T-17e'; Write-Host 'FAIL  T-17e — marker missing' }
Run-H $p @('add', '-Title', 'will complete')   # T002
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'a')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('impl-done', '-Id', 'T002', '-Files', 'src/x.ps1', '-Tests', 'suite green')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '1', '-Result', 'pass')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '2', '-Result', 'pass')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '3', '-Result', 'pass')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '4', '-Result', 'pass')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '5', '-Result', 'pass')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '6', '-Result', 'pass')
Run-H $p @('complete', '-Id', 'T002')
Assert-Throws 'T-17e2 pause on Completed refused' $p @('pause', '-Id', 'T002')

# ---------------------------------------------------------------- T-18 checkpoint (FR-07, issue #15)
$p = New-TestProject 'proj-checkpoint'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'active work')      # T001
Run-H $p @('add', '-Title', 'next up')          # T002 (Ready, dispatchable)
Run-H $p @('add', '-Title', 'stuck work')       # T003
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('block', '-Id', 'T003', '-Reason', 'waiting on user')
Run-H $p @('checkpoint', '-Objective', 'test objective')
$cp = Join-Path $p '.harness\CHECKPOINT.md'
if (Test-Path $cp) { $script:Pass++; Write-Host 'PASS  T-18a checkpoint rendered' }
else { $script:Fail++; $script:Failures += 'T-18a'; Write-Host 'FAIL  T-18a — no CHECKPOINT.md' }
$cpText = Get-Content $cp -Raw
$ok = ($cpText -match 'T001') -and ($cpText -match 'T003') -and ($cpText -match 'T002') -and ($cpText -match 'test objective') -and ($cpText -match 'waiting on user') -and ($cpText -match 'NOT the source of truth')
if ($ok) { $script:Pass++; Write-Host 'PASS  T-18a2 checkpoint contains active/blocked/dispatchable + objective + authority disclaimer' }
else { $script:Fail++; $script:Failures += 'T-18a2'; Write-Host 'FAIL  T-18a2 — content' }
$jrn = Get-Content (Join-Path $p '.harness\journal.jsonl')
if (@($jrn | Where-Object { $_ -like '*"cmd":"checkpoint"*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-18a3 checkpoint journalled' }
else { $script:Fail++; $script:Failures += 'T-18a3'; Write-Host 'FAIL  T-18a3 — journal' }
$leftover = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'CHECKPOINT.md.tmp-*' -ErrorAction SilentlyContinue)
if ($leftover.Count -eq 0) { $script:Pass++; Write-Host 'PASS  T-18b checkpoint write atomic (no tmp leftover)' }
else { $script:Fail++; $script:Failures += 'T-18b'; Write-Host 'FAIL  T-18b — tmp leftover' }
# paused task shows [PAUSED hold] in checkpoint
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'general')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('pause', '-Id', 'T002')
Run-H $p @('checkpoint')
$cpText = Get-Content $cp -Raw
if ($cpText -match 'PAUSED hold') { $script:Pass++; Write-Host 'PASS  T-18c paused tasks flagged in checkpoint' }
else { $script:Fail++; $script:Failures += 'T-18c'; Write-Host 'FAIL  T-18c — no PAUSED marker' }
# D-1 regression: generated timestamp must actually render (guards $var_ interpolation trap)
if ($cpText -match '_Generated: \d{4}-\d{2}-\d{2}T') { $script:Pass++; Write-Host 'PASS  T-18d checkpoint timestamp renders' }
else { $script:Fail++; $script:Failures += 'T-18d'; Write-Host 'FAIL  T-18d — timestamp missing/malformed' }

# ---------------------------------------------------------------- T-19 handoff contracts (FR-10, issue #18)
$p = New-TestProject 'proj-handoff'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'handoff target')   # T001
Run-H $p @('add', '-Title', 'verify by')        # T002
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
# a: structured handoff is required before acceptance
Assert-Throws 'T-19a impl-done without -Files refused' $p @('impl-done', '-Id', 'T001')
Assert-Throws 'T-19a2 impl-done without -Tests refused' $p @('impl-done', '-Id', 'T001', '-Files', 'a.ps1')
# b: full handoff accepted, persisted on the task, journalled
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/a.ps1,src/b.ps1', '-Tests', 'suite 104/104 both editions', '-Commands', 'pwsh harness-tests.ps1', '-Failures', 'none', '-Assumptions', 'PS5.1 BOM present', '-VerifyNeeds', 'stages 1-3')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$th = ($st.tasks | Where-Object { $_.id -eq 'T001' }).handoff
if ($th -and $th.files -match 'src/a\.ps1' -and $th.tests -match '104/104' -and $th.verifyNeeds -match 'stages 1-3' -and $th.failures -eq 'none') { $script:Pass++; Write-Host 'PASS  T-19b handoff schema persisted on task' }
else { $script:Fail++; $script:Failures += 'T-19b'; Write-Host 'FAIL  T-19b — handoff missing/incomplete' }
$jrn = Get-Content (Join-Path $p '.harness\journal.jsonl')
if (@($jrn | Where-Object { $_ -like '*"cmd":"impl-done"*' -and $_ -like '*handoff*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-19b2 impl-done journalled with handoff summary' }
else { $script:Fail++; $script:Failures += 'T-19b2'; Write-Host 'FAIL  T-19b2 — journal' }
# c: verify -By records verifier identity (L1 attribution)
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'verifier')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '1', '-Result', 'pass', '-By', 'indep-verifier-1')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$rec = (($st.tasks | Where-Object { $_.id -eq 'T002' }).verification | Where-Object { $_.stage -eq 1 })
if ($rec.by -eq 'indep-verifier-1') { $script:Pass++; Write-Host 'PASS  T-19c verify -By identity recorded' }
else { $script:Fail++; $script:Failures += 'T-19c'; Write-Host "FAIL  T-19c — by=$($rec.by)" }
# d: backward compat — verify without -By still accepted, by stays null
Run-H $p @('verify', '-Id', 'T002', '-Stage', '2', '-Result', 'pass')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$rec2 = (($st.tasks | Where-Object { $_.id -eq 'T002' }).verification | Where-Object { $_.stage -eq 2 })
if ($null -eq $rec2.by) { $script:Pass++; Write-Host 'PASS  T-19d verify without -By stays null (compat)' }
else { $script:Fail++; $script:Failures += 'T-19d'; Write-Host 'FAIL  T-19d — by not null' }

# ---------------------------------------------------------------- T-20 telemetry (FR-09, issue #17)
$p = New-TestProject 'proj-stats'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'telemetry target')   # T001
Run-H $p @('add', '-Title', 'stats second')       # T002
# a: event verb journals without mutating state
$before = (Get-FileHash (Join-Path $p '.harness\tasks.json')).Hash
Run-H $p @('event', '-Id', 'T001', '-Type', 'dispatch', '-Detail', 'spawned implementer in worktree X')
$after = (Get-FileHash (Join-Path $p '.harness\tasks.json')).Hash
$jrn = Get-Content (Join-Path $p '.harness\journal.jsonl')
if (($before -eq $after) -and @($jrn | Where-Object { $_ -like '*"cmd":"event"*' -and $_ -like '*dispatch*' }).Count -ge 1) { $script:Pass++; Write-Host 'PASS  T-20a event journalled, state untouched' }
else { $script:Fail++; $script:Failures += 'T-20a'; Write-Host 'FAIL  T-20a — event/state mismatch' }
# b: completion with tokens -> usage persisted + stats aggregates
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
foreach ($s in 1..6) { Run-H $p @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass') }
Run-H $p @('complete', '-Id', 'T001', '-Note', 'done', '-Tokens', '1234', '-Usage', 'in=1000 out=234')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$tu = ($st.tasks | Where-Object { $_.id -eq 'T001' }).usage
if ($tu -and $tu.tokens -eq '1234' -and $tu.raw -match 'out=234') { $script:Pass++; Write-Host 'PASS  T-20b complete -Tokens/-Usage persisted' }
else { $script:Fail++; $script:Failures += 'T-20b'; Write-Host 'FAIL  T-20b — usage missing' }
$out = & $script:Harness stats -Project $p 2>&1 | Out-String
if ($out -match 'Tokens recorded: 1234' -and $out -match 'Completed: 1') { $script:Pass++; Write-Host 'PASS  T-20b2 stats aggregates tokens + status counts' }
else { $script:Fail++; $script:Failures += 'T-20b2'; Write-Host "FAIL  T-20b2 — stats output: $out" }
# c: verify -By + -Tokens recorded on the verification record
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'verifier')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('verify', '-Id', 'T002', '-Stage', '1', '-Result', 'pass', '-By', 'v-9', '-Tokens', '77')
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$rec = (($st.tasks | Where-Object { $_.id -eq 'T002' }).verification | Where-Object { $_.stage -eq 1 })
if ($rec.by -eq 'v-9' -and $rec.usage -eq '77') { $script:Pass++; Write-Host 'PASS  T-20c verify -By/-Tokens recorded' }
else { $script:Fail++; $script:Failures += 'T-20c'; Write-Host "FAIL  T-20c — by=$($rec.by) usage=$($rec.usage)" }
# d: stats on a fresh empty board renders zeros without crashing
$p2 = New-TestProject 'proj-stats-empty'
Run-H $p2 @('init')
$out2 = & $script:Harness stats -Project $p2 2>&1 | Out-String
if ($out2 -match 'Tasks: 0' -and $out2 -match 'Tokens recorded: none') { $script:Pass++; Write-Host 'PASS  T-20d empty-board stats safe' }
else { $script:Fail++; $script:Failures += 'T-20d'; Write-Host "FAIL  T-20d — output: $out2" }

# ---------------------------------------------------------------- T-21 engine version + schema guard (C001, issue #22)
$p = New-TestProject 'proj-version'
Run-H $p @('init')
# a: a board written by a NEWER schema version is refused by this engine
$stPath = Join-Path $p '.harness\tasks.json'
$raw = Get-Content $stPath -Raw
$raw = $raw -replace '"version"\s*:\s*1', '"version": 99'
Set-Content $stPath -Value $raw -NoNewline -Encoding UTF8
Assert-Throws 'T-21a newer-schema board refused' $p @('list')
# b: stats exposes engine + schema versions (on a clean board)
$p3 = New-TestProject 'proj-version-ok'
Run-H $p3 @('init')
$out = & $script:Harness stats -Project $p3 2>&1 | Out-String
if ($out -match 'Engine: v\d+\.\d+\.\d+ \(state schema v\d+\)') { $script:Pass++; Write-Host 'PASS  T-21b stats exposes engine + schema version' }
else { $script:Fail++; $script:Failures += 'T-21b'; Write-Host "FAIL  T-21b - stats output: $out" }
# c: equal/older schema versions are accepted (no false refusal)
$raw = Get-Content (Join-Path $p3 '.harness\tasks.json') -Raw
$raw = $raw -replace '"version"\s*:\s*1', '"version": 1'
Set-Content (Join-Path $p3 '.harness\tasks.json') -Value $raw -NoNewline -Encoding UTF8
try {
    $params = ConvertTo-HarnessParams @('list')
    $params['Project'] = $p3
    $null = & $script:Harness @params 2>&1
    $script:Pass++; Write-Host 'PASS  T-21c same-version board accepted (no false refusal)'
} catch {
    $script:Fail++; $script:Failures += 'T-21c'; Write-Host "FAIL  T-21c - unexpected refusal: $_"
}

# ---------------------------------------------------------------- T-22 project registry (C002, issue #23)
$p = New-TestProject 'proj-registry'
$reg = Join-Path $env:TEMP ("reg-" + [Guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
# a: init -Register writes a valid registry entry for the project
Run-H $p @('init', '-Register', '-Registry', $reg)
if (-not (Test-Path $reg)) { $script:Fail++; $script:Failures += 'T-22a'; Write-Host 'FAIL  T-22a - registry not created' }
else {
    $rj = Get-Content $reg -Raw | ConvertFrom-Json
    $root = (Get-Item $p).FullName
    $hit = @($rj.projects | Where-Object { $_.path -eq $root })
    if ($rj.version -eq 1 -and $hit.Count -eq 1 -and $hit[0].registeredAt) { $script:Pass++; Write-Host 'PASS  T-22a init -Register writes registry entry' }
    else { $script:Fail++; $script:Failures += 'T-22a'; Write-Host 'FAIL  T-22a - registry content' }
}
# b: re-registration is idempotent AND a second project appends (both registry paths)
Run-H $p @('init', '-Force', '-Register', '-Registry', $reg)
$pB = New-TestProject 'proj-registry-b'
Run-H $pB @('init', '-Register', '-Registry', $reg)
$rj = Get-Content $reg -Raw | ConvertFrom-Json
$root = (Get-Item $p).FullName
$rootB = (Get-Item $pB).FullName
$paths = @($rj.projects | ForEach-Object { $_.path })
if (($paths | Where-Object { $_ -eq $root }).Count -eq 1 -and ($paths | Where-Object { $_ -eq $rootB }).Count -eq 1 -and $paths.Count -eq 2) {
    $script:Pass++; Write-Host 'PASS  T-22b idempotent re-registration + second-project append'
}
else { $script:Fail++; $script:Failures += 'T-22b'; Write-Host "FAIL  T-22b - paths: $($paths -join ',')" }
# c: corrupted registry is refused with a clear error (never guessed over)
Set-Content $reg -Value '{ broken json' -Encoding UTF8
Assert-Throws 'T-22c corrupted registry refused' $p @('init', '-Force', '-Register', '-Registry', $reg)
Remove-Item $reg -Force -ErrorAction SilentlyContinue

# ---------------------------------------------------------------- T-23 engine update (C003, issue #24; mission tests 1-5, 9, 10)
function New-EngineFixture {
    # Fake repo-source + live-target engine dirs with distinguishable content.
    param([string]$Name)
    $root = Join-Path $script:TmpRoot $Name
    $src = Join-Path $root 'repo\orchestration\harness'
    $tgt = Join-Path $root 'live\orchestration\harness'
    foreach ($pair in @(@($src, '9.9.9'), @($tgt, '0.0.1'))) {
        $d = $pair[0]; $v = $pair[1]
        New-Item -ItemType Directory -Force -Path $d | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $d 'templates') | Out-Null
        Set-Content (Join-Path $d 'harness.ps1') -Value "`$script:EngineVersion = '$v'`n# marker $v" -Encoding UTF8
        Set-Content (Join-Path $d 'harness-tests.ps1') -Value "# tests $v" -Encoding UTF8
        Set-Content (Join-Path $d 'README.md') -Value "readme $v" -Encoding UTF8
        Set-Content (Join-Path $d 'templates\tpl.md') -Value "tpl $v" -Encoding UTF8
    }
    return @{ Root = $root; Src = $src; Tgt = $tgt }
}
$fx = New-EngineFixture 'proj-update'
$anchor = New-TestProject 'proj-update-anchor'
Run-H $anchor @('init')
$emptyReg = Join-Path $fx.Root 'empty-registry.json'
# a: safe boundary - active unpaused task refuses the update; target untouched (mission test 1)
Run-H $anchor @('add', '-Title', 'active work')
Run-H $anchor @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $anchor @('start', '-Id', 'T001')
$beforeHash = (Get-FileHash (Join-Path $fx.Tgt 'harness.ps1') -Algorithm SHA256).Hash
Assert-Throws 'T-23a update refused while active task' $anchor @('update', '-Source', $fx.Src, '-TargetDir', $fx.Tgt, '-Registry', $emptyReg)
if ((Get-FileHash (Join-Path $fx.Tgt 'harness.ps1') -Algorithm SHA256).Hash -eq $beforeHash) { $script:Pass++; Write-Host 'PASS  T-23a2 target untouched after refusal' }
else { $script:Fail++; $script:Failures += 'T-23a2'; Write-Host 'FAIL  T-23a2 - target changed' }
# b: paused task does not block (mission test 2) + c: swap + backups (mission test 3) + e: state untouched + journal event (mission test 5)
Run-H $anchor @('pause', '-Id', 'T001', '-Reason', 'test hold')
$tasksHash = (Get-FileHash (Join-Path $anchor '.harness\tasks.json') -Algorithm SHA256).Hash
Run-H $anchor @('update', '-Source', $fx.Src, '-TargetDir', $fx.Tgt, '-Registry', $emptyReg)
$mismatch = 0
foreach ($rel in @('harness.ps1', 'harness-tests.ps1', 'README.md', 'templates\tpl.md')) {
    $hs = (Get-FileHash (Join-Path $fx.Src $rel) -Algorithm SHA256).Hash
    $ht = (Get-FileHash (Join-Path $fx.Tgt $rel) -Algorithm SHA256).Hash
    if ($hs -ne $ht) { $mismatch++ }
    if (-not (Test-Path (Join-Path $fx.Tgt "$rel.prev"))) { $mismatch++ }
}
if ($mismatch -eq 0) { $script:Pass++; Write-Host 'PASS  T-23b/c paused update proceeds; target == source with .prev backups' }
else { $script:Fail++; $script:Failures += 'T-23b/c'; Write-Host "FAIL  T-23b/c - $mismatch mismatches" }
$tasksAfter = (Get-FileHash (Join-Path $anchor '.harness\tasks.json') -Algorithm SHA256).Hash
$jrn = Get-Content (Join-Path $anchor '.harness\journal.jsonl')
if (($tasksHash -eq $tasksAfter) -and @($jrn | Where-Object { $_ -like '*"cmd":"engine-update"*' }).Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T-23e state hashes unchanged; engine-update journalled'
}
else { $script:Fail++; $script:Failures += 'T-23e'; Write-Host 'FAIL  T-23e - state/journal' }
# d: injected mid-swap failure rolls back already-swapped files (mission test 4)
$fx2 = New-EngineFixture 'proj-update-rollback'
$locked = Join-Path $fx2.Tgt 'harness-tests.ps1'   # second file in the set: harness.ps1 swaps first
$origTests = (Get-FileHash $locked -Algorithm SHA256).Hash
$fs = [System.IO.File]::Open($locked, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
try {
    $refused = $false
    try { Run-H $anchor @('update', '-Source', $fx2.Src, '-TargetDir', $fx2.Tgt, '-Registry', $emptyReg) } catch { $refused = $true }
    if (-not $refused) { $script:Fail++; $script:Failures += 'T-23d'; Write-Host 'FAIL  T-23d - update did not fail' }
}
finally { $fs.Dispose() }
$rbOk = $true
foreach ($rel in @('harness.ps1', 'harness-tests.ps1', 'README.md', 'templates\tpl.md')) {
    $content = Get-Content (Join-Path $fx2.Tgt $rel) -Raw
    if ($content -notmatch '0\.0\.1') { $rbOk = $false }
}
if ((Get-FileHash $locked -Algorithm SHA256).Hash -ne $origTests) { $rbOk = $false }
if ($refused -and $rbOk) { $script:Pass++; Write-Host 'PASS  T-23d rollback restores all files from .prev' }
else { $script:Fail++; $script:Failures += 'T-23d'; Write-Host 'FAIL  T-23d - rollback incomplete' }
# f: stale staging from an interrupted run is reclaimed (mission test 9)
$fx3 = New-EngineFixture 'proj-update-stale'
$stale = Join-Path $fx3.Tgt 'update-staging'
New-Item -ItemType Directory -Force -Path $stale | Out-Null
Set-Content (Join-Path $stale 'garbage.txt') -Value 'stale interrupted-run debris' -Encoding UTF8
Run-H $anchor @('update', '-Source', $fx3.Src, '-TargetDir', $fx3.Tgt, '-Registry', $emptyReg)
if (-not (Test-Path $stale) -and (Get-Content (Join-Path $fx3.Tgt 'harness.ps1') -Raw) -match '9\.9\.9') {
    $script:Pass++; Write-Host 'PASS  T-23f stale staging reclaimed; update applied'
}
else { $script:Fail++; $script:Failures += 'T-23f'; Write-Host 'FAIL  T-23f - staging/state' }
# g: update runs under the single-writer lock; contended lock refuses (mission test 10)
$lockPath = Join-Path $anchor '.harness\state.lock'
$fs2 = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
try { Assert-Throws 'T-23g contended lock refuses update' $anchor @('update', '-Source', $fx.Src, '-TargetDir', $fx.Tgt, '-Registry', $emptyReg) }
finally { $fs2.Dispose() }
# h: -Check reports without changing anything
$fx4 = New-EngineFixture 'proj-update-check'
$preHash = (Get-FileHash (Join-Path $fx4.Tgt 'harness.ps1') -Algorithm SHA256).Hash
$out = & $script:Harness update -Project $anchor -Source $fx4.Src -TargetDir $fx4.Tgt -Registry $emptyReg -Check 2>&1 | Out-String
if (($out -match 'differs') -and ($out -match 'no changes made') -and
    ((Get-FileHash (Join-Path $fx4.Tgt 'harness.ps1') -Algorithm SHA256).Hash -eq $preHash) -and
    -not (Test-Path (Join-Path $fx4.Tgt 'harness.ps1.prev'))) {
    $script:Pass++; Write-Host 'PASS  T-23h -Check reports delta, changes nothing'
}
else { $script:Fail++; $script:Failures += 'T-23h'; Write-Host "FAIL  T-23h - check mode mutated target" }

# i: D1 regression - update ADDS a file whose target parent dir is missing (T-23i)
$fx5 = New-EngineFixture 'proj-update-newdir'
Remove-Item (Join-Path $fx5.Tgt 'templates') -Recurse -Force   # older install without templates\
Run-H $anchor @('update', '-Source', $fx5.Src, '-TargetDir', $fx5.Tgt, '-Registry', $emptyReg)
if ((Test-Path (Join-Path $fx5.Tgt 'templates\tpl.md')) -and
    (Get-Content (Join-Path $fx5.Tgt 'templates\tpl.md') -Raw) -match '9\.9\.9') {
    $script:Pass++; Write-Host 'PASS  T-23i update adds missing target parent dirs (D1)'
}
else { $script:Fail++; $script:Failures += 'T-23i'; Write-Host 'FAIL  T-23i - new file not added' }
# j: D2 regression - trailing separator in -Source is tolerated (T-23j)
$fx6 = New-EngineFixture 'proj-update-trailslash'
$srcTrail = $fx6.Src + '\'
Run-H $anchor @('update', '-Source', $srcTrail, '-TargetDir', $fx6.Tgt, '-Registry', $emptyReg)
if ((Get-Content (Join-Path $fx6.Tgt 'harness.ps1') -Raw) -match '9\.9\.9') {
    $script:Pass++; Write-Host 'PASS  T-23j trailing-separator -Source tolerated (D2)'
}
else { $script:Fail++; $script:Failures += 'T-23j'; Write-Host 'FAIL  T-23j - trailing separator broke update' }
# k: regression for the 2026-12-14 CI failure — -Source in 8.3 SHORT form (runner TEMP
# is C:\Users\RUNNER~1\...): Get-ChildItem normalizes .FullName to long form, so the
# engine's file-set prefix math must anchor at the resolved path, not the raw input.
# Degrades gracefully where 8dot3 naming is disabled (ShortPath == Src: plain-path check).
$fx7 = New-EngineFixture 'proj-update-shortpath'
$shortSrc = (New-Object -ComObject Scripting.FileSystemObject).GetFolder($fx7.Src).ShortPath
Run-H $anchor @('update', '-Source', $shortSrc, '-TargetDir', $fx7.Tgt, '-Registry', $emptyReg)
if ((Get-Content (Join-Path $fx7.Tgt 'harness.ps1') -Raw) -match '9\.9\.9') {
    $script:Pass++; Write-Host 'PASS  T-23k short-form -Source tolerated (8.3 FullName normalization)'
}
else { $script:Fail++; $script:Failures += 'T-23k'; Write-Host 'FAIL  T-23k - short-form source broke update' }

# ---------------------------------------------------------------- T-24 engine pins (C004, issue #25; mission tests 6, 8)
$p = New-TestProject 'proj-pin'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'pin target')
$pinFile = Join-Path $p '.harness\engine-pin'
# a: unmet minimum pin refuses next + claim
Set-Content $pinFile -Value '>=99.0.0' -Encoding UTF8
Assert-Throws 'T-24a next refuses with unmet pin' $p @('next')
Assert-Throws 'T-24a2 claim refuses with unmet pin' $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
# b: satisfied minimum pin -> next works
Set-Content $pinFile -Value '>=1.0.0' -Encoding UTF8
Assert-Ok 'T-24b satisfied pin allows next' $p @('next')
# c: exact pin matching the live engine -> claim works (version read from the engine itself)
$ev = (Select-String -Path $script:Harness -Pattern "EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1).Matches[0].Groups[1].Value
Set-Content $pinFile -Value $ev -Encoding UTF8
Assert-Ok 'T-24c exact matching pin allows claim' $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
# d: exact pin for an older version refuses the newer engine (breaking-change protection)
Set-Content $pinFile -Value '0.0.1' -Encoding UTF8
Assert-Throws 'T-24d newer engine refused by exact older pin' $p @('next')
# e: unpinned projects unaffected
Remove-Item $pinFile -Force
Assert-Ok 'T-24e unpinned next unaffected' $p @('next')
# f: malformed pin -> fail-safe refusal
Set-Content $pinFile -Value 'banana' -Encoding UTF8
Assert-Throws 'T-24f malformed pin refuses (fail-safe)' $p @('next')
Remove-Item $pinFile -Force

# ---------------------------------------------------------------- T-25 unblock cannot bypass attempt limit (issue #12, P007)
$p = New-TestProject 'proj-unblock-limit'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'escalate me')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'first failure')    # attempts=1
Run-H $p @('reopen', '-Id', 'T001')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'second failure')   # attempts=2
Run-H $p @('reopen', '-Id', 'T001')
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('fail', '-Id', 'T001', '-Reason', 'third failure')    # attempts=3 = maxAttempts
try { Run-H $p @('reopen', '-Id', 'T001') } catch { }            # escalation throw expected; task -> Blocked
Assert-Throws 'T-25a unblock at attempt limit refused' $p @('unblock', '-Id', 'T001')
Assert-Status 'T-25b refused unblock leaves task Blocked' $p 'T001' 'Blocked'
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$tu = $st.tasks | Where-Object { $_.id -eq 'T001' }
if ($tu.blockReason -like '*attempt limit reached*3/3*') { $script:Pass++; Write-Host 'PASS  T-25c blockReason preserved after refused unblock' }
else { $script:Fail++; $script:Failures += 'T-25c'; Write-Host "FAIL  T-25c - blockReason: $($tu.blockReason)" }
# control: a Blocked task below the attempt limit still unblocks normally (unchanged behaviour)
Run-H $p @('add', '-Title', 'control task')                      # T002
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('fail', '-Id', 'T002', '-Reason', 'one failure')      # attempts=1 < 3
Run-H $p @('block', '-Id', 'T002', '-Reason', 'waiting on user')
Assert-Ok 'T-25d below-limit blocked task unblocks normally' $p @('unblock', '-Id', 'T002') 'T002 -> Ready'
# ---------------------------------------------------------------- T-26 journal-first recovery ordering (issue #5, board P008)
# The journal is the recovery source of truth; tasks.json is a projection. An
# interruption between a journal write and the state write must NEVER leave state
# ahead of the journal — a journal-derived rebuild would then silently lose the
# transition. Pre-fix, Sync-Statuses promotions were unjournaled and every paired
# write was state-first.
$p = New-TestProject 'proj-journal-order'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'journal order A', '-Files', 'a.txt')                    # T001 -> Ready
Run-H $p @('add', '-Title', 'journal order B', '-Deps', 'T001', '-Files', 'b.txt')   # T002 -> Pending
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implementer')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'src/x.ps1', '-Tests', 'suite green')
for ($s = 1; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass') }
Run-H $p @('complete', '-Id', 'T001')
# a: replay the journal ALONE and compare each task's final status with tasks.json.
# Pre-fix this fails: the T001 completion promoted T002 Pending -> Ready in state with
# no journal entry, so the journal replays T002 as Pending while state says Ready.
$st = Get-Content (Join-Path $p '.harness\tasks.json') -Raw | ConvertFrom-Json
$replay = @{}
foreach ($line in @(Get-Content (Join-Path $p '.harness\journal.jsonl'))) {
    if (-not $line) { continue }
    $e = $line | ConvertFrom-Json
    $tid = [string]$e.task
    if (-not $tid) { continue }
    switch ($e.cmd) {
        'add'               { $replay[$tid] = 'Pending' }
        'sync'              { $replay[$tid] = 'Ready' }
        'claim'             { $replay[$tid] = 'Assigned' }
        'start'             { $replay[$tid] = 'InProgress' }
        'impl-done'         { $replay[$tid] = 'AwaitingVerification' }
        'verify'            { if ($e.detail -like '*all declared stages resolved*') { $replay[$tid] = 'Verified' } }
        'complete'          { $replay[$tid] = 'Completed' }
        'fail'              { $replay[$tid] = 'Failed' }
        'verify-fail'       { $replay[$tid] = 'Failed' }
        'block'             { $replay[$tid] = 'Blocked' }
        'unblock'           { $replay[$tid] = 'Ready' }
        'reopen'            { $replay[$tid] = 'Ready' }
        'reopen-escalated'  { $replay[$tid] = 'Blocked' }
        'reap'              { $replay[$tid] = 'Ready' }
    }
}
$mismatch = @()
foreach ($t in @($st.tasks)) {
    $tid = [string]$t.id
    $was = if ($replay.ContainsKey($tid)) { $replay[$tid] } else { '<no entry>' }
    if ($was -ne $t.status) { $mismatch += "$tid (state=$($t.status), journal-replay=$was)" }
}
if ($mismatch.Count -eq 0) { $script:Pass++; Write-Host 'PASS  T-26a every status transition is journalled (journal-only replay == tasks.json)' }
else { $script:Fail++; $script:Failures += 'T-26a'; Write-Host "FAIL  T-26a — state ahead of journal: $($mismatch -join '; ')" }

# b: a Pending task with a Completed dep is promoted by a list call, and the promotion
#    is journalled (one entry per promoted task). The fixture board is built by direct
#    state edit (dep Completed, dependent Pending, promotion never journalled) — the
#    exact pre-fix condition. Pre-fix T-26b2 fails: no 'sync' entry exists.
$p2 = New-TestProject 'proj-sync-promote'
Run-H $p2 @('init')
Run-H $p2 @('add', '-Title', 'dep target', '-Files', 'a.txt')                     # T001
Run-H $p2 @('add', '-Title', 'dependent', '-Deps', 'T001', '-Files', 'b.txt')     # T002 Pending (dep unmet)
$sp = Join-Path $p2 '.harness\tasks.json'
$st2 = Get-Content $sp -Raw | ConvertFrom-Json
foreach ($t in @($st2.tasks)) {
    if ($t.id -eq 'T001') { $t.status = 'Completed' }
    if ($t.id -eq 'T002') { $t.status = 'Pending' }
}
$st2 | ConvertTo-Json -Depth 25 | Set-Content $sp -Encoding utf8
Run-H $p2 @('list')
Assert-Status 'T-26b list promotes Pending task with Completed dep' $p2 'T002' 'Ready'
$jrn2 = Get-Content (Join-Path $p2 '.harness\journal.jsonl')
if (@($jrn2 | Where-Object { $_ -like '*"cmd":"sync"*' -and $_ -like '*T002*' }).Count -ge 1) {
    $script:Pass++; Write-Host 'PASS  T-26b2 sync promotion journalled before state write'
}
else { $script:Fail++; $script:Failures += 'T-26b2'; Write-Host 'FAIL  T-26b2 — no sync journal entry for T002' }

# c: static ordering guard — inside Set-TaskStatus the journal write must precede the
#    state write. MUST fail against the pre-fix engine (proven via `git show main:`).
$engineText = Get-Content $script:Harness -Raw
$fnStart = $engineText.IndexOf('function Set-TaskStatus')
$fnEnd = $engineText.IndexOf("`nfunction ", $fnStart + 1)
if ($fnStart -lt 0 -or $fnEnd -lt 0) {
    $script:Fail++; $script:Failures += 'T-26c'; Write-Host 'FAIL  T-26c — Set-TaskStatus body not found'
}
else {
    $fnBody = $engineText.Substring($fnStart, $fnEnd - $fnStart)
    $iJournal = $fnBody.IndexOf('Write-Journal')
    $iState = $fnBody.IndexOf('Write-State')
    if (($iJournal -ge 0) -and ($iState -ge 0) -and ($iJournal -lt $iState)) {
        $script:Pass++; Write-Host 'PASS  T-26c Set-TaskStatus journals before writing state (static ordering)'
    }
    else {
        $script:Fail++; $script:Failures += 'T-26c'; Write-Host "FAIL  T-26c — Write-State not after Write-Journal (iJournal=$iJournal iState=$iState)"
    }
}

# ---------------------------------------------------------------- T-27 journal-derived rebuild (IMP-005, issue #5, board Y001)
# The journal is the authority: a corrupt/unparseable/schema-invalid tasks.json of a
# compatible schema version is rebuilt by replaying journal.jsonl (corrupt snapshot
# preserved, atomic write, idempotent). Missing/invalid journal -> hard stop, no write.
$p = New-TestProject 'proj-rebuild'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'rebuild target', '-Agent', 'implX', '-Priority', '2', '-Desc', 'desc text', '-Outcome', 'outcome text', '-Accept', 'accept text', '-Files', 'a.txt')   # T001
Run-H $p @('add', '-Title', 'dependent task', '-Deps', 'T001', '-Files', 'b.txt')   # T002 Pending
Run-H $p @('claim', '-Id', 'T001', '-Agent', 'implX')
Run-H $p @('start', '-Id', 'T001')
Run-H $p @('impl-done', '-Id', 'T001', '-Files', 'a.txt', '-Tests', 'suite green')
for ($s = 1; $s -le 6; $s++) { Run-H $p @('verify', '-Id', 'T001', '-Stage', "$s", '-Result', 'pass') }
Run-H $p @('complete', '-Id', 'T001', '-Note', 'shipped v1', '-Tokens', '1234', '-Files', 'a.txt')   # T001 Completed; T002 promoted
Run-H $p @('claim', '-Id', 'T002', '-Agent', 'implY')
Run-H $p @('start', '-Id', 'T002')
Run-H $p @('fail', '-Id', 'T002', '-Reason', 'boom', '-Kind', 'transient')   # T002 Failed
Run-H $p @('add', '-Title', 'plain task', '-Files', 'c.txt')   # T003 Ready
$statePath = Join-Path $p '.harness\tasks.json'
$journalPath = Join-Path $p '.harness\journal.jsonl'
$journalBackup = Get-Content $journalPath -Raw
$corruptPayload = 'not-valid-json{{{'

# a: unparseable tasks.json -> journal-derived rebuild via the next command
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$corruptBefore = [System.IO.File]::ReadAllText($statePath)
$r = Invoke-HFile $p @('list')
if ($r.Exit -eq 0 -and $r.Err -like '*rebuilt from journal.jsonl*') { $script:Pass++; Write-Host 'PASS  T-27a corrupt state rebuilt from journal (notice on stderr)' }
else { $script:Fail++; $script:Failures += 'T-27a'; Write-Host "FAIL  T-27a — exit=$($r.Exit) err='$($r.Err.Trim())'" }

# a2: restored state matches the pre-corruption board
$st = Read-StateJson $statePath
$t1 = @($st.tasks | Where-Object { $_.id -eq 'T001' })[0]
$t2 = @($st.tasks | Where-Object { $_.id -eq 'T002' })[0]
$t3 = @($st.tasks | Where-Object { $_.id -eq 'T003' })[0]
if ($st -and @($st.tasks).Count -eq 3 -and $t1.status -eq 'Completed' -and $t2.status -eq 'Failed' -and $t3.status -eq 'Ready') {
    $script:Pass++; Write-Host 'PASS  T-27a2 rebuilt statuses match the journal-derived board'
}
else { $script:Fail++; $script:Failures += 'T-27a2'; Write-Host "FAIL  T-27a2 — T001=$($t1.status) T002=$($t2.status) T003=$($t3.status)" }

# a3: the corrupt snapshot is preserved byte-identical as tasks.json.corrupt-*
$backups = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*')
if ($backups.Count -eq 1 -and [System.IO.File]::ReadAllText($backups[0].FullName) -eq $corruptBefore) {
    $script:Pass++; Write-Host 'PASS  T-27a3 corrupt snapshot preserved byte-identical'
}
else { $script:Fail++; $script:Failures += 'T-27a3'; Write-Host "FAIL  T-27a3 — backups=$($backups.Count)" }

# a4: atomic reconstruction leaves no orphan temp files
if (@(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.tmp-*').Count -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-27a4 no tmp-* orphans after rebuild (atomic write)'
}
else { $script:Fail++; $script:Failures += 'T-27a4'; Write-Host 'FAIL  T-27a4 — tmp orphans left behind' }

# a5: full add-detail (agent/priority/desc/outcome/accept) survives the rebuild losslessly
if ($t1.agent -eq 'implX' -and [int]$t1.priority -eq 2 -and $t1.description -eq 'desc text' -and $t1.outcome -eq 'outcome text' -and $t1.accept -eq 'accept text') {
    $script:Pass++; Write-Host 'PASS  T-27a5 full add-detail lossless across rebuild'
}
else { $script:Fail++; $script:Failures += 'T-27a5'; Write-Host "FAIL  T-27a5 — agent=$($t1.agent) prio=$($t1.priority) desc='$($t1.description)'" }

# a6: complete-note + FR-09 usage telemetry restored (journal carries both)
if ($t1.notes -eq 'shipped v1' -and $t1.usage -and $t1.usage.tokens -eq '1234') {
    $script:Pass++; Write-Host 'PASS  T-27a6 completion note + FR-09 usage restored from journal'
}
else { $script:Fail++; $script:Failures += 'T-27a6'; Write-Host "FAIL  T-27a6 — notes='$($t1.notes)' usage=$($t1.usage)" }

# b: schema-invalid tasks.json (bad status) -> rebuild
$stB = Read-StateJson $statePath
if ($stB) {
    @($stB.tasks | Where-Object { $_.id -eq 'T002' })[0].status = 'BogusStatus'
    $stB | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
}
$r = Invoke-HFile $p @('list')
$stB2 = Read-StateJson $statePath
if ($r.Exit -eq 0 -and $r.Err -like '*schema violation*' -and $stB2 -and
    @($stB2.tasks | Where-Object { $_.id -eq 'T002' })[0].status -eq 'Failed') {
    $script:Pass++; Write-Host 'PASS  T-27b schema-invalid state rebuilt from journal'
}
else { $script:Fail++; $script:Failures += 'T-27b'; Write-Host "FAIL  T-27b — exit=$($r.Exit) status=$(@($stB2.tasks | Where-Object { $_.id -eq 'T002' })[0].status)" }

# c: MISSING journal -> hard stop; state NOT written/clobbered, nothing preserved
Remove-Item $journalPath -Force
Set-Content $statePath -Value 'corrupt-again-xyz' -Encoding utf8
$beforeC = [System.IO.File]::ReadAllText($statePath)
$bbC = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count
$r = Invoke-HFile $p @('list')
if ($r.Exit -ne 0 -and $r.Err -like '*Recovery refused*' -and $r.Err -like '*journal.jsonl is missing*' -and
    [System.IO.File]::ReadAllText($statePath) -eq $beforeC -and
    @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbC) {
    $script:Pass++; Write-Host 'PASS  T-27c missing journal -> hard stop, state untouched, nothing preserved'
}
else { $script:Fail++; $script:Failures += 'T-27c'; Write-Host "FAIL  T-27c — exit=$($r.Exit) err='$($r.Err.Trim())'" }
Set-Content $journalPath -Value $journalBackup -Encoding utf8   # restore for later cases

# d: malformed journal event (unknown cmd) -> defined recovery failure; no silent corruption
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$beforeD = [System.IO.File]::ReadAllText($statePath)
$bbD = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count
Add-Content $journalPath -Value '{"at":"2026-12-14T00:00:00.0000000Z","cmd":"bogus-cmd","task":"T003","detail":"x"}' -Encoding utf8
$r = Invoke-HFile $p @('list')
if ($r.Exit -ne 0 -and $r.Err -like '*unknown event type*' -and [System.IO.File]::ReadAllText($statePath) -eq $beforeD -and
    @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbD) {
    $script:Pass++; Write-Host 'PASS  T-27d unknown journal event -> recovery refused, state untouched'
}
else { $script:Fail++; $script:Failures += 'T-27d'; Write-Host "FAIL  T-27d — exit=$($r.Exit) err='$($r.Err.Trim())'" }
Set-Content $journalPath -Value $journalBackup -Encoding utf8

# d2: unparseable journal line -> defined recovery failure (line number), no silent corruption
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$beforeD2 = [System.IO.File]::ReadAllText($statePath)
$bbD2 = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count
Add-Content $journalPath -Value 'this-is-not-json{{{' -Encoding utf8
$r = Invoke-HFile $p @('list')
if ($r.Exit -ne 0 -and $r.Err -like '*corrupted at line*' -and [System.IO.File]::ReadAllText($statePath) -eq $beforeD2 -and
    @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbD2) {
    $script:Pass++; Write-Host 'PASS  T-27d2 unparseable journal line -> recovery refused, state untouched'
}
else { $script:Fail++; $script:Failures += 'T-27d2'; Write-Host "FAIL  T-27d2 — exit=$($r.Exit) err='$($r.Err.Trim())'" }
Set-Content $journalPath -Value $journalBackup -Encoding utf8

# e: IDEMPOTENT replay - rebuilding twice from the same journal yields identical state;
#    the rebuild itself never writes the journal.
$jHash0 = (Get-FileHash $journalPath).Hash
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$r1 = Invoke-HFile $p @('list')
$st1 = Read-StateJson $statePath
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$r2 = Invoke-HFile $p @('list')
$st2 = Read-StateJson $statePath
if ($r1.Exit -eq 0 -and $r2.Exit -eq 0 -and $st1 -and $st2 -and
    ($st1.tasks | ConvertTo-Json -Depth 25) -eq ($st2.tasks | ConvertTo-Json -Depth 25) -and
    $st1.version -eq $st2.version -and $st1.maxParallel -eq $st2.maxParallel -and $st1.createdAt -eq $st2.createdAt -and
    (Get-FileHash $journalPath).Hash -eq $jHash0) {
    $script:Pass++; Write-Host 'PASS  T-27e idempotent replay (two rebuilds identical; journal untouched)'
}
else { $script:Fail++; $script:Failures += 'T-27e'; Write-Host "FAIL  T-27e — exits=$($r1.Exit)/$($r2.Exit) journal-changed=$((Get-FileHash $journalPath).Hash -ne $jHash0)" }

# f: the ENTIRE journal is validated before ANY write - a trailing garbage line must
#    refuse with zero side effects (no corrupt-* preservation, no tmp, state byte-identical).
Set-Content $statePath -Value 'validate-before-write' -Encoding utf8
$beforeF = [System.IO.File]::ReadAllText($statePath)
$bbF = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count
Add-Content $journalPath -Value 'trailing-garbage-line' -Encoding utf8
$r = Invoke-HFile $p @('list')
if ($r.Exit -ne 0 -and $r.Err -like '*Recovery refused*' -and
    @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbF -and
    @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.tmp-*').Count -eq 0 -and
    [System.IO.File]::ReadAllText($statePath) -eq $beforeF) {
    $script:Pass++; Write-Host 'PASS  T-27f journal fully validated before any write (zero side effects on refusal)'
}
else { $script:Fail++; $script:Failures += 'T-27f'; Write-Host "FAIL  T-27f — exit=$($r.Exit) err='$($r.Err.Trim())'" }
Set-Content $journalPath -Value $journalBackup -Encoding utf8

# g: C001 version gate keeps precedence - a NEWER-schema board is refused, never rebuilt
$null = Invoke-HFile $p @('list')   # rebuild first (T-27f left the state corrupt + refused)
$stG = Read-StateJson $statePath
if (-not $stG) {
    $script:Fail++; $script:Failures += 'T-27g'; Write-Host 'FAIL  T-27g — state unparseable after rebuild attempt (no journal-derived rebuild on this engine)'
}
else {
    $stG.version = 99
    $stG | ConvertTo-Json -Depth 25 | Set-Content $statePath -Encoding utf8
    $beforeG = [System.IO.File]::ReadAllText($statePath)
    $bbG = @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count
    $r = Invoke-HFile $p @('list')
    if ($r.Exit -ne 0 -and $r.Err -like '*NEWER*' -and [System.IO.File]::ReadAllText($statePath) -eq $beforeG -and
        @(Get-ChildItem (Join-Path $p '.harness') -Filter 'tasks.json.corrupt-*').Count -eq $bbG) {
        $script:Pass++; Write-Host 'PASS  T-27g newer-schema board refused (gate precedes rebuild path)'
    }
    else { $script:Fail++; $script:Failures += 'T-27g'; Write-Host "FAIL  T-27g — exit=$($r.Exit) err='$($r.Err.Trim())'" }
}

# h: legacy (pre-IMP-005) add-detail format -> engine defaults, rest of journal replays.
# Rewrite at the DECODED level: PS 5.1 journals escape ' as \u0027, PS 7 does not -
# raw-text regex would be edition-dependent.
$jLines = Get-Content $journalPath | ForEach-Object {
    $e = $_ | ConvertFrom-Json
    if ($e.cmd -eq 'add' -and $e.detail -match " agent=\S+ priority=\d+ desc='.*' outcome='.*' accept='.*'$") {
        $e.detail = $e.detail -replace " agent=\S+ priority=\d+ desc='.*' outcome='.*' accept='[^']*'$", ''
        $e | ConvertTo-Json -Compress
    }
    else { $_ }
}
Set-Content $journalPath -Value $jLines -Encoding utf8
Set-Content $statePath -Value $corruptPayload -Encoding utf8
$r = Invoke-HFile $p @('list')
$stH = Read-StateJson $statePath
$tH = @($stH.tasks | Where-Object { $_.id -eq 'T001' })[0]
if ($r.Exit -eq 0 -and $stH -and $tH.agent -eq 'implementer' -and [int]$tH.priority -eq 5 -and $tH.description -eq '' -and
    $tH.title -eq 'rebuild target' -and $tH.status -eq 'Completed') {
    $script:Pass++; Write-Host 'PASS  T-27h legacy add-detail falls back to engine defaults'
}
else { $script:Fail++; $script:Failures += 'T-27h'; Write-Host "FAIL  T-27h — agent=$($tH.agent) prio=$($tH.priority) desc='$($tH.description)'" }

# ---------------------------------------------------------------- T-66 issue-map verb (issue #66, D-013)
# GitHub issue titles must carry the board task-ID prefix ('T<digits>:'); issue-map
# validates a gh-exported issues JSON (array, or an object with an .issues array)
# against the board. Read-only: no journal/state writes; corrupt/schema-invalid
# board state is a clear error, never repaired. Exits 0/1/2 = pass/fail/
# malformed input or unreadable board state.
# Board fixture: T001 + T002. NB: the board-side uniqueness guard (duplicate -Id on
# add refused) is already covered by T-02b in this suite; per the brief T-66g is NOT
# duplicated here — T-02b staying green is that regression check.
$p = New-TestProject 'proj-issuemap'
Run-H $p @('init')
Run-H $p @('add', '-Title', 'issue map target one', '-Files', 'a.txt')   # T001
Run-H $p @('add', '-Title', 'issue map target two', '-Files', 'b.txt')   # T002
$imDir = Join-Path $p 'issues'
New-Item -ItemType Directory -Force -Path $imDir | Out-Null

# a: title without prefix -> FAIL, exit 1
$imA = Join-Path $imDir 'a.json'
Set-Content $imA -Value '[{"number":1,"title":"no prefix here","body":"see T001","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HFile $p @('issue-map', '-Issues', $imA)
if ($r.Exit -eq 1 -and $r.Out.Contains('[FAIL] #1') -and $r.Out.Contains('missing task-ID prefix') -and
    $r.Out.Contains('issue-map: 1 checked, 1 failed')) {
    $script:Pass++; Write-Host 'PASS  T-66a title without prefix -> FAIL, exit 1'
}
else { $script:Fail++; $script:Failures += 'T-66a'; Write-Host "FAIL  T-66a — exit=$($r.Exit) out='$($r.Out)'" }

# b: title T014: where the issue number is 14 and no board task T014 exists
#    -> FAIL 'unknown task ID' + issue-number/task-ID confusion wording
$imB = Join-Path $imDir 'b.json'
Set-Content $imB -Value '[{"number":14,"title":"T014: something","body":"T014","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HFile $p @('issue-map', '-Issues', $imB)
if ($r.Exit -eq 1 -and $r.Out.Contains('unknown task ID') -and $r.Out.Contains('possible issue-number/task-ID confusion')) {
    $script:Pass++; Write-Host 'PASS  T-66b unknown task ID + issue-number/task-ID confusion wording'
}
else { $script:Fail++; $script:Failures += 'T-66b'; Write-Host "FAIL  T-66b — exit=$($r.Exit) out='$($r.Out)'" }

# c: two OPEN issues with the same valid board ID -> BOTH FAIL 'duplicate task-ID mapping'
$imC = Join-Path $imDir 'c.json'
Set-Content $imC -Value '[{"number":21,"title":"T001: first","body":"ref T001 here","state":"OPEN"},{"number":22,"title":"T001: second","body":"ref T001 here","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HFile $p @('issue-map', '-Issues', $imC)
$dupCount = [regex]::Matches($r.Out, 'duplicate task-ID mapping').Count
if ($r.Exit -eq 1 -and $dupCount -eq 2 -and $r.Out.Contains('[FAIL] #21') -and $r.Out.Contains('[FAIL] #22') -and
    $r.Out.Contains('issue-map: 2 checked, 2 failed')) {
    $script:Pass++; Write-Host 'PASS  T-66c duplicate task-ID mapping fails every issue carrying the ID'
}
else { $script:Fail++; $script:Failures += 'T-66c'; Write-Host "FAIL  T-66c — exit=$($r.Exit) dups=$dupCount out='$($r.Out)'" }

# d: valid title but the body lacks the ID token -> FAIL 'body does not reference'
$imD = Join-Path $imDir 'd.json'
Set-Content $imD -Value '[{"number":31,"title":"T002: work item","body":"no identifier in body","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HFile $p @('issue-map', '-Issues', $imD)
if ($r.Exit -eq 1 -and $r.Out.Contains('[FAIL] #31') -and $r.Out.Contains('body does not reference')) {
    $script:Pass++; Write-Host 'PASS  T-66d body lacking the ID token -> FAIL'
}
else { $script:Fail++; $script:Failures += 'T-66d'; Write-Host "FAIL  T-66d — exit=$($r.Exit) out='$($r.Out)'" }

# e: fully valid unique issue -> PASS, exit 0, correct summary; state + journal untouched (read-only)
$imE = Join-Path $imDir 'e.json'
Set-Content $imE -Value '[{"number":41,"title":"T001: implement thing","body":"fully covers T001 for real","state":"OPEN"}]' -Encoding UTF8
$stHash0 = (Get-FileHash (Join-Path $p '.harness\tasks.json')).Hash
$jrnHash0 = (Get-FileHash (Join-Path $p '.harness\journal.jsonl')).Hash
$r = Invoke-HFile $p @('issue-map', '-Issues', $imE)
if ($r.Exit -eq 0 -and $r.Out.Contains('[PASS] #41') -and $r.Out.Contains('issue-map: 1 checked, 0 failed') -and
    (Get-FileHash (Join-Path $p '.harness\tasks.json')).Hash -eq $stHash0 -and
    (Get-FileHash (Join-Path $p '.harness\journal.jsonl')).Hash -eq $jrnHash0) {
    $script:Pass++; Write-Host 'PASS  T-66e fully valid issue -> PASS, exit 0, state + journal untouched'
}
else { $script:Fail++; $script:Failures += 'T-66e'; Write-Host "FAIL  T-66e — exit=$($r.Exit) out='$($r.Out)'" }

# f: CLOSED issue with violations -> ignored by default (exit 0)
$imF = Join-Path $imDir 'f.json'
Set-Content $imF -Value '[{"number":51,"title":"bad title no prefix","body":"x","state":"CLOSED"}]' -Encoding UTF8
$r = Invoke-HFile $p @('issue-map', '-Issues', $imF)
if ($r.Exit -eq 0 -and $r.Out.Contains('issue-map: 0 checked, 0 failed') -and -not $r.Out.Contains('[FAIL]')) {
    $script:Pass++; Write-Host 'PASS  T-66f CLOSED issue with violations ignored by default'
}
else { $script:Fail++; $script:Failures += 'T-66f'; Write-Host "FAIL  T-66f — exit=$($r.Exit) out='$($r.Out)'" }

# f2: the same CLOSED issue IS checked with -All (exit 1)
$r = Invoke-HFile $p @('issue-map', '-Issues', $imF, '-All')
if ($r.Exit -eq 1 -and $r.Out.Contains('[FAIL] #51') -and $r.Out.Contains('missing task-ID prefix') -and
    $r.Out.Contains('issue-map: 1 checked, 1 failed')) {
    $script:Pass++; Write-Host 'PASS  T-66f2 -All includes CLOSED issues (exit 1)'
}
else { $script:Fail++; $script:Failures += 'T-66f2'; Write-Host "FAIL  T-66f2 — exit=$($r.Exit) out='$($r.Out)'" }

# h: malformed issues file (unparseable) and missing file -> clear error, exit 2
$imH = Join-Path $imDir 'broken.json'
Set-Content $imH -Value '{ broken json' -Encoding UTF8
$r = Invoke-HFile $p @('issue-map', '-Issues', $imH)
$r2 = Invoke-HFile $p @('issue-map', '-Issues', (Join-Path $imDir 'does-not-exist.json'))
if ($r.Exit -eq 2 -and $r.Err.Contains('issue-map') -and $r2.Exit -eq 2 -and $r2.Err.Contains('not found')) {
    $script:Pass++; Write-Host 'PASS  T-66h malformed + missing issues file -> error, exit 2'
}
else { $script:Fail++; $script:Failures += 'T-66h'; Write-Host "FAIL  T-66h — exits=$($r.Exit)/$($r2.Exit) err='$($r.Err)'/'$($r2.Err)'" }

# i: '.issues' wrapper accepted; state matching is case-insensitive ('open' is checked)
$imI = Join-Path $imDir 'i.json'
Set-Content $imI -Value '{"issues":[{"number":61,"title":"T002: wrapped","body":"mentions T002 here","state":"open"}]}' -Encoding UTF8
$r = Invoke-HFile $p @('issue-map', '-Issues', $imI)
if ($r.Exit -eq 0 -and $r.Out.Contains('[PASS] #61') -and $r.Out.Contains('issue-map: 1 checked, 0 failed')) {
    $script:Pass++; Write-Host 'PASS  T-66i .issues wrapper + case-insensitive state accepted'
}
else { $script:Fail++; $script:Failures += 'T-66i'; Write-Host "FAIL  T-66i — exit=$($r.Exit) out='$($r.Out)'" }

# j + k (PR #71 review regression, issue #66): issue-map must NEVER repair a
# corrupt or schema-invalid tasks.json (Read-State -ReadOnly). It fails safe
# (exit 2, clear error) leaving tasks.json + journal.jsonl byte-identical and
# creating NO tasks.json.corrupt-* backup. Separate project so the shared
# fixture board above stays intact; a valid journal is present on purpose -
# the pre-fix engine would have replayed it (rebuild) and exited 0.
$pJ = New-TestProject 'proj-issuemap-strict'
Run-H $pJ @('init')
Run-H $pJ @('add', '-Title', 'strict board task', '-Files', 'c.txt')   # T001
$imJ = Join-Path $pJ 'issues'
New-Item -ItemType Directory -Force -Path $imJ | Out-Null
$imJFile = Join-Path $imJ 'strict.json'
Set-Content $imJFile -Value '[{"number":91,"title":"T001: strict read-only","body":"refs T001","state":"OPEN"}]' -Encoding UTF8
$stJ = Join-Path $pJ '.harness\tasks.json'
$jrnJ = Join-Path $pJ '.harness\journal.jsonl'
$hDirJ = Join-Path $pJ '.harness'

# j: corrupt tasks.json (unparseable JSON) -> exit 2, nothing written
Set-Content $stJ -Value '{"version": 1, "tasks": [ OOPS not json' -Encoding UTF8
$stH0 = (Get-FileHash $stJ).Hash
$jrnH0 = (Get-FileHash $jrnJ).Hash
$bk0 = @(Get-ChildItem $hDirJ -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
$r = Invoke-HFile $pJ @('issue-map', '-Issues', $imJFile)
$bk1 = @(Get-ChildItem $hDirJ -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
if ($r.Exit -eq 2 -and $r.Err.Contains('issue-map') -and $r.Err.Contains('unparseable') -and
    $r.Err.Contains('refuses to repair') -and
    (Get-FileHash $stJ).Hash -eq $stH0 -and (Get-FileHash $jrnJ).Hash -eq $jrnH0 -and
    $bk1 -eq $bk0 -and $bk1 -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-66j corrupt tasks.json -> exit 2, state+journal untouched, no backup (no repair)'
}
else { $script:Fail++; $script:Failures += 'T-66j'; Write-Host "FAIL  T-66j — exit=$($r.Exit) st=$stH0=>$((Get-FileHash $stJ).Hash) jrn=$jrnH0=>$((Get-FileHash $jrnJ).Hash) bk=$bk0=>$bk1 err='$($r.Err)'" }

# k: schema-invalid tasks.json (valid JSON, missing required field) -> same contract
Set-Content $stJ -Value '{"version":1,"project":"proj-issuemap-strict","tasks":[]}' -Encoding UTF8
$stH0 = (Get-FileHash $stJ).Hash
$r = Invoke-HFile $pJ @('issue-map', '-Issues', $imJFile)
$bk1 = @(Get-ChildItem $hDirJ -Filter 'tasks.json.corrupt-*' -ErrorAction SilentlyContinue).Count
if ($r.Exit -eq 2 -and $r.Err.Contains('issue-map') -and $r.Err.Contains('schema violation') -and
    $r.Err.Contains('refuses to repair') -and
    (Get-FileHash $stJ).Hash -eq $stH0 -and (Get-FileHash $jrnJ).Hash -eq $jrnH0 -and
    $bk1 -eq 0) {
    $script:Pass++; Write-Host 'PASS  T-66k schema-invalid tasks.json -> exit 2, state+journal untouched, no backup (no repair)'
}
else { $script:Fail++; $script:Failures += 'T-66k'; Write-Host "FAIL  T-66k — exit=$($r.Exit) st=$stH0=>$((Get-FileHash $stJ).Hash) bk=$bk1 err='$($r.Err)'" }

# ---------------------------------------------------------------- T-90 issue-map board-match validation (issue #90, F008)
# The enforced core is a BOARD MATCH, not a 'T\d+:' grammar: the candidate prefix
# token is the exact text before the first ':' and must exactly (case-sensitively)
# match a board task id - whatever `add -Id` accepts (F/PH/I85/P0 forms included;
# the engine auto-generates T### but validates no id grammar). T-title behaviour is
# unchanged (the T-66 series above stays green). Fail closed: empty/absent token,
# near-miss, wrong case, unknown id, missing body reference, duplicates; malformed
# input keeps exit-2 semantics.
# Board fixture: T001 (auto) + F005 + PH3 + I85C + P01 (manual -Id).
$p90 = New-TestProject 'proj-issuemap-90'
Run-H $p90 @('init')
Run-H $p90 @('add', '-Title', 'board task one', '-Files', 'a.txt')                 # T001
Run-H $p90 @('add', '-Id', 'F005', '-Title', 'docs task', '-Files', 'd.txt')
Run-H $p90 @('add', '-Id', 'PH3', '-Title', 'phase task', '-Files', 'p.txt')
Run-H $p90 @('add', '-Id', 'I85C', '-Title', 'gate task', '-Files', 'g.txt')
Run-H $p90 @('add', '-Id', 'P01', '-Title', 'policy task', '-Files', 'x.txt')
$im90Dir = Join-Path $p90 'issues'
New-Item -ItemType Directory -Force -Path $im90Dir | Out-Null

# a: the real-world #90 repro - issue #87 titled 'F005: ...' with a body reference
#    -> PASS (pre-fix: 'missing task-ID prefix'; #88/#89 = F006/F007, same shape)
$im90A = Join-Path $im90Dir 'a.json'
Set-Content $im90A -Value '[{"number":87,"title":"F005: Docs - issue-map wording","body":"corrective for the F005 board task","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HFile $p90 @('issue-map', '-Issues', $im90A)
if ($r.Exit -eq 0 -and $r.Out.Contains('[PASS] #87 F005') -and $r.Out.Contains('issue-map: 1 checked, 0 failed')) {
    $script:Pass++; Write-Host 'PASS  T-90a F-series title (F005:) passes via board match'
}
else { $script:Fail++; $script:Failures += 'T-90a'; Write-Host "FAIL  T-90a — exit=$($r.Exit) out='$($r.Out)'" }

# b: other non-T board-id forms (PH3 / I85C / P01) in one file -> all PASS
$im90B = Join-Path $im90Dir 'b.json'
Set-Content $im90B -Value '[{"number":101,"title":"PH3: phase work","body":"for PH3","state":"OPEN"},{"number":102,"title":"I85C: gate work","body":"refs I85C","state":"OPEN"},{"number":103,"title":"P01: policy work","body":"covers P01","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HFile $p90 @('issue-map', '-Issues', $im90B)
if ($r.Exit -eq 0 -and $r.Out.Contains('[PASS] #101 PH3') -and $r.Out.Contains('[PASS] #102 I85C') -and
    $r.Out.Contains('[PASS] #103 P01') -and $r.Out.Contains('issue-map: 3 checked, 0 failed')) {
    $script:Pass++; Write-Host 'PASS  T-90b PH/I85/P0-form titles pass via board match'
}
else { $script:Fail++; $script:Failures += 'T-90b'; Write-Host "FAIL  T-90b — exit=$($r.Exit) out='$($r.Out)'" }

# c: unknown ids refused - 'T005:' (issue #5, no board T005) keeps the
#    issue-number/task-ID confusion wording (generalized to any prefix);
#    garbage prefix 'X999:' refused as unknown
$im90C = Join-Path $im90Dir 'c.json'
Set-Content $im90C -Value '[{"number":5,"title":"T005: nope","body":"T005","state":"OPEN"},{"number":9,"title":"X999: junk","body":"X999","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HFile $p90 @('issue-map', '-Issues', $im90C)
if ($r.Exit -eq 1 -and $r.Out.Contains('issue-map: 2 checked, 2 failed') -and
    $r.Out.Contains('unknown task ID T005') -and $r.Out.Contains('possible issue-number/task-ID confusion') -and
    $r.Out.Contains('unknown task ID X999')) {
    $script:Pass++; Write-Host 'PASS  T-90c unknown T005/X999 refused (confusion wording generalized)'
}
else { $script:Fail++; $script:Failures += 'T-90c'; Write-Host "FAIL  T-90c — exit=$($r.Exit) out='$($r.Out)'" }

# d: the #90 trap - retitling to an EXISTING but WRONG board id ('T001:' while the
#    body is about F005) is refused by the body-reference check, never accepted
$im90D = Join-Path $im90Dir 'd.json'
Set-Content $im90D -Value '[{"number":87,"title":"T001: Docs - retitled to silence the gate","body":"corrective for the F005 board task","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HFile $p90 @('issue-map', '-Issues', $im90D)
if ($r.Exit -eq 1 -and $r.Out.Contains('[FAIL] #87') -and $r.Out.Contains('body does not reference the task ID')) {
    $script:Pass++; Write-Host 'PASS  T-90d existing-but-wrong id (T001 trap) refused via body reference'
}
else { $script:Fail++; $script:Failures += 'T-90d'; Write-Host "FAIL  T-90d — exit=$($r.Exit) out='$($r.Out)'" }

# e: malformed tokens fail closed: empty token (': ...') and colon-less title ->
#    'missing task-ID prefix'; near-miss 'F005x' and wrong case 'f005' -> unknown
$im90E = Join-Path $im90Dir 'e.json'
Set-Content $im90E -Value '[{"number":11,"title":": empty token","body":"F005","state":"OPEN"},{"number":12,"title":"F005x: near miss","body":"F005x","state":"OPEN"},{"number":13,"title":"f005: wrong case","body":"f005","state":"OPEN"},{"number":14,"title":"F005","body":"F005","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HFile $p90 @('issue-map', '-Issues', $im90E)
$missCount = [regex]::Matches($r.Out, 'missing task-ID prefix').Count
if ($r.Exit -eq 1 -and $r.Out.Contains('issue-map: 4 checked, 4 failed') -and $missCount -eq 2 -and
    $r.Out.Contains('unknown task ID F005x') -and $r.Out.Contains('unknown task ID f005')) {
    $script:Pass++; Write-Host 'PASS  T-90e malformed/near-miss/wrong-case/colon-less tokens refused'
}
else { $script:Fail++; $script:Failures += 'T-90e'; Write-Host "FAIL  T-90e — exit=$($r.Exit) miss=$missCount out='$($r.Out)'" }

# f: body-reference requirement applies to non-T ids too (title matches board id,
#    body does not reference it -> refused)
$im90F = Join-Path $im90Dir 'f.json'
Set-Content $im90F -Value '[{"number":21,"title":"P01: policy work","body":"no identifier in body","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HFile $p90 @('issue-map', '-Issues', $im90F)
if ($r.Exit -eq 1 -and $r.Out.Contains('[FAIL] #21') -and $r.Out.Contains('body does not reference the task ID')) {
    $script:Pass++; Write-Host 'PASS  T-90f non-T id with missing body reference refused'
}
else { $script:Fail++; $script:Failures += 'T-90f'; Write-Host "FAIL  T-90f — exit=$($r.Exit) out='$($r.Out)'" }

# g: uniqueness (IM-4) applies to non-T ids: two issues on F005 -> both fail
$im90G = Join-Path $im90Dir 'g.json'
Set-Content $im90G -Value '[{"number":31,"title":"F005: first","body":"ref F005","state":"OPEN"},{"number":32,"title":"F005: second","body":"ref F005","state":"OPEN"}]' -Encoding UTF8
$r = Invoke-HFile $p90 @('issue-map', '-Issues', $im90G)
$dup90Count = [regex]::Matches($r.Out, 'duplicate task-ID mapping').Count
if ($r.Exit -eq 1 -and $dup90Count -eq 2 -and $r.Out.Contains('[FAIL] #31') -and $r.Out.Contains('[FAIL] #32')) {
    $script:Pass++; Write-Host 'PASS  T-90g duplicate non-T id mapping fails every issue carrying the ID'
}
else { $script:Fail++; $script:Failures += 'T-90g'; Write-Host "FAIL  T-90g — exit=$($r.Exit) dups=$dup90Count out='$($r.Out)'" }

# h: exit-2 semantics preserved on the non-T fixture board (malformed issues input)
$im90H = Join-Path $im90Dir 'broken.json'
Set-Content $im90H -Value '{ broken json' -Encoding UTF8
$r = Invoke-HFile $p90 @('issue-map', '-Issues', $im90H)
if ($r.Exit -eq 2 -and $r.Err.Contains('issue-map')) {
    $script:Pass++; Write-Host 'PASS  T-90h malformed input on non-T board -> exit 2'
}
else { $script:Fail++; $script:Failures += 'T-90h'; Write-Host "FAIL  T-90h — exit=$($r.Exit) err='$($r.Err)'" }

# ---------------------------------------------------------------- summary
Write-Host ''
Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Failures.Count) { Write-Host "Failed: $($script:Failures -join ', ')"; exit 1 }
exit 0
