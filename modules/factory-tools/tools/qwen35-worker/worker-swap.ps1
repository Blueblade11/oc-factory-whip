<#
.SYNOPSIS
  Z003 Qwen3.5-4B worker serving via Option B (GPU serving with swap lifecycle).

.DESCRIPTION
  Implements the owner-decided (D-020) swap lifecycle:
    1. POST /v1/unload {"model":"qwen4-local"}  (frees VRAM)  -- Basalt stays running
    2. run llama.cpp llama-server.exe on GPU with the cached GGUF on 127.0.0.1:8081
    3. smoke: chat completion + tool-call
    4. stop ONLY the llama-server process this script started
    5. finally: POST /v1/load {"model":"qwen4-local"} and poll /v1/status until loaded

  Actions:
    smoke  (default) full lifecycle demo + measurement
    start  manual start only (no unload/restore) -- caller manages
    stop   stop a previously started worker (by recorded PID)

  HARD RULES:
    - Never terminate/restart Basalt-Ada (basalt.exe / serve.server python). API only.
    - Only stop the llama-server process this script started (verify PID + name).
    - Restore qwen4-local in a finally block even on errors.
    - Cached GGUF only, no downloads.
    - Feature stays disabled by default (no scheduled task, no config edits).

.NOTES
  PS 5.1 compatible. API key is read from file and never printed.
#>
param(
    [ValidateSet('smoke','start','stop')]
    [string]$Action = 'smoke',

    [string]$BasaltUrl = 'http://127.0.0.1:8080',
    [string]$WorkerUrl = 'http://127.0.0.1:8081',
    [string]$WorkerHost = '127.0.0.1',
    [int]$WorkerPort = 8081,

    [string]$ApiKeyFile = 'C:\Users\<user>\AppData\Local\Basalt-Ada\api-key.txt',

    [string]$GgufPath = 'C:\Users\<user>\llama.cpp\models\t027-active\qwen3.5-4b\Qwen3.5-4B.gguf',
    [long]$ExpectedSize = 3032091584,
    [string]$ExpectedSha256 = '217002FA8008EF4FC6D548353A3AEBEF055A96E6FF8E0E2C0953EF8254A89C14',

    [string]$LlamaServerPath = 'C:\Users\<user>\llama.cpp\bin\llama-server.exe',

    [int]$CtxSize = 32768,
    [int]$Parallel = 1,
    [int]$GpuLayers = 99,

    [int]$HealthTimeoutSec = 180,
    [int]$RestoreTimeoutSec = 300,

    [string]$EvidenceDir = ''
)

$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'process-quoting.ps1')

# resolve repo root (script is at tools/qwen35-worker/)
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
# Resolve the install root: live install = the dir holding orchestration/;
# module source checkout = <repo>/modules/factory-tools/tools/qwen35-worker -> <repo>.
$RepoRoot = $ScriptDir
while ($RepoRoot -and -not (Test-Path -LiteralPath (Join-Path $RepoRoot 'orchestration'))) { $RepoRoot = Split-Path -Parent $RepoRoot }
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent (Split-Path -Parent $ScriptDir) }
if (-not $EvidenceDir) { $EvidenceDir = Join-Path $RepoRoot '.harness\evidence\Z003' }
New-Item -ItemType Directory -Force -Path $EvidenceDir | Out-Null

$PidFile = Join-Path $EvidenceDir 'worker.pid'
$OutLog = Join-Path $EvidenceDir 'llama-server.out.log'
$ErrLog = Join-Path $EvidenceDir 'llama-server.err.log'

# ---------- helpers ----------
function Get-ApiKey {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "API key file not found: $Path" }
    $raw = Get-Content -LiteralPath $Path -Raw
    $key = $raw.Trim()
    if (-not $key) { throw "API key file empty: $Path" }
    return $key
}

function Get-Headers {
    $key = Get-ApiKey -Path $ApiKeyFile
    return @{ Authorization = "Bearer $key"; "Content-Type" = "application/json" }
}

function Invoke-Basalt {
    param(
        [string]$Method,
        [string]$Path,
        [object]$Body = $null,
        [int]$TimeoutSec = 60
    )
    $uri = ($BasaltUrl.TrimEnd('/')) + $Path
    $headers = Get-Headers
    if ($Body -ne $null) {
        $json = $Body | ConvertTo-Json -Depth 10 -Compress
        return Invoke-RestMethod -Method $Method -Uri $uri -Headers $headers -Body $json -TimeoutSec $TimeoutSec
    } else {
        return Invoke-RestMethod -Method $Method -Uri $uri -Headers $headers -TimeoutSec $TimeoutSec
    }
}

function Get-Status {
    return Invoke-Basalt -Method 'GET' -Path '/v1/status' -TimeoutSec 30
}

function Get-NvidiaSmi {
    try {
        $out = & nvidia-smi 2>&1
        return ($out | Out-String)
    } catch {
        return "nvidia-smi failed: $($_.Exception.Message)"
    }
}

function Save-Json {
    param([string]$Path, [object]$Obj)
    $Obj | ConvertTo-Json -Depth 20 | Set-Content -Path $Path -Encoding utf8
}

function Verify-Gguf {
    # size
    if (-not (Test-Path -LiteralPath $GgufPath)) { throw "GGUF not found: $GgufPath" }
    $fi = Get-Item -LiteralPath $GgufPath
    if ($fi.Length -ne $ExpectedSize) {
        throw "GGUF size mismatch: got $($fi.Length), expected $ExpectedSize"
    }
    # first 4 bytes
    $fs = [System.IO.File]::OpenRead($GgufPath)
    try {
        $buf = New-Object byte[] 4
        $read = $fs.Read($buf, 0, 4)
        if ($read -lt 4) { throw "GGUF too short to read magic" }
    } finally { $fs.Close() }
    $magic = [System.Text.Encoding]::ASCII.GetString($buf)
    if ($magic -ne 'GGUF') { throw "GGUF magic mismatch: got '$magic', expected 'GGUF'" }
    # sha256
    $hash = (Get-FileHash -LiteralPath $GgufPath -Algorithm SHA256).Hash
    if ($hash.ToUpper() -ne $ExpectedSha256.ToUpper()) {
        throw "GGUF sha256 mismatch: got $hash, expected $ExpectedSha256"
    }
    $info = [ordered]@{
        path = $GgufPath
        size_bytes = $fi.Length
        sha256 = $hash
        magic = $magic
        verified_at = (Get-Date).ToUniversalTime().ToString('o')
    }
    Save-Json -Path (Join-Path $EvidenceDir 'gguf-integrity.json') -Obj $info
    "GGUF size=$($fi.Length) sha256=$hash magic=$magic" | Set-Content -Path (Join-Path $EvidenceDir 'gguf-integrity.txt') -Encoding utf8
    Write-Output "GGUF verified: size=$($fi.Length) sha256=$hash magic=$magic"
    return $info
}

function Unload-Model {
    Write-Output "Unloading qwen4-local via Basalt API..."
    try {
        $resp = Invoke-Basalt -Method 'POST' -Path '/v1/unload' -Body @{ model = 'qwen4-local' } -TimeoutSec 120
        Write-Output "Unload response: $($resp | ConvertTo-Json -Compress)"
    } catch {
        Write-Warning "Unload call returned: $($_.Exception.Message)"
    }
    # poll until loaded=false (best effort)
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline) {
        try {
            $st = Get-Status
            if (-not [bool]$st.loaded) { 
                Write-Output "Status: loaded=false (unloaded)."
                return $st
            }
        } catch { }
        Start-Sleep -Seconds 2
    }
    try { $st = Get-Status; Write-Warning "Unload poll ended; loaded=$($st.loaded) model=$($st.model)"; return $st } catch { return $null }
}

function Load-Model {
    Write-Output "Restoring qwen4-local via Basalt API..."
    try {
        $resp = Invoke-Basalt -Method 'POST' -Path '/v1/load' -Body @{ model = 'qwen4-local' } -TimeoutSec 120
        Write-Output "Load response: $($resp | ConvertTo-Json -Compress)"
    } catch {
        Write-Warning "Load call returned: $($_.Exception.Message)"
    }
}

function Wait-Loaded {
    param([string]$Model = 'qwen4-local', [int]$TimeoutSec = 300)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $st = Get-Status
            if ([bool]$st.loaded -and $st.model -eq $Model) {
                Write-Output "Restore confirmed: loaded=true model=$Model"
                return $st
            }
            Write-Output "Waiting restore... loaded=$($st.loaded) model=$($st.model) loading=$($st.loading)"
        } catch {
            Write-Warning "Status poll error: $($_.Exception.Message)"
        }
        Start-Sleep -Seconds 5
    }
    throw "Restore timeout: qwen4-local not loaded after ${TimeoutSec}s"
}

function Start-Worker {
    if (-not (Test-Path -LiteralPath $LlamaServerPath)) { throw "llama-server not found: $LlamaServerPath" }
    # clear logs
    "" | Set-Content -Path $OutLog -Encoding ascii
    "" | Set-Content -Path $ErrLog -Encoding ascii

    $argList = @(
        '-m', $GgufPath,
        '--ctx-size', $CtxSize,
        '--parallel', $Parallel,
        '--n-gpu-layers', $GpuLayers,
        '--host', $WorkerHost,
        '--port', $WorkerPort,
        '--jinja'
    )
    Write-Output "Starting llama-server: $LlamaServerPath $($argList -join ' ')"
    $proc = Start-QuotedProcess -FilePath $LlamaServerPath -ArgumentList $argList -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog -PassThru -WindowStyle Hidden
    $proc.Id | Set-Content -Path $PidFile -Encoding ascii
    Write-Output "Started llama-server PID=$($proc.Id)"
    return $proc
}

function Test-WorkerAlive {
    param([int]$ProcessId)
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    return ($p -ne $null -and $p.ProcessName -eq 'llama-server')
}

function Wait-Health {
    param([int]$TimeoutSec = 180)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-Path -LiteralPath $PidFile)) { throw "PID file missing" }
        $pidVal = [int](Get-Content -LiteralPath $PidFile -Raw).Trim()
        if (-not (Test-WorkerAlive -ProcessId $pidVal)) {
            throw "llama-server process died (PID $pidVal). See $ErrLog"
        }
        try {
            $r = Invoke-RestMethod -Method Get -Uri "$WorkerUrl/health" -TimeoutSec 5
            Write-Output "Health OK: $($r | ConvertTo-Json -Compress)"
            return $true
        } catch {
            # not ready yet
        }
        Start-Sleep -Seconds 2
    }
    throw "Health timeout after ${TimeoutSec}s"
}

function Stop-Worker {
    if (-not (Test-Path -LiteralPath $PidFile)) {
        Write-Output "No PID file; nothing to stop."
        return
    }
    $pidRaw = (Get-Content -LiteralPath $PidFile -Raw).Trim()
    if (-not $pidRaw) { Write-Output "Empty PID file."; return }
    $pidVal = [int]$pidRaw
    $p = Get-Process -Id $pidVal -ErrorAction SilentlyContinue
    if ($p -eq $null) {
        Write-Output "Process $pidVal not running."
        Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
        return
    }
    if ($p.ProcessName -ne 'llama-server') {
        throw "PID $pidVal is not llama-server (name=$($p.ProcessName)); refusing to kill."
    }
    Write-Output "Stopping llama-server PID=$pidVal..."
    Stop-Process -Id $pidVal -ErrorAction Stop
    # wait for exit
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Id $pidVal -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Seconds 1
    }
    if (Get-Process -Id $pidVal -ErrorAction SilentlyContinue) {
        Write-Warning "Process $pidVal still running; attempting force."
        Stop-Process -Id $pidVal -Force -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
    Write-Output "Stopped llama-server PID=$pidVal."
}

function Run-Smoke {
    $modelTag = 'qwen3.5-4b'
    # chat
    $chatReq = [ordered]@{
        model = $modelTag
        messages = @(@{ role = 'user'; content = 'Reply with one short sentence: what is 2+2?' })
        max_tokens = 64
        temperature = 0.1
    }
    Save-Json -Path (Join-Path $EvidenceDir 'smoke-chat-request.json') -Obj $chatReq

    $t0 = Get-Date
    $chatResp = Invoke-RestMethod -Method Post -Uri "$WorkerUrl/v1/chat/completions" -ContentType 'application/json' -Body ($chatReq | ConvertTo-Json -Depth 10 -Compress) -TimeoutSec 120
    $t1 = Get-Date
    $wallChat = ($t1 - $t0).TotalSeconds
    Save-Json -Path (Join-Path $EvidenceDir 'smoke-chat-response.json') -Obj $chatResp

    $chatContent = ''
    try { $chatContent = $chatResp.choices[0].message.content } catch { }
    $tokPerSec = $null
    try {
        if ($chatResp.timings -and $chatResp.timings.predicted_per_second) {
            $tokPerSec = [double]$chatResp.timings.predicted_per_second
        }
    } catch { }
    if (-not $tokPerSec) {
        $compTokens = 0
        try { $compTokens = [int]$chatResp.usage.completion_tokens } catch { }
        if ($wallChat -gt 0 -and $compTokens -gt 0) { $tokPerSec = $compTokens / $wallChat }
    }

    Write-Output "Chat smoke: content='$chatContent' wall=${wallChat}s tok/s=$tokPerSec"

    # tool call
    $toolReq = [ordered]@{
        model = $modelTag
        messages = @(@{ role = 'user'; content = 'What is the weather in Paris? Use the available tool.' })
        tools = @(@{
            type = 'function'
            function = [ordered]@{
                name = 'get_weather'
                description = 'Get weather for a location'
                parameters = [ordered]@{
                    type = 'object'
                    properties = [ordered]@{ location = [ordered]@{ type = 'string' } }
                    required = @('location')
                }
            }
        })
        tool_choice = 'auto'
        max_tokens = 128
        temperature = 0.1
    }
    Save-Json -Path (Join-Path $EvidenceDir 'smoke-tool-request.json') -Obj $toolReq

    $t2 = Get-Date
    $toolResp = Invoke-RestMethod -Method Post -Uri "$WorkerUrl/v1/chat/completions" -ContentType 'application/json' -Body ($toolReq | ConvertTo-Json -Depth 10 -Compress) -TimeoutSec 120
    $t3 = Get-Date
    $wallTool = ($t3 - $t2).TotalSeconds
    Save-Json -Path (Join-Path $EvidenceDir 'smoke-tool-response.json') -Obj $toolResp

    $toolCalls = $null
    try { $toolCalls = $toolResp.choices[0].message.tool_calls } catch { }
    $hasToolCall = ($toolCalls -ne $null -and @($toolCalls).Count -gt 0)
    Write-Output "Tool smoke: hasToolCall=$hasToolCall wall=${wallTool}s"

    if (-not $hasToolCall) {
        throw "Tool-call smoke FAILED: no tool_call in response"
    }

    # timings record
    $timings = [ordered]@{
        chat_wall_seconds = [math]::Round($wallChat, 3)
        chat_tok_per_sec = if ($tokPerSec) { [math]::Round($tokPerSec, 3) } else { $null }
        chat_timings = $chatResp.timings
        chat_usage = $chatResp.usage
        tool_wall_seconds = [math]::Round($wallTool, 3)
        tool_usage = $toolResp.usage
        tool_calls = $toolCalls
    }
    Save-Json -Path (Join-Path $EvidenceDir 'smoke-timings.json') -Obj $timings

    return [ordered]@{
        chat_content = $chatContent
        chat_tok_per_sec = $tokPerSec
        chat_wall = $wallChat
        tool_has_call = $hasToolCall
    }
}

# ---------- action: stop ----------
if ($Action -eq 'stop') {
    Stop-Worker
    Write-Output "Done."
    return
}

# ---------- action: start ----------
if ($Action -eq 'start') {
    Verify-Gguf | Out-Null
    $proc = Start-Worker
    Wait-Health -TimeoutSec $HealthTimeoutSec
    Write-Output "Worker ready at $WorkerUrl"
    return
}

# ---------- action: smoke ----------
Write-Output "=== Z003 Option B smoke ==="
$workerProc = $null
$smokeResult = $null
$healthReadySec = $null
$restoreStatus = $null

try {
    # before unload
    $smiBefore = Get-NvidiaSmi
    $smiBefore | Set-Content -Path (Join-Path $EvidenceDir 'nvidia-before-unload.txt') -Encoding utf8
    Write-Output "Captured nvidia-smi before unload."

    # unload
    $unloadStart = Get-Date
    $stBefore = Get-Status
    Save-Json -Path (Join-Path $EvidenceDir 'status-before-unload.json') -Obj $stBefore
    Unload-Model | Out-Null
    $unloadEnd = Get-Date
    $unloadSec = ($unloadEnd - $unloadStart).TotalSeconds
    Write-Output "Unload elapsed: $([math]::Round($unloadSec,2))s"

    # after unload
    Start-Sleep -Seconds 3
    $smiAfterUnload = Get-NvidiaSmi
    $smiAfterUnload | Set-Content -Path (Join-Path $EvidenceDir 'nvidia-after-unload.txt') -Encoding utf8
    $stAfterUnload = Get-Status
    Save-Json -Path (Join-Path $EvidenceDir 'status-after-unload.json') -Obj $stAfterUnload

    # verify gguf
    Verify-Gguf | Out-Null

    # start worker
    $tStart = Get-Date
    $workerProc = Start-Worker
    Wait-Health -TimeoutSec $HealthTimeoutSec
    $tReady = Get-Date
    $healthReadySec = ($tReady - $tStart).TotalSeconds
    Write-Output "Worker health ready in $([math]::Round($healthReadySec,2))s"

    # during worker smi
    $smiDuring = Get-NvidiaSmi
    $smiDuring | Set-Content -Path (Join-Path $EvidenceDir 'nvidia-during-worker.txt') -Encoding utf8

    # ram baseline
    try {
        $os = Get-CimInstance Win32_OperatingSystem
        $ramUsedGiB = [math]::Round(($os.TotalVisibleMemorySize - $os.FreePhysicalMemory) / 1MB, 2)
        $ramTotalGiB = [math]::Round($os.TotalVisibleMemorySize / 1MB, 2)
        "RAM used=${ramUsedGiB} GiB / total=${ramTotalGiB} GiB" | Set-Content -Path (Join-Path $EvidenceDir 'ram-baseline.txt') -Encoding utf8
    } catch {
        Write-Warning "RAM measure failed: $($_.Exception.Message)"
    }

    # smoke
    $smokeResult = Run-Smoke

    Write-Output "=== Smoke summary ==="
    Write-Output "Chat tok/s: $($smokeResult.chat_tok_per_sec)  wall: $([math]::Round($smokeResult.chat_wall,2))s"
    Write-Output "Tool call present: $($smokeResult.tool_has_call)"
    Write-Output "Health ready: $([math]::Round($healthReadySec,2))s"
    Write-Output "Unload elapsed: $([math]::Round($unloadSec,2))s"
} finally {
    # stop worker if running
    try {
        if (Test-Path -LiteralPath $PidFile) { Stop-Worker }
    } catch {
        Write-Warning "Stop-Worker failed: $($_.Exception.Message)"
    }
    # restore model
    try {
        Load-Model
        $restoreStatus = Wait-Loaded -Model 'qwen4-local' -TimeoutSec $RestoreTimeoutSec
        Save-Json -Path (Join-Path $EvidenceDir 'status-after-restore.json') -Obj $restoreStatus
    } catch {
        Write-Error "RESTORE FAILED: $($_.Exception.Message)"
    }
    # after restore smi
    try {
        $smiAfterRestore = Get-NvidiaSmi
        $smiAfterRestore | Set-Content -Path (Join-Path $EvidenceDir 'nvidia-after-restore.txt') -Encoding utf8
    } catch { }
}

# write final summary json
$summary = [ordered]@{
    action = 'smoke'
    health_ready_seconds = if ($healthReadySec) { [math]::Round($healthReadySec,3) } else { $null }
    unload_seconds = if ($unloadSec) { [math]::Round($unloadSec,3) } else { $null }
    chat_tok_per_sec = if ($smokeResult) { $smokeResult.chat_tok_per_sec } else { $null }
    chat_wall_seconds = if ($smokeResult) { [math]::Round($smokeResult.chat_wall,3) } else { $null }
    tool_call_present = if ($smokeResult) { $smokeResult.tool_has_call } else { $false }
    restore_loaded = if ($restoreStatus) { [bool]$restoreStatus.loaded } else { $false }
    restore_model = if ($restoreStatus) { $restoreStatus.model } else { $null }
    finished_at = (Get-Date).ToUniversalTime().ToString('o')
}
Save-Json -Path (Join-Path $EvidenceDir 'summary.json') -Obj $summary

Write-Output "=== Final summary ==="
$summary | ConvertTo-Json -Depth 5

# verify restore
$finalStatus = Get-Status
if (-not [bool]$finalStatus.loaded -or $finalStatus.model -ne 'qwen4-local') {
    Write-Error "FINAL STATUS NOT RESTORED: loaded=$($finalStatus.loaded) model=$($finalStatus.model)"
    exit 1
}
Write-Output "Restore verified: loaded=true model=qwen4-local"
exit 0