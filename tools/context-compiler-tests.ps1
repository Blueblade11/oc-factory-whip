#Requires -Version 7.0
# Hermetic fixture tests for tools/context-compiler.ps1 (T511, issue #667).
. (Join-Path $PSScriptRoot 't511-test-helpers.ps1')

$compiler = Join-Path $PSScriptRoot 'context-compiler.ps1'
$neverCfg = Join-Path $PSScriptRoot 'context-never-compress.json'
$tmp = New-T511TempDir 't511-compiler'
$hDir = Join-Path $tmp '.harness'
New-Item -ItemType Directory -Force -Path $hDir | Out-Null

$accept = '1. Bounded rendering active + last 20 completed; 2. Issue #667 maps to board T511; stage implementation: PASS'
$hardRule = 'Hard rule: never modify protected user config files or touch the local inference service; fail closed on OWNER-CONFLICT.'
$cmdLine = 'pwsh tools/context-compiler.ps1 -Id T511 -NoIssue'
$gitId = 'Blueblade11/oc-factory-whip @ origin/main commit 28ebdc08 (OscarOcHarness issue #667)'
$board = [ordered]@{
    version = 1
    tasks   = @([ordered]@{
        id           = 'T511'
        title        = 'Phase 1 deterministic context reduction'
        status       = 'InProgress'
        agent        = 'implementer'
        priority     = 1
        attempts     = 1
        maxAttempts  = 3
        deps         = @('T513')
        description  = 'Bound memory carriers and emit traceable context.'
        outcome      = 'Paid-token reduction without correctness regression.'
        accept       = $accept
        files        = @('tools/context-compiler.ps1', 'orchestration/harness/harness.ps1')
        notes        = "$hardRule`n$gitId`n$cmdLine"
        issue        = 667
        verification = @([ordered]@{ stage = 'implementation'; result = 'PASS'; evidence = 'tools/context-compiler-tests.ps1' })
    })
}
$boardPath = Join-Path $hDir 'tasks.json'
[System.IO.File]::WriteAllText($boardPath, ($board | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))

$ctxPath = Join-Path $hDir 'CONTEXT.md'
[System.IO.File]::WriteAllText($ctxPath, "<domain>`nPhase 1 context reduction`n</domain>`n<decisions>`nD-01: Compiler is deterministic - reversibility: reversible, rationale: cache-safe.`n</decisions>`n<canonical_refs>`ndocs/workflow/structured-context.md`n</canonical_refs>`n<code_context>`nShim + tools`n</code_context>`n<specifics>`n$accept`n</specifics>`n<deferred>`nLive runtime hooks`n</deferred>`n", (New-Object System.Text.UTF8Encoding($false)))

$decPath = Join-Path $hDir 'DECISIONS.md'
[System.IO.File]::WriteAllText($decPath, "# Decisions`n`n## D-901 - 2026-12-01 - Ancient choice`nUniqueAncientDecisionBodyDoNotCopy.`n`n## D-902 - 2026-12-02 - Recent choice`nRecentDecisionBody.`n", (New-Object System.Text.UTF8Encoding($false)))

$issueBody = "Issue #667 / board T511 acceptance criteria:`n$accept`nExact error: ACCESS-DENIED at C:\Users\<user>\.config\opencode\AGENTS.md"
$issuePath = Join-Path $tmp 'issue.md'
[System.IO.File]::WriteAllText($issuePath, $issueBody, (New-Object System.Text.UTF8Encoding($false)))

# 1. Build with hermetic issue fixture.
$r1 = Invoke-T511Script $compiler @('-Id', 'T511', '-Project', $tmp, '-IssueBodyPath', $issuePath, '-Json')
Assert-T511 'C1 compiler builds sample task (exit 0)' ($r1.Exit -eq 0) $r1.Out
$outPath = Join-Path $hDir 'evidence/context/T511/CONTEXT.md'
$idxPath = Join-Path $hDir 'evidence/context/context-index.json'
Assert-T511 'C2 CONTEXT.md and context-index.json exist' ((Test-Path -LiteralPath $outPath) -and (Test-Path -LiteralPath $idxPath))
$doc1 = [System.IO.File]::ReadAllText($outPath, [System.Text.Encoding]::UTF8)
$j1 = $r1.Out | ConvertFrom-Json
Assert-T511 'C3 status=built and JSON result present' ($j1.Status -eq 'built' -and $j1.TaskId -eq 'T511') $r1.Out

# 2. Every section carries relative source references + SHA-256.
$blocks = @('domain', 'decisions', 'canonical_refs', 'code_context', 'specifics', 'deferred')
$allBlocksOk = $true
foreach ($b in $blocks) {
    $m = [regex]::Match($doc1, "(?s)<$b>\s*(.*?)</$b>")
    if (-not $m.Success -or $m.Groups[1].Value -notmatch '<!-- source: [^\r\n]*sha256=[0-9A-F]{64}') { $allBlocksOk = $false }
}
Assert-T511 'C4 all six blocks carry source refs (relative path + sha256)' $allBlocksOk
Assert-T511 'C5 source refs are relative (no absolute drive paths)' ($doc1 -notmatch 'source: [A-Za-z]:[\\/]')
Assert-T511 'C6 no timestamp in rendered CONTEXT.md' ($doc1 -notmatch '(?i)builtAt|_Generated:|20\d\d-\d\d-\d\dT')

# 3. Provenance hashes match real file contents.
$idx = Get-Content $idxPath -Raw | ConvertFrom-Json
$entry = $idx.entries.PSObject.Properties['T511'].Value
$sha = [System.Security.Cryptography.SHA256]::Create()
$boardHash = (($sha.ComputeHash([System.IO.File]::ReadAllBytes($boardPath)) | ForEach-Object { $_.ToString('X2') }) -join '')
Assert-T511 'C7 index inputHashes keyed by tasks.json sha256' ($entry.inputHashes.'tasks.json' -eq $boardHash)
Assert-T511 'C8 index outputHash matches file sha256' ($entry.outputHash -eq $j1.OutputHash)

# 4. Determinism / invalidation.
$h1 = (Get-FileHash -LiteralPath $outPath -Algorithm SHA256).Hash
$r2 = Invoke-T511Script $compiler @('-Id', 'T511', '-Project', $tmp, '-IssueBodyPath', $issuePath, '-Json')
$h2 = (Get-FileHash -LiteralPath $outPath -Algorithm SHA256).Hash
$j2 = $r2.Out | ConvertFrom-Json
Assert-T511 'C9 repeat run with unchanged inputs is up-to-date' ($j2.Status -eq 'up-to-date' -and $h1 -eq $h2) $r2.Out
$board2 = $board | ConvertTo-Json -Depth 8
$board2 = $board2.Replace('Bound memory carriers', 'Bound memory carriers (revised)')
[System.IO.File]::WriteAllText($boardPath, $board2, (New-Object System.Text.UTF8Encoding($false)))
$r3 = Invoke-T511Script $compiler @('-Id', 'T511', '-Project', $tmp, '-IssueBodyPath', $issuePath, '-Json')
$j3 = $r3.Out | ConvertFrom-Json
$h3 = (Get-FileHash -LiteralPath $outPath -Algorithm SHA256).Hash
Assert-T511 'C10 changed input hash triggers rebuild' ($j3.Status -eq 'built' -and $h3 -ne $h2) $r3.Out
$idx3 = Get-Content $idxPath -Raw | ConvertFrom-Json
Assert-T511 'C11 index stores new input hash and output hash' ($idx3.entries.T511.inputHashes.'tasks.json' -ne $boardHash -and $idx3.entries.T511.outputHash -eq $j3.OutputHash)

# 5. Decision pointers (no duplicate decision bodies).
Assert-T511 'C12 decision pointer has relative path + line + sha' ($doc1 -match 'D-901 -> \.harness/DECISIONS\.md:\d+ sha256=[0-9A-F]{64}')
Assert-T511 'C13 decision body not duplicated in compiled context' (-not $doc1.Contains('UniqueAncientDecisionBodyDoNotCopy'))
Assert-T511 'C14 issue body passed verbatim' ($doc1.Contains($issueBody))
Assert-T511 'C18 issue-body provenance is traceable relative path (no gh:issue pseudo-URI)' ($doc1 -notmatch 'gh:issue://' -and $doc1 -match 'issue\.md sha256=[0-9A-F]{64}')

# 6. Never-compress categories survive verbatim.
$protectedLines = @($accept, $hardRule, $cmdLine, $gitId, 'stage implementation: PASS')
$missing = @($protectedLines | Where-Object { -not $doc1.Contains($_) })
Assert-T511 'C15 never-compress lines survive verbatim' ($missing.Count -eq 0) "missing=$($missing -join ' | ')"

# 7. Offline fallback warning.
$r4 = Invoke-T511Script $compiler @('-Id', 'T511', '-Project', $tmp, '-NoIssue')
$doc4 = [System.IO.File]::ReadAllText($outPath, [System.Text.Encoding]::UTF8)
Assert-T511 'C16 -NoIssue records offline warning and exits 0' ($r4.Exit -eq 0 -and $r4.Out -match 'offline fallback' -and $doc4 -match 'offline fallback') $r4.Out

# 8. Bad task id fails closed.
$r5 = Invoke-T511Script $compiler @('-Id', 'T999', '-Project', $tmp, '-NoIssue')
Assert-T511 'C17 unknown task id returns non-zero' ($r5.Exit -ne 0) $r5.Out

Finish-T511Suite
