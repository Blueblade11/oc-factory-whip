<#
.SYNOPSIS
    Offline tests for tools/issue-close-sweep.ps1 (T1193, issue #1349).

.DESCRIPTION
    Hermetic: every gh call goes through a local mock .ps1 (same seam contract
    as harness.ps1 Invoke-HarnessGh: a .ps1 "gh" runs via pwsh -File; mock
    state via $env:SWEEP_TEST_GH_STATE). No network, no real gh required.
    Exit 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path $PSScriptRoot 'process-quoting.ps1')

$scriptPath = Join-Path $PSScriptRoot 'issue-close-sweep.ps1'
$script:Pass = 0; $script:Fail = 0
function Assert { param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" }
}

$work = Join-Path $env:TEMP ('issue-close-sweep-tests-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$mockGh = Join-Path $work 'mock-gh.ps1'
@'
param([Parameter(ValueFromRemainingArguments=$true)][string[]]$Args)
$statePath = $env:SWEEP_TEST_GH_STATE
$st = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
if (-not $st.calls) { $st | Add-Member -NotePropertyName calls -NotePropertyValue @() -Force }
$st.calls = @($st.calls) + ,(@($Args) -join ' ')
function Save-State { $st | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $statePath -Encoding UTF8 }
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'list') {
  $open = @($st.issues | Where-Object { [string]$_.state -eq 'open' } | ForEach-Object { @{ number = [int]$_.number; title = [string]$_.title } })
  Save-State
  ($open | ConvertTo-Json -Depth 5 -Compress)
  exit 0
}
if ($Args.Count -ge 2 -and $Args[0] -eq 'issue' -and $Args[1] -eq 'close') {
  $num = [int]$Args[2]
  $issue = @($st.issues | Where-Object { [int]$_.number -eq $num }) | Select-Object -First 1
  if (-not $issue) { Save-State; Write-Error "issue not found: $num"; exit 1 }
  # Optional rate-limit simulation: fail the FIRST close with the gh rate-limit
  # message so the sweep's retry path is exercised (sw allowed: one shot).
  if ($st.rateLimitOnce -and -not $st.rateLimitDone) {
    $st.rateLimitDone = $true; Save-State
    Write-Error 'was submitted too quickly'; exit 1
  }
  $issue.state = 'closed'
  $closeComment = ''
  for ($i = 0; $i -lt $Args.Count; $i++) { if ($Args[$i] -eq '--comment' -and ($i + 1) -lt $Args.Count) { $closeComment = $Args[$i + 1] } }
  if ($closeComment) {
    if (-not $st.comments) { $st | Add-Member -NotePropertyName comments -NotePropertyValue @() -Force }
    $st.comments = @($st.comments) + ,@{ issue = $num; body = $closeComment }
  }
  $newIssues = @()
  foreach ($it in @($st.issues)) { if ([int]$it.number -eq $num) { $newIssues += ,$issue } else { $newIssues += ,$it } }
  $st.issues = $newIssues
  Save-State; Write-Output 'ok'; exit 0
}
Save-State
Write-Error "mock-gh unsupported: $($Args -join ' ')"
exit 1
'@ | Set-Content -LiteralPath $mockGh -Encoding UTF8

function New-SweepFixture {
    # Fresh project dir + board mirror + PROJECT.md tracker + mock state.
    param([string]$Name)
    $proj = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path (Join-Path $proj '.harness') | Out-Null
    @"
# Fixture project

## Issue Tracker

- Repo: TestOrg/sweep-target
- Visibility: public
"@ | Set-Content -LiteralPath (Join-Path $proj '.harness\PROJECT.md') -Encoding UTF8
    $statePath = Join-Path $work "$Name.mock-state.json"
    @{
        issues = @(
            @{ number = 100; state = 'open'; title = 'all-linked-done' }
            @{ number = 101; state = 'open'; title = 'single-not-done' }
            @{ number = 102; state = 'open'; title = 'unlinked' }
            @{ number = 103; state = 'open'; title = 'mixed' }
        )
        comments = @(); calls = @(); rateLimitOnce = $false; rateLimitDone = $false
    } | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $statePath -Encoding UTF8
    return @{ Proj = $proj; State = $statePath }
}

function Set-SweepBoard {
    # Board mirror with: #100 all done (Completed+Verified), #101 single
    # InProgress, #103 mixed (Completed+InProgress), T007 issue-less.
    param([string]$Proj)
    @{
        version = 1; project = 'sweep-fixture'; maxParallel = 4
        tasks = @(
            @{ id = 'T001'; issue = 100; status = 'Completed' }
            @{ id = 'T002'; issue = 100; status = 'Verified' }
            @{ id = 'T003'; issue = 101; status = 'InProgress' }
            @{ id = 'T005'; issue = 103; status = 'Completed' }
            @{ id = 'T006'; issue = 103; status = 'InProgress' }
            @{ id = 'T007'; status = 'Ready' }
        )
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $Proj '.harness\tasks.json') -Encoding UTF8
}

function Invoke-SweepRun {
    # Child-process run (true exit code; stdout+stderr captured to files, same
    # pattern as harness-tests Invoke-HFile).
    param([string]$Proj, [string[]]$SweepArgs = @(), [string]$GhExe = $mockGh)
    $n = [Guid]::NewGuid().ToString('N').Substring(0, 6)
    $outF = Join-Path $work "sweep-$n.out"
    $errF = Join-Path $work "sweep-$n.err"
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $scriptPath,
             '-Project', $Proj, '-GhExe', $GhExe, '-MinCallGapSec', '0') + $SweepArgs
    $proc = Start-QuotedProcess -FilePath (Get-Process -Id $PID).Path -ArgumentList $all -NoNewWindow -PassThru -Wait -RedirectStandardOutput $outF -RedirectStandardError $errF
    [pscustomobject]@{
        Exit = $proc.ExitCode
        Out  = $(if (Test-Path $outF) { Get-Content $outF -Raw } else { '' })
        Err  = $(if (Test-Path $errF) { Get-Content $errF -Raw } else { '' })
    }
}

function Get-SweepMockState { param([string]$Path) Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json }
function Get-SweepCloseCalls { param([object]$St, [int]$Num) @($St.calls | ForEach-Object { [string]$_ } | Where-Object { $_ -like "issue close $Num *" }) }
function Get-SweepIssueState { param([object]$St, [int]$Num) ([string](@($St.issues | Where-Object { [int]$_.number -eq $Num }) | Select-Object -First 1).state) }

try {
    # ---- S1: close only when EVERY linked task is terminal-done; skips reported
    $fx1 = New-SweepFixture 'proj1'
    Set-SweepBoard $fx1.Proj
    $env:SWEEP_TEST_GH_STATE = $fx1.State
    $r1 = Invoke-SweepRun -Proj $fx1.Proj
    $st1 = Get-SweepMockState $fx1.State
    Assert 'S1a exit 0 on clean sweep' ($r1.Exit -eq 0) "exit=$($r1.Exit) err=$($r1.Err)"
    Assert 'S1b issue #100 (all linked tasks done) closed' ((Get-SweepIssueState $st1 100) -eq 'closed' -and (Get-SweepCloseCalls $st1 100).Count -eq 1) "state=$(Get-SweepIssueState $st1 100) calls=$((Get-SweepCloseCalls $st1 100).Count)"
    Assert 'S1c issue #101 (single not-done task) NOT closed, skipped' ((Get-SweepIssueState $st1 101) -eq 'open' -and (Get-SweepCloseCalls $st1 101).Count -eq 0 -and $r1.Out -match 'SKIP\s+#101\s+not-done') "state=$(Get-SweepIssueState $st1 101) out=$($r1.Out)"
    Assert 'S1d issue #102 (unlinked) NOT closed, skipped unlinked' ((Get-SweepIssueState $st1 102) -eq 'open' -and (Get-SweepCloseCalls $st1 102).Count -eq 0 -and $r1.Out -match 'SKIP\s+#102\s+unlinked') "state=$(Get-SweepIssueState $st1 102) out=$($r1.Out)"
    Assert 'S1e issue #103 (mixed statuses) NOT closed, skipped mixed-status' ((Get-SweepIssueState $st1 103) -eq 'open' -and (Get-SweepCloseCalls $st1 103).Count -eq 0 -and $r1.Out -match 'SKIP\s+#103\s+mixed-status') "state=$(Get-SweepIssueState $st1 103) out=$($r1.Out)"
    Assert 'S1f summary closed=1 skipped=3 errors=0' ($r1.Out -match 'closed=1 skipped=3 errors=0') "out=$($r1.Out)"
    Assert 'S1g close comment cites the sweep + linked tasks' ((@(Get-SweepMockState $fx1.State).comments | Where-Object { [int]$_.issue -eq 100 -and [string]$_.body -like '*harness-sweep:100*' -and [string]$_.body -like '*T001=Completed*' }).Count -ge 1) "comments=$(@(Get-SweepMockState $fx1.State).comments.Count)"

    # ---- S2: dry-run reports WOULD CLOSE without calling gh issue close
    $fx2 = New-SweepFixture 'proj2'
    Set-SweepBoard $fx2.Proj
    $env:SWEEP_TEST_GH_STATE = $fx2.State
    $r2 = Invoke-SweepRun -Proj $fx2.Proj -SweepArgs @('-DryRun')
    $st2 = Get-SweepMockState $fx2.State
    Assert 'S2a dry-run exit 0' ($r2.Exit -eq 0) "exit=$($r2.Exit) err=$($r2.Err)"
    Assert 'S2b dry-run closes nothing' ((Get-SweepIssueState $st2 100) -eq 'open' -and (Get-SweepCloseCalls $st2 100).Count -eq 0) "state=$(Get-SweepIssueState $st2 100)"
    Assert 'S2c dry-run reports WOULD CLOSE for #100' ($r2.Out -match 'WOULD CLOSE\s+#100') "out=$($r2.Out)"
    Assert 'S2d dry-run summary closed=1 (would-close)' ($r2.Out -match 'closed=1 skipped=3 errors=0') "out=$($r2.Out)"

    # ---- S3: idempotent second run closes 0 and exits 0 (#100 already closed)
    $env:SWEEP_TEST_GH_STATE = $fx1.State
    $r3 = Invoke-SweepRun -Proj $fx1.Proj
    $st3 = Get-SweepMockState $fx1.State
    Assert 'S3a second run exit 0' ($r3.Exit -eq 0) "exit=$($r3.Exit) err=$($r3.Err)"
    Assert 'S3b second run closes nothing new' ((Get-SweepCloseCalls $st3 100).Count -eq 1 -and $r3.Out -match 'closed=0 skipped=3 errors=0') "closeCalls100=$((Get-SweepCloseCalls $st3 100).Count) out=$($r3.Out)"

    # ---- S4: rate-limit retry - first close fails 'submitted too quickly',
    #          retry succeeds; issue ends closed, exit 0.
    $env:SWEEP_TEST_GH_STATE = $fx2.State
    $st4pre = Get-SweepMockState $fx2.State
    $st4pre.rateLimitOnce = $true; $st4pre.rateLimitDone = $false
    $st4pre | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $fx2.State -Encoding UTF8
    $r4 = Invoke-SweepRun -Proj $fx2.Proj
    $st4 = Get-SweepMockState $fx2.State
    Assert 'S4a rate-limited close retried and succeeded' ($r4.Exit -eq 0 -and (Get-SweepIssueState $st4 100) -eq 'closed' -and (Get-SweepCloseCalls $st4 100).Count -ge 2) "exit=$($r4.Exit) state=$(Get-SweepIssueState $st4 100) calls=$((Get-SweepCloseCalls $st4 100).Count) err=$($r4.Err)"

    # ---- S5: gh missing is a clean unexpected-failure exit 1 (no crash)
    $fx5 = New-SweepFixture 'proj5'
    Set-SweepBoard $fx5.Proj
    $env:SWEEP_TEST_GH_STATE = $fx5.State
    $r5 = Invoke-SweepRun -Proj $fx5.Proj -GhExe 'nonexistent-gh-t1193-probe'
    $st5 = Get-SweepMockState $fx5.State
    $combined5 = "$($r5.Out) $($r5.Err)"
    Assert 'S5a missing gh exits 1 with actionable message' ($r5.Exit -eq 1 -and $combined5 -match 'gh (issue list failed|executable not available)') "exit=$($r5.Exit) combined=$combined5"
    Assert 'S5b missing gh leaves board/issues untouched' ((Get-SweepIssueState $st5 100) -eq 'open' -and (Get-SweepCloseCalls $st5 100).Count -eq 0) "state=$(Get-SweepIssueState $st5 100)"

    # ---- S6: -Json mode emits parseable verdict
    $fx6 = New-SweepFixture 'proj6'
    Set-SweepBoard $fx6.Proj
    $env:SWEEP_TEST_GH_STATE = $fx6.State
    $r6 = Invoke-SweepRun -Proj $fx6.Proj -SweepArgs @('-Json')
    $json6 = $null
    try { $json6 = $r6.Out | ConvertFrom-Json } catch { }
    Assert 'S6a -Json exit 0 and parses' ($r6.Exit -eq 0 -and ($null -ne $json6)) "exit=$($r6.Exit) out=$($r6.Out)"
    Assert 'S6b -Json reports ok/closed/skipped deterministically' ($null -ne $json6 -and $json6.ok -eq $true -and @($json6.closed | Where-Object { [int]$_.issue -eq 100 }).Count -eq 1 -and @($json6.skipped).Count -eq 3 -and @($json6.errors).Count -eq 0) "json=$($r6.Out)"

    # ---- S7: missing board mirror -> clean exit 1
    $fx7 = New-SweepFixture 'proj7'   # no tasks.json written
    $env:SWEEP_TEST_GH_STATE = $fx7.State
    $r7 = Invoke-SweepRun -Proj $fx7.Proj
    $combined7 = "$($r7.Out) $($r7.Err)"
    Assert 'S7a missing board exits 1 naming the mirror path' ($r7.Exit -eq 1 -and $combined7 -match 'board mirror not found') "exit=$($r7.Exit) combined=$combined7"

    # ---- S8: no tracker repo resolvable -> clean exit 1
    $fx8 = New-SweepFixture 'proj8'
    Set-SweepBoard $fx8.Proj
    Remove-Item -LiteralPath (Join-Path $fx8.Proj '.harness\PROJECT.md') -Force
    $env:SWEEP_TEST_GH_STATE = $fx8.State
    $r8 = Invoke-SweepRun -Proj $fx8.Proj
    $combined8 = "$($r8.Out) $($r8.Err)"
    Assert 'S8a missing tracker repo exits 1 with -Repo hint' ($r8.Exit -eq 1 -and $combined8 -match 'no issue tracker repo resolved') "exit=$($r8.Exit) combined=$combined8"
}
finally {
    Remove-Item Env:\SWEEP_TEST_GH_STATE -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "PASS=$($script:Pass) FAIL=$($script:Fail)"
if ($script:Fail -gt 0) { exit 1 } else { exit 0 }
