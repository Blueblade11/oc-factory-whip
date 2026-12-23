#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/syntax-guard.ps1 (T365/SG-1 / #455).

.DESCRIPTION
    S1-S7 coverage:
      S1  bad single file -> exit 1, error includes file:line
      S2  good single file -> exit 0
      S3  full-tree catches one bad file among good files
      S4  Assert-PsParseAfterWrite reads back and throws on parse error
      S5  single-file check completes in <2 seconds
      S6  cross-edition PS5.1/PS7 parse+CLI agreement
      S7  exact [switch], interpolation defect regression

    Run with either edition:
      pwsh -NoProfile -File tools/syntax-guard-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/syntax-guard-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$guard = Join-Path $PSScriptRoot 'syntax-guard.ps1'
if (-not (Test-Path -LiteralPath $guard)) { Write-Error "missing $guard"; exit 2 }

$hostExe = (Get-Process -Id $PID).Path
$pass = 0
$fail = 0
$failures = @()
function Assert {
    param([string]$Name, [bool]$Cond, [string]$Detail = '')
    if ($Cond) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; $script:failures += $Name; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('syntax-guard-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

try {
    # ------------------------------------------------------------------------
    Write-Host 'S1. bad single file -> exit 1 with file:line'
    $bad = Join-Path $work 'bad.ps1'
    [System.IO.File]::WriteAllText($bad, "param(`n    [string]`$Name`n    if (`$true) { }`n)`n", [System.Text.Encoding]::UTF8)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard -File $bad 2>&1 | Out-String
    $code = $LASTEXITCODE
    Assert 'S1 exits 1 on parse error' ($code -eq 1) "exit=$code"
    Assert 'S1 output includes file:line' ($out -match [regex]::Escape($bad) + ':\d+:\d+:') "out=$out"
    Assert 'S1 output includes FAIL summary' ($out -match 'syntax-guard: FAIL') "out=$out"

    # ------------------------------------------------------------------------
    Write-Host 'S2. good single file -> exit 0'
    $good = Join-Path $work 'good.ps1'
    [System.IO.File]::WriteAllText($good, "#Requires -Version 5.1`nparam([string]`$Name = 'ok')`nWrite-Output `"hi `$Name`"`n", [System.Text.Encoding]::UTF8)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard -File $good 2>&1 | Out-String
    $code = $LASTEXITCODE
    Assert 'S2 exits 0 on clean file' ($code -eq 0) "exit=$code out=$out"
    Assert 'S2 output includes OK summary' ($out -match 'syntax-guard: OK \(1 file\(s\) checked\)') "out=$out"

    # ------------------------------------------------------------------------
    Write-Host 'S3. full-tree catches one bad file among good files'
    $tree = Join-Path $work 'tree'
    $sub = Join-Path $tree 'sub'
    $skipDir = Join-Path $tree 'node_modules'
    New-Item -ItemType Directory -Force -Path $sub | Out-Null
    New-Item -ItemType Directory -Force -Path $skipDir | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $tree 'a.ps1'), "Write-Output 'a'`n", [System.Text.Encoding]::UTF8)
    [System.IO.File]::WriteAllText((Join-Path $sub 'b.psm1'), "function Get-B { 'b' }`n", [System.Text.Encoding]::UTF8)
    [System.IO.File]::WriteAllText((Join-Path $sub 'bad.ps1'), "function Broken {`n    if (`$true) {`n}`n", [System.Text.Encoding]::UTF8)
    # This bad file is inside an excluded dir and must NOT be reported.
    [System.IO.File]::WriteAllText((Join-Path $skipDir 'ignored.ps1'), "function {`n", [System.Text.Encoding]::UTF8)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard -Root $tree -Recurse 2>&1 | Out-String
    $code = $LASTEXITCODE
    Assert 'S3 exits 1 when tree contains bad file' ($code -eq 1) "exit=$code"
    Assert 'S3 reports the bad file' ($out -match [regex]::Escape((Join-Path $sub 'bad.ps1'))) "out=$out"
    Assert 'S3 does not report excluded bad file' ($out -notmatch [regex]::Escape((Join-Path $skipDir 'ignored.ps1'))) "out=$out"
    Assert 'S3 summary counts checked files (3 checked, excluded dir skipped)' ($out -match 'syntax-guard: FAIL \(1 file\(s\) with errors,') "out=$out"

    # ------------------------------------------------------------------------
    Write-Host 'S4. Assert-PsParseAfterWrite reads back and throws on parse error'
    . $guard
    $goodResult = $null
    $goodResult = Assert-PsParseAfterWrite -File $good
    Assert 'S4 returns result for clean file' ($null -ne $goodResult -and $goodResult.Ok -eq $true) "result=$goodResult"
    $threw = $false
    $threwMsg = ''
    try {
        Assert-PsParseAfterWrite -File $bad | Out-Null
    }
    catch {
        $threw = $true
        $threwMsg = $_.Exception.Message
    }
    Assert 'S4 throws on parse error' $threw
    Assert 'S4 throw message includes file path' ($threwMsg -match [regex]::Escape($bad)) "msg=$threwMsg"
    Assert 'S4 throw message includes line detail' ($threwMsg -match ':\d+:\d+:') "msg=$threwMsg"
    $missingThrew = $false
    try { Assert-PsParseAfterWrite -File (Join-Path $work 'nope.ps1') | Out-Null } catch { $missingThrew = $true }
    Assert 'S4 throws on missing file' $missingThrew

    # ------------------------------------------------------------------------
    Write-Host 'S5. single-file check completes in <2 seconds'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard -File $good 2>&1 | Out-String
    $sw.Stop()
    $code = $LASTEXITCODE
    Assert 'S5 exits 0' ($code -eq 0) "exit=$code"
    Assert 'S5 completes under 2 seconds' ($sw.Elapsed.TotalSeconds -lt 2.0) ("elapsed={0:n3}s" -f $sw.Elapsed.TotalSeconds)

    # ------------------------------------------------------------------------
    Write-Host 'S6. cross-edition PS5.1/PS7 agreement'
    $selfTokens = $null
    $selfErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($guard, [ref]$selfTokens, [ref]$selfErrors)
    Assert 'S6 guard parses in current edition' (@($selfErrors).Count -eq 0) ((@($selfErrors) | ForEach-Object { $_.Message }) -join '; ')
    $testTokens = $null
    $testErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($PSCommandPath, [ref]$testTokens, [ref]$testErrors)
    Assert 'S6 test parses in current edition' (@($testErrors).Count -eq 0) ((@($testErrors) | ForEach-Object { $_.Message }) -join '; ')

    $otherHost = $null
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $c = Get-Command powershell -ErrorAction SilentlyContinue
        if ($c) { $otherHost = $c.Source }
    }
    else {
        $c = Get-Command pwsh -ErrorAction SilentlyContinue
        if ($c) { $otherHost = $c.Source }
    }
    if ($otherHost) {
        $out = & $otherHost -NoProfile -ExecutionPolicy Bypass -File $guard -File $good 2>&1 | Out-String
        $code = $LASTEXITCODE
        Assert 'S6 other edition exits 0 on good file' ($code -eq 0) "exit=$code out=$out"
        $outBad = & $otherHost -NoProfile -ExecutionPolicy Bypass -File $guard -File $bad 2>&1 | Out-String
        $codeBad = $LASTEXITCODE
        Assert 'S6 other edition exits 1 on bad file' ($codeBad -eq 1) "exit=$codeBad out=$outBad"
    }
    else {
        Write-Host '  SKIP  S6 other PowerShell edition (not installed)'
    }

    # ------------------------------------------------------------------------
    Write-Host 'S7. exact [switch], interpolation defect regression'
    $defect = Join-Path $work 'switch-defect.ps1'
    # Exact defect shape: a param block with a stray [switch], token (missing
    # variable name) — the interpolation/authoring defect that produced broken
    # dispatch scripts. The guard must catch this before commit/impl-done.
    $defectSource = @(
        '# broken script (regression fixture)'
        'param('
        '    [switch],'
        '    [int]$CpuPercent'
        ')'
        'Write-Output $CpuPercent'
    ) -join "`n"
    [System.IO.File]::WriteAllText($defect, $defectSource, [System.Text.Encoding]::UTF8)
    $parse = Test-PsParse -File $defect
    Assert 'S7 Test-PsParse flags [switch], defect' (-not $parse.Ok) "ok=$($parse.Ok) errors=$(@($parse.Errors).Count)"
    $s7Threw = $false
    try { Assert-PsParseAfterWrite -File $defect | Out-Null } catch { $s7Threw = $true }
    Assert 'S7 Assert-PsParseAfterWrite throws on [switch], defect' $s7Threw
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $guard -File $defect 2>&1 | Out-String
    $code = $LASTEXITCODE
    Assert 'S7 CLI exits 1 on [switch], defect' ($code -eq 1) "exit=$code out=$out"
    Assert 'S7 CLI reports defect file:line' ($out -match [regex]::Escape($defect) + ':\d+:\d+:') "out=$out"
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $pass, $fail)
if ($fail -gt 0) {
    Write-Host ("Failed: " + ($failures -join ', '))
    exit 1
}
exit 0
