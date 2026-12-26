#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/rules-token-audit.ps1 (T523 / #682).

.DESCRIPTION
    Builds fixture project trees and fake live config trees under TEMP (no
    network, no model calls, no live config touched). Covers:
    - baseline report creation, section inventory and char/4 token estimates
    - trend vs previous structured report: >10% growth flag naming the section,
      threshold breach flag, and untouched <=10% growth
    - legacy pre-T523 report parsing (markdown table + per-event chunks line)
    - -DryRun writes nothing and prints the report; -FailOnFlags exit code
    - same-date rerun never compares against itself
    - absent live files skipped gracefully; bad -Project / -Date exit 2
    - static zero-model / zero-network / single-write assertions
    - cron registry registration (config/cron-registry.json + workflow doc)

    Run with either edition:
      pwsh -NoProfile -File tools/rules-token-audit-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/rules-token-audit-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure, 2 = setup error.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$audit = Join-Path $scriptDir 'rules-token-audit.ps1'
$repoRoot = Split-Path -Parent $scriptDir
if (-not (Test-Path -LiteralPath $audit -PathType Leaf)) {
    Write-Error "rules-token-audit.ps1 not found: $audit"
    exit 2
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('rules-token-audit-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Write-File {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-TreeSnapshot {
    param([string]$Root)
    if (-not (Test-Path -LiteralPath $Root -PathType Container)) { return '' }
    $lines = @(Get-ChildItem -LiteralPath $Root -Recurse -Force -File | ForEach-Object {
        $rel = $_.FullName.Substring($Root.Length).Replace('\', '/')
        $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
        "$rel=$hash"
    } | Sort-Object)
    return ($lines -join "`n")
}

function New-FixtureProject {
    param([string]$Name)
    $proj = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $proj | Out-Null
    Write-File (Join-Path $proj 'config\AGENTS.md') ('A' * 400)                              # ~100 tok
    Write-File (Join-Path $proj 'skills\harness-rules\SKILL.md') ('B' * 400)                 # ~100 tok
    Write-File (Join-Path $proj 'skills\harness-rules\events\stop-all.md') ('C' * 200)       # ~50 tok
    Write-File (Join-Path $proj 'skills\harness-rules\events\merge-github.md') ('D' * 120)   # ~30 tok
    Write-File (Join-Path $proj 'orchestration\harness\README.md') ('E' * 160)               # ~40 tok
    Write-File (Join-Path $proj '.harness\DECISIONS.md') ('F' * 400)                        # ~100 tok
    Write-File (Join-Path $proj '.harness\PROJECT.md') ('G' * 80)                            # ~20 tok
    Write-File (Join-Path $proj '.harness\PROJECT_STATE.md') ('H' * 160)                     # ~40 tok
    return $proj
}

function New-FakeLive {
    param([string]$Name)
    $live = Join-Path $work $Name
    Write-File (Join-Path $live 'AGENTS.md') ('L' * 400)                                     # ~100 tok
    Write-File (Join-Path $live 'skills\harness-rules\SKILL.md') ('S' * 400)                 # ~100 tok
    return $live
}

$hostExe = (Get-Process -Id $PID).Path
function Invoke-Audit {
    param(
        [string]$Project,
        [string]$OutDir = '',
        [string]$LiveAgents = '',
        [string]$LiveSkillDir = '',
        [string]$Date = '',
        [string[]]$Extra = @()
    )
    $a = @('-NoProfile', '-File', $audit, '-Project', $Project)
    if ($OutDir) { $a += @('-OutDir', $OutDir) }
    if ($LiveAgents) { $a += @('-LiveAgentsPath', $LiveAgents) }
    if ($LiveSkillDir) { $a += @('-LiveSkillDir', $LiveSkillDir) }
    if ($Date) { $a += @('-Date', $Date) }
    if ($Extra) { $a += $Extra }
    $out = (& $hostExe @a 2>&1 | Out-String -Width 4096)
    return [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out }
}

try {
    Write-Host 'rules-token-audit tests (T523 / #682):'

    # --- A. baseline report, inventory, token estimates, no live writes ---
    $projA = New-FixtureProject 'projA'
    $liveA = New-FakeLive 'liveA'
    $liveBefore = Get-TreeSnapshot $liveA
    $r = Invoke-Audit -Project $projA -LiveAgents (Join-Path $liveA 'AGENTS.md') `
        -LiveSkillDir (Join-Path $liveA 'skills\harness-rules') -Date '2026-12-20'
    $reportA = Join-Path $projA '.harness\evidence\token-audit\2026-12-20.md'
    Assert 'A1 baseline exits 0' ($r.Code -eq 0) $r.Output
    Assert 'A2 default report path under <project>/.harness/evidence/token-audit/<date>.md exists' (Test-Path -LiteralPath $reportA -PathType Leaf)
    $textA = if (Test-Path -LiteralPath $reportA) { [System.IO.File]::ReadAllText($reportA) } else { '' }
    Assert 'A3 report title has date' ($textA -match '# Daily Harness-Rules Token Audit - 2026-12-20')
    Assert 'A4 report has machine-readable token-audit-data marker' ($textA -match '<!-- token-audit-data \{.*"date":"2026-12-20".*\} -->')
    foreach ($id in @('live-agents', 'repo-agents', 'live-skill', 'repo-skill', 'event:stop-all', 'event:merge-github', 'harness-readme', 'decisions', 'project-brief', 'project-state')) {
        Assert "A5 section measured: $id" ($textA -match ('\| ' + [regex]::Escape($id) + ' \|')) $textA
    }
    Assert 'A6 total tokens = char/4 sum (~680)' ($textA -match '\| \*\*TOTAL\*\* \| all measured \| - \| 10 \| 2,720 \| ~680 \| - \| - \|') $textA
    Assert 'A7 baseline states no previous report' ($textA -match 'Previous report: none \(first measurement; baseline established\)')
    Assert 'A8 summary output carries total and report path' ($r.Output -match 'total=~680 tokens' -and $r.Output -match 'report=') $r.Output
    Assert 'A9 live config tree byte-for-byte unchanged' ($liveBefore -eq (Get-TreeSnapshot $liveA))
    $evidFilesA = @(Get-ChildItem -LiteralPath (Join-Path $projA '.harness\evidence\token-audit') -File)
    Assert 'A10 exactly one report file written' ($evidFilesA.Count -eq 1)

    # --- B. structured trend: >10% growth + threshold breach named, offload candidates ---
    $projB = New-FixtureProject 'projB'
    $liveB = New-FakeLive 'liveB'
    $rB1 = Invoke-Audit -Project $projB -LiveAgents (Join-Path $liveB 'AGENTS.md') `
        -LiveSkillDir (Join-Path $liveB 'skills\harness-rules') -Date '2026-12-20' -Extra @('-FailOnFlags')
    Assert 'B1 clean baseline with -FailOnFlags exits 0' ($rB1.Code -eq 0) $rB1.Output
    Write-File (Join-Path $liveB 'AGENTS.md') ('L' * 520)   # 130 tok, +30% vs 100
    $rB2 = Invoke-Audit -Project $projB -LiveAgents (Join-Path $liveB 'AGENTS.md') `
        -LiveSkillDir (Join-Path $liveB 'skills\harness-rules') -Date '2026-12-21' `
        -Extra @('-ResidentMaxTokens', '120')
    $reportB = Join-Path $projB '.harness\evidence\token-audit\2026-12-21.md'
    $textB = if (Test-Path -LiteralPath $reportB) { [System.IO.File]::ReadAllText($reportB) } else { '' }
    Assert 'B2 growth run exits 0 without -FailOnFlags' ($rB2.Code -eq 0) $rB2.Output
    Assert 'B3 previous report referenced' ($textB -match 'Previous report: `2026-12-20\.md` \(date 2026-12-20, structured format\)') $textB
    Assert 'B4 GROWTH flag names live-agents' ($textB -match '\*\*GROWTH\*\* `live-agents` .*~100 -> ~130 tokens \(\+30, \+30\.0%\) exceeds the 10% growth threshold') $textB
    Assert 'B5 THRESHOLD flag names live-agents' ($textB -match '\*\*THRESHOLD\*\* `live-agents` .*~130 tokens > 120 token threshold') $textB
    Assert 'B6 section status GROWTH+THRESHOLD' ($textB -match '\| live-agents \|.*\| GROWTH\+THRESHOLD \|') $textB
    Assert 'B7 trend row carries FLAG (>10%)' ($textB -match '\| live-agents \| ~100 \| ~130 \| \+30 \| \+30\.0% \| FLAG \(>10%\) \|') $textB
    Assert 'B8 offload candidates name live-agents and canonical lean core' ($textB -match '- \*\*live-agents\*\* .*config/AGENTS\.md.*-23\.1%') $textB
    $rB3 = Invoke-Audit -Project $projB -LiveAgents (Join-Path $liveB 'AGENTS.md') `
        -LiveSkillDir (Join-Path $liveB 'skills\harness-rules') -Date '2026-12-21' `
        -Extra @('-ResidentMaxTokens', '120', '-FailOnFlags')
    Assert 'B9 -FailOnFlags exits 1 when flags present' ($rB3.Code -eq 1) ($rB3.Output)

    # --- C. growth <= 10% is not flagged ---
    $projC = New-FixtureProject 'projC'
    $liveC = New-FakeLive 'liveC'
    $null = Invoke-Audit -Project $projC -LiveAgents (Join-Path $liveC 'AGENTS.md') `
        -LiveSkillDir (Join-Path $liveC 'skills\harness-rules') -Date '2026-12-20'
    Write-File (Join-Path $liveC 'AGENTS.md') ('L' * 436)   # 109 tok, +9%
    $rC = Invoke-Audit -Project $projC -LiveAgents (Join-Path $liveC 'AGENTS.md') `
        -LiveSkillDir (Join-Path $liveC 'skills\harness-rules') -Date '2026-12-21' -Extra @('-FailOnFlags')
    $textC = [System.IO.File]::ReadAllText((Join-Path $projC '.harness\evidence\token-audit\2026-12-21.md'))
    Assert 'C1 +9% growth exits 0 with -FailOnFlags' ($rC.Code -eq 0) $rC.Output
    Assert 'C2 no GROWTH flag for +9%' ($textC -notmatch '\*\*GROWTH\*\* `live-agents`') $textC
    Assert 'C3 trend row says grew (not FLAG)' ($textC -match '\| live-agents \| ~100 \| ~109 \| \+9 \| \+9\.0% \| grew \|') $textC
    Assert 'C4 flags section reports None' ($textC -match '## Flags \(>10% growth / threshold breach\)\s*\r?\n\s*- None\.') $textC

    # --- D. legacy pre-T523 report parsing (markdown table + per-event chunks line) ---
    $projD = New-FixtureProject 'projD'
    $liveD = New-FakeLive 'liveD'
    Write-File (Join-Path $liveD 'AGENTS.md') ('L' * 4000)   # 1000 tok vs legacy 856 -> +16.8%
    Write-File (Join-Path $projD 'skills\harness-rules\SKILL.md') ('B' * 200)  # 50 tok (live 100 > repo*1.1)
    $legacyDir = Join-Path $projD '.harness\evidence\token-audit'
    New-Item -ItemType Directory -Force -Path $legacyDir | Out-Null
    $legacy = @(
        '# Daily Harness-Rules Token Audit - 2026-12-19 (baseline)',
        '',
        'Method: UTF-8 char count / 4 = tokens (same method as T522 / #680).',
        '',
        '| File | Lines | Chars | Approx tokens |',
        '|---|---:|---:|---:|',
        '| LIVE/AGENTS.md (`C:\Users\Blu\.config\opencode\AGENTS.md`) | 18 | 3,425 | ~856 |',
        '| LIVE/skills/harness-rules/SKILL.md (`C:\Users\Blu\.config\opencode\skills\harness-rules\SKILL.md`) | 134 | 18,050 | ~4,513 |',
        '| Repo `skills/harness-rules/SKILL.md` @ origin/main 730aa66 (CRLF) | 133 | 18,147 | ~4,537 |',
        '| config/AGENTS.md (canonical repo copy) | 27 | 2,324 | ~581 |',
        '| `.harness/DECISIONS.md` | 849 | 186,201 | ~46,550 |',
        '',
        '## T902 post-change',
        '- Per-event chunks in `skills/harness-rules/events/`: stop-all 1,158 chars/~290 tok; merge-github 1,380 chars/~345 tok.'
    ) -join "`n"
    Write-File (Join-Path $legacyDir '2026-12-19.md') $legacy
    $rD = Invoke-Audit -Project $projD -LiveAgents (Join-Path $liveD 'AGENTS.md') `
        -LiveSkillDir (Join-Path $liveD 'skills\harness-rules') -Date '2026-12-20'
    $textD = [System.IO.File]::ReadAllText((Join-Path $projD '.harness\evidence\token-audit\2026-12-20.md'))
    Assert 'D1 legacy report parsed as previous' ($textD -match 'Previous report: `2026-12-19\.md` \(date 2026-12-19, legacy format\)') $textD
    Assert 'D2 legacy LIVE/AGENTS.md row trended (+16.8% growth flag)' ($textD -match '\*\*GROWTH\*\* `live-agents` .*~856 -> ~1,000 tokens \(\+144, \+16\.8%\)') $textD
    Assert 'D3 legacy skill row mapped (shrank)' ($textD -match '\| live-skill \| ~4,513 \| ~100 \| -4,413 \| -97\.8% \| shrank \|') $textD
    Assert 'D4 legacy per-event chunk token mapped' ($textD -match '\| event:stop-all \| ~290 \| ~50 \| -240 \| -82\.8% \| shrank \|') $textD
    Assert 'D5 legacy pending live deploy appears as offload candidate' ($textD -match '- \*\*live-skill\*\* .*T902 event-split') $textD

    # --- E. -DryRun writes nothing, prints report; FailOnFlags with DryRun ---
    $projE = New-FixtureProject 'projE'
    $liveE = New-FakeLive 'liveE'
    $beforeProjE = Get-TreeSnapshot $projE
    $beforeLiveE = Get-TreeSnapshot $liveE
    $rE = Invoke-Audit -Project $projE -LiveAgents (Join-Path $liveE 'AGENTS.md') `
        -LiveSkillDir (Join-Path $liveE 'skills\harness-rules') -Date '2026-12-20' -Extra @('-DryRun')
    Assert 'E1 DryRun exits 0' ($rE.Code -eq 0) $rE.Output
    Assert 'E2 DryRun prints marker and full report' ($rE.Output -match '\[DRY-RUN\]' -and $rE.Output -match '# Daily Harness-Rules Token Audit - 2026-12-20' -and $rE.Output -match '\| live-agents \|') $rE.Output
    Assert 'E3 DryRun project tree unchanged (no report, no dir)' ($beforeProjE -eq (Get-TreeSnapshot $projE))
    Assert 'E4 DryRun live tree unchanged' ($beforeLiveE -eq (Get-TreeSnapshot $liveE))
    $rE2 = Invoke-Audit -Project $projE -LiveAgents (Join-Path $liveE 'AGENTS.md') `
        -LiveSkillDir (Join-Path $liveE 'skills\harness-rules') -Date '2026-12-20' `
        -Extra @('-DryRun', '-FailOnFlags', '-ResidentMaxTokens', '50')
    Assert 'E5 DryRun + FailOnFlags + breach exits 1' ($rE2.Code -eq 1) $rE2.Output
    Assert 'E6 DryRun flagged run still wrote nothing' ($beforeProjE -eq (Get-TreeSnapshot $projE))

    # --- F. same-date rerun never compares against itself ---
    $projF = New-FixtureProject 'projF'
    $liveF = New-FakeLive 'liveF'
    $null = Invoke-Audit -Project $projF -LiveAgents (Join-Path $liveF 'AGENTS.md') `
        -LiveSkillDir (Join-Path $liveF 'skills\harness-rules') -Date '2026-12-20'
    Write-File (Join-Path $liveF 'AGENTS.md') ('L' * 520)   # 130 tok
    $rF = Invoke-Audit -Project $projF -LiveAgents (Join-Path $liveF 'AGENTS.md') `
        -LiveSkillDir (Join-Path $liveF 'skills\harness-rules') -Date '2026-12-20'
    $textF = [System.IO.File]::ReadAllText((Join-Path $projF '.harness\evidence\token-audit\2026-12-20.md'))
    Assert 'F1 same-date rerun exits 0' ($rF.Code -eq 0) $rF.Output
    Assert 'F2 same-date rerun reports no previous (ignores itself)' ($textF -match 'Previous report: none') $textF
    Assert 'F3 same-date rerun has no GROWTH flag and refreshes total' ($textF -notmatch '\*\*GROWTH\*\*' -and $textF -match '~710') $textF

    # --- G. absent live files skipped; bad project/date exit 2 ---
    $projG = New-FixtureProject 'projG'
    $missingLive = Join-Path $work 'no-such-live'
    $rG = Invoke-Audit -Project $projG -LiveAgents (Join-Path $missingLive 'AGENTS.md') `
        -LiveSkillDir (Join-Path $missingLive 'skills\harness-rules') -Date '2026-12-20'
    $textG = [System.IO.File]::ReadAllText((Join-Path $projG '.harness\evidence\token-audit\2026-12-20.md'))
    Assert 'G1 absent live files still exits 0' ($rG.Code -eq 0) $rG.Output
    Assert 'G2 skipped line lists absent live files' ($textG -match 'Skipped \(absent\):.*Live AGENTS\.md') $textG
    Assert 'G3 total excludes absent live files (~480 repo-only)' ($textG -match '~480') $textG
    $rG2 = Invoke-Audit -Project (Join-Path $work 'no-such-project') -Date '2026-12-20'
    Assert 'G4 missing project exits 2' ($rG2.Code -eq 2 -and $rG2.Output -match 'project root not found') $rG2.Output
    $rG3 = Invoke-Audit -Project $projG -Date '2026-13-40'
    Assert 'G5 invalid date exits 2' ($rG3.Code -eq 2 -and $rG3.Output -match '-Date') $rG3.Output

    # --- H. static zero-model / zero-network / single-write checks ---
    $scriptText = [System.IO.File]::ReadAllText($audit)
    Assert 'H1 script makes no network/model/automation calls' ($scriptText -notmatch 'Invoke-RestMethod|Invoke-WebRequest|tools\.automation|127\.0\.0\.1|api-key|Start-Process') ''
    Assert 'H2 script has exactly one WriteAllText (the dated report)' (([regex]::Matches($scriptText, 'WriteAllText')).Count -eq 1)
    Assert 'H3 script never uses Set-Content/Out-File/Remove-Item on live paths' ($scriptText -notmatch 'Set-Content|Out-File|Remove-Item')

    # --- I. cron registry registration (config/cron-registry.json + doc) ---
    $registryPath = Join-Path $repoRoot 'config\cron-registry.json'
    $docPath = Join-Path $repoRoot 'docs\workflow\cron-registry.md'
    $reg = Get-Content -LiteralPath $registryPath -Raw | ConvertFrom-Json
    $entry = @($reg.crons | Where-Object { $_.name -eq 'daily-rules-token-audit' })
    Assert 'I1 registry has daily-rules-token-audit entry exactly once' ($entry.Count -eq 1) "count=$($entry.Count)"
    if ($entry.Count -eq 1) {
        $e = $entry[0]
        Assert 'I2 cron schedule is daily 0 9 * * * (UTC)' ($e.cron -eq '0 9 * * *') "$($e.cron)"
        Assert 'I3 shell action is tools/rules-token-audit.ps1' ([string]$e.shell -match '^tools/rules-token-audit\.ps1(\s|$)') "$($e.shell)"
        Assert 'I4 entry is not a prompt action' (-not ($e.PSObject.Properties.Name -contains 'prompt')) ''
        Assert 'I5 entry records it replaces the old prompt automation' ((($e.PSObject.Properties.Name -contains 'replaces') -and $e.replaces -eq 'aut_2aac3e3d5001AD9EGAAu6z9Cgw') -or ([string]$e.note -match 'aut_2aac3e3d5001AD9EGAAu6z9Cgw')) ''
    }
    $docText = [System.IO.File]::ReadAllText($docPath)
    Assert 'I6 cron-registry.md lists the daily-rules-token-audit row and zero-token shell' ($docText -match '\| `daily-rules-token-audit` \|' -and $docText -match 'tools/rules-token-audit\.ps1') ''
    Assert 'I7 cron-registry.md mentions retiring the old prompt automation' ($docText -match 'aut_2aac3e3d5001AD9EGAAu6z9Cgw') ''
    Assert 'I8 registry shell target exists in repo' (Test-Path -LiteralPath $audit -PathType Leaf)

    Write-Host ''
    Write-Host "Results: $($script:Pass) passed, $($script:Fail) failed"
    if ($script:Fail -gt 0) { exit 1 }
    exit 0
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}
