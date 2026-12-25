# merge-proof-tests.ps1 - hermetic tests for merge-proof.ps1 (T494, issue #625).
#
# Stubs gh (via temp PATH shim) and uses real local git repos for ancestry checks.
# No network, no live repo mutation, no GitHub writes.
#
# Run with either edition:
#   pwsh -NoProfile -File modules/factory-tools/tools/merge-proof-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/merge-proof-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$module = Join-Path $PSScriptRoot 'merge-proof.ps1'
. $module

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

$work = Join-Path $env:TEMP ('merge-proof-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Invoke-TestGit {
    param([string]$Repo, [string[]]$GitArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & git -C $Repo @GitArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Output = ([string]$out).TrimEnd(); ExitCode = $code }
}
function Assert-Git {
    param([string]$Repo, [string[]]$GitArgs)
    $r = Invoke-TestGit -Repo $Repo -GitArgs $GitArgs
    Assert ("git " + ($GitArgs -join ' ')) ($r.ExitCode -eq 0) $r.Output
    return $r
}

function New-TestRepo {
    param([string]$Name)
    $dir = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Assert-Git $dir @('init', '-q') | Out-Null
    Assert-Git $dir @('config', 'user.email', 'merge-proof-tests@invalid') | Out-Null
    Assert-Git $dir @('config', 'user.name', 'merge-proof-tests') | Out-Null
    Assert-Git $dir @('config', 'commit.gpgsign', 'false') | Out-Null
    Set-Content -LiteralPath (Join-Path $dir 'base.txt') -Value 'base' -Encoding ASCII
    Assert-Git $dir @('add', 'base.txt') | Out-Null
    Assert-Git $dir @('commit', '-q', '-m', 'base') | Out-Null
    Assert-Git $dir @('branch', '-M', 'main') | Out-Null
    # create a local "origin/main" ref to simulate the base ref
    Assert-Git $dir @('update-ref', 'refs/remotes/origin/main', 'HEAD') | Out-Null
    return $dir
}

function Add-MergedCommit {
    param([string]$Repo)
    Set-Content -LiteralPath (Join-Path $Repo 'merged.txt') -Value ('merged-' + [guid]::NewGuid().ToString('N')) -Encoding ASCII
    Assert-Git $Repo @('add', 'merged.txt') | Out-Null
    Assert-Git $Repo @('commit', '-q', '-m', 'merged') | Out-Null
    $sha = (Invoke-TestGit -Repo $Repo -GitArgs @('rev-parse', 'HEAD')).Output.Trim()
    # move origin/main forward to simulate merged-on-base
    Assert-Git $Repo @('update-ref', 'refs/remotes/origin/main', $sha) | Out-Null
    return $sha
}

function New-GhStub {
    param([string]$Name, [string[]]$Responses, [int[]]$ExitCodes)
    $dir = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    # Write response files
    for ($i = 0; $i -lt $Responses.Count; $i++) {
        Set-Content -LiteralPath (Join-Path $dir "resp_$i.txt") -Value $Responses[$i] -Encoding UTF8
        $ec = if ($i -lt $ExitCodes.Count) { $ExitCodes[$i] } else { 0 }
        Set-Content -LiteralPath (Join-Path $dir "exit_$i.txt") -Value "$ec" -Encoding ASCII
    }
    Set-Content -LiteralPath (Join-Path $dir 'count.txt') -Value '0' -Encoding ASCII
    # PowerShell stub script (the real logic)
    $stubPs1 = @'
param([Parameter(ValueFromRemainingArguments=$true)][string[]]$ArgsIn)
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$countFile = Join-Path $dir 'count.txt'
$count = [int](Get-Content -LiteralPath $countFile -Raw).Trim()
Set-Content -LiteralPath $countFile -Value ([string]($count + 1)) -Encoding ASCII
$logFile = Join-Path $dir 'calls.log'
Add-Content -LiteralPath $logFile -Value (($ArgsIn -join ' ')) -Encoding UTF8
$respFile = Join-Path $dir ("resp_$count.txt")
$exitFile = Join-Path $dir ("exit_$count.txt")
if (Test-Path -LiteralPath $respFile) { Get-Content -LiteralPath $respFile -Raw | Write-Output }
$ec = 0
if (Test-Path -LiteralPath $exitFile) { $ec = [int](Get-Content -LiteralPath $exitFile -Raw).Trim() }
exit $ec
'@
    Set-Content -LiteralPath (Join-Path $dir 'gh_stub.ps1') -Value $stubPs1 -Encoding UTF8
    # gh.cmd wrapper - use the currently running PowerShell host
    $hostExe = (Get-Process -Id $PID).Path
    $cmd = "@echo off`r`n`"$hostExe`" -NoProfile -ExecutionPolicy Bypass -File `"%~dp0gh_stub.ps1`" %*`r`nexit /b %errorlevel%`r`n"
    Set-Content -LiteralPath (Join-Path $dir 'gh.cmd') -Value $cmd -Encoding ASCII
    # also a plain 'gh' for environments that resolve without .cmd
    $sh = "#!/bin/sh`n" + '"' + $hostExe + '" -NoProfile -ExecutionPolicy Bypass -File "$(dirname "$0")/gh_stub.ps1" "$@"' + "`n"
    Set-Content -LiteralPath (Join-Path $dir 'gh') -Value $sh -Encoding ASCII
    return $dir
}

function With-GhStub {
    param([string]$StubDir, [scriptblock]$Block)
    $oldPath = $env:PATH
    $env:PATH = "$StubDir;$oldPath"
    try { & $Block }
    finally { $env:PATH = $oldPath }
}

function Write-TestJournalEvent {
    <# Faithful fixture for Write-Journal (harness.ps1): {at, cmd, task, detail}. #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$At,
        [Parameter(Mandatory)][string]$Cmd,
        [Parameter(Mandatory)][string]$Task,
        [AllowEmptyString()][string]$Detail = ''
    )
    $entry = [ordered]@{ at = $At; cmd = $Cmd; task = $Task; detail = $Detail }
    Add-Content -LiteralPath $Path -Value ($entry | ConvertTo-Json -Compress -Depth 5) -Encoding UTF8
}

Write-Host "merge-proof-tests.ps1 (T494 / issue #625)"

# --- Case 1: happy path (merged=true + sha + PR view confirms + SHA on base) ---
Write-Host "[case] happy path"
$repo1 = New-TestRepo 'happy'
$sha1 = Add-MergedCommit $repo1
$prView1 = (@{ state = 'MERGED'; mergedAt = '2026-12-24T00:00:00Z'; mergeCommit = @{ oid = $sha1 } } | ConvertTo-Json -Compress)
$mergeResp1 = (@{ sha = $sha1; merged = $true; message = 'Pull Request successfully merged' } | ConvertTo-Json -Compress)
$stub1 = New-GhStub -Name 'stub_happy' -Responses @($mergeResp1, $prView1) -ExitCodes @(0, 0)
$r1 = $null
$threw1 = $false
$out1 = @()
try {
    $out1 = With-GhStub -StubDir $stub1 -Block {
        Invoke-VerifiedMerge -Repo 'Blueblade11/oc-factory-whip' -Pr 610 -Method squash -Base main -BaseRef 'origin/main' -RepoPath $repo1
    }
} catch { $threw1 = $true; $out1 = @($_.Exception.Message) }
Assert 'happy path does not throw' (-not $threw1) ($out1 -join "`n")
$out1Text = ($out1 | ForEach-Object { "$_" }) -join "`n"
Assert 'happy path prints SHA' ($out1Text -match [regex]::Escape($sha1)) $out1Text
Assert 'happy path prints MERGE_PROOF PASS' ($out1Text -match 'MERGE_PROOF PASS') $out1Text
# result object is returned (last object may be the proof object; SHA is also printed)
$proofObj1 = @($out1 | Where-Object { $_ -is [psobject] -and $_.PSObject.Properties['ok'] }) | Select-Object -Last 1
Assert 'happy path returns proof object ok=true' ($null -ne $proofObj1 -and $proofObj1.ok -eq $true) ("obj=$proofObj1")

# --- Case 2: 405-but-merged case (API exit non-zero, must NOT stamp) ---
Write-Host "[case] 405 merge API failure refused"
$repo2 = New-TestRepo 'case405'
$sha2 = Add-MergedCommit $repo2
# Even if someone claimed merged, the API call itself failed with 405.
$err405 = '{"message":"Required status check \"selftest\" is expected.","documentation_url":"https://docs.github.com/rest"}'
$stub2 = New-GhStub -Name 'stub_405' -Responses @($err405) -ExitCodes @(1)
$threw2 = $false
$msg2 = ''
try {
    With-GhStub -StubDir $stub2 -Block {
        Invoke-VerifiedMerge -Repo 'Blueblade11/oc-factory-whip' -Pr 610 -Method squash -RepoPath $repo2
    } | Out-Null
} catch { $threw2 = $true; $msg2 = $_.Exception.Message }
Assert '405 case throws (fail closed)' $threw2 $msg2
Assert '405 case mentions failure' ($msg2 -match 'merge API call failed|FAIL') $msg2
# no pr view call should have happened (only 1 call)
$callLog2 = Join-Path $stub2 'calls.log'
$calls2 = @(Get-Content -LiteralPath $callLog2)
Assert '405 case made only 1 gh call (no stamp/pr-view after failure)' ($calls2.Count -eq 1) ("calls=$($calls2.Count)")

# --- Case 3: 502 transient case (API exit non-zero) ---
Write-Host "[case] 502 transient refused"
$repo3 = New-TestRepo 'case502'
$err502 = '{"message":"Server Error","status":"502"}'
$stub3 = New-GhStub -Name 'stub_502' -Responses @($err502) -ExitCodes @(1)
$threw3 = $false
$msg3 = ''
try {
    With-GhStub -StubDir $stub3 -Block {
        Invoke-VerifiedMerge -Repo 'Blueblade11/oc-factory-whip' -Pr 99 -Method squash -RepoPath $repo3
    } | Out-Null
} catch { $threw3 = $true; $msg3 = $_.Exception.Message }
Assert '502 case throws (fail closed)' $threw3 $msg3
Assert '502 case mentions failure' ($msg3 -match 'merge API call failed|FAIL') $msg3

# --- Case 4: missing SHA case (merged=true but sha empty) ---
Write-Host "[case] missing sha refused"
$repo4 = New-TestRepo 'missingsha'
$mergeResp4 = (@{ merged = $true; sha = ''; message = 'ok' } | ConvertTo-Json -Compress)
$stub4 = New-GhStub -Name 'stub_nosha' -Responses @($mergeResp4) -ExitCodes @(0)
$threw4 = $false
$msg4 = ''
try {
    With-GhStub -StubDir $stub4 -Block {
        Invoke-VerifiedMerge -Repo 'Blueblade11/oc-factory-whip' -Pr 77 -Method squash -RepoPath $repo4
    } | Out-Null
} catch { $threw4 = $true; $msg4 = $_.Exception.Message }
Assert 'missing-sha case throws' $threw4 $msg4
Assert 'missing-sha case reason' ($msg4 -match 'missing sha|merge-response-missing-sha|FAIL') $msg4
$calls4 = @(Get-Content -LiteralPath (Join-Path $stub4 'calls.log'))
Assert 'missing-sha case made only 1 gh call (no PR view after bad response)' ($calls4.Count -eq 1) ("calls=$($calls4.Count)")

# --- Case 5: merged=false refused ---
Write-Host "[case] merged=false refused"
$repo5 = New-TestRepo 'mergedfalse'
$mergeResp5 = (@{ merged = $false; sha = 'abc123'; message = 'not merged' } | ConvertTo-Json -Compress)
$stub5 = New-GhStub -Name 'stub_false' -Responses @($mergeResp5) -ExitCodes @(0)
$threw5 = $false
$msg5 = ''
try {
    With-GhStub -StubDir $stub5 -Block {
        Invoke-VerifiedMerge -Repo 'Blueblade11/oc-factory-whip' -Pr 55 -Method squash -RepoPath $repo5
    } | Out-Null
} catch { $threw5 = $true; $msg5 = $_.Exception.Message }
Assert 'merged=false throws' $threw5 $msg5
Assert 'merged=false reason' ($msg5 -match 'merged!=true|merge-response-not-merged|FAIL') $msg5

# --- Case 6: wrong SHA refused (PR view mismatch) ---
Write-Host "[case] wrong SHA refused"
$repo6 = New-TestRepo 'wrongsha'
$sha6 = Add-MergedCommit $repo6
$wrong6 = 'deadbeefdeadbeefdeadbeefdeadbeefdeadbeef'
$mergeResp6 = (@{ merged = $true; sha = $sha6; message = 'ok' } | ConvertTo-Json -Compress)
$prView6 = (@{ state = 'MERGED'; mergedAt = '2026-12-24T00:00:00Z'; mergeCommit = @{ oid = $wrong6 } } | ConvertTo-Json -Compress)
$stub6 = New-GhStub -Name 'stub_wrongsha' -Responses @($mergeResp6, $prView6) -ExitCodes @(0, 0)
$threw6 = $false
$msg6 = ''
try {
    With-GhStub -StubDir $stub6 -Block {
        Invoke-VerifiedMerge -Repo 'Blueblade11/oc-factory-whip' -Pr 66 -Method squash -BaseRef 'origin/main' -RepoPath $repo6
    } | Out-Null
} catch { $threw6 = $true; $msg6 = $_.Exception.Message }
Assert 'wrong SHA throws' $threw6 $msg6
Assert 'wrong SHA reason' ($msg6 -match 'sha.*mismatch|pr-merge-sha-mismatch|FAIL') $msg6

# --- Case 7: Assert-MergeProof direct - missing SHA ---
Write-Host "[case] Assert-MergeProof missing sha"
$threw7 = $false
$msg7 = ''
try { Assert-MergeProof -Repo 'Blueblade11/oc-factory-whip' -Pr 1 -Sha '' -RepoPath $repo1 | Out-Null } catch { $threw7 = $true; $msg7 = $_.Exception.Message }
Assert 'Assert-MergeProof rejects empty sha' $threw7 $msg7

# --- Case 8: Assert-MergeProof direct - happy path with merge response ---
Write-Host "[case] Assert-MergeProof happy with merge response"
$repo8 = New-TestRepo 'assertok'
$sha8 = Add-MergedCommit $repo8
$prView8 = (@{ state = 'MERGED'; mergedAt = '2026-12-24T00:00:00Z'; mergeCommit = @{ oid = $sha8 } } | ConvertTo-Json -Compress)
$stub8 = New-GhStub -Name 'stub_assertok' -Responses @($prView8) -ExitCodes @(0)
$mergeResp8 = @{ merged = $true; sha = $sha8 }
$res8 = $null
$threw8 = $false
try {
    $res8 = With-GhStub -StubDir $stub8 -Block {
        Assert-MergeProof -Repo 'Blueblade11/oc-factory-whip' -Pr 88 -Sha $sha8 -BaseRef 'origin/main' -MergeResponse $mergeResp8 -RepoPath $repo8
    }
} catch { $threw8 = $true }
Assert 'Assert-MergeProof happy does not throw' (-not $threw8) ''
$res8Obj = @($res8 | Where-Object { $_ -is [psobject] -and $_.PSObject.Properties['ok'] }) | Select-Object -Last 1
Assert 'Assert-MergeProof happy returns ok=true' ($null -ne $res8Obj -and $res8Obj.ok -eq $true) ("res=$res8Obj")

# --- Case 9: admission output parsing - truncated/missing marker (prompt case) ---
Write-Host "[case] truncated admission output refused"
$threw9 = $false
$msg9 = ''
try {
    # Truncated output: cuts off before verdict marker is explicit
    $truncated = "merge-admission ACCE"
    Test-AdmissionProof -AdmissionOutput $truncated | Out-Null
} catch { $threw9 = $true; $msg9 = $_.Exception.Message }
Assert 'truncated admission output throws' $threw9 $msg9
Assert 'truncated admission reason' ($msg9 -match 'unparseable|truncated|FAIL') $msg9

# --- Case 10: admission output parsing - ACCEPT accepted ---
Write-Host "[case] admission output ACCEPT accepted"
$r10 = Test-AdmissionProof -AdmissionOutput "merge-admission ACCEPT: task=T456 ref=worktree-impl-a record=.harness/evidence/admission/T456-worktree-impl-a/record.json (files=2, flags=0)"
$r10Obj = @($r10 | Where-Object { $_ -is [psobject] -and $_.PSObject.Properties['ok'] }) | Select-Object -Last 1
Assert 'admission output ACCEPT ok=true' ($null -ne $r10Obj -and $r10Obj.ok -eq $true) ("r=$r10Obj")
Assert 'admission output verdict ACCEPT' ($r10Obj.verdict -eq 'ACCEPT') ("v=$($r10Obj.verdict)")

# --- Case 11: admission output parsing - REJECT refused ---
Write-Host "[case] admission output REJECT refused"
$threw11 = $false
$msg11 = ''
try {
    Test-AdmissionProof -AdmissionOutput "merge-admission REJECTED for task 'T463' ref 'x' (record: .harness/evidence/admission/T463-x/record.json): coverage:missing-tests. Resolve the reasons and re-run." | Out-Null
} catch { $threw11 = $true; $msg11 = $_.Exception.Message }
Assert 'admission REJECT throws' $threw11 $msg11
Assert 'admission REJECT reason' ($msg11 -match 'REJECT|FAIL') $msg11

# --- Case 12: admission record mode - missing record refused ---
Write-Host "[case] admission record missing refused"
$proj12 = Join-Path $work 'proj12'
New-Item -ItemType Directory -Force -Path (Join-Path $proj12 '.harness\evidence\admission') | Out-Null
$threw12 = $false
$msg12 = ''
try { Test-AdmissionProof -Project $proj12 -Id 'T999' -Ref 'nope' | Out-Null } catch { $threw12 = $true; $msg12 = $_.Exception.Message }
Assert 'missing admission record throws' $threw12 $msg12
Assert 'missing admission reason' ($msg12 -match 'missing|not-accepted|FAIL') $msg12

# --- Case 13: admission record mode - REJECT record refused ---
Write-Host "[case] admission record REJECT refused"
$proj13 = Join-Path $work 'proj13'
$admDir13 = Join-Path $proj13 '.harness\evidence\admission\T463-x'
New-Item -ItemType Directory -Force -Path $admDir13 | Out-Null
(@{ verdict='REJECT'; task='T463'; ref='x'; reasons=@('coverage:missing-tests'); generatedAt='2026-12-24T00:00:00Z' } | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath (Join-Path $admDir13 'record.json') -Encoding UTF8
$threw13 = $false
$msg13 = ''
try { Test-AdmissionProof -Project $proj13 -Id 'T463' -Ref 'x' | Out-Null } catch { $threw13 = $true; $msg13 = $_.Exception.Message }
Assert 'REJECT record throws' $threw13 $msg13

# --- Case 14: admission record mode - ACCEPT accepted ---
Write-Host "[case] admission record ACCEPT accepted"
$proj14 = Join-Path $work 'proj14'
$admDir14 = Join-Path $proj14 '.harness\evidence\admission\T456-worktree-impl-a'
New-Item -ItemType Directory -Force -Path $admDir14 | Out-Null
(@{ verdict='ACCEPT'; task='T456'; ref='worktree-impl-a'; reasons=@(); generatedAt='2026-12-24T01:00:00Z' } | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath (Join-Path $admDir14 'record.json') -Encoding UTF8
$r14 = Test-AdmissionProof -Project $proj14 -Id 'T456' -Ref 'worktree-impl-a'
$r14Obj = @($r14 | Where-Object { $_ -is [psobject] -and $_.PSObject.Properties['ok'] }) | Select-Object -Last 1
Assert 'ACCEPT record ok=true' ($null -ne $r14Obj -and $r14Obj.ok -eq $true) ("r=$r14Obj")

# --- Case 15: REAL journal schema - merge event before ACCEPT flagged (T494/#625) ---
Write-Host "[case] real-schema merge event before ACCEPT flagged"
$proj15 = Join-Path $work 'proj15'
$admDir15 = Join-Path $proj15 '.harness\evidence\admission\T456-ref1'
New-Item -ItemType Directory -Force -Path $admDir15 | Out-Null
(@{ verdict='ACCEPT'; task='T456'; ref='ref1'; reasons=@(); generatedAt='2026-12-24T02:00:00Z' } | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath (Join-Path $admDir15 'record.json') -Encoding UTF8
$journal15 = Join-Path $proj15 '.harness\journal.jsonl'
$sha15 = '218de04e6193e1730c4eacb25a2cf2a29520e87d'
# Exact Write-Journal shape; merge stamp at 01:00Z precedes ACCEPT at 02:00Z
Write-TestJournalEvent -Path $journal15 -At '2026-12-24T01:00:00.0000000Z' -Cmd 'event' -Task 'T456' -Detail "type=merge detail=PR #610 squash-merged at $sha15 (2026-12-24). CI all SUCCESS."
$r15 = @(Test-AdmissionProof -Project $proj15 -Id 'T456' -Ref 'ref1' -NoThrow | Where-Object { $_ -is [psobject] -and $_.PSObject.Properties['ok'] }) | Select-Object -Last 1
Assert 'real-schema timestamp-order violation fails' ($null -ne $r15 -and $r15.ok -eq $false) ("r=$r15")
Assert 'real-schema timestamp-order reason' (($r15.reasons -join ';') -match 'merge-event-precedes-accept') ($r15.reasons -join ';')
Assert 'real-schema merge SHA extracted from detail' (($r15.evidence -join ';') -match [regex]::Escape($sha15)) ($r15.evidence -join ';')
$threw15 = $false
$msg15 = ''
try { Test-AdmissionProof -Project $proj15 -Id 'T456' -Ref 'ref1' | Out-Null } catch { $threw15 = $true; $msg15 = $_.Exception.Message }
Assert 'real-schema timestamp-order violation throws' $threw15 $msg15

# --- Case 16: REAL journal schema - merge/admission after ACCEPT ok, merge-admission not misread ---
Write-Host "[case] real-schema merge after ACCEPT ok"
$proj16 = Join-Path $work 'proj16'
$admDir16 = Join-Path $proj16 '.harness\evidence\admission\T456-ref2'
New-Item -ItemType Directory -Force -Path $admDir16 | Out-Null
(@{ verdict='ACCEPT'; task='T456'; ref='ref2'; reasons=@(); generatedAt='2026-12-24T01:00:00Z' } | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath (Join-Path $admDir16 'record.json') -Encoding UTF8
$journal16 = Join-Path $proj16 '.harness\journal.jsonl'
# merge-admission verdict=ACCEPT event before the ACCEPT record is NOT a merge stamp
Write-TestJournalEvent -Path $journal16 -At '2026-12-24T00:55:00.0000000Z' -Cmd 'event' -Task 'T456' -Detail 'type=merge-admission verdict=ACCEPT ref=ref2 record=.harness\evidence\admission\T456-ref2\record.json overlaps=0 flags=0'
Write-TestJournalEvent -Path $journal16 -At '2026-12-24T02:00:00.0000000Z' -Cmd 'event' -Task 'T456' -Detail "type=merge detail=PR #610 merged 218de04e6193e1730c4eacb25a2cf2a29520e87d; CI all SUCCESS."
$r16 = Test-AdmissionProof -Project $proj16 -Id 'T456' -Ref 'ref2'
$r16Obj = @($r16 | Where-Object { $_ -is [psobject] -and $_.PSObject.Properties['ok'] }) | Select-Object -Last 1
Assert 'real-schema merge after ACCEPT ok' ($null -ne $r16Obj -and $r16Obj.ok -eq $true) ("r=$r16Obj")

# --- Case 17: 405-but-merged incident shape (HTTP 405 body, exit 1) - no false stamp ---
Write-Host "[case] 405 incident shape (T456/#610)"
$repo17 = New-TestRepo 'case405b'
$err405b = 'gh: Required status check "selftest" is expected. (HTTP 405)'
$stub17 = New-GhStub -Name 'stub_405b' -Responses @($err405b) -ExitCodes @(1)
$threw17 = $false
$msg17 = ''
try {
    With-GhStub -StubDir $stub17 -Block {
        Invoke-VerifiedMerge -Repo 'Blueblade11/oc-factory-whip' -Pr 610 -Method squash -RepoPath $repo17
    } | Out-Null
} catch { $threw17 = $true; $msg17 = $_.Exception.Message }
Assert '405 incident shape throws' $threw17 $msg17
$calls17 = @(Get-Content -LiteralPath (Join-Path $stub17 'calls.log'))
Assert '405 incident shape no follow-up calls' ($calls17.Count -eq 1) ("calls=$($calls17.Count)")

# --- Case 18: real journal complete/merge cmd stamps and fail-closed missing at ---
Write-Host "[case] real-schema complete/merge cmd stamps before ACCEPT"
$sha18 = '95219558e10c1b054a925c849b0b93a9738b9c4b'
foreach ($cmd18 in @('complete', 'merge')) {
    $proj18 = Join-Path $work ("proj18-$cmd18")
    $admDir18 = Join-Path $proj18 '.harness\evidence\admission\T457-ref1'
    New-Item -ItemType Directory -Force -Path $admDir18 | Out-Null
    (@{ verdict='ACCEPT'; task='T457'; ref='ref1'; reasons=@(); generatedAt='2026-12-24T02:00:00Z' } | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath (Join-Path $admDir18 'record.json') -Encoding UTF8
    $journal18 = Join-Path $proj18 '.harness\journal.jsonl'
    Write-TestJournalEvent -Path $journal18 -At '2026-12-24T01:00:00.0000000Z' -Cmd $cmd18 -Task 'T457' -Detail "deliverables=[] sha=$sha18"
    $r18 = @(Test-AdmissionProof -Project $proj18 -Id 'T457' -Ref 'ref1' -NoThrow | Where-Object { $_ -is [psobject] -and $_.PSObject.Properties['ok'] }) | Select-Object -Last 1
    Assert "real-schema cmd=$cmd18 before ACCEPT fails" ($null -ne $r18 -and $r18.ok -eq $false -and (($r18.reasons -join ';') -match 'merge-event-precedes-accept')) ("r=$r18")
    Assert "real-schema cmd=$cmd18 SHA extracted" (($r18.evidence -join ';') -match [regex]::Escape($sha18)) ($r18.evidence -join ';')
}
$proj18c = Join-Path $work 'proj18-missing-at'
$admDir18c = Join-Path $proj18c '.harness\evidence\admission\T458-ref1'
New-Item -ItemType Directory -Force -Path $admDir18c | Out-Null
(@{ verdict='ACCEPT'; task='T458'; ref='ref1'; reasons=@(); generatedAt='2026-12-24T02:00:00Z' } | ConvertTo-Json -Depth 5) | Set-Content -LiteralPath (Join-Path $admDir18c 'record.json') -Encoding UTF8
$journal18c = Join-Path $proj18c '.harness\journal.jsonl'
$missAt = [ordered]@{ cmd = 'event'; task = 'T458'; detail = "type=merge detail='pr=652'" } | ConvertTo-Json -Compress
Set-Content -LiteralPath $journal18c -Value $missAt -Encoding UTF8
$r18c = @(Test-AdmissionProof -Project $proj18c -Id 'T458' -Ref 'ref1' -NoThrow | Where-Object { $_ -is [psobject] -and $_.PSObject.Properties['ok'] }) | Select-Object -Last 1
Assert 'real-schema merge event missing at fails closed' ($null -ne $r18c -and $r18c.ok -eq $false -and (($r18c.reasons -join ';') -match 'merge-event-missing-timestamp')) ("r=$r18c")

# --- Case 19: strict merged-flag parsing (string "false" / numeric must fail closed) ---
Write-Host "[case] strict merged-flag parsing"
$repo19 = New-TestRepo 'strictflag'
$sha19 = Add-MergedCommit $repo19
$prView19 = (@{ state = 'MERGED'; mergedAt = '2026-12-24T00:00:00Z'; mergeCommit = @{ oid = $sha19 } } | ConvertTo-Json -Compress)
$stub19 = New-GhStub -Name 'stub_strictflag' -Responses @($prView19, $prView19, $prView19) -ExitCodes @(0, 0, 0)
$flagCases = @(
    @{ Name = 'string false'; Json = "{`"merged`":`"false`",`"sha`":`"$sha19`"}"; ExpectOk = $false }
    @{ Name = 'boolean false'; Json = "{`"merged`":false,`"sha`":`"$sha19`"}"; ExpectOk = $false }
    @{ Name = 'numeric 1'; Json = "{`"merged`":1,`"sha`":`"$sha19`"}"; ExpectOk = $false }
    @{ Name = 'boolean true'; Json = "{`"merged`":true,`"sha`":`"$sha19`"}"; ExpectOk = $true }
    @{ Name = 'string true'; Json = "{`"merged`":`"true`",`"sha`":`"$sha19`"}"; ExpectOk = $true }
)
foreach ($fc in $flagCases) {
    $res19 = With-GhStub -StubDir $stub19 -Block {
        Assert-MergeProof -Repo 'Blueblade11/oc-factory-whip' -Pr 652 -Sha $sha19 -BaseRef 'origin/main' -MergeResponse $fc.Json -RepoPath $repo19 -NoThrow
    }
    $obj19 = @($res19 | Where-Object { $_ -is [psobject] -and $_.PSObject.Properties['ok'] }) | Select-Object -Last 1
    Assert ("merged flag strict: " + $fc.Name) ($null -ne $obj19 -and $obj19.ok -eq $fc.ExpectOk) ("r=$obj19")
    if (-not $fc.ExpectOk) {
        Assert ("merged flag fail-closed reason: " + $fc.Name) (($obj19.reason -eq 'merge-response-not-merged')) ("reason=$($obj19.reason)")
    }
}
$stub19b = New-GhStub -Name 'stub_strictflag_invoke' -Responses @("{`"merged`":`"false`",`"sha`":`"$sha19`"}") -ExitCodes @(0)
$threw19b = $false
$msg19b = ''
try {
    With-GhStub -StubDir $stub19b -Block {
        Invoke-VerifiedMerge -Repo 'Blueblade11/oc-factory-whip' -Pr 652 -RepoPath $repo19 | Out-Null
    }
} catch { $threw19b = $true; $msg19b = $_.Exception.Message }
Assert 'Invoke-VerifiedMerge string false throws' $threw19b $msg19b
Assert 'Invoke-VerifiedMerge string false reason' ($msg19b -match 'merge-response-not-merged|merged!=true') $msg19b
$calls19b = @(Get-Content -LiteralPath (Join-Path $stub19b 'calls.log'))
Assert 'Invoke-VerifiedMerge string false made only 1 gh call' ($calls19b.Count -eq 1) ("calls=$($calls19b.Count)")

# Summary
Write-Host ""
Write-Host ("Results: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
