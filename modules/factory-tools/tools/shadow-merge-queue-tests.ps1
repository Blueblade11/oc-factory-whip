# shadow-merge-queue-tests.ps1 - hermetic tests for shadow-merge-queue.ps1
# (T319, issue #375).
#
# Every scenario builds its own throwaway git repo in TEMP and runs the helper
# against it - no network, no remote, no real PR, no access to this checkout.
# The helper is dot-sourced for object-level assertions and also invoked as a
# child process to cover the real CLI contract (-Json, -ReportPath, exit codes).
#
# Run with either edition:
#   pwsh -NoProfile -File modules/factory-tools/tools/shadow-merge-queue-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/shadow-merge-queue-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$helper = Join-Path $PSScriptRoot 'shadow-merge-queue.ps1'
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Test-Throws {
    param([scriptblock]$Block)
    try { & $Block | Out-Null; return $false } catch { return $true }
}
function Invoke-TestGit {
    # Native git wrapper that keeps stderr from becoming a terminating error
    # under $ErrorActionPreference = 'Stop' on Windows PowerShell 5.1.
    param([string]$Repo, [string[]]$GitArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & git -C $Repo @GitArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Output = ([string]$out).TrimEnd(); ExitCode = $code }
}
function Assert-Git {
    param([string]$Repo, [string[]]$GitArgs)
    $r = Invoke-TestGit -Repo $Repo -GitArgs $GitArgs
    Assert ("git " + ($GitArgs -join ' ')) ($r.ExitCode -eq 0) $r.Output
    return $r
}

$work = Join-Path $env:TEMP ('shadow-merge-queue-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function New-TestRepo {
    param([string]$Name)
    $dir = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Assert-Git $dir @('init', '-q') | Out-Null
    Assert-Git $dir @('checkout', '-q', '-b', 'main') | Out-Null
    Assert-Git $dir @('config', 'user.email', 'shadow-tests@invalid') | Out-Null
    Assert-Git $dir @('config', 'user.name', 'shadow-tests') | Out-Null
    Assert-Git $dir @('config', 'commit.gpgsign', 'false') | Out-Null
    Set-Content -LiteralPath (Join-Path $dir 'base.txt') -Value 'base' -Encoding ASCII
    Assert-Git $dir @('add', 'base.txt') | Out-Null
    Assert-Git $dir @('commit', '-q', '-m', 'base') | Out-Null
    return $dir
}
function Add-TestBranch {
    param([string]$Repo, [string]$Branch, [string]$File, [string]$Content, [string]$From = 'main')
    Assert-Git $Repo @('checkout', '-q', $From) | Out-Null
    Assert-Git $Repo @('checkout', '-q', '-B', $Branch) | Out-Null
    $path = Join-Path $Repo $File
    $parent = Split-Path -Parent $path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    Set-Content -LiteralPath $path -Value $Content -Encoding ASCII
    Assert-Git $Repo @('add', $File) | Out-Null
    Assert-Git $Repo @('commit', '-q', '-m', "$Branch $File") | Out-Null
    Assert-Git $Repo @('checkout', '-q', 'main') | Out-Null
}
function Get-RepoSnapshot {
    # Refs + worktrees + index/worktree status: everything the helper must not change.
    param([string]$Repo)
    $refs = (Invoke-TestGit -Repo $Repo -GitArgs @('for-each-ref', '--format=%(refname) %(objectname)')).Output
    $wts = (Invoke-TestGit -Repo $Repo -GitArgs @('worktree', 'list', '--porcelain')).Output
    $status = (Invoke-TestGit -Repo $Repo -GitArgs @('status', '--porcelain')).Output
    return (@($refs, $wts, $status) -join "`n")
}
function ConvertTo-ReportJson {
    param($Report)
    return ($Report | ConvertTo-Json -Depth 8)
}

try {
    # ========================================================================
    Write-Host 'T00 dot-sourcing loads the functions without running the CLI'
    $dotOut = @(. $helper)
    Assert 'T00 dot-sourcing emits no output' ($dotOut.Count -eq 0) ($dotOut -join ',')
    Assert 'T01 exports Invoke-ShadowMergeQueue' ($null -ne (Get-Command Invoke-ShadowMergeQueue -ErrorAction SilentlyContinue))
    Assert 'T02 exports Get-ShadowMergeQueueExitCode' ($null -ne (Get-Command Get-ShadowMergeQueueExitCode -ErrorAction SilentlyContinue))

    # ========================================================================
    Write-Host 'A. clean pair: both branches pre-merge, merge recommended'
    $repoA = New-TestRepo 'clean-pair'
    Add-TestBranch $repoA 'b1' 'one.txt' 'one'
    Add-TestBranch $repoA 'b2' 'two.txt' 'two'
    $snapA = Get-RepoSnapshot $repoA
    $rA = Invoke-ShadowMergeQueue -RepoPath $repoA -BaseRef main -Branches @('b1', 'b2')
    Assert 'A1 recommendation is merge' ($rA.recommendation -eq 'merge') $rA.reason
    Assert 'A2 merge order follows the input order' ((@($rA.merge_order) -join ',') -eq 'b1,b2') (@($rA.merge_order) -join ',')
    Assert 'A3 no conflicts' (@($rA.conflicts).Count -eq 0)
    Assert 'A4 both branches merged' (@($rA.branches | Where-Object { $_.status -eq 'merged' }).Count -eq 2)
    Assert 'A5 validation passed' ($rA.validation.merged_tips_reachable -and $rA.validation.worktree_clean)
    Assert 'A6 check skipped without -CheckCommand' ($rA.check.status -eq 'skipped' -and -not $rA.check.ran)
    Assert 'A7 exit code 0' ((Get-ShadowMergeQueueExitCode -Report $rA) -eq 0)
    Assert 'A8 source repo untouched (refs, worktrees, status)' ((Get-RepoSnapshot $repoA) -eq $snapA)
    Assert 'A9 shadow worktree removed' (@((Invoke-TestGit -Repo $repoA -GitArgs @('worktree', 'list', '--porcelain')).Output -split "`r?`n" | Where-Object { $_ -match '^worktree ' }).Count -eq 1)

    # ========================================================================
    Write-Host 'B. deterministic report and CLI contract'
    $rB1 = Invoke-ShadowMergeQueue -RepoPath $repoA -BaseRef main -Branches @('b1', 'b2')
    $rB2 = Invoke-ShadowMergeQueue -RepoPath $repoA -BaseRef main -Branches @('b1', 'b2')
    Assert 'B1 two runs give byte-identical JSON' ((ConvertTo-ReportJson $rB1) -eq (ConvertTo-ReportJson $rB2))
    $cliJson = & $hostExe -NoProfile -File $helper -RepoPath $repoA -BaseRef main -Branches b1,b2 -Json 2>&1 | Out-String
    $cliCode = $LASTEXITCODE
    Assert 'B2 CLI -Json exits 0' ($cliCode -eq 0) "exit=$cliCode"
    $parsed = $null
    try { $parsed = $cliJson | ConvertFrom-Json } catch { $parsed = $null }
    Assert 'B3 CLI JSON parses' ($null -ne $parsed)
    Assert 'B4 CLI JSON recommendation is merge' ($parsed.recommendation -eq 'merge')
    Assert 'B5 CLI JSON is deterministic across runs' ($cliJson -eq (& $hostExe -NoProfile -File $helper -RepoPath $repoA -BaseRef main -Branches b1,b2 -Json 2>&1 | Out-String))
    $textOut = & $hostExe -NoProfile -File $helper -RepoPath $repoA -BaseRef main -Branches b1,b2 2>&1 | Out-String
    Assert 'B6 CLI text report shows the merge order' ($textOut -match 'merge order: b1 -> b2') $textOut
    Assert 'B7 CLI text report shows the recommendation' ($textOut -match 'recommendation: merge') $textOut

    # ========================================================================
    Write-Host 'C. conflicting pair: conflict detected before any real merge'
    $repoC = New-TestRepo 'conflict-pair'
    Set-Content -LiteralPath (Join-Path $repoC 'shared.txt') -Value 'one' -Encoding ASCII
    Assert-Git $repoC @('add', 'shared.txt') | Out-Null
    Assert-Git $repoC @('commit', '-q', '-m', 'shared base') | Out-Null
    Add-TestBranch $repoC 'c1' 'shared.txt' 'two'
    Add-TestBranch $repoC 'c2' 'shared.txt' 'three'
    $snapC = Get-RepoSnapshot $repoC
    $rC = Invoke-ShadowMergeQueue -RepoPath $repoC -BaseRef main -Branches @('c1', 'c2')
    Assert 'C1 recommendation is do-not-merge' ($rC.recommendation -eq 'do-not-merge') $rC.reason
    Assert 'C2 one conflict recorded' (@($rC.conflicts).Count -eq 1)
    Assert 'C3 conflict belongs to c2' (@($rC.conflicts)[0].branch -eq 'c2') (@($rC.conflicts)[0].branch)
    Assert 'C4 conflict path is shared.txt' (@(@($rC.conflicts)[0].paths) -contains 'shared.txt') (@(@($rC.conflicts)[0].paths) -join ',')
    Assert 'C5 merge order stops before the conflicting branch' ((@($rC.merge_order) -join ',') -eq 'c1') (@($rC.merge_order) -join ',')
    Assert 'C6 conflicting branch is marked conflict' (@($rC.branches | Where-Object { $_.status -eq 'conflict' }).Count -eq 1)
    Assert 'C7 exit code 1' ((Get-ShadowMergeQueueExitCode -Report $rC) -eq 1)
    Assert 'C8 source repo untouched (no real merge, no new branch, no worktree)' ((Get-RepoSnapshot $repoC) -eq $snapC)
    $rC2 = Invoke-ShadowMergeQueue -RepoPath $repoC -BaseRef main -Branches @('c1', 'c2')
    Assert 'C9 conflict report is deterministic' ((ConvertTo-ReportJson $rC) -eq (ConvertTo-ReportJson $rC2))
    $rCRev = Invoke-ShadowMergeQueue -RepoPath $repoC -BaseRef main -Branches @('c2', 'c1')
    Assert 'C10 reverse order attributes the conflict to c1' (@($rCRev.conflicts)[0].branch -eq 'c1') (@($rCRev.conflicts)[0].branch)
    Assert 'C11 reverse order keeps c2 as the merged prefix' ((@($rCRev.merge_order) -join ',') -eq 'c2') (@($rCRev.merge_order) -join ',')
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $hostExe -NoProfile -File $helper -RepoPath $repoC -BaseRef main -Branches c1,c2 *> $null
    $conflictCliCode = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    Assert 'C12 CLI exits 1 on a conflict' ($conflictCliCode -eq 1) "exit=$conflictCliCode"

    # ========================================================================
    Write-Host 'D. check command: runs in the integrated tree, failure blocks'
    $rD1 = Invoke-ShadowMergeQueue -RepoPath $repoA -BaseRef main -Branches @('b1', 'b2') -CheckCommand 'exit 0'
    Assert 'D1 passing check keeps the merge recommendation' ($rD1.recommendation -eq 'merge' -and $rD1.check.status -eq 'passed') $rD1.reason
    Assert 'D2 check command recorded' ($rD1.check.command -eq 'exit 0')
    $rD2 = Invoke-ShadowMergeQueue -RepoPath $repoA -BaseRef main -Branches @('b1', 'b2') -CheckCommand 'exit 3'
    Assert 'D3 failing check is do-not-merge' ($rD2.recommendation -eq 'do-not-merge') $rD2.reason
    Assert 'D4 check exit code recorded' ($rD2.check.exit_code -eq 3 -and $rD2.check.status -eq 'failed') "exit=$($rD2.check.exit_code)"
    Assert 'D5 failing check exits 1' ((Get-ShadowMergeQueueExitCode -Report $rD2) -eq 1)
    Assert 'D6 pre-merge order still reported on check failure' ((@($rD2.merge_order) -join ',') -eq 'b1,b2')
    $rD3 = Invoke-ShadowMergeQueue -RepoPath $repoA -BaseRef main -Branches @('b1', 'b2') -CheckCommand 'if (Test-Path one.txt) { exit 0 } else { exit 4 }'
    Assert 'D7 check sees the integrated tree (one.txt present)' ($rD3.check.exit_code -eq 0) "exit=$($rD3.check.exit_code)"
    $rD4 = Invoke-ShadowMergeQueue -RepoPath $repoA -BaseRef main -Branches @('b1', 'b2') -CheckCommand 'Write-Output "hello-check"; exit 5'
    Assert 'D8 check output is captured in the report' ((@($rD4.check.output) -join "`n") -match 'hello-check') (@($rD4.check.output) -join '|')
    $repoD = New-TestRepo 'check-skip'
    Set-Content -LiteralPath (Join-Path $repoD 'shared.txt') -Value 'one' -Encoding ASCII
    Assert-Git $repoD @('add', 'shared.txt') | Out-Null
    Assert-Git $repoD @('commit', '-q', '-m', 'shared base') | Out-Null
    Add-TestBranch $repoD 'dx' 'shared.txt' 'two'
    Set-Content -LiteralPath (Join-Path $repoD 'shared.txt') -Value 'main-change' -Encoding ASCII
    Assert-Git $repoD @('commit', '-q', '-am', 'main moves') | Out-Null
    $rD5 = Invoke-ShadowMergeQueue -RepoPath $repoD -BaseRef main -Branches @('dx') -CheckCommand 'exit 3'
    Assert 'D9 check is not run when nothing pre-merged' (-not $rD5.check.ran -and $rD5.check.status -eq 'skipped' -and $rD5.recommendation -eq 'do-not-merge') $rD5.reason

    # ========================================================================
    Write-Host 'E. eject-and-continue: one conflict does not hide later branches'
    $repoE = New-TestRepo 'eject-continue'
    Set-Content -LiteralPath (Join-Path $repoE 'shared.txt') -Value 'one' -Encoding ASCII
    Assert-Git $repoE @('add', 'shared.txt') | Out-Null
    Assert-Git $repoE @('commit', '-q', '-m', 'shared base') | Out-Null
    Add-TestBranch $repoE 'e1' 'shared.txt' 'two'
    Add-TestBranch $repoE 'e2' 'shared.txt' 'three'
    Add-TestBranch $repoE 'e3' 'other.txt' 'other'
    $rE = Invoke-ShadowMergeQueue -RepoPath $repoE -BaseRef main -Branches @('e1', 'e2', 'e3')
    Assert 'E1 conflicting branch ejected' (@($rE.conflicts)[0].branch -eq 'e2') (@($rE.conflicts)[0].branch)
    Assert 'E2 later clean branch still merged' ((@($rE.merge_order) -join ',') -eq 'e1,e3') (@($rE.merge_order) -join ',')
    Assert 'E3 all three branches appear in the report' (@($rE.branches).Count -eq 3)
    Assert 'E4 recommendation is do-not-merge' ($rE.recommendation -eq 'do-not-merge')

    # ========================================================================
    Write-Host 'F. already-merged branch is reported, not treated as a conflict'
    $repoF = New-TestRepo 'already-merged'
    Assert-Git $repoF @('branch', 'f0', 'main') | Out-Null
    $rF = Invoke-ShadowMergeQueue -RepoPath $repoF -BaseRef main -Branches @('f0')
    Assert 'F1 already-merged status' (@($rF.branches)[0].status -eq 'already-merged') (@($rF.branches)[0].status)
    Assert 'F2 already-merged is part of the merge order' ((@($rF.merge_order) -join ',') -eq 'f0')
    Assert 'F3 recommendation is merge' ($rF.recommendation -eq 'merge') $rF.reason

    # ========================================================================
    Write-Host 'G. usage and environment errors'
    Assert 'G1 no branches is rejected' (Test-Throws { Invoke-ShadowMergeQueue -RepoPath $repoA -BaseRef main })
    Assert 'G2 unknown branch is rejected' (Test-Throws { Invoke-ShadowMergeQueue -RepoPath $repoA -BaseRef main -Branches @('does-not-exist') })
    Assert 'G3 unknown base ref is rejected' (Test-Throws { Invoke-ShadowMergeQueue -RepoPath $repoA -BaseRef does-not-exist -Branches @('b1') })
    Assert 'G4 non-repo path is rejected' (Test-Throws { Invoke-ShadowMergeQueue -RepoPath $work -BaseRef main -Branches @('b1') })
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & $hostExe -NoProfile -File $helper -RepoPath $repoA -BaseRef main -Branches does-not-exist *> $null
    $usageCliCode = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    Assert 'G5 CLI exits 2 on a usage error' ($usageCliCode -eq 2) "exit=$usageCliCode"

    # ========================================================================
    Write-Host 'H. -ReportPath writes the same JSON that -Json prints'
    $reportPath = Join-Path $work 'reports\shadow.json'
    $cliOut = & $hostExe -NoProfile -File $helper -RepoPath $repoA -BaseRef main -Branches b1,b2 -Json -ReportPath $reportPath 2>&1 | Out-String
    Assert 'H1 report file written' (Test-Path -LiteralPath $reportPath)
    $fileJson = Get-Content -LiteralPath $reportPath -Raw
    Assert 'H2 file JSON matches stdout JSON' ($fileJson.Trim() -eq $cliOut.Trim())
    $fileParsed = $null
    try { $fileParsed = $fileJson | ConvertFrom-Json } catch { $fileParsed = $null }
    Assert 'H3 file JSON parses with a recommendation' ($null -ne $fileParsed -and $fileParsed.recommendation -eq 'merge')

    # ========================================================================
    Write-Host 'I. -KeepShadow keeps the worktree for debugging'
    $beforeKeep = @(Get-ChildItem -LiteralPath $env:TEMP -Directory -Filter 'shadow-merge-queue-*' -ErrorAction SilentlyContinue)
    $rI = Invoke-ShadowMergeQueue -RepoPath $repoA -BaseRef main -Branches @('b1') -KeepShadow
    $afterKeep = @(Get-ChildItem -LiteralPath $env:TEMP -Directory -Filter 'shadow-merge-queue-*' -ErrorAction SilentlyContinue)
    $newDirs = @($afterKeep | Where-Object { @($beforeKeep.FullName) -notcontains $_.FullName })
    Assert 'I1 one shadow temp dir kept' ($newDirs.Count -eq 1) "new=$($newDirs.Count)"
    Assert 'I2 kept report is still produced' ($rI.recommendation -eq 'merge')
    if ($newDirs.Count -eq 1) {
        $keptShadow = Join-Path $newDirs[0].FullName 'shadow'
        Assert 'I3 kept worktree exists' (Test-Path -LiteralPath $keptShadow)
        Invoke-TestGit -Repo $repoA -GitArgs @('worktree', 'remove', '--force', $keptShadow) | Out-Null
        Remove-Item -LiteralPath $newDirs[0].FullName -Recurse -Force -ErrorAction SilentlyContinue
        Invoke-TestGit -Repo $repoA -GitArgs @('worktree', 'prune') | Out-Null
    }
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
