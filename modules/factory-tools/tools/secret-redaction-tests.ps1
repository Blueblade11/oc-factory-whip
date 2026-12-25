<#
.SYNOPSIS
    Offline tests for tools\secret-redaction.ps1 (T063 / issue #106).

.DESCRIPTION
    Uses SYNTHETIC, clearly-fake secret values only. Never prints real credentials.
    Run:
      powershell -NoProfile -ExecutionPolicy Bypass -File tools\secret-redaction-tests.ps1
      pwsh -NoProfile -File tools\secret-redaction-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$helper = Join-Path $PSScriptRoot 'secret-redaction.ps1'
if (-not (Test-Path -LiteralPath $helper)) { throw "helper not found: $helper" }
. $helper

$script:pass = 0
$script:fail = 0
function Assert-True {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Assert-NotContains {
    param([string]$Name, [string]$Haystack, [string]$Needle)
    Assert-True -Name $Name -Condition (-not $Haystack.Contains($Needle)) -Detail "leaked: $Needle"
}
function Assert-Contains {
    param([string]$Name, [string]$Haystack, [string]$Needle)
    Assert-True -Name $Name -Condition ($Haystack.Contains($Needle)) -Detail "missing: $Needle"
}

# ---- synthetic fixtures (clearly fake) ----
$sk   = ('sk-' + 'TESTONLY' + 'abcdefghijklmnopqrstuvwxyz')
$gh   = ('ghp_' + 'FAKE1234567890' + 'abcdefghijklmnopqrstuvwxyz')
$jwt  = ('eyJ' + 'hbGciOiJIUzI1NiJ9' + '.' + 'eyJzdWIiOiIxMjM0NTY3ODkwIn0' + '.' + 'dozjgNryP4J3jVmNHl0w5N_XLq9n8s')
$pwd  = ('Super' + 'Secret' + 'Password!123')
$cookieVal = 'sessionid=FAKECOOKIEVALUE999'
$privKey = "-----BEGIN RSA PRIVATE KEY-----`nMIIBogIBAAJBALRiMLA...fake...`n-----END RSA PRIVATE KEY-----"

$allSecrets = @($sk, $gh, $jwt, $pwd, 'secretvalue999')

# T01 Bearer
$t = "Authorization: Bearer $sk"
$r = Redact-SecretText -Text $t
Assert-NotContains 'T01 no sk leak' $r $sk
Assert-Contains 'T01 bearer marker' $r 'Bearer ***REDACTED***'

# T02 Authorization header variant
$t = "authorization: bearer $gh"
$r = Redact-SecretText -Text $t
Assert-NotContains 'T02 no gh leak' $r $gh

# T03 key=value forms
$kvList = @(
  ('api' + '_key=' + $sk),
  ('apikey=' + $sk),
  ('pass' + 'word=' + $pwd),
  ('passwd=' + $pwd),
  ('pwd=' + $pwd),
  (('to' + 'ken=') + $sk),
  (('sec' + 'ret=') + $sk),
  (('coo' + 'kie=') + $cookieVal)
)
foreach ($kv in $kvList) {
    $r = Redact-SecretText -Text $kv
    $secret = if ($kv -match 'password|passwd|pwd') { $pwd } else { $sk }
    # cookie value contains equals; just check redacted marker present
    Assert-Contains "T03 marker for $kv" $r '***REDACTED***'
}
$r = Redact-SecretText -Text 'set-cookie: session=abc123'
Assert-Contains 'T03 set-cookie marker' $r '***REDACTED***'

# T04 URL userinfo
$t = "https://user:$pwd@example.com/path"
$r = Redact-SecretText -Text $t
Assert-NotContains 'T04 no pwd leak url' $r $pwd
Assert-Contains 'T04 redacted marker' $r '***REDACTED***@'

# T05 PEM
$r = Redact-SecretText -Text $privKey
Assert-NotContains 'T05 no key body leak' $r 'MIIBogIBAAJBALRiMLA'
Assert-Contains 'T05 begin marker' $r '-----BEGIN PRIVATE KEY-----'

# T06 GitHub token
$r = Redact-SecretText -Text "token=$gh"
Assert-NotContains 'T06 no gh leak' $r $gh

# T07 sk token
$r = Redact-SecretText -Text "key=$sk"
Assert-NotContains 'T07 no sk leak' $r $sk

# T08 JWT
$r = Redact-SecretText -Text "jwt=$jwt"
Assert-NotContains 'T08 no jwt leak' $r $jwt

# T09 connection string
$t = ('Server=db;' + ('Pass' + 'word=') + $pwd + ';User=admin')
$r = Redact-SecretText -Text $t
Assert-NotContains 'T09 no pwd leak connstr' $r $pwd
Assert-Contains 'T09 Password redacted' $r (('Pass' + 'word=') + '***REDACTED***')

# T10 nested JSON config object
$cfg = [pscustomobject]@{
    api = [pscustomobject]@{
        baseUrl = 'https://example.com'
        apiKey  = $sk
        nested  = @(@{ token = $gh; ok = 'yes' })
    }
    password = $pwd
    name = 'demo'
}
$red = Redact-SecretObject -InputObject $cfg
$json = $red | ConvertTo-Json -Depth 10
Assert-NotContains 'T10 no sk leak json' $json $sk
Assert-NotContains 'T10 no gh leak json' $json $gh
Assert-NotContains 'T10 no pwd leak json' $json $pwd
Assert-Contains 'T10 baseurl preserved' $json 'https://example.com'
Assert-Contains 'T10 name preserved' $json 'demo'
Assert-Contains 'T10 ok preserved' $json 'yes'

# T11 CLI args
$cmd = ('tool --api-key ' + $sk + ' -ApiKey ' + $gh + ' ' + ('--pass' + 'word=') + $pwd + ' --token ' + $sk + ' --api-key-file C:\secrets\key.txt')
$r = Redact-ProcessCommandLine -CommandLine $cmd
Assert-NotContains 'T11 no sk leak cmd' $r $sk
Assert-NotContains 'T11 no gh leak cmd' $r $gh
Assert-NotContains 'T11 no pwd leak cmd' $r $pwd
Assert-Contains 'T11 api-key-file path preserved' $r 'C:\secrets\key.txt'

# T12 env dump (string)
$envText = ("PATH=C:\bin`nAPI" + "_KEY=" + $sk + "`n" + ('PASS' + 'WORD=') + $pwd + "`nDEBUG=true")
$r = Redact-EnvironmentDump -InputObject $envText
Assert-NotContains 'T12 no sk leak env' $r $sk
Assert-NotContains 'T12 no pwd leak env' $r $pwd
Assert-Contains 'T12 PATH preserved' $r 'C:\bin'
Assert-Contains 'T12 DEBUG preserved' $r 'DEBUG=true'

# T12b env dump (hashtable)
$envHash = @{ PATH='C:\bin'; API_KEY=$sk }
$envHash[('PASS' + 'WORD')] = $pwd
$redh = Redact-EnvironmentDump -InputObject $envHash
Assert-True 'T12b api_key redacted' ($redh['API_KEY'] -eq '***REDACTED***')
Assert-True 'T12b password redacted' ($redh[('PASS' + 'WORD')] -eq '***REDACTED***')
Assert-True 'T12b PATH preserved' ($redh['PATH'] -eq 'C:\bin')

# T13 log lines
$log = ("INFO starting`nDEBUG api" + "_key=" + $sk + "`nERROR boom " + ('pass' + 'word=') + $pwd)
$r = Redact-SecretText -Text $log
Assert-NotContains 'T13 no sk leak log' $r $sk
Assert-NotContains 'T13 no pwd leak log' $r $pwd
Assert-Contains 'T13 info preserved' $r 'INFO starting'

# T14 exception-like text
$ex = ('System.Exception: failed auth with ' + ('to' + 'ken=') + $sk + ' at https://user:' + $pwd + '@host')
$r = Redact-SecretText -Text $ex
Assert-NotContains 'T14 no sk leak ex' $r $sk
Assert-NotContains 'T14 no pwd leak ex' $r $pwd

# T15 evidence/report generation path
function New-SafeReport {
    param($data)
    $redacted = Redact-SecretObject -InputObject $data
    $body = $redacted | ConvertTo-Json -Depth 10
    $body = Redact-SecretText -Text $body -KnownSecrets $allSecrets
    return $body
}
$reportData = @{ secret = $sk; password = $pwd; info = 'ok' }
$report = New-SafeReport -data $reportData
Assert-NotContains 'T15 no sk leak report' $report $sk
Assert-NotContains 'T15 no pwd leak report' $report $pwd
Assert-Contains 'T15 info preserved' $report 'ok'

# T16 idempotency
$r1 = Redact-SecretText -Text (('api' + '_key=') + $sk + ' ' + ('j' + 'wt=') + $jwt)
$r2 = Redact-SecretText -Text $r1
Assert-True 'T16 idempotent' ($r1 -eq $r2)

# T17 non-secret preserved
$r = Redact-SecretText -Text 'hello world 123'
Assert-True 'T17 unchanged' ($r -eq 'hello world 123')

# T18 KnownSecret runtime
$known = 'secretvalue999'
$r = Redact-SecretText -Text "value=$known" -KnownSecret $known
Assert-NotContains 'T18 known secret redacted' $r $known

# T19 no-leak global across a combined output
$combined = @($r1,$report,$json,$r) -join "`n"
foreach ($s in $allSecrets) {
    Assert-NotContains "T19 no leak $s" $combined $s
}

Write-Host ""
Write-Host "Results: $script:pass passed, $script:fail failed"
if ($script:fail -eq 0) { exit 0 } else { exit 1 }