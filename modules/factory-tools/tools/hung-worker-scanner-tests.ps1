# hung-worker-scanner-tests.ps1 - hermetic tests for hung-worker-scanner.ps1
# (T403 / #495). Temp fixtures only; no real project state, no live PIDs unless
# the opt-in process-snapshot block runs against the test process itself.
#
# Run with either edition:
#   pwsh modules/factory-tools/tools/hung-worker-scanner-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/hung-worker-scanner-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$scannerScript = Join-Path $PSScriptRoot 'hung-worker-scanner.ps1'
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('hws-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:NowIso = '2026-01-01T12:00:00Z'

function New-Fixture {
    param([string]$Name)
    $root = Join-Path $work $Name
    $harness = Join-Path $root '.harness'
    New-Item -ItemType Directory -Force -Path $harness | Out-Null
    return [ordered]@{
        Name    = $Name
        Root    = $root
        Harness = $harness
        Tasks   = (Join-Path $harness 'tasks.json')
        Journal = (Join-Path $harness 'journal.jsonl')
        Budget  = (Join-Path $root 'agent-budget.json')
    }
}

function Write-JsonFile {
    param([string]$Path, $Object, [bool]$Bom = $false)
    $json = if ($Object -is [string]) { $Object } else { $Object | ConvertTo-Json -Depth 12 }
    $enc = New-Object System.Text.UTF8Encoding($Bom)
    [System.IO.File]::WriteAllText($Path, $json, $enc)
}

function Write-JournalLines {
    param([string]$Path, [string[]]$Lines)
    [System.IO.File]::WriteAllLines($Path, $Lines, (New-Object System.Text.UTF8Encoding($false)))
}

function New-TaskRecord {
    param(
        [string]$Id = 'T001',
        [string]$Status = 'Assigned',
        [bool]$Paused = $false,
        $ClaimedAt = '2026-01-01T11:30:00Z',
        $UpdatedAt = $null,
        $WorkerPid = $null,
        $WorkerPidStart = $null,
        $AgentSlot = $null,
        [string]$Agent = 'implementer'
    )
    return [ordered]@{
        id            = $Id
        title         = "task $Id"
        status        = $Status
        paused        = $Paused
        agent         = $Agent
        assignedAgent = $(if ($Status -in @('Assigned', 'InProgress')) { $Agent } else { $null })
        agentSlot     = $AgentSlot
        claimedAt     = $ClaimedAt
        workerPid     = $WorkerPid
        workerPidStart = $WorkerPidStart
        updatedAt     = $UpdatedAt
    }
}

function New-BudgetSlot {
    param(
        [string]$SlotId = 'slot-a',
        [string]$TaskId = 'T001',
        [string]$Kind = 'top-level',
        $ParentSlot = $null,
        [string]$Owner = 'implementer',
        $AcquiredAt = '2026-01-01T11:00:00Z',
        $LeaseExpiresAt = '2026-01-01T13:00:00Z'
    )
    return [ordered]@{
        slot_id          = $SlotId
        kind             = $Kind
        parent_slot      = $ParentSlot
        depth            = $(if ($Kind -eq 'child') { 1 } else { 0 })
        owner            = $Owner
        task_id          = $TaskId
        acquired_at      = $AcquiredAt
        lease_expires_at = $LeaseExpiresAt
    }
}

function Write-BoardFile {
    param($Fixture, [object[]]$Tasks = @())
    Write-JsonFile -Path $Fixture.Tasks -Object ([ordered]@{
        version = 1; project = 'fixture'; maxParallel = 5; tasks = @($Tasks)
    })
}

function Write-BudgetFile {
    param($Fixture, [object[]]$Slots = @())
    Write-JsonFile -Path $Fixture.Budget -Object ([ordered]@{
        version = 1; maxTotal = 20; maxChildrenPerParent = 2; slots = @($Slots)
    })
}

function Write-HealthyJournal {
    param($Fixture, [string[]]$Extra = @())
    $lines = @(
        '{"at":"2026-01-01T11:00:00Z","cmd":"init","task":"","detail":"fixture"}',
        '{"at":"2026-01-01T11:30:00Z","cmd":"claim","task":"T001","detail":"agent=implementer pid=4242 slot=slot-a"}'
    )
    $lines += $Extra
    Write-JournalLines -Path $Fixture.Journal -Lines $lines
}

function Invoke-Scan {
    param($Fixture, $Extra = @{})
    $scanParams = @{
        HarnessDir = $Fixture.Harness
        BudgetPath = $Fixture.Budget
        Now        = $script:NowIso
    }
    foreach ($k in @($Extra.Keys)) { $scanParams[$k] = $Extra[$k] }
    return Get-HungWorkerScan @scanParams
}

function Get-Finding {
    param($Report, [string]$Code, [string]$Task = '')
    $matches = @($Report.findings | Where-Object { $_.code -eq $Code -and ((-not $Task) -or ($_.task -eq $Task)) })
    # Unary comma: a single-element array must not unwrap to a scalar on return.
    return ,$matches
}

function Invoke-ScannerCli {
    param($Fixture, [string[]]$Extra = @())
    $cliArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $scannerScript,
        '-HarnessDir', $Fixture.Harness, '-BudgetPath', $Fixture.Budget, '-Now', $script:NowIso) + $Extra
    $out = & $hostExe @cliArgs | Out-String
    return [ordered]@{ Out = $out; Code = $LASTEXITCODE }
}

. $scannerScript

try {
    # ================================================================ 1. healthy
    Write-Host '1. healthy active task + unexpired slot'
    $f = New-Fixture 'healthy'
    Write-BoardFile $f @(New-TaskRecord -Id 'T001' -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -SlotId 'slot-a' -TaskId 'T001' -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '1a verdict ok' ($r.summary.verdict -eq 'ok') "got=$($r.summary.verdict)"
    Assert '1b no suspects' (@($r.suspects).Count -eq 0)
    Assert '1c no warnings/criticals' ($r.summary.by_severity.warning -eq 0 -and $r.summary.by_severity.critical -eq 0)
    Assert '1d one active task' ($r.summary.active_tasks -eq 1)
    Assert '1e one budget slot' ($r.summary.budget_slots -eq 1)
    Assert '1f as_of is the injected Now' ($r.as_of -eq '2026-01-01T12:00:00.0000000Z') "got=$($r.as_of)"
    Assert '1g boundary is report-only' ($r.boundary.report_only -and -not $r.boundary.board_mutation -and -not $r.boundary.budget_mutation -and -not $r.boundary.journal_mutation -and -not $r.boundary.session_interrupt -and -not $r.boundary.process_termination)
    Assert '1h task row not suspect' (-not $r.tasks[0].suspect)

    # ================================================================ 2. stale Assigned
    Write-Host '2. stale Assigned claim'
    $f = New-Fixture 'stale-assigned'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T10:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    $fs = Get-Finding $r 'task-stale-claim' 'T001'
    Assert '2a stale Assigned flagged' ($fs.Count -eq 1)
    Assert '2b severity warning' ($fs.Count -eq 1 -and $fs[0].severity -eq 'warning')
    Assert '2c confidence deterministic' ($fs.Count -eq 1 -and $fs[0].confidence -eq 'deterministic')
    Assert '2d suspect T001' ($r.summary.suspects -contains 'T001')
    Assert '2e verdict suspected-hung' ($r.summary.verdict -eq 'suspected-hung') "got=$($r.summary.verdict)"

    # ================================================================ 3. critical at 2x
    Write-Host '3. critical when age exceeds 2x threshold'
    $f = New-Fixture 'critical'
    Write-BoardFile $f @(New-TaskRecord -Status 'InProgress' -ClaimedAt '2026-01-01T05:00:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    $fs = Get-Finding $r 'task-stale-claim'
    Assert '3a severity critical (420m > 2x180m)' ($fs.Count -eq 1 -and $fs[0].severity -eq 'critical')

    # ================================================================ 4. paused excluded
    Write-Host '4. paused active task is reported but excluded'
    $f = New-Fixture 'paused'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -Paused $true -ClaimedAt '2026-01-01T05:00:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '4a paused finding' ((Get-Finding $r 'task-paused').Count -eq 1)
    Assert '4b no stale finding' ((Get-Finding $r 'task-stale-claim').Count -eq 0)
    Assert '4c no suspects' (@($r.suspects).Count -eq 0)
    Assert '4d paused_active_tasks counted' ($r.summary.paused_active_tasks -eq 1)

    # ================================================================ 5. no pid young
    Write-Host '5. no worker pid, young -> held (info)'
    $f = New-Fixture 'no-pid-young'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:45:00Z' -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    $fs = Get-Finding $r 'task-no-worker-pid' 'T001'
    Assert '5a no-pid finding is info' ($fs.Count -eq 1 -and $fs[0].severity -eq 'info')
    Assert '5b no suspect' (@($r.suspects).Count -eq 0)

    # ================================================================ 6. no pid old
    Write-Host '6. no worker pid, old -> warning + suspect'
    $f = New-Fixture 'no-pid-old'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T09:00:00Z' -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    $fs = Get-Finding $r 'task-no-worker-pid' 'T001'
    Assert '6a no-pid finding is warning' ($fs.Count -eq 1 -and $fs[0].severity -eq 'warning')
    Assert '6b suspect T001' ($r.summary.suspects -contains 'T001')

    # ================================================================ 7. expired lease
    Write-Host '7. expired budget lease'
    $f = New-Fixture 'lease-expired'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T11:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    $fs = Get-Finding $r 'budget-slot-lease-expired'
    Assert '7a expired lease flagged' ($fs.Count -eq 1 -and $fs[0].severity -eq 'warning')
    Assert '7b expired count' ($r.summary.expired_budget_slots -eq 1)
    Assert '7c suspect T001' ($r.summary.suspects -contains 'T001')

    # ================================================================ 8. slot/task mismatch
    Write-Host '8. board slot points at a different task'
    $f = New-Fixture 'slot-mismatch'
    Write-BoardFile $f @(
        (New-TaskRecord -Id 'T001' -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a'),
        (New-TaskRecord -Id 'T999' -Status 'Completed' -ClaimedAt $null)
    )
    Write-BudgetFile $f @(New-BudgetSlot -SlotId 'slot-a' -TaskId 'T999')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    $fs = Get-Finding $r 'task-slot-mismatch' 'T001'
    Assert '8a mismatch critical' ($fs.Count -eq 1 -and $fs[0].severity -eq 'critical')
    Assert '8b suspect T001' ($r.summary.suspects -contains 'T001')

    # ================================================================ 9. slot missing
    Write-Host '9. board agentSlot not in budget'
    $f = New-Fixture 'slot-missing'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-zzz')
    Write-BudgetFile $f @()
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '9a slot-missing warning' ((Get-Finding $r 'task-slot-missing' 'T001').Count -eq 1)
    Assert '9b suspect T001' ($r.summary.suspects -contains 'T001')

    # ================================================================ 10. slot unlinked
    Write-Host '10. budget slot exists but board has no agentSlot'
    $f = New-Fixture 'slot-unlinked'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242)
    Write-BudgetFile $f @(New-BudgetSlot -TaskId 'T001')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '10a slot-unlinked warning' ((Get-Finding $r 'task-slot-unlinked' 'T001').Count -eq 1)
    Assert '10b no suspect for a single mild warning' (@($r.suspects).Count -eq 0)

    # ================================================================ 11. slot for inactive task
    Write-Host '11. budget slot held for a non-active task'
    $f = New-Fixture 'slot-inactive'
    Write-BoardFile $f @(New-TaskRecord -Id 'T001' -Status 'Completed' -ClaimedAt $null)
    Write-BudgetFile $f @(New-BudgetSlot -TaskId 'T001')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '11a not-active warning' ((Get-Finding $r 'budget-slot-task-not-active').Count -eq 1)
    Assert '11b verdict attention' ($r.summary.verdict -eq 'attention') "got=$($r.summary.verdict)"
    Assert '11c no suspects' (@($r.suspects).Count -eq 0)

    # ================================================================ 12. duplicate top-level slots
    Write-Host '12. duplicate top-level slots for one task'
    $f = New-Fixture 'duplicate-slots'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(
        (New-BudgetSlot -SlotId 'slot-a' -TaskId 'T001'),
        (New-BudgetSlot -SlotId 'slot-b' -TaskId 'T001')
    )
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '12a duplicate flagged' ((Get-Finding $r 'budget-duplicate-top-level-slot' 'T001').Count -eq 1)
    Assert '12b duplicate is a strong suspect' ($r.summary.suspects -contains 'T001')

    # ================================================================ 13. child parent missing
    Write-Host '13. child slot with a missing parent'
    $f = New-Fixture 'child-parent'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(
        (New-BudgetSlot -SlotId 'slot-a' -TaskId 'T001'),
        (New-BudgetSlot -SlotId 'slot-c' -TaskId 'T001' -Kind 'child' -ParentSlot 'slot-x')
    )
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '13a parent-missing flagged' ((Get-Finding $r 'budget-slot-parent-missing').Count -eq 1)
    Assert '13b child sharing a task is not a duplicate' ((Get-Finding $r 'budget-duplicate-top-level-slot').Count -eq 0)

    # ================================================================ 14. per-task journal stale
    Write-Host '14. per-task journal activity is stale'
    $f = New-Fixture 'journal-task-stale'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-JournalLines -Path $f.Journal -Lines @('{"at":"2026-01-01T08:00:00Z","cmd":"claim","task":"T001","detail":"old"}')
    $r = Invoke-Scan $f
    Assert '14a task-journal-stale flagged' ((Get-Finding $r 'task-journal-stale' 'T001').Count -eq 1)
    Assert '14b global stale-with-active flagged' ((Get-Finding $r 'journal-stale-with-active-tasks').Count -eq 1)

    # ================================================================ 15. task without journal
    Write-Host '15. active task with no journal event'
    $f = New-Fixture 'journal-no-task'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-JournalLines -Path $f.Journal -Lines @('{"at":"2026-01-01T08:00:00Z","cmd":"init","task":"","detail":"x"}')
    $r = Invoke-Scan $f
    Assert '15a task-no-journal flagged' ((Get-Finding $r 'task-no-journal' 'T001').Count -eq 1)
    Assert '15b global stale flagged' ((Get-Finding $r 'journal-stale-with-active-tasks').Count -eq 1)

    # ================================================================ 16. empty journal
    Write-Host '16. empty journal is readable and idle'
    $f = New-Fixture 'journal-empty'
    Write-BoardFile $f @()
    Write-BudgetFile $f @()
    Write-JournalLines -Path $f.Journal -Lines @()
    $r = Invoke-Scan $f
    Assert '16a journal readable' ($r.inputs.journal.readable)
    Assert '16b journal-empty info' ((Get-Finding $r 'journal-empty').Count -eq 1)
    Assert '16c verdict ok' ($r.summary.verdict -eq 'ok') "got=$($r.summary.verdict)"

    # ================================================================ 17. missing inputs
    Write-Host '17. missing inputs fail safe (input-error, exit 2)'
    $f = New-Fixture 'missing'
    $r = Invoke-Scan $f
    Assert '17a verdict input-error' ($r.summary.verdict -eq 'input-error') "got=$($r.summary.verdict)"
    Assert '17b three input errors' (@($r.summary.input_errors).Count -eq 3) "got=$(@($r.summary.input_errors).Count)"
    Assert '17c tasks unreadable reported' (-not $r.inputs.tasks.readable)
    $cli = Invoke-ScannerCli $f @('-Json')
    Assert '17d CLI exit 2' ($cli.Code -eq 2) "got=$($cli.Code)"

    # ================================================================ 18. corrupt budget
    Write-Host '18. corrupt budget JSON does not stop the board scan'
    $f = New-Fixture 'corrupt-budget'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-JsonFile -Path $f.Budget -Object '{ not json'
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '18a budget unreadable' (-not $r.inputs.budget.readable)
    Assert '18b board still scanned' ($r.summary.active_tasks -eq 1)
    Assert '18c input-error verdict' ($r.summary.verdict -eq 'input-error')
    Assert '18d no throw on corrupt input' ($r.tool -eq 'hung-worker-scanner')

    # ================================================================ 19. invalid lease
    Write-Host '19. unparseable lease timestamp'
    $f = New-Fixture 'lease-invalid'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt 'not-a-date')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '19a lease-invalid warning' ((Get-Finding $r 'budget-slot-lease-invalid').Count -eq 1)
    Assert '19b verdict attention' ($r.summary.verdict -eq 'attention') "got=$($r.summary.verdict)"

    # ================================================================ 20. process snapshot
    Write-Host '20. opt-in process snapshot (heuristic)'
    $liveStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
    $f = New-Fixture 'process-live'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T09:00:00Z' -WorkerPid $PID -WorkerPidStart $liveStart -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f @{ IncludeProcessSnapshot = $true }
    $fs = Get-Finding $r 'task-worker-alive-stale' 'T001'
    Assert '20a alive+stale flagged' ($fs.Count -eq 1)
    Assert '20b confidence heuristic' ($fs.Count -eq 1 -and $fs[0].confidence -eq 'heuristic')
    Assert '20c suspect confidence heuristic' ($r.suspects.Count -eq 1 -and $r.suspects[0].confidence -eq 'heuristic')

    $f = New-Fixture 'process-dead'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 2147483647 -WorkerPidStart '2026-01-01T00:00:00Z' -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f @{ IncludeProcessSnapshot = $true }
    Assert '20d dead pid flagged' ((Get-Finding $r 'task-worker-pid-dead' 'T001').Count -eq 1)

    $reuseStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().AddHours(1).ToString('o')
    $f = New-Fixture 'process-reused'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid $PID -WorkerPidStart $reuseStart -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f @{ IncludeProcessSnapshot = $true }
    $fs = Get-Finding $r 'task-worker-pid-reused' 'T001'
    Assert '20e pid reuse critical' ($fs.Count -eq 1 -and $fs[0].severity -eq 'critical')

    # ================================================================ 21. snapshot off
    Write-Host '21. process snapshot stays off by default'
    $f = New-Fixture 'process-off'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 2147483647 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '21a no process findings when off' (@($r.findings | Where-Object { $_.code -like 'task-worker-*' }).Count -eq 0)
    Assert '21b setting recorded false' ($r.settings.process_snapshot -eq $false)

    # ================================================================ 22. report-only
    Write-Host '22. report-only: inputs are byte-identical after scans'
    $f = New-Fixture 'readonly'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T09:00:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T11:00:00Z')
    Write-HealthyJournal $f
    $hashBefore = @(Get-FileHash -LiteralPath $f.Tasks, $f.Budget, $f.Journal -Algorithm SHA256 | ForEach-Object { $_.Hash }) -join '|'
    $null = Invoke-Scan $f @{ IncludeProcessSnapshot = $true }
    $null = Invoke-ScannerCli $f @('-Json')
    $hashAfter = @(Get-FileHash -LiteralPath $f.Tasks, $f.Budget, $f.Journal -Algorithm SHA256 | ForEach-Object { $_.Hash }) -join '|'
    Assert '22a board/budget/journal unchanged' ($hashBefore -eq $hashAfter)

    # ================================================================ 23. determinism
    Write-Host '23. deterministic output for a fixed -Now'
    $f = New-Fixture 'determinism'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T09:00:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T11:00:00Z')
    Write-HealthyJournal $f
    $json1 = (Invoke-Scan $f) | ConvertTo-Json -Depth 12
    $json2 = (Invoke-Scan $f) | ConvertTo-Json -Depth 12
    Assert '23a two runs are byte-identical' ($json1 -eq $json2)
    Assert '23b JSON round-trips' (($json1 | ConvertFrom-Json).tool -eq 'hung-worker-scanner')

    # ================================================================ 24. CLI exit codes
    Write-Host '24. CLI exit codes and JSON output'
    $f = New-Fixture 'cli-healthy'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $cli = Invoke-ScannerCli $f @('-Json')
    Assert '24a healthy CLI exit 0' ($cli.Code -eq 0) "got=$($cli.Code)"
    $parsed = $null
    try { $parsed = $cli.Out | ConvertFrom-Json } catch { $parsed = $null }
    Assert '24b CLI JSON parses' ($null -ne $parsed)
    Assert '24c CLI JSON is report-only' ($null -ne $parsed -and $parsed.mode -eq 'report-only' -and $parsed.boundary.report_only)

    $f = New-Fixture 'cli-stale'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T09:00:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $cli = Invoke-ScannerCli $f @('-Json')
    Assert '24d stale CLI exit 1' ($cli.Code -eq 1) "got=$($cli.Code)"
    Assert '24e stale CLI verdict' ((($cli.Out | ConvertFrom-Json).summary.verdict) -eq 'suspected-hung')

    # ================================================================ 25. report path
    Write-Host '25. -ReportPath writes only the requested file'
    $f = New-Fixture 'report-path'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $reportPath = Join-Path $f.Root 'out\report.json'
    $cli = Invoke-ScannerCli $f @('-Json', '-ReportPath', $reportPath)
    Assert '25a CLI exit 0' ($cli.Code -eq 0) "got=$($cli.Code)"
    Assert '25b report file created (parent auto-created)' (Test-Path -LiteralPath $reportPath)
    $saved = $null
    try { $saved = Get-Content -LiteralPath $reportPath -Raw | ConvertFrom-Json } catch { $saved = $null }
    Assert '25c saved report parses' ($null -ne $saved -and $saved.tool -eq 'hung-worker-scanner')

    # ================================================================ 26. text report
    Write-Host '26. human-readable report'
    $txt = Format-HungWorkerScanReport -Report (Invoke-Scan $f)
    Assert '26a heading' ($txt -match 'Hung worker scan \(report-only\)')
    Assert '26b boundary line' ($txt -match 'no process termination')
    Assert '26c verdict line' ($txt -match 'verdict: ok')
    $cli = Invoke-ScannerCli $f @()
    Assert '26d text CLI exit 0' ($cli.Code -eq 0) "got=$($cli.Code)"

    # ================================================================ 27. BOM tolerance
    Write-Host '27. UTF-8 BOM inputs are readable'
    $f = New-Fixture 'bom'
    Write-JsonFile -Path $f.Tasks -Bom $true -Object ([ordered]@{ version = 1; tasks = @(New-TaskRecord -Status 'Ready' -ClaimedAt $null) })
    Write-JsonFile -Path $f.Budget -Bom $true -Object ([ordered]@{ version = 1; slots = @() })
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '27a tasks.json with BOM readable' ($r.inputs.tasks.readable)
    Assert '27b budget with BOM readable' ($r.inputs.budget.readable)

    # ================================================================ 28/29. malformed shapes
    Write-Host '28. tasks.json without tasks array'
    $f = New-Fixture 'no-tasks-array'
    Write-JsonFile -Path $f.Tasks -Object ([ordered]@{ version = 1 })
    Write-BudgetFile $f @()
    Write-JournalLines -Path $f.Journal -Lines @()
    $r = Invoke-Scan $f
    Assert '28a tasks input error' (-not $r.inputs.tasks.readable -and $r.inputs.tasks.error -match "missing 'tasks'")

    Write-Host '29. agent-budget.json without slots array'
    $f = New-Fixture 'no-slots-array'
    Write-BoardFile $f @()
    Write-JsonFile -Path $f.Budget -Object ([ordered]@{ version = 1 })
    Write-JournalLines -Path $f.Journal -Lines @()
    $r = Invoke-Scan $f
    Assert '29a budget input error' (-not $r.inputs.budget.readable -and $r.inputs.budget.error -match "missing 'slots'")

    # ================================================================ 30/31. claim time defects
    Write-Host '30. future claim time'
    $f = New-Fixture 'future-claim'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T13:00:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '30a future claim flagged' ((Get-Finding $r 'task-claim-time-future' 'T001').Count -eq 1)

    Write-Host '31. missing claim reference time'
    $f = New-Fixture 'no-claim-time'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt $null -UpdatedAt $null -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f
    Assert '31a missing claim time flagged' ((Get-Finding $r 'task-missing-claim-time' 'T001').Count -eq 1)

    # ================================================================ 32/33. board shape
    Write-Host '32. duplicate board task ids'
    $f = New-Fixture 'duplicate-task-ids'
    Write-BoardFile $f @(
        (New-TaskRecord -Id 'T001' -Status 'Ready' -ClaimedAt $null),
        (New-TaskRecord -Id 'T001' -Status 'Ready' -ClaimedAt $null)
    )
    Write-BudgetFile $f @()
    Write-JournalLines -Path $f.Journal -Lines @()
    $r = Invoke-Scan $f
    Assert '32a duplicate id critical' ((Get-Finding $r 'board-duplicate-task-id' 'T001').Count -eq 1)

    Write-Host '33. unknown task status'
    $f = New-Fixture 'unknown-status'
    Write-BoardFile $f @(New-TaskRecord -Id 'T001' -Status 'Weird' -ClaimedAt $null)
    Write-BudgetFile $f @()
    Write-JournalLines -Path $f.Journal -Lines @()
    $r = Invoke-Scan $f
    Assert '33a unknown status info' ((Get-Finding $r 'board-unknown-status' 'T001').Count -eq 1)

    # ================================================================ 34. journal bad lines
    Write-Host '34. bad journal lines are counted, not fatal'
    $f = New-Fixture 'journal-bad-lines'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-JournalLines -Path $f.Journal -Lines @(
        'not json at all',
        '{"at":"2026-01-01T11:30:00Z","cmd":"claim","task":"T001","detail":"x"}'
    )
    $r = Invoke-Scan $f
    Assert '34a one bad line counted' ($r.inputs.journal.bad_lines -eq 1)
    Assert '34b one valid event counted' ($r.inputs.journal.events -eq 1)
    Assert '34c journal still readable' ($r.inputs.journal.readable)

    # ================================================================ 35. non-active status
    Write-Host '35. AwaitingVerification is not treated as an active worker'
    $f = New-Fixture 'awaiting-verification'
    Write-BoardFile $f @(New-TaskRecord -Status 'AwaitingVerification' -ClaimedAt '2026-01-01T01:00:00Z')
    Write-BudgetFile $f @()
    Write-JournalLines -Path $f.Journal -Lines @('{"at":"2026-01-01T11:30:00Z","cmd":"impl-done","task":"T001","detail":"x"}')
    $r = Invoke-Scan $f
    Assert '35a not counted active' ($r.summary.active_tasks -eq 0)
    Assert '35b no stale-claim finding' ((Get-Finding $r 'task-stale-claim').Count -eq 0)

    # ================================================================ 36. tasks-path only
    Write-Host '36. -TasksPath alone resolves a sibling journal'
    $f = New-Fixture 'tasks-path-only'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Get-HungWorkerScan -TasksPath $f.Tasks -BudgetPath $f.Budget -Now $script:NowIso
    Assert '36a sibling journal found' ($r.inputs.journal.readable)
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ('Results: {0} passed, {1} failed' -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
