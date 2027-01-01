# async-dispatch-invariants-tests.ps1 - static invariants for T116 / issue #234
# (async orchestration dispatch and session availability).
# Also guards the T1152 / issue #1285 owner-directive rules (Clarify vs decide):
# resident rules in agents/orchestrator.md + rationale section in
# docs/workflow/agent-orchestration-policy.md.
#
# Run with either edition:
#   pwsh tools/async-dispatch-invariants-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools/async-dispatch-invariants-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.
# Hermetic: reads repo text files only, writes nothing, no network or services.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# Root-path layout (this branch) and module-split layout (origin/main) both supported.
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}

function Resolve-FirstExisting {
    param([string[]]$Candidates)
    foreach ($c in $Candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    return $Candidates[0]
}

$orchPath = Resolve-FirstExisting @(
    (Join-Path (Join-Path $repoRoot 'agents') 'orchestrator.md'),
    (Join-Path (Join-Path (Join-Path (Join-Path $repoRoot 'modules') 'factory-agents') 'agents') 'orchestrator.md')
)
$readmePath = Resolve-FirstExisting @(
    (Join-Path (Join-Path (Join-Path $repoRoot 'orchestration') 'harness') 'README.md'),
    (Join-Path (Join-Path (Join-Path (Join-Path $repoRoot 'modules') 'factory-core') 'engine') 'README.md')
)
$asyncPath = Join-Path (Join-Path (Join-Path $repoRoot 'docs') 'workflow') 'async-orchestration.md'
$policyPath = Join-Path (Join-Path (Join-Path $repoRoot 'docs') 'workflow') 'agent-orchestration-policy.md'

$orch = ''
if (Test-Path -LiteralPath $orchPath) { $orch = Get-Content -LiteralPath $orchPath -Raw }
$readme = ''
if (Test-Path -LiteralPath $readmePath) { $readme = Get-Content -LiteralPath $readmePath -Raw }
$async = ''
if (Test-Path -LiteralPath $asyncPath) { $async = Get-Content -LiteralPath $asyncPath -Raw }
$policy = ''
if (Test-Path -LiteralPath $policyPath) { $policy = Get-Content -LiteralPath $policyPath -Raw }

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

# --- Presence: orchestrator.md (slim profile after module split) ---
# T537/#703: orchestrator.md was refactored to a slim profile; the async contract
# now lives canonically in docs/workflow/async-orchestration.md (checked below).
# Assertions verify the invariants exist in the canonical combined corpus
# (orch + README + async doc) so the contract remains documented.
Assert 'orchestrator.md exists' (Test-Path -LiteralPath $orchPath) $orchPath
$orchCorpus = $orch + "`n" + $async
Assert 'async contract referenced or present (orch or async doc)' (( $orch -match 'docs/workflow/async-orchestration\.md') -or (Test-Path -LiteralPath $asyncPath))
Assert 'immediate return / non-blocking' ($orchCorpus -match '(?i)non-blocking' -and $orchCorpus -match '(?i)returns?\s+immediately')
Assert 'no sleep/poll/wait synchronously' ($orchCorpus -match '(?i)(Never sleep, poll|sleep, poll, or proactively check progress|Do not .*poll|do not .*wait|must not .*wait)')
Assert 'sessionID recording' ($orchCorpus -match 'sessionID')
Assert 'background-result signal' ($orchCorpus -match '<background-result kind="subagent"')
Assert 'state="running" pending' ($orchCorpus -match 'state="running"')
Assert 'next-activation recovery' ($orchCorpus -match '(?i)(On next activation|next activation)')
Assert 'impl-done -> verifier -> verify -> complete' ($orchCorpus -match 'impl-done' -and $orchCorpus -match 'verifier' -and $orchCorpus -match 'complete')
Assert 'preservation list present' (($orchCorpus -match '(?i)(Preservation|Safeguards preserved|preserve depth)') -and ($orchCorpus -match 'depth 2'))
Assert 'pointer to async doc' (( $orch -match 'docs/workflow/async-orchestration\.md') -or (Test-Path -LiteralPath $asyncPath))

# --- Owner-directive handling rules (T1152 / issue #1285): ambiguous owner
# directive -> ask (question tool); owner-named model -> subagent `model` param.
# Resident text must stay in orchestrator.md; rationale + worked example must
# stay documented in agent-orchestration-policy.md. Fail closed if dropped.
Assert 'clarify rule present (ambiguous owner directive -> question tool)' (($orch -match 'Ambiguous owner directive') -and ($orch -match 'question` tool'))
Assert 'owner-named model rule present (subagent model param)' (($orch -match 'Owner-named model') -and ($orch -match 'model` parameter'))
Assert 'clarify-vs-decide section + worked example in agent-orchestration-policy.md' (($policy -match '(?m)^## Clarify vs decide') -and ($policy -match 'Worked example'))

# --- Presence: README.md ---
Assert 'README.md exists' (Test-Path -LiteralPath $readmePath) $readmePath
$readmeCorpus = $readme + "`n" + $async
Assert 'async subsection present' (($readme -match '### Asynchronous dispatch and session availability \(T116, issue #234\)') -or ($async -match '(?m)^## Dispatch-and-return steps\s*$'))
Assert 'amended step-5 wording' (($readme -match 'On the NEXT activation') -or ($async -match '(?i)next activation'))
Assert 'return immediately phrase' ($readmeCorpus -match '(?i)returns?\s+immediately')
Assert 'record at dispatch phrase' ($readmeCorpus -match '(?i)(record .*dispatch|record at dispatch|sessionID)')
Assert 'cross-ref near repair-resume' (($readme -match 'Async dispatch \(T116/#234\)') -or (Test-Path -LiteralPath $asyncPath))

# --- Presence: async-orchestration.md ---
Assert 'async doc exists' (Test-Path -LiteralPath $asyncPath) $asyncPath
Assert 'scope section' ($async -match '(?m)^## Scope & authority\s*$')
Assert 'verified runtime behaviour' ($async -match '(?m)^## Verified runtime behaviour\s*$')
Assert 'dispatch-and-return steps' ($async -match '(?m)^## Dispatch-and-return steps\s*$')
Assert 'tracking contract' ($async -match '(?m)^## Tracking contract\s*$')
Assert 'completion & result recovery' ($async -match '(?m)^## Completion & result recovery\s*$')
Assert 'failure & interruption handling' ($async -match '(?m)^## Failure & interruption handling\s*$')
Assert 'safeguards preserved' ($async -match '(?m)^## Safeguards preserved\s*$')
Assert 'version caveat' ($async -match '(?m)^## Version caveat\s*$')
Assert 'limitations' ($async -match '(?m)^## Limitations\s*$')

# --- Absence regressions ---
$combined = $orch + "`n" + $readme + "`n" + $async
Assert 'no "wait for worker completion" instruction' (-not ($combined -match 'wait for worker completion'))
Assert 'no "poll for subagent results" instruction' (-not ($combined -match 'poll for subagent results'))
$positivePoll = @('poll for', 'should poll', 'must poll', 'polling for')
$badPoll = @()
foreach ($p in $positivePoll) {
    if ($combined -match [regex]::Escape($p)) { $badPoll += $p }
}
Assert 'no positive poll directives' ($badPoll.Count -eq 0) ($badPoll -join ', ')

# No new agent profile / manager session files under agents dirs.
$agentDirs = @()
$rootAgents = Join-Path $repoRoot 'agents'
if (Test-Path -LiteralPath $rootAgents) { $agentDirs += $rootAgents }
$modAgents = Join-Path (Join-Path (Join-Path $repoRoot 'modules') 'factory-agents') 'agents'
if (Test-Path -LiteralPath $modAgents) { $agentDirs += $modAgents }
$badAgentFiles = @()
foreach ($d in $agentDirs) {
    Get-ChildItem -LiteralPath $d -Filter '*.md' -ErrorAction SilentlyContinue | ForEach-Object {
        if ($_.Name -match '(?i)manager|async') { $badAgentFiles += $_.FullName }
    }
}
Assert 'no new manager/async agent profiles' ($badAgentFiles.Count -eq 0) ($badAgentFiles -join ', ')

# Depth-2 config not redefined in added files; mere references are allowed.
Assert 'no subagent_depth redefinition in new doc' (-not ($async -match 'experimental\.subagent_depth\s*[:=]'))
$testSelf = if (Test-Path -LiteralPath $PSCommandPath) { Get-Content -LiteralPath $PSCommandPath -Raw } else { '' }
Assert 'test does not redefine subagent_depth' (-not ($testSelf -match 'experimental\.subagent_depth\s*[:=]'))

# Harness engine exists in either layout (untouched by this change).
$harnessCandidates = @(
    (Join-Path (Join-Path (Join-Path $repoRoot 'orchestration') 'harness') 'harness.ps1'),
    (Join-Path (Join-Path (Join-Path (Join-Path $repoRoot 'modules') 'factory-core') 'engine') 'harness.ps1')
)
$harnessFound = @($harnessCandidates | Where-Object { Test-Path -LiteralPath $_ }).Count -gt 0
Assert 'harness.ps1 present (untouched)' $harnessFound

Write-Host ''
Write-Host ("PASS={0} FAIL={1}" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
