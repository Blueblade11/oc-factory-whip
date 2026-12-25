#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/project-policy-guard.ps1 (T363, #446).

.DESCRIPTION
    Uses TEMP fixtures only - never a live project, never the machine's global
    config. Covers:

      A. opt-in: no policy file -> zero restriction (even for a windowed launch)
      B. project-local policy: required/forbidden argument enforcement,
         executable wildcard/leaf matching, .harness precedence over .factory,
         cross-project isolation and no upward lookup
      C. global isolation: a policy in the user/global config location is never
         consulted, harness-global AGENTS.md carries no process rule, and
         factory-core carries no project-specific identifier
      D. determinism: repeated calls, shuffled rule/member order and JSON output
         are identical; the decision has a fixed field set with no timestamp
      E. fail closed: invalid JSON, malformed rules, duplicate ids, unsupported
         schema and missing executable are refused/exit 2

    Run with either edition:
      pwsh tools/project-policy-guard-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/project-policy-guard-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$guard = Join-Path $PSScriptRoot 'project-policy-guard.ps1'
$hostExe = (Get-Process -Id $PID).Path
$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath $guard)) { throw "guard not found: $guard" }
. $guard

$script:Pass = 0
$script:Fail = 0
$script:Failures = @()
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else {
        $script:Fail++
        $script:Failures += $Name
        Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red
    }
}

$work = Join-Path $env:TEMP ('project-policy-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

# Exact project-local rule file for D:\new-game-project (placed by the
# orchestrator after merge; source.text is AGENTS.md lines 30-43 verbatim).
$exactProjectPolicyJson = @'
{
  "schema": 1,
  "source": {
    "path": "AGENTS.md",
    "lines": "30-43",
    "text": "### Headless-only Godot rule (owner directive 2026-12-21, project scope)\n\n**Never open a visible Godot window during automated work.** The owner is often\ngaming on the main monitor and a flashing Godot window is disruptive. This\napplies to Oscar and every sub-agent (implementer, verifier, general, explore),\non this project and in any worktree under it:\n\n- Use ONLY `Godot_v4.8-stable_win64_console.exe` with `--headless` for all\n  checks: probes, `--import`, `--check-only --script`, `--headless --quit`,\n  `--write-movie`, and boot smoke tests.\n- Do NOT launch `Godot_v4.8-stable_win64.exe` (the non-console binary) unless\n  it is also invoked with `--headless`; never launch it windowed.\n- Do NOT run `--editor` (the editor GUI can flash on screen) as part of any\n  automated verification. Headless import/check-only replaces it."
  },
  "rules": [
    {
      "id": "godot-headless-only",
      "executables": [
        "Godot_v4.8-stable_win64*.exe"
      ],
      "requireArgs": [
        "--headless"
      ],
      "forbidArgs": [
        "--editor"
      ],
      "reason": "Headless-only Godot rule (owner directive 2026-12-21, project scope): never open a visible Godot window during automated work."
    }
  ]
}
'@

function New-ProjectFixture {
    # Temp project directory, optionally carrying a policy file in a given
    # project-local area (.harness or .factory).
    param(
        [string]$Name,
        [string]$PolicyJson = $null,
        [string]$Area = '.harness'
    )
    $root = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    if (-not [string]::IsNullOrEmpty($PolicyJson)) {
        $areaDir = Join-Path $root $Area
        New-Item -ItemType Directory -Force -Path $areaDir | Out-Null
        Set-Content -LiteralPath (Join-Path $areaDir 'project-policy.json') -Value $PolicyJson -Encoding ASCII
    }
    return $root
}

function Get-GuardDecision {
    param(
        [string]$ProjRoot = '',
        [string]$ExeName = '',
        [string[]]$LaunchArgs = @(),
        $PolicyContent = $null
    )
    return Get-ProjectPolicyDecision -ProjectPath $ProjRoot -Executable $ExeName -Arguments $LaunchArgs -Policy $PolicyContent
}

function Invoke-GuardCli {
    # Child-process invocation so exit codes are the real CLI contract.
    param(
        [string]$ProjRoot = '',
        [string]$ExeName = '',
        [string[]]$LaunchArgs = @(),
        [switch]$AsJson
    )
    $allArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guard)
    if (-not [string]::IsNullOrEmpty($ProjRoot)) { $allArgs += @('-Project', $ProjRoot) }
    if (-not [string]::IsNullOrEmpty($ExeName)) { $allArgs += @('-Executable', $ExeName) }
    $tokens = @($LaunchArgs)
    if ($tokens.Count -gt 1) {
        throw 'Invoke-GuardCli supports one CLI token at a time (multi-token arrays are covered by the pure function)'
    }
    if ($tokens.Count -eq 1) { $allArgs += @('-Arguments', $tokens[0]) }
    if ($AsJson) { $allArgs += '-Json' }
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $hostExe @allArgs 2>&1
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $saved }
    $text = (@($out) | ForEach-Object { [string]$_ }) -join "`n"
    return [pscustomobject]@{ ExitCode = $code; Text = $text }
}

function ConvertTo-DecisionJson {
    param($Decision)
    return ($Decision | ConvertTo-Json -Depth 8 -Compress)
}

$windowedExe = 'Godot_v4.8-stable_win64.exe'
$consoleExe = 'Godot_v4.8-stable_win64_console.exe'
$cleanProject = New-ProjectFixture 'clean'
$godotProject = New-ProjectFixture 'godot' -PolicyJson $exactProjectPolicyJson
$godotFactoryProject = New-ProjectFixture 'godot-factory' -PolicyJson $exactProjectPolicyJson -Area '.factory'

try {
    # ========================================================================
    Write-Host 'A. opt-in: no policy file means zero restriction'
    $d = Get-GuardDecision -ProjRoot $cleanProject -ExeName $windowedExe
    Assert 'A1 windowed launch in a project without a policy is allowed' ($d.decision -eq 'allow') "decision=$($d.decision)"
    Assert 'A2 no policy path is resolved' ($null -eq (Get-ProjectPolicyPath -ProjectPath $cleanProject))
    Assert 'A3 policyLoaded is false without a policy file' (-not $d.policyLoaded)
    $d = Get-GuardDecision -ProjRoot $cleanProject -ExeName 'notepad.exe' -LaunchArgs @('--anything')
    Assert 'A4 other executables are unrestricted too' ($d.decision -eq 'allow')
    $r = Invoke-GuardCli -ProjRoot $cleanProject -ExeName $windowedExe
    Assert 'A5 CLI allows a windowed launch without a policy (exit 0)' ($r.ExitCode -eq 0) "exit=$($r.ExitCode)"
    $d = Get-GuardDecision -ExeName $windowedExe -PolicyContent @{ schema = 1; rules = @() }
    Assert 'A6 an injected empty policy allows' ($d.decision -eq 'allow')

    # ========================================================================
    Write-Host 'B. project-local rule file enforces the launch constraints'
    $d = Get-GuardDecision -ProjRoot $godotProject -ExeName $windowedExe
    Assert 'B1 windowed non-console launch is refused' ($d.decision -eq 'refuse') "decision=$($d.decision)"
    Assert 'B2 refusal reports the missing required arg' (@($d.missingArgs) -contains '--headless') "missing=$(@($d.missingArgs) -join ',')"
    Assert 'B3 refusal names the matching rule' (@($d.matchedRules) -contains 'godot-headless-only')
    $d = Get-GuardDecision -ProjRoot $godotProject -ExeName $windowedExe -LaunchArgs @('--headless')
    Assert 'B4 --headless is allowed' ($d.decision -eq 'allow') "decision=$($d.decision)"
    $d = Get-GuardDecision -ProjRoot $godotProject -ExeName $consoleExe
    Assert 'B5 console binary without --headless is refused' ($d.decision -eq 'refuse')
    $d = Get-GuardDecision -ProjRoot $godotProject -ExeName $consoleExe -LaunchArgs @('--headless', '--quit')
    Assert 'B6 console binary with --headless is allowed' ($d.decision -eq 'allow')
    $d = Get-GuardDecision -ProjRoot $godotProject -ExeName $windowedExe -LaunchArgs @('--headless', '--editor')
    Assert 'B7 --editor is refused even with --headless' ($d.decision -eq 'refuse')
    Assert 'B8 present forbidden arg is reported' (@($d.presentForbiddenArgs) -contains '--editor')
    $d = Get-GuardDecision -ProjRoot $godotProject -ExeName 'notepad.exe' -LaunchArgs @('--editor')
    Assert 'B9 unrelated executables are not restricted' ($d.decision -eq 'allow')
    $d = Get-GuardDecision -ProjRoot $godotProject -ExeName 'C:\Tools\Godot\Godot_v4.8-stable_win64.exe'
    Assert 'B10 a full executable path matches on the leaf name' ($d.decision -eq 'refuse')
    $d = Get-GuardDecision -ProjRoot $godotProject -ExeName 'godot_v4.8-stable_win64.EXE'
    Assert 'B11 executable matching is case-insensitive' ($d.decision -eq 'refuse')
    $d = Get-GuardDecision -ProjRoot $godotProject -ExeName $windowedExe -LaunchArgs @('--HEADLESS')
    Assert 'B12 argument matching is case-sensitive (fail closed)' ($d.decision -eq 'refuse')
    $r = Invoke-GuardCli -ProjRoot $godotProject -ExeName $windowedExe
    Assert 'B13 CLI refuses a windowed launch (exit 1)' ($r.ExitCode -eq 1) "exit=$($r.ExitCode)"
    $r = Invoke-GuardCli -ProjRoot $godotProject -ExeName $windowedExe -LaunchArgs @('--headless')
    Assert 'B14 CLI allows --headless (exit 0)' ($r.ExitCode -eq 0) "exit=$($r.ExitCode)"
    $r = Invoke-GuardCli -ProjRoot $godotProject -ExeName $windowedExe -LaunchArgs @('--editor') -AsJson
    $parsed = $null
    try { $parsed = $r.Text | ConvertFrom-Json } catch { $parsed = $null }
    Assert 'B15 CLI JSON refuses --editor and reports it' ($r.ExitCode -eq 1 -and $null -ne $parsed -and @($parsed.presentForbiddenArgs) -contains '--editor' -and @($parsed.missingArgs) -contains '--headless') "exit=$($r.ExitCode) text=$($r.Text)"
    $d = Get-GuardDecision -ProjRoot $godotFactoryProject -ExeName $windowedExe
    Assert 'B16 .factory/project-policy.json is honoured when .harness has none' ($d.decision -eq 'refuse')
    $precedenceProject = New-ProjectFixture 'precedence' -PolicyJson '{ "schema": 1, "rules": [ { "id": "factory-rule", "executables": ["Godot*.exe"], "requireArgs": ["--factory-only"] } ] }' -Area '.factory'
    New-Item -ItemType Directory -Force -Path (Join-Path $precedenceProject '.harness') | Out-Null
    Set-Content -LiteralPath (Join-Path $precedenceProject '.harness\project-policy.json') -Value $exactProjectPolicyJson -Encoding ASCII
    $d = Get-GuardDecision -ProjRoot $precedenceProject -ExeName $windowedExe
    Assert 'B17 .harness wins over .factory' ((@($d.matchedRules) -contains 'godot-headless-only') -and -not (@($d.matchedRules) -contains 'factory-rule')) "matched=$(@($d.matchedRules) -join ',')"
    $d = Get-GuardDecision -ProjRoot $cleanProject -ExeName $windowedExe
    Assert 'B18 another project policy does not leak into this project' ($d.decision -eq 'allow')
    $subDir = Join-Path $godotProject 'sub\dir'
    New-Item -ItemType Directory -Force -Path $subDir | Out-Null
    $d = Get-GuardDecision -ProjRoot $subDir -ExeName $windowedExe
    Assert 'B19 no upward lookup from a subdirectory' ($d.decision -eq 'allow')

    # ========================================================================
    Write-Host 'C. global isolation: rules are project-local only'
    $savedUserProfile = $env:USERPROFILE
    try {
        $fakeHome = Join-Path $work 'fake-home'
        $fakeGlobalDir = Join-Path $fakeHome '.config\opencode'
        New-Item -ItemType Directory -Force -Path $fakeGlobalDir | Out-Null
        Set-Content -LiteralPath (Join-Path $fakeGlobalDir 'project-policy.json') -Value $exactProjectPolicyJson -Encoding ASCII
        $env:USERPROFILE = $fakeHome
        $r = Invoke-GuardCli -ProjRoot $cleanProject -ExeName $windowedExe
        Assert 'C1 user/global config location is never consulted' ($r.ExitCode -eq 0) "exit=$($r.ExitCode)"
    }
    finally { $env:USERPROFILE = $savedUserProfile }
    $globalAgentsFiles = @(
        (Join-Path $repoRoot 'config\AGENTS.md'),
        (Join-Path $repoRoot 'modules\factory-config\config\AGENTS.md')
    )
    foreach ($p in $globalAgentsFiles) {
        $label = $p.Substring($repoRoot.Length).TrimStart('\')
        Assert "C2 $label exists" (Test-Path -LiteralPath $p)
        $text = ''
        if (Test-Path -LiteralPath $p) { $text = [System.IO.File]::ReadAllText($p) }
        # Global AGENTS may carry a generic overlay pointer (skill name) but must NOT
        # carry a project-specific Godot process rule or binary identifier (#703 / T537:
        # the 2026-12-24 lift note made the old blanket "no godot/headless" assertion stale).
        Assert "C2 $label carries no project-specific Godot binary identifier" (-not ($text -match '(?i)Godot_v4\.8-stable'))
        Assert "C2 $label carries no inline headless process directive" (-not ($text -match '(?i)Never open a visible Godot window|--headless\s+for all'))
    }
    $coreRoot = Join-Path $repoRoot 'modules\factory-core'
    $coreHits = @()
    if (Test-Path -LiteralPath $coreRoot) {
        foreach ($f in @(Get-ChildItem -LiteralPath $coreRoot -Recurse -File -ErrorAction SilentlyContinue)) {
            try {
                $text = [System.IO.File]::ReadAllText($f.FullName)
                if ($text -match '(?i)godot') { $coreHits += $f.FullName.Substring($repoRoot.Length) }
            }
            catch { }
        }
    }
    Assert 'C3 factory-core carries no Godot identifier' ($coreHits.Count -eq 0) ($coreHits -join ', ')
    $guardText = [System.IO.File]::ReadAllText($guard)
    Assert 'C4 the guard itself stays generic (no Godot identifier)' (-not ($guardText -match '(?i)godot'))

    # ========================================================================
    Write-Host 'D. determinism: no clock, no ordering dependence'
    $ruleOne = @{ id = 'aaa-one'; executables = @('App.exe'); requireArgs = @('--zeta', '--alpha') }
    $ruleTwo = @{ id = 'bbb-two'; executables = @('App.exe'); forbidArgs = @('--two') }
    $forward = @{ schema = 1; rules = @($ruleOne, $ruleTwo) }
    $reverse = @{ schema = 1; rules = @($ruleTwo, $ruleOne) }
    $d1 = Get-GuardDecision -ProjRoot $cleanProject -ExeName 'App.exe' -LaunchArgs @('--two') -PolicyContent $forward
    $d2 = Get-GuardDecision -ProjRoot $cleanProject -ExeName 'App.exe' -LaunchArgs @('--two') -PolicyContent $reverse
    $j1 = ConvertTo-DecisionJson $d1
    $j2 = ConvertTo-DecisionJson $d2
    Assert 'D1 shuffled rule order yields an identical decision' ($j1 -eq $j2)
    Assert 'D2 repeated evaluation is identical' ($j1 -eq (ConvertTo-DecisionJson (Get-GuardDecision -ProjRoot $cleanProject -ExeName 'App.exe' -LaunchArgs @('--two') -PolicyContent $forward)))
    Assert 'D3 matched rules are id-sorted' ((@($d1.matchedRules) -join ',') -eq 'aaa-one,bbb-two') "matched=$(@($d1.matchedRules) -join ',')"
    Assert 'D4 required args are ordinal-sorted' ((@($d1.requiredArgs) -join ',') -eq '--alpha,--zeta') "required=$(@($d1.requiredArgs) -join ',')"
    Assert 'D5 missing args are ordinal-sorted' ((@($d1.missingArgs) -join ',') -eq '--alpha,--zeta') "missing=$(@($d1.missingArgs) -join ',')"
    $ruleShuffledMembers = @{ id = 'aaa-one'; executables = @('App.exe'); requireArgs = @('--alpha', '--zeta') }
    $d3 = Get-GuardDecision -ProjRoot $cleanProject -ExeName 'App.exe' -LaunchArgs @('--two') -PolicyContent @{ schema = 1; rules = @($ruleShuffledMembers, $ruleTwo) }
    Assert 'D6 shuffled requireArgs yields an identical decision' ($j1 -eq (ConvertTo-DecisionJson $d3))
    $expectedFields = @('schema', 'decision', 'executable', 'arguments', 'projectPath', 'policyPath', 'policyLoaded', 'matchedRules', 'requiredArgs', 'missingArgs', 'forbiddenArgs', 'presentForbiddenArgs', 'reasons', 'error')
    $actualFields = @($d1.PSObject.Properties.Name)
    $extraFields = @($actualFields | Where-Object { $expectedFields -notcontains $_ })
    $absentFields = @($expectedFields | Where-Object { $actualFields -notcontains $_ })
    Assert 'D7 decision has exactly the documented fields' ($extraFields.Count -eq 0 -and $absentFields.Count -eq 0) "extra=$($extraFields -join ',') absent=$($absentFields -join ',')"
    Assert 'D8 decision JSON carries no timestamp' (-not ($j1 -match '\d{4}-\d{2}-\d{2}T\d{2}:\d{2}'))
    $r1 = Invoke-GuardCli -ProjRoot $godotProject -ExeName $windowedExe -AsJson
    $r2 = Invoke-GuardCli -ProjRoot $godotProject -ExeName $windowedExe -AsJson
    Assert 'D9 CLI JSON output is byte-identical across runs' ($r1.Text -eq $r2.Text)

    # ========================================================================
    Write-Host 'E. fail closed on bad policy or usage'
    $badJsonProject = New-ProjectFixture 'bad-json' -PolicyJson '{ "schema": 1, "rules": [ '
    $r = Invoke-GuardCli -ProjRoot $badJsonProject -ExeName $windowedExe -AsJson
    $parsed = $null
    try { $parsed = $r.Text | ConvertFrom-Json } catch { $parsed = $null }
    Assert 'E1 invalid policy JSON exits 2' ($r.ExitCode -eq 2) "exit=$($r.ExitCode)"
    Assert 'E2 invalid policy JSON refuses with an error' ($null -ne $parsed -and $parsed.decision -eq 'refuse' -and $null -ne $parsed.error)
    $d = Get-GuardDecision -PolicyContent @{ schema = 1; rules = @(@{ id = 'no-exe'; requireArgs = @('--x') }) } -ExeName 'App.exe'
    Assert 'E3 rule without executables is rejected' ($d.decision -eq 'refuse' -and $d.error -match 'executables') "error=$($d.error)"
    $d = Get-GuardDecision -PolicyContent @{ schema = 1; rules = @(@{ id = 'dup'; executables = @('A.exe'); requireArgs = @('--x') }, @{ id = 'DUP'; executables = @('B.exe'); requireArgs = @('--y') }) } -ExeName 'A.exe'
    Assert 'E4 duplicate rule ids (case-insensitive) are rejected' ($d.decision -eq 'refuse' -and $d.error -match 'duplicates') "error=$($d.error)"
    $d = Get-GuardDecision -PolicyContent @{ schema = 1; rules = @(@{ id = 'empty-rule'; executables = @('A.exe') }) } -ExeName 'A.exe'
    Assert 'E5 rule without constraints is rejected' ($d.decision -eq 'refuse' -and $d.error -match 'requireArgs')
    $d = Get-GuardDecision -PolicyContent @{ schema = 2; rules = @() } -ExeName 'A.exe'
    Assert 'E6 unsupported schema is rejected' ($d.decision -eq 'refuse' -and $d.error -match 'schema')
    $r = Invoke-GuardCli -ProjRoot $cleanProject
    Assert 'E7 missing -Executable is a usage error (exit 2)' ($r.ExitCode -eq 2) "exit=$($r.ExitCode)"
    $d = Get-GuardDecision -ProjRoot $cleanProject -ExeName $windowedExe -PolicyContent @{ schema = 1; source = @{ path = 'AGENTS.md' }; rules = @(@{ id = 'r'; executables = @('Godot*.exe'); requireArgs = @('--headless') }) }
    Assert 'E8 unknown metadata members are ignored' ($d.decision -eq 'refuse' -and $d.policyLoaded)
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    Write-Host ("Failed: " + ($script:Failures -join ', '))
    exit 1
}
exit 0
