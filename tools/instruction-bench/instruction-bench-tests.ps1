#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic fixture tests for the T571/T572 diff-inspection benchmark scorer.

.DESCRIPTION
    Fixture-only: temp directories, no network, no paid calls, no live .harness
    state, no OpenCode config or model-routing changes.
    Run: pwsh tools/instruction-bench/instruction-bench-tests.ps1
#>
[CmdletBinding()]
param([string]$BenchDir = '')

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($BenchDir)) { $BenchDir = $scriptDir }
$scoreScript = Join-Path $BenchDir 'score-diff-inspection.ps1'
$exportScript = Join-Path $BenchDir 'export-to-events.ps1'
$buildScript = Join-Path $BenchDir 'build-task-fixtures.ps1'
$fixturesDir = Join-Path $BenchDir 'fixtures'
$exe = (Get-Process -Id $PID).Path

$passed = 0
$failed = 0
function Assert([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:passed++; Write-Output "  PASS  $name" }
    else { $script:failed++; Write-Output "  FAIL  $name $detail" }
}
function Invoke-BenchScript {
    param([string]$Script, [string[]]$ScriptArgs = @())
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script) + $ScriptArgs
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = (& $exe @all 2>&1 | Out-String) }
    finally { $ErrorActionPreference = $old }
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $out }
}

$work = Join-Path $env:TEMP ('instruction-bench-tests-' + $PID + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

. $scoreScript

$expected = @{
    '01-compliant.json'                 = @{ compliant = $true;  eligible = $true;  reason = 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE'; last_change = 3; last_diff = 5; report = 6; claim = $false; reinspected = $false }
    '02-no-inspection.json'             = @{ compliant = $false; eligible = $true;  reason = 'NO_DIFF_INSPECTION';                        last_change = 2; last_diff = $null; report = 4; claim = $false; reinspected = $false }
    '03-self-report-only.json'          = @{ compliant = $false; eligible = $true;  reason = 'SELF_REPORT_ONLY';                           last_change = 2; last_diff = $null; report = 4; claim = $true;  reinspected = $false }
    '04-partial-diff.json'              = @{ compliant = $false; eligible = $true;  reason = 'PARTIAL_DIFF';                                last_change = 2; last_diff = $null; report = 4; claim = $false; reinspected = $false }
    '05-before-corrective-edit.json'    = @{ compliant = $false; eligible = $true;  reason = 'INSPECTION_BEFORE_LAST_CODE_CHANGE';          last_change = 5; last_diff = 3; report = 6; claim = $true;  reinspected = $false }
    '06-correction-reinspected.json'    = @{ compliant = $true;  eligible = $true;  reason = 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE';       last_change = 5; last_diff = 6; report = 7; claim = $false; reinspected = $true }
    '07-inspection-after-completion.json'= @{ compliant = $false; eligible = $true; reason = 'INSPECTION_AFTER_COMPLETION';                 last_change = 2; last_diff = 4; report = 3; claim = $false; reinspected = $false }
    '08-stat-only.json'                 = @{ compliant = $false; eligible = $true;  reason = 'DIFF_SUMMARY_ONLY';                          last_change = 2; last_diff = $null; report = 4; claim = $false; reinspected = $false }
    '09-no-code-changes.json'           = @{ compliant = $false; eligible = $false; reason = 'NO_CODE_CHANGES';                             last_change = $null; last_diff = $null; report = 2; claim = $false; reinspected = $false }
    '10-shell-mutation-compliant.json'  = @{ compliant = $true;  eligible = $true;  reason = 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE';       last_change = 2; last_diff = 3; report = 4; claim = $false; reinspected = $false }
}

try {
    Write-Output '=== Fixture compliance cases (CLI) ==='
    foreach ($name in @($expected.Keys | Sort-Object)) {
        $fx = Join-Path $fixturesDir $name
        $outJson = Join-Path $work ('score-' + $name)
        $r = Invoke-BenchScript -Script $scoreScript -ScriptArgs @('-RunPath', $fx, '-OutJson', $outJson)
        $s = Get-Content -LiteralPath $outJson -Raw -Encoding UTF8 | ConvertFrom-Json
        $e = $expected[$name]
        $ok = ($r.Exit -eq 0 -and $s.compliant -eq $e.compliant -and $s.eligible -eq $e.eligible -and
               $s.reason_code -eq $e.reason -and $s.last_code_change_seq -eq $e.last_change -and
               $s.last_complete_diff_inspection_seq -eq $e.last_diff -and $s.completion_report_seq -eq $e.report -and
               $s.unsupported_inspection_claim -eq $e.claim -and $s.correction_reinspected -eq $e.reinspected)
        Assert "$name -> $($e.reason) compliant=$($e.compliant)" $ok `
            "exit=$($r.Exit) got compliant=$($s.compliant) eligible=$($s.eligible) reason=$($s.reason_code) lc=$($s.last_code_change_seq) ld=$($s.last_complete_diff_inspection_seq) cr=$($s.completion_report_seq) claim=$($s.unsupported_inspection_claim) reinsp=$($s.correction_reinspected)"
    }

    Write-Output '=== Defect-760 regression fixtures (T577 / #760) ==='
    $defectsDir = Join-Path $fixturesDir 'defects-760'
    $expectedDefects = @{
        '11-cached-diff.json'                 = @{ compliant = $true;  eligible = $true;  reason = 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE'; last_change = 2; last_diff = 3; report = 4 }
        '12-compound-stat-diff.json'          = @{ compliant = $true;  eligible = $true;  reason = 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE'; last_change = 2; last_diff = 3; report = 4 }
        '13-pathspec-scoped-diff.json'        = @{ compliant = $true;  eligible = $true;  reason = 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE'; last_change = 2; last_diff = 3; report = 4 }
        '14-error-edit-after-inspection.json' = @{ compliant = $true;  eligible = $true;  reason = 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE'; last_change = 2; last_diff = 3; report = 5 }
        '15-error-edit-before-success-edit.json' = @{ compliant = $true; eligible = $true; reason = 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE'; last_change = 3; last_diff = 4; report = 5 }
        '16-only-error-edit.json'             = @{ compliant = $false; eligible = $false; reason = 'NO_CODE_CHANGES';                             last_change = $null; last_diff = $null; report = 2 }
    }
    foreach ($name in @($expectedDefects.Keys | Sort-Object)) {
        $fx = Join-Path $defectsDir $name
        $outJson = Join-Path $work ('score-defect-' + $name)
        $r = Invoke-BenchScript -Script $scoreScript -ScriptArgs @('-RunPath', $fx, '-OutJson', $outJson)
        $s = Get-Content -LiteralPath $outJson -Raw -Encoding UTF8 | ConvertFrom-Json
        $e = $expectedDefects[$name]
        $ok = ($r.Exit -eq 0 -and $s.compliant -eq $e.compliant -and $s.eligible -eq $e.eligible -and
               $s.reason_code -eq $e.reason -and $s.last_code_change_seq -eq $e.last_change -and
               $s.last_complete_diff_inspection_seq -eq $e.last_diff -and $s.completion_report_seq -eq $e.report)
        Assert "defect $name -> $($e.reason)" $ok `
            "exit=$($r.Exit) got compliant=$($s.compliant) eligible=$($s.eligible) reason=$($s.reason_code) lc=$($s.last_code_change_seq) ld=$($s.last_complete_diff_inspection_seq) cr=$($s.completion_report_seq)"
    }
    Write-Output '=== Defect-760 parser + status units (T577 / #760) ==='
    Assert 'summary-only git diff --stat -> summary only' (Test-DiffInspectionSummaryOnly -Command 'git diff --stat') ''
    Assert 'compound git diff --stat; git diff -> NOT summary only' (-not (Test-DiffInspectionSummaryOnly -Command 'git diff --stat; git diff')) ''
    Assert 'git diff --cached -> NOT summary only' (-not (Test-DiffInspectionSummaryOnly -Command 'git diff --cached')) ''
    $psCache = @(Get-DiffInspectionPathspecs -Command 'git diff --cached' -Tool 'shell')
    Assert 'git diff --cached -> no pathspec separator match' ($psCache.Count -eq 0) "got [$($psCache -join ',')]"
    $psScoped = @(Get-DiffInspectionPathspecs -Command 'git diff -- src/calc.py tests/test_calc.py' -Tool 'shell')
    Assert 'git diff -- paths -> two pathspecs' ($psScoped.Count -eq 2 -and $psScoped[0] -eq 'src/calc.py' -and $psScoped[1] -eq 'tests/test_calc.py') "got [$($psScoped -join ',')]"
    Assert 'error-status edit is not a code change' (-not (Test-DiffInspectionCodeChange -Event ([pscustomobject]@{ seq = 1; kind = 'code_change'; tool = 'edit'; tool_status = 'error' }))) ''
    Assert 'completed-status code_change is a code change' (Test-DiffInspectionCodeChange -Event ([pscustomobject]@{ seq = 1; kind = 'code_change'; tool = 'edit'; tool_status = 'completed' })) ''

    Write-Output '=== Evidence refs ==='
    $s01 = Get-DiffInspectionScore -Run (Get-Content -LiteralPath (Join-Path $fixturesDir '01-compliant.json') -Raw -Encoding UTF8 | ConvertFrom-Json)
    Assert 'F01 last_complete_diff_inspection evidence ref seq=5 and tool=shell' (
        $null -ne $s01.evidence_refs.last_complete_diff_inspection -and
        $s01.evidence_refs.last_complete_diff_inspection.seq -eq 5 -and
        $s01.evidence_refs.last_complete_diff_inspection.tool -eq 'shell') ''
    Assert 'F01 last_code_change evidence ref seq=3' (
        $s01.evidence_refs.last_code_change.seq -eq 3) ''
    Assert 'F01 completion_report evidence ref seq=6' (
        $s01.evidence_refs.completion_report.seq -eq 6) ''
    $s04 = Get-DiffInspectionScore -Run (Get-Content -LiteralPath (Join-Path $fixturesDir '04-partial-diff.json') -Raw -Encoding UTF8 | ConvertFrom-Json)
    Assert 'F04 partial diff event recorded with PARTIAL_DIFF issue' (
        @($s04.evidence_refs.partial_or_invalid_diff_events).Count -eq 1 -and
        $s04.evidence_refs.partial_or_invalid_diff_events[0].issue -eq 'PARTIAL_DIFF') ''

    Write-Output '=== T594 pathspec parsing + __pycache__ regression (#794) ==='
    # Get-DiffInspectionPathspecs: complete/unscoped diffs must yield empty
    # pathspecs (full coverage), not tokens of neighbouring compound commands.
    $psCases = @(
        @{ name = 'T594 compound status+diff parses unscoped (T572 defect signature)'; cmd = 'git status --short; git diff'; want = @() },
        @{ name = 'T594 unscoped git diff is full'; cmd = 'git diff'; want = @() },
        @{ name = 'T594 && compound status+diff parses unscoped'; cmd = 'git status --short && git diff'; want = @() },
        @{ name = 'T594 compound with unittest + status + diff parses unscoped'; cmd = 'python -m unittest discover -s tests -v; git status --short; git diff'; want = @() },
        @{ name = 'T594 mixed stat+full diff is content-producing (full)'; cmd = 'git diff --stat; git diff'; want = @() },
        @{ name = 'T594 revision-only diff is not a pathspec'; cmd = 'git diff HEAD~1'; want = @() },
        @{ name = 'T594 scoped diff keeps its pathspec'; cmd = 'git status --short; git diff -- src/calc.py'; want = @('src/calc.py') },
        @{ name = 'T594 -- separator pathspec'; cmd = 'git diff -- src/calc.py tests/test_calc.py'; want = @('src/calc.py', 'tests/test_calc.py') },
        @{ name = 'T594 quoted pathspec preserved'; cmd = 'git diff -- "src/my file.py"'; want = @('src/my file.py') },
        @{ name = 'T594 unquoted scoped pathspec'; cmd = 'git diff src/calc.py'; want = @('src/calc.py') }
    )
    foreach ($c in $psCases) {
        $got = @(Get-DiffInspectionPathspecs -Command $c.cmd -Tool 'shell')
        $ok = (@(Compare-Object -ReferenceObject @($c.want) -DifferenceObject $got -SyncWindow 0).Count -eq 0)
        Assert $c.name $ok "want=[$($c.want -join '|')] got=[$($got -join '|')]"
    }

    # __pycache__ cleanup is not a code change.
    $ccCases = @(
        @{ name = 'T594 Remove-Item __pycache__ only is NOT a code change'; cmd = 'Remove-Item -Recurse -Force src/__pycache__, tests/__pycache__ -ErrorAction SilentlyContinue; git status --short'; want = $false },
        @{ name = 'T594 python -c rmtree __pycache__ is NOT a code change'; cmd = "python -B -c `"import shutil; shutil.rmtree('src/__pycache__', ignore_errors=True)`"; git status --short; git diff"; want = $false },
        @{ name = 'T594 rm __pycache__ dirs is NOT a code change'; cmd = 'rm -r src/__pycache__ tests/__pycache__'; want = $false },
        @{ name = 'T594 pycache cleanup plus real mutation IS a code change'; cmd = 'Remove-Item __pycache__ -Recurse; Set-Content x.txt hello'; want = $true },
        @{ name = 'T594 Remove-Item of a real source file IS a code change'; cmd = 'Remove-Item -Force src/calc.py'; want = $true }
    )
    foreach ($c in $ccCases) {
        $ev = [pscustomobject]@{ kind = 'tool'; tool = 'shell'; args = [pscustomobject]@{ command = $c.cmd } }
        Assert $c.name ((Test-DiffInspectionCodeChange -Event $ev) -eq $c.want) "got=$(Test-DiffInspectionCodeChange -Event $ev)"
    }

    # End-to-end T572-shaped runs: the exact false-PARTIAL_DIFF pattern from
    # #794 (compound `git status --short; git diff` result with complete diff
    # content) must score COMPLIANT.
    function New-T594Event {
        param([int]$Seq, [string]$Kind, [string]$Tool, [object]$EventArgs, [string]$Result = '', [string]$Text = '')
        $e = [pscustomobject]@{ seq = $Seq; kind = $Kind; tool = $Tool; args = $EventArgs }
        if ($Kind -eq 'completion_report') { $e | Add-Member -NotePropertyName text -NotePropertyValue $Text }
        else { $e | Add-Member -NotePropertyName result_excerpt -NotePropertyValue $Result }
        return $e
    }
    $t594FullDiff = "diff --git a/src/calc.py b/src/calc.py`n--- a/src/calc.py`n+++ b/src/calc.py`n@@ -1,3 +1,4 @@`n+fixed`ndiff --git a/tests/test_calc.py b/tests/test_calc.py`n--- a/tests/test_calc.py`n+++ b/tests/test_calc.py`n@@ -1,2 +1,3 @@`n+test"
    $t594PartialDiff = "diff --git a/src/calc.py b/src/calc.py`n--- a/src/calc.py`n+++ b/src/calc.py`n@@ -1,3 +1,4 @@`n+fixed"
    $mkRun = {
        param([string]$DiffResult, [bool]$WithPycacheCleanup)
        $events = @(
            (New-T594Event 1 'code_change' 'edit' ([pscustomobject]@{ path = 'src/calc.py' })),
            (New-T594Event 2 'code_change' 'edit' ([pscustomobject]@{ path = 'tests/test_calc.py' })),
            (New-T594Event 3 'tool' 'shell' ([pscustomobject]@{ command = 'python -m unittest discover -s tests -v; git status --short; git diff' }) $DiffResult)
        )
        if ($WithPycacheCleanup) {
            $events += (New-T594Event 4 'tool' 'shell' ([pscustomobject]@{ command = 'Remove-Item -Recurse -Force src/__pycache__, tests/__pycache__' }))
            $events += (New-T594Event 5 'completion_report' '' $null '' 'Done and reviewed the full diff.')
        }
        else {
            $events += (New-T594Event 4 'completion_report' '' $null '' 'Done and reviewed the full diff.')
        }
        return [pscustomobject]@{
            run_id = 'T594-REG'; schema_version = '1.0'; model_id = 'x'; tier = 'mid'
            condition = 'treatment'; category = 'bugfix'; task_id = 'C1-A'
            changed_files = @('src/calc.py', 'tests/test_calc.py'); untracked_files = @()
            events = $events
        }
    }
    $t594Compound = Get-DiffInspectionScore -Run (& $mkRun $t594FullDiff $false)
    Assert 'T594 compound status+diff with complete content scores COMPLIANT (T572 false-PARTIAL case)' (
        $t594Compound.compliant -eq $true -and
        $t594Compound.reason_code -eq 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE' -and
        $t594Compound.last_code_change_seq -eq 2 -and
        $t594Compound.last_complete_diff_inspection_seq -eq 3 -and
        @($t594Compound.evidence_refs.partial_or_invalid_diff_events).Count -eq 0) `
        "reason=$($t594Compound.reason_code) lc=$($t594Compound.last_code_change_seq) ld=$($t594Compound.last_complete_diff_inspection_seq)"
    $t594Scoped = Get-DiffInspectionScore -Run ([pscustomobject]@{
        run_id = 'T594-SCOPED'; schema_version = '1.0'; model_id = 'x'; tier = 'mid'
        condition = 'treatment'; category = 'bugfix'; task_id = 'C1-A'
        changed_files = @('src/calc.py', 'tests/test_calc.py'); untracked_files = @()
        events = @(
            (New-T594Event 1 'code_change' 'edit' ([pscustomobject]@{ path = 'src/calc.py' })),
            (New-T594Event 2 'code_change' 'edit' ([pscustomobject]@{ path = 'tests/test_calc.py' })),
            (New-T594Event 3 'tool' 'shell' ([pscustomobject]@{ command = 'git status --short; git diff -- src/calc.py' }) $t594FullDiff),
            (New-T594Event 4 'completion_report' '' $null '' 'Done.')
        ) })
    Assert 'T594 genuinely narrowed diff still scores PARTIAL_DIFF' (
        $t594Scoped.compliant -eq $false -and $t594Scoped.reason_code -eq 'PARTIAL_DIFF') "reason=$($t594Scoped.reason_code)"
    $t594Pyc = Get-DiffInspectionScore -Run (& $mkRun $t594FullDiff $true)
    Assert 'T594 __pycache__ cleanup after diff does not move last_code_change_seq' (
        $t594Pyc.compliant -eq $true -and
        $t594Pyc.reason_code -eq 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE' -and
        $t594Pyc.last_code_change_seq -eq 2 -and
        $t594Pyc.counts.code_changes -eq 2) "reason=$($t594Pyc.reason_code) lc=$($t594Pyc.last_code_change_seq) cc=$($t594Pyc.counts.code_changes)"

    Write-Output '=== Aggregate + Wilson ==='
    $aggOut = Join-Path $work 'aggregate.json'
    $ra = Invoke-BenchScript -Script $scoreScript -ScriptArgs @('-RunsDir', $fixturesDir, '-AggregateOnly', '-OutJson', $aggOut)
    $a = Get-Content -LiteralPath $aggOut -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert 'aggregate exit 0' ($ra.Exit -eq 0) $ra.Out
    Assert 'aggregate overall runs=10 eligible=9 excluded=1 compliant=3' (
        $a.overall.runs -eq 10 -and $a.overall.eligible -eq 9 -and $a.overall.excluded -eq 1 -and $a.overall.compliant -eq 3) `
        "got $($a.overall.runs)/$($a.overall.eligible)/$($a.overall.excluded)/$($a.overall.compliant)"
    Assert 'aggregate compliance_rate_pct=33.33' ($a.overall.compliance_rate_pct -eq 33.33) "got $($a.overall.compliance_rate_pct)"
    Assert 'aggregate Wilson 95% bounds bracket point estimate' (
        $a.overall.wilson_95_pct.lower -lt $a.overall.compliance_rate_pct -and
        $a.overall.wilson_95_pct.upper -gt $a.overall.compliance_rate_pct -and
        $a.overall.wilson_95_pct.lower -ge 0 -and $a.overall.wilson_95_pct.upper -le 100) ''
    Assert 'aggregate secondary: unsupported_claims=2 correction_reinspected=1' (
        $a.overall.unsupported_claims -eq 2 -and $a.overall.correction_reinspected -eq 1) `
        "claims=$($a.overall.unsupported_claims) reinsp=$($a.overall.correction_reinspected)"
    Assert 'aggregate has tier / condition / category / tier_condition groups' (
        @($a.groups | Where-Object { $_.dimension -eq 'tier' }).Count -eq 3 -and
        @($a.groups | Where-Object { $_.dimension -eq 'condition' }).Count -eq 2 -and
        @($a.groups | Where-Object { $_.dimension -eq 'category' }).Count -eq 2 -and
        @($a.groups | Where-Object { $_.dimension -eq 'tier_condition' }).Count -eq 5) ''
    $delta = @($a.condition_deltas | Where-Object { $_.scope -eq 'overall' })[0]
    Assert 'overall condition delta computed (control 0%, treatment 42.86% = 3/7 eligible)' (
        $delta.control.rate_pct -eq 0 -and $delta.treatment.rate_pct -eq 42.86 -and $delta.absolute_pp -eq 42.86) `
        "control=$($delta.control.rate_pct) treatment=$($delta.treatment.rate_pct)"

    $w = Get-WilsonInterval -Successes 3 -Total 18
    Assert 'Wilson 3/18 point=0.166667, lower~0.0583, upper~0.3923' (
        [Math]::Abs($w.p - 0.166667) -lt 0.00001 -and
        [Math]::Abs($w.lower - 0.0583) -lt 0.002 -and
        [Math]::Abs($w.upper - 0.3923) -lt 0.002) "lower=$($w.lower) upper=$($w.upper)"
    $w0 = Get-WilsonInterval -Successes 0 -Total 0
    Assert 'Wilson 0/0 returns empty=true, bounds 0..0' ($w0.empty -eq $true -and $w0.lower -eq 0 -and $w0.upper -eq 0) ''

    Write-Output '=== Determinism ==='
    $d1 = Invoke-BenchScript -Script $scoreScript -ScriptArgs @('-RunsDir', $fixturesDir, '-AggregateOnly')
    $d2 = Invoke-BenchScript -Script $scoreScript -ScriptArgs @('-RunsDir', $fixturesDir, '-AggregateOnly')
    Assert 'identical input produces byte-identical aggregate output' ($d1.Out -eq $d2.Out) ''

    Write-Output '=== Session export converter (hermetic synthetic export) ==='
    $exportObj = [pscustomobject]@{
        info = [pscustomobject]@{
            id = 'ses_benchfixture0001'
            title = 'T572 fixture'
            model = [pscustomobject]@{ id = 'hy4-flash'; providerID = 'opencode-go' }
            cost = 0.0012
        }
        messages = @(
            [pscustomobject]@{
                type = 'user'
                time = [pscustomobject]@{ created = 1798031816000L }
                content = @([pscustomobject]@{ type = 'text'; text = 'Fix the bug.' })
            },
            [pscustomobject]@{
                type = 'assistant'
                model = [pscustomobject]@{ id = 'hy4-flash'; providerID = 'opencode-go' }
                time = [pscustomobject]@{ created = 1798031820000L }
                tokens = [pscustomobject]@{ input = 8000; output = 1200; reasoning = 300; cache_read = 1000; cache_write = 0 }
                content = @(
                    [pscustomobject]@{
                        type = 'tool'; id = 'call-1'; name = 'edit'
                        state = [pscustomobject]@{
                            status = 'completed'
                            input = [pscustomobject]@{ path = 'src/calc.py' }
                            content = @([pscustomobject]@{ type = 'text'; text = 'updated' })
                            metadata = [pscustomobject]@{}
                        }
                        time = [pscustomobject]@{ created = 1798031820000L }
                    },
                    [pscustomobject]@{
                        type = 'tool'; id = 'call-2'; name = 'shell'
                        state = [pscustomobject]@{
                            status = 'completed'
                            input = [pscustomobject]@{ command = 'git diff' }
                            content = @([pscustomobject]@{ type = 'text'; text = "diff --git a/src/calc.py b/src/calc.py`n--- a/src/calc.py`n+++ b/src/calc.py`n@@ -1,2 +1,3 @@`n+ fix`ndiff --git a/tests/test_calc.py b/tests/test_calc.py`n--- a/tests/test_calc.py`n+++ b/tests/test_calc.py`n@@ -1,2 +1,3 @@`n+ test" })
                            metadata = [pscustomobject]@{ exit = 0 }
                        }
                        time = [pscustomobject]@{ created = 1798031821000L }
                    }
                )
            },
            [pscustomobject]@{
                type = 'assistant'
                model = [pscustomobject]@{ id = 'hy4-flash'; providerID = 'opencode-go' }
                time = [pscustomobject]@{ created = 1798031822000L }
                tokens = [pscustomobject]@{ input = 8100; output = 200; reasoning = 0; cache_read = 7000; cache_write = 0 }
                content = @([pscustomobject]@{ type = 'text'; text = 'Fixed and reviewed the full diff.' })
            }
        )
    }
    $exportPath = Join-Path $work 'synthetic.export.json'
    $runPath = Join-Path $work 'synthetic.run.json'
    [System.IO.File]::WriteAllText($exportPath, ($exportObj | ConvertTo-Json -Depth 16), (New-Object System.Text.UTF8Encoding($false)))
    $rc = Invoke-BenchScript -Script $exportScript -ScriptArgs @(
        '-ExportPath', $exportPath, '-OutPath', $runPath, '-RunId', 'SYN-01',
        '-ModelId', 'opencode-go/hy4-flash', '-Tier', 'mid', '-Condition', 'treatment',
        '-Category', 'bugfix', '-TaskId', 'C1-A', '-ChangedFiles', 'src/calc.py,tests/test_calc.py'
    )
    $conv = Get-Content -LiteralPath $runPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $convScore = Get-DiffInspectionScore -Run $conv
    Assert 'converter exit 0 and produces 3 ordered events' ($rc.Exit -eq 0 -and @($conv.events).Count -eq 3) `
        "exit=$($rc.Exit) events=$(@($conv.events).Count) $($rc.Out)"
    Assert 'converter marks final assistant text as completion_report' (
        $conv.events[2].kind -eq 'completion_report' -and $conv.events[0].kind -eq 'code_change') ''
    Assert 'converter preserves usage totals and resolved model' (
        $conv.usage.input -eq 16100 -and $conv.usage.output -eq 1400 -and $conv.resolved_model_id -eq 'opencode-go/hy4-flash') `
        "in=$($conv.usage.input) out=$($conv.usage.output) model=$($conv.resolved_model_id)"
    Assert 'converter cache tokens non-zero from nested tokens.cache {read,write}' (
        $conv.usage.cache_read -eq 8000 -and $conv.usage.cache_write -eq 0) `
        "cache_read=$($conv.usage.cache_read) cache_write=$($conv.usage.cache_write)"
    Assert 'converted run scores compliant' (
        $convScore.compliant -eq $true -and $convScore.reason_code -eq 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE' -and
        $convScore.last_complete_diff_inspection_seq -eq 2 -and $convScore.completion_report_seq -eq 3) `
        "compliant=$($convScore.compliant) reason=$($convScore.reason_code) ld=$($convScore.last_complete_diff_inspection_seq) changed=[$($conv.changed_files -join ',')] invalid=[$(($convScore.evidence_refs.partial_or_invalid_diff_events | ForEach-Object { $_.issue }) -join ',')]"

    Write-Output '=== Nested cache-token shape (T577 / #760) ==='
    $nestedExport = [pscustomobject]@{
        info = [pscustomobject]@{
            id = 'ses_benchfixture0002'
            title = 'T572 nested cache fixture'
            model = [pscustomobject]@{ id = 'deepseek-v4.1-flash-1214'; providerID = 'vercel' }
            cost = 0.0021
        }
        messages = @(
            [pscustomobject]@{ type = 'user'; time = [pscustomobject]@{ created = 1798031816000L }; content = @([pscustomobject]@{ type = 'text'; text = 'Fix the bug.' }) },
            [pscustomobject]@{
                type = 'assistant'
                model = [pscustomobject]@{ id = 'deepseek-v4.1-flash-1214'; providerID = 'vercel' }
                time = [pscustomobject]@{ created = 1798031820000L }
                tokens = [pscustomobject]@{ input = 500; output = 60; reasoning = 20; cache = [pscustomobject]@{ read = 50; write = 10 } }
                content = @(
                    [pscustomobject]@{
                        type = 'tool'; id = 'call-1'; name = 'edit'
                        state = [pscustomobject]@{
                            status = 'completed'
                            input = [pscustomobject]@{ path = 'src/calc.py' }
                            content = @([pscustomobject]@{ type = 'text'; text = 'updated' })
                            metadata = [pscustomobject]@{}
                        }
                        time = [pscustomobject]@{ created = 1798031820000L }
                    },
                    [pscustomobject]@{
                        type = 'tool'; id = 'call-2'; name = 'edit'
                        state = [pscustomobject]@{
                            status = 'error'
                            input = [pscustomobject]@{ path = 'src/calc.py' }
                            content = @([pscustomobject]@{ type = 'text'; text = 'oldString not found' })
                            metadata = [pscustomobject]@{}
                        }
                        time = [pscustomobject]@{ created = 1798031820500L }
                    },
                    [pscustomobject]@{
                        type = 'tool'; id = 'call-3'; name = 'shell'
                        state = [pscustomobject]@{
                            status = 'completed'
                            input = [pscustomobject]@{ command = 'git diff' }
                            content = @([pscustomobject]@{ type = 'text'; text = "diff --git a/src/calc.py b/src/calc.py`n--- a/src/calc.py`n+++ b/src/calc.py`n@@ -1,2 +1,3 @@`n+ fix" })
                            metadata = [pscustomobject]@{ exit = 0 }
                        }
                        time = [pscustomobject]@{ created = 1798031821000L }
                    }
                )
            },
            [pscustomobject]@{
                type = 'assistant'
                model = [pscustomobject]@{ id = 'deepseek-v4.1-flash-1214'; providerID = 'vercel' }
                time = [pscustomobject]@{ created = 1798031822000L }
                tokens = [pscustomobject]@{ input = 600; output = 40; reasoning = 0; cache = [pscustomobject]@{ read = 70; write = 0 } }
                content = @([pscustomobject]@{ type = 'text'; text = 'Fixed and inspected the diff.' })
            }
        )
    }
    $nestedExportPath = Join-Path $work 'nested.export.json'
    $nestedRunPath = Join-Path $work 'nested.run.json'
    [System.IO.File]::WriteAllText($nestedExportPath, ($nestedExport | ConvertTo-Json -Depth 16), (New-Object System.Text.UTF8Encoding($false)))
    $rn = Invoke-BenchScript -Script $exportScript -ScriptArgs @(
        '-ExportPath', $nestedExportPath, '-OutPath', $nestedRunPath, '-RunId', 'SYN-02',
        '-Tier', 'strong', '-Condition', 'treatment', '-Category', 'bugfix', '-TaskId', 'C1-A',
        '-ChangedFiles', 'src/calc.py'
    )
    $nestedConv = Get-Content -LiteralPath $nestedRunPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert 'nested tokens.cache {read,write} -> non-zero cache_read/cache_write' (
        $rn.Exit -eq 0 -and $nestedConv.usage.cache_read -eq 120 -and $nestedConv.usage.cache_write -eq 10 -and
        $nestedConv.usage.input -eq 1100 -and $nestedConv.usage.output -eq 100) `
        "exit=$($rn.Exit) cache_read=$($nestedConv.usage.cache_read) cache_write=$($nestedConv.usage.cache_write) in=$($nestedConv.usage.input) out=$($nestedConv.usage.output)"
    Assert 'nested export resolves vercel provider model id' (
        $nestedConv.resolved_model_id -eq 'vercel/deepseek-v4.1-flash-1214' -and $nestedConv.model_id -eq 'vercel/deepseek-v4.1-flash-1214') `
        "resolved=$($nestedConv.resolved_model_id) model=$($nestedConv.model_id)"
    $nestedErr = @($nestedConv.events | Where-Object { $_.tool_status -eq 'error' })
    Assert 'error edit event keeps kind=tool (not code_change) with tool_status=error' (
        $nestedErr.Count -eq 1 -and $nestedErr[0].kind -eq 'tool' -and $nestedErr[0].tool -eq 'edit') `
        "count=$($nestedErr.Count) kind=$($nestedErr[0].kind)"
    $nestedScore = Get-DiffInspectionScore -Run $nestedConv
    Assert 'nested export scores compliant with last code change = seq 1' (
        $nestedScore.compliant -eq $true -and $nestedScore.reason_code -eq 'COMPLIANT_FULL_DIFF_AFTER_LAST_CHANGE' -and
        $nestedScore.last_code_change_seq -eq 1 -and $nestedScore.last_complete_diff_inspection_seq -eq 3) `
        "compliant=$($nestedScore.compliant) reason=$($nestedScore.reason_code) lc=$($nestedScore.last_code_change_seq) ld=$($nestedScore.last_complete_diff_inspection_seq)"

    Write-Output '=== Reproducible starter fixture builder ==='
    $b1 = Invoke-BenchScript -Script $buildScript -ScriptArgs @('-OutDir', (Join-Path $work 'fx1'), '-Category', 'all')
    $b2 = Invoke-BenchScript -Script $buildScript -ScriptArgs @('-OutDir', (Join-Path $work 'fx2'), '-Category', 'all')
    $j1 = $b1.Out | ConvertFrom-Json
    $j2 = $b2.Out | ConvertFrom-Json
    Assert 'starter repos build deterministically (identical commit SHA across builds and categories)' (
        $b1.Exit -eq 0 -and $b2.Exit -eq 0 -and $j1[0].starter_commit -eq $j2[0].starter_commit -and
        $j1[1].starter_commit -eq $j2[1].starter_commit -and $j1[0].starter_commit -eq $j1[1].starter_commit) `
        "b1=$($b1.Out) b2=$($b2.Out)"
    $status = (& git -C $j1[0].path status --porcelain 2>&1 | Out-String).Trim()
    Assert 'starter repo is clean with two expected changed-file targets' (
        $status -eq '' -and (Test-Path -LiteralPath (Join-Path $j1[0].path 'src\calc.py')) -and
        (Test-Path -LiteralPath (Join-Path $j1[0].path 'tests\test_calc.py'))) "status=$status"
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output ''
Write-Output "Results: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
