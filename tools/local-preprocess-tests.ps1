#Requires -Version 7.0
# Hermetic fixture tests for tools/local-preprocess.ps1 (T512, issue #668).
# No network, no live resident host service, no global config edits.
# Host identity values come from tests/fixtures/host-adapter.json (T360 / #441).

$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0

function New-Tmp([string]$Name) {
    $p = Join-Path $env:TEMP ("{0}-{1}-{2}" -f $Name, $PID, [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    return $p
}
function Invoke-Script([string]$Script, [string[]]$ArgList = @()) {
    $exe = (Get-Process -Id $PID).Path
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script) + $ArgList
    $old = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = (& $exe @all 2>$null | Out-String) }
    finally { $ErrorActionPreference = $old }
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $out }
}
function Assert([string]$Name, [bool]$Cond, [string]$Detail = '') {
    if ($Cond) { $script:Pass++; Write-Host "PASS  $Name" }
    else { $script:Fail++; Write-Host "FAIL  $Name$(if ($Detail) { " - $Detail" })" }
}

$tool = Join-Path $PSScriptRoot 'local-preprocess.ps1'
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot 'tests\fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$residentModelId = ([string]$hostAdapter.models.resident -split '/')[-1]
$never = Join-Path $PSScriptRoot 'context-never-compress.json'
if (-not (Test-Path $never)) {
    $tmpNever = Join-Path ([System.IO.Path]::GetTempPath()) ("t512-never-" + [Guid]::NewGuid().ToString('N').Substring(0,8) + '.json')
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $ref = (& git -C $PSScriptRoot show worktree-implementer-k69ogs:tools/context-never-compress.json 2>$null | Out-String)
    $ErrorActionPreference = $prev
    if ($LASTEXITCODE -eq 0 -and $ref.Trim()) {
        [System.IO.File]::WriteAllText($tmpNever, ($ref -replace "`r`n","`n"), (New-Object System.Text.UTF8Encoding($false)))
        $never = $tmpNever
    } else {
        $embeddedNever = @'
{
  "version": 1,
  "task": "T511",
  "description": "Protected categories that deterministic context reduction must pass through verbatim (never truncate, paraphrase, deduplicate or summarize). Shared by tools/context-compiler.ps1 and tools/tool-output-artifact.ps1.",
  "categories": [
    {
      "id": "issue-board-mapping",
      "reason": "Issue<->board ID links are the traceability spine of the harness.",
      "patterns": [
        "(?i)\\b(issue|board|task|epic|pr)\\s*#?\\d+\\b",
        "(?i)\\bT\\d{3,4}[a-z]?\\b.{0,80}#\\d+|#\\d+.{0,80}\\bT\\d{3,4}[a-z]?\\b",
        "https?://github\\.com/[^\\s)\\]>]+/(issues|pull)/\\d+"
      ]
    },
    {
      "id": "acceptance-criteria",
      "reason": "Acceptance criteria are the verification contract; any loss is a correctness regression.",
      "patterns": [
        "(?i)^\\s*(#{1,6}\\s*)?(acceptance criteria|accept criteria|expected outcome|verification pass rate)\\b",
        "(?i)^\\s*\\d+\\.\\s+(accept|criterion|criteria|the .* must|verify )",
        "(?i)\\b(acceptance criteria|must not|shall not|non-negotiable)\\b"
      ]
    },
    {
      "id": "verify-stage-declarations",
      "reason": "Verify stage declarations and results gate completion.",
      "patterns": [
        "(?i)\\b(stage|verify|verification|complete|merge-admission|merge-readiness)\\b.{0,40}\\b(PASS|FAIL|HOLD|BLOCK|SKIP|PENDING|REQUIRED|DECLARED)\\b",
        "(?i)\\b(PASS|FAIL|HOLD|BLOCK|SKIP)\\b.{0,40}\\b(stage|verification|gate)\\b",
        "(?i)^\\s*[-*]?\\s*stage\\s+\\S+"
      ]
    },
    {
      "id": "hard-rules",
      "reason": "Hard invariants and safety rules must never be compressed.",
      "patterns": [
        "(?i)\\b(hard invariant|hard rule|never |do not |must never|fail closed|off-limits|stop-all|G[1-8]\\b|owner directive|owner-approved)\\b",
        "(?i)^\\s*\\d+\\.\\s+\\*\\*(never|do not|fail closed|hard)"
      ]
    },
    {
      "id": "decision-entries",
      "reason": "Decision entries are append-only canonical records; reference by pointer, never rewrite.",
      "patterns": [
        "^\\s*##\\s+(D-?\\d+|\\d{4}-\\d{2}-\\d{2})\\b",
        "^\\s*\\[\\d{4}-\\d{2}-\\d{2}\\]\\s*(D-?\\d+)?",
        "(?i)\\bD-\\d{2,4}\\b.{0,120}\\b(reversibility|rationale|owner|approved)\\b"
      ]
    },
    {
      "id": "git-identity",
      "reason": "PR/issue authorship and branch/commit identity matter for merge gates.",
      "patterns": [
        "(?i)\\b(Blueblade11|OscarOcHarness|origin/main|worktree-implementer-|worktree-verifier-|branch\\s*:|commit\\s*:)\\b",
        "\\b[0-9a-f]{7,40}\\b"
      ]
    },
    {
      "id": "exact-paths-commands-errors",
      "reason": "Exact paths, commands and error strings are required for reproduction.",
      "patterns": [
        "(?i)(?:^|[\\s`\"'(])(?:[A-Za-z]:\\\\[^\\s`\"')]+|\\.{0,2}/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+|\\.harness/[A-Za-z0-9_.-]+|tools/[A-Za-z0-9_.-]+\\.ps1|orchestration/[A-Za-z0-9_./-]+|docs/[A-Za-z0-9_./-]+|modules/[A-Za-z0-9_./-]+)",
        "(?i)(?:^|[\\s`\"'(])(?:pwsh|powershell(\\.exe)?|git|gh|harness\\.ps1|python|robocopy)\\s+",
        "(?i)\\b(error|exception|denied|not found|failed|exit code|access is denied|OWNER-CONFLICT|G7)\\s*[:=]?\\s*\\S+"
      ]
    }
  ]
}
'@
        [System.IO.File]::WriteAllText($tmpNever, ($embeddedNever -replace "`r`n","`n"), (New-Object System.Text.UTF8Encoding($false)))
        $never = $tmpNever
    }
}
if (-not (Test-Path $never)) { Write-Host 'SKIP: context-never-compress.json not found (T511 dependency missing)'; exit 1 }

$tmp = New-Tmp 't512-lp'
try {
    # Fixture: status loaded=false
    $statusNo = Join-Path $tmp 'status-no.json'
    [System.IO.File]::WriteAllText($statusNo, '{"loaded":false,"model":null}', (New-Object System.Text.UTF8Encoding($false)))
    # Fixture: status loaded=true
    $statusYes = Join-Path $tmp 'status-yes.json'
    [System.IO.File]::WriteAllText($statusYes, ('{"loaded":true,"model":"__MODEL__"}').Replace('__MODEL__', $residentModelId), (New-Object System.Text.UTF8Encoding($false)))
    # Chat response fixture (valid JSON content)
    $chatOk = Join-Path $tmp 'chat-ok.json'
    $chatPayload = @{
        choices = @(@{ message = @{ role = 'assistant'; content = '{"summary":"Short summary.","protected":["Acceptance criteria: keep this"]}' } })
        usage   = @{ prompt_tokens = 120; completion_tokens = 30; total_tokens = 150 }
    } | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($chatOk, $chatPayload, (New-Object System.Text.UTF8Encoding($false)))
    # Bad chat response (non-JSON content) to force fallback
    $chatBad = Join-Path $tmp 'chat-bad.json'
    $chatBadPayload = @{
        choices = @(@{ message = @{ role = 'assistant'; content = 'not json at all' } })
        usage   = @{ prompt_tokens = 10; completion_tokens = 5; total_tokens = 15 }
    } | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($chatBad, $chatBadPayload, (New-Object System.Text.UTF8Encoding($false)))

    $sourceText = @(
        'Issue #668 board T512 acceptance criteria:',
        '1. Interface spec + wrapper implemented.',
        '2. Non-blocking invocation wrapper with fallback.',
        'Hard rule: never trigger load/unload; never edit C:\Users\<user>\.config\opencode\**.',
        'Decision entry: ## D-240 - 2026-12-25 - T512 gate default OFF.',
        'Exact path: tools/context-compiler.ps1 and docs/local-preprocessing-interface.md',
        'Command: pwsh tools/local-preprocess.ps1 -Id T512 -Project .',
        'Error: ACCESS IS DENIED at C:\Users\<user>\.config\opencode\opencode.json'
    ) -join "`n"
    $srcFile = Join-Path $tmp 'source.txt'
    [System.IO.File]::WriteAllText($srcFile, $sourceText, (New-Object System.Text.UTF8Encoding($false)))
    $srcHash = (Get-FileHash -LiteralPath $srcFile -Algorithm SHA256).Hash

    # --- T1: disabled by default => skip -----------------------------------------
    $r1 = Invoke-Script $tool @('-Operation','summarize','-InFile',$srcFile,'-Id','T512','-Project',$tmp,'-NeverCompressPath',$never,'-StatusJsonPath',$statusNo,'-Json')
    $j1 = $null; try { $j1 = $r1.Out | ConvertFrom-Json } catch {}
    Assert 'T1 exits 0' ($r1.Exit -eq 0) $r1.Out
    Assert 'T1 decision=skip disabled-default-off' ($j1 -and $j1.Status -eq 'skip' -and $j1.Reason -eq 'disabled-default-off') $r1.Out
    Assert 'T1 not invoked' ($j1 -and $j1.Invoked -eq $false) $r1.Out

    # --- T2: enabled but status loaded=false => fallback --------------------------
    $r2 = Invoke-Script $tool @('-Operation','summarize','-InFile',$srcFile,'-Id','T512','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-NeverCompressPath',$never,'-StatusJsonPath',$statusNo,'-Json')
    $j2 = $null; try { $j2 = $r2.Out | ConvertFrom-Json } catch {}
    Assert 'T2 exits 0' ($r2.Exit -eq 0) $r2.Out
    Assert 'T2 decision=fallback unavailable' ($j2 -and $j2.Status -eq 'fallback' -and $j2.Reason -match 'local-model-unavailable') $r2.Out
    Assert 'T2 not invoked' ($j2 -and $j2.Invoked -eq $false) $r2.Out
    Assert 'T2 block exists' ($j2 -and (Test-Path -LiteralPath (Join-Path $tmp $j2.BlockPath))) $r2.Out

    # --- T3: enabled, loaded=true, below benefit threshold => skip ----------------
    $r3 = Invoke-Script $tool @('-Operation','summarize','-InFile',$srcFile,'-Id','T512','-Project',$tmp,'-Enabled','-MinPromptBytes','999999','-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatOk,'-Json')
    $j3 = $null; try { $j3 = $r3.Out | ConvertFrom-Json } catch {}
    Assert 'T3 exits 0' ($r3.Exit -eq 0) $r3.Out
    Assert 'T3 skip below-benefit-threshold' ($j3 -and $j3.Status -eq 'skip' -and $j3.Reason -eq 'below-benefit-threshold') $r3.Out
    Assert 'T3 not invoked' ($j3 -and $j3.Invoked -eq $false) $r3.Out

    # --- T4: budget exceeded => skip ---------------------------------------------
    $budgetDir = Join-Path $tmp '.harness/evidence/preprocess/T512B'
    New-Item -ItemType Directory -Force -Path $budgetDir | Out-Null
    $budgetFile = Join-Path $budgetDir 'budget.json'
    [System.IO.File]::WriteAllText($budgetFile, '{"calls":3,"tokens":9999}', (New-Object System.Text.UTF8Encoding($false)))
    $r4 = Invoke-Script $tool @('-Operation','summarize','-InFile',$srcFile,'-Id','T512B','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-MaxCallsPerTask','3','-BudgetFile',$budgetFile,'-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatOk,'-Json')
    $j4 = $null; try { $j4 = $r4.Out | ConvertFrom-Json } catch {}
    Assert 'T4 exits 0' ($r4.Exit -eq 0) $r4.Out
    Assert 'T4 skip budget-calls-exceeded' ($j4 -and $j4.Status -eq 'skip' -and $j4.Reason -eq 'budget-calls-exceeded') $r4.Out
    Assert 'T4 not invoked' ($j4 -and $j4.Invoked -eq $false) $r4.Out

    # --- T5: enabled + loaded + above threshold + budget ok => invoke -------------
    $outDir5 = Join-Path $tmp 'out5'
    $r5 = Invoke-Script $tool @('-Operation','summarize','-InFile',$srcFile,'-Id','T512','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-MaxCallsPerTask','5','-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatOk,'-OutDir',$outDir5,'-Json')
    $j5 = $null; try { $j5 = $r5.Out | ConvertFrom-Json } catch {}
    Assert 'T5 exits 0' ($r5.Exit -eq 0) $r5.Out
    Assert 'T5 decision=invoke' ($j5 -and $j5.Status -eq 'invoke' -and $j5.Invoked -eq $true) $r5.Out
    Assert 'T5 tokens accounted' ($j5 -and $j5.LocalTokensTotal -eq 150) $r5.Out
    $block5 = if ($j5) { [System.IO.File]::ReadAllText((Join-Path $tmp $j5.BlockPath), [System.Text.Encoding]::UTF8) } else { '' }
    Assert 'T5 block has appended markers' ($block5.Contains('T512 PREPROCESS APPENDED BLOCK') -and $block5.Contains('END T512 PREPROCESS APPENDED BLOCK')) $r5.Out
    Assert 'T5 block has source sha256' ($block5.Contains($srcHash)) $r5.Out
    $tele5 = if ($j5) { Join-Path $tmp $j5.TelemetryPath } else { '' }
    Assert 'T5 telemetry JSONL exists' ($tele5 -and (Test-Path -LiteralPath $tele5)) $r5.Out

    # --- T6: timeout/error invoke => fallback -------------------------------------
    # Use a HttpPostOverride that throws to simulate timeout/error (passed as scriptblock via harness).
    $outDir6 = Join-Path $tmp 'out6'
    $budget6 = Join-Path $tmp 'budget6.json'
    $h6 = Join-Path $tmp 'h6.ps1'
    $h6c = @"
`$ErrorActionPreference = 'Stop'
`$r = & '$tool' -Operation summarize -InFile '$srcFile' -Id T512T -Project '$tmp' -Enabled -MinPromptBytes 1 -NeverCompressPath '$never' -StatusJsonPath '$statusYes' -OutDir '$outDir6' -BudgetFile '$budget6' -Json -HttpPostOverride { param(`$u,`$b) throw 'simulated-timeout' }
`$r
"@
    [System.IO.File]::WriteAllText($h6, $h6c, (New-Object System.Text.UTF8Encoding($false)))
    $r6b = Invoke-Script $h6 @()
    $j6 = $null; try { $j6 = $r6b.Out | ConvertFrom-Json } catch {}
    Assert 'T6 timeout fallback exits 0' ($r6b.Exit -eq 0) $r6b.Out
    Assert 'T6 decision=fallback on invoke error' ($j6 -and $j6.Status -eq 'fallback' -and $j6.Reason -match 'invoke-error') $r6b.Out
    $b6 = if (Test-Path $budget6) { Get-Content $budget6 -Raw | ConvertFrom-Json } else { $null }
    Assert 'T6 budget call charged on timeout/error' ($b6 -and [int]$b6.calls -eq 1) "calls=$($b6.calls)"

    # --- T7: fidelity zero-loss (marker-style) ------------------------------------
    $markerText = @(
        'Issue #668 board T512 maps to epic #658.',
        'Scope statement: must not expand scope beyond tools/local-preprocess.ps1 and docs/local-preprocessing-interface.md.',
        'Acceptance criteria: 1) Interface spec + wrapper implemented.',
        'Hard rule: never trigger load/unload; never edit C:\Users\<user>\.config\opencode\**.',
        '## D-240 - 2026-12-25 - T512 gate default OFF (owner-approved).',
        'stage implementation: PASS [evidence: tools/local-preprocess-tests.ps1]',
        'Exact path: tools/context-compiler.ps1',
        'Command: pwsh tools/syntax-guard.ps1 -Root . -Recurse',
        'Error: ACCESS IS DENIED at C:\Users\<user>\.config\opencode\opencode.json',
        'Repo: Blueblade11/oc-factory-whip commit c24ef6cb origin/main'
    ) -join "`n"
    $markerFile = Join-Path $tmp 'markers.txt'
    [System.IO.File]::WriteAllText($markerFile, $markerText, (New-Object System.Text.UTF8Encoding($false)))
    $outDir7 = Join-Path $tmp 'out7'
    $r7 = Invoke-Script $tool @('-Operation','extract-constraints','-InFile',$markerFile,'-Id','T512F','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatOk,'-OutDir',$outDir7,'-Json')
    $j7 = $null; try { $j7 = $r7.Out | ConvertFrom-Json } catch {}
    $block7 = if ($j7) { [System.IO.File]::ReadAllText((Join-Path $tmp $j7.BlockPath), [System.Text.Encoding]::UTF8) } else { '' }
    $markers = @(
        'Issue #668 board T512 maps to epic #658.',
        'Scope statement: must not expand scope beyond tools/local-preprocess.ps1 and docs/local-preprocessing-interface.md.',
        'Acceptance criteria: 1) Interface spec + wrapper implemented.',
        'Hard rule: never trigger load/unload; never edit C:\Users\<user>\.config\opencode\**.',
        '## D-240 - 2026-12-25 - T512 gate default OFF (owner-approved).',
        'stage implementation: PASS [evidence: tools/local-preprocess-tests.ps1]',
        'Exact path: tools/context-compiler.ps1',
        'Command: pwsh tools/syntax-guard.ps1 -Root . -Recurse',
        'Error: ACCESS IS DENIED at C:\Users\<user>\.config\opencode\opencode.json',
        'Blueblade11/oc-factory-whip commit c24ef6cb origin/main'
    )
    $missing = @($markers | Where-Object { -not $block7.Contains($_) })
    Assert 'T7 exits 0' ($r7.Exit -eq 0) $r7.Out
    Assert 'T7 fidelity zero-loss (all markers verbatim in appended block)' ($missing.Count -eq 0) ("missing=$($missing -join ' || ')")
    # Also confirm originals untouched
    $markerAfter = [System.IO.File]::ReadAllText($markerFile, [System.Text.Encoding]::UTF8)
    Assert 'T7 original unchanged' ($markerAfter -eq $markerText)

    # --- T8: appended-block invariant ---------------------------------------------
    Assert 'T8 block starts/ends markers' ($block7.Contains('<!-- T512 PREPROCESS APPENDED BLOCK') -and $block7.Contains('<!-- END T512 PREPROCESS APPENDED BLOCK -->')) 
    $markerHash = (Get-FileHash -LiteralPath $markerFile -Algorithm SHA256).Hash
    Assert 'T8 block carries source sha256' ($block7.Contains($markerHash))
    $j7obj = (Get-Content (Join-Path $tmp $j7.JsonPath) -Raw | ConvertFrom-Json)
    Assert 'T8 json has never_compress.protected_verbatim' ($j7obj.never_compress.protected_count -gt 0) 

    # --- T9: cache-prefix discipline (stable prefix unchanged) ---------------------
    $prefix = Join-Path $tmp 'stable-prefix.txt'
    $prefixText = "STABLE SYSTEM PREFIX`nDO NOT TOUCH`n"
    [System.IO.File]::WriteAllText($prefix, $prefixText, (New-Object System.Text.UTF8Encoding($false)))
    $prefixHashBefore = (Get-FileHash -LiteralPath $prefix -Algorithm SHA256).Hash
    $outDir9 = Join-Path $tmp 'out9'
    $r9 = Invoke-Script $tool @('-Operation','summarize','-InFile',$srcFile,'-Id','T512P','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatOk,'-OutDir',$outDir9,'-Json')
    $prefixHashAfter = (Get-FileHash -LiteralPath $prefix -Algorithm SHA256).Hash
    Assert 'T9 stable prefix unchanged' ($prefixHashBefore -eq $prefixHashAfter)
    Assert 'T9 output is separate appended block file' ($r9.Exit -eq 0 -and $r9.Out -match 'out9') $r9.Out

    # --- T10: extract-constraints deterministic schema -----------------------------
    $outDir10 = Join-Path $tmp 'out10'
    $r10 = Invoke-Script $tool @('-Operation','extract-constraints','-InFile',$srcFile,'-Id','T512E','-Project',$tmp,'-NeverCompressPath',$never,'-StatusJsonPath',$statusNo,'-OutDir',$outDir10,'-Json')
    $j10 = $null; try { $j10 = $r10.Out | ConvertFrom-Json } catch {}
    $j10obj = if ($j10) { Get-Content (Join-Path $tmp $j10.JsonPath) -Raw | ConvertFrom-Json } else { $null }
    Assert 'T10 extract-constraints exits 0' ($r10.Exit -eq 0) $r10.Out
    Assert 'T10 schema is t512.constraints.v1' ($j10obj -and $j10obj.result.schema -eq 't512.constraints.v1') $r10.Out
    Assert 'T10 has acceptance_criteria entries' ($j10obj -and $j10obj.result.acceptance_criteria.Count -ge 1) $r10.Out
    Assert 'T10 has issue_board_mapping entries' ($j10obj -and $j10obj.result.issue_board_mapping.Count -ge 1) $r10.Out
    Assert 'T10 has hard_rules entries' ($j10obj -and $j10obj.result.hard_rules.Count -ge 1) $r10.Out

    # --- T11: status probe error => fallback (fail closed) ------------------------
    $h11 = Join-Path $tmp 'h11.ps1'
    $h11c = @"
`$ErrorActionPreference = 'Stop'
`$r = & '$tool' -Operation summarize -InFile '$srcFile' -Id T512H -Project '$tmp' -Enabled -MinPromptBytes 1 -NeverCompressPath '$never' -OutDir (Join-Path '$tmp' 'out11') -Json -HttpGetOverride { param(`$u) throw 'connection-refused' }
`$r
"@
    [System.IO.File]::WriteAllText($h11, $h11c, (New-Object System.Text.UTF8Encoding($false)))
    $r11 = Invoke-Script $h11 @()
    $j11 = $null; try { $j11 = $r11.Out | ConvertFrom-Json } catch {}
    Assert 'T11 status error => fallback' ($j11 -and $j11.Status -eq 'fallback' -and $j11.Reason -match 'local-model-unavailable') $r11.Out

    # --- T12: budget increments on invoke -----------------------------------------
    $outDir12 = Join-Path $tmp 'out12'
    $budget12 = Join-Path $tmp 'budget12.json'
    $r12b = Invoke-Script $tool @('-Operation','summarize','-InFile',$srcFile,'-Id','T512Z','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-MaxCallsPerTask','5','-BudgetFile',$budget12,'-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatOk,'-OutDir',$outDir12,'-Json')
    $j12 = $null; try { $j12 = $r12b.Out | ConvertFrom-Json } catch {}
    $b12 = Get-Content $budget12 -Raw | ConvertFrom-Json
    Assert 'T12 budget file written' (Test-Path -LiteralPath $budget12)
    Assert 'T12 calls incremented' ([int]$b12.calls -ge 1) "calls=$($b12.calls)"
    Assert 'T12 tokens incremented' ([int]$b12.tokens -ge 150) "tokens=$($b12.tokens)"

    # --- T13: model non-JSON response => deterministic fallback -------------------
    $outDir13 = Join-Path $tmp 'out13'
    $r13 = Invoke-Script $tool @('-Operation','summarize','-InFile',$srcFile,'-Id','T512NJ','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatBad,'-OutDir',$outDir13,'-Json')
    $j13 = $null; try { $j13 = $r13.Out | ConvertFrom-Json } catch {}
    Assert 'T13 non-json model response => fallback' ($j13 -and $j13.Status -eq 'fallback' -and $j13.Reason -match 'model-response-not-json') $r13.Out

    # --- T14: classify deterministic schema ---------------------------------------
    $outDir14 = Join-Path $tmp 'out14'
    $r14 = Invoke-Script $tool @('-Operation','classify','-InFile',$srcFile,'-Id','T512C','-Project',$tmp,'-NeverCompressPath',$never,'-StatusJsonPath',$statusNo,'-OutDir',$outDir14,'-Json')
    $j14 = $null; try { $j14 = $r14.Out | ConvertFrom-Json } catch {}
    $j14obj = if ($j14) { Get-Content (Join-Path $tmp $j14.JsonPath) -Raw | ConvertFrom-Json } else { $null }
    Assert 'T14 classify exits 0' ($r14.Exit -eq 0) $r14.Out
    Assert 'T14 schema is t512.classify.v1' ($j14obj -and $j14obj.result.schema -eq 't512.classify.v1') $r14.Out

    # --- T15: status loaded string "false" => fail-closed fallback ----------------
    $statusFalseStr = Join-Path $tmp 'status-false-str.json'
    [System.IO.File]::WriteAllText($statusFalseStr, ('{"loaded":"false","model":"__MODEL__"}').Replace('__MODEL__', $residentModelId), (New-Object System.Text.UTF8Encoding($false)))
    $r15 = Invoke-Script $tool @('-Operation','summarize','-InFile',$srcFile,'-Id','T512SF','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-NeverCompressPath',$never,'-StatusJsonPath',$statusFalseStr,'-ChatResponsePath',$chatOk,'-OutDir',(Join-Path $tmp 'out15'),'-Json')
    $j15 = $null; try { $j15 = $r15.Out | ConvertFrom-Json } catch {}
    Assert 'T15 string false status exits 0' ($r15.Exit -eq 0) $r15.Out
    Assert 'T15 string false => fallback (fail closed)' ($j15 -and $j15.Status -eq 'fallback' -and $j15.Reason -match 'local-model-unavailable.*loaded-false') $r15.Out
    Assert 'T15 string false not invoked' ($j15 -and $j15.Invoked -eq $false) $r15.Out

    # --- T16: invoked extract-constraints valid => normalized t512.constraints.v1 -
    $chatExtract = Join-Path $tmp 'chat-extract.json'
    $chatExtractPayload = @{
        choices = @(@{ message = @{ role = 'assistant'; content = '{"acceptance_criteria":["AC1"],"hard_rules":["HR1"],"issue_board_mapping":["#668 T512"],"constraints":["C1"]}' } })
        usage   = @{ prompt_tokens = 50; completion_tokens = 20; total_tokens = 70 }
    } | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($chatExtract, $chatExtractPayload, (New-Object System.Text.UTF8Encoding($false)))
    $r16 = Invoke-Script $tool @('-Operation','extract-constraints','-InFile',$srcFile,'-Id','T512E2','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatExtract,'-OutDir',(Join-Path $tmp 'out16'),'-Json')
    $j16 = $null; try { $j16 = $r16.Out | ConvertFrom-Json } catch {}
    $j16obj = if ($j16) { Get-Content (Join-Path $tmp $j16.JsonPath) -Raw | ConvertFrom-Json } else { $null }
    Assert 'T16 invoked extract exits 0' ($r16.Exit -eq 0) $r16.Out
    Assert 'T16 decision=invoke' ($j16 -and $j16.Status -eq 'invoke' -and $j16.Invoked -eq $true) $r16.Out
    Assert 'T16 schema is t512.constraints.v1' ($j16obj -and $j16obj.result.schema -eq 't512.constraints.v1') $r16.Out
    Assert 'T16 has acceptance_criteria array' ($j16obj -and $j16obj.result.acceptance_criteria.Count -ge 1) $r16.Out
    Assert 'T16 has hard_rules array' ($j16obj -and $j16obj.result.hard_rules.Count -ge 1) $r16.Out
    Assert 'T16 has issue_board_mapping array' ($j16obj -and $j16obj.result.issue_board_mapping.Count -ge 1) $r16.Out
    Assert 'T16 has constraints array' ($j16obj -and $j16obj.result.constraints.Count -ge 1) $r16.Out
    $e16 = $j16obj.result.acceptance_criteria[0]
    Assert 'T16 entry has text/source/sha256/categories' ($e16 -and $e16.text -eq 'AC1' -and $e16.source -and $e16.sha256 -and $e16.categories.Count -ge 1) ($e16 | ConvertTo-Json -Compress)

    # --- T17: invoked extract-constraints with mismatched (summarize-shaped) => fallback
    $r17 = Invoke-Script $tool @('-Operation','extract-constraints','-InFile',$srcFile,'-Id','T512MM','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatOk,'-OutDir',(Join-Path $tmp 'out17'),'-Json')
    $j17 = $null; try { $j17 = $r17.Out | ConvertFrom-Json } catch {}
    $j17obj = if ($j17) { Get-Content (Join-Path $tmp $j17.JsonPath) -Raw | ConvertFrom-Json } else { $null }
    Assert 'T17 mismatched schema => fallback' ($j17 -and $j17.Status -eq 'fallback' -and $j17.Reason -eq 'model-response-invalid-schema') $r17.Out
    Assert 'T17 fallback result is deterministic constraints schema' ($j17obj -and $j17obj.result.schema -eq 't512.constraints.v1' -and $j17obj.result.acceptance_criteria.Count -ge 0) $r17.Out
    Assert 'T17 no raw model_output leaked as top-level result' (-not ($j17obj.result.PSObject.Properties['model_output'])) $r17.Out

    # --- T18: invoked classify valid/invalid --------------------------------------
    $chatClass = Join-Path $tmp 'chat-class.json'
    $chatClassPayload = @{ choices = @(@{ message = @{ role='assistant'; content='{"kind":"tool-output","rationale":"log lines"}' } }); usage=@{prompt_tokens=10;completion_tokens=5;total_tokens=15} } | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($chatClass, $chatClassPayload, (New-Object System.Text.UTF8Encoding($false)))
    $r18 = Invoke-Script $tool @('-Operation','classify','-InFile',$srcFile,'-Id','T512CL','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatClass,'-OutDir',(Join-Path $tmp 'out18'),'-Json')
    $j18 = $null; try { $j18 = $r18.Out | ConvertFrom-Json } catch {}
    $j18obj = if ($j18) { Get-Content (Join-Path $tmp $j18.JsonPath) -Raw | ConvertFrom-Json } else { $null }
    Assert 'T18 invoked classify valid => invoke' ($j18 -and $j18.Status -eq 'invoke') $r18.Out
    Assert 'T18 schema is t512.classify.v1' ($j18obj -and $j18obj.result.schema -eq 't512.classify.v1' -and $j18obj.result.kind -eq 'tool-output') $r18.Out
    $chatClassBad = Join-Path $tmp 'chat-class-bad.json'
    $chatClassBadPayload = @{ choices = @(@{ message = @{ role='assistant'; content='{"kind":"not-a-real-kind"}' } }); usage=@{prompt_tokens=1;completion_tokens=1;total_tokens=2} } | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($chatClassBad, $chatClassBadPayload, (New-Object System.Text.UTF8Encoding($false)))
    $r18b = Invoke-Script $tool @('-Operation','classify','-InFile',$srcFile,'-Id','T512CLB','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatClassBad,'-OutDir',(Join-Path $tmp 'out18b'),'-Json')
    $j18b = $null; try { $j18b = $r18b.Out | ConvertFrom-Json } catch {}
    Assert 'T18b invalid classify kind => fallback' ($j18b -and $j18b.Status -eq 'fallback' -and $j18b.Reason -eq 'model-response-invalid-schema') $r18b.Out

    # --- T19: invoked summarize valid => normalized t512.summary.v1 ---------------
    $r19 = Invoke-Script $tool @('-Operation','summarize','-InFile',$srcFile,'-Id','T512S','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatOk,'-OutDir',(Join-Path $tmp 'out19'),'-Json')
    $j19 = $null; try { $j19 = $r19.Out | ConvertFrom-Json } catch {}
    $j19obj = if ($j19) { Get-Content (Join-Path $tmp $j19.JsonPath) -Raw | ConvertFrom-Json } else { $null }
    Assert 'T19 invoked summarize valid => invoke' ($j19 -and $j19.Status -eq 'invoke') $r19.Out
    Assert 'T19 schema is t512.summary.v1' ($j19obj -and $j19obj.result.schema -eq 't512.summary.v1') $r19.Out
    Assert 'T19 has model_summary and head/tail' ($j19obj -and $j19obj.result.model_summary -eq 'Short summary.' -and $j19obj.result.PSObject.Properties['head']) $r19.Out

    # --- T20: FallbackPath used by extract-constraints/classify fallback ----------
    $fb = Join-Path $tmp 'fallback.txt'
    $fbText = @(
        'Acceptance criteria: fallback basis AC line.',
        'Hard rule: never trigger load/unload.',
        'Issue #668 board T512 mapping.'
    ) -join "`n"
    [System.IO.File]::WriteAllText($fb, $fbText, (New-Object System.Text.UTF8Encoding($false)))
    $r20 = Invoke-Script $tool @('-Operation','extract-constraints','-InFile',$srcFile,'-Id','T512FB','-Project',$tmp,'-NeverCompressPath',$never,'-StatusJsonPath',$statusNo,'-FallbackPath',$fb,'-OutDir',(Join-Path $tmp 'out20'),'-Json')
    $j20 = $null; try { $j20 = $r20.Out | ConvertFrom-Json } catch {}
    $j20obj = if ($j20) { Get-Content (Join-Path $tmp $j20.JsonPath) -Raw | ConvertFrom-Json } else { $null }
    $acTexts = @($j20obj.result.acceptance_criteria | ForEach-Object { $_.text })
    Assert 'T20 fallback extract used FallbackPath basis' ($acTexts -contains 'Acceptance criteria: fallback basis AC line.') ("ac=$($acTexts -join '|')")

    # --- T21: invoked extract-constraints with all-empty arrays => fail-closed fallback (T580/#764)
    $chatEmptyExtract = Join-Path $tmp 'chat-empty-extract.json'
    $chatEmptyExtractPayload = @{
        choices = @(@{ message = @{ role = 'assistant'; content = '{"acceptance_criteria":[],"hard_rules":[],"issue_board_mapping":[],"constraints":[]}' } })
        usage   = @{ prompt_tokens = 20; completion_tokens = 10; total_tokens = 30 }
    } | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($chatEmptyExtract, $chatEmptyExtractPayload, (New-Object System.Text.UTF8Encoding($false)))
    $r21 = Invoke-Script $tool @('-Operation','extract-constraints','-InFile',$srcFile,'-Id','T512EE','-Project',$tmp,'-Enabled','-MinPromptBytes','1','-NeverCompressPath',$never,'-StatusJsonPath',$statusYes,'-ChatResponsePath',$chatEmptyExtract,'-OutDir',(Join-Path $tmp 'out21'),'-Json')
    $j21 = $null; try { $j21 = $r21.Out | ConvertFrom-Json } catch {}
    $j21obj = if ($j21) { Get-Content (Join-Path $tmp $j21.JsonPath) -Raw | ConvertFrom-Json } else { $null }
    Assert 'T21 all-empty extract arrays => fallback invalid-schema' ($r21.Exit -eq 0 -and $j21 -and $j21.Status -eq 'fallback' -and $j21.Reason -eq 'model-response-invalid-schema') $r21.Out
    Assert 'T21 fallback result is deterministic constraints schema with items' ($j21obj -and $j21obj.result.schema -eq 't512.constraints.v1' -and $j21obj.result.acceptance_criteria.Count -ge 1) $r21.Out

    # --- T22: input over -MaxInputBytes => fail closed exit 2 (T580/#764)
    $r22 = Invoke-Script $tool @('-Operation','summarize','-InFile',$srcFile,'-Id','T512CAP','-Project',$tmp,'-NeverCompressPath',$never,'-MaxInputBytes','10','-OutDir',(Join-Path $tmp 'out22'),'-Json')
    $capOutDir = Join-Path $tmp 'out22'
    $capWrote = (Test-Path -LiteralPath $capOutDir) -and @(Get-ChildItem -LiteralPath $capOutDir -File).Count -gt 0
    Assert 'T22 over-cap input exits 2' ($r22.Exit -eq 2) "exit=$($r22.Exit) out=$($r22.Out)"
    Assert 'T22 over-cap input writes no block' (-not $capWrote)

}
finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "Results: $script:Pass passed, $script:Fail failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
