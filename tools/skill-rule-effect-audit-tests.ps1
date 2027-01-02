$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$script = Join-Path $here 'skill-rule-effect-audit.ps1'

$tmp = [System.IO.Path]::GetTempPath()
$win = Join-Path $tmp 'win.json'
@'
{"schema":"skill-rule-effect/v1","window":"2027-01","entries":[
 {"name":"rule-a","tokenDelta":5,"verifyFailCount":0,"reopenCount":0,"revertCount":0,"gateHitCount":1},
 {"name":"rule-b","tokenDelta":0,"verifyFailCount":0,"reopenCount":0,"revertCount":0,"gateHitCount":0},
 {"name":"stop-all","tokenDelta":0,"verifyFailCount":0,"reopenCount":0,"revertCount":0,"gateHitCount":0}
]}
'@ | Set-Content -LiteralPath $win

& pwsh -File $script -WindowPath $win -Json | Out-Null
$rc = $LASTEXITCODE
if ($rc -ne 1) { throw "expected exit 1 (candidate), got $rc" }

$bad = Join-Path $tmp 'bad.json'
'{"schema":"x","window":"w","entries":[]}' | Set-Content -LiteralPath $bad
& pwsh -File $script -WindowPath $bad | Out-Null
if ($LASTEXITCODE -ne 2) { throw "expected exit 2 (schema), got $LASTEXITCODE" }

Write-Host 'skill-rule-effect-audit-tests: PASS'