<#
.SYNOPSIS
    Offline test suite for tools\perry-fallback.ps1 (board task T058 / D-019).

.DESCRIPTION
    Exercises the available / unavailable / recovery paths against TEMPORARY
    config copies and a local mock HTTP server - the live OpenCode config, the
    live AGENTS.md, scheduled tasks and Basalt-Ada are never touched, and no
    network call leaves the loopback interface (the suite is deterministic
    offline; run it with:  pwsh tools\perry-fallback-tests.ps1  or
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\perry-fallback-tests.ps1).

    Coverage:
      T01 available + already-external  -> no-op, exit 0, no write/backup
      T02 unavailable + external        -> fallback applied, exit 2, JSON valid,
                                           only agents.plan.model changed, backup made
      T03 idempotent re-run             -> no-op, exit 0, file hash unchanged,
                                           no extra backup
      T04 recovery (available again)    -> external restored, exit 3
      T05 operator-pin guard            -> refuses (exit 1, no write) unless -Force
      T06 -ProbeOnly                    -> never writes; exit 0/4 reachable/unavailable
      T07 -HoldFallback                 -> no auto-recovery while held
      T08 formatting preserved          -> exactly the model line differs; tabs intact
      T09 corrupt config                -> fails closed (exit 1, no write)
      T10 missing model key             -> inserted, JSON valid, exit 2

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\perry-fallback-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptPath = Join-Path $PSScriptRoot 'perry-fallback.ps1'
if (-not (Test-Path -LiteralPath $scriptPath)) { throw "script not found: $scriptPath" }

$work = Join-Path $env:TEMP ('opencode\perry-fallback-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

# ---- fixture (tab-indented, mirrors the live config shape) ----------------
$fixture = @"
{
	"`$schema": "https://opencode.ai/config.json",
	"model": "basalt/qwen4-local",
	"agents": {
		"build": {
			"steps": 500,
			"model": "basalt/qwen4-local"
		},
		"plan": {
			"steps": 500,
			"model": "vercel/deepseek/deepseek-v4.1-flash-1214"
		},
		"general": {
			"steps": 500,
			"model": "basalt/qwen4-local"
		}
	},
	"experimental": {
		"subagent_depth": 1
	}
}
"@

function New-TestConfig {
    param([string]$Name, [string]$Text)
    $p = Join-Path $work $Name
    [System.IO.File]::WriteAllText($p, $Text, (New-Object System.Text.UTF8Encoding($false)))
    return $p
}

function Get-FileHashText { param([string]$Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }

function Invoke-Fallback {
    param([hashtable]$Extra = @{})
    $args2 = @{ ConfigPath = $cfgPath; Quiet = $true } + $Extra
    & $scriptPath @args2
    return $LASTEXITCODE
}

# ---- mock OpenCode Go server (loopback HttpListener, answers any GET) -----
function Get-FreePort {
    $l = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 0
    $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
    return $port
}

function Start-MockGo {
    $port = Get-FreePort
    $job = Start-Job -ScriptBlock {
        param($port)
        try {
            $l = New-Object System.Net.HttpListener
            $l.Prefixes.Add("http://127.0.0.1:$port/")
            $l.Start()
            while ($l.IsListening) {
                try {
                    $ctx = $l.GetContext()
                    $body = [System.Text.Encoding]::UTF8.GetBytes('{"data":[{"id":"deepseek-v4.1-flash"}]}')
                    $ctx.Response.StatusCode = 200
                    $ctx.Response.ContentType = 'application/json'
                    $ctx.Response.ContentLength64 = $body.Length
                    $ctx.Response.OutputStream.Write($body, 0, $body.Length)
                    $ctx.Response.Close()
                }
                catch { if (-not $l.IsListening) { break } }
            }
        }
        catch { Write-Output "MOCK-ERR: $_" }
    } -ArgumentList $port
    # wait until the listener accepts TCP connections
    $deadline = (Get-Date).AddSeconds(15)
    $ready = $false
    while ((Get-Date) -lt $deadline -and -not $ready) {
        try {
            $c = New-Object System.Net.Sockets.TcpClient
            $c.Connect('127.0.0.1', $port); $c.Close(); $ready = $true
        }
        catch { Start-Sleep -Milliseconds 100 }
    }
    if (-not $ready) { Stop-Job $job; Remove-Job $job -Force; throw "mock server did not start on port $port" }
    return @{ Port = $port; Job = $job }
}

function Stop-MockGo { param($Mock) if ($Mock) { Stop-Job $Mock.Job -ErrorAction SilentlyContinue; Remove-Job $Mock.Job -Force -ErrorAction SilentlyContinue } }

$mock = $null
try {
    $mock = Start-MockGo
    $availableUrl = "http://127.0.0.1:$($mock.Port)/"
    $unavailableUrl = "http://127.0.0.1:$(Get-FreePort)/"   # port with no listener => connection refused

    # ---- T01: available + already external => no-op ------------------------
    Write-Host 'T01 available + already external -> no-op'
    $cfgPath = New-TestConfig 't01.json' $fixture
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; BackupDir = (Join-Path $work 'bk-t01') }
    Assert 'T01 exit 0' ($code -eq 0) "got $code"
    Assert 'T01 file unchanged' ((Get-FileHashText $cfgPath) -eq $h0)
    Assert 'T01 no backup created' (-not (Test-Path (Join-Path $work 'bk-t01')))

    # ---- T02: unavailable => fallback applied ------------------------------
    Write-Host 'T02 unavailable -> fallback applied'
    $cfgPath = New-TestConfig 't02.json' $fixture
    $bk = Join-Path $work 'bk-t02'
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = $bk }
    Assert 'T02 exit 2 (fallback applied)' ($code -eq 2) "got $code"
    $j = $null
    try { $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json } catch { $j = $null }
    Assert 'T02 JSON valid' ($null -ne $j)
    if ($null -eq $j) { throw 'T02: modified config does not parse - aborting' }
    Assert 'T02 plan model = fallback' ($j.agents.plan.model -eq 'basalt/qwen4-local') "got '$($j.agents.plan.model)'"
    Assert 'T02 top-level model unchanged' ($j.model -eq 'basalt/qwen4-local')
    Assert 'T02 other agents unchanged' (($j.agents.build.model -eq 'basalt/qwen4-local') -and ($j.agents.general.model -eq 'basalt/qwen4-local') -and ($j.agents.plan.steps -eq 500))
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

    # ---- T04: recovery when provider returns --------------------------------
    Write-Host 'T04 recovery -> external restored'
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; BackupDir = $bk }
    Assert 'T04 exit 3 (recovery applied)' ($code -eq 3) "got $code"
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T04 plan model = external' ($j.agents.plan.model -eq 'vercel/deepseek/deepseek-v4.1-flash-1214') "got '$($j.agents.plan.model)'"
    $t04Hash = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; BackupDir = $bk }
    Assert 'T04b steady-state no-op' ($code -eq 0 -and (Get-FileHashText $cfgPath) -eq $t04Hash) "got $code"

    # ---- T05: operator-pin guard --------------------------------------------
    Write-Host 'T05 operator-pin guard'
    $fixtureCustom = $fixture.Replace('"vercel/deepseek/deepseek-v4.1-flash-1214"', '"operator/custom-model"')
    $cfgPath = New-TestConfig 't05.json' $fixtureCustom
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = (Join-Path $work 'bk-t05') }
    Assert 'T05 refuses without -Force (exit 1)' ($code -eq 1) "got $code"
    Assert 'T05 file unchanged' ((Get-FileHashText $cfgPath) -eq $h0)
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = (Join-Path $work 'bk-t05'); Force = $true }
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T05 -Force applies fallback (exit 2)' ($code -eq 2 -and $j.agents.plan.model -eq 'basalt/qwen4-local') "got $code / '$($j.agents.plan.model)'"

    # ---- T06: -ProbeOnly never writes ---------------------------------------
    Write-Host 'T06 -ProbeOnly diagnostics'
    $cfgPath = New-TestConfig 't06.json' $fixture
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; ProbeOnly = $true; BackupDir = (Join-Path $work 'bk-t06') }
    Assert 'T06 reachable -> exit 0, no write' ($code -eq 0 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; ProbeOnly = $true; BackupDir = (Join-Path $work 'bk-t06') }
    Assert 'T06 unavailable -> exit 4, no write' ($code -eq 4 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"

    # ---- T07: -HoldFallback --------------------------------------------------
    Write-Host 'T07 -HoldFallback suppresses auto-recovery'
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = (Join-Path $work 'bk-t07') }  # apply fallback first
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; HoldFallback = $true; BackupDir = (Join-Path $work 'bk-t07') }
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T07 held at fallback (exit 0)' ($code -eq 0 -and $j.agents.plan.model -eq 'basalt/qwen4-local') "got $code / '$($j.agents.plan.model)'"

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
    Assert 'T08 changed line is the plan model line (tabs intact)' ($changedLine -match '^\t\t\t"model": "basalt/qwen4-local",?$') "'$changedLine'"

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
	"model": "basalt/qwen4-local",
	"agents": {
		"plan": {
			"steps": 500
		}
	}
}
"@
    $cfgPath = New-TestConfig 't10.json' $fixtureNoModel
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; BackupDir = (Join-Path $work 'bk-t10') }
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T10 exit 2 + key inserted + JSON valid' ($code -eq 2 -and $j.agents.plan.model -eq 'basalt/qwen4-local' -and $j.agents.plan.steps -eq 500) "got $code / '$($j.agents.plan.model)'"

    Write-Host ''
    Write-Host "RESULT: $($script:pass) passed, $($script:fail) failed"
    if ($script:fail -gt 0) { exit 1 }
    exit 0
}
finally {
    Stop-MockGo $mock
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
