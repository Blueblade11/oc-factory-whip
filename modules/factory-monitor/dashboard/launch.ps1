<#
.SYNOPSIS
    Read-only local HTTP launcher for the oc-factory-whip factory-monitor dashboard.

.DESCRIPTION
    Starts a System.Net.HttpListener bound to http://127.0.0.1:<port>/ and serves
    the dashboard assets plus live JSON endpoints (/api/tasks, /api/agents,
    /api/repo, /api/architecture). Compatible with Windows PowerShell 5.1 and
    PowerShell 7. Read-only: never kills processes, never contacts inference.

.PARAMETER RepoRoot
    Repository root. Default: D:\oc-factory-whip when present (live board),
    otherwise the worktree/repo containing this module.

.PARAMETER BoardPath
    Path to the harness task board (tasks.json). Default: <RepoRoot>\.harness\tasks.json

.PARAMETER Port
    TCP port. Default 0 = auto-pick a free ephemeral port.

.PARAMETER NoBrowser
    Do not open the default browser.

.PARAMETER SmokeTest
    Start the server, probe every endpoint, print status and JSON validity, then
    shut down and exit.
#>
param(
    [string]$RepoRoot,
    [string]$BoardPath,
    [int]$Port = 0,
    [switch]$NoBrowser,
    [switch]$SmokeTest
)

$ErrorActionPreference = 'Stop'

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

$dashboardDir = $PSScriptRoot

if ([string]::IsNullOrEmpty($RepoRoot)) {
    if (Test-Path -LiteralPath 'D:\oc-factory-whip.worktrees\origin-main') {
        $RepoRoot = 'D:\oc-factory-whip.worktrees\origin-main'
    }
    elseif (Test-Path -LiteralPath 'D:\oc-factory-whip') {
        $RepoRoot = 'D:\oc-factory-whip'
    }
    else {
        $RepoRoot = Join-Path $dashboardDir '..\..\..'
    }
}
try {
    $repoRootFull = (Resolve-Path -LiteralPath $RepoRoot -ErrorAction Stop).Path
}
catch {
    Write-Error "RepoRoot does not resolve: $RepoRoot"
    exit 2
}

if ([string]::IsNullOrEmpty($BoardPath)) {
    if (Test-Path -LiteralPath 'D:\oc-factory-whip\.harness\tasks.json') {
        $BoardPath = 'D:\oc-factory-whip\.harness\tasks.json'
    }
    else {
        $BoardPath = Join-Path $repoRootFull '.harness\tasks.json'
    }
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

$stopMarker = [System.IO.Path]::Combine(
    [System.IO.Path]::GetTempPath(),
    'oc-factory-monitor-stop-' + [guid]::NewGuid().ToString('N') + '.tmp'
)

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
            '/'         = 'index.html'
            '/index.html' = 'index.html'
            '/app.js'   = 'app.js'
            '/style.css' = 'style.css'
        }
        if (-not $map.ContainsKey($UrlPath)) { return $null }
        $file = Join-Path $Dir $map[$UrlPath]
        if (-not (Test-Path -LiteralPath $file)) { return $null }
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

    function Read-JsonFile {
        param($Path)
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        try {
            $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
            return ($raw | ConvertFrom-Json)
        }
        catch {
            return $null
        }
    }

    function Get-TasksJson {
        param($Path)
        if (-not (Test-Path -LiteralPath $Path)) {
            return (New-JsonError "board not found: $Path")
        }
        try {
            $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
            $parsed = $raw | ConvertFrom-Json
            $tasks = @()
            if ($parsed -is [System.Array]) { $tasks = $parsed }
            elseif ($parsed.PSObject.Properties['tasks']) { $tasks = @($parsed.tasks) }
            $byStatus = @{}
            foreach ($t in $tasks) {
                $s = [string]$t.status
                if ([string]::IsNullOrEmpty($s)) { $s = 'unknown' }
                if (-not $byStatus.ContainsKey($s)) { $byStatus[$s] = 0 }
                $byStatus[$s] = [int]$byStatus[$s] + 1
            }
            $result = [ordered]@{
                path = $Path
                count = $tasks.Count
                byStatus = $byStatus
                tasks = $tasks
            }
            return ($result | ConvertTo-Json -Compress -Depth 6)
        }
        catch {
            return (New-JsonError ('board read error: ' + $_.Exception.Message))
        }
    }

    function Get-AgentsJson {
        param($Root)
        $candidates = @(
            @{ Rel = 'modules/factory-agents/agents'; Abs = (Join-Path $Root 'modules\factory-agents\agents') }
            @{ Rel = 'agents'; Abs = (Join-Path $Root 'agents') }
        )
        foreach ($candidate in $candidates) {
            $files = @()
            if (Test-Path -LiteralPath $candidate.Abs) {
                try { $files = @(Get-ChildItem -LiteralPath $candidate.Abs -Filter '*.md' -File) } catch { $files = @() }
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
                            $val = $Matches[2].Trim().Trim('"').Trim("'")
                            switch ($key) {
                                'name'        { $name = $val }
                                'description' { $description = $val }
                                'model'       { $model = $val }
                                'mode'        { $mode = $val }
                            }
                        }
                    }
                }
                catch { }
                $agents += [ordered]@{
                    name = $name; description = $description; model = $model; mode = $mode
                    file = $f.Name; source = $candidate.Rel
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
            $result = [ordered]@{ root = $Root; head = $null; entries = $top; agents = @(); tools = @() }
            try { $result.head = (& git -C $Root rev-parse --short HEAD 2>$null | Select-Object -First 1) } catch { }
            $agentsPath = Join-Path $Root 'agents'
            if (Test-Path -LiteralPath $agentsPath) {
                $result.agents = @(Get-ChildItem -LiteralPath $agentsPath -Force | ForEach-Object { [ordered]@{ name = $_.Name; isDirectory = [bool]$_.PSIsContainer } })
            }
            $toolsPath = Join-Path $Root 'tools'
            if (Test-Path -LiteralPath $toolsPath) {
                $result.tools = @(Get-ChildItem -LiteralPath $toolsPath -Force | ForEach-Object { [ordered]@{ name = $_.Name; isDirectory = [bool]$_.PSIsContainer } })
            }
            return ($result | ConvertTo-Json -Compress -Depth 5)
        }
        catch {
            $obj = [ordered]@{ error = ('repo scan error: ' + $_.Exception.Message); entries = @(); agents = @(); tools = @() }
            return ($obj | ConvertTo-Json -Compress -Depth 4)
        }
    }

    function Get-ArchitectureJson {
        param($Root, $BoardPath)

        $laptopRoot = $env:OC_LAPTOP_ROOT
        if ([string]::IsNullOrEmpty($laptopRoot)) { $laptopRoot = 'D:\laptop-handoff' }

        # ---- desktop board ----
        $boardExists = Test-Path -LiteralPath $BoardPath
        $boardCount = 0
        $boardByStatus = @{}
        if ($boardExists) {
            try {
                $raw = Get-Content -LiteralPath $BoardPath -Raw -Encoding UTF8
                $parsed = $raw | ConvertFrom-Json
                $tasks = @()
                if ($parsed -is [System.Array]) { $tasks = $parsed }
                elseif ($parsed.PSObject.Properties['tasks']) { $tasks = @($parsed.tasks) }
                $boardCount = $tasks.Count
                foreach ($t in $tasks) {
                    $s = [string]$t.status
                    if ([string]::IsNullOrEmpty($s)) { $s = 'unknown' }
                    if (-not $boardByStatus.ContainsKey($s)) { $boardByStatus[$s] = 0 }
                    $boardByStatus[$s] = [int]$boardByStatus[$s] + 1
                }
            }
            catch { }
        }

        # ---- journal ----
        $journalPath = Join-Path (Split-Path -Parent $BoardPath) 'journal.jsonl'
        $journalLines = 0
        $journalSize = 0
        if (Test-Path -LiteralPath $journalPath) {
            try {
                $journalLines = @(Get-Content -LiteralPath $journalPath).Count
                $journalSize = (Get-Item -LiteralPath $journalPath).Length
            }
            catch { }
        }

        # ---- engine version ----
        $engineVersion = $null
        $engineCandidates = @(
            'D:\oc-factory-whip.worktrees\origin-main\modules\factory-core\engine\harness.ps1',
            (Join-Path $Root 'modules\factory-core\engine\harness.ps1'),
            (Join-Path $Root 'orchestration\harness\harness.ps1')
        )
        foreach ($ec in $engineCandidates) {
            if (Test-Path -LiteralPath $ec) {
                try {
                    $m = Select-String -LiteralPath $ec -Pattern "EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1
                    if ($m) { $engineVersion = $m.Matches[0].Groups[1].Value; break }
                }
                catch { }
            }
        }
        $liveEngine = Join-Path $env:USERPROFILE '.config\opencode\orchestration\harness\harness.ps1'
        $liveEngineVersion = $null
        if (Test-Path -LiteralPath $liveEngine) {
            try {
                $m = Select-String -LiteralPath $liveEngine -Pattern "EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1
                if ($m) { $liveEngineVersion = $m.Matches[0].Groups[1].Value }
            }
            catch { }
        }
        if (-not $liveEngineVersion) {
            foreach ($ce in @('D:\oc-factory-whip.worktrees\origin-main\modules\factory-core\engine\harness.ps1','D:\oc-factory-whip.worktrees\origin-main\orchestration\harness\harness.ps1')) {
                if (Test-Path -LiteralPath $ce) {
                    try {
                        $m = Select-String -LiteralPath $ce -Pattern "EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1
                        if ($m) { $liveEngineVersion = $m.Matches[0].Groups[1].Value; break }
                    }
                    catch { }
                }
            }
        }

        # ---- agents ----
        $liveAgentsDir = Join-Path $env:USERPROFILE '.config\opencode\agents'
        $agentFiles = @()
        if (Test-Path -LiteralPath $liveAgentsDir) {
            try { $agentFiles = @(Get-ChildItem -LiteralPath $liveAgentsDir -Filter '*.md' -File) } catch { $agentFiles = @() }
        }
        $liveAgents = @()
        foreach ($f in $agentFiles) {
            $name = $f.BaseName; $description = ''; $model = ''; $mode = ''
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
                        $key = $Matches[1]; $val = $Matches[2].Trim().Trim('"').Trim("'")
                        switch ($key) { 'name' { $name = $val } 'description' { $description = $val } 'model' { $model = $val } 'mode' { $mode = $val } }
                    }
                }
            }
            catch { }
            $liveAgents += [ordered]@{ name = $name; description = $description; model = $model; mode = $mode; file = $f.Name }
        }
        $staleBak = @()
        if (Test-Path -LiteralPath $liveAgentsDir) {
            try { $staleBak = @(Get-ChildItem -LiteralPath $liveAgentsDir -Filter '*.bak' -File | ForEach-Object { $_.Name }) } catch { $staleBak = @() }
        }

        $opencodePath = Join-Path $env:USERPROFILE '.config\opencode\opencode.json'
        $opencode = Read-JsonFile $opencodePath
        $builtInAgents = @()
        $agentKey = $null
        if ($null -ne $opencode) {
            if ($opencode.PSObject.Properties['agents']) { $agentKey = 'agents' }
            elseif ($opencode.PSObject.Properties['agent']) { $agentKey = 'agent' }
        }
        if ($agentKey) {
            foreach ($p in $opencode.$agentKey.PSObject.Properties) {
                $m = ''
                try { $m = [string]$p.Value.model } catch { $m = '' }
                $builtInAgents += [ordered]@{ name = $p.Name; model = $m; source = 'opencode.json' }
            }
        }
        $providerNames = @()
        $providerKey = $null
        if ($null -ne $opencode) {
            if ($opencode.PSObject.Properties['providers']) { $providerKey = 'providers' }
            elseif ($opencode.PSObject.Properties['provider']) { $providerKey = 'provider' }
        }
        if ($providerKey) {
            $providerNames = @($opencode.$providerKey.PSObject.Properties | ForEach-Object { $_.Name })
        }

        # ---- model routing / gate / budget ----
        $workerSelect = Join-Path $Root 'tools\worker-model-select.ps1'
        $gateConfigCandidates = @(
            (Join-Path $Root 'tools\deepseek-gate\gate-config.json'),
            (Join-Path $env:USERPROFILE '.config\opencode\factory-live\tools\deepseek-gate\gate-config.json')
        )
        $gateConfigPath = $null
        foreach ($gc in $gateConfigCandidates) { if (Test-Path -LiteralPath $gc) { $gateConfigPath = $gc; break } }
        $gateConfig = $null
        if ($gateConfigPath) { $gateConfig = Read-JsonFile $gateConfigPath }
        $dispatchStatePath = Join-Path $Root 'tools\dispatch-gate-state.json'
        $dispatchState = Read-JsonFile $dispatchStatePath
        $turboPath = Join-Path $Root 'tools\dispatch-turbo.json'
        $turbo = Read-JsonFile $turboPath
        $exemptPath = Join-Path $Root 'tools\dispatch-exempt.json'
        $exempt = Read-JsonFile $exemptPath
        $agentBudgetState = Read-JsonFile (Join-Path $env:USERPROFILE '.config\opencode\orchestration\state\agent-budget.json')
        $rotation = Read-JsonFile (Join-Path $Root 'orchestration\state\worker-model-rotation.json')
        $projects = Read-JsonFile (Join-Path $env:USERPROFILE '.config\opencode\orchestration\state\projects.json')
        $cronRegistry = $null
        $cronCandidates = @(
            (Join-Path $Root 'config\cron-registry.json'),
            'D:\oc-factory-whip.worktrees\origin-main\config\cron-registry.json',
            'D:\oc-factory-whip.worktrees\implementer-sf0vb6\config\cron-registry.json'
        )
        foreach ($cc in $cronCandidates) {
            if (Test-Path -LiteralPath $cc) { $cronRegistry = Read-JsonFile $cc; break }
        }
        $cronCount = 0
        if ($null -ne $cronRegistry) {
            if ($cronRegistry -is [System.Array]) { $cronCount = $cronRegistry.Count }
            elseif ($cronRegistry.PSObject.Properties['crons']) { $cronCount = @($cronRegistry.crons).Count }
            elseif ($cronRegistry.PSObject.Properties['entries']) { $cronCount = @($cronRegistry.entries).Count }
        }

        # ---- worktrees ----
        $worktreeRoot = 'D:\oc-factory-whip.worktrees'
        $worktrees = @()
        if (Test-Path -LiteralPath $worktreeRoot) {
            try { $worktrees = @(Get-ChildItem -LiteralPath $worktreeRoot -Directory | ForEach-Object { $_.Name }) } catch { $worktrees = @() }
        }

        # ---- machine/runtime ----
        function Get-Version { param($cmd) try { (& $cmd --version 2>$null | Select-Object -First 1) } catch { $null } }
        $machine = [ordered]@{
            node = Get-Version 'node'
            opencode = Get-Version 'opencode'
            pwsh = $PSVersionTable.PSVersion.ToString()
            git = Get-Version 'git'
            configDir = (Join-Path $env:USERPROFILE '.config\opencode')
            configDirExists = (Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.config\opencode'))
            basaltKeyExists = (Test-Path -LiteralPath 'C:\Users\Blu\AppData\Local\Basalt-Ada\api-key.txt')
            basaltConfigExists = (Test-Path -LiteralPath 'C:\Users\Blu\Basalt-Ada\basalt_config.json')
            llamaSwapExists = (Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.config\opencode\config\local\llama-swap\swap.yaml'))
            serviceJsonExists = (Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.config\opencode\service.json'))
            humanAuthLedgerExists = (Test-Path -LiteralPath (Join-Path $env:USERPROFILE '.config\opencode\state\human-auth\ledger.json'))
            pluginsCount = 0
            themesCount = 0
        }
        $pluginsDir = Join-Path $env:USERPROFILE '.config\opencode\plugins'
        if (Test-Path -LiteralPath $pluginsDir) { try { $machine.pluginsCount = @(Get-ChildItem -LiteralPath $pluginsDir -File).Count } catch { } }
        $themesDir = Join-Path $env:USERPROFILE '.config\opencode\themes'
        if (Test-Path -LiteralPath $themesDir) { try { $machine.themesCount = @(Get-ChildItem -LiteralPath $themesDir -File).Count } catch { } }
        $humanAuthCount = 0
        $ledgerPath = Join-Path $env:USERPROFILE '.config\opencode\state\human-auth\ledger.json'
        if (Test-Path -LiteralPath $ledgerPath) {
            try {
                $lj = Read-JsonFile $ledgerPath
                if ($lj -is [System.Array]) { $humanAuthCount = $lj.Count }
                elseif ($null -ne $lj -and $lj.PSObject.Properties['authorizations']) { $humanAuthCount = @($lj.authorizations.PSObject.Properties).Count }
                elseif ($null -ne $lj -and $lj.PSObject.Properties['entries']) { $humanAuthCount = @($lj.entries).Count }
                elseif ($null -ne $lj -and $lj.PSObject.Properties['records']) { $humanAuthCount = @($lj.records).Count }
            }
            catch { }
        }

        # ---- laptop slice ----
        $laptopClone = Join-Path $laptopRoot 'tools\opencode-config-repo'
        $laptopAvailable = Test-Path -LiteralPath $laptopClone
        $laptopOpencode = $null
        $laptopOpencodePath = Join-Path $laptopClone 'opencode.json'
        if (Test-Path -LiteralPath $laptopOpencodePath) { $laptopOpencode = Read-JsonFile $laptopOpencodePath }
        $laptopAgents = @()
        $laptopAgentKey = $null
        if ($null -ne $laptopOpencode) {
            if ($laptopOpencode.PSObject.Properties['agents']) { $laptopAgentKey = 'agents' }
            elseif ($laptopOpencode.PSObject.Properties['agent']) { $laptopAgentKey = 'agent' }
        }
        if ($laptopAgentKey) {
            $laptopAgents = @($laptopOpencode.$laptopAgentKey.PSObject.Properties | ForEach-Object {
                $m = ''
                try { $m = [string]$_.Value.model } catch { $m = '' }
                [ordered]@{ name = $_.Name; model = $m }
            })
        }
        $laptopProviders = @()
        $laptopProviderKey = $null
        if ($null -ne $laptopOpencode) {
            if ($laptopOpencode.PSObject.Properties['providers']) { $laptopProviderKey = 'providers' }
            elseif ($laptopOpencode.PSObject.Properties['provider']) { $laptopProviderKey = 'provider' }
        }
        if ($laptopProviderKey) {
            $laptopProviders = @($laptopOpencode.$laptopProviderKey.PSObject.Properties | ForEach-Object { $_.Name })
        }
        $machineOverrides = Read-JsonFile (Join-Path $laptopClone 'sync\machine-overrides.json')
        $laptopHardware = $null
        if ($null -ne $machineOverrides -and $machineOverrides.PSObject.Properties['laptop']) {
            $laptopHardware = $machineOverrides.laptop.hardware
        }
        # ssh probe (read-only, short timeout)
        $sshReachable = $false
        $sshError = $null
        try {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = 'ssh'
            $psi.Arguments = '-o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=accept-new laptop "echo OC_OK"'
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.UseShellExecute = $false
            $p = [System.Diagnostics.Process]::Start($psi)
            if (-not $p.WaitForExit(4000)) { try { $p.Kill() } catch { }; $sshError = 'timeout' }
            else {
                $out = $p.StandardOutput.ReadToEnd()
                if ($out -match 'OC_OK') { $sshReachable = $true }
                else { $sshError = ($p.StandardError.ReadToEnd()) }
            }
        }
        catch {
            $sshError = $_.Exception.Message
        }

        # ---- drift ----
        $drift = @()
        # Board root vs code root mismatch (live board vs origin-main code tree).
        $boardRoot = Split-Path -Parent (Split-Path -Parent $BoardPath)
        if ($boardRoot -and ($boardRoot -ne $Root)) {
            $drift += [ordered]@{ id = 'board-root-mismatch'; severity = 'info'; area = 'board'; doc = 'live board root'; config = $boardRoot; live = $Root; disk = 'board root differs from code root' }
        }
        # stale bak files
        if ($staleBak.Count -gt 0) {
            $drift += [ordered]@{ id = 'stale-bak'; severity = 'warn'; area = 'agents'; doc = 'live agents dir clean'; config = ''; live = ''; disk = ('stale *.bak: ' + ($staleBak -join ', ')) }
        }
        # engine version mismatch
        if ($engineVersion -and $liveEngineVersion -and ($engineVersion -ne $liveEngineVersion)) {
            $drift += [ordered]@{ id = 'engine-version'; severity = 'warn'; area = 'engine'; doc = $engineVersion; config = ''; live = $liveEngineVersion; disk = '' }
        }
        # board existence
        if (-not $boardExists) {
            $drift += [ordered]@{ id = 'board-missing'; severity = 'error'; area = 'board'; doc = 'live board expected'; config = ''; live = ''; disk = "not found: $BoardPath" }
        }
        # laptop clone missing
        if (-not $laptopAvailable) {
            $drift += [ordered]@{ id = 'laptop-clone-missing'; severity = 'warn'; area = 'laptop'; doc = 'opencode-config clone expected'; config = ''; live = ''; disk = "not found: $laptopClone" }
        }
        # built-in agents vs live md agents
        $liveAgentNames = @($liveAgents | ForEach-Object { $_.name })
        foreach ($b in $builtInAgents) {
            if ($liveAgentNames -notcontains $b.name) {
                $drift += [ordered]@{ id = ('builtin-agent-' + $b.name); severity = 'info'; area = 'agents'; doc = 'built-in agent declared in opencode.json'; config = $b.name; live = $b.model; disk = 'no agent md file' }
            }
        }
        # opencode config missing
        if (-not (Test-Path -LiteralPath $opencodePath)) {
            $drift += [ordered]@{ id = 'opencode-missing'; severity = 'error'; area = 'config'; doc = ''; config = ''; live = ''; disk = "not found: $opencodePath" }
        }
        # laptop vs desktop agent model drift
        if ($laptopAvailable -and $laptopAgents.Count -gt 0) {
            $desktopAgentMap = @{}
            foreach ($a in $liveAgents) { $desktopAgentMap[$a.name] = $a.model }
            foreach ($la in $laptopAgents) {
                if ($desktopAgentMap.ContainsKey($la.name)) {
                    if ($desktopAgentMap[$la.name] -ne $la.model -and -not [string]::IsNullOrEmpty($la.model)) {
                        $drift += [ordered]@{ id = ('laptop-agent-' + $la.name); severity = 'info'; area = 'laptop'; doc = 'desktop'; config = $desktopAgentMap[$la.name]; live = $la.model; disk = 'laptop clone' }
                    }
                }
            }
        }

        # ---- pipeline ----
        $pipeline = @(
            [ordered]@{ id = 'issue'; label = 'Issue'; color = '#4f8cff'; status = 'ok' }
            [ordered]@{ id = 'dispatch-gate'; label = 'Dispatch Gate'; color = '#f59e0b'; status = $(if ($null -ne $dispatchState) { 'ok' } else { 'warn' }) }
            [ordered]@{ id = 'model-select'; label = 'Model Select'; color = '#10b981'; status = $(if (Test-Path -LiteralPath $workerSelect) { 'ok' } else { 'error' }) }
            [ordered]@{ id = 'dispatch'; label = 'Dispatch'; color = '#8b5cf6'; status = 'ok' }
            [ordered]@{ id = 'worktree'; label = 'Worktree'; color = '#06b6d4'; status = $(if ($worktrees.Count -gt 0) { 'ok' } else { 'warn' }) }
            [ordered]@{ id = 'implement'; label = 'Implement'; color = '#ec4899'; status = 'ok' }
            [ordered]@{ id = 'verify'; label = 'Verify'; color = '#22c55e'; status = 'ok' }
            [ordered]@{ id = 'merge-gates'; label = 'Merge Gates G1-G8'; color = '#ef4444'; status = 'ok' }
            [ordered]@{ id = 'report'; label = 'Report'; color = '#64748b'; status = 'ok' }
        )

        $result = [ordered]@{
            generatedAt = (Get-Date).ToString('o')
            desktop = [ordered]@{
                repoRoot = $Root
                boardPath = $BoardPath
                boardExists = $boardExists
                boardCount = $boardCount
                boardByStatus = $boardByStatus
                journalPath = $journalPath
                journalLines = $journalLines
                journalSize = $journalSize
                engineVersion = $engineVersion
                liveEngineVersion = $liveEngineVersion
                agents = $liveAgents
                builtInAgents = $builtInAgents
                staleBak = $staleBak
                providerNames = $providerNames
                opencodePath = $opencodePath
                opencodeExists = (Test-Path -LiteralPath $opencodePath)
                workerSelectExists = (Test-Path -LiteralPath $workerSelect)
                gateConfigPath = $gateConfigPath
                gateConfig = $gateConfig
                dispatchState = $dispatchState
                turbo = $turbo
                exempt = $exempt
                agentBudgetState = $agentBudgetState
                rotation = $rotation
                projects = $projects
                cronCount = $cronCount
                worktrees = $worktrees
                machine = $machine
                humanAuthLedgerCount = $humanAuthCount
            }
            laptop = [ordered]@{
                root = $laptopRoot
                clone = $laptopClone
                available = $laptopAvailable
                opencodeExists = (Test-Path -LiteralPath $laptopOpencodePath)
                agents = $laptopAgents
                providers = $laptopProviders
                hardware = $laptopHardware
                sshReachable = $sshReachable
                sshError = $sshError
                machineOverridesExists = (Test-Path -LiteralPath (Join-Path $laptopClone 'sync\machine-overrides.json'))
                snapshots = [ordered]@{
                    agents = (Test-Path -LiteralPath (Join-Path $laptopRoot 'tools\laptop-current-AGENTS.md'))
                    opencode = (Test-Path -LiteralPath (Join-Path $laptopRoot 'tools\laptop-current-opencode.json'))
                }
            }
            pipeline = $pipeline
            drift = $drift
        }
        return ($result | ConvertTo-Json -Compress -Depth 8)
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
        if ($path -eq '/api/architecture') {
            Write-Response $Ctx 200 'application/json; charset=utf-8' (Get-ArchitectureJson $RepoRoot $BoardPath)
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

    $listener = New-Object System.Net.HttpListener
    $listener.Prefixes.Add($Prefix)
    $listener.Start()
    try {
        while (-not (Test-Path -LiteralPath $StopMarker)) {
            $ctx = $listener.GetContext()
            try {
                if ($ctx.Request.Url.AbsolutePath -eq '/__shutdown') {
                    Write-Response $ctx 200 'application/json; charset=utf-8' '{"ok":true}'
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

$jobArgs = @($Port, $repoRootFull, $boardFull, $dashboardDir, $prefix, $stopMarker)
$serverJob = Start-Job -ScriptBlock $ServerScriptBlock -ArgumentList $jobArgs

function Stop-DashboardServer {
    if (-not (Test-Path -LiteralPath $stopMarker)) {
        New-Item -ItemType File -Path $stopMarker -Force | Out-Null
    }
    try {
        $null = Invoke-WebRequest -Uri ($url.TrimEnd('/') + '/__shutdown') -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop
    }
    catch { }
    if ($null -ne $serverJob) {
        $null = Wait-Job -Job $serverJob -Timeout 15
        if ($serverJob.State -eq 'Running') {
            Stop-Job -Job $serverJob -ErrorAction SilentlyContinue
        }
        Remove-Job -Job $serverJob -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $stopMarker) {
        Remove-Item -LiteralPath $stopMarker -Force -ErrorAction SilentlyContinue
    }
}

$ProgressPreference = 'SilentlyContinue'
$ready = $false
for ($i = 0; $i -lt 50; $i++) {
    Start-Sleep -Milliseconds 100
    try {
        $probe = Invoke-WebRequest -Uri ($url) -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop
        if ([int]$probe.StatusCode -eq 200) { $ready = $true; break }
    }
    catch { }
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

if ($SmokeTest) {
    $allOk = $true
    $endpoints = @('/', '/app.js', '/style.css', '/api/tasks', '/api/agents', '/api/repo', '/api/architecture')
    foreach ($ep in $endpoints) {
        $target = $url.TrimEnd('/') + $ep
        try {
            $resp = Invoke-WebRequest -Uri $target -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop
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

if (-not $NoBrowser) {
    try { Start-Process $url } catch { Write-Warning ('Could not open browser automatically: ' + $_.Exception.Message) }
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