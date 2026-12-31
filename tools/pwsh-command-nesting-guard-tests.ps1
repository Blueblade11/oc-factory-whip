#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/pwsh-command-nesting-guard.ps1 (T1134 / #1142).

.DESCRIPTION
    Validates that the guard rejects a nested `& '<path>' -Status` inside a
    double-quoted pwsh -Command string (the T1098 ParserError: Unexpected
    token '-Status') and accepts the -File-based safe form.

    Coverage:
      T01 VIOLATION: pwsh -NoProfile -Command "& 'tools\...\set-time-routed-model.ps1' -Status"
      T02 VIOLATION: -ProbeOnly variant
      T03 VIOLATION: double-quoted path variant
      T04 PASS: pwsh -NoProfile -File tools\...\set-time-routed-model.ps1 -Status
      T05 PASS: plain command with no nested call
      T06 VIOLATION via -File (two lines; one offending)
      T07 PASS: -File with comments/blanks only -> usage error exit 2 (no command)
      T08 -Json parseable object with safeForm
      T09 usage errors: no args -> exit 2
      T10 safe form shown in the finding names -File

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$guard = Join-Path $scriptDir 'pwsh-command-nesting-guard.ps1'
if (-not (Test-Path -LiteralPath $guard -PathType Leaf)) { throw "guard not found: $guard" }

$hostExe = (Get-Process -Id $PID).Path
if ([string]::IsNullOrWhiteSpace($hostExe)) { throw 'cannot determine current PowerShell host executable' }

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("pwsh-nesting-tests-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:passed = 0
$script:failed = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:passed++; Write-Host "  PASS  $Name" }
    else { $script:failed++; Write-Host "  FAIL  $Name  $Detail" }
}

function Invoke-Guard {
    param([string[]]$Extra)
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guard) + $Extra
    $errPath = Join-Path $work ("err-" + [guid]::NewGuid().ToString('N') + '.txt')
    $savedEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $stdout = & $hostExe @argList 2> $errPath | Out-String }
    finally { $ErrorActionPreference = $savedEap }
    $err = if (Test-Path -LiteralPath $errPath) { [System.IO.File]::ReadAllText($errPath) } else { '' }
    Remove-Item -LiteralPath $errPath -Force -ErrorAction SilentlyContinue
    return @{ Exit = $LASTEXITCODE; Out = $stdout; Err = $err }
}

try {
    $bad1 = 'pwsh -NoProfile -Command "& ''tools\model-schedule\set-time-routed-model.ps1'' -Status"'
    $bad2 = 'pwsh -NoProfile -Command "& ''tools\model-schedule\set-time-routed-model.ps1'' -ProbeOnly"'
    $bad3 = 'pwsh -NoProfile -Command "& "tools\model-schedule\set-time-routed-model.ps1" -Status"'
    $good1 = 'pwsh -NoProfile -File tools\model-schedule\set-time-routed-model.ps1 -Status'
    $good2 = 'pwsh -NoProfile -File tools\model-schedule\set-time-routed-model.ps1 -AtBoundary -Quiet'

    # ---- T01 ----------------------------------------------------------------
    Write-Host 'T01 VIOLATION: single-quoted nested -Status'
    $res = Invoke-Guard @('-CommandText', $bad1)
    Assert 'T01 exit 1' ($res.Exit -eq 1) "exit=$($res.Exit)"
    Assert 'T01 VIOLATION in output' ($res.Out -match 'VIOLATION') "out=$($res.Out)"
    Assert 'T01 mentions Unexpected token' ($res.Out -match "Unexpected token") "out=$($res.Out)"

    # ---- T02 ----------------------------------------------------------------
    Write-Host 'T02 VIOLATION: nested -ProbeOnly'
    $res = Invoke-Guard @('-CommandText', $bad2)
    Assert 'T02 exit 1' ($res.Exit -eq 1) "exit=$($res.Exit)"

    # ---- T03 ----------------------------------------------------------------
    Write-Host 'T03 VIOLATION: double-quoted path variant'
    $res = Invoke-Guard @('-CommandText', $bad3)
    Assert 'T03 exit 1' ($res.Exit -eq 1) "exit=$($res.Exit)"

    # ---- T04 ----------------------------------------------------------------
    Write-Host 'T04 PASS: -File safe form'
    $res = Invoke-Guard @('-CommandText', $good1)
    Assert 'T04 exit 0' ($res.Exit -eq 0) "exit=$($res.Exit)"
    Assert 'T04 PASS in output' ($res.Out -match 'PASS') "out=$($res.Out)"

    # ---- T05 ----------------------------------------------------------------
    Write-Host 'T05 PASS: plain command without nested call'
    $res = Invoke-Guard @('-CommandText', $good2)
    Assert 'T05 exit 0' ($res.Exit -eq 0) "exit=$($res.Exit)"

    # ---- T06 ----------------------------------------------------------------
    Write-Host 'T06 VIOLATION via -File (one offending of two lines)'
    $cmdFile = Join-Path $work 'crons.txt'
    [System.IO.File]::WriteAllText($cmdFile, (@($good2, $bad1) -join "`n"), (New-Object System.Text.UTF8Encoding($false)))
    $res = Invoke-Guard @('-File', $cmdFile)
    Assert 'T06 exit 1' ($res.Exit -eq 1) "exit=$($res.Exit)"

    # ---- T07 ----------------------------------------------------------------
    Write-Host 'T07 -File with only comments/blanks -> exit 2'
    $emptyFile = Join-Path $work 'empty.txt'
    [System.IO.File]::WriteAllText($emptyFile, "# comment`n`n   `n", (New-Object System.Text.UTF8Encoding($false)))
    $res = Invoke-Guard @('-File', $emptyFile)
    Assert 'T07 exit 2' ($res.Exit -eq 2) "exit=$($res.Exit)"

    # ---- T08 ----------------------------------------------------------------
    Write-Host 'T08 -Json parseable object'
    $res = Invoke-Guard @('-CommandText', $bad1, '-Json')
    $parsed = $null
    try { $parsed = $res.Out | ConvertFrom-Json } catch { }
    Assert 'T08 exit 1' ($res.Exit -eq 1) "exit=$($res.Exit)"
    Assert 'T08 JSON verdict VIOLATION' ($null -ne $parsed -and $parsed.verdict -eq 'VIOLATION') "out=$($res.Out)"
    Assert 'T08 JSON safeForm uses -File' ($null -ne $parsed -and $parsed.findings.Count -ge 1 -and $parsed.findings[0].safeForm -match '-File') "out=$($res.Out)"

    # ---- T09 ----------------------------------------------------------------
    Write-Host 'T09 usage error: no arguments -> exit 2'
    $res = Invoke-Guard @()
    Assert 'T09 exit 2' ($res.Exit -eq 2) "exit=$($res.Exit)"

    # ---- T10 ----------------------------------------------------------------
    Write-Host 'T10 safe form names the -File invocation with the offending path + switch'
    $res = Invoke-Guard @('-CommandText', $bad1)
    Assert 'T10 safe form names -File and -Status' (
        $res.Out -match '-File' -and $res.Out -match 'set-time-routed-model\.ps1')
        "out=$($res.Out)"
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:passed, $script:failed)
exit $(if ($script:failed -eq 0) { 0 } else { 1 })
