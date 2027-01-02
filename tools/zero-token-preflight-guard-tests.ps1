#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/zero-token-preflight-guard.ps1 (T1178 / D-255).

.DESCRIPTION
    Covers:
      A  real .github/workflows/ci.yml preflight audit: 23 steps classified
         (1 pinned checkout + 22 deterministic scripts), 0 violations,         0 exceptions
      B  forbidden markers in a preflight step fail closed (inference
         endpoint, HTTP client, decision-gate.ps1 -Enabled, secrets access,
         inference CLI); comment-only markers and non-preflight jobs ignored
      C  fail-closed classification: renamed/unknown step, undeclared script,
         missing script reference, unpinned uses, uses-with-run, non-pwsh
         shell, missing run, missing name, missing script file, missing
         steps, missing preflight job; unknown-step detail names the
         classification table (C14)
      D  documented exceptions: reason suppresses + is recorded, missing
         reason fails closed, stale exception fails closed, wildcard step
      E  invoked-script content scan: malicious script fails, comment-only
         marker clean, self-scan documented exception
      F  CLI exit codes and -Json output (0 clean, 1 violation, 2 IO error)
      G  whole ci.yml offline audit: no forbidden marker anywhere in the file

    Fixtures are in-memory mutations of the real ci.yml plus a temp repo
    under TEMP that is removed afterwards. Never writes to the repository.

    Run with either edition:
      pwsh -NoProfile -File tools/zero-token-preflight-guard-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure, 2 = usage/IO error.
#>
[CmdletBinding()]
param([string]$GuardPath = '')

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($GuardPath)) { $GuardPath = Join-Path $scriptDir 'zero-token-preflight-guard.ps1' }
if (-not (Test-Path -LiteralPath $GuardPath -PathType Leaf)) {
    Write-Host "zero-token-preflight-guard-tests: FAIL - guard not found: $GuardPath"
    exit 2
}
. $GuardPath

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
$ciPath = Join-Path $repoRoot '.github\workflows\ci.yml'
if (-not (Test-Path -LiteralPath $ciPath -PathType Leaf)) {
    Write-Host "zero-token-preflight-guard-tests: FAIL - workflow not found: $ciPath"
    exit 2
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$utf8 = New-Object System.Text.UTF8Encoding($false)
$ciRaw = [System.IO.File]::ReadAllText($ciPath)
$ci = $ciRaw.Replace("`r`n", "`n")

$advisoryStepName = 'Advisory ledger guard (check-only, side-effect-free)'
$advisoryAnchor = '& (Join-Path $env:GITHUB_WORKSPACE ''tools/advisory-action-guard.ps1'') -Root $env:GITHUB_WORKSPACE -Summary'
$factoryAnchor = 'if ($LASTEXITCODE -ne 0) { Write-Host ''factory-modules verify FAILED''; exit 1 }'

function Get-Rules {
    param($Result)
    return @($Result.Violations | ForEach-Object { $_.Rule })
}
function Test-HasRule {
    param($Result, [string]$Rule)
    return (@(Get-Rules -Result $Result) -contains $Rule)
}
function Test-HasRuleDetail {
    param($Result, [string]$Rule, [string]$Text)
    $hits = @($Result.Violations | Where-Object { $_.Rule -eq $Rule -and ([string]$_.Detail).IndexOf($Text, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })
    return ($hits.Count -gt 0)
}
function Add-RunLine {
    param([string]$Content, [string]$Anchor, [string]$Line)
    if ($Content.IndexOf($Anchor, [System.StringComparison]::Ordinal) -lt 0) { throw "anchor not found: $Anchor" }
    return $Content.Replace($Anchor, ($Anchor + "`n          " + $Line))
}
function New-SyntheticCi {
    param([string[]]$StepLines)
    $lines = @('name: synthetic', '', 'on:', '  pull_request:', '', 'jobs:', '  preflight:', '    runs-on: windows-latest', '    timeout-minutes: 10', '    steps:')
    $lines += $StepLines
    $lines += @('', '  selftest_ps7:', '    runs-on: windows-latest')
    return ($lines -join "`n")
}
function Invoke-GuardCli {
    param([string[]]$Arguments)
    $hostExe = (Get-Process -Id $PID).Path
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = (& $hostExe -NoProfile -File $GuardPath @Arguments 2>&1 | Out-String -Width 4096)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    return [pscustomobject]@{ Code = $code; Output = $out }
}

$work = Join-Path $env:TEMP ('zero-token-preflight-guard-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

try {
    Write-Host 'A. real ci.yml preflight audit'
    $block = Get-ZeroTokenPreflightBlock -Content $ciRaw
    Assert 'A1 preflight job found' ([bool]$block.Found)
    $rawSteps = @(Get-ZeroTokenRawSteps -BlockLines $block.Lines)
    Assert 'A2 23 preflight steps parsed' ($rawSteps.Count -eq 23) ("parsed=" + $rawSteps.Count)
    $real = Test-ZeroTokenPreflight -Content $ciRaw -RepoRoot $repoRoot
    Assert 'A3 real preflight is clean (0 violations)' ([bool]$real.Ok -and @($real.Violations).Count -eq 0) ((Get-Rules -Result $real) -join '; ')
    Assert 'A4 real preflight records 0 exceptions' (@($real.Exceptions).Count -eq 0) ("exceptions=" + @($real.Exceptions).Count)
    $usesSteps = @($real.Steps | Where-Object { $_.Kind -eq 'uses' })
    $scriptSteps = @($real.Steps | Where-Object { $_.Kind -eq 'script' })
    Assert 'A5 one pinned checkout uses step' ($usesSteps.Count -eq 1 -and $usesSteps[0].Uses -match '^actions/checkout@[0-9a-f]{40}') ("uses=" + $usesSteps.Count)
    Assert 'A6 twenty-two deterministic script steps' ($scriptSteps.Count -eq 22) ("scripts=" + $scriptSteps.Count)
    Assert 'A7 every script step runs under pwsh' (@($scriptSteps | Where-Object { $_.Shell -ne 'pwsh' }).Count -eq 0)
    $declaredCount = 0
    foreach ($s in $scriptSteps) { $declaredCount += @($s.Scripts).Count }
    Assert 'A8 every script step declares its deterministic script' ($declaredCount -eq 22) ("declared=" + $declaredCount)    Assert 'A9 all steps passed' (@($real.Steps | Where-Object { $_.Status -ne 'pass' }).Count -eq 0)

    Write-Host 'B. forbidden inference markers fail closed'
    $b1 = Add-RunLine -Content $ci -Anchor $advisoryAnchor -Line 'Invoke-RestMethod -Uri https://api.openai.com/v1/chat/completions'
    $r = Test-ZeroTokenPreflight -Content $b1 -RepoRoot $repoRoot
    Assert 'B1 inference endpoint flagged' (Test-HasRule -Result $r -Rule 'forbidden-marker-inference-endpoint') ((Get-Rules -Result $r) -join '; ')
    Assert 'B2 Invoke-RestMethod flagged as http-client' (Test-HasRule -Result $r -Rule 'forbidden-marker-http-client') ((Get-Rules -Result $r) -join '; ')

    $b3 = Add-RunLine -Content $ci -Anchor $advisoryAnchor -Line 'curl.exe -s https://example.invalid/data.json'
    $r = Test-ZeroTokenPreflight -Content $b3 -RepoRoot $repoRoot
    Assert 'B3 curl.exe flagged as http-client' (Test-HasRule -Result $r -Rule 'forbidden-marker-http-client') ((Get-Rules -Result $r) -join '; ')

    $b4 = Add-RunLine -Content $ci -Anchor $advisoryAnchor -Line "& 'tools/decision-gate.ps1' -Enabled"
    $r = Test-ZeroTokenPreflight -Content $b4 -RepoRoot $repoRoot
    Assert 'B4 decision-gate.ps1 -Enabled flagged' (Test-HasRule -Result $r -Rule 'forbidden-marker-decision-gate-inference') ((Get-Rules -Result $r) -join '; ')

    $b5 = Add-RunLine -Content $ci -Anchor $advisoryAnchor -Line '$token = ''${{ secrets.OPENAI_API_KEY }}'''
    $r = Test-ZeroTokenPreflight -Content $b5 -RepoRoot $repoRoot
    Assert 'B5 GitHub secrets access flagged' (Test-HasRule -Result $r -Rule 'forbidden-marker-secrets-access') ((Get-Rules -Result $r) -join '; ')

    $b6 = Add-RunLine -Content $ci -Anchor $advisoryAnchor -Line 'opencode run --model x "hello"'
    $r = Test-ZeroTokenPreflight -Content $b6 -RepoRoot $repoRoot
    Assert 'B6 inference CLI flagged' (Test-HasRule -Result $r -Rule 'forbidden-marker-inference-cli') ((Get-Rules -Result $r) -join '; ')

    $b7 = Add-RunLine -Content $ci -Anchor $advisoryAnchor -Line 'Invoke-RestMethod -Uri http://127.0.0.1:8080/v1/chat/completions'
    $r = Test-ZeroTokenPreflight -Content $b7 -RepoRoot $repoRoot
    Assert 'B7 local inference endpoint flagged' (Test-HasRule -Result $r -Rule 'forbidden-marker-inference-endpoint') ((Get-Rules -Result $r) -join '; ')

    $b8 = Add-RunLine -Content $ci -Anchor $advisoryAnchor -Line '# curl https://api.openai.com/v1/chat/completions'
    $r = Test-ZeroTokenPreflight -Content $b8 -RepoRoot $repoRoot
    Assert 'B8 comment-only marker ignored' ([bool]$r.Ok -and @($r.Violations).Count -eq 0) ((Get-Rules -Result $r) -join '; ')

    $b9 = Add-RunLine -Content $ci -Anchor $factoryAnchor -Line 'Invoke-RestMethod -Uri https://api.openai.com/v1/chat/completions'
    $r = Test-ZeroTokenPreflight -Content $b9 -RepoRoot $repoRoot
    Assert 'B9 non-preflight job is out of scope' ([bool]$r.Ok -and @($r.Violations).Count -eq 0) ((Get-Rules -Result $r) -join '; ')

    Write-Host 'C. fail-closed classification'
    $c1 = $ci.Replace('name: Advisory ledger guard (check-only; side-effect-free)', 'name: Advisory ledger guard RENAMED')
    if ($c1 -eq $ci) { $c1 = $ci.Replace('name: Advisory ledger guard (check-only, side-effect-free)', 'name: Advisory ledger guard RENAMED') }
    $r = Test-ZeroTokenPreflight -Content $c1 -RepoRoot $repoRoot
    Assert 'C1 renamed step fails closed as unknown-step' (Test-HasRule -Result $r -Rule 'unknown-step') ((Get-Rules -Result $r) -join '; ')

    $newStep = "`n      - name: Mystery step`n        shell: pwsh`n        run: |`n          Write-Host 'hi'`n"
    $c2 = $ci.Replace("`n  selftest_ps7:", ($newStep + "`n  selftest_ps7:"))
    $r = Test-ZeroTokenPreflight -Content $c2 -RepoRoot $repoRoot
    Assert 'C2 new preflight step fails closed as unknown-step' (Test-HasRule -Result $r -Rule 'unknown-step') ((Get-Rules -Result $r) -join '; ')

    $c3 = Add-RunLine -Content $ci -Anchor $advisoryAnchor -Line '& (Join-Path $env:GITHUB_WORKSPACE ''tools/other-guard.ps1'')'
    $r = Test-ZeroTokenPreflight -Content $c3 -RepoRoot $repoRoot
    Assert 'C3 undeclared script reference fails closed' (Test-HasRule -Result $r -Rule 'unknown-script') ((Get-Rules -Result $r) -join '; ')

    $c4 = $ci.Replace($advisoryAnchor, 'Write-Host ''noop''')
    $r = Test-ZeroTokenPreflight -Content $c4 -RepoRoot $repoRoot
    Assert 'C4 missing declared script invocation fails closed' (Test-HasRule -Result $r -Rule 'missing-script-ref') ((Get-Rules -Result $r) -join '; ')

    $c5 = $ci.Replace('actions/checkout@11d5960a326750d5838078e36cf38b85af677262', 'actions/upload-artifact@v4')
    $r = Test-ZeroTokenPreflight -Content $c5 -RepoRoot $repoRoot
    Assert 'C5 non-allowlisted uses step fails closed' (Test-HasRule -Result $r -Rule 'unexpected-uses') ((Get-Rules -Result $r) -join '; ')

    $c6 = $ci.Replace(("      - name: " + $advisoryStepName + "`n        shell: pwsh"), ("      - name: " + $advisoryStepName + "`n        shell: bash"))
    $r = Test-ZeroTokenPreflight -Content $c6 -RepoRoot $repoRoot
    Assert 'C6 non-pwsh shell fails closed' (Test-HasRule -Result $r -Rule 'non-pwsh-shell') ((Get-Rules -Result $r) -join '; ')

    $c7Content = New-SyntheticCi -StepLines @('      - name: Manifest + root-module drift guard', '        shell: pwsh')
    $r = Test-ZeroTokenPreflight -Content $c7Content -RepoRoot $repoRoot
    Assert 'C7 missing run block fails closed' (Test-HasRule -Result $r -Rule 'missing-run') ((Get-Rules -Result $r) -join '; ')

    $c8Content = New-SyntheticCi -StepLines @('      - name: Namespace + local synthetic script', '        shell: pwsh', '        run: |', '          Write-Host ''x''')
    $r = Test-ZeroTokenPreflight -Content $c8Content -RepoRoot $repoRoot
    Assert 'C8 unknown named step fails closed' (Test-HasRule -Result $r -Rule 'unknown-step') ((Get-Rules -Result $r) -join '; ')

    # C14: the unknown-step violation must point the author at the
    # classification table so the fix is actionable without reading the guard.
    $r = Test-ZeroTokenPreflight -Content $c8Content -RepoRoot $repoRoot
    Assert 'C14 unknown-step detail names the classification table' (Test-HasRuleDetail -Result $r -Rule 'unknown-step' -Text 'tools/zero-token-preflight-guard.ps1') ((Get-Rules -Result $r) -join '; ')

    $emptyRoot = Join-Path $work 'empty-root'
    New-Item -ItemType Directory -Path $emptyRoot -Force | Out-Null
    $c9Content = New-SyntheticCi -StepLines @(
        '      - name: Advisory ledger guard (check-only, side-effect-free)',
        '        shell: pwsh',
        '        run: |',
        '          & (Join-Path $env:GITHUB_WORKSPACE ''tools/advisory-action-guard.ps1'') -Root $env:GITHUB_WORKSPACE -Summary'
    )
    $r = Test-ZeroTokenPreflight -Content $c9Content -RepoRoot $emptyRoot
    Assert 'C9 missing declared script file fails closed' (Test-HasRule -Result $r -Rule 'missing-script-file') ((Get-Rules -Result $r) -join '; ')

    $c10Content = New-SyntheticCi -StepLines @(
        '      - shell: pwsh',
        '        run: |',
        '          & (Join-Path $env:GITHUB_WORKSPACE ''tools/root-module-drift-guard.ps1'')'
    )
    $r = Test-ZeroTokenPreflight -Content $c10Content -RepoRoot $repoRoot
    Assert 'C10 unnamed preflight step fails closed' (Test-HasRule -Result $r -Rule 'missing-name') ((Get-Rules -Result $r) -join '; ')

    $c11 = $ci.Replace(
        ('          # and the guard silently saw "no changed .ps1 files".' + "`n          fetch-depth: 0"),
        ('          # and the guard silently saw "no changed .ps1 files".' + "`n          fetch-depth: 0`n        run: Write-Host hi")
    )
    $r = Test-ZeroTokenPreflight -Content $c11 -RepoRoot $repoRoot
    Assert 'C11 uses step with run block fails closed' (Test-HasRule -Result $r -Rule 'uses-with-run') ((Get-Rules -Result $r) -join '; ')

    $c12Content = "name: synthetic`non: push`njobs:`n  preflight:`n    runs-on: windows-latest`n    steps:`n  selftest_ps7:`n    runs-on: windows-latest`n"
    $r = Test-ZeroTokenPreflight -Content $c12Content -RepoRoot $repoRoot
    Assert 'C12 preflight with no steps fails closed' (Test-HasRule -Result $r -Rule 'preflight-steps-not-found') ((Get-Rules -Result $r) -join '; ')

    $c13Content = "name: synthetic`njobs:`n  changes:`n    runs-on: windows-latest`n"
    $r = Test-ZeroTokenPreflight -Content $c13Content -RepoRoot $repoRoot
    Assert 'C13 missing preflight job fails closed' (Test-HasRule -Result $r -Rule 'preflight-job-not-found') ((Get-Rules -Result $r) -join '; ')

    Write-Host 'D. documented exceptions'
    $d1 = Test-ZeroTokenPreflight -Content $b1 -RepoRoot $repoRoot -Exceptions @(
        @{ Step = $advisoryStepName; Marker = 'http-client'; Reason = 'temporary burn-in reason' }
    )
    Assert 'D1 exception with reason suppresses marker' (-not (Test-HasRule -Result $d1 -Rule 'forbidden-marker-http-client')) ((Get-Rules -Result $d1) -join '; ')
    Assert 'D1b unconditioned marker still fails' (Test-HasRule -Result $d1 -Rule 'forbidden-marker-inference-endpoint') ((Get-Rules -Result $d1) -join '; ')
    $d1Exc = @($d1.Exceptions | Where-Object { $_.Marker -eq 'http-client' -and $_.Reason -eq 'temporary burn-in reason' })
    Assert 'D1c exception is recorded with reason' ($d1Exc.Count -eq 1)

    $d2 = Test-ZeroTokenPreflight -Content $b1 -RepoRoot $repoRoot -Exceptions @(
        @{ Step = $advisoryStepName; Marker = 'http-client'; Reason = '' }
    )
    Assert 'D2 exception without reason fails closed' (Test-HasRule -Result $d2 -Rule 'exception-without-reason') ((Get-Rules -Result $d2) -join '; ')

    $d3 = Test-ZeroTokenPreflight -Content $ci -RepoRoot $repoRoot -Exceptions @(
        @{ Step = $advisoryStepName; Marker = 'inference-cli'; Reason = 'stale reason' }
    )
    Assert 'D3 stale exception fails closed' (Test-HasRule -Result $d3 -Rule 'stale-exception') ((Get-Rules -Result $d3) -join '; ')

    $d4 = Test-ZeroTokenPreflight -Content $b1 -RepoRoot $repoRoot -Exceptions @(
        @{ Step = 'No such step'; Marker = 'http-client'; Reason = 'wrong step' }
    )
    Assert 'D4 exception for absent step fails closed as stale' (Test-HasRule -Result $d4 -Rule 'stale-exception') ((Get-Rules -Result $d4) -join '; ')

    $d5 = Test-ZeroTokenPreflight -Content $b4 -RepoRoot $repoRoot -Exceptions @(
        @{ Step = '*'; Marker = 'decision-gate-inference'; Reason = 'wildcard documented reason' }
    )
    Assert 'D5 wildcard step exception suppresses marker' (-not (Test-HasRule -Result $d5 -Rule 'forbidden-marker-decision-gate-inference')) ((Get-Rules -Result $d5) -join '; ')
    $d5Exc = @($d5.Exceptions | Where-Object { $_.Marker -eq 'decision-gate-inference' })
    Assert 'D5b wildcard exception is recorded' ($d5Exc.Count -eq 1)

    Write-Host 'E. invoked-script content scan'
    $tmpTools = Join-Path $work 'repo\tools'
    New-Item -ItemType Directory -Path $tmpTools -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $work 'repo\.github\workflows') -Force | Out-Null
    foreach ($k in @($script:ZeroTokenKnownSteps)) {
        foreach ($rel in @($k.Scripts)) {
            $src = Join-Path $repoRoot ([string]$rel).Replace('/', [System.IO.Path]::DirectorySeparatorChar)
            $dst = Join-Path $work ('repo\' + ([string]$rel).Replace('/', [System.IO.Path]::DirectorySeparatorChar))
            Copy-Item -LiteralPath $src -Destination $dst -Force
        }
    }
    $tmpRepo = Join-Path $work 'repo'
    $advisoryFile = Join-Path $tmpRepo 'tools\advisory-action-guard.ps1'
    [System.IO.File]::WriteAllText($advisoryFile, "# stub`nInvoke-RestMethod -Uri 'https://api.openai.com/v1/chat/completions' -Method Post`n", $utf8)
    $e1 = Test-ZeroTokenPreflight -Content $ci -RepoRoot $tmpRepo
    Assert 'E1 malicious invoked script fails closed (endpoint)' (Test-HasRuleDetail -Result $e1 -Rule 'script-forbidden-marker-inference-endpoint' -Text 'advisory-action-guard.ps1') ((Get-Rules -Result $e1) -join '; ')
    Assert 'E1b malicious invoked script fails closed (http-client)' (Test-HasRule -Result $e1 -Rule 'script-forbidden-marker-http-client') ((Get-Rules -Result $e1) -join '; ')

    [System.IO.File]::WriteAllText($advisoryFile, "# Invoke-RestMethod https://api.openai.com/v1/chat/completions`nWrite-Host 'ok'`n", $utf8)
    $e2 = Test-ZeroTokenPreflight -Content $ci -RepoRoot $tmpRepo
    Assert 'E2 comment-only marker in invoked script is clean' ([bool]$e2.Ok -and @($e2.Violations).Count -eq 0) ((Get-Rules -Result $e2) -join '; ')

    [System.IO.File]::WriteAllText($advisoryFile, "# stub`nInvoke-RestMethod -Uri 'https://api.openai.com/v1/chat/completions'`n", $utf8)
    $savedSelf = $script:ZeroTokenGuardScriptPath
    try {
        $script:ZeroTokenGuardScriptPath = [System.IO.Path]::GetFullPath($advisoryFile)
        $e3 = Test-ZeroTokenPreflight -Content $ci -RepoRoot $tmpRepo
    }
    finally { $script:ZeroTokenGuardScriptPath = $savedSelf }
    $e3Exc = @($e3.Exceptions | Where-Object { $_.Marker -eq 'self-scan' -and -not [string]::IsNullOrWhiteSpace($_.Reason) })
    Assert 'E3 self-scan documented exception is recorded and suppresses' ([bool]$e3.Ok -and $e3Exc.Count -eq 1) ((Get-Rules -Result $e3) -join '; ')

    Write-Host 'F. CLI contract'
    $f1 = Invoke-GuardCli -Arguments @()
    Assert 'F1 CLI real repo exit 0' ($f1.Code -eq 0 -and $f1.Output -match '23 steps audited, 0 violations, 0 exceptions') ("code=" + $f1.Code + " out=" + $f1.Output)
    $f2 = Invoke-GuardCli -Arguments @('-Json')
    $parsed = $null
    try { $parsed = $f2.Output | ConvertFrom-Json } catch { }
    Assert 'F2 CLI -Json exit 0 and ok=true' ($f2.Code -eq 0 -and $null -ne $parsed -and $parsed.ok -eq $true -and $parsed.step_count -eq 23 -and @($parsed.steps).Count -eq 23 -and @($parsed.violations).Count -eq 0) ("code=" + $f2.Code)
    $badWf = Join-Path $work 'repo\.github\workflows\bad-ci.yml'
    [System.IO.File]::WriteAllText($badWf, "name: bad`njobs:`n  changes:`n    runs-on: windows-latest`n", $utf8)
    $f3 = Invoke-GuardCli -Arguments @('-RepoRoot', $tmpRepo, '-WorkflowPath', $badWf)
    Assert 'F3 CLI violation exit 1' ($f3.Code -eq 1 -and $f3.Output -match 'preflight-job-not-found') ("code=" + $f3.Code + " out=" + $f3.Output)

    $f4 = Invoke-GuardCli -Arguments @('-RepoRoot', $tmpRepo, '-WorkflowPath', (Join-Path $work 'missing-ci.yml'))
    Assert 'F4 CLI missing workflow exit 2' ($f4.Code -eq 2) ("code=" + $f4.Code)

    $f5 = Invoke-GuardCli -Arguments @('-RepoRoot', $tmpRepo, '-WorkflowPath', $badWf, '-Json')
    $parsedBad = $null
    try { $parsedBad = $f5.Output | ConvertFrom-Json } catch { }
    Assert 'F5 CLI -Json violation exit 1 and ok=false' ($f5.Code -eq 1 -and $null -ne $parsedBad -and $parsedBad.ok -eq $false -and @($parsedBad.violations).Count -ge 1) ("code=" + $f5.Code)

    Write-Host 'G. whole-workflow zero-inference audit'
    $wfLines = @($ciRaw -split "`r?`n")
    $wfNumbers = @()
    for ($ln = 1; $ln -le $wfLines.Count; $ln++) { $wfNumbers += $ln }
    $wholeHits = @(Find-ZeroTokenMarkers -Lines $wfLines -Numbers $wfNumbers)
    Assert 'G1 ci.yml has no forbidden inference marker anywhere' ($wholeHits.Count -eq 0) (@($wholeHits | ForEach-Object { $_.Id + '@' + $_.Line }) -join '; ')
}
finally {
    if (Test-Path -LiteralPath $work) {
        try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}

Write-Host ''
Write-Host ("zero-token-preflight-guard-tests: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) { exit 1 }
exit 0
