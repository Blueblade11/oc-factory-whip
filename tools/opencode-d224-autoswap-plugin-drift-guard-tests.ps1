<#
.SYNOPSIS
    Hermetic tests for tools/opencode-d224-autoswap-plugin-drift-guard.ps1 (T1090 / #1066).

.DESCRIPTION
    Every invocation either uses a TEMP fixture config or the committed repo
    template; no test writes to the live OpenCode config. The live config
    SHA256 is snapshotted before and after the suite and asserted unchanged
    (skipped gracefully if absent).

    Coverage:
      T01 default invocation on repo template -> PASS / exit 0
      T02 fixture PASS: object form with pinned options, case/trailing slash
          tolerated, unrelated entries ignored
      T03 drift detection: upstream package, arbitrary file URL, missing entry,
          duplicate entries, missing plugins key, plugins not an array,
          duplicate plugins key, malformed JSON, non-object root, missing file,
          options missing, extra option key, wrong option values, string entry
      T04 ExpectedPackage override matches/mismatches
      T05 usage errors exit 2 (unknown switch, missing value, -Help)
      T06 human + machine-readable output (GUARD_JSON line; -Json pure JSON)
      T07 read-only: fixture bytes unchanged; live config SHA256 unchanged

    Run with either edition:
      pwsh tools/opencode-d224-autoswap-plugin-drift-guard-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/opencode-d224-autoswap-plugin-drift-guard-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$guard = Join-Path $PSScriptRoot 'opencode-d224-autoswap-plugin-drift-guard.ps1'
if (-not (Test-Path -LiteralPath $guard -PathType Leaf)) { throw "guard not found: $guard" }
$hostExe = (Get-Process -Id $PID).Path
if ([string]::IsNullOrWhiteSpace($hostExe)) { throw 'cannot determine current PowerShell host executable' }

$expected = 'file:///C:/Users/Blu/.config/opencode/orchestration/vendor/opencode-d224-autoswap'
$upstream = 'github:KelpHect/opencode-d224-autoswap#v1.0.0'
$pinnedOptions = '"options":{"maxSwapsPerSession":3,"onlyChildSessions":true}'

$work = Join-Path $env:TEMP ('opencode-d224-autoswap-drift-guard-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Get-Sha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

$liveConfig = $null
$liveHome = $HOME
if ([string]::IsNullOrEmpty($liveHome)) { $liveHome = [Environment]::GetFolderPath('UserProfile') }
$liveCandidate = Join-Path $liveHome '.config/opencode/opencode.json'
if (Test-Path -LiteralPath $liveCandidate -PathType Leaf) { $liveConfig = $liveCandidate }
$liveBefore = $null
if ($null -ne $liveConfig) { $liveBefore = Get-Sha256 $liveConfig }

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:seq = 0
function Write-Fixture {
    param([string]$Name, [string]$Text)
    $script:seq++
    $p = Join-Path $work ("{0}-{1:D2}.json" -f $Name, $script:seq)
    [System.IO.File]::WriteAllText($p, $Text, $utf8NoBom)
    return $p
}

function Invoke-Guard {
    param([string]$ConfigPath = '', [string]$ExpectedPackage = '', [switch]$Json, [string[]]$RawArgs = @())
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guard)
    if (-not [string]::IsNullOrEmpty($ConfigPath)) { $argList += @('-ConfigPath', $ConfigPath) }
    if (-not [string]::IsNullOrEmpty($ExpectedPackage)) { $argList += @('-ExpectedPackage', $ExpectedPackage) }
    if ($Json) { $argList += '-Json' }
    if ($RawArgs.Count -gt 0) { $argList += $RawArgs }
    $script:seq++
    $errPath = Join-Path $work ("stderr-{0:D2}.txt" -f $script:seq)
    $savedEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $stdout = & $hostExe @argList 2> $errPath | Out-String }
    finally { $ErrorActionPreference = $savedEap }
    $exitCode = $LASTEXITCODE
    $stderr = ''
    if (Test-Path -LiteralPath $errPath) { $stderr = [System.IO.File]::ReadAllText($errPath) }
    $jsonObj = $null
    $jsonText = ''
    if ($Json) { $jsonText = $stdout.Trim() }
    else {
        $line = ($stdout -split "`r?`n") | Where-Object { $_ -like 'GUARD_JSON=*' } | Select-Object -First 1
        if ($line) { $jsonText = $line.Substring('GUARD_JSON='.Length) }
    }
    if (-not [string]::IsNullOrWhiteSpace($jsonText)) {
        try { $jsonObj = $jsonText | ConvertFrom-Json -ErrorAction Stop } catch { $jsonObj = $null }
    }
    return @{ Code = $exitCode; Output = $stdout; Stderr = $stderr; Json = $jsonObj; JsonText = $jsonText }
}

Write-Host '=== T01 default invocation on repo template ==='
$r1 = Invoke-Guard
Assert 'T01 exit 0' ($r1.Code -eq 0) ("code=$($r1.Code) out=$($r1.Output) err=$($r1.Stderr)")
Assert 'T01 PASS' ($r1.Json.verdict -eq 'PASS') ("verdict=$($r1.Json.verdict) reason=$($r1.Json.reason)")
Assert 'T01 matchCount=1' ($r1.Json.matchCount -eq 1) ("matchCount=$($r1.Json.matchCount)")
Assert 'T01 template path is repo config template' ($r1.Json.configPath -match 'config[\\/]+opencode\.json\.template') ("configPath=$($r1.Json.configPath)")
Assert 'T01 plugin package is vendored URL' ($r1.Json.pluginPackage -eq $expected) ("pkg=$($r1.Json.pluginPackage)")
Assert 'T01 options match' ($r1.Json.optionsMatch -eq $true) ("optionsMatch=$($r1.Json.optionsMatch)")

Write-Host '=== T02 fixture PASS shapes ==='
$objPass = Write-Fixture 'pass' ('{"plugins":[{"package":"' + $expected + '",' + $pinnedOptions + '}]}')
$r2a = Invoke-Guard -ConfigPath $objPass
Assert 'T02a object form with pinned options PASS' (($r2a.Code -eq 0) -and ($r2a.Json.verdict -eq 'PASS')) ("code=$($r2a.Code) reason=$($r2a.Json.reason)")

$casePass = Write-Fixture 'pass-case' ('{"plugins":[{"package":"' + $expected.ToUpperInvariant() + '/",' + $pinnedOptions + '}]}')
$r2b = Invoke-Guard -ConfigPath $casePass
Assert 'T02b case-insensitive + trailing slash tolerated' (($r2b.Code -eq 0) -and ($r2b.Json.verdict -eq 'PASS')) ("code=$($r2b.Code) reason=$($r2b.Json.reason)")

$otherPlugin = Write-Fixture 'pass-other' ('{"plugins":[{"package":"github:example/other","options":{"x":1}},{"package":"' + $expected + '",' + $pinnedOptions + '},{"package":"github:KelpHect/opencode-worktrees#v0.2.2","options":{"isolatedAgents":["implementer"]}}]}')
$r2c = Invoke-Guard -ConfigPath $otherPlugin
Assert 'T02c ignores unrelated plugin entries' (($r2c.Code -eq 0) -and ($r2c.Json.matchCount -eq 1)) ("code=$($r2c.Code) count=$($r2c.Json.matchCount)")

Write-Host '=== T03 drift / malformed fixtures FAIL ==='
$up = Write-Fixture 'fail-upstream' ('{"plugins":[{"package":"' + $upstream + '",' + $pinnedOptions + '}]}')
$r3a = Invoke-Guard -ConfigPath $up
Assert 'T03a upstream package fails with exit 1' (($r3a.Code -eq 1) -and ($r3a.Json.verdict -eq 'FAIL')) ("code=$($r3a.Code)")
Assert 'T03a reports package drift' ($r3a.Json.reason -match 'package drift') ("reason=$($r3a.Json.reason)")

$fileUrl = Write-Fixture 'fail-fileurl' ('{"plugins":[{"package":"file:///C:/Users/Other/vendor/opencode-d224-autoswap",' + $pinnedOptions + '}]}')
$r3b = Invoke-Guard -ConfigPath $fileUrl
Assert 'T03b arbitrary file URL fails' (($r3b.Code -eq 1) -and ($r3b.Json.reason -match 'package drift')) ("code=$($r3b.Code) reason=$($r3b.Json.reason)")

$noEntry = Write-Fixture 'fail-missing' '{"plugins":[{"package":"github:KelpHect/opencode-worktrees#v0.2.2"}]}'
$r3c = Invoke-Guard -ConfigPath $noEntry
Assert 'T03c missing entry fails' (($r3c.Code -eq 1) -and ($r3c.Json.reason -match 'no opencode-d224-autoswap plugin entry')) ("code=$($r3c.Code) reason=$($r3c.Json.reason)")

$dup = Write-Fixture 'fail-dup' ('{"plugins":[{"package":"' + $expected + '",' + $pinnedOptions + '},{"package":"' + $expected + '",' + $pinnedOptions + '}]}')
$r3d = Invoke-Guard -ConfigPath $dup
Assert 'T03d duplicate entries fail' (($r3d.Code -eq 1) -and ($r3d.Json.reason -match 'multiple opencode-d224-autoswap plugin entries')) ("code=$($r3d.Code) reason=$($r3d.Json.reason)")

$noPlugins = Write-Fixture 'fail-noplugins' '{"model":"stub/stub"}'
$r3e = Invoke-Guard -ConfigPath $noPlugins
Assert 'T03e missing plugins key fails' (($r3e.Code -eq 1) -and ($r3e.Json.reason -match 'missing plugins key')) ("code=$($r3e.Code) reason=$($r3e.Json.reason)")

$notArray = Write-Fixture 'fail-notarray' ('{"plugins":{"package":"' + $expected + '"}}')
$r3f = Invoke-Guard -ConfigPath $notArray
Assert 'T03f plugins not an array fails' (($r3f.Code -eq 1) -and ($r3f.Json.reason -match 'plugins is not a JSON array')) ("code=$($r3f.Code) reason=$($r3f.Json.reason)")

$dupKey = Write-Fixture 'fail-dupkey' ('{"plugins":[{"package":"' + $expected + '",' + $pinnedOptions + '}],"plugins":[{"package":"' + $expected + '",' + $pinnedOptions + '}]}')
$r3g = Invoke-Guard -ConfigPath $dupKey
Assert 'T03g duplicate plugins key fails' (($r3g.Code -eq 1) -and ($r3g.Json.reason -match 'duplicate plugins key')) ("code=$($r3g.Code) reason=$($r3g.Json.reason)")

$malformed = Write-Fixture 'fail-malformed' '{"plugins":['
$r3h = Invoke-Guard -ConfigPath $malformed
Assert 'T03h malformed JSON fails' (($r3h.Code -eq 1) -and ($r3h.Json.verdict -eq 'FAIL')) ("code=$($r3h.Code) reason=$($r3h.Json.reason)")

$nonObj = Write-Fixture 'fail-non-object' '[1,2,3]'
$r3i = Invoke-Guard -ConfigPath $nonObj
Assert 'T03i non-object root fails' (($r3i.Code -eq 1) -and ($r3i.Json.reason -match 'root is not a JSON object')) ("code=$($r3i.Code) reason=$($r3i.Json.reason)")

$r3j = Invoke-Guard -ConfigPath (Join-Path $work 'does-not-exist.json')
Assert 'T03j missing config fails' (($r3j.Code -eq 1) -and ($r3j.Json.reason -match 'config not found')) ("code=$($r3j.Code) reason=$($r3j.Json.reason)")

$noOpts = Write-Fixture 'fail-nooptions' ('{"plugins":[{"package":"' + $expected + '"}]}')
$r3k = Invoke-Guard -ConfigPath $noOpts
Assert 'T03k missing options fails' (($r3k.Code -eq 1) -and ($r3k.Json.reason -match 'options missing') -and ($r3k.Json.optionsMatch -eq $false)) ("code=$($r3k.Code) reason=$($r3k.Json.reason)")

$extraOpt = Write-Fixture 'fail-extraoption' ('{"plugins":[{"package":"' + $expected + '","options":{"maxSwapsPerSession":3,"onlyChildSessions":true,"strict":true}}]}')
$r3l = Invoke-Guard -ConfigPath $extraOpt
Assert 'T03l extra option key fails' (($r3l.Code -eq 1) -and ($r3l.Json.reason -match 'options keys drift')) ("code=$($r3l.Code) reason=$($r3l.Json.reason)")

$wrongMax = Write-Fixture 'fail-wrongmax' ('{"plugins":[{"package":"' + $expected + '","options":{"maxSwapsPerSession":5,"onlyChildSessions":true}}]}')
$r3m = Invoke-Guard -ConfigPath $wrongMax
Assert 'T03m wrong maxSwapsPerSession fails' (($r3m.Code -eq 1) -and ($r3m.Json.reason -match 'maxSwapsPerSession drift')) ("code=$($r3m.Code) reason=$($r3m.Json.reason)")

$wrongOnly = Write-Fixture 'fail-wrongonly' ('{"plugins":[{"package":"' + $expected + '","options":{"maxSwapsPerSession":3,"onlyChildSessions":false}}]}')
$r3n = Invoke-Guard -ConfigPath $wrongOnly
Assert 'T03n wrong onlyChildSessions fails' (($r3n.Code -eq 1) -and ($r3n.Json.reason -match 'onlyChildSessions drift')) ("code=$($r3n.Code) reason=$($r3n.Json.reason)")

$wrongType = Write-Fixture 'fail-wrongtype' ('{"plugins":[{"package":"' + $expected + '","options":{"maxSwapsPerSession":"3","onlyChildSessions":true}}]}')
$r3o = Invoke-Guard -ConfigPath $wrongType
Assert 'T03o non-integer maxSwapsPerSession fails' (($r3o.Code -eq 1) -and ($r3o.Json.reason -match 'must be an integer')) ("code=$($r3o.Code) reason=$($r3o.Json.reason)")

$strEntry = Write-Fixture 'fail-strentry' ('{"plugins":["' + $expected + '"]}')
$r3p = Invoke-Guard -ConfigPath $strEntry
Assert 'T03p string entry without options fails' (($r3p.Code -eq 1) -and ($r3p.Json.reason -match 'options')) ("code=$($r3p.Code) reason=$($r3p.Json.reason)")

Write-Host '=== T04 ExpectedPackage override ==='
$r4a = Invoke-Guard -ConfigPath $objPass -ExpectedPackage 'file:///C:/different/opencode-d224-autoswap'
Assert 'T04a override mismatch fails' (($r4a.Code -eq 1) -and ($r4a.Json.verdict -eq 'FAIL')) ("code=$($r4a.Code)")
$r4b = Invoke-Guard -ConfigPath $up -ExpectedPackage $upstream
Assert 'T04b override matches upstream fixture -> PASS' (($r4b.Code -eq 0) -and ($r4b.Json.verdict -eq 'PASS')) ("code=$($r4b.Code) reason=$($r4b.Json.reason)")

Write-Host '=== T05 usage errors exit 2 ==='
$r5a = Invoke-Guard -RawArgs @('-BogusSwitch')
Assert 'T05a unknown switch -> exit 2' ($r5a.Code -eq 2) ("code=$($r5a.Code)")
$r5b = Invoke-Guard -RawArgs @('-ConfigPath')
Assert 'T05b missing value -> exit 2' ($r5b.Code -eq 2) ("code=$($r5b.Code)")
$r5c = Invoke-Guard -RawArgs @('-Help')
Assert 'T05c -Help -> exit 2' ($r5c.Code -eq 2) ("code=$($r5c.Code)")

Write-Host '=== T06 human and machine-readable output ==='
Assert 'T06a non-Json emits GUARD_JSON line' ($r1.Output -match 'GUARD_JSON=\{') ("out=$($r1.Output)")
Assert 'T06b human line present' ($r1.Output -match '\[PASS\] opencode-d224-autoswap-plugin-drift-guard')
$r6 = Invoke-Guard -ConfigPath $objPass -Json
Assert 'T06c -Json stdout is pure JSON' ($null -ne $r6.Json -and $r6.JsonText.StartsWith('{') -and $r6.JsonText.EndsWith('}')) ("stdout=$($r6.Output)")
Assert 'T06d -Json human line goes to stderr' ($r6.Stderr -match '\[PASS\] opencode-d224-autoswap-plugin-drift-guard') ("stderr=$($r6.Stderr)")
Assert 'T06e -Json exit 0' ($r6.Code -eq 0)

Write-Host '=== T07 read-only and live config untouched ==='
$fixtureHash = Get-Sha256 $objPass
$null = Invoke-Guard -ConfigPath $objPass
$null = Invoke-Guard -ConfigPath $objPass -Json
Assert 'T07a fixture bytes unchanged after guard calls' ((Get-Sha256 $objPass) -eq $fixtureHash)
if ($null -ne $liveConfig) {
    Assert 'T07b live opencode.json untouched' ((Get-Sha256 $liveConfig) -eq $liveBefore)
}
else {
    Write-Host '  SKIP  T07b live config absent'
}

try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }

Write-Host ("RESULT: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
