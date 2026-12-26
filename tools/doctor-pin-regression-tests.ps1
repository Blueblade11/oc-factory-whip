#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
$pass = 0; $fail = 0
function Assert-True($cond, $msg) { if ($cond) { $script:pass++ } else { $script:fail++; Write-Host "FAIL: $msg" } }

# Hermetic pin-drift comparison (mirrors doctor -SelfTest I85F logic)
function Test-PinMatch($readmePath, $actual) {
    $hits = @(Select-String -LiteralPath $readmePath -Pattern '(\d+) assertions' -AllMatches -ErrorAction SilentlyContinue |
        ForEach-Object { $_.Matches } | ForEach-Object { $_.Groups[1].Value })
    if ($hits.Count -ne 1) { return $false }
    return ([int]$hits[0] -eq $actual)
}

$tmp = Join-Path $env:TEMP 'pin-regression-fixtures'
if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
New-Item -ItemType Directory -Path $tmp | Out-Null

$actual = 789
# matching pin passes
$ok = Join-Path $tmp 'ok.md'; Set-Content $ok '789 assertions'
Assert-True (Test-PinMatch $ok $actual) 'matching pin passes'

# stale high fails
$high = Join-Path $tmp 'high.md'; Set-Content $high '790 assertions'
Assert-True (-not (Test-PinMatch $high $actual)) 'stale high pin fails'

# stale low fails
$low = Join-Path $tmp 'low.md'; Set-Content $low '788 assertions'
Assert-True (-not (Test-PinMatch $low $actual)) 'stale low pin fails'

Remove-Item $tmp -Recurse -Force
Write-Host "PASS=$pass FAIL=$fail"
if ($fail -gt 0) { exit 1 } else { exit 0 }
