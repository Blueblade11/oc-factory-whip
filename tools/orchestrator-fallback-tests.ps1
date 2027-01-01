<#
.SYNOPSIS
    Offline test suite for tools\orchestrator-fallback.ps1 (board task T228 /
    issue #315, host-adapter follow-through T351 / issue #432).

.DESCRIPTION
    Exercises the reachable / unreachable / recovery paths against TEMPORARY config
    copies and a local mock HTTP server - the live OpenCode config, scheduled tasks
    and any inference server are never touched, and no network call leaves the
    loopback interface (the suite is deterministic offline; run it with:
      pwsh tools\orchestrator-fallback-tests.ps1  or
      powershell -NoProfile -ExecutionPolicy Bypass -File tools\orchestrator-fallback-tests.ps1).

    Every model/URL value is synthetic (demo/*, loopback mock); the suite also
    asserts the shipped tool carries no host inference identity.

    Coverage:
      T01 reachable + already-primary  -> no-op, exit 0, no write/backup
      T02 unreachable -> fallback applied, exit 2, JSON valid, only
          agents.orchestrator.model changed, backup made
      T03 idempotent re-run            -> no-op, exit 0, file hash unchanged,
          no extra backup
      T04 recovery (reachable again)   -> primary restored, exit 3
      T05 operator-pin guard            -> refuses (exit 1, no write) unless -Force
      T06 -ProbeOnly                    -> never writes; exit 0/4 reachable/unreachable
      T07 -Force on operator pin        -> applies fallback, exit 2
      T08 formatting preserved          -> exactly the model line differs; tabs intact
      T09 corrupt config                -> fails closed (exit 1, no write)
      T10 missing model key             -> inserted, JSON valid, exit 2
      T11 host adapter drives values    -> adapter models/probe applied
      T12 explicit parameters win       -> CLI overrides adapter values
      T13 no adapter installed          -> opt-in no-op, exit 0, no write
      T14 invalid adapter               -> malformed/unknown key/incomplete fail
                                            closed (exit 1, no write)
      T15 probe optional                -> no probe URL => primary enforced
      T16 probe key file                -> bearer token read at run time, never printed
      T17 no host identity              -> shipped tool text carries no provider/
                                            model/endpoint/port/key/user path

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\orchestrator-fallback-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'orchestrator-fallback.ps1'
if (-not (Test-Path -LiteralPath $scriptPath)) { throw "script not found: $scriptPath" }

$work = Join-Path $env:TEMP ('opencode\orchestrator-fallback-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

# ---- synthetic host values (no real provider/model identity) --------------
$primaryModel = 'demo/primary-orchestrator'
$fallbackModel = 'demo/fallback-orchestrator'
$defaultModel = 'demo/default-model'

# ---- fixture (tab-indented, mirrors the OpenCode config shape) -------------
$fixture = @"
{
	"`$schema": "https://opencode.ai/config.json",
	"model": "$defaultModel",
	"agents": {
		"build": {
			"steps": 500,
			"model": "$defaultModel"
		},
		"orchestrator": {
			"steps": 500,
			"model": "$primaryModel"
		},
		"general": {
			"steps": 500,
			"model": "$defaultModel"
		}
	},
	"experimental": {
		"subagent_depth": 2
	}
}
"@

function New-TestConfig {
    param([string]$Name, [string]$Text)
    $p = Join-Path $work $Name
    [System.IO.File]::WriteAllText($p, $Text, (New-Object System.Text.UTF8Encoding($false)))
    return $p
}

function New-TestAdapter {
    param([string]$Name, [string]$Json)
    $p = Join-Path $work $Name
    [System.IO.File]::WriteAllText($p, $Json, (New-Object System.Text.UTF8Encoding($false)))
    return $p
}

function Get-FileHashText { param([string]$Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }

function Invoke-Fallback {
    param([hashtable]$Extra = @{})
    $args2 = @{
        ConfigPath = $cfgPath; Quiet = $true
        PrimaryModel = $primaryModel; FallbackModel = $fallbackModel
    } + $Extra
    & $scriptPath @args2
    return $LASTEXITCODE
}

# ---- mock HTTP server (loopback HttpListener, answers any GET) -------------
function Get-FreePort {
    $l = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 0
    $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
    return $port
}

function Start-MockServer {
    # In-process runspace (no child process): cleanup stops the shared listener
    # and unblocks GetContext, so the suite exits promptly on PS 5.1 and PS 7.
    param([string]$RequireToken = '')
    $port = Get-FreePort
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add("http://127.0.0.1:$port/")
    $listener.Start()
    $ps = [powershell]::Create()
    $null = $ps.AddScript({
        param($listener, $requireToken)
        while ($listener.IsListening) {
            try {
                $ctx = $listener.GetContext()
                $authorized = $true
                if ($requireToken) {
                    $auth = [string]$ctx.Request.Headers['Authorization']
                    $authorized = ($auth -eq "Bearer $requireToken")
                }
                if ($authorized) {
                    $body = [System.Text.Encoding]::UTF8.GetBytes('{"data":[{"id":"mock-model"}]}')
                    $ctx.Response.StatusCode = 200
                }
                else {
                    $body = [System.Text.Encoding]::UTF8.GetBytes('{"error":"unauthorized"}')
                    $ctx.Response.StatusCode = 401
                }
                $ctx.Response.ContentType = 'application/json'
                $ctx.Response.ContentLength64 = $body.Length
                $ctx.Response.OutputStream.Write($body, 0, $body.Length)
                $ctx.Response.Close()
            }
            catch { break }
        }
    }).AddArgument($listener).AddArgument($RequireToken)
    $handle = $ps.BeginInvoke()
    return @{ Port = $port; Listener = $listener; PowerShell = $ps; Handle = $handle }
}

function Stop-MockServer {
    param($Mock)
    if (-not $Mock) { return }
    try { $Mock.Listener.Stop() } catch { }
    try { $Mock.Listener.Close() } catch { }
    try { $null = $Mock.PowerShell.EndInvoke($Mock.Handle) } catch { }
    try { $Mock.PowerShell.Dispose() } catch { }
}

$mock = $null
$authMock = $null

try {
    $mock = Start-MockServer
    $availableUrl = "http://127.0.0.1:$($mock.Port)/v1/models"
    $unavailableUrl = "http://127.0.0.1:$(Get-FreePort)/v1/models"

    # ---- T01: reachable + already primary => no-op ------------------------
    Write-Host 'T01 reachable + already primary -> no-op'
    $cfgPath = New-TestConfig 't01.json' $fixture
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; BackupDir = (Join-Path $work 'bk-t01') }
    Assert 'T01 exit 0' ($code -eq 0) "got $code"
    Assert 'T01 file unchanged' ((Get-FileHashText $cfgPath) -eq $h0)
    Assert 'T01 no backup created' (-not (Test-Path (Join-Path $work 'bk-t01')))

    # ---- T02: unreachable => fallback applied ------------------------------
    Write-Host 'T02 unreachable -> fallback applied'
    $cfgPath = New-TestConfig 't02.json' $fixture
    $bk = Join-Path $work 'bk-t02'
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = $bk }
    Assert 'T02 exit 2 (fallback applied)' ($code -eq 2) "got $code"
    $j = $null
    try { $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json } catch { $j = $null }
    Assert 'T02 JSON valid' ($null -ne $j)
    if ($null -eq $j) { throw 'T02: modified config does not parse - aborting' }
    Assert 'T02 orchestrator model = fallback' ($j.agents.orchestrator.model -eq $fallbackModel) "got '$($j.agents.orchestrator.model)'"
    Assert 'T02 top-level model unchanged' ($j.model -eq $defaultModel)
    Assert 'T02 other agents unchanged' (($j.agents.build.model -eq $defaultModel) -and ($j.agents.general.model -eq $defaultModel) -and ($j.agents.orchestrator.steps -eq 500))
    $backups = @(Get-ChildItem -Recurse -Filter 'opencode.json' -Path $bk -ErrorAction SilentlyContinue)
    Assert 'T02 backup created' ($backups.Count -eq 1) "count=$($backups.Count)"
    $t02After = Get-FileHashText $cfgPath

    # ---- T03: idempotent re-run --------------------------------------------
    Write-Host 'T03 idempotent re-run -> no-op'
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = $bk }
    Assert 'T03 exit 0' ($code -eq 0) "got $code"
    Assert 'T03 file unchanged' ((Get-FileHashText $cfgPath) -eq $t02After)
    $backups = @(Get-ChildItem -Recurse -Filter 'opencode.json' -Path $bk -ErrorAction SilentlyContinue)
    Assert 'T03 no extra backup' ($backups.Count -eq 1) "count=$($backups.Count)"

    # ---- T04: recovery when the provider returns ---------------------------
    Write-Host 'T04 recovery -> primary restored'
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; BackupDir = $bk }
    Assert 'T04 exit 3 (recovery applied)' ($code -eq 3) "got $code"
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T04 orchestrator model = primary' ($j.agents.orchestrator.model -eq $primaryModel) "got '$($j.agents.orchestrator.model)'"
    $t04Hash = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; BackupDir = $bk }
    Assert 'T04b steady-state no-op' ($code -eq 0 -and (Get-FileHashText $cfgPath) -eq $t04Hash) "got $code"

    # ---- T05: operator-pin guard --------------------------------------------
    Write-Host 'T05 operator-pin guard'
    $fixtureCustom = @"
{
	"model": "$defaultModel",
	"agents": {
		"build": {
			"steps": 500,
			"model": "$defaultModel"
		},
		"orchestrator": {
			"steps": 500,
			"model": "operator/custom-model"
		},
		"general": {
			"steps": 500,
			"model": "$defaultModel"
		}
	},
	"experimental": {
		"subagent_depth": 2
	}
}
"@
    $cfgPath = New-TestConfig 't05.json' $fixtureCustom
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = (Join-Path $work 'bk-t05') }
    Assert 'T05 refuses without -Force (exit 1)' ($code -eq 1) "got $code"
    Assert 'T05 file unchanged' ((Get-FileHashText $cfgPath) -eq $h0)
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = (Join-Path $work 'bk-t05'); Force = $true }
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T05 -Force applies fallback (exit 2)' ($code -eq 2 -and $j.agents.orchestrator.model -eq $fallbackModel) "got $code / '$($j.agents.orchestrator.model)'"

    # ---- T06: -ProbeOnly never writes ---------------------------------------
    Write-Host 'T06 -ProbeOnly diagnostics'
    $cfgPath = New-TestConfig 't06.json' $fixture
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; ProbeOnly = $true; BackupDir = (Join-Path $work 'bk-t06') }
    Assert 'T06 reachable -> exit 0, no write' ($code -eq 0 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; ProbeOnly = $true; BackupDir = (Join-Path $work 'bk-t06') }
    Assert 'T06 unavailable -> exit 4, no write' ($code -eq 4 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"

    # ---- T07: -Force on operator pin while reachable -------------------------
    Write-Host 'T07 -Force overwrites operator pin even when reachable'
    $cfgPath = New-TestConfig 't07.json' $fixtureCustom
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; BackupDir = (Join-Path $work 'bk-t07'); Force = $true }
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T07 -Force applies primary (exit 3)' ($code -eq 3 -and $j.agents.orchestrator.model -eq $primaryModel) "got $code / '$($j.agents.orchestrator.model)'"

    # ---- T08: formatting preserved (only the model line differs) -------------
    Write-Host 'T08 formatting preserved'
    $cfgPath = New-TestConfig 't08.json' $fixture
    $before = [System.IO.File]::ReadAllLines($cfgPath)
    $null = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = (Join-Path $work 'bk-t08') }
    $after = [System.IO.File]::ReadAllLines($cfgPath)
    Assert 'T08 same line count' ($before.Count -eq $after.Count) "$($before.Count) vs $($after.Count)"
    $diff = @(Compare-Object $before $after)
    Assert 'T08 exactly one line differs' ($diff.Count -eq 2) "diff=$($diff.Count)"
    $changedLine = ($diff | Where-Object { $_.SideIndicator -eq '=>' } | Select-Object -First 1).InputObject
    Assert 'T08 changed line is the orchestrator model line (tabs intact)' ($changedLine -match ('^\t\t\t"model": "' + [regex]::Escape($fallbackModel) + '",?$')) "'$changedLine'"

    # ---- T09: corrupt config fails closed ------------------------------------
    Write-Host 'T09 corrupt config fails closed'
    $cfgPath = New-TestConfig 't09.json' '{ this is not json'
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = (Join-Path $work 'bk-t09') }
    Assert 'T09 exit 1, no write' ($code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"

    # ---- T10: missing model key gets inserted --------------------------------
    Write-Host 'T10 missing model key inserted'
    $fixtureNoModel = @"
{
	"model": "$defaultModel",
	"agents": {
		"orchestrator": {
			"steps": 500
		}
	}
}
"@
    $cfgPath = New-TestConfig 't10.json' $fixtureNoModel
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = (Join-Path $work 'bk-t10') }
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T10 exit 2 + key inserted + JSON valid' ($code -eq 2 -and $j.agents.orchestrator.model -eq $fallbackModel -and $j.agents.orchestrator.steps -eq 500) "got $code / '$($j.agents.orchestrator.model)'"

    # ---- T11: host adapter drives values -------------------------------------
    Write-Host 'T11 host adapter drives models and probe'
    $cfgPath = New-TestConfig 't11.json' $fixture
    $adapter = New-TestAdapter 'adapter-t11.json' (@{
        schema = 1; agent = 'orchestrator'; primaryModel = $primaryModel; fallbackModel = $fallbackModel
        probeUrl = $unavailableUrl; timeoutSec = 5
    } | ConvertTo-Json)
    & $scriptPath -ConfigPath $cfgPath -AdapterPath $adapter -Quiet
    $code = $LASTEXITCODE
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T11 adapter applied fallback (exit 2)' ($code -eq 2 -and $j.agents.orchestrator.model -eq $fallbackModel) "got $code / '$($j.agents.orchestrator.model)'"

    # ---- T12: explicit parameters win over the adapter ----------------------
    Write-Host 'T12 explicit parameters win over the adapter'
    $cfgPath = New-TestConfig 't12.json' $fixture
    $adapter = New-TestAdapter 'adapter-t12.json' (@{
        schema = 1; primaryModel = 'adapter/primary'; fallbackModel = 'adapter/fallback'
        probeUrl = $unavailableUrl
    } | ConvertTo-Json)
    & $scriptPath -ConfigPath $cfgPath -AdapterPath $adapter -PrimaryModel $primaryModel -FallbackModel $fallbackModel -Quiet
    $code = $LASTEXITCODE
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T12 CLI values override adapter (exit 2)' ($code -eq 2 -and $j.agents.orchestrator.model -eq $fallbackModel) "got $code / '$($j.agents.orchestrator.model)'"

    # ---- T13: no adapter installed => opt-in no-op ---------------------------
    Write-Host 'T13 no adapter installed -> opt-in no-op'
    $cfgPath = New-TestConfig 't13.json' $fixture
    $h0 = Get-FileHashText $cfgPath
    $missingAdapter = Join-Path $work 'does-not-exist.json'
    & $scriptPath -ConfigPath $cfgPath -AdapterPath $missingAdapter -Quiet
    $code = $LASTEXITCODE
    Assert 'T13 exit 0, no write' ($code -eq 0 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"

    # ---- T14: invalid adapter fails closed ------------------------------------
    Write-Host 'T14 invalid adapter fails closed'
    foreach ($case in @(
        @{ Name = 'malformed JSON'; Json = '{ not json' },
        @{ Name = 'unknown key';    Json = '{"schema":1,"primaryModel":"a/b","fallbackModel":"c/d","bogus":true}' },
        @{ Name = 'unsupported schema'; Json = '{"schema":2,"primaryModel":"a/b","fallbackModel":"c/d"}' },
        @{ Name = 'missing models'; Json = '{"schema":1,"probeUrl":"http://127.0.0.1:1/"}' },
        @{ Name = 'wrong type';     Json = '{"schema":1,"primaryModel":5,"fallbackModel":"c/d"}' }
    )) {
        $cfgPath = New-TestConfig ('t14-' + ($case.Name -replace '[^a-z0-9]+', '-') + '.json') $fixture
        $h0 = Get-FileHashText $cfgPath
        $adapter = New-TestAdapter ('adapter-t14-' + ($case.Name -replace '[^a-z0-9]+', '-') + '.json') $case.Json
        & $scriptPath -ConfigPath $cfgPath -AdapterPath $adapter -Quiet
        $code = $LASTEXITCODE
        Assert "T14 $($case.Name): exit 1, no write" ($code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"
    }

    # ---- T15: probe is optional ----------------------------------------------
    Write-Host 'T15 probe optional -> primary enforced'
    $cfgPath = New-TestConfig 't15.json' $fixture
    $j0 = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    $j0.agents.orchestrator.model = $fallbackModel
    [System.IO.File]::WriteAllText($cfgPath, ($j0 | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    $adapter = New-TestAdapter 'adapter-t15.json' (@{
        schema = 1; primaryModel = $primaryModel; fallbackModel = $fallbackModel
    } | ConvertTo-Json)
    & $scriptPath -ConfigPath $cfgPath -AdapterPath $adapter -Quiet
    $code = $LASTEXITCODE
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T15 no probe => recovery to primary (exit 3)' ($code -eq 3 -and $j.agents.orchestrator.model -eq $primaryModel) "got $code / '$($j.agents.orchestrator.model)'"

    # ---- T16: probe key file (bearer) is used but never printed --------------
    Write-Host 'T16 probe key file used, never printed'
    $token = 'unit-test-token-' + [guid]::NewGuid().ToString('N')
    $keyFile = Join-Path $work 'probe-token.txt'
    [System.IO.File]::WriteAllText($keyFile, $token, (New-Object System.Text.UTF8Encoding($false)))
    $authMock = Start-MockServer -RequireToken $token
    $authUrl = "http://127.0.0.1:$($authMock.Port)/v1/models"
    $adapter = New-TestAdapter 'adapter-t16.json' (@{
        schema = 1; primaryModel = $primaryModel; fallbackModel = $fallbackModel
        probeUrl = $authUrl; probeKeyFile = $keyFile
    } | ConvertTo-Json)
    # Config starts on the fallback: an authorized probe must recover it.
    $cfgPath = New-TestConfig 't16.json' $fixture
    $j0 = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    $j0.agents.orchestrator.model = $fallbackModel
    [System.IO.File]::WriteAllText($cfgPath, ($j0 | ConvertTo-Json -Depth 20), (New-Object System.Text.UTF8Encoding($false)))
    $out = (& $scriptPath -ConfigPath $cfgPath -AdapterPath $adapter *>&1 | Out-String)
    $code = $LASTEXITCODE
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T16 authorized probe => recovery (exit 3)' ($code -eq 3 -and $j.agents.orchestrator.model -eq $primaryModel) "got $code / '$($j.agents.orchestrator.model)'"
    Assert 'T16 token never printed' (-not $out.Contains($token))

    # ---- T17: shipped tool carries no host inference identity ---------------
    Write-Host 'T17 shipped tool carries no host inference identity'
    $toolText = [System.IO.File]::ReadAllText($scriptPath)
    # Assembled from fragments so this suite source stays identity-free (T360 / #441).
    $hostIdPatterns = @(
        @('bas', 'alt'),
        @('qwen', '4'),
        @('qwen', '3'),
        @('qwen3', '5'),
        @('kimi', '-k3'),
        @('opencode', '-go'),
        @('deep', 'seek'),
        @('llama', '-local'),
        @('llama', '-server'),
        @('llama', '\.cpp'),
        @('127', '\.0\.0\.1'),
        @('10', '\.0\.0\.'),
        @(':', '8080'),
        @(':', '8081'),
        @(':', '8791'),
        @(':', '8090'),
        @('api-', 'key'),
        @('C:', '\\Users\\<user>'),
        @('USER', 'PROFILE')
    ) | ForEach-Object { $_ -join '' }
    foreach ($hp in $hostIdPatterns) {
        $found = [regex]::Matches($toolText, $hp, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        Assert "T17 no '$hp'" ($found.Count -eq 0) "found $($found.Count)"
    }

    Write-Host ''
    Write-Host "RESULT: $($script:pass) passed, $($script:fail) failed"
    if ($script:fail -gt 0) { exit 1 }
    exit 0
}
finally {
    Stop-MockServer $mock
    Stop-MockServer $authMock
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
