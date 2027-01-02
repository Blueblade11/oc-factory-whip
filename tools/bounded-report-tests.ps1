#Requires -Version 7.0
# Hermetic fixture tests for bounded report rendering in the harness shim
# (T511, issue #667; builds on T313 engine byte-cap rotation).
. (Join-Path $PSScriptRoot 't511-test-helpers.ps1')

$shim = Join-Path (Split-Path -Parent $PSScriptRoot) 'orchestration/harness/harness.ps1'
$module = Join-Path (Split-Path -Parent $PSScriptRoot) 'modules/factory-core/engine/harness.ps1'
$tmp = New-T511TempDir 't511-report'
$hDir = Join-Path $tmp '.harness'
New-Item -ItemType Directory -Force -Path $hDir | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)

# Fabricate a canonical journal (25 completed + 5 active), then let the engine's
# own journal replay construct tasks.json. Deterministic, no gh/network.
$now = (Get-Date).ToUniversalTime().ToString('o')
$events = @([ordered]@{ at = $now; cmd = 'init'; task = ''; detail = 'initialized harness (maxParallel=20)' })
for ($i = 1; $i -le 30; $i++) {
    $id = 'T{0:D3}' -f $i
    $addDetail = "title='Task $i bounded render check' deps=[] files=[src/$id.ps1] verify=[1] agent=implementer priority=1 desc='Description for $id' outcome='Bounded context' accept='1. Active tasks plus last N completed visible'"
    $events += [ordered]@{ at = $now; cmd = 'add'; task = $id; detail = $addDetail }
    if ($i -le 25) {
        $events += [ordered]@{ at = $now; cmd = 'complete'; task = $id; detail = "deliverables=[docs/$id.md]" }
    }
    else {
        $events += [ordered]@{ at = $now; cmd = 'start'; task = $id; detail = '' }
    }
}
$journalText = (($events | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 4 }) -join "`n") + "`n"
[System.IO.File]::WriteAllText((Join-Path $hDir 'journal.jsonl'), $journalText, $utf8)
# Trigger engine journal replay to produce canonical tasks.json.
[System.IO.File]::WriteAllText((Join-Path $hDir 'tasks.json'), 'not-json{{{', $utf8)
$null = Invoke-T511Script $shim @('list', '-Project', $tmp)
$rebuilt = Get-Content (Join-Path $hDir 'tasks.json') -Raw | ConvertFrom-Json
Assert-T511 'R0 journal replay seeded 30 canonical tasks (25 Completed, 5 active)' (@($rebuilt.tasks).Count -eq 30 -and @($rebuilt.tasks | Where-Object { $_.status -eq 'Completed' }).Count -eq 25)

# 1. Forwarding parity (help) and default bounded render.
$a = & pwsh -NoProfile -ExecutionPolicy Bypass -File $shim help 2>&1 | Out-String
$b = & pwsh -NoProfile -ExecutionPolicy Bypass -File $module help 2>&1 | Out-String
Assert-T511 'R1 help output identical to module engine' ($a -eq $b -and $a -match 'task board engine') 'help parity'
$r1 = Invoke-T511Script $shim @('report', '-Project', $tmp)
Assert-T511 'R2 default report exits 0' ($r1.Exit -eq 0 -and $r1.Out -match 'Report rendered') $r1.Out
$tasksDoc = [System.IO.File]::ReadAllText((Join-Path $hDir 'TASKS.md'), [System.Text.Encoding]::UTF8)
$delivDoc = [System.IO.File]::ReadAllText((Join-Path $hDir 'DELIVERABLES.md'), [System.Text.Encoding]::UTF8)
$stateDoc = [System.IO.File]::ReadAllText((Join-Path $hDir 'PROJECT_STATE.md'), [System.Text.Encoding]::UTF8)
Assert-T511 'R3 TASKS.md keeps all active + last 20 completed' ($tasksDoc.Contains('## T030 ') -and $tasksDoc.Contains('## T006 ') -and -not $tasksDoc.Contains('## T001 ') -and -not $tasksDoc.Contains('## T005 '))
Assert-T511 'R4 TASKS.md carries harness.ps1 list/next/report pointer' ($tasksDoc.Contains('harness.ps1 list/next/report'))
Assert-T511 'R5 DELIVERABLES.md bounded to last 20 + Outstanding work' ($delivDoc.Contains('## T006 -') -and -not $delivDoc.Contains('## T001 -') -and $delivDoc.Contains('## Outstanding work'))
Assert-T511 'R6 PROJECT_STATE.md caps milestones with count + pointer' ($stateDoc.Contains('older completed milestones omitted') -and $stateDoc.Contains('milestones-<year>.md') -and $stateDoc.Contains('harness.ps1 list/next/report'))

# 2. Parameterized caps (-KeepCompleted 3 -KeepMilestones 4).
$r2 = Invoke-T511Script $shim @('report', '-Project', $tmp, '-KeepCompleted', '3', '-KeepMilestones', '4')
Assert-T511 'R7 parameterized report exits 0' ($r2.Exit -eq 0) $r2.Out
$tasks2 = [System.IO.File]::ReadAllText((Join-Path $hDir 'TASKS.md'), [System.Text.Encoding]::UTF8)
$deliv2 = [System.IO.File]::ReadAllText((Join-Path $hDir 'DELIVERABLES.md'), [System.Text.Encoding]::UTF8)
$state2 = [System.IO.File]::ReadAllText((Join-Path $hDir 'PROJECT_STATE.md'), [System.Text.Encoding]::UTF8)
Assert-T511 'R8 TASKS.md active + last 3 completed' ($tasks2.Contains('## T023 ') -and -not $tasks2.Contains('## T022 ') -and $tasks2.Contains('## T030 '))
Assert-T511 'R9 DELIVERABLES.md last 3 verified blocks' ($deliv2.Contains('## T023 -') -and -not $deliv2.Contains('## T022 -'))
Assert-T511 'R10 PROJECT_STATE.md last 4 milestones + count 21' (($state2 -split "`n" | Where-Object { $_ -match '^- \*\*T\d+\*\*.*deliverables:' }).Count -eq 4 -and $state2.Contains('21 older completed milestones omitted'))

# 3. Repeat render is a no-op (no duplicate pointers, no extra archive events).
$tasksHash1 = (Get-FileHash (Join-Path $hDir 'TASKS.md') -Algorithm SHA256).Hash
$stateHash1 = (Get-FileHash (Join-Path $hDir 'PROJECT_STATE.md') -Algorithm SHA256).Hash
$journalBefore = @(Get-Content (Join-Path $hDir 'journal.jsonl') | Where-Object { $_ -like '*"cmd":"archive"*' }).Count
$r3 = Invoke-T511Script $shim @('report', '-Project', $tmp, '-KeepCompleted', '3', '-KeepMilestones', '4')
$tasksHash2 = (Get-FileHash (Join-Path $hDir 'TASKS.md') -Algorithm SHA256).Hash
$stateHash2 = (Get-FileHash (Join-Path $hDir 'PROJECT_STATE.md') -Algorithm SHA256).Hash
$journalAfter = @(Get-Content (Join-Path $hDir 'journal.jsonl') | Where-Object { $_ -like '*"cmd":"archive"*' }).Count
Assert-T511 'R11 repeat parameterized report is byte-stable' ($tasksHash1 -eq $tasksHash2 -and $stateHash1 -eq $stateHash2)
Assert-T511 'R12 no duplicate pointer lines' ((@([System.IO.File]::ReadAllText((Join-Path $hDir 'TASKS.md'), [System.Text.Encoding]::UTF8) -split "`n" | Where-Object { $_ -match 'Bounded view:' })).Count -eq 1)
Assert-T511 'R13 repeat report adds no archive events' ($journalAfter -eq $journalBefore)

# 4. -KeepCompleted:0 via colon form; list works through shim.
$r4 = Invoke-T511Script $shim @('report', '-Project', $tmp, '-KeepCompleted:0', '-KeepMilestones:0')
$tasks4 = [System.IO.File]::ReadAllText((Join-Path $hDir 'TASKS.md'), [System.Text.Encoding]::UTF8)
$state4 = [System.IO.File]::ReadAllText((Join-Path $hDir 'PROJECT_STATE.md'), [System.Text.Encoding]::UTF8)
Assert-T511 'R14 colon-form caps reach shim' ($r4.Exit -eq 0 -and -not $tasks4.Contains('## T023 ') -and $state4.Contains('25 older completed milestones omitted')) $r4.Out
$r5 = Invoke-T511Script $shim @('list', '-Project', $tmp)
Assert-T511 'R15 list command forwards through shim' ($r5.Exit -eq 0 -and $r5.Out -match 'T030') $r5.Out

# 5. Direct canonical module engine report is bounded (T557, issue #739).
# Reset rendered/archive outputs after R14's cap-0 run so this block tests a clean default render.
Remove-Item -LiteralPath (Join-Path $hDir 'archive') -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $hDir 'TASKS.md') -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $hDir 'DELIVERABLES.md') -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $hDir 'PROJECT_STATE.md') -Force -ErrorAction SilentlyContinue
$rm = Invoke-T511Script $module @('report', '-Project', $tmp)
Assert-T511 'R16 direct module report exits 0' ($rm.Exit -eq 0 -and $rm.Out -match 'Report rendered') $rm.Out
$tasksM = [System.IO.File]::ReadAllText((Join-Path $hDir 'TASKS.md'), [System.Text.Encoding]::UTF8)
$delivM = [System.IO.File]::ReadAllText((Join-Path $hDir 'DELIVERABLES.md'), [System.Text.Encoding]::UTF8)
$stateM = [System.IO.File]::ReadAllText((Join-Path $hDir 'PROJECT_STATE.md'), [System.Text.Encoding]::UTF8)
Assert-T511 'R17 direct module TASKS.md keeps active + last 20 completed' ($tasksM.Contains('## T030 ') -and $tasksM.Contains('## T006 ') -and -not $tasksM.Contains('## T001 ') -and -not $tasksM.Contains('## T005 '))
Assert-T511 'R18 direct module TASKS.md carries pointer' ($tasksM.Contains('harness.ps1 list/next/report'))
Assert-T511 'R19 direct module DELIVERABLES.md bounded + Outstanding work' ($delivM.Contains('## T006 -') -and -not $delivM.Contains('## T001 -') -and $delivM.Contains('## Outstanding work'))
Assert-T511 'R20 direct module PROJECT_STATE.md caps milestones' ($stateM.Contains('older completed milestones omitted') -and $stateM.Contains('harness.ps1 list/next/report'))
# R20b (T557 corrective): overflowing milestones exist exactly once across live+archive.
$stateLive = [System.IO.File]::ReadAllText((Join-Path $hDir 'PROJECT_STATE.md'), [System.Text.Encoding]::UTF8)
$stateArch = ''
$archDir = Join-Path $hDir 'archive'
if (Test-Path -LiteralPath $archDir) {
    Get-ChildItem -LiteralPath $archDir -Filter 'PROJECT_STATE-*.md' -File | Sort-Object Name | ForEach-Object { $stateArch += [System.IO.File]::ReadAllText($_.FullName, [System.Text.Encoding]::UTF8) }
}
$milOnce = $true
for ($mi2 = 1; $mi2 -le 25; $mi2++) { $tid = 'T{0:D3}' -f $mi2; $hits = [regex]::Matches(($stateArch + "`n" + $stateLive), "(?m)^- \*\*$tid\*\* ").Count; if ($hits -ne 1) { $milOnce = $false } }
Assert-T511 'R20b overflowing milestones exist exactly once across live+archive' $milOnce

# 6. -Project <path> report argument order works (shim + module).
$ra = Invoke-T511Script $shim @('-Project', $tmp, 'report')
Assert-T511 'R21 shim -Project <path> report exits 0' ($ra.Exit -eq 0 -and $ra.Out -match 'Report rendered') $ra.Out
$rb = Invoke-T511Script $module @('-Project', $tmp, 'report')
Assert-T511 'R22 module -Project <path> report exits 0' ($rb.Exit -eq 0 -and $rb.Out -match 'Report rendered') $rb.Out

# 7. Direct module forwarding of caps (space + colon forms).
$rc = Invoke-T511Script $module @('report', '-Project', $tmp, '-KeepCompleted', '3', '-KeepMilestones', '4')
Assert-T511 'R23 module parameterized report exits 0' ($rc.Exit -eq 0) $rc.Out
$tasksC = [System.IO.File]::ReadAllText((Join-Path $hDir 'TASKS.md'), [System.Text.Encoding]::UTF8)
$stateC = [System.IO.File]::ReadAllText((Join-Path $hDir 'PROJECT_STATE.md'), [System.Text.Encoding]::UTF8)
Assert-T511 'R24 module TASKS.md active + last 3 completed' ($tasksC.Contains('## T023 ') -and -not $tasksC.Contains('## T022 ') -and $tasksC.Contains('## T030 '))
$rd = Invoke-T511Script $module @('report', '-Project', $tmp, '-KeepCompleted:0', '-KeepMilestones:0')
$tasksD = [System.IO.File]::ReadAllText((Join-Path $hDir 'TASKS.md'), [System.Text.Encoding]::UTF8)
$stateD = [System.IO.File]::ReadAllText((Join-Path $hDir 'PROJECT_STATE.md'), [System.Text.Encoding]::UTF8)
Assert-T511 'R25 module colon-form caps reach engine' ($rd.Exit -eq 0 -and -not $tasksD.Contains('## T023 ') -and $stateD.Contains('25 older completed milestones omitted')) $rd.Out

# 8. T580 (#764): standalone Invoke-T511BoundedReport aligns the omission pointer
# with the kept window (derive the function from the module AST + archive stubs so
# the engine CLI never runs; board completed count 5 != live milestone lines 8).
$bTmp = New-T511TempDir 't580-bounded'
$bH = Join-Path $bTmp '.harness'
New-Item -ItemType Directory -Force -Path $bH | Out-Null
$bBoard = @{ tasks = @(1..5 | ForEach-Object { [ordered]@{ id = ('T{0:D3}' -f $_); status = 'Completed'; title = "Done $_" } }) } | ConvertTo-Json -Depth 5
[System.IO.File]::WriteAllText((Join-Path $bH 'tasks.json'), $bBoard, $utf8)
$bLines = @('# Project State - t580', '', '## Completed milestones', '')
for ($i = 1; $i -le 8; $i++) { $bLines += ('- **T{0:D3}** Done {1}' -f $i, $i) }
[System.IO.File]::WriteAllText((Join-Path $bH 'PROJECT_STATE.md'), (($bLines -join "`n") + "`n"), $utf8)
$bAst = [System.Management.Automation.Language.Parser]::ParseFile($module, [ref]$null, [ref]$null)
$bFn = $bAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-T511BoundedReport' }, $true)
Invoke-Expression $bFn.Extent.Text
function Read-ArchiveIndex { param([string]$HarnessDir) return @{} }
function Write-ArchiveIndex { param([string]$HarnessDir, [hashtable]$Index) }
function Invoke-ArchiveRotation { param([string]$HarnessDir, [string]$BaseName, [string[]]$Blocks, [hashtable]$Index) return $false }
$bulk = Get-Command Invoke-T511BoundedReport -CommandType Function -ErrorAction SilentlyContinue
Assert-T511 'T580a standalone bounded report function extracted from module' ($null -ne $bulk)
Invoke-T511BoundedReport -ProjectPath $bTmp -KeepCompleted 20 -KeepMilestones 3
$bState1 = [System.IO.File]::ReadAllText((Join-Path $bH 'PROJECT_STATE.md'), [System.Text.Encoding]::UTF8)
$bKept1 = @($bState1 -split "`n" | Where-Object { $_ -match '^- \*\*T\d+\*\*' }).Count
Assert-T511 'T580b omission pointer aligns with kept window (5 omitted of 8, 3 kept)' ($bState1.Contains('> 5 older completed milestones omitted (of 8);') -and $bKept1 -eq 3) ("kept=$bKept1 state=$bState1")
Invoke-T511BoundedReport -ProjectPath $bTmp -KeepCompleted 20 -KeepMilestones 3
$bState2 = [System.IO.File]::ReadAllText((Join-Path $bH 'PROJECT_STATE.md'), [System.Text.Encoding]::UTF8)
Assert-T511 'T580c repeat standalone bounded pass is byte-stable' ($bState1 -eq $bState2) $bState2
Remove-Item -LiteralPath $bTmp -Recurse -Force -ErrorAction SilentlyContinue

Finish-T511Suite
