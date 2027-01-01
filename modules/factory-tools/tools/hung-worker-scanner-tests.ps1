# hung-worker-scanner-tests.ps1 - hermetic tests for hung-worker-scanner.ps1
# (T403 / #495, T405 / #497 enrichment: process metadata + read-only session_v2
# metadata). Temp fixtures only; no real project state, no live PIDs unless the
# opt-in process-snapshot block runs against the test process itself. SQLite
# session fixtures are created in the temp dir via python's stdlib sqlite3.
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

$script:PythonExe = ''
foreach ($candName in @('python', 'python3')) {
    if (-not $script:PythonExe) {
        $cmd = Get-Command $candName -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd -and $cmd.Source) { $script:PythonExe = $cmd.Source }
    }
}
if (-not $script:PythonExe -and (Test-Path -LiteralPath 'C:\Users\Blu\AppData\Local\Programs\Python\Python312\python.exe')) {
    $script:PythonExe = 'C:\Users\Blu\AppData\Local\Programs\Python\Python312\python.exe'
}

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

function ConvertTo-FixtureUnixMs {
    param([string]$Iso)
    $dto = [DateTimeOffset]::Parse($Iso, [System.Globalization.CultureInfo]::InvariantCulture)
    $epochUtc = [DateTime]::SpecifyKind([DateTime]'1970-01-01T00:00:00', [DateTimeKind]::Utc)
    return [long](($dto.UtcDateTime - $epochUtc).TotalMilliseconds)
}

function New-SessionDbFixture {
    param(
        [string]$Path,
        [object[]]$Sessions = @(),
        [string[]]$Sentinels = @(),
        [switch]$Minimal
    )
    if (-not $script:PythonExe) { throw 'python not found for session db fixture' }
    $specPath = $Path + '.spec.json'
    Write-JsonFile -Path $specPath -Object ([ordered]@{
        sessions  = @($Sessions)
        sentinels = @($Sentinels)
        minimal   = [bool]$Minimal
    })
    $pyPath = Join-Path $work 'make-session-db.py'
    $scriptText = @'
import json, sqlite3, sys
db_path = sys.argv[1]
spec_path = sys.argv[2]
with open(spec_path, 'r', encoding='utf-8') as fh:
    spec = json.load(fh)
con = sqlite3.connect(db_path)
cur = con.cursor()
minimal = bool(spec.get('minimal'))
if minimal:
    cur.execute("CREATE TABLE session_v2 (id text PRIMARY KEY, parent_id text, agent text, model text, title text, time_updated integer NOT NULL, time_busy integer, time_idle integer)")
else:
    cur.execute("CREATE TABLE session_v2 (id text PRIMARY KEY, project_id text NOT NULL, parent_id text, slug text NOT NULL, directory text NOT NULL, title text, version text NOT NULL, metadata text, cost real DEFAULT 0 NOT NULL, tokens_input integer DEFAULT 0 NOT NULL, tokens_output integer DEFAULT 0 NOT NULL, agent text, model text, time_created integer NOT NULL, time_updated integer NOT NULL, time_busy integer, time_idle integer, permission text)")
    cur.execute("CREATE TABLE session_message (id text PRIMARY KEY, session_id text, data text)")
    cur.execute("CREATE TABLE session_part (id text PRIMARY KEY, data text)")
    cur.execute("CREATE TABLE credential (id text PRIMARY KEY, data text)")
    cur.execute("CREATE TABLE env_secret (id text PRIMARY KEY, data text)")
for s in spec.get('sessions', []):
    row = dict(s)
    if minimal:
        cur.execute("INSERT INTO session_v2 (id, parent_id, agent, model, title, time_updated, time_busy, time_idle) VALUES (?,?,?,?,?,?,?,?)",
            (row['id'], row.get('parent_id'), row.get('agent'), row.get('model'), row.get('title'), row['time_updated'], row.get('time_busy'), row.get('time_idle')))
    else:
        cur.execute("INSERT INTO session_v2 (id, project_id, parent_id, slug, directory, title, version, metadata, cost, tokens_input, tokens_output, agent, model, time_created, time_updated, time_busy, time_idle, permission) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (row['id'], row.get('project_id', 'p1'), row.get('parent_id'), row.get('slug', 's'), row.get('directory', 'd'), row.get('title'), '2', row.get('metadata'), row.get('cost', 0), row.get('tokens_input', 0), row.get('tokens_output', 0), row.get('agent'), row.get('model'), row.get('time_created', row['time_updated']), row['time_updated'], row.get('time_busy'), row.get('time_idle'), row.get('permission')))
if not minimal:
    for i, sentinel in enumerate(spec.get('sentinels', [])):
        cur.execute("INSERT INTO session_message (id, session_id, data) VALUES (?,?,?)", ('m%d' % i, 'ses_decoy', sentinel))
        cur.execute("INSERT INTO session_part (id, data) VALUES (?,?)", ('p%d' % i, sentinel))
        cur.execute("INSERT INTO credential (id, data) VALUES (?,?)", ('c%d' % i, sentinel))
        cur.execute("INSERT INTO env_secret (id, data) VALUES (?,?)", ('e%d' % i, sentinel))
con.commit()
con.close()
'@
    [System.IO.File]::WriteAllText($pyPath, $scriptText, (New-Object System.Text.UTF8Encoding($false)))
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & $script:PythonExe $pyPath $Path $specPath 2>&1 }
    finally { $ErrorActionPreference = $prevEap }
    $code = $LASTEXITCODE
    Remove-Item -LiteralPath $specPath -Force -ErrorAction SilentlyContinue
    if ($code -ne 0) { throw ("session db fixture creation failed ({0}): {1}" -f $code, ($out | Out-String)) }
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

    # ================================================================ 37. T405 process metadata
    Write-Host '37. T405: process snapshot enrichment carries metadata only (no command line)'
    $liveStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
    $f = New-Fixture 'process-meta'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T09:00:00Z' -WorkerPid $PID -WorkerPidStart $liveStart -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f @{ IncludeProcessSnapshot = $true }
    $pmeta = $r.tasks[0].process
    Assert '37a process metadata attached to task row' ($null -ne $pmeta -and $pmeta.pid -eq $PID)
    Assert '37b command_name is the process name' ($null -ne $pmeta -and $pmeta.command_name -eq (Get-Process -Id $PID).ProcessName) "got=$($pmeta.command_name)"
    Assert '37c cpu_seconds numeric >= 0' ($null -ne $pmeta -and $null -ne $pmeta.cpu_seconds -and [double]$pmeta.cpu_seconds -ge 0)
    Assert '37d threads >= 1' ($null -ne $pmeta -and $null -ne $pmeta.threads -and [int]$pmeta.threads -ge 1)
    Assert '37e start_time present + identity verified' ($null -ne $pmeta -and $pmeta.start_time -and $pmeta.identity -eq 'verified')
    $fs = Get-Finding $r 'task-worker-alive-stale' 'T001'
    Assert '37f finding evidence carries enriched fields' ($fs.Count -eq 1 -and $fs[0].evidence.command_name -and $fs[0].evidence.start_time -and $null -ne $fs[0].evidence.cpu_seconds -and $null -ne $fs[0].evidence.threads)
    $json37 = $r | ConvertTo-Json -Depth 12
    Assert '37g no command line / arguments exposed' (($json37 -notmatch 'CommandLine') -and ($json37 -notmatch 'command_line') -and ($json37 -notmatch '"arguments"'))

    # ================================================================ 38. T405 session meta busy stale
    Write-Host '38. T405: opt-in session_v2 metadata enriches active task (busy stale, heuristic)'
    $f = New-Fixture 'session-busy'
    $db38 = Join-Path $f.Root 'opencode-fixture.db'
    $sentinels = @('SENTINEL_MSG_PAYLOAD', 'SENTINEL_PART_PAYLOAD', 'SENTINEL_CREDENTIAL', 'SENTINEL_ENV_SECRET', 'SENTINEL_META_SECRET')
    New-SessionDbFixture -Path $db38 -Sentinels $sentinels -Sessions @(
        [ordered]@{
            id = 'ses_busy'; parent_id = 'ses_parent'; agent = 'implementer'
            model = '{"id":"test/model","providerID":"test"}'; title = 'T001 busy session'
            metadata = '{"secret":"SENTINEL_META_SECRET"}'; tokens_input = 424242; tokens_output = 7
            permission = 'SENTINEL_PERMISSION'; cost = 13.37
            time_updated = (ConvertTo-FixtureUnixMs '2026-01-01T10:00:00Z')
            time_busy = (ConvertTo-FixtureUnixMs '2026-01-01T10:00:00Z')
            time_idle = $null
        }
    )
    $task38 = New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a'
    $task38['sessionID'] = 'ses_busy'
    Write-BoardFile $f @($task38)
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f @{ IncludeOpenCodeSessionMeta = $true; SessionDbPath = $db38; PythonPath = $script:PythonExe }
    Assert '38a settings.session_meta true' ($r.settings.session_meta -eq $true)
    Assert '38b session meta readable, 1 record, 1 matched' ($r.inputs.session_meta.readable -and $r.inputs.session_meta.records -eq 1 -and $r.inputs.session_meta.matched_tasks -eq 1) "records=$($r.inputs.session_meta.records) matched=$($r.inputs.session_meta.matched_tasks) err=$($r.inputs.session_meta.error)"
    $smeta = $r.tasks[0].session
    Assert '38c session correlated by explicit sessionID' ($null -ne $smeta -and $smeta.id -eq 'ses_busy' -and $smeta.parent_id -eq 'ses_parent')
    Assert '38d non-secret columns exposed' ($null -ne $smeta -and $smeta.agent -eq 'implementer' -and $smeta.model -eq '{"id":"test/model","providerID":"test"}' -and $smeta.title -eq 'T001 busy session' -and $smeta.state -eq 'busy')
    $fs = Get-Finding $r 'task-session-busy-stale' 'T001'
    Assert '38e busy-stale flagged heuristic warning' ($fs.Count -eq 1 -and $fs[0].severity -eq 'warning' -and $fs[0].confidence -eq 'heuristic')
    Assert '38f suspect T001 confidence heuristic' ($r.summary.suspects -contains 'T001' -and $r.suspects[0].confidence -eq 'heuristic')
    $json38 = $r | ConvertTo-Json -Depth 12
    $leaked = @($sentinels | Where-Object { $json38 -match [regex]::Escape($_) })
    Assert '38g no payload/credential/secret-column sentinel in report' ($leaked.Count -eq 0) ("leaked=" + ($leaked -join ','))
    Assert '38h report omits forbidden column names' (($json38 -notmatch '"tokens_input"') -and ($json38 -notmatch '"tokens_output"') -and ($json38 -notmatch '"metadata"') -and ($json38 -notmatch '"permission"'))
    Assert '38i boundary declares no db write / payload / credential read' ($r.boundary.session_db_mutation -eq $false -and $r.boundary.session_payload_read -eq $false -and $r.boundary.credential_read -eq $false)

    # ================================================================ 39. T405 session idle
    Write-Host '39. T405: idle session while task still InProgress (heuristic)'
    $f = New-Fixture 'session-idle'
    $db39 = Join-Path $f.Root 'opencode-fixture.db'
    New-SessionDbFixture -Path $db39 -Sessions @(
        [ordered]@{
            id = 'ses_idle'; parent_id = 'ses_parent'; agent = 'implementer'; model = 'm'; title = 'T001 idle'
            time_updated = (ConvertTo-FixtureUnixMs '2026-01-01T08:00:00Z')
            time_busy = (ConvertTo-FixtureUnixMs '2026-01-01T07:00:00Z')
            time_idle = (ConvertTo-FixtureUnixMs '2026-01-01T08:00:00Z')
        }
    )
    $task39 = New-TaskRecord -Status 'InProgress' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a'
    $task39['sessionID'] = 'ses_idle'
    Write-BoardFile $f @($task39)
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f @{ IncludeOpenCodeSessionMeta = $true; SessionDbPath = $db39; PythonPath = $script:PythonExe }
    $fs = Get-Finding $r 'task-session-idle' 'T001'
    Assert '39a idle session flagged heuristic warning' ($fs.Count -eq 1 -and $fs[0].severity -eq 'warning' -and $fs[0].confidence -eq 'heuristic')
    Assert '39b row state idle' ($r.tasks[0].session.state -eq 'idle')

    # ================================================================ 40. T405 session missing
    Write-Host '40. T405: recorded sessionID absent from session_v2 (info)'
    $f = New-Fixture 'session-missing'
    $db40 = Join-Path $f.Root 'opencode-fixture.db'
    New-SessionDbFixture -Path $db40 -Sessions @(
        [ordered]@{
            id = 'ses_other'; parent_id = $null; agent = 'implementer'; model = 'm'; title = 'other'
            time_updated = (ConvertTo-FixtureUnixMs '2026-01-01T11:50:00Z'); time_busy = $null; time_idle = $null
        }
    )
    $task40 = New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a'
    $task40['sessionID'] = 'ses_ghost'
    Write-BoardFile $f @($task40)
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f @{ IncludeOpenCodeSessionMeta = $true; SessionDbPath = $db40; PythonPath = $script:PythonExe }
    $fs = Get-Finding $r 'task-session-missing' 'T001'
    Assert '40a session-missing info heuristic' ($fs.Count -eq 1 -and $fs[0].severity -eq 'info' -and $fs[0].confidence -eq 'heuristic')
    Assert '40b task row session null' ($null -eq $r.tasks[0].session)
    Assert '40c verdict stays ok' ($r.summary.verdict -eq 'ok') "got=$($r.summary.verdict)"

    # ================================================================ 41. T405 session meta off by default
    Write-Host '41. T405: session meta stays off by default (no DB access)'
    $f = New-Fixture 'session-off'
    $task41 = New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a'
    $task41['sessionID'] = 'ses_busy'
    Write-BoardFile $f @($task41)
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f @{ SessionDbPath = (Join-Path $f.Root 'does-not-exist.db') }
    Assert '41a settings.session_meta false' ($r.settings.session_meta -eq $false)
    Assert '41b inputs.session_meta disabled' ($r.inputs.session_meta.enabled -eq $false -and $r.inputs.session_meta.path -eq $null -and $r.inputs.session_meta.readable -eq $false)
    Assert '41c task row session null' ($null -eq $r.tasks[0].session)
    Assert '41d verdict ok (bogus db path ignored)' ($r.summary.verdict -eq 'ok') "got=$($r.summary.verdict)"
    Assert '41e no session findings' (@($r.findings | Where-Object { $_.code -like 'task-session-*' }).Count -eq 0)

    # ================================================================ 42. T405 session db fail-safe
    Write-Host '42. T405: missing session db fails safe (input-error, exit 2)'
    $f = New-Fixture 'session-db-missing'
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $missingDb = Join-Path $f.Root 'nope\opencode.db'
    $r = Invoke-Scan $f @{ IncludeOpenCodeSessionMeta = $true; SessionDbPath = $missingDb; PythonPath = $script:PythonExe }
    Assert '42a verdict input-error' ($r.summary.verdict -eq 'input-error') "got=$($r.summary.verdict)"
    Assert '42b session_meta unreadable reported' (-not $r.inputs.session_meta.readable -and $r.inputs.session_meta.error -eq 'file not found')
    Assert '42c board still scanned' ($r.summary.active_tasks -eq 1)
    Assert '42d input_errors mentions session_meta' (@($r.summary.input_errors | Where-Object { $_ -like 'session_meta:*' }).Count -eq 1)
    $cli = Invoke-ScannerCli $f @('-Json', '-IncludeOpenCodeSessionMeta', '-SessionDbPath', $missingDb, '-PythonPath', $script:PythonExe)
    Assert '42e CLI exit 2' ($cli.Code -eq 2) "got=$($cli.Code)"

    # ================================================================ 43. T405 read-only session db
    Write-Host '43. T405: session metadata scan never writes the sqlite db or inputs'
    $f = New-Fixture 'session-readonly'
    $db43 = Join-Path $f.Root 'opencode-fixture.db'
    New-SessionDbFixture -Path $db43 -Sessions @(
        [ordered]@{
            id = 'ses_ro'; parent_id = $null; agent = 'implementer'; model = 'm'; title = 'T001 ro'
            time_updated = (ConvertTo-FixtureUnixMs '2026-01-01T11:55:00Z')
            time_busy = (ConvertTo-FixtureUnixMs '2026-01-01T11:55:00Z')
            time_idle = $null
        }
    )
    $task43 = New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a'
    $task43['sessionID'] = 'ses_ro'
    Write-BoardFile $f @($task43)
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $hashBefore = @(Get-FileHash -LiteralPath $db43, $f.Tasks, $f.Budget, $f.Journal -Algorithm SHA256 | ForEach-Object { $_.Hash }) -join '|'
    $filesBefore = @(Get-ChildItem -LiteralPath $f.Root -File | Sort-Object Name | ForEach-Object { $_.Name }) -join '|'
    $r = Invoke-Scan $f @{ IncludeOpenCodeSessionMeta = $true; SessionDbPath = $db43; PythonPath = $script:PythonExe }
    Assert '43a session row read-only matched' ($r.inputs.session_meta.readable -and $r.inputs.session_meta.matched_tasks -eq 1)
    $cli = Invoke-ScannerCli $f @('-Json', '-IncludeOpenCodeSessionMeta', '-SessionDbPath', $db43, '-PythonPath', $script:PythonExe)
    Assert '43b CLI exit 0 (fresh busy session is not stale)' ($cli.Code -eq 0) "got=$($cli.Code)"
    $hashAfter = @(Get-FileHash -LiteralPath $db43, $f.Tasks, $f.Budget, $f.Journal -Algorithm SHA256 | ForEach-Object { $_.Hash }) -join '|'
    $filesAfter = @(Get-ChildItem -LiteralPath $f.Root -File | Sort-Object Name | ForEach-Object { $_.Name }) -join '|'
    Assert '43c db + inputs byte-identical after scans' ($hashBefore -eq $hashAfter)
    Assert '43d no sidecar files created next to db' ($filesBefore -eq $filesAfter) "before=$filesBefore after=$filesAfter"

    # ================================================================ 44. T405 minimal session_v2 schema
    Write-Host '44. T405: session query touches only the non-secret session_v2 columns'
    $f = New-Fixture 'session-minimal'
    $db44 = Join-Path $f.Root 'opencode-minimal.db'
    New-SessionDbFixture -Path $db44 -Minimal -Sessions @(
        [ordered]@{
            id = 'ses_min'; parent_id = 'ses_parent'; agent = 'verifier'; model = 'm2'; title = 'T001 minimal'
            time_updated = (ConvertTo-FixtureUnixMs '2026-01-01T10:00:00Z')
            time_busy = (ConvertTo-FixtureUnixMs '2026-01-01T10:00:00Z')
            time_idle = $null
        }
    )
    $task44 = New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a'
    $task44['sessionID'] = 'ses_min'
    Write-BoardFile $f @($task44)
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f @{ IncludeOpenCodeSessionMeta = $true; SessionDbPath = $db44; PythonPath = $script:PythonExe }
    Assert '44a readable against minimal session_v2 (no other columns/tables needed)' ($r.inputs.session_meta.readable -and $r.inputs.session_meta.records -eq 1) "err=$($r.inputs.session_meta.error)"
    Assert '44b minimal row correlated + busy-stale flagged' ($r.tasks[0].session.id -eq 'ses_min' -and (Get-Finding $r 'task-session-busy-stale' 'T001').Count -eq 1)
    Assert '44c no session meta error' ($r.summary.verdict -ne 'input-error')

    # ================================================================ 45. T405 no correlatable tasks
    Write-Host '45. T405: session meta on with no active sessionID still runs clean'
    $f = New-Fixture 'session-nomatch'
    $db45 = Join-Path $f.Root 'opencode-fixture.db'
    New-SessionDbFixture -Path $db45 -Minimal -Sessions @()
    Write-BoardFile $f @(New-TaskRecord -Status 'Assigned' -ClaimedAt '2026-01-01T11:30:00Z' -WorkerPid 4242 -AgentSlot 'slot-a')
    Write-BudgetFile $f @(New-BudgetSlot -LeaseExpiresAt '2026-01-01T13:00:00Z')
    Write-HealthyJournal $f
    $r = Invoke-Scan $f @{ IncludeOpenCodeSessionMeta = $true; SessionDbPath = $db45; PythonPath = $script:PythonExe }
    Assert '45a session meta readable with 0 records' ($r.inputs.session_meta.readable -and $r.inputs.session_meta.records -eq 0 -and $r.inputs.session_meta.matched_tasks -eq 0)
    Assert '45b verdict ok and no session findings' ($r.summary.verdict -eq 'ok' -and @($r.findings | Where-Object { $_.code -like 'task-session-*' }).Count -eq 0) "got=$($r.summary.verdict)"
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ('Results: {0} passed, {1} failed' -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
