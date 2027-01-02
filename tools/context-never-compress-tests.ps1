#Requires -Version 7.0
# Hermetic fixture tests for tools/context-never-compress.json and the
# context-budget lint/compact entrypoints (T511, issue #667).
. (Join-Path $PSScriptRoot 't511-test-helpers.ps1')

$cfgPath = Join-Path $PSScriptRoot 'context-never-compress.json'
$artifactTool = Join-Path $PSScriptRoot 'tool-output-artifact.ps1'
$compiler = Join-Path $PSScriptRoot 'context-compiler.ps1'
$lintShim = Join-Path $PSScriptRoot 'context-budget-lint.ps1'
$lintModule = Join-Path (Split-Path -Parent $PSScriptRoot) 'modules/factory-tools/tools/context-budget-lint.ps1'
$compactShim = Join-Path $PSScriptRoot 'context-budget-compact.ps1'
$compactModule = Join-Path (Split-Path -Parent $PSScriptRoot) 'modules/factory-tools/tools/context-budget-compact.ps1'
$tmp = New-T511TempDir 't511-never'
$utf8 = New-Object System.Text.UTF8Encoding($false)

$cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$expected = @('issue-board-mapping', 'acceptance-criteria', 'verify-stage-declarations', 'hard-rules', 'decision-entries', 'git-identity', 'exact-paths-commands-errors')
$ids = @($cfg.categories | ForEach-Object { [string]$_.id })
$missing = @($expected | Where-Object { $ids -notcontains $_ })
Assert-T511 'N1 shared never-compress data defines all 7 categories' ($missing.Count -eq 0) "missing=$($missing -join ',')"

$rx = @()
$rxOk = $true
foreach ($cat in @($cfg.categories)) {
    foreach ($p in @($cat.patterns)) {
        try { $rx += [pscustomobject]@{ Id = [string]$cat.id; Regex = [regex]::new([string]$p) } }
        catch { $rxOk = $false }
    }
}
Assert-T511 'N2 every protected pattern compiles' ($rxOk -and $rx.Count -ge 15)

$samples = [ordered]@{
    'issue-board-mapping'        = 'Issue #667 -> board T511 (epic #658)'
    'acceptance-criteria'        = 'Acceptance criteria: bounded rendering must not lose correctness'
    'verify-stage-declarations'  = 'stage implementation: PASS; stage verification: PENDING'
    'hard-rules'                 = 'Hard rule: never modify C:\Users\<user>\.config\opencode\**; fail closed'
    'decision-entries'           = '## D-512 - 2026-12-25 - Deterministic context compiler'
    'git-identity'               = 'Blueblade11/oc-factory-whip origin/main 28ebdc08'
    'exact-paths-commands-errors' = 'pwsh tools/context-compiler.ps1 -Id T511 -> error: ACCESS IS DENIED at .harness/tasks.json'
}
foreach ($k in $samples.Keys) {
    $line = $samples[$k]
    $matched = @($rx | Where-Object { $_.Regex.IsMatch($line) } | ForEach-Object { $_.Id })
    Assert-T511 "N3-$k protected line matched" ($matched -contains $k) "matched=$($matched -join ',')"
}
Assert-T511 'N4 ordinary prose is not blanket-protected' (-not (@($rx | Where-Object { $_.Regex.IsMatch('the quick brown fox jumps over a lazy dog') }).Count))

# Coverage: hard invariants / human-auth / publish gate / stop-all / G7 must be protected (hard-rules).
$covSamples = @(
    'Hard invariant: never weaken active safety overlays',
    'human-auth ledger single-use target-bound grant required',
    'publish gate: owner approval before public publish',
    'stop-all: interrupt EVERY child sessionID, re-read .harness/tasks.json',
    'G7 path .github/** owner-reviewed before merge'
)
foreach ($s in $covSamples) {
    $matched = @($rx | Where-Object { $_.Regex.IsMatch($s) } | ForEach-Object { $_.Id })
    Assert-T511 "N11-coverage $s" ($matched -contains 'hard-rules') "matched=$($matched -join ',')"
}

# Wrapper passes protected lines through untouched even outside head/tail.
$filler = 1..50 | ForEach-Object { "ordinary filler line $_" }
$bigLines = @($filler[0..9]) + @($samples['acceptance-criteria'], $samples['issue-board-mapping'], $samples['hard-rules']) + @($filler[10..49])
$bigPath = Join-Path $tmp 'big.txt'
[System.IO.File]::WriteAllText($bigPath, ($bigLines -join "`n") + "`n", $utf8)
$rA = Invoke-T511Script $artifactTool @('-InFile', $bigPath, '-Project', $tmp, '-ThresholdBytes', '200', '-HeadLines', '4', '-TailLines', '4', '-Json')
$jA = $rA.Out | ConvertFrom-Json
$allProtected = @($samples.Values | Where-Object { $jA.Summary.Contains($_) })
Assert-T511 'N5 tool-output artifact preserves protected lines verbatim' ($jA.Status -eq 'artifact' -and $allProtected.Count -eq 3) $rA.Out

# Compiler passes all 7 protected categories through untouched.
$hDir = Join-Path $tmp '.harness'
New-Item -ItemType Directory -Force -Path $hDir | Out-Null
$acceptText = $samples['acceptance-criteria'] + '; ' + $samples['issue-board-mapping'] + '; ' + $samples['verify-stage-declarations'] + '; ' + $samples['hard-rules'] + '; ' + $samples['git-identity'] + '; ' + $samples['exact-paths-commands-errors']
$board = [ordered]@{
    version = 1
    tasks   = @([ordered]@{
        id = 'T511'; title = 'Never-compress check'; status = 'InProgress'; priority = 1; agent = 'implementer'
        accept = $acceptText; notes = $samples['hard-rules'] + ' | ' + $samples['git-identity']
        files = @('tools/context-compiler.ps1')
    })
}
[System.IO.File]::WriteAllText((Join-Path $hDir 'tasks.json'), ($board | ConvertTo-Json -Depth 8), $utf8)
[System.IO.File]::WriteAllText((Join-Path $hDir 'DECISIONS.md'), ("# Decisions`n`n" + $samples['decision-entries'] + "`nCanonical decision body.`n"), $utf8)
$rC = Invoke-T511Script $compiler @('-Id', 'T511', '-Project', $tmp, '-NoIssue')
$compiled = [System.IO.File]::ReadAllText((Join-Path $hDir 'evidence/context/T511/CONTEXT.md'), [System.Text.Encoding]::UTF8)
$missingProt = @($samples.Values | Where-Object { -not $compiled.Contains($_) })
Assert-T511 'N6 compiler preserves all 7 protected categories verbatim' ($rC.Exit -eq 0 -and $missingProt.Count -eq 0) "missing=$($missingProt -join ' | ')"

# Context-budget lint + compact shim parity and hermetic enforcement.
$lintRoot = Join-Path $tmp 'lint-root'
New-Item -ItemType Directory -Force -Path (Join-Path $lintRoot '.harness') | Out-Null
[System.IO.File]::WriteAllText((Join-Path $lintRoot '.harness/DECISIONS.md'), "# Decisions`n", $utf8)
$rL0 = Invoke-T511Script $lintShim @('-Root', $lintRoot, '-SkipGlobalAgents')
$rLm = Invoke-T511Script $lintModule @('-Root', $lintRoot, '-SkipGlobalAgents')
Assert-T511 'N7 lint shim forwards module output exactly' ($rL0.Exit -eq 0 -and $rL0.Out -eq $rLm.Out) $rL0.Out
[System.IO.File]::WriteAllText((Join-Path $lintRoot '.harness/PROJECT_STATE.md'), ('x' * 13000), $utf8)
$rL1 = Invoke-T511Script $lintShim @('-Root', $lintRoot, '-SkipGlobalAgents')
Assert-T511 'N8 lint fails non-zero with remediation on >12KB PROJECT_STATE' ($rL1.Exit -eq 1 -and $rL1.Out -match 'FAIL') $rL1.Out

$compactRoot = Join-Path $tmp 'compact-root'
New-Item -ItemType Directory -Force -Path (Join-Path $compactRoot '.harness') | Out-Null
$decLines = @('# Decisions', '')
for ($i = 1; $i -le 20; $i++) { $decLines += "## D-$('{0:D3}' -f $i) - 2026-01-$('{0:D2}' -f $i) - Entry $i"; $decLines += "Body $i unique text."; $decLines += '' }
$decFixture = Join-Path $compactRoot '.harness/DECISIONS.md'
[System.IO.File]::WriteAllText($decFixture, ($decLines -join "`n"), $utf8)
$rK0 = Invoke-T511Script $compactShim @('-Root', $compactRoot)
Assert-T511 'N9 compact shim dry-run leaves fixture untouched' ($rK0.Exit -eq 0 -and [System.IO.File]::ReadAllText($decFixture, [System.Text.Encoding]::UTF8) -eq ($decLines -join "`n")) $rK0.Out
$rK1 = Invoke-T511Script $compactShim @('-Root', $compactRoot, '-Apply', '-KeepRecent', '3')
$afterCompact = [System.IO.File]::ReadAllText($decFixture, [System.Text.Encoding]::UTF8)
$archAll = (Get-ChildItem (Join-Path $compactRoot '.harness/archive') -Filter 'DECISIONS-*.md' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName, [System.Text.Encoding]::UTF8) }) -join ''
Assert-T511 'N10 compact shim apply keeps index + recent and archives older verbatim' ($rK1.Exit -eq 0 -and $afterCompact.Contains('Decision index (all entries') -and $afterCompact.Contains('Body 20 unique text.') -and $archAll.Contains('Body 1 unique text.') -and -not $archAll.Contains('Body 20 unique text.')) $rK1.Out

Finish-T511Suite
