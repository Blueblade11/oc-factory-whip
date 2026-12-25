# Idle-work scheduling tests (T061 / issue #126)
# Hermetic: builds temp boards, exercises tools/idle-work-scheduler.ps1 behaviour.
# Compatible with Windows PowerShell 5.1 and PowerShell 7+.

$ErrorActionPreference = 'Stop'
$scheduler = Join-Path $PSScriptRoot 'idle-work-scheduler.ps1'
# repo root for the documentation checks below (module checkout: three levels up)
$repo = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repo 'orchestration'))) { $repo = Split-Path -Parent (Split-Path -Parent $repo) }

$pass = 0; $fail = 0; $failures = @()
function T($name, $cond) {
    if ($cond) { $script:pass++; Write-Host "PASS  $name" }
    else { $script:fail++; $script:failures += $name; Write-Host "FAIL  $name" }
}

function New-Board($tasks) {
    $dir = Join-Path $env:TEMP ("t061board-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path (Join-Path $dir '.harness') | Out-Null
    $board = [pscustomobject]@{ version = 1; project = $dir; maxParallel = 3; tasks = $tasks }
    $board | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $dir '.harness\tasks.json') -Encoding UTF8
    return $dir
}

function Task($id, $status, $priority, $files, $deps, $paused, $requiresModel) {
    [pscustomobject]@{
        id = $id; title = $id; description = ''; outcome = 'done'; accept = 'ac';
        agent = 'documenter'; deps = @($deps); priority = $priority; status = $status;
        files = @($files); verify = @(1,2,3,4,5,6); attempts = 0; maxAttempts = 3;
        verification = @(); handoff = $null; usage = $null; deliverables = @();
        blockReason = $null; paused = [bool]$paused; notes = $null; receiptOps = @();
        requiresModel = [bool]$requiresModel
    }
}

function Run-Sched($boardDir, $extra) {
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $argHash = @{ Project = $boardDir; Json = $true }
    for ($i = 0; $i -lt $extra.Count; $i += 2) {
        if ($i + 1 -lt $extra.Count) { $argHash[$extra[$i].TrimStart('-')] = $extra[$i+1] }
    }
    $out = $null
    try { $out = & $scheduler @argHash 2>&1 } catch { $out = $_.Exception.Message }
    $code = $LASTEXITCODE
    if ($code -eq $null) { $code = 1 }
    $json = $null
    try { $json = ($out | Out-String) | ConvertFrom-Json } catch { $json = $null }
    $ErrorActionPreference = $prev
    return @{ Exit = $code; Json = $json; Raw = ($out | Out-String) }
}

# T1 dependency gating
$dir = New-Board @(
    (Task 'A' 'Completed' 2 @('a.md') @() $false $false),
    (Task 'B' 'Pending' 1 @('b.md') @('A') $false $false),
    (Task 'C' 'Pending' 1 @('c.md') @('MISSING') $false $false)
)
$r = Run-Sched $dir @('-PrimaryWaitSec','5')
T 'T061-1 dependency gating includes B when dep completed' ($r.Json.candidateCount -ge 1 -and ($r.Json.priorityOrder -contains 'B'))
T 'T061-2 unmet dep C excluded' (-not ($r.Json.priorityOrder -contains 'C'))
Remove-Item $dir -Recurse -Force

# T2 file-claim conflict
$dir = New-Board @(
    (Task 'X' 'InProgress' 2 @('shared.md') @() $false $false),
    (Task 'Y' 'Ready' 1 @('shared.md') @() $false $false),
    (Task 'Z' 'Ready' 1 @('other.md') @() $false $false)
)
    $r = Run-Sched $dir @('-PrimaryWaitSec','5')
T 'T061-3 conflict excludes Y' (-not ($r.Json.priorityOrder -contains 'Y'))
T 'T061-4 non-conflict Z included' ($r.Json.priorityOrder -contains 'Z')
Remove-Item $dir -Recurse -Force

# T3 paused exclusion
$dir = New-Board @(
    (Task 'P' 'Ready' 1 @('p.md') @() $true $false)
)
    $r = Run-Sched $dir @('-PrimaryWaitSec','5')
T 'T061-5 paused excluded' ($r.Json.candidateCount -eq 0)
T 'T061-6 exit code 1 when no candidates' ($r.Exit -eq 1)
Remove-Item $dir -Recurse -Force

# T4 maxParallel budget
$dir = New-Board @(
    (Task 'I1' 'InProgress' 1 @('i1.md') @() $false $false),
    (Task 'I2' 'InProgress' 1 @('i2.md') @() $false $false),
    (Task 'R1' 'Ready' 1 @('r1.md') @() $false $false),
    (Task 'R2' 'Ready' 2 @('r2.md') @() $false $false),
    (Task 'R3' 'Ready' 3 @('r3.md') @() $false $false)
)
$r = Run-Sched $dir @('-PrimaryWaitSec','5')
T 'T061-7 maxParallel budget slots=1 -> one candidate' ($r.Json.candidateCount -eq 1)
Remove-Item $dir -Recurse -Force

# T5 priority ordering
$dir = New-Board @(
    (Task 'L' 'Ready' 3 @('l.md') @() $false $false),
    (Task 'H' 'Ready' 1 @('h.md') @() $false $false),
    (Task 'M' 'Ready' 2 @('m.md') @() $false $false)
)
$r = Run-Sched $dir @('-PrimaryWaitSec','5')
T 'T061-8 priority order H,M,L' (($r.Json.priorityOrder -join ',') -eq 'H,M,L')
Remove-Item $dir -Recurse -Force

# T6 resource constrained: inference disallowed, non-inference candidates present
$dir = New-Board @(
    (Task 'D' 'Ready' 1 @('d.md') @() $false $false),
    (Task 'E' 'Ready' 1 @('e.md') @() $false $true)
)
$r = Run-Sched $dir @('-PrimaryWaitSec','5','-ResourceOverride','constrained')
T 'T061-9 constrained -> inferencePermitted false' ($r.Json.resource.inferencePermitted -eq $false)
T 'T061-10 candidates still returned' ($r.Json.candidateCount -ge 1)
Remove-Item $dir -Recurse -Force

# T7 unprobeable fail-closed
$dir = New-Board @((Task 'F' 'Ready' 1 @('f.md') @() $false $true))
    $r = Run-Sched $dir @('-PrimaryWaitSec','5')
T 'T061-11 unprobeable -> inferencePermitted false' ($r.Json.resource.inferencePermitted -eq $false)
T 'T061-12 resource state unprobeable' ($r.Json.resource.state -eq 'unprobeable')
Remove-Item $dir -Recurse -Force

# T8 resource ok
$dir = New-Board @((Task 'G' 'Ready' 1 @('g.md') @() $false $true))
$r = Run-Sched $dir @('-PrimaryWaitSec','5','-ResourceOverride','ok')
T 'T061-13 ok -> inferencePermitted true' ($r.Json.resource.inferencePermitted -eq $true)
Remove-Item $dir -Recurse -Force

# T9 no-mutation guarantee
$dir = New-Board @((Task 'N' 'Ready' 1 @('n.md') @() $false $false))
$tp = Join-Path $dir '.harness\tasks.json'
$before = (Get-FileHash $tp).Hash
$r = Run-Sched $dir @('-PrimaryWaitSec','5','-ResourceOverride','ok')
$after = (Get-FileHash $tp).Hash
T 'T061-14 no mutation of tasks.json' ($before -eq $after)
Remove-Item $dir -Recurse -Force

# T10 JSON validity
$dir = New-Board @((Task 'J' 'Ready' 1 @('j.md') @() $false $false))
$r = Run-Sched $dir @('-PrimaryWaitSec','5','-Json')
T 'T061-15 JSON output parses' ($r.Json -ne $null -and $r.Json.candidateCount -eq 1)
Remove-Item $dir -Recurse -Force

# T11 usage error exit 2
    $r = Run-Sched 'C:\no-such-project-xyz' @('-PrimaryWaitSec','5')
T 'T061-16 missing project -> exit 2' ($r.Exit -eq 2)

# T12 non-vacuity spot check: adding a completed dep changes candidate count
$dir = New-Board @(
    (Task 'D1' 'Pending' 1 @('d1.md') @('DEP') $false $false)
)
    $r1 = Run-Sched $dir @('-PrimaryWaitSec','5')
# now mark dep completed by rewriting board
$board = Get-Content (Join-Path $dir '.harness\tasks.json') -Raw | ConvertFrom-Json
$board.tasks += (Task 'DEP' 'Completed' 1 @('dep.md') @() $false $false)
$board | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $dir '.harness\tasks.json') -Encoding UTF8
    $r2 = Run-Sched $dir @('-PrimaryWaitSec','5')
T 'T061-17 non-vacuity: candidate count increases after dep completed' ($r2.Json.candidateCount -gt $r1.Json.candidateCount)
Remove-Item $dir -Recurse -Force

# T20 idle detection: short pause -> no candidates
$dir = New-Board @((Task 'S' 'Ready' 1 @('s.md') @() $false $false))
$r = Run-Sched $dir @('-PrimaryWaitSec','1','-MinIdleWaitSec','2')
T 'T061-20 short pause -> idleDetected false' ($r.Json.idleDetected -eq $false)
T 'T061-21 short pause -> zero candidates' ($r.Json.candidateCount -eq 0)
Remove-Item $dir -Recurse -Force

# T21 genuine wait -> candidates
$dir = New-Board @((Task 'G' 'Ready' 1 @('g.md') @() $false $false))
$r = Run-Sched $dir @('-PrimaryWaitSec','5','-MinIdleWaitSec','2')
T 'T061-22 genuine wait -> idleDetected true' ($r.Json.idleDetected -eq $true)
T 'T061-23 genuine wait -> candidates present' ($r.Json.candidateCount -ge 1)
Remove-Item $dir -Recurse -Force

# T22 resource constrained excludes inference-backed
$dir = New-Board @(
    (Task 'NI' 'Ready' 1 @('ni.md') @() $false $false),
    (Task 'IM' 'Ready' 1 @('im.md') @() $false $true)
)
$r = Run-Sched $dir @('-PrimaryWaitSec','5','-ResourceOverride','constrained')
T 'T061-24 constrained -> NI included' ($r.Json.priorityOrder -contains 'NI')
T 'T061-25 constrained -> IM excluded' (-not ($r.Json.priorityOrder -contains 'IM'))
T 'T061-26 constrained -> IM in excluded' (($r.Json.excluded | ForEach-Object { $_.id }) -contains 'IM')
Remove-Item $dir -Recurse -Force

# T23 unprobeable excludes inference-backed
$dir = New-Board @((Task 'IM2' 'Ready' 1 @('im2.md') @() $false $true))
$r = Run-Sched $dir @('-PrimaryWaitSec','5')
T 'T061-27 unprobeable -> inference excluded' ($r.Json.candidateCount -eq 0)
T 'T061-28 unprobeable -> excluded reason resource_constrained' (($r.Json.excluded | ForEach-Object { $_.reason }) -contains 'resource_constrained')
Remove-Item $dir -Recurse -Force

# Doc presence checks
T 'T061-18 investigation report exists' (Test-Path (Join-Path $repo 'docs\reports\20261217-idle-work-investigation.md'))
T 'T061-19 scheduling policy exists' (Test-Path (Join-Path $repo 'docs\workflow\idle-work-scheduling.md'))

Write-Host ''
Write-Host "Results: $pass passed, $fail failed"
if ($failures.Count) { Write-Host "Failed: $($failures -join ', ')"; exit 1 }
exit 0

