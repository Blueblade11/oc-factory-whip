#Requires -Version 5.1
# tools/check-duration-tests.ps1 - hermetic tests for tools/check-duration.ps1 (T1192).
# Uses synthetic duration logs in a throwaway directory; no real suite output or
# clock timing is involved, so results are byte-for-byte deterministic.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:Pass = 0
$script:Fail = 0

function Assert([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if ($Condition) {
        $script:Pass++
        Write-Host "PASS  $Name"
    } else {
        $script:Fail++
        Write-Host "FAIL  $Name $Detail"
    }
}

$analyzer = Join-Path $PSScriptRoot 'check-duration.ps1'
$hostExe = if ($PSVersionTable.PSEdition -eq 'Core') {
    (Get-Command 'pwsh').Source
} else {
    (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe')
}
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Fixture {
    param([string]$Path, [string]$Json)
    [System.IO.File]::WriteAllText($Path, $Json, $utf8NoBom)
}

function Invoke-Analyzer {
    param([string[]]$Arguments)
    $out = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $analyzer @Arguments 2>&1
    return @{ Code = $LASTEXITCODE; Text = (@($out) -join "`n") }
}

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('check-duration-tests-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $tmp -Force

try {
    # 1. Canonical log: slow (>60), edge (==60), fast, skipped; unsorted input.
    $log1 = Join-Path $tmp 'mixed.json'
    Write-Fixture $log1 (@'
{
  "schema": "check-duration/v1",
  "slowThresholdSec": 60,
  "suites": [
    { "suite": "tools/fast-tests.ps1", "seconds": 5.5, "status": "passed", "exitCode": 0 },
    { "suite": "tools/slow-tests.ps1", "seconds": 92.25, "status": "passed", "exitCode": 0 },
    { "suite": "tools/edge-tests.ps1", "seconds": 60.0, "status": "passed", "exitCode": 0 },
    { "suite": "tools/skip-tests.ps1", "seconds": 0, "status": "skipped", "exitCode": null }
  ]
}
'@)
    $r = Invoke-Analyzer -Arguments @('-LogPath', $log1)
    Assert 'A1 slow suite exits 1' ($r.Code -eq 1) "code=$($r.Code)"
    Assert 'A2 slow line names suite with 3-decimal seconds' ($r.Text -match 'SLOW 92\.250s\s+tools/slow-tests\.ps1 \(passed\)') $r.Text
    Assert 'A3 summary counts exactly one slow suite' ($r.Text -match '1 slow suite\(s\) > 60s') $r.Text
    Assert 'A4 edge at 60.000 is not slow (strict >)' ($r.Text -notmatch 'SLOW 60\.000s') $r.Text
    Assert 'A5 log header reports threshold and suite count' ($r.Text -match 'threshold 60s, 4 suite\(s\)') $r.Text

    # 2. All suites at or below threshold exits 0 and reports OK.
    $log2 = Join-Path $tmp 'fast.json'
    Write-Fixture $log2 (@'
{
  "schema": "check-duration/v1",
  "slowThresholdSec": 60,
  "suites": [
    { "suite": "tools/a-tests.ps1", "seconds": 12.5, "status": "passed" },
    { "suite": "tools/b-tests.ps1", "seconds": 59.999, "status": "passed" }
  ]
}
'@)
    $r = Invoke-Analyzer -Arguments @('-LogPath', $log2)
    Assert 'B1 fast log exits 0' ($r.Code -eq 0) "code=$($r.Code)"
    Assert 'B2 fast log reports OK and slowest ordering' (
        ($r.Text -match 'OK - 0 slow suites > 60s') -and
        ($r.Text -match 'slowest: tools/b-tests\.ps1 59\.999s, tools/a-tests\.ps1 12\.500s')
    ) $r.Text

    # 3. Deterministic ordering: seconds desc, ordinal suite asc on ties; input order irrelevant.
    $log3a = Join-Path $tmp 'order-a.json'
    $log3b = Join-Path $tmp 'order-b.json'
    $suitesA = @'
[
      { "suite": "tools/zeta-tests.ps1", "seconds": 75.0, "status": "passed" },
      { "suite": "tools/alpha-tests.ps1", "seconds": 75.0, "status": "passed" },
      { "suite": "tools/mid-tests.ps1", "seconds": 90.0, "status": "passed" }
]
'@
    $suitesB = @'
[
      { "suite": "tools/mid-tests.ps1", "seconds": 90.0, "status": "passed" },
      { "suite": "tools/alpha-tests.ps1", "seconds": 75.0, "status": "passed" },
      { "suite": "tools/zeta-tests.ps1", "seconds": 75.0, "status": "passed" }
]
'@
    Write-Fixture $log3a ('{"schema":"check-duration/v1","slowThresholdSec":60,"suites":' + $suitesA + '}')
    Write-Fixture $log3b ('{"schema":"check-duration/v1","slowThresholdSec":60,"suites":' + $suitesB + '}')
    $ja = Invoke-Analyzer -Arguments @('-LogPath', $log3a, '-Json')
    $jb = Invoke-Analyzer -Arguments @('-LogPath', $log3b, '-Json')
    Assert 'C1 both ordering fixtures exit 1' ($ja.Code -eq 1 -and $jb.Code -eq 1) "codes=$($ja.Code),$($jb.Code)"
    Assert 'C2 JSON output identical regardless of input order' ($ja.Text -ceq $jb.Text) $ja.Text
    $oj = $ja.Text | ConvertFrom-Json
    $names = @($oj.slow | ForEach-Object { $_.suite })
    Assert 'C3 slow ordered by seconds desc then ordinal name asc' (
        ($names.Count -eq 3) -and ($names[0] -eq 'tools/mid-tests.ps1') -and
        ($names[1] -eq 'tools/alpha-tests.ps1') -and ($names[2] -eq 'tools/zeta-tests.ps1')
    ) ($names -join ',')
    Assert 'C4 JSON shape fields' (
        ($oj.schema -eq 'check-duration/v1') -and ([int]$oj.thresholdSec -eq 60) -and
        ([int]$oj.suiteCount -eq 3) -and ([int]$oj.slowCount -eq 3)
    ) $ja.Text

    # 4. Threshold override beats the log's slowThresholdSec.
    $log4 = Join-Path $tmp 'override.json'
    Write-Fixture $log4 (@'
{
  "schema": "check-duration/v1",
  "slowThresholdSec": 600,
  "suites": [
    { "suite": "tools/x-tests.ps1", "seconds": 92.25, "status": "passed" }
  ]
}
'@)
    $r = Invoke-Analyzer -Arguments @('-LogPath', $log4)
    Assert 'D1 log threshold 600 yields no slow suites' ($r.Code -eq 0 -and $r.Text -match 'threshold 600s') $r.Text
    $r = Invoke-Analyzer -Arguments @('-LogPath', $log4, '-ThresholdSec', '50')
    Assert 'D2 -ThresholdSec 50 flags 92.250s suite' ($r.Code -eq 1 -and $r.Text -match 'SLOW 92\.250s' -and $r.Text -match 'threshold 50s') $r.Text
    $r = Invoke-Analyzer -Arguments @('-LogPath', $log4, '-ThresholdSec', '100')
    Assert 'D3 -ThresholdSec 100 clears 92.250s suite' ($r.Code -eq 0 -and $r.Text -match 'threshold 100s') $r.Text

    # 5. Bare array log and field aliases (name/durationSeconds) are accepted.
    $log5 = Join-Path $tmp 'array.json'
    Write-Fixture $log5 '[{"name":"tools/alias-tests.ps1","durationSeconds":"61.5","status":"failed"}]'
    $r = Invoke-Analyzer -Arguments @('-LogPath', $log5)
    Assert 'E1 bare array + aliases flags slow suite' (
        ($r.Code -eq 1) -and ($r.Text -match 'SLOW 61\.500s\s+tools/alias-tests\.ps1 \(failed\)')
    ) $r.Text

    # 6. Empty suites log exits 0 with explicit no-suites message.
    $log6 = Join-Path $tmp 'empty.json'
    Write-Fixture $log6 '{"schema":"check-duration/v1","slowThresholdSec":60,"suites":[]}'
    $r = Invoke-Analyzer -Arguments @('-LogPath', $log6)
    Assert 'F1 empty suites log exits 0' ($r.Code -eq 0 -and $r.Text -match 'no suites in log') $r.Text

    # 7. -Top bounds the slowest list in JSON output.
    $r = Invoke-Analyzer -Arguments @('-LogPath', $log3a, '-Json', '-Top', '2')
    $oj = $r.Text | ConvertFrom-Json
    Assert 'G1 -Top 2 bounds slowest list' (@($oj.slowest).Count -eq 2) $r.Text

    # 8. Fail-closed cases (exit 2).
    $r = Invoke-Analyzer -Arguments @('-LogPath', (Join-Path $tmp 'missing.json'))
    Assert 'H1 missing log exits 2' ($r.Code -eq 2 -and $r.Text -match 'log not found') $r.Text

    $logBadJson = Join-Path $tmp 'bad.json'
    Write-Fixture $logBadJson '{not json'
    $r = Invoke-Analyzer -Arguments @('-LogPath', $logBadJson)
    Assert 'H2 malformed JSON exits 2' ($r.Code -eq 2 -and $r.Text -match 'not valid JSON') $r.Text

    $logBadSchema = Join-Path $tmp 'schema.json'
    Write-Fixture $logBadSchema '{"schema":"check-duration/v2","suites":[]}'
    $r = Invoke-Analyzer -Arguments @('-LogPath', $logBadSchema)
    Assert 'H3 unsupported schema exits 2' ($r.Code -eq 2 -and $r.Text -match 'unsupported schema') $r.Text

    $logNoSuites = Join-Path $tmp 'nosuites.json'
    Write-Fixture $logNoSuites '{"schema":"check-duration/v1"}'
    $r = Invoke-Analyzer -Arguments @('-LogPath', $logNoSuites)
    Assert 'H4 missing suites property exits 2' ($r.Code -eq 2 -and $r.Text -match 'no suites array') $r.Text

    $logNoName = Join-Path $tmp 'noname.json'
    Write-Fixture $logNoName '{"schema":"check-duration/v1","suites":[{"seconds":10}]}'
    $r = Invoke-Analyzer -Arguments @('-LogPath', $logNoName)
    Assert 'H5 missing suite name exits 2' ($r.Code -eq 2 -and $r.Text -match 'no suite name') $r.Text

    $logBadSec = Join-Path $tmp 'badsec.json'
    Write-Fixture $logBadSec '{"schema":"check-duration/v1","suites":[{"suite":"tools/x-tests.ps1","seconds":"abc"}]}'
    $r = Invoke-Analyzer -Arguments @('-LogPath', $logBadSec)
    Assert 'H6 non-numeric seconds exits 2' ($r.Code -eq 2 -and $r.Text -match 'invalid seconds') $r.Text

    $logNegSec = Join-Path $tmp 'negsec.json'
    Write-Fixture $logNegSec '{"schema":"check-duration/v1","suites":[{"suite":"tools/x-tests.ps1","seconds":-1}]}'
    $r = Invoke-Analyzer -Arguments @('-LogPath', $logNegSec)
    Assert 'H7 negative seconds exits 2' ($r.Code -eq 2 -and $r.Text -match 'invalid seconds') $r.Text

    $logBadThr = Join-Path $tmp 'badthr.json'
    Write-Fixture $logBadThr '{"schema":"check-duration/v1","slowThresholdSec":0,"suites":[]}'
    $r = Invoke-Analyzer -Arguments @('-LogPath', $logBadThr)
    Assert 'H8 log slowThresholdSec 0 exits 2' ($r.Code -eq 2 -and $r.Text -match 'invalid slowThresholdSec') $r.Text

    $r = Invoke-Analyzer -Arguments @('-LogPath', $log2, '-ThresholdSec', '-5')
    Assert 'H9 negative -ThresholdSec exits 2' ($r.Code -eq 2 -and $r.Text -match 'ThresholdSec must be >= 0') $r.Text

    $r = Invoke-Analyzer -Arguments @('-LogPath', $log2, '-Top', '0')
    Assert 'H10 -Top 0 exits 2' ($r.Code -eq 2 -and $r.Text -match 'Top must be >= 1') $r.Text

    $r = Invoke-Analyzer -Arguments @()
    Assert 'H11 missing -LogPath exits 2 with usage' ($r.Code -eq 2 -and $r.Text -match '-LogPath is required') $r.Text
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "check-duration-tests: $script:Pass passed, $script:Fail failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
