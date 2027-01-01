<#
Self-contained test for the DeepSeek price-gate watchdog (issue #312).

Proves:
- watchdog starts a stopped proxy and health becomes OK
- watchdog is a no-op when proxy is already healthy
- start-proxy.ps1 works with no -ConfigPath under Windows PowerShell 5.1
  (default config path resolved in script body, not param default)

Does NOT touch port 8791, the real proxy, the resident host service, or any unrelated process.
Uses a temp copy of the gate dir on a random localhost port.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

function Fail([string]$Message) {
    [Console]::Error.WriteLine("watchdog-tests: FAIL: $Message")
    exit 1
}

function Assert($Cond, [string]$Message) {
    if (-not $Cond) { Fail $Message }
}

$script:PassCount = 0
function Pass([string]$Name) {
    $script:PassCount++
    Write-Output "PASS: $Name"
}

# --- locate source gate dir -------------------------------------------------
$Here = $PSScriptRoot
if (-not $Here) { $Here = Split-Path -Parent $MyInvocation.MyCommand.Path }
$SourceDir = $Here
# Support running from repo root or from tools/deepseek-gate
if (-not (Test-Path -LiteralPath (Join-Path $SourceDir 'watchdog.ps1'))) {
    $candidate = Join-Path (Get-Location) 'tools\deepseek-gate'
    if (Test-Path -LiteralPath (Join-Path $candidate 'watchdog.ps1')) { $SourceDir = $candidate }
}
# Prefer the real module source (tools copies may be shims that break temp-dir isolation).
$moduleCandidate = Join-Path $SourceDir '..\..\modules\factory-adapters\adapters\deepseek-gate'
if (Test-Path -LiteralPath (Join-Path $moduleCandidate 'watchdog.ps1')) {
    $shimCheck = Get-Content -LiteralPath (Join-Path $SourceDir 'watchdog.ps1') -Raw -ErrorAction SilentlyContinue
    if ($shimCheck -and $shimCheck.IndexOf('Compatibility shim', [StringComparison]::OrdinalIgnoreCase) -ge 0) {
        $SourceDir = (Resolve-Path -LiteralPath $moduleCandidate).Path
    }
}
Assert (Test-Path -LiteralPath (Join-Path $SourceDir 'watchdog.ps1')) "watchdog.ps1 not found near test"
Assert (Test-Path -LiteralPath (Join-Path $SourceDir 'start-proxy.ps1')) "start-proxy.ps1 not found"
Assert (Test-Path -LiteralPath (Join-Path $SourceDir 'stop-proxy.ps1')) "stop-proxy.ps1 not found"
Assert (Test-Path -LiteralPath (Join-Path $SourceDir 'proxy.py')) "proxy.py not found"
Assert (Test-Path -LiteralPath (Join-Path $SourceDir 'gate.py')) "gate.py not found"
Assert (Test-Path -LiteralPath (Join-Path $SourceDir 'gate-config.json')) "gate-config.json not found"
Assert (Test-Path -LiteralPath (Join-Path $SourceDir 'holidays-cn.json')) "holidays-cn.json not found"
# Ensure we copied real scripts, not shims.
$startContent = Get-Content -LiteralPath (Join-Path $SourceDir 'start-proxy.ps1') -Raw
Assert ($startContent.IndexOf('Compatibility shim', [StringComparison]::OrdinalIgnoreCase) -lt 0) "source start-proxy.ps1 is a shim; test needs the real script"

# --- pick a free localhost port ---------------------------------------------
$listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
$listener.Start()
$port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
$listener.Stop()
Assert ($port -gt 0 -and $port -ne 8791) "picked invalid port $port"

# --- temp working copy ------------------------------------------------------
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("deepseek-gate-watchdog-test-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null

try {
    foreach ($name in @('proxy.py','gate.py','gate-config.json','holidays-cn.json','start-proxy.ps1','stop-proxy.ps1','watchdog.ps1')) {
        $src = Join-Path $SourceDir $name
        if (-not (Test-Path -LiteralPath $src)) {
            Fail "required file missing from test source dir: $src"
        }
        Copy-Item -LiteralPath $src -Destination (Join-Path $tempRoot $name) -Force
    }

    # rewrite config to use the test port
    $cfgPath = Join-Path $tempRoot 'gate-config.json'
    $cfg = [System.IO.File]::ReadAllText($cfgPath) | ConvertFrom-Json
    $cfg.listenPort = $port
    $json = $cfg | ConvertTo-Json -Depth 100
    [System.IO.File]::WriteAllText($cfgPath, $json, (New-Object System.Text.UTF8Encoding($false)))

    $healthUrl = "http://127.0.0.1:$port/_gate/health"
    $startProxy = Join-Path $tempRoot 'start-proxy.ps1'
    $stopProxy = Join-Path $tempRoot 'stop-proxy.ps1'
    $watchdog = Join-Path $tempRoot 'watchdog.ps1'
    $pidFile = Join-Path $tempRoot 'logs\proxy.pid'

    function Get-Health {
        try {
            $curl = Get-Command curl.exe -ErrorAction SilentlyContinue
            if ($curl) {
                $prevEAP = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                $text = (& $curl.Source -s --max-time 2 --noproxy '*' $healthUrl 2>$null | Out-String).Trim()
                $ErrorActionPreference = $prevEAP
                if ($LASTEXITCODE -eq 0 -and $text -match '"status"\s*:\s*"ok"') { return $true }
                return $false
            }
            $req = [System.Net.HttpWebRequest]::Create($healthUrl)
            $req.Method = 'GET'
            $req.Timeout = 2000
            $req.ReadWriteTimeout = 2000
            $req.Proxy = $null
            $resp = $req.GetResponse()
            try {
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
                $body = $sr.ReadToEnd()
                $sr.Close()
            } finally { $resp.Close() }
            return ($body -match '"status"\s*:\s*"ok"')
        } catch { return $false }
    }

    function Stop-TestProxy {
        if (Test-Path -LiteralPath $stopProxy) {
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $stopProxy 2>$null | Out-Null
        }
        # best-effort: only stop the PID recorded by THIS test dir's pid file, and only if it is our proxy.py
        if (Test-Path -LiteralPath $pidFile) {
            $rawPid = ''
            try { $rawPid = (Get-Content -LiteralPath $pidFile -Raw).Trim() } catch { }
            $p = 0
            if ([int]::TryParse($rawPid, [ref]$p) -and $p -gt 0) {
                $proc = Get-Process -Id $p -ErrorAction SilentlyContinue
                if ($proc) {
                    $cmd = $null
                    try { $cmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$p" -ErrorAction Stop).CommandLine } catch { }
                    if ($cmd -and $cmd.IndexOf('proxy.py', [StringComparison]::OrdinalIgnoreCase) -ge 0 -and $cmd.IndexOf($tempRoot, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                        Stop-Process -Id $p -Force -ErrorAction SilentlyContinue
                    }
                }
            }
            Remove-Item -LiteralPath $pidFile -Force -ErrorAction SilentlyContinue
        }
    }

    # ensure clean slate
    Stop-TestProxy
    Assert (-not (Get-Health)) "test port $port unexpectedly healthy before test"

    # --- Test 1: PS5.1 no-arg start works (default ConfigPath computed in body) ---
    $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $startProxy 2>&1 | Out-String
    $rc = $LASTEXITCODE
    Assert ($rc -eq 0) "no-arg PS5.1 start-proxy.ps1 exited $rc. Output: $out"
    Assert (Get-Health) "proxy not healthy after no-arg PS5.1 start. Output: $out"
    Pass "PS5.1 no-arg start-proxy.ps1 starts proxy and health is OK"

    # stop it so watchdog has to start it
    $outStop = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $stopProxy 2>&1 | Out-String
    $rcStop = $LASTEXITCODE
    Assert ($rcStop -eq 0) "stop-proxy.ps1 exited $rcStop. Output: $outStop"
    Start-Sleep -Milliseconds 300
    Assert (-not (Get-Health)) "proxy still healthy after stop"

    # --- Test 2: watchdog starts a stopped proxy -----------------------------
    $outW1 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $watchdog -ConfigPath $cfgPath 2>&1 | Out-String
    $rcW1 = $LASTEXITCODE
    Assert ($rcW1 -eq 0) "watchdog (proxy down) exited $rcW1. Output: $outW1"
    Assert (Get-Health) "proxy not healthy after watchdog start. Output: $outW1"
    Assert ($outW1 -match 'starting' -or $outW1 -match 'started') "watchdog output did not indicate start. Output: $outW1"
    Pass "watchdog starts stopped proxy and health becomes OK"

    # --- Test 3: watchdog is a no-op when healthy ---------------------------
    $outW2 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $watchdog -ConfigPath $cfgPath 2>&1 | Out-String
    $rcW2 = $LASTEXITCODE
    Assert ($rcW2 -eq 0) "watchdog (healthy) exited $rcW2. Output: $outW2"
    Assert (Get-Health) "proxy not healthy after no-op watchdog. Output: $outW2"
    Assert ($outW2 -match 'no action') "watchdog healthy run did not report no-op. Output: $outW2"
    Pass "watchdog is a no-op when proxy is already healthy"

    # --- cleanup ------------------------------------------------------------
    Stop-TestProxy
    Start-Sleep -Milliseconds 200
    Assert (-not (Get-Health)) "proxy still healthy after final cleanup"

    Write-Output ""
    Write-Output "watchdog-tests: $($script:PassCount) passed, 0 failed"
    exit 0
}
finally {
    # cleanup: only our temp proxy (identity-checked) then remove temp dir
    try {
        if (Test-Path -LiteralPath (Join-Path $tempRoot 'logs\proxy.pid')) {
            $rawPid = (Get-Content -LiteralPath (Join-Path $tempRoot 'logs\proxy.pid') -Raw -ErrorAction SilentlyContinue)
            $p = 0
            if ([int]::TryParse(($rawPid | ForEach-Object { $_.Trim() }), [ref]$p) -and $p -gt 0) {
                $proc = Get-Process -Id $p -ErrorAction SilentlyContinue
                if ($proc) {
                    $cmd = $null
                    try { $cmd = (Get-CimInstance Win32_Process -Filter "ProcessId=$p" -ErrorAction Stop).CommandLine } catch { }
                    if ($cmd -and $cmd.IndexOf('proxy.py', [StringComparison]::OrdinalIgnoreCase) -ge 0 -and $cmd.IndexOf($tempRoot, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                        Stop-Process -Id $p -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        }
    } catch { }
    try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}
