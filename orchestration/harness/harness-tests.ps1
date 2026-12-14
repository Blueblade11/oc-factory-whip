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
Assert-Throws 'T-03d impl-done before start refused' $p @('impl-done', '-Id', 'T001')
Assert-Ok 'T-03e start T001' $p @('start', '-Id', 'T001') 'T001 -> InProgress'
Assert-Ok 'T-03f impl-done T001' $p @('impl-done', '-Id', 'T001') 'T001 -> AwaitingVerification'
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
Run-H $p @('impl-done', '-Id', 'T001')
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
Run-H $p @('impl-done', '-Id', 'T001')   # T001 releases claims (leaves InProgress window)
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
Run-H $p @('impl-done', '-Id', 'T001')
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
Run-H $p @('impl-done', '-Id', 'T001')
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

# ---------------------------------------------------------------- summary
Write-Host ''
Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Failures.Count) { Write-Host "Failed: $($script:Failures -join ', ')"; exit 1 }
exit 0

