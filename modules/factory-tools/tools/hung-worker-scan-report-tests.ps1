# hung-worker-scan-report-tests.ps1 - hermetic tests for hung-worker-scan-report.ps1
# (T408 / #500). Temp fixtures only; no live project state, no scheduler
# registration, no network/model calls.
#
# Run with either edition:
#   pwsh -NoProfile -File modules/factory-tools/tools/hung-worker-scan-report-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/hung-worker-scan-report-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$runnerScript = Join-Path $PSScriptRoot 'hung-worker-scan-report.ps1'
$scannerScript = Join-Path $PSScriptRoot 'hung-worker-scanner.ps1'
$hostExe = (Get-Process -Id $PID).Path

if (-not (Test-Path -LiteralPath $runnerScript -PathType Leaf)) {
    Write-Error "hung-worker-scan-report.ps1 not found: $runnerScript"
    exit 2
}
if (-not (Test-Path -LiteralPath $scannerScript -PathType Leaf)) {
    Write-Error "hung-worker-scanner.ps1 not found: $scannerScript"
    exit 2
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('hwsr-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:NowIso = '2026-01-01T12:00:00Z'
$script:NowIso2 = '2026-01-01T12:15:00Z'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Ensure the host env cannot leak a real budget path into fixtures.
$savedBudgetEnv = $env:AGENT_BUDGET_STATE_PATH
$env:AGENT_BUDGET_STATE_PATH = $null

function Write-TextNoBom {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, $utf8NoBom)
}

function Write-JsonFile {
    param([string]$Path, $Object)
    $json = if ($Object -is [string]) { $Object } else { $Object | ConvertTo-Json -Depth 12 }
    Write-TextNoBom -Path $Path -Text $json
}

function Write-JournalLines {
    param([string]$Path, [string[]]$Lines)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllLines($Path, $Lines, $utf8NoBom)
}

function Get-Sha {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return [System.BitConverter]::ToString($sha.ComputeHash([System.IO.File]::ReadAllBytes($Path))) }
    finally { $sha.Dispose() }
}

function New-Fixture {
    param([string]$Name)
    $root = Join-Path $work $Name
    $harness = Join-Path $root '.harness'
    $state = Join-Path $root 'orchestration\state'
    New-Item -ItemType Directory -Force -Path $harness | Out-Null
    New-Item -ItemType Directory -Force -Path $state | Out-Null
    return [ordered]@{
        Name     = $Name
        Root     = $root
        Harness  = $harness
        Tasks    = (Join-Path $harness 'tasks.json')
        Journal  = (Join-Path $harness 'journal.jsonl')
        Budget   = (Join-Path $state 'agent-budget.json')
        Evidence = (Join-Path $harness 'evidence\hung-worker-scan')
        History  = (Join-Path $harness 'evidence\hung-worker-scan\history.jsonl')
        Latest   = (Join-Path $harness 'evidence\hung-worker-scan\latest.json')
    }
}

function Write-HealthyFixture {
    param($Fixture, [string]$ClaimedAt = '2026-01-01T11:30:00Z')
    Write-JsonFile -Path $Fixture.Tasks -Object ([ordered]@{
        version = 1; project = 'fixture'; maxParallel = 5
        tasks = @([ordered]@{
            id = 'T001'; title = 'task T001'; status = 'Assigned'; paused = $false
            agent = 'implementer'; assignedAgent = 'implementer'; agentSlot = 'slot-a'
            claimedAt = $ClaimedAt; workerPid = 4242; workerPidStart = $null; updatedAt = $null
        })
    })
    Write-JsonFile -Path $Fixture.Budget -Object ([ordered]@{
        version = 1; maxTotal = 20; maxChildrenPerParent = 2
        slots = @([ordered]@{
            slot_id = 'slot-a'; kind = 'top-level'; parent_slot = $null; depth = 0
            owner = 'implementer'; task_id = 'T001'
            acquired_at = '2026-01-01T11:00:00Z'; lease_expires_at = '2026-01-01T13:00:00Z'
        })
    })
    Write-JournalLines -Path $Fixture.Journal -Lines @(
        '{"at":"2026-01-01T11:00:00Z","cmd":"init","task":"","detail":"fixture"}',
        '{"at":"2026-01-01T11:30:00Z","cmd":"claim","task":"T001","detail":"agent=implementer pid=4242 slot=slot-a"}'
    )
}

function Invoke-Runner {
    param($Fixture, [string[]]$Extra = @(), [string]$Runner = $runnerScript)
    $cliArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Runner, '-Project', $Fixture.Root, '-Now', $script:NowIso) + $Extra
    # PS5.1 turns redirected native stderr into a terminating error under Stop.
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & $hostExe @cliArgs 2>$null | Out-String; $code = $LASTEXITCODE }
    finally { $ErrorActionPreference = $prev }
    return [ordered]@{ Out = $out; Code = $code }
}

function Read-History {
    param($Fixture)
    if (-not (Test-Path -LiteralPath $Fixture.History -PathType Leaf)) { return ,@() }
    $lines = @(Get-Content -LiteralPath $Fixture.History -Encoding UTF8 | Where-Object { $_ -and $_.Trim() })
    $records = @()
    foreach ($line in $lines) { $records += ($line | ConvertFrom-Json) }
    return ,$records
}

function Read-Latest {
    param($Fixture)
    if (-not (Test-Path -LiteralPath $Fixture.Latest -PathType Leaf)) { return $null }
    try { return (Get-Content -LiteralPath $Fixture.Latest -Raw -Encoding UTF8 | ConvertFrom-Json) } catch { return $null }
}

function Get-CodeSet {
    param($Record)
    return @(@($Record.findings) | ForEach-Object { [string]$_.code })
}

function Get-Iso {
    # Normalizes a JSON timestamp to round-trip ISO UTC: PS7 ConvertFrom-Json
    # materializes ISO strings as [datetime], PS5.1 keeps strings.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        $dt = [datetime]$Value
        if ($dt.Kind -eq [System.DateTimeKind]::Utc) { return $dt.ToString('o') }
        if ($dt.Kind -eq [System.DateTimeKind]::Local) { return $dt.ToUniversalTime().ToString('o') }
        return [datetime]::SpecifyKind($dt, [System.DateTimeKind]::Utc).ToString('o')
    }
    return [string]$Value
}

try {
    # ================================================================ 1. healthy run
    Write-Host '1. healthy scan writes latest.json + one history record'
    $f = New-Fixture 'healthy'
    Write-HealthyFixture $f
    $r = Invoke-Runner $f
    Assert '1a exit 0' ($r.Code -eq 0) "got=$($r.Code)"
    Assert '1b latest.json exists' (Test-Path -LiteralPath $f.Latest -PathType Leaf)
    $latest = Read-Latest $f
    Assert '1c latest.json is scanner report' ($null -ne $latest -and $latest.tool -eq 'hung-worker-scanner' -and $latest.mode -eq 'report-only')
    Assert '1d latest verdict ok' ($null -ne $latest -and $latest.summary.verdict -eq 'ok') "got=$($latest.summary.verdict)"
    Assert '1e latest as_of is injected Now' ($null -ne $latest -and (Get-Iso $latest.as_of) -eq '2026-01-01T12:00:00.0000000Z') "got=$($latest.as_of)"
    Assert '1f scanner process snapshot off (deterministic only)' ($null -ne $latest -and $latest.settings.process_snapshot -eq $false)
    $hist = Read-History $f
    Assert '1g history has one record' ($hist.Count -eq 1) "got=$($hist.Count)"
    $rec = $hist[0]
    Assert '1h record tool/mode' ($rec.tool -eq 'hung-worker-scan-report' -and $rec.mode -eq 'report-only')
    Assert '1i record run_at/cadence' ((Get-Iso $rec.run_at) -eq '2026-01-01T12:00:00.0000000Z' -and $rec.cadence_minutes -eq 15) "run_at=$($rec.run_at)"
    Assert '1j record scanner block' ($rec.scanner.tool -eq 'hung-worker-scanner' -and $rec.scanner.verdict -eq 'ok' -and $rec.scanner.exit_code -eq 0 -and $rec.scanner.process_snapshot -eq $false)
    Assert '1k record counts' ($rec.active_tasks -eq 1 -and $rec.findings_count -eq 0 -and $rec.by_severity.warning -eq 0 -and $rec.by_severity.critical -eq 0)
    Assert '1l record empty suspect/input_errors/findings' (@($rec.suspects).Count -eq 0 -and @($rec.input_errors).Count -eq 0 -and @($rec.findings).Count -eq 0)
    Assert '1m record report_file/exit_code/dry_run' ($rec.report_file -eq 'latest.json' -and $rec.exit_code -eq 0 -and $rec.dry_run -eq $false)
    Assert '1n boundary report-only, no mutations' ($rec.boundary.report_only -eq $true -and $rec.boundary.board_mutation -eq $false -and $rec.boundary.budget_mutation -eq $false -and $rec.boundary.journal_mutation -eq $false -and $rec.boundary.session_interrupt -eq $false -and $rec.boundary.process_termination -eq $false)
    Assert '1o summary line names verdict and evidence dir' ($r.Out -match 'hung-worker-scan-report: verdict=ok' -and $r.Out -match 'evidence=' -and $r.Out -match 'hung-worker-scan')
    $bytes = [System.IO.File]::ReadAllBytes($f.Latest)
    Assert '1p latest.json has no UTF-8 BOM' (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191))
    $hbytes = [System.IO.File]::ReadAllBytes($f.History)
    Assert '1q history.jsonl has no UTF-8 BOM' (-not ($hbytes.Length -ge 3 -and $hbytes[0] -eq 239 -and $hbytes[1] -eq 187 -and $hbytes[2] -eq 191))

    # ================================================================ 2. stale claim
    Write-Host '2. stale claim produces suspected-hung evidence but exit 0'
    $f = New-Fixture 'stale'
    Write-HealthyFixture $f -ClaimedAt '2026-01-01T10:30:00Z'
    $r = Invoke-Runner $f
    Assert '2a exit 0 (report-only cron success)' ($r.Code -eq 0) "got=$($r.Code)"
    $latest = Read-Latest $f
    Assert '2b latest verdict suspected-hung' ($null -ne $latest -and $latest.summary.verdict -eq 'suspected-hung') "got=$($latest.summary.verdict)"
    $hist = Read-History $f
    $rec = $hist[0]
    Assert '2c record scanner verdict suspected-hung' ($rec.scanner.verdict -eq 'suspected-hung')
    Assert '2d record suspects T001' (@($rec.suspects) -contains 'T001')
    Assert '2e record findings include task-stale-claim for T001' ((Get-CodeSet $rec) -contains 'task-stale-claim' -and @($rec.findings | Where-Object { $_.code -eq 'task-stale-claim' -and $_.task -eq 'T001' -and $_.severity -eq 'warning' }).Count -eq 1)
    Assert '2f record by_severity warning >= 1' ($rec.by_severity.warning -ge 1)
    Assert '2g record exit_code 0 / findings_count matches' ($rec.exit_code -eq 0 -and $rec.findings_count -eq @($rec.findings).Count) "findings_count=$($rec.findings_count) actual=$(@($rec.findings).Count)"
    Assert '2h summary reports suspects=1' ($r.Out -match 'suspects=1')

    # ================================================================ 3. append-only history
    Write-Host '3. history.jsonl is append-only across runs; latest.json reflects newest run'
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $null = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $runnerScript -Project $f.Root -Now $script:NowIso2 2>$null | Out-String; $code2 = $LASTEXITCODE }
    finally { $ErrorActionPreference = $prevEap }
    Assert '3a second run exit 0' ($code2 -eq 0) "got=$($code2)"
    $hist = Read-History $f
    Assert '3b history now has two records' ($hist.Count -eq 2) "got=$($hist.Count)"
    Assert '3c first record preserved (12:00)' ((Get-Iso $hist[0].run_at) -eq '2026-01-01T12:00:00.0000000Z') "got=$($hist[0].run_at)"
    Assert '3d second record appended (12:15)' ((Get-Iso $hist[1].run_at) -eq '2026-01-01T12:15:00.0000000Z') "got=$($hist[1].run_at)"
    $latest = Read-Latest $f
    Assert '3e latest.json is newest run' ($null -ne $latest -and (Get-Iso $latest.as_of) -eq '2026-01-01T12:15:00.0000000Z') "got=$($latest.as_of)"
    $lines = @(Get-Content -LiteralPath $f.History -Encoding UTF8 | Where-Object { $_ -and $_.Trim() })
    Assert '3f every history line is one compact JSON object' ($lines.Count -eq 2 -and ($lines | Where-Object { ($_ | ConvertFrom-Json).tool -ne 'hung-worker-scan-report' }).Count -eq 0)

    # ================================================================ 4. input error
    Write-Host '4. missing inputs: exit 1, evidence still recorded'
    $f = New-Fixture 'missing-inputs'
    $r = Invoke-Runner $f
    Assert '4a exit 1 (input-error recorded)' ($r.Code -eq 1) "got=$($r.Code)"
    Assert '4b evidence written despite input error' ((Test-Path -LiteralPath $f.Latest -PathType Leaf) -and (Test-Path -LiteralPath $f.History -PathType Leaf))
    $latest = Read-Latest $f
    Assert '4c latest verdict input-error' ($null -ne $latest -and $latest.summary.verdict -eq 'input-error')
    $rec = (Read-History $f)[0]
    Assert '4d record exit_code 1, verdict input-error' ($rec.exit_code -eq 1 -and $rec.scanner.verdict -eq 'input-error')
    Assert '4e record carries three input errors' (@($rec.input_errors).Count -eq 3) "got=$(@($rec.input_errors).Count)"

    # ================================================================ 5. corrupt budget
    Write-Host '5. corrupt budget: input-error exit 1, board still scanned'
    $f = New-Fixture 'corrupt-budget'
    Write-HealthyFixture $f
    Write-TextNoBom -Path $f.Budget -Text '{ not json'
    $r = Invoke-Runner $f
    Assert '5a exit 1' ($r.Code -eq 1) "got=$($r.Code)"
    $rec = (Read-History $f)[0]
    Assert '5b budget input error recorded' ($rec.scanner.verdict -eq 'input-error' -and (@($rec.input_errors) -join ' ') -match 'budget')
    Assert '5c board task still counted' ($rec.active_tasks -eq 1)

    # ================================================================ 6. threshold passthrough
    Write-Host '6. scanner thresholds are forwarded'
    $f = New-Fixture 'threshold'
    Write-HealthyFixture $f -ClaimedAt '2026-01-01T10:30:00Z'
    $rDefault = Invoke-Runner $f
    $recDefault = (Read-History $f)[0]
    Assert '6a default threshold flags stale Assigned' (@($recDefault.suspects) -contains 'T001') "out=$($rDefault.Out)"
    $rLoose = Invoke-Runner $f @('-AssignedStaleMinutes', '600', '-OutDir', 'loose-out')
    $looseLatest = Get-Content -LiteralPath (Join-Path $f.Root 'loose-out\latest.json') -Raw | ConvertFrom-Json
    Assert '6b -AssignedStaleMinutes forwarded (no stale suspect)' ($rLoose.Code -eq 0 -and @($looseLatest.summary.suspects).Count -eq 0 -and $looseLatest.settings.assigned_stale_minutes -eq 600) "got=$($looseLatest.summary.verdict)"

    # ================================================================ 7. DryRun
    Write-Host '7. -DryRun writes nothing and creates no directory'
    $f = New-Fixture 'dryrun'
    Write-HealthyFixture $f
    $r = Invoke-Runner $f @('-DryRun')
    Assert '7a exit 0' ($r.Code -eq 0) "got=$($r.Code)"
    Assert '7b no evidence directory created' (-not (Test-Path -LiteralPath $f.Evidence))
    Assert '7c summary says dry-run' ($r.Out -match 'evidence=dry-run' -and $r.Out -match 'verdict=ok')
    $rJson = Invoke-Runner $f @('-DryRun', '-Json')
    $rec = $null
    try { $rec = $rJson.Out | ConvertFrom-Json } catch { $rec = $null }
    Assert '7d -DryRun -Json emits parseable record' ($rJson.Code -eq 0 -and $null -ne $rec -and $rec.tool -eq 'hung-worker-scan-report')
    Assert '7e dry-run record marks dry_run/no report_file' ($null -ne $rec -and $rec.dry_run -eq $true -and $null -eq $rec.report_file)
    Assert '7f still no evidence directory' (-not (Test-Path -LiteralPath $f.Evidence))

    # ================================================================ 8. -Json stdout
    Write-Host '8. -Json prints the evidence record; evidence files still written'
    $f = New-Fixture 'json-stdout'
    Write-HealthyFixture $f -ClaimedAt '2026-01-01T10:30:00Z'
    $r = Invoke-Runner $f @('-Json')
    $rec = $null
    try { $rec = $r.Out | ConvertFrom-Json } catch { $rec = $null }
    Assert '8a parseable JSON record' ($r.Code -eq 0 -and $null -ne $rec -and $rec.tool -eq 'hung-worker-scan-report')
    Assert '8b record matches evidence (verdict/suspects)' ($null -ne $rec -and $rec.scanner.verdict -eq 'suspected-hung' -and @($rec.suspects) -contains 'T001')
    $histRec = (Read-History $f)[0]
    Assert '8c stdout record equals history record' ($null -ne $rec -and $rec.run_at -eq $histRec.run_at -and $rec.findings_count -eq $histRec.findings_count)

    # ================================================================ 9. -Quiet
    Write-Host '9. -Quiet suppresses the summary line'
    $f = New-Fixture 'quiet'
    Write-HealthyFixture $f
    $r = Invoke-Runner $f @('-Quiet')
    Assert '9a exit 0' ($r.Code -eq 0) "got=$($r.Code)"
    Assert '9b stdout is empty' ([string]::IsNullOrWhiteSpace([string]$r.Out)) "out=$($r.Out)"
    Assert '9c evidence still written' (Test-Path -LiteralPath $f.Latest -PathType Leaf)

    # ================================================================ 10. read-only inputs
    Write-Host '10. report-only: inputs stay byte-identical'
    $f = New-Fixture 'readonly'
    Write-HealthyFixture $f -ClaimedAt '2026-01-01T09:00:00Z'
    $before = @((Get-Sha $f.Tasks), (Get-Sha $f.Budget), (Get-Sha $f.Journal)) -join '|'
    $null = Invoke-Runner $f
    $null = Invoke-Runner $f @('-DryRun')
    $null = Invoke-Runner $f @('-Json')
    $after = @((Get-Sha $f.Tasks), (Get-Sha $f.Budget), (Get-Sha $f.Journal)) -join '|'
    Assert '10a tasks/budget/journal unchanged' ($before -eq $after)

    # ================================================================ 11. missing scanner
    Write-Host '11. missing scanner fails closed (exit 2, no evidence)'
    $f = New-Fixture 'no-scanner'
    Write-HealthyFixture $f
    $isolated = Join-Path $work 'isolated-runner'
    New-Item -ItemType Directory -Force -Path $isolated | Out-Null
    $isolatedRunner = Join-Path $isolated 'hung-worker-scan-report.ps1'
    Copy-Item -LiteralPath $runnerScript -Destination $isolatedRunner
    $r = Invoke-Runner $f @() -Runner $isolatedRunner
    Assert '11a exit 2' ($r.Code -eq 2) "got=$($r.Code)"
    Assert '11b no evidence written' (-not (Test-Path -LiteralPath $f.Evidence))

    # ================================================================ 12. bad cadence
    Write-Host '12. invalid -CadenceMinutes is rejected before scanning'
    $f = New-Fixture 'bad-cadence'
    Write-HealthyFixture $f
    $r = Invoke-Runner $f @('-CadenceMinutes', '0')
    Assert '12a exit 2' ($r.Code -eq 2) "got=$($r.Code)"
    Assert '12b no evidence written' (-not (Test-Path -LiteralPath $f.Evidence))

    # ================================================================ 13. cadence recorded
    Write-Host '13. cadence is recorded in the evidence record'
    $f = New-Fixture 'cadence-recorded'
    Write-HealthyFixture $f
    $r = Invoke-Runner $f @('-CadenceMinutes', '10')
    $rec = (Read-History $f)[0]
    Assert '13a exit 0 and cadence_minutes=10' ($r.Code -eq 0 -and $rec.cadence_minutes -eq 10) "got=$($rec.cadence_minutes)"

    # ================================================================ 14. relative OutDir
    Write-Host '14. relative -OutDir resolves against -Project'
    $f = New-Fixture 'relative-outdir'
    Write-HealthyFixture $f
    $r = Invoke-Runner $f @('-OutDir', 'custom-evidence')
    Assert '14a exit 0' ($r.Code -eq 0) "got=$($r.Code)"
    Assert '14b files under project-relative dir' ((Test-Path -LiteralPath (Join-Path $f.Root 'custom-evidence\latest.json')) -and (Test-Path -LiteralPath (Join-Path $f.Root 'custom-evidence\history.jsonl')))
    Assert '14c default evidence dir unused' (-not (Test-Path -LiteralPath $f.Evidence))

    # ================================================================ 15. explicit BudgetPath
    Write-Host '15. explicit -BudgetPath overrides the default state path'
    $f = New-Fixture 'explicit-budget'
    Write-HealthyFixture $f
    $altBudget = Join-Path $f.Root 'alt-budget.json'
    Copy-Item -LiteralPath $f.Budget -Destination $altBudget
    Remove-Item -LiteralPath $f.Budget -Force
    $rNoBudget = Invoke-Runner $f
    Assert '15a default budget missing -> input-error exit 1' ($rNoBudget.Code -eq 1) "got=$($rNoBudget.Code)"
    $rAlt = Invoke-Runner $f @('-BudgetPath', $altBudget, '-OutDir', 'alt-out')
    $altRec = (Get-Content -LiteralPath (Join-Path $f.Root 'alt-out\history.jsonl') -Encoding UTF8 | Select-Object -First 1) | ConvertFrom-Json
    Assert '15b explicit budget restores healthy scan' ($rAlt.Code -eq 0 -and $altRec.scanner.verdict -eq 'ok') "got=$($rAlt.Code) verdict=$($altRec.scanner.verdict)"

    # ================================================================ 16. static boundary
    Write-Host '16. runner source has no destructive/mutation cmdlets or heuristic snapshot'
    $src = Get-Content -LiteralPath $runnerScript -Raw -Encoding UTF8
    Assert '16a no destructive cmdlets' (-not ($src -match 'Stop-Process|taskkill|Remove-Item|Stop-Computer|Move-Item'))
    Assert '16b no live process snapshot flag' (-not ($src -match '-IncludeProcessSnapshot'))
    Assert '16c documents report-only boundary' ($src -match 'report-only' -and $src -match 'latest\.json' -and $src -match 'history\.jsonl')
}
finally {
    if ($null -eq $savedBudgetEnv) { Remove-Item Env:\AGENT_BUDGET_STATE_PATH -ErrorAction SilentlyContinue }
    else { $env:AGENT_BUDGET_STATE_PATH = $savedBudgetEnv }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ('Results: {0} passed, {1} failed' -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
