# context-budget-lint-tests.ps1 - hermetic tests for context-budget-lint.ps1
# (T312, issue #355). Temp fixtures only; the real machine config is never read
# (the global instruction-file target is always overridden or skipped).
#
# Run with either edition:
#   pwsh modules/factory-tools/tools/context-budget-lint-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/context-budget-lint-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$lintScript = Join-Path $PSScriptRoot 'context-budget-lint.ps1'
$pass = 0
$fail = 0
function Assert { param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('cbl-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Write-FixtureFile {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}
function New-Big { param([int]$Bytes, [string]$Char = 'x') return ($Char * $Bytes) }
function New-Root { param([string]$Name)
    $r = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $r | Out-Null
    return $r
}
function Invoke-Tool {
    param([string]$Script, [string[]]$ToolArgs)
    # Convert '-Name', value pairs (a bare '-Switch' becomes $true) to a
    # hashtable: named binding via hashtable splatting is honoured uniformly
    # across editions, while array splatting of parameter names is not.
    $h = @{}
    $i = 0
    while ($i -lt $ToolArgs.Count) {
        $name = $ToolArgs[$i]
        if (-not $name.StartsWith('-')) { throw "tool args must be -Name value pairs (got '$name')" }
        $i++
        if (($i -lt $ToolArgs.Count) -and -not $ToolArgs[$i].StartsWith('-')) { $h[$name.Substring(1)] = $ToolArgs[$i]; $i++ }
        else { $h[$name.Substring(1)] = $true }
    }
    $out = & $Script @h *>&1 | Out-String
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $out }
}

# A small clean fixture root used as the base for several cases.
function New-CleanFixture {
    param([string]$Name = ('repo-' + [guid]::NewGuid().ToString('N').Substring(0, 6)))
    $r = New-Root $Name
    Write-FixtureFile (Join-Path $r '.harness\DECISIONS.md') "# Decisions`n`n## D-001 - small`n"
    Write-FixtureFile (Join-Path $r '.harness\PROJECT_STATE.md') "# State`n"
    Write-FixtureFile (Join-Path $r 'docs\a.md') "# A`n"
    Write-FixtureFile (Join-Path $r 'docs\sub\b.md') "# B`n"
    return $r
}
$globalOk = Join-Path $work 'global-ok.md'
Write-FixtureFile $globalOk ('g' * 100)

try {
    # --- T01: everything within budget -> exit 0 -----------------------------
    $r = New-CleanFixture
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalOk)
    Assert 'T01 exits 0 when all targets are within budget' ($t.Exit -eq 0) "exit=$($t.Exit) out=$($t.Out)"
    Assert 'T01b reports PASS for the global file' ($t.Out -match 'PASS\s+global AGENTS\.md') $t.Out

    # --- T02: docs file over threshold -> exit 1 + remediation ---------------
    $r = New-CleanFixture
    Write-FixtureFile (Join-Path $r 'docs\big.md') (New-Big 200)
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalOk, '-DocMaxBytes', 100)
    Assert 'T02 docs over threshold exits 1' ($t.Exit -eq 1) "exit=$($t.Exit)"
    Assert 'T02b FAIL line names the target' ($t.Out -match 'FAIL\s+docs/\*\*/\*\.md') $t.Out
    Assert 'T02c remediation points at the file to edit' ($t.Out -match 'edit .*big\.md') $t.Out

    # --- T03: .harness/DECISIONS.md over the default threshold -> exit 1 -----
    $r = New-CleanFixture
    Write-FixtureFile (Join-Path $r '.harness\DECISIONS.md') (New-Big 70000)
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalOk)
    Assert 'T03 DECISIONS over the default 65536 exits 1' ($t.Exit -eq 1) "exit=$($t.Exit)"
    Assert 'T03b remediation is the compaction command' ($t.Out -match 'context-budget-compact\.ps1 -Apply') $t.Out

    # --- T04: .harness/PROJECT_STATE.md over the default threshold -----------
    $r = New-CleanFixture
    Write-FixtureFile (Join-Path $r '.harness\PROJECT_STATE.md') (New-Big 13000)
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalOk)
    Assert 'T04 PROJECT_STATE over the default 12288 exits 1' ($t.Exit -eq 1) "exit=$($t.Exit)"
    Assert 'T04b FAIL line names PROJECT_STATE' ($t.Out -match 'FAIL\s+\.harness/PROJECT_STATE\.md') $t.Out

    # --- T05: global instruction file over / absent --------------------------
    $globalBig = Join-Path $work 'global-big.md'
    Write-FixtureFile $globalBig (New-Big 200)
    $r = New-CleanFixture
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalBig, '-GlobalAgentsMaxBytes', 100)
    Assert 'T05 global file over threshold exits 1' ($t.Exit -eq 1) "exit=$($t.Exit)"
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', (Join-Path $work 'absent-global.md'))
    Assert 'T05b absent global file is skipped, not failed' ($t.Exit -eq 0 -and $t.Out -match 'SKIP\s+global AGENTS\.md') "exit=$($t.Exit) out=$($t.Out)"
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalBig, '-SkipGlobalAgents')
    Assert 'T05c -SkipGlobalAgents skips the global target' ($t.Exit -eq 0 -and $t.Out -match 'SKIP\s+global AGENTS\.md') "exit=$($t.Exit)"

    # --- T06: exclusions honoured -------------------------------------------
    $r = New-CleanFixture
    Write-FixtureFile (Join-Path $r '.harness\evidence\big.md') (New-Big 100000)
    Write-FixtureFile (Join-Path $r '.harness\journal.jsonl') (New-Big 100000)
    Write-FixtureFile (Join-Path $r '.harness\tasks.json') (New-Big 100000)
    Write-FixtureFile (Join-Path $r '.harness\TASKS.md') (New-Big 100000)
    Write-FixtureFile (Join-Path $r '.harness\DELIVERABLES.md') (New-Big 100000)
    Write-FixtureFile (Join-Path $r '.git\big.md') (New-Big 100000)
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalOk)
    Assert 'T06 excluded artifacts never count against the budget' ($t.Exit -eq 0) "exit=$($t.Exit) out=$($t.Out)"

    # --- T07: threshold override is honoured --------------------------------
    $r = New-CleanFixture
    Write-FixtureFile (Join-Path $r 'docs\small.md') (New-Big 20)
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalOk, '-DocMaxBytes', 10)
    Assert 'T07 override makes a small doc fail' ($t.Exit -eq 1) "exit=$($t.Exit)"

    # --- T08: cross-file duplicate id -> warning only -----------------------
    $r = New-CleanFixture
    Write-FixtureFile (Join-Path $r '.harness\DECISIONS.md') "# D`n`n## D-001 - in harness`n"
    Write-FixtureFile (Join-Path $r 'docs\DECISIONS.md') "# D`n`n## D-001 - in docs`n"
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalOk)
    Assert 'T08 id in both files is a warning, not a failure' ($t.Exit -eq 0) "exit=$($t.Exit) out=$($t.Out)"
    Assert 'T08b warning names the id' ($t.Out -match 'WARN.*D-001') $t.Out

    # --- T09: same id twice in one file -> failure --------------------------
    $r = New-CleanFixture
    Write-FixtureFile (Join-Path $r 'docs\DECISIONS.md') "# D`n`n## D-002 - first`n`n## D-002 - again`n"
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalOk)
    Assert 'T09 true duplicate exits 1' ($t.Exit -eq 1) "exit=$($t.Exit) out=$($t.Out)"
    Assert 'T09b duplicate reports the id' ($t.Out -match 'D-002') $t.Out

    # --- T10: prose cross-references are not duplicates ---------------------
    $r = New-CleanFixture
    Write-FixtureFile (Join-Path $r 'docs\DECISIONS.md') "# D`n`n## D-010 - base`n`n## D-011 - supersedes D-010 serving hold`n"
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalOk)
    Assert 'T10 a prose reference to D-010 is not a duplicate entry' ($t.Exit -eq 0) "exit=$($t.Exit) out=$($t.Out)"

    # --- T11: missing root -> exit 2 ---------------------------------------
    $t = Invoke-Tool $lintScript @('-Root', (Join-Path $work 'does-not-exist'))
    Assert 'T11 missing root exits 2' ($t.Exit -eq 2) "exit=$($t.Exit)"

    # --- T12: -Json output --------------------------------------------------
    $r = New-CleanFixture
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalOk, '-Json')
    $j = $null
    try { $j = $t.Out | ConvertFrom-Json } catch { $j = $null }
    Assert 'T12 -Json parses' ($null -ne $j) $t.Out
    Assert 'T12b -Json status PASS' ($null -ne $j -and $j.status -eq 'PASS')
    Assert 'T12c -Json has 4 targets' ($null -ne $j -and @($j.targets).Count -eq 4)
    Assert 'T12d -Json carries the decision-id result' ($null -ne $j -and $null -ne $j.decisionIds)

    # --- T13: non-Markdown files under docs are ignored ---------------------
    $r = New-CleanFixture
    Write-FixtureFile (Join-Path $r 'docs\huge.txt') (New-Big 50000)
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', $globalOk)
    Assert 'T13 docs/*.txt is not a target' ($t.Exit -eq 0) "exit=$($t.Exit)"

    # --- T14: empty root -> all targets skipped, exit 0 ---------------------
    $r = New-Root 'empty'
    $t = Invoke-Tool $lintScript @('-Root', $r, '-GlobalAgentsPath', (Join-Path $work 'absent-global.md'))
    Assert 'T14 empty root exits 0 with skips' ($t.Exit -eq 0 -and $t.Out -match 'SKIP\s+\.harness/DECISIONS\.md' -and $t.Out -match 'SKIP\s+docs/\*\*/\*\.md') "exit=$($t.Exit) out=$($t.Out)"

    # --- T15-T18: -ChangedOnly -BaseRef delta mode (T1020/#992) -------------
    $gr = New-Root 'gitrepo'
    Push-Location $gr
    try {
        & git init -q 2>$null | Out-Null
        & git config user.email test@example.invalid 2>$null | Out-Null
        & git config user.name test 2>$null | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $gr 'docs') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $gr '.harness') | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $gr 'config') | Out-Null
        Write-FixtureFile (Join-Path $gr 'docs\a.md') "# A`nbase"
        Write-FixtureFile (Join-Path $gr '.harness\DECISIONS.md') "# Decisions`n`n## D-001 - small`n"
        Write-FixtureFile (Join-Path $gr '.harness\PROJECT_STATE.md') "# State`n"
        Write-FixtureFile (Join-Path $gr 'config\AGENTS.md') "# Config`nshort"
        & git add -A 2>$null | Out-Null
        & git commit -qm base 2>$null | Out-Null
        $base = (& git rev-parse HEAD).Trim()

        # change a doc (on-demand) - grows
        Write-FixtureFile (Join-Path $gr 'docs\a.md') "# A`nbase`nmore text here"
        & git add -A 2>$null | Out-Null
        & git commit -qm change 2>$null | Out-Null
        $head = (& git rev-parse HEAD).Trim()

        $t = Invoke-Tool $lintScript @('-Root', $gr, '-SkipGlobalAgents', '-ChangedOnly', '-BaseRef', $base, '-Json')
        $j = $null; try { $j = $t.Out | ConvertFrom-Json } catch { $j = $null }
        Assert 'T15 changed-only exits 0 on small doc change' ($t.Exit -eq 0) "exit=$($t.Exit) out=$($t.Out)"
        Assert 'T15b json has changedMarkdown row' ($null -ne $j -and @($j.changedMarkdown).Count -ge 1) $t.Out
        $row = $null; if ($j) { $row = @($j.changedMarkdown | Where-Object { $_.path -eq 'docs/a.md' } | Select-Object -First 1) }
        Assert 'T15c delta bytes positive' ($null -ne $row -and [int]$row.delta_bytes -gt 0) $t.Out
        Assert 'T15d delta tokens reported' ($null -ne $row -and [int]$row.delta_tokens -ge 1) $t.Out
        Assert 'T15e kind is on-demand' ($null -ne $row -and $row.kind -eq 'on-demand') $t.Out

        # T16: on-demand doc over budget => WARN, exit 0 in ChangedOnly mode
        Write-FixtureFile (Join-Path $gr 'docs\a.md') (New-Big 200)
        & git add -A 2>$null | Out-Null
        & git commit -qm big 2>$null | Out-Null
        $head2 = (& git rev-parse HEAD).Trim()
        $t = Invoke-Tool $lintScript @('-Root', $gr, '-SkipGlobalAgents', '-ChangedOnly', '-BaseRef', $base, '-DocMaxBytes', 100, '-Json')
        $j = $null; try { $j = $t.Out | ConvertFrom-Json } catch { $j = $null }
        Assert 'T16 on-demand over budget warns (exit 0) in ChangedOnly' ($t.Exit -eq 0) "exit=$($t.Exit) out=$($t.Out)"
        $row = $null; if ($j) { $row = @($j.changedMarkdown | Where-Object { $_.path -eq 'docs/a.md' } | Select-Object -First 1) }
        Assert 'T16b row status WARN' ($null -ne $row -and $row.status -eq 'WARN') $t.Out

        # T17: always-loaded breach => FAIL
        Write-FixtureFile (Join-Path $gr 'config\AGENTS.md') (New-Big 200)
        & git add -A 2>$null | Out-Null
        & git commit -qm bigagents 2>$null | Out-Null
        $t = Invoke-Tool $lintScript @('-Root', $gr, '-SkipGlobalAgents', '-ChangedOnly', '-BaseRef', $base, '-GlobalAgentsMaxBytes', 100, '-Json')
        $j = $null; try { $j = $t.Out | ConvertFrom-Json } catch { $j = $null }
        Assert 'T17 always-loaded breach fails in ChangedOnly' ($t.Exit -eq 1) "exit=$($t.Exit) out=$($t.Out)"
        $row = $null; if ($j) { $row = @($j.changedMarkdown | Where-Object { $_.path -eq 'config/AGENTS.md' } | Select-Object -First 1) }
        Assert 'T17b row kind always-loaded' ($null -ne $row -and $row.kind -eq 'always-loaded') $t.Out
        Assert 'T17c row status FAIL' ($null -ne $row -and $row.status -eq 'FAIL') $t.Out

        # T18: missing BaseRef => exit 2
        $t = Invoke-Tool $lintScript @('-Root', $gr, '-SkipGlobalAgents', '-ChangedOnly')
        Assert 'T18 ChangedOnly without BaseRef exits 2' ($t.Exit -eq 2) "exit=$($t.Exit) out=$($t.Out)"
    } finally {
        Pop-Location
    }
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
