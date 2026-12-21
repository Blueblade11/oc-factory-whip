<#
.SYNOPSIS
    Read-only local HTTP launcher for the oc-factory-whip architecture dashboard.

.DESCRIPTION
    Starts a System.Net.HttpListener bound to http://127.0.0.1:<port>/ and serves
    the dashboard assets plus three live JSON endpoints (/api/tasks, /api/agents,
    /api/repo). Compatible with Windows PowerShell 5.1 and pwsh 7.

    HARD RULES: read-only. This launcher never kills processes, never contacts
    Basalt-Ada (127.0.0.1:8080) or any inference server, and only manages its own
    HttpListener and (optionally) opens a browser to its own URL.

.PARAMETER RepoRoot
    Repository root. Default: $PSScriptRoot\..\..

.PARAMETER BoardPath
    Path to the harness task board (tasks.json). Default: <RepoRoot>\.harness\tasks.json

.PARAMETER Port
    TCP port. Default 0 = auto-pick a free ephemeral port.

.PARAMETER NoBrowser
    Do not open the default browser.

.PARAMETER SmokeTest
    Start the server, probe every endpoint with Invoke-WebRequest, print status
    and JSON validity, then shut down and exit. Intended for automated checks.
#>
param(
    [string]$RepoRoot,
    [string]$BoardPath,
    [int]$Port = 0,
    [switch]$NoBrowser,
    [switch]$SmokeTest
)

$ErrorActionPreference = 'Stop'

# ---- helpers in the parent process -----------------------------------------
function Get-FreePort {
    $tcp = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback), 0
    try {
        $tcp.Start()
        return [int]$tcp.LocalEndpoint.Port
    }
    finally {
        $tcp.Stop()
    }
}

# ---- resolve paths ---------------------------------------------------------
$dashboardDir = $PSScriptRoot

if ([string]::IsNullOrEmpty($RepoRoot)) {
    $RepoRoot = Join-Path $dashboardDir '..\..'
}
try {
    $repoRootFull = (Resolve-Path -LiteralPath $RepoRoot -ErrorAction Stop).Path
}
catch {
    Write-Error "RepoRoot does not resolve: $RepoRoot"
    exit 2
}

if ([string]::IsNullOrEmpty($BoardPath)) {
    $BoardPath = Join-Path $repoRootFull '.harness\tasks.json'
}
if (-not [System.IO.Path]::IsPathRooted($BoardPath)) {
    $BoardPath = Join-Path $repoRootFull $BoardPath
}
$boardFull = $BoardPath

if ($Port -eq 0) {
    $Port = Get-FreePort
}
$prefix = 'http://127.0.0.1:' + $Port + '/'
$url = $prefix

# A marker file lets the parent ask the background server loop to stop without
# killing any process. The loop polls it at most every 200 ms.
$stopMarker = [System.IO.Path]::Combine(
    [System.IO.Path]::GetTempPath(),
    'oc-dashboard-stop-' + [guid]::NewGuid().ToString('N') + '.tmp'
)

# ---- the server itself (self-contained: runs in a Start-Job child process) --
# Every helper is defined inside this scriptblock because job scriptblocks do
# not inherit the parent scope. Only the six values below are passed in.
$ServerScriptBlock = {
    param($Port, $RepoRoot, $BoardPath, $DashboardDir, $Prefix, $StopMarker)

    function Write-Response {
        param($Ctx, [int]$StatusCode, [string]$ContentType, [string]$Body)
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $ctx.Response.StatusCode = $StatusCode
        $ctx.Response.ContentType = $ContentType
        $ctx.Response.ContentLength64 = $bytes.Length
        try { $ctx.Response.Headers.Add('Cache-Control', 'no-store') } catch { }
        $stream = $ctx.Response.OutputStream
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Close()
    }

    function Get-StaticFile {
        param($UrlPath, $Dir)
        $map = @{
            '/'                      = 'index.html'
            '/index.html'            = 'index.html'
            '/app.js'                = 'app.js'
            '/style.css'             = 'style.css'
            '/architecture-data.js'  = 'architecture-data.js'
        }
        if (-not $map.ContainsKey($UrlPath)) {
            return $null
        }
        $file = Join-Path $Dir $map[$UrlPath]
        if (-not (Test-Path -LiteralPath $file)) {
            return $null
        }
        return $file
    }

    function Get-ContentType {
        param($File)
        $ext = [System.IO.Path]::GetExtension($File).ToLowerInvariant()
        if ($ext -eq '.html') { return 'text/html; charset=utf-8' }
        if ($ext -eq '.js')   { return 'application/javascript; charset=utf-8' }
        if ($ext -eq '.css')  { return 'text/css; charset=utf-8' }
        return 'application/octet-stream'
    }

    function New-JsonError {
        param([string]$Message)
        $obj = [ordered]@{ error = $Message }
        return ($obj | ConvertTo-Json -Compress)
    }

    function Get-TasksJson {
        param($Path)
        if (-not (Test-Path -LiteralPath $Path)) {
            return (New-JsonError "board not found: $Path")
        }
        try {
            $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
            $data = $raw | ConvertFrom-Json
        }
        catch {
            return (New-JsonError ('board parse error: ' + $_.Exception.Message))
        }
        try {
            $counts = @{}
            $taskList = @()
            $tasks = @($data.tasks)
            foreach ($t in $tasks) {
                $st = [string]$t.status
                if ([string]::IsNullOrEmpty($st)) { $st = 'Unknown' }
                if (-not $counts.ContainsKey($st)) { $counts[$st] = 0 }
                $counts[$st] = [int]$counts[$st] + 1

                $deps = @()
                if ($null -ne $t.deps) { $deps = @($t.deps | ForEach-Object { [string]$_ }) }

                $attempts = 0
                if ($null -ne $t.attempts) { $attempts = [int]$t.attempts }

                $priority = 0
                if ($null -ne $t.priority) { $priority = [int]$t.priority }

                $agent = ''
                if ($null -ne $t.agent) { $agent = [string]$t.agent }

                $taskList += [ordered]@{
                    id       = [string]$t.id
                    title    = [string]$t.title
                    status   = $st
                    priority = $priority
                    agent    = $agent
                    deps     = $deps
                    attempts = $attempts
                }
            }
            $result = [ordered]@{
                updatedAt = [string]$data.updatedAt
                counts    = $counts
                tasks     = $taskList
            }
            return ($result | ConvertTo-Json -Compress -Depth 6)
        }
        catch {
            return (New-JsonError ('board read error: ' + $_.Exception.Message))
        }
    }

    function Get-AgentsJson {
        param($Root)
        # Current module layout first; legacy top-level agents/ only as fallback.
        $candidates = @(
            @{ Rel = 'modules/factory-agents/agents'; Abs = (Join-Path $Root 'modules\factory-agents\agents') }
            @{ Rel = 'agents'; Abs = (Join-Path $Root 'agents') }
        )
        foreach ($candidate in $candidates) {
            $files = @()
            if (Test-Path -LiteralPath $candidate.Abs) {
                try {
                    $files = @(Get-ChildItem -LiteralPath $candidate.Abs -Filter '*.md' -File)
                }
                catch {
                    $files = @()
                }
            }
            if ($files.Count -eq 0) { continue }
            $agents = @()
            foreach ($f in $files) {
                $name = $f.BaseName
                $description = ''
                $model = ''
                $mode = ''
                try {
                    $lines = Get-Content -LiteralPath $f.FullName -Encoding UTF8
                    $inFront = $false
                    foreach ($line in $lines) {
                        if ($line -match '^---\s*$') {
                            if (-not $inFront) { $inFront = $true; continue }
                            break
                        }
                        if (-not $inFront) { continue }
                        if ($line -match '^(name|description|model|mode)\s*:\s*(.*)$') {
                            $key = $Matches[1]
                            $val = $Matches[2].Trim()
                            $val = $val.Trim('"').Trim("'")
                            switch ($key) {
                                'name'        { $name = $val }
                                'description' { $description = $val }
                                'model'       { $model = $val }
                                'mode'        { $mode = $val }
                            }
                        }
                    }
                }
                catch {
                    # keep whatever was parsed; a bad file must not fail the endpoint
                }
                $agents += [ordered]@{
                    name        = $name
                    description = $description
                    model       = $model
                    mode        = $mode
                    file        = $f.Name
                    source      = $candidate.Rel
                }
            }
            return ($agents | ConvertTo-Json -Compress -Depth 4)
        }
        return '[]'
    }

    function Get-RepoJson {
        param($Root)
        try {
            $top = @(Get-ChildItem -LiteralPath $Root -Force | Where-Object { $_.Name -notlike '.*' } | ForEach-Object {
                [ordered]@{ name = $_.Name; isDirectory = [bool]$_.PSIsContainer }
            })
            $agents = @()
            $agentsPath = Join-Path $Root 'agents'
            if (Test-Path -LiteralPath $agentsPath) {
                $agents = @(Get-ChildItem -LiteralPath $agentsPath -Force | ForEach-Object {
                    [ordered]@{ name = $_.Name; isDirectory = [bool]$_.PSIsContainer }
                })
            }
            $tools = @()
            $toolsPath = Join-Path $Root 'tools'
            if (Test-Path -LiteralPath $toolsPath) {
                $tools = @(Get-ChildItem -LiteralPath $toolsPath -Force | ForEach-Object {
                    [ordered]@{ name = $_.Name; isDirectory = [bool]$_.PSIsContainer }
                })
            }
            $head = $null
            try {
                $head = (& git -C $Root rev-parse --short HEAD 2>$null | Select-Object -First 1)
            }
            catch {
                $head = $null
            }
            $result = [ordered]@{
                root    = $Root
                head    = $head
                entries = $top
                agents  = $agents
                tools   = $tools
            }
            return ($result | ConvertTo-Json -Compress -Depth 5)
        }
        catch {
            $obj = [ordered]@{
                error   = ('repo scan error: ' + $_.Exception.Message)
                entries = @()
                agents  = @()
                tools   = @()
            }
            return ($obj | ConvertTo-Json -Compress -Depth 4)
        }
    }

    function Handle-Context {
        param($Ctx)
        $path = $Ctx.Request.Url.AbsolutePath

        if ($path -eq '/api/tasks') {
            Write-Response $Ctx 200 'application/json; charset=utf-8' (Get-TasksJson $BoardPath)
            return
        }
        if ($path -eq '/api/agents') {
            Write-Response $Ctx 200 'application/json; charset=utf-8' (Get-AgentsJson $RepoRoot)
            return
        }
        if ($path -eq '/api/repo') {
            Write-Response $Ctx 200 'application/json; charset=utf-8' (Get-RepoJson $RepoRoot)
            return
        }

        $file = Get-StaticFile $path $DashboardDir
        if ($null -eq $file) {
            Write-Response $Ctx 404 'application/json; charset=utf-8' '{"error":"not found"}'
            return
        }
        try {
            $body = Get-Content -LiteralPath $file -Raw -Encoding UTF8
            Write-Response $Ctx 200 (Get-ContentType $file) $body
        }
        catch {
            Write-Response $Ctx 200 'text/plain; charset=utf-8' ('static read error: ' + $_.Exception.Message)
        }
    }

    # ---- listen loop -------------------------------------------------------
    # Synchronous GetContext() is deliberate: the async GetContextAsync()/WaitOne
    # pattern does not complete reliably inside a Start-Job child process.
    # A private /__shutdown request wakes the blocking call when the parent asks
    # the loop to stop; no process is ever killed.
    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add($Prefix)
    $listener.Start()
    try {
        while (-not (Test-Path -LiteralPath $StopMarker)) {
            $ctx = $listener.GetContext()
            try {
                if ($ctx.Request.Url.AbsolutePath -eq '/__shutdown') {
                    Write-Response $ctx 200 'application/json; charset=utf-8' '{"ok":true}'
                    # Signal the parent so its wait loop exits and finally cleans up.
                    New-Item -ItemType File -Path $StopMarker -Force | Out-Null
                    break
                }
                Handle-Context $ctx
            }
            catch {
                try {
                    Write-Response $ctx 200 'application/json; charset=utf-8' (New-JsonError ('server handler error: ' + $_.Exception.Message))
                }
                catch { }
            }
        }
    }
    finally {
        $listener.Stop()
        $listener.Close()
    }
}

# ---- start background server ----------------------------------------------
$jobArgs = @($Port, $repoRootFull, $boardFull, $dashboardDir, $prefix, $stopMarker)
$serverJob = Start-Job -ScriptBlock $ServerScriptBlock -ArgumentList $jobArgs

function Stop-DashboardServer {
    if (-not (Test-Path -LiteralPath $stopMarker)) {
        New-Item -ItemType File -Path $stopMarker -Force | Out-Null
    }
    # Wake the blocking GetContext() so the loop can observe the marker.
    try {
        $null = Invoke-WebRequest -Uri ($url.TrimEnd('/') + '/__shutdown') -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop
    }
    catch {
        # the loop may already have exited; fall through to job cleanup
    }
    if ($null -ne $serverJob) {
        $null = Wait-Job -Job $serverJob -Timeout 10
        if ($serverJob.State -eq 'Running') {
            Stop-Job -Job $serverJob -ErrorAction SilentlyContinue
        }
        Remove-Job -Job $serverJob -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $stopMarker) {
        Remove-Item -LiteralPath $stopMarker -Force -ErrorAction SilentlyContinue
    }
}

# ---- wait for readiness ----------------------------------------------------
$ProgressPreference = 'SilentlyContinue'
$ready = $false
for ($i = 0; $i -lt 50; $i++) {
    Start-Sleep -Milliseconds 100
    try {
        $probe = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 1 -ErrorAction Stop
        if ([int]$probe.StatusCode -eq 200) { $ready = $true; break }
    }
    catch {
        # server may still be starting; keep waiting
    }
}

if (-not $ready) {
    Write-Host "Dashboard did not become ready at $url" -ForegroundColor Red
    $jobState = $serverJob.State
    $jobErrors = ($serverJob.ChildJobs | ForEach-Object { $_.Error } | ForEach-Object { $_.ToString() }) -join ' | '
    if ($jobErrors) { Write-Host "Server errors: $jobErrors" -ForegroundColor Red }
    Write-Host "Job state: $jobState"
    Stop-DashboardServer
    exit 1
}

Write-Host "Dashboard listening at $url"

# ---- smoke test ------------------------------------------------------------
if ($SmokeTest) {
    $allOk = $true
    $endpoints = @('/', '/app.js', '/style.css', '/architecture-data.js', '/api/tasks', '/api/agents', '/api/repo')
    foreach ($ep in $endpoints) {
        $target = $url.TrimEnd('/') + $ep
        try {
            $resp = Invoke-WebRequest -Uri $target -UseBasicParsing -TimeoutSec 5 -ErrorAction Stop
            $body = [string]$resp.Content
            $ctype = [string]$resp.Headers['Content-Type']
            if ($ep -like '/api/*') {
                try {
                    $null = $body | ConvertFrom-Json -ErrorAction Stop
                    Write-Host ('[OK] {0} status={1} type={2} json=valid bytes={3}' -f $ep, [int]$resp.StatusCode, $ctype, $body.Length)
                }
                catch {
                    Write-Host ('[FAIL] {0} status={1} json=INVALID: {2}' -f $ep, [int]$resp.StatusCode, $_.Exception.Message)
                    $allOk = $false
                }
            }
            else {
                Write-Host ('[OK] {0} status={1} type={2} bytes={3}' -f $ep, [int]$resp.StatusCode, $ctype, $body.Length)
            }
        }
        catch {
            Write-Host ('[FAIL] {0}: {1}' -f $ep, $_.Exception.Message)
            $allOk = $false
        }
    }
    Stop-DashboardServer
    if ($allOk) {
        Write-Host 'Smoke test PASSED'
        exit 0
    }
    Write-Host 'Smoke test FAILED' -ForegroundColor Red
    exit 1
}

# ---- interactive -----------------------------------------------------------
if (-not $NoBrowser) {
    try {
        Start-Process $url
    }
    catch {
        Write-Warning ('Could not open browser automatically: ' + $_.Exception.Message)
    }
}
Write-Host 'Press Ctrl+C to stop the dashboard (or request /__shutdown to stop gracefully).'
try {
    while (-not (Test-Path -LiteralPath $stopMarker)) {
        Start-Sleep -Seconds 1
    }
}
finally {
    Stop-DashboardServer
}
