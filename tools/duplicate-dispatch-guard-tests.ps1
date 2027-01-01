#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic mutation-resistant tests for T548 duplicate-dispatch guard (#513).
    Covers: first allowed + state, duplicate refused + no slot consume,
    wiring into real worker-dispatch-retry.ps1 requeue path, agent-budget
    acquire/release contract (AGENT_BUDGET_GATE_VERDICT_FIXTURE), TTL/stale,
    -Release, different task IDs independently.
#>
$ErrorActionPreference = 'Stop'
$pass = 0; $fail = 0
function Assert($name, $cond, $detail = '') {
    if ($cond) { $script:pass++; Write-Host "  PASS  $name" }
    else { $script:fail++; Write-Host "  FAIL  $name $detail" }
}
function Invoke-Guard([string[]]$gargs) {
    $ps = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
    $o = [System.IO.Path]::GetTempFileName(); $e = [System.IO.Path]::GetTempFileName()
    $argList = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $PSScriptRoot 'duplicate-dispatch-guard.ps1')) + $gargs
    # Start-Process -ArgumentList joins with spaces on PS5.1 without quoting; use direct invocation
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $out = & $ps @argList 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $old
    return [pscustomobject]@{ Code = $code; Out = ($out -join "`n"); Err = '' }
}
function BudgetState([string]$p) {
    if (-not (Test-Path $p)) { return @{ slots = @() } }
    return (Get-Content $p -Raw | ConvertFrom-Json)
}
# T1123 follow-up (PR #1256): layout-independent script resolution. This suite
# ships twice, byte-identical (root tools\ and modules\factory-tools\tools\),
# but worker-dispatch-retry.ps1 and the harness CLI are root-only; a bare
# $PSScriptRoot reference resolves to a nonexistent path in the module copy and
# pwsh -File fails with exit 64 ("not recognized as the name of a script file").
# Walk up to the 'orchestration' marker (same convention as boundary-check.ps1)
# so both copies invoke the same real scripts.
$repoRoot = $PSScriptRoot
while ($repoRoot -and -not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration') -PathType Container)) {
    $repoRoot = Split-Path -Parent $repoRoot
}
if (-not $repoRoot) { throw 'repo root not found' }

$tmp = Join-Path $env:TEMP "ddg-$(Get-Random)"
New-Item -ItemType Directory -Path $tmp | Out-Null
# Hermetic configured-provider fixture (T1116/#1099): the dispatch-retry path runs
# worker-model-select, which validates candidates against opencode.json providers.
$prevModelConfig = $env:OPENCODE_FACTORY_MODEL_CONFIG
$modelCfgFixture = Join-Path $tmp 'opencode-model-config.json'
$modelCfgProviders = [ordered]@{}
foreach ($mcRef in @(
    'basalt/qwen4-local','basalt/qwen4-workers','llama-local/qwen3.5-4b','llama-local/qwen3.5-9b',
    'deepseek/deepseek-flash',
    'vercel/deepseek/deepseek-v4-flash','vercel/deepseek/deepseek-v4.1-flash','vercel/deepseek/deepseek-v4.1-flash-1214',
    'commandcode/recursive/flint-v1.1:free','commandcode/reflection/beam-contributor:free','commandcode/stealth/crux-alpha:free','commandcode/stealth/glyph-cluster:free',
    'opencode-go/beam-contributor','opencode-go/claude-haiku-5-5','opencode-go/deepseek-v4-pro','opencode-go/deepseek-v4.1-flash','opencode-go/deepseek-v4.1-flash-fast',
    'opencode-go/gemini-4-argon','opencode-go/gemini-decision-1','opencode-go/gemini-decision-2','opencode-go/gemini-embedding-2','opencode-go/glm-5.4',
    'opencode-go/gpt-5.6-luna','opencode-go/gpt-6-luna','opencode-go/gpt-6-luna-decision','opencode-go/grok-4.7','opencode-go/hy4','opencode-go/hy4-flash',
    'opencode-go/iceman-contributor-free','opencode-go/jev-1.14','opencode-go/kimi-k3','opencode-go/kimi-k3.1-pro','opencode-go/longcat-2.5',
    'opencode-go/mimo-v2.6-flash','opencode-go/mimo-v2.6-pro','opencode-go/minimax-m3','opencode-go/minimax-m3.1-flash','opencode-go/minimax-m4',
    'opencode-go/muse-ember-1.1','opencode-go/qwen3-embedding-8b','opencode-go/qwen3.7-plus','opencode-go/qwen3.8-flash','opencode-go/qwen3.8-max',
    'opencode-go/qwen4-max','opencode-go/step-5','opencode-go/text-embedding-3-small'
)) {
    $mcProv = $mcRef.Split('/')[0]; $mcModel = $mcRef.Substring($mcProv.Length + 1)
    if (-not $modelCfgProviders.Contains($mcProv)) { $modelCfgProviders[$mcProv] = [ordered]@{ models = [ordered]@{} } }
    $modelCfgProviders[$mcProv].models[$mcModel] = [ordered]@{ name = $mcModel }
}
[System.IO.File]::WriteAllText($modelCfgFixture, (@{ providers = $modelCfgProviders } | ConvertTo-Json -Depth 10))
$env:OPENCODE_FACTORY_MODEL_CONFIG = $modelCfgFixture
# Hermetic home fixture: keep paid-routing guard budget lookups (opencode sqlite DB)
# away from the real user profile.
$prevUserProfile = $env:USERPROFILE
$env:USERPROFILE = Join-Path $tmp 'fake-home'
New-Item -ItemType Directory -Force -Path $env:USERPROFILE | Out-Null
# T569 (#748): default-on owner lease - present a resolvable session identity for
# the engine CLI mutation below (restored in the finally block).
$prevOpenCodeSessionId = $env:OPENCODE_SESSION_ID
$env:OPENCODE_SESSION_ID = 'duplicate-dispatch-guard-tests-suite'
$fixture = Join-Path $tmp 'gate-go.json'
@{ verdict='GO'; reason='hermetic T548 fixture' } | ConvertTo-Json | Set-Content $fixture
$env:AGENT_BUDGET_GATE_VERDICT_FIXTURE = $fixture

try {
    $sp = Join-Path $tmp 'inflight.json'
    $bs = Join-Path $tmp 'agent-budget.json'

    # (f) first dispatch allowed + state assertion
    $r1 = Invoke-Guard @('-TaskId','T1','-Owner','w1','-SessionId','ses-1','-StatePath',$sp,'-BudgetStatePath',$bs)
    Assert 'first dispatch allowed (exit 0)' ($r1.Code -eq 0) ("got=$($r1.Code)")
    $reg = Get-Content $sp -Raw | ConvertFrom-Json
    Assert 'first dispatch records in-flight entry' (@($reg.inFlight).Count -eq 1 -and $reg.inFlight[0].taskId -eq 'T1' -and $reg.inFlight[0].sessionId -eq 'ses-1')
    $b1 = BudgetState $bs
    Assert 'first dispatch acquires 1 real agent-budget slot' (@($b1.slots).Count -eq 1 -and $b1.slots[0].task_id -eq 'T1')

    # (b) duplicate refused + observable state + no slot consume
    $r2 = Invoke-Guard @('-TaskId','T1','-Owner','w1','-StatePath',$sp,'-BudgetStatePath',$bs)
    Assert 'duplicate refused (exit 2)' ($r2.Code -eq 2) ("got=$($r2.Code)")
    Assert 'refusal names in-flight task' ($r2.Out -match 'duplicate dispatch refused: task T1')
    $b2 = BudgetState $bs
    Assert 'refusal consumes no agent-budget slot' (@($b2.slots).Count -eq 1)
    Assert 'refusal leaves registry with exactly one in-flight entry' (@((Get-Content $sp -Raw | ConvertFrom-Json).inFlight).Count -eq 1)

    # (e) different task allowed independently (maxChildrenPerParent=2 pattern)
    $r3 = Invoke-Guard @('-TaskId','T2','-Owner','w1','-StatePath',$sp,'-BudgetStatePath',$bs)
    Assert 'different task allowed (exit 0)' ($r3.Code -eq 0) ("got=$($r3.Code)")
    Assert 'two tasks hold two real slots' (@((BudgetState $bs).slots).Count -eq 2)

    # (d) -Release clears in-flight and frees real slot; allows redispatch
    $r4 = Invoke-Guard @('-TaskId','T1','-Owner','w1','-StatePath',$sp,'-BudgetStatePath',$bs,'-Release')
    Assert 'release allowed (exit 0)' ($r4.Code -eq 0)
    Assert 'release frees real budget slot' (@((BudgetState $bs).slots).Count -eq 1)
    $r5 = Invoke-Guard @('-TaskId','T1','-Owner','w1','-StatePath',$sp,'-BudgetStatePath',$bs)
    Assert 'redispatch after release allowed' ($r5.Code -eq 0) ("got=$($r5.Code)")
    Assert 'redispatch holds 2 slots again' (@((BudgetState $bs).slots).Count -eq 2)

    # (c) TTL/stale expiry allows redispatch and reaps stale budget slot
    $staleSp = Join-Path $tmp 'stale.json'
    $staleBs = Join-Path $tmp 'stale-budget.json'
    $old = (Get-Date).ToUniversalTime().AddSeconds(-1200).ToString('o')
    [pscustomobject]@{ inFlight = @([pscustomobject]@{ taskId='T9'; owner='w1'; sessionId='dead-ses'; slotId='slot-dead'; timestamp=$old }) } | ConvertTo-Json -Depth 8 | Set-Content $staleSp
    @{ version=1; maxTotal=20; maxChildrenPerParent=2; slots=@([pscustomobject]@{ slot_id='slot-dead'; kind='top-level'; parent_slot=$null; depth=0; owner='w1'; task_id='T9'; acquired_at=$old; lease_expires_at=$old }) } | ConvertTo-Json -Depth 8 | Set-Content $staleBs
    $r6 = Invoke-Guard @('-TaskId','T9','-Owner','w1','-StatePath',$staleSp,'-BudgetStatePath',$staleBs,'-TtlSec','600')
    Assert 'stale in-flight entry does not block redispatch' ($r6.Code -eq 0) ("got=$($r6.Code)")
    $staleReg = Get-Content $staleSp -Raw | ConvertFrom-Json
    Assert 'stale entry pruned, fresh entry recorded' (@($staleReg.inFlight).Count -eq 1 -and $staleReg.inFlight[0].slotId -ne 'slot-dead')
    Assert 'stale budget slot reaped and replaced' (@((BudgetState $staleBs).slots).Count -eq 1 -and (BudgetState $staleBs).slots[0].slot_id -ne 'slot-dead')

    # (a) WIRING: real worker-dispatch-retry.ps1 requeue path calls guard end-to-end
    $hDir = Join-Path $tmp 'harness'
    New-Item -ItemType Directory -Path $hDir | Out-Null
    @{ T1='Ready'; T2='Ready' } | ConvertTo-Json | Set-Content (Join-Path $hDir 'tasks.json')
    $err = 'ECONNREFUSED 127.0.0.1:8090'
    $hdrArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $repoRoot 'tools\worker-dispatch-retry.ps1'),
                 '-HarnessDir',$hDir,'-FailureText',$err,'-Task','T1','-SessionID','ses-live',
                 '-DuplicateGuardStatePath',$sp,'-DuplicateGuardScriptPath',"$PSScriptRoot\duplicate-dispatch-guard.ps1",
                 '-EvidenceDir',(Join-Path $tmp 'ev'),'-SelectScript',(Join-Path $PSScriptRoot 'worker-model-select.ps1'))
    $ps = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
    $wOut = & $ps @hdrArgs 2>&1
    $wCode = $LASTEXITCODE
    Assert 'real dispatch path invokes guard on requeue (T1 allowed)' ($wCode -eq 0 -and ($wOut -join "`n") -match '"action"\s*:\s*"requeued"') ("code=$($wCode)")
    # now T1 is in-flight in the same registry (owner worker-dispatch-retry); second requeue of T1 must be refused
    $hdrArgs2 = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $repoRoot 'tools\worker-dispatch-retry.ps1'),
                  '-HarnessDir',$hDir,'-FailureText',$err,'-Task','T1',
                  '-DuplicateGuardStatePath',$sp,'-DuplicateGuardScriptPath',(Join-Path $PSScriptRoot 'duplicate-dispatch-guard.ps1'),
                  '-EvidenceDir',(Join-Path $tmp 'ev'),'-SelectScript',(Join-Path $PSScriptRoot 'worker-model-select.ps1'))
    $wOut2 = & $ps @hdrArgs2 2>&1
    $wCode2 = $LASTEXITCODE
    Assert 'real dispatch path refuses duplicate T1 via guard' ($wCode2 -eq 0 -and ($wOut2 -join "`n") -match '"action"\s*:\s*"duplicate-refused"') ("code=$($wCode2); out=$wOut2")

    # (g) UNGATED PRODUCTION-FORM E2E: no -DuplicateGuardStatePath at all.
    # Derives default guard state sibling of RetryStatePath + real agent-budget slot.
    $uDir = Join-Path $tmp 'ungated'; New-Item -ItemType Directory -Path $uDir | Out-Null
    @{ T1='Ready'; T2='Ready' } | ConvertTo-Json | Set-Content (Join-Path $uDir 'tasks.json')
    [System.IO.File]::WriteAllText((Join-Path $uDir 'journal.jsonl'), '')
    $uCommon = @('-NoProfile','-ExecutionPolicy','Bypass','-File',(Join-Path $repoRoot 'tools\worker-dispatch-retry.ps1'),
                 '-HarnessDir',$uDir,'-FailureText','ECONNREFUSED 127.0.0.1:8090',
                 '-EvidenceDir',(Join-Path $tmp 'ev-u'),'-SelectScript',(Join-Path $PSScriptRoot 'worker-model-select.ps1'))
    $u1 = & $ps (@($uCommon) + @('-Task','T1')) 2>&1 | Out-String | ConvertFrom-Json
    $uState = Join-Path $uDir 'dispatch-inflight.json'
    $uBudget = Join-Path $uDir 'agent-budget.json'
    Assert 'UNGATED production-form first dispatch allowed' ($u1.actions[0].action -eq 'requeued')
    Assert 'UNGATED default in-flight state file created' (Test-Path -LiteralPath $uState)
    Assert 'UNGATED real agent-budget slot acquired' (@((Get-Content $uBudget -Raw | ConvertFrom-Json).slots).Count -eq 1)
    $slotBefore = @((Get-Content $uBudget -Raw | ConvertFrom-Json).slots).Count
    $u2 = & $ps (@($uCommon) + @('-Task','T1')) 2>&1 | Out-String | ConvertFrom-Json
    Assert 'UNGATED duplicate T1 refused' ($u2.actions[0].action -eq 'duplicate-refused' -and $u2.actions[0].reason -eq 'duplicate-in-flight-dispatch')
    Assert 'UNGATED refusal consumes no budget slot' (@((Get-Content $uBudget -Raw | ConvertFrom-Json).slots).Count -eq $slotBefore)
    $u3 = & $ps (@($uCommon) + @('-Task','T2')) 2>&1 | Out-String | ConvertFrom-Json
    Assert 'UNGATED different task T2 allowed' ($u3.actions[0].action -eq 'requeued')
    Assert 'UNGATED two tasks hold two real slots' (@((Get-Content $uBudget -Raw | ConvertFrom-Json).slots).Count -eq 2)

    # (h) T579: REAL COMPLETION/FAILURE PATH release end-to-end.
    # Complete T1 via tools/task-complete-guard.ps1 (the release helper invoked
    # by harness.ps1 complete/fail/block/reap). Entry + slot freed, redispatch allowed.
    # Verify the REAL harness completion path is wired (not just the helper).
    $engine = Join-Path $repoRoot 'modules\factory-core\engine\harness.ps1'
    $engineSrc = Get-Content -LiteralPath $engine -Raw
    Assert 'engine complete/fail/block/reap call Release-TaskCompleteGuard' (([regex]::Matches($engineSrc, 'Release-TaskCompleteGuard -HarnessDir \$harnessDir -TaskId \$t\.id')).Count -ge 4)
    $relScript = Join-Path $PSScriptRoot 'task-complete-guard.ps1'
    $relOut = & $ps '-NoProfile' '-ExecutionPolicy' 'Bypass' '-File' $relScript '-TaskId' 'T1' '-HarnessDir' $uDir '-GateVerdictFixture' $fixture 2>&1
    Assert 'completion path reports release' (($relOut -join "`n") -match 'released:T1') ($relOut -join "`n")
    $regAfter = Get-Content $uState -Raw | ConvertFrom-Json
    Assert 'completion path clears in-flight entry' (@($regAfter.inFlight | Where-Object { $_.taskId -eq 'T1' }).Count -eq 0)
    Assert 'completion path frees real budget slot' (@((Get-Content $uBudget -Raw | ConvertFrom-Json).slots | Where-Object { $_.task_id -eq 'T1' }).Count -eq 0)
    $u4 = & $ps (@($uCommon) + @('-Task','T1')) 2>&1 | Out-String | ConvertFrom-Json
    # guard allows redispatch (no duplicate-refused); retry queue idempotency may
    # report already-queued for the same failure fingerprint, which is expected.
    Assert 'T1 immediately redispatchable after completion (no duplicate-refused)' ($u4.actions[0].action -ne 'duplicate-refused' -and $u4.actions[0].action -ne 'guard-error') ($u4.actions[0] | ConvertTo-Json -Compress)
    Assert 'redispatch after completion holds a fresh real budget slot' (@((Get-Content $uBudget -Raw | ConvertFrom-Json).slots | Where-Object { $_.task_id -eq 'T1' }).Count -eq 1)

    # (h2) T579 corrective: REAL CLI e2e through orchestration/harness/harness.ps1
    # (shim -> modules/factory-core/engine/harness.ps1); catches dead helper path.
    $cliProj = Join-Path $tmp 'cli-proj'; New-Item -ItemType Directory -Path $cliProj | Out-Null
    $cliHarness = Join-Path $repoRoot 'orchestration\harness\harness.ps1'
    $cliHDir = Join-Path $cliProj '.harness'
    & $ps '-NoProfile' '-File' $cliHarness '-Project' $cliProj 'init' | Out-Null
    & $ps '-NoProfile' '-File' $cliHarness '-Project' $cliProj 'add' '-Title' 'CLI release proof' '-Agent' 'implementer' | Out-Null
    $cliBoardPath = Join-Path $cliHDir 'tasks.json'
    $cliBoard = Get-Content $cliBoardPath -Raw | ConvertFrom-Json
    $cliBoard.tasks[0].status = 'Ready'
    [System.IO.File]::WriteAllText($cliBoardPath, ($cliBoard | ConvertTo-Json -Depth 10), (New-Object System.Text.UTF8Encoding($false)))
    $cliAcq = & $ps '-NoProfile' '-File' (Join-Path $repoRoot 'tools\worker-dispatch-retry.ps1') '-HarnessDir' $cliHDir '-FailureText' 'T001: connect ECONNREFUSED 127.0.0.1:8090' '-Task' 'T001' '-EvidenceDir' (Join-Path $tmp 'ev-cli') '-SelectScript' (Join-Path $PSScriptRoot 'worker-model-select.ps1') 2>&1 | Out-String | ConvertFrom-Json
    $cliGuardState = Join-Path $cliHDir 'dispatch-inflight.json'
    $cliBudget = Join-Path $cliHDir 'agent-budget.json'
    Assert 'CLI e2e: dispatch acquired in-flight + slot' ($cliAcq.actions[0].action -eq 'requeued' -and (Test-Path -LiteralPath $cliGuardState) -and @((Get-Content $cliBudget -Raw | ConvertFrom-Json).slots).Count -eq 1)
    $cliOut = & $ps '-NoProfile' '-File' $cliHarness '-Project' $cliProj 'block' '-Id' 'T001' '-Reason' 'T579 CLI e2e release proof' 2>&1
    $cliExit = $LASTEXITCODE
    Assert 'CLI e2e: harness.ps1 block succeeded' ($cliExit -eq 0) ($cliOut -join "`n")
    Assert 'CLI e2e: real CLI clears in-flight entry' (@((Get-Content $cliGuardState -Raw | ConvertFrom-Json).inFlight).Count -eq 0)
    Assert 'CLI e2e: real CLI frees agent-budget slot' (@((Get-Content $cliBudget -Raw | ConvertFrom-Json).slots).Count -eq 0)

    # (i) T579: budget-state-path consistency - recorded budgetStatePath honored
    $cState = Join-Path $tmp 'consistent\dispatch-inflight.json'
    $cBudget = Join-Path $tmp 'consistent\alt-budget.json'
    $c1 = Invoke-Guard @('-TaskId','TC','-Owner','w1','-StatePath',$cState,'-BudgetStatePath',$cBudget)
    Assert 'consistent: acquire with alternate budget path allowed' ($c1.Code -eq 0) ("got=$($c1.Code)")
    Assert 'consistent: in-flight entry records budgetStatePath' ((Get-Content $cState -Raw | ConvertFrom-Json).inFlight[0].budgetStatePath -eq $cBudget)
    # release WITHOUT passing -BudgetStatePath: must resolve via recorded entry
    $cRel = Invoke-Guard @('-TaskId','TC','-Owner','w1','-StatePath',$cState,'-Release')
    Assert 'consistent: release resolves recorded budget path' ($cRel.Code -eq 0)
    Assert 'consistent: alternate budget slot freed' (@((Get-Content $cBudget -Raw | ConvertFrom-Json).slots).Count -eq 0)
    Assert 'consistent: in-flight entry cleared' (@((Get-Content $cState -Raw | ConvertFrom-Json).inFlight).Count -eq 0)

    Write-Host "RESULTS: $pass passed, $fail failed"
    if ($fail -gt 0) { exit 1 }
} finally {
    $env:OPENCODE_SESSION_ID = $prevOpenCodeSessionId
    $env:OPENCODE_FACTORY_MODEL_CONFIG = $prevModelConfig
    $env:USERPROFILE = $prevUserProfile
    Remove-Item Env:\AGENT_BUDGET_GATE_VERDICT_FIXTURE -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
exit 0