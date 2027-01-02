#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for the D-224 same-session 429 swap ledger (#513 / T409).
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$tool = Join-Path $scriptDir 'agent-fallback-swap.ps1'
$passed = 0; $failed = 0
function Assert([string]$name,[bool]$cond,[string]$detail = '') {
    if ($cond) { $script:passed++; Write-Output "  PASS  $name" }
    else { $script:failed++; Write-Output "  FAIL  $name $detail" }
}
$work = Join-Path $env:TEMP ('d224-tests-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Path $work -Force | Out-Null
# T569 (#748): default-on owner lease - present a resolvable session identity for
# the harness mutation assertions below (restored in the finally block).
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$env:OPENCODE_SESSION_ID = 'd224-tests-suite'
$ledger = Join-Path $work 'ledger.json'
$budget = Join-Path $work 'budget.json'
$exe = (Get-Process -Id $PID | Select-Object -ExpandProperty Path)
# Invoke the swap tool in a fresh child-scope via & with explicit named parameters
# (avoids native string[] flattening across pwsh / powershell.exe).
function Invoke-Swap([hashtable]$p) {
    $all = @{ LedgerPath = $ledger; BudgetPath = $budget }
    foreach ($k in $p.Keys) { $all[[string]$k] = $p[$k] }
    return (& $tool @all 2>&1 | Out-String)
}
try {
    [System.IO.File]::WriteAllText($budget,'{"slots":[{"task_id":"T001","owner":"implementer"}]}',(New-Object System.Text.UTF8Encoding($false)))

    # S1: record creates canonical entry
    $o1 = Invoke-Swap @{ Action='record'; TaskId='T001'; SessionId='ses_orig'; Model='demo-provider/model-a'; FallbackChain=@('demo-provider/model-a','demo-provider/model-b','demo-provider/model-c'); Now='2026-12-23T00:00:00Z' }
    $j1 = Get-Content $ledger -Raw | ConvertFrom-Json
    Assert 'S1 record canonical entry' ($o1 -match 'recorded T001 -> ses_orig' -and $j1.entries.T001.sessionId -eq 'ses_orig' -and $j1.entries.T001.status -eq 'active') $o1
    $raw = [System.IO.File]::ReadAllText($ledger)
    Assert 'S1b canonical LF/no BOM' (-not $raw.Contains("`r") -and [System.Text.Encoding]::UTF8.GetBytes($raw)[0] -ne 0xEF)

    # S2: duplicate record with different session refused
    $o2 = ''
    try { $o2 = Invoke-Swap @{ Action='record'; TaskId='T001'; SessionId='ses_dup'; Now='2026-12-23T00:01:00Z' } }
    catch { $o2 = $_.Exception.Message }
    Assert 'S2 duplicate session refused' ($o2 -match 'D-224 refusal' -and $o2 -match 'ses_orig') $o2

    # S3: 429 swap keeps same sessionID, advances to next fallback model, never spawns
    $o3 = Invoke-Swap @{ Action='swap'; TaskId='T001'; Reason='HTTP 429'; Now='2026-12-23T00:02:00Z' }
    $j3 = Get-Content $ledger -Raw | ConvertFrom-Json
    Assert 'S3 same-session swap to next fallback model' (
        $o3 -match 'D-224 SAME-SESSION SWAP' -and $o3 -match "ses_orig" -and
        $o3 -match 'demo-provider/model-b' -and
        $j3.entries.T001.sessionId -eq 'ses_orig' -and $j3.entries.T001.status -eq 'swapped' -and
        $j3.entries.T001.nextModel -eq 'demo-provider/model-b' -and
        @($j3.entries.T001.attemptedModels).Count -eq 2) $o3

    # S4: repeated swap advances to third model, then exhaustion -> explicit escalation
    $o4 = Invoke-Swap @{ Action='swap'; TaskId='T001'; Reason='HTTP 429'; Now='2026-12-23T00:03:00Z' }
    Assert 'S4 second swap to third fallback model' ($o4 -match 'demo-provider/model-c') $o4
    $o5 = Invoke-Swap @{ Action='swap'; TaskId='T001'; Reason='HTTP 429'; Now='2026-12-23T00:04:00Z' }
    Assert 'S5 chain exhaustion -> escalation, no new spawn' ($o5 -match 'ESCALATION REQUIRED' -and $o5 -notmatch 'subagent\(') $o5

    # S6: audit reports active session and no stale slots
    $o6 = Invoke-Swap @{ Action='audit'; Json=$true; Now='2026-12-23T00:05:00Z' }
    $j6 = $o6 | ConvertFrom-Json
    Assert 'S6 audit active session, no stale slots' ($j6.activeSessions -eq 1 -and $j6.budgetSlots -eq 1 -and $j6.staleSlots.Count -eq 0) $o6

    # S7: close releases ledger entry; then duplicate claim guard no longer fires
    $o7 = Invoke-Swap @{ Action='close'; TaskId='T001'; Reason='terminal'; Now='2026-12-23T00:06:00Z' }
    $j7 = Get-Content $ledger -Raw | ConvertFrom-Json
    Assert 'S7 close marks closed' ($o7 -match 'closed T001' -and $j7.entries.T001.status -eq 'closed') $o7
    $o8 = Invoke-Swap @{ Action='audit'; Json=$true; Now='2026-12-23T00:07:00Z' }
    $j8 = $o8 | ConvertFrom-Json
    Assert 'S8 closed session becomes stale budget slot for reconciliation' ($j8.activeSessions -eq 0 -and @($j8.staleSlots) -contains 'T001') $o8

    # S9: engine guard refuses claim/start with active ledger entry (temp board)
    $p9 = Join-Path $work 'proj-d224'
    New-Item -ItemType Directory -Path $p9 -Force | Out-Null
    & $exe -NoProfile -ExecutionPolicy Bypass -File "$scriptDir\..\modules\factory-core\engine\harness.ps1" init -Project $p9 | Out-Null
    & $exe -NoProfile -ExecutionPolicy Bypass -File "$scriptDir\..\modules\factory-core\engine\harness.ps1" add -Project $p9 -Id T999 -Title 'duplicate test' | Out-Null
    $projLedger = Join-Path $p9 '.harness\agent-fallback-ledger.json'
    Invoke-Swap @{ Action='record'; TaskId='T999'; SessionId='ses_active'; LedgerPath=$projLedger; FallbackChain=@('demo-provider/model-a','demo-provider/model-b','demo-provider/model-c'); Now='2026-12-23T00:08:00Z' } | Out-Null
    $o9 = ''
    try { $o9 = & $exe -NoProfile -ExecutionPolicy Bypass -File "$scriptDir\..\modules\factory-core\engine\harness.ps1" claim -Project $p9 -Id T999 -Agent implementer 2>&1 | Out-String }
    catch { $o9 = $_.Exception.Message }
    Assert 'S9 harness claim refuses duplicate session' ($o9 -match 'D-224 refusal' -and $o9 -match 'ses_active') $o9

    # S10: explicit -Model override on swap skips chain walk (no silent route to quota-exhausted candidate)
    $p10 = Join-Path $work 'proj-override'
    New-Item -ItemType Directory -Path $p10 -Force | Out-Null
    & $exe -NoProfile -ExecutionPolicy Bypass -File "$scriptDir\..\modules\factory-core\engine\harness.ps1" init -Project $p10 | Out-Null
    $led10 = Join-Path $p10 '.harness\agent-fallback-ledger.json'
    Invoke-Swap @{ Action='record'; TaskId='T010'; SessionId='ses_ovr'; Model='basalt/qwen4-local#low'; FallbackChain=@('basalt/qwen4-local#low','commandcode/stealth/glyph-cluster:free'); LedgerPath=$led10; Now='2026-12-31T00:00:00Z' } | Out-Null
    $o10 = Invoke-Swap @{ Action='swap'; TaskId='T010'; Model='vercel/deepseek/deepseek-v4.1-flash-1214#none'; Agent='implementer'; Reason='owner cutover'; LedgerPath=$led10; Now='2026-12-31T00:01:00Z' }
    $j10 = Get-Content $led10 -Raw | ConvertFrom-Json
    Assert 'S10 swap -Model override wins over chain' ($j10.entries.T010.nextModel -eq 'vercel/deepseek/deepseek-v4.1-flash-1214#none' -and $o10 -match "sessionID='ses_ovr'" -and $o10 -match "agent='implementer'") $o10

    # S11: -SessionId mismatch refused; force-swap requires -Model and -Reason
    $o11a = ''
    try { $o11a = Invoke-Swap @{ Action='force-swap'; TaskId='T010'; SessionId='ses_wrong'; Model='vercel/deepseek/deepseek-v4.1-flash-1214'; Reason='cutover'; LedgerPath=$led10; Now='2026-12-31T00:02:00Z' } 2>&1 | Out-String } catch { $o11a = $_.Exception.Message }
    Assert 'S11a session mismatch refused' ($o11a -match 'D-224 refusal' -and $o11a -match 'ses_ovr') $o11a
    $o11b = ''
    try { $o11b = Invoke-Swap @{ Action='force-swap'; TaskId='T010'; LedgerPath=$led10; Now='2026-12-31T00:03:00Z' } 2>&1 | Out-String } catch { $o11b = $_.Exception.Message }
    Assert 'S11b force-swap without -Model refused' ($o11b -match 'force-swap requires -Model') $o11b
    $o12 = Invoke-Swap @{ Action='force-swap'; TaskId='T010'; SessionId='ses_ovr'; Model='vercel/deepseek/deepseek-v4.1-flash-1214#none'; Agent='verifier'; Reason='owner-directed cutover'; LedgerPath=$led10; Now='2026-12-31T00:04:00Z' }
    $j12 = Get-Content $led10 -Raw | ConvertFrom-Json
    $lastAction = [string]@($j12.entries.T010.swaps)[-1].action
    Assert 'S12 force-swap records exact model + emits full resume line' ($j12.entries.T010.nextModel -eq 'vercel/deepseek/deepseek-v4.1-flash-1214#none' -and $o12 -match 'tools.opencode.session.interrupt' -and $o12 -match "agent='verifier'" -and $lastAction -eq 'force-swap') $o12
}
finally { $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId; Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
Write-Output ''
Write-Output "Results: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
