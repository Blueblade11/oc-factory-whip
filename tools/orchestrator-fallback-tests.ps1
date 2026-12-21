<#
.SYNOPSIS
    Offline test suite for tools\orchestrator-fallback.ps1 (board task T228 / issue #315).

.DESCRIPTION
    Exercises the reachable / unreachable / recovery paths against TEMPORARY config
    copies and a local mock HTTP server - the live OpenCode config, scheduled tasks
    and Basalt-Ada are never touched, and no network call leaves the loopback
    interface (the suite is deterministic offline; run it with:
      pwsh tools\orchestrator-fallback-tests.ps1  or
      powershell -NoProfile -ExecutionPolicy Bypass -File tools\orchestrator-fallback-tests.ps1).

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
		"orchestrator": {
			"steps": 500,
			"model": "basalt/qwen4-local"
		},
		"general": {
			"steps": 500,
			"model": "basalt/qwen4-local"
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

function Get-FileHashText { param([string]$Path) (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }

function Invoke-Fallback {
    param([hashtable]$Extra = @{})
    $args2 = @{ ConfigPath = $cfgPath; Quiet = $true } + $Extra
    & $scriptPath @args2
    return $LASTEXITCODE
}

# ---- mock Basalt-Ada server (loopback HttpListener, answers any GET) -----
function Get-FreePort {
    $l = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 0
    $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
    return $port
}

function Start-MockBasalt {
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
                    $body = [System.Text.Encoding]::UTF8.GetBytes('{"data":[{"id":"qwen4-local"}]}')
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

function Stop-MockBasalt { param($Mock) if ($Mock) { Stop-Job $Mock.Job -ErrorAction SilentlyContinue; Remove-Job $Mock.Job -Force -ErrorAction SilentlyContinue } }

$mock = $null
$keyFile = Join-Path $work 'basalt-api-key.txt'
[System.IO.File]::WriteAllText($keyFile, 'test-key-123', (New-Object System.Text.UTF8Encoding($false)))

try {
    $mock = Start-MockBasalt
    $availableUrl = "http://127.0.0.1:$($mock.Port)/v1/models"
    $unavailableUrl = "http://127.0.0.1:$(Get-FreePort)/v1/models"

    # ---- T01: reachable + already primary => no-op ------------------------
    Write-Host 'T01 reachable + already primary -> no-op'
    $cfgPath = New-TestConfig 't01.json' $fixture
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; KeyFile = $keyFile; BackupDir = (Join-Path $work 'bk-t01') }
    Assert 'T01 exit 0' ($code -eq 0) "got $code"
    Assert 'T01 file unchanged' ((Get-FileHashText $cfgPath) -eq $h0)
    Assert 'T01 no backup created' (-not (Test-Path (Join-Path $work 'bk-t01')))

    # ---- T02: unreachable => fallback applied ------------------------------
    Write-Host 'T02 unreachable -> fallback applied'
    $cfgPath = New-TestConfig 't02.json' $fixture
    $bk = Join-Path $work 'bk-t02'
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; KeyFile = $keyFile; BackupDir = $bk }
    Assert 'T02 exit 2 (fallback applied)' ($code -eq 2) "got $code"
    $j = $null
    try { $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json } catch { $j = $null }
    Assert 'T02 JSON valid' ($null -ne $j)
    if ($null -eq $j) { throw 'T02: modified config does not parse - aborting' }
    Assert 'T02 orchestrator model = fallback' ($j.agents.orchestrator.model -eq 'opencode-go/hy4-flash') "got '$($j.agents.orchestrator.model)'"
    Assert 'T02 top-level model unchanged' ($j.model -eq 'basalt/qwen4-local')
    Assert 'T02 other agents unchanged' (($j.agents.build.model -eq 'basalt/qwen4-local') -and ($j.agents.general.model -eq 'basalt/qwen4-local') -and ($j.agents.orchestrator.steps -eq 500))
    $backups = @(Get-ChildItem -Recurse -Filter 'opencode.json' -Path $bk -ErrorAction SilentlyContinue)
    Assert 'T02 backup created' ($backups.Count -eq 1) "count=$($backups.Count)"
    $t02After = Get-FileHashText $cfgPath

    # ---- T03: idempotent re-run --------------------------------------------
    Write-Host 'T03 idempotent re-run -> no-op'
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; KeyFile = $keyFile; BackupDir = $bk }
    Assert 'T03 exit 0' ($code -eq 0) "got $code"
    Assert 'T03 file unchanged' ((Get-FileHashText $cfgPath) -eq $t02After)
    $backups = @(Get-ChildItem -Recurse -Filter 'opencode.json' -Path $bk -ErrorAction SilentlyContinue)
    Assert 'T03 no extra backup' ($backups.Count -eq 1) "count=$($backups.Count)"

    # ---- T04: recovery when Basalt returns ----------------------------------
    Write-Host 'T04 recovery -> primary restored'
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; KeyFile = $keyFile; BackupDir = $bk }
    Assert 'T04 exit 3 (recovery applied)' ($code -eq 3) "got $code"
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T04 orchestrator model = primary' ($j.agents.orchestrator.model -eq 'basalt/qwen4-local') "got '$($j.agents.orchestrator.model)'"
    $t04Hash = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; KeyFile = $keyFile; BackupDir = $bk }
    Assert 'T04b steady-state no-op' ($code -eq 0 -and (Get-FileHashText $cfgPath) -eq $t04Hash) "got $code"

    # ---- T05: operator-pin guard --------------------------------------------
    Write-Host 'T05 operator-pin guard'
    $fixtureCustom = $fixture.Replace('"basalt/qwen4-local"', '"operator/custom-model"')  # careful: replaces all occurrences
    # Restore build/general to basalt? The replace-all makes all basalt/qwen4-local -> operator/custom-model including top-level/agents.
    # Rebuild a targeted fixture instead:
    $fixtureCustom = @"
{
	"`$schema": "https://opencode.ai/config.json",
	"model": "basalt/qwen4-local",
	"agents": {
		"build": {
			"steps": 500,
			"model": "basalt/qwen4-local"
		},
		"orchestrator": {
			"steps": 500,
			"model": "operator/custom-model"
		},
		"general": {
			"steps": 500,
			"model": "basalt/qwen4-local"
		}
	},
	"experimental": {
		"subagent_depth": 2
	}
}
"@
    $cfgPath = New-TestConfig 't05.json' $fixtureCustom
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; KeyFile = $keyFile; BackupDir = (Join-Path $work 'bk-t05') }
    Assert 'T05 refuses without -Force (exit 1)' ($code -eq 1) "got $code"
    Assert 'T05 file unchanged' ((Get-FileHashText $cfgPath) -eq $h0)
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; KeyFile = $keyFile; BackupDir = (Join-Path $work 'bk-t05'); Force = $true }
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T05 -Force applies fallback (exit 2)' ($code -eq 2 -and $j.agents.orchestrator.model -eq 'opencode-go/hy4-flash') "got $code / '$($j.agents.orchestrator.model)'"

    # ---- T06: -ProbeOnly never writes ---------------------------------------
    Write-Host 'T06 -ProbeOnly diagnostics'
    $cfgPath = New-TestConfig 't06.json' $fixture
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; KeyFile = $keyFile; ProbeOnly = $true; BackupDir = (Join-Path $work 'bk-t06') }
    Assert 'T06 reachable -> exit 0, no write' ($code -eq 0 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; KeyFile = $keyFile; ProbeOnly = $true; BackupDir = (Join-Path $work 'bk-t06') }
    Assert 'T06 unavailable -> exit 4, no write' ($code -eq 4 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"

    # ---- T07: -Force on operator pin (already covered; extra scenario) --------
    Write-Host 'T07 -Force overwrites operator pin even when reachable'
    $cfgPath = New-TestConfig 't07.json' $fixtureCustom
    $code = Invoke-Fallback @{ ProbeUrl = $availableUrl; KeyFile = $keyFile; BackupDir = (Join-Path $work 'bk-t07'); Force = $true }
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T07 -Force applies primary (exit 3)' ($code -eq 3 -and $j.agents.orchestrator.model -eq 'basalt/qwen4-local') "got $code / '$($j.agents.orchestrator.model)'"

    # ---- T08: formatting preserved (only the model line differs) -------------
    Write-Host 'T08 formatting preserved'
    $cfgPath = New-TestConfig 't08.json' $fixture
    $before = [System.IO.File]::ReadAllLines($cfgPath)
    $null = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; KeyFile = $keyFile; BackupDir = (Join-Path $work 'bk-t08') }
    $after = [System.IO.File]::ReadAllLines($cfgPath)
    Assert 'T08 same line count' ($before.Count -eq $after.Count) "$($before.Count) vs $($after.Count)"
    $diff = @(Compare-Object $before $after)
    Assert 'T08 exactly one line differs' ($diff.Count -eq 2) "diff=$($diff.Count)"
    $changedLine = ($diff | Where-Object { $_.SideIndicator -eq '=>' } | Select-Object -First 1).InputObject
    Assert 'T08 changed line is the orchestrator model line (tabs intact)' ($changedLine -match '^\t\t\t"model": "opencode-go/hy4-flash",?$') "'$changedLine'"

    # ---- T09: corrupt config fails closed ------------------------------------
    Write-Host 'T09 corrupt config fails closed'
    $cfgPath = New-TestConfig 't09.json' '{ this is not json'
    $h0 = Get-FileHashText $cfgPath
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; KeyFile = $keyFile; BackupDir = (Join-Path $work 'bk-t09') }
    Assert 'T09 exit 1, no write' ($code -eq 1 -and (Get-FileHashText $cfgPath) -eq $h0) "got $code"

    # ---- T10: missing model key gets inserted --------------------------------
    Write-Host 'T10 missing model key inserted'
    $fixtureNoModel = @"
{
	"model": "basalt/qwen4-local",
	"agents": {
		"orchestrator": {
			"steps": 500
		}
	}
}
"@
    $cfgPath = New-TestConfig 't10.json' $fixtureNoModel
    $code = Invoke-Fallback @{ ProbeUrl = $unavailableUrl; TimeoutSec = 5; KeyFile = $keyFile; BackupDir = (Join-Path $work 'bk-t10') }
    $j = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json
    Assert 'T10 exit 2 + key inserted + JSON valid' ($code -eq 2 -and $j.agents.orchestrator.model -eq 'opencode-go/hy4-flash' -and $j.agents.orchestrator.steps -eq 500) "got $code / '$($j.agents.orchestrator.model)'"

    Write-Host ''
    Write-Host "RESULT: $($script:pass) passed, $($script:fail) failed"
    if ($script:fail -gt 0) { exit 1 }
    exit 0
}
finally {
    Stop-MockBasalt $mock
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}