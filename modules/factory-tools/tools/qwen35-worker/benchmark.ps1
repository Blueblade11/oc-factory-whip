<#
.SYNOPSIS
  Z006 benchmark: Qwen3.5-4B worker vs Qwen4 baseline (serialized inference, overhead charged).

.DESCRIPTION
  Runs a deterministic, programmatically-scored task suite against:
    - qwen4  : Basalt-Ada resident model at 8080 (model qwen4-local)
    - worker : Qwen3.5-4B via llama-server at 8081 (swap lifecycle; overhead charged)
  Modes: -Model qwen4 | worker | both (default both). Outputs results JSON + summary.

  Safety: never kills Basalt; only stops the llama-server it started; restores qwen4-local in finally.
.NOTES
  PS 5.1/7 compatible. API key read from file, never printed.
#>
param(
    [ValidateSet('qwen4','worker','both')]
    [string]$Model = 'both',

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
    [int]$RequestTimeoutSec = 300,
    [int]$MaxTokens = 512,
    [int]$Repeats = 1,

    [string]$EvidenceDir = ''
)

$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'process-quoting.ps1')
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
# Resolve the install root: live install = the dir holding orchestration/;
# module source checkout = <repo>/modules/factory-tools/tools/qwen35-worker -> <repo>.
$RepoRoot = $ScriptDir
while ($RepoRoot -and -not (Test-Path -LiteralPath (Join-Path $RepoRoot 'orchestration'))) { $RepoRoot = Split-Path -Parent $RepoRoot }
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent (Split-Path -Parent $ScriptDir) }
if (-not $EvidenceDir) { $EvidenceDir = Join-Path $RepoRoot '.harness\evidence\Z006' }
New-Item -ItemType Directory -Force -Path $EvidenceDir | Out-Null
$PidFile = Join-Path $EvidenceDir 'worker.pid'
$OutLog = Join-Path $EvidenceDir 'llama-server.out.log'
$ErrLog = Join-Path $EvidenceDir 'llama-server.err.log'

# ---------- helpers ----------
function Get-ApiKey { param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "API key file not found: $Path" }
    $raw = Get-Content -LiteralPath $Path -Raw
    $key = $raw.Trim()
    if (-not $key) { throw "API key file empty: $Path" }
    return $key
}
function Get-BasaltHeaders {
    $key = Get-ApiKey -Path $ApiKeyFile
    return @{ Authorization = "Bearer $key"; "Content-Type" = "application/json" }
}
function Invoke-Basalt {
    param([string]$Method,[string]$Path,[object]$Body=$null,[int]$TimeoutSec=60)
    $uri = ($BasaltUrl.TrimEnd('/')) + $Path
    $headers = Get-BasaltHeaders
    if ($Body -ne $null) {
        $json = $Body | ConvertTo-Json -Depth 10 -Compress
        return Invoke-RestMethod -Method $Method -Uri $uri -Headers $headers -Body $json -TimeoutSec $TimeoutSec
    } else {
        return Invoke-RestMethod -Method $Method -Uri $uri -Headers $headers -TimeoutSec $TimeoutSec
    }
}
function Get-Status { return Invoke-Basalt -Method 'GET' -Path '/v1/status' -TimeoutSec 30 }
function Unload-Model {
    $t0 = Get-Date
    try { Invoke-Basalt -Method 'POST' -Path '/v1/unload' -Body @{ model='qwen4-local' } -TimeoutSec 120 | Out-Null } catch { Write-Warning "unload: $($_.Exception.Message)" }
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline) {
        try { $st = Get-Status; if (-not [bool]$st.loaded) { return @{ seconds=[math]::Round(((Get-Date)-$t0).TotalSeconds,3); status=$st } } } catch { }
        Start-Sleep -Seconds 2
    }
    $st = Get-Status
    return @{ seconds=[math]::Round(((Get-Date)-$t0).TotalSeconds,3); status=$st }
}
function Load-Model {
    try { Invoke-Basalt -Method 'POST' -Path '/v1/load' -Body @{ model='qwen4-local' } -TimeoutSec 120 | Out-Null } catch { Write-Warning "load: $($_.Exception.Message)" }
}
function Wait-Loaded {
    param([string]$Model='qwen4-local',[int]$TimeoutSec=300)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try { $st = Get-Status; if ([bool]$st.loaded -and $st.model -eq $Model) { return $st } } catch { }
        Start-Sleep -Seconds 5
    }
    throw "Restore timeout"
}
function Verify-Gguf {
    if (-not (Test-Path -LiteralPath $GgufPath)) { throw "GGUF not found: $GgufPath" }
    $fi = Get-Item -LiteralPath $GgufPath
    if ($fi.Length -ne $ExpectedSize) { throw "GGUF size mismatch" }
    $fs = [System.IO.File]::OpenRead($GgufPath)
    try { $buf=New-Object byte[] 4; $fs.Read($buf,0,4) | Out-Null } finally { $fs.Close() }
    $magic = [System.Text.Encoding]::ASCII.GetString($buf)
    if ($magic -ne 'GGUF') { throw "GGUF magic mismatch" }
    $hash = (Get-FileHash -LiteralPath $GgufPath -Algorithm SHA256).Hash
    if ($hash.ToUpper() -ne $ExpectedSha256.ToUpper()) { throw "GGUF sha256 mismatch" }
}
function Start-WorkerProc {
    if (-not (Test-Path -LiteralPath $LlamaServerPath)) { throw "llama-server not found" }
    "" | Set-Content -Path $OutLog -Encoding ascii
    "" | Set-Content -Path $ErrLog -Encoding ascii
    $argList = @('-m',$GgufPath,'--ctx-size',$CtxSize,'--parallel',$Parallel,'--n-gpu-layers',$GpuLayers,'--host',$WorkerHost,'--port',$WorkerPort,'--jinja')
    $proc = Start-QuotedProcess -FilePath $LlamaServerPath -ArgumentList $argList -RedirectStandardOutput $OutLog -RedirectStandardError $ErrLog -PassThru -WindowStyle Hidden
    $proc.Id | Set-Content -Path $PidFile -Encoding ascii
    return $proc
}
function Test-WorkerAlive { param([int]$ProcessId)
    $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    return ($p -ne $null -and $p.ProcessName -eq 'llama-server')
}
function Wait-WorkerHealth {
    param([int]$TimeoutSec=180)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (-not (Test-Path -LiteralPath $PidFile)) { throw "PID file missing" }
        $pidVal = [int](Get-Content -LiteralPath $PidFile -Raw).Trim()
        if (-not (Test-WorkerAlive -ProcessId $pidVal)) { throw "llama-server died (PID $pidVal). See $ErrLog" }
        try {
            $r = Invoke-RestMethod -Method Get -Uri "$WorkerUrl/health" -TimeoutSec 5
            return $true
        } catch { }
        Start-Sleep -Seconds 2
    }
    throw "Health timeout"
}
function Stop-WorkerProc {
    if (-not (Test-Path -LiteralPath $PidFile)) { return }
    $pidRaw = (Get-Content -LiteralPath $PidFile -Raw).Trim()
    if (-not $pidRaw) { return }
    $pidVal = [int]$pidRaw
    $p = Get-Process -Id $pidVal -ErrorAction SilentlyContinue
    if ($p -eq $null) { Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue; return }
    if ($p.ProcessName -ne 'llama-server') { throw "PID $pidVal not llama-server" }
    Stop-Process -Id $pidVal -ErrorAction Stop
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-Process -Id $pidVal -ErrorAction SilentlyContinue)) { break }
        Start-Sleep -Seconds 1
    }
    if (Get-Process -Id $pidVal -ErrorAction SilentlyContinue) { Stop-Process -Id $pidVal -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
}
function Get-WorkerModelName {
    try {
        $r = Invoke-RestMethod -Method Get -Uri "$WorkerUrl/v1/models" -TimeoutSec 30
        $id = $r.data[0].id
        if ($id -and ($id -notmatch '[\\/]' )) { return $id }
    } catch { }
    return 'qwen3.5-4b'
}
function Strip-Fences($s) {
    if ($null -eq $s) { return '' }
    $t = [string]$s
    $t = $t -replace '```json\s*','' -replace '```\s*',''
    return $t.Trim()
}
function Try-ParseJson($s) {
    $t = Strip-Fences $s
    try { return ($t | ConvertFrom-Json) } catch { return $null }
}

# ---------- task suite ----------
# Each task: id, category, prompt, max_tokens maybe, check scriptblock receives content string and returns bool
$Tasks = @(
    @{ id='T01'; category='arithmetic'; prompt='What is 17 * 23? Reply with only the integer, no explanation.'; check={ param($c) ($c.Trim() -match '^\D*391\D*$') } },
    @{ id='T02'; category='arithmetic'; prompt='A car travels 60 miles per hour for 2.5 hours. How many miles does it travel? Reply with only the number.'; check={ param($c) ($c.Trim() -match '150') } },
    @{ id='T03'; category='json-schema'; prompt='Return a JSON object with keys "name" (string), "age" (integer), "city" (string). Values: Alice, 30, Paris. Output JSON only, no markdown.'; check={ param($c) $o=Try-ParseJson $c; if($null -eq $o){$false}else{ ($o.PSObject.Properties.Name -contains 'name') -and ($o.PSObject.Properties.Name -contains 'age') -and ($o.PSObject.Properties.Name -contains 'city') -and $o.name -eq 'Alice' -and [int]$o.age -eq 30 -and $o.city -eq 'Paris' } } },
    @{ id='T04'; category='instruction-following'; prompt='Reply with exactly 5 words. No more, no less.'; check={ param($c) ($c.Trim() -split '\s+' | Where-Object { $_ -ne '' }).Count -eq 5 } },
    @{ id='T05'; category='tool-call'; prompt='What is the weather in Paris? Use the available tool.'; tools=@(@{type='function';function=@{name='get_weather';description='Get weather for a location';parameters=@{type='object';properties=@{location=@{type='string'}};required=@('location')}}}); check={ param($c,$tc) if($tc){ $args=$tc[0].function.arguments; if($args -is [string]){ $o=Try-ParseJson $args } else { $o=$args }; return ($tc[0].function.name -eq 'get_weather') -and ($o.location -match 'Paris') } else { $false } } },
    @{ id='T06'; category='coding'; prompt='Implement a function square_plus_one(n) that returns n*n+1. What does square_plus_one(4) return? Reply with only the number.'; check={ param($c) ($c.Trim() -match '17') } },
    @{ id='T07'; category='needle'; prompt='The meeting code is AX7-99. Other details are irrelevant. What is the meeting code? Reply with only the code.'; check={ param($c) ($c.Trim() -match 'AX7-99') } },
    @{ id='T08'; category='classification'; prompt='Classify the sentiment of "I love this product" as positive, negative, or neutral. Reply with one lowercase word only.'; check={ param($c) ($c.Trim().ToLower() -eq 'positive') } },
    @{ id='T09'; category='json-array'; prompt='Return a JSON array containing the first three prime numbers. Output JSON only.'; check={ param($c) $o=Try-ParseJson $c; if($o -is [Array]){ return ($o.Count -eq 3) -and ($o[0]-eq 2) -and ($o[1]-eq 3) -and ($o[2]-eq 5) } else { $false } } },
    @{ id='T10'; category='format'; prompt='List exactly three colors, one per line, with no bullets or numbers.'; check={ param($c) $lines=($c.Trim() -split "`n" | Where-Object { $_.Trim() -ne '' }); return $lines.Count -eq 3 } }
)

function Invoke-Chat {
    param([string]$BaseUrl,[string]$ModelName,[hashtable]$Task,[int]$TimeoutSec)
    $uri = ($BaseUrl.TrimEnd('/')) + '/v1/chat/completions'
    $headers = if ($BaseUrl -match ':8080') { Get-BasaltHeaders } else { @{ 'Content-Type'='application/json' } }
    $body = [ordered]@{
        model = $ModelName
        messages = @(@{ role='user'; content=$Task.prompt })
        max_tokens = $MaxTokens
        temperature = 0
    }
    if ($Task.ContainsKey('tools') -and $Task.tools) {
        $body['tools'] = $Task.tools
        $body['tool_choice'] = 'auto'
    }
    $json = $body | ConvertTo-Json -Depth 10 -Compress
    $t0 = Get-Date
    $resp = Invoke-RestMethod -Method Post -Uri $uri -Headers $headers -Body $json -TimeoutSec $TimeoutSec
    $t1 = Get-Date
    $wallMs = [math]::Round((($t1-$t0).TotalMilliseconds),0)
    $content = ''
    try { $content = [string]$resp.choices[0].message.content } catch { $content='' }
    if ([string]::IsNullOrWhiteSpace($content)) {
        try { $content = [string]$resp.choices[0].message.reasoning_content } catch { }
    }
    $toolCalls = $null
    try { $toolCalls = $resp.choices[0].message.tool_calls } catch { $toolCalls=$null }
    $usage = $resp.usage
    return @{ wall_ms=$wallMs; content=$content; tool_calls=$toolCalls; usage=$usage; raw=$resp }
}

function Run-Suite {
    param([string]$BaseUrl,[string]$ModelName,[int]$TimeoutSec)
    $results = @()
    foreach ($task in $Tasks) {
        $pass = $false
        $err = $null
        $wallMs = 0
        $content = ''
        $usage = $null
        $toolCalls = $null
        try {
            $r = Invoke-Chat -BaseUrl $BaseUrl -ModelName $ModelName -Task $task -TimeoutSec $TimeoutSec
            $wallMs = $r.wall_ms
            $content = $r.content
            $toolCalls = $r.tool_calls
            $usage = $r.usage
            # scoring
            if ($task.id -eq 'T05') {
                $pass = & $task.check $content $toolCalls
            } else {
                $pass = & $task.check $content
            }
        } catch {
            $err = $_.Exception.Message
        }
        $promptTok = 0; $compTok = 0
        try { $promptTok = [int]$usage.prompt_tokens } catch {}
        try { $compTok = [int]$usage.completion_tokens } catch {}
        $results += [ordered]@{
            task_id = $task.id
            category = $task.category
            pass = [bool]$pass
            wall_ms = $wallMs
            prompt_tokens = $promptTok
            completion_tokens = $compTok
            content_snippet = ($content -replace "`r`n",' ' -replace "`n",' ').Substring(0,[Math]::Min(300,$content.Length))
            error = $err
        }
        # save raw response per task
        $rawPath = Join-Path $EvidenceDir ("raw_{0}_{1}.json" -f $ModelName.Replace('/','-'), $task.id)
        try { ($r.raw | ConvertTo-Json -Depth 20) | Set-Content -Path $rawPath -Encoding utf8 } catch { }
        Write-Host ("[{0}] {1} {2}: pass={3} wall={4}ms ptok={5} ctok={6}" -f $ModelName,$task.id,$task.category,$pass,$wallMs,$promptTok,$compTok)
    }
    return $results
}

# ---------- main ----------
$allResults = [ordered]@{}
$summaryTable = @()

# qwen4 baseline
if ($Model -eq 'qwen4' -or $Model -eq 'both') {
    Write-Output "=== Running baseline: qwen4-local (8080) ==="
    $st = Get-Status
    Write-Output "Status before: loaded=$($st.loaded) model=$($st.model)"
    $t0 = Get-Date
    $res = Run-Suite -BaseUrl $BasaltUrl -ModelName 'qwen4-local' -TimeoutSec $RequestTimeoutSec
    $t1 = Get-Date
    $totalMs = [math]::Round((($t1-$t0).TotalMilliseconds),0)
    $passCount = ($res | Where-Object { $_.pass }).Count
    $totalPrompt = 0; $totalComp = 0
    foreach ($t in $res) { $totalPrompt += [int]$t['prompt_tokens']; $totalComp += [int]$t['completion_tokens'] }
    $allResults['qwen4'] = [ordered]@{
        model = 'qwen4-local'
        base_url = $BasaltUrl
        tasks = $res
        total_wall_ms = $totalMs
        switch_overhead_ms = 0
        charged_total_ms = $totalMs
        pass_count = $passCount
        task_count = $res.Count
        success_rate = [math]::Round(100.0*$passCount/$res.Count,1)
        prompt_tokens_total = $totalPrompt
        completion_tokens_total = $totalComp
    }
    Write-Output ("qwen4: pass={0}/{1} ({2}%) wall={3}ms ptok={4} ctok={5}" -f $passCount,$res.Count,$allResults['qwen4'].success_rate,$totalMs,$totalPrompt,$totalComp)
}

# worker
if ($Model -eq 'worker' -or $Model -eq 'both') {
    Write-Output "=== Running worker: Qwen3.5-4B (swap lifecycle) ==="
    $switchOverheadMs = 0
    $workerProc = $null
    $restoreStatus = $null
    $workerModelName = 'qwen3.5-4b'
    $swapStart = Get-Date
    try {
        # unload
        $u = Unload-Model
        $unloadSec = $u.seconds
        Write-Output "Unload elapsed: $unloadSec s"
        Start-Sleep -Seconds 3
        Verify-Gguf
        # start
        $tStart = Get-Date
        $workerProc = Start-WorkerProc
        Wait-WorkerHealth -TimeoutSec $HealthTimeoutSec
        $tReady = Get-Date
        $healthReadySec = [math]::Round((($tReady-$tStart).TotalSeconds),3)
        Write-Output "Worker health ready in $healthReadySec s"
        $workerModelName = Get-WorkerModelName
        Write-Output "Worker model name: $workerModelName"
        # swap overhead so far (unload + start+health) ; stop+restore added later
        $overheadBeforeSuite = [math]::Round((($tReady-$swapStart).TotalMilliseconds),0)
        Write-Output "Overhead before suite: $overheadBeforeSuite ms"

        $t0 = Get-Date
        $res = Run-Suite -BaseUrl $WorkerUrl -ModelName $workerModelName -TimeoutSec $RequestTimeoutSec
        $t1 = Get-Date
        $suiteMs = [math]::Round((($t1-$t0).TotalMilliseconds),0)
    } finally {
        # stop worker
        try { Stop-WorkerProc } catch { Write-Warning "Stop-Worker failed: $($_.Exception.Message)" }
        # restore
        try {
            $restoreT0 = Get-Date
            Load-Model
            $restoreStatus = Wait-Loaded -Model 'qwen4-local' -TimeoutSec $RestoreTimeoutSec
            $restoreSec = [math]::Round(((Get-Date)-$restoreT0).TotalSeconds,3)
            Write-Output "Restore elapsed: $restoreSec s"
        } catch {
            Write-Error "RESTORE FAILED: $($_.Exception.Message)"
        }
    }
    $swapEnd = Get-Date
    $switchOverheadMs = [math]::Round((($swapEnd-$swapStart).TotalMilliseconds) - $suiteMs, 0)
    # ensure not negative
    if ($switchOverheadMs -lt 0) { $switchOverheadMs = 0 }
    $chargedTotalMs = $suiteMs + $switchOverheadMs
    $passCount = ($res | Where-Object { $_.pass }).Count
    $totalPrompt = 0; $totalComp = 0
    foreach ($t in $res) { $totalPrompt += [int]$t['prompt_tokens']; $totalComp += [int]$t['completion_tokens'] }
    $allResults['worker'] = [ordered]@{
        model = $workerModelName
        base_url = $WorkerUrl
        tasks = $res
        total_wall_ms = $suiteMs
        switch_overhead_ms = $switchOverheadMs
        charged_total_ms = $chargedTotalMs
        pass_count = $passCount
        task_count = $res.Count
        success_rate = [math]::Round(100.0*$passCount/$res.Count,1)
        prompt_tokens_total = $totalPrompt
        completion_tokens_total = $totalComp
        health_ready_seconds = $healthReadySec
        unload_seconds = $unloadSec
    }
    Write-Output ("worker: pass={0}/{1} ({2}%) suite={3}ms overhead={4}ms charged={5}ms ptok={6} ctok={7}" -f $passCount,$res.Count,$allResults['worker'].success_rate,$suiteMs,$switchOverheadMs,$chargedTotalMs,$totalPrompt,$totalComp)
}

# save results json
$ts = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
$resultsPath = Join-Path $EvidenceDir "results_$ts.json"
$allResults | ConvertTo-Json -Depth 20 | Set-Content -Path $resultsPath -Encoding utf8
# also a stable latest
$allResults | ConvertTo-Json -Depth 20 | Set-Content -Path (Join-Path $EvidenceDir 'results-latest.json') -Encoding utf8

# summary table
Write-Output ""
Write-Output "=== SUMMARY ==="
foreach ($k in $allResults.Keys) {
    $r = $allResults[$k]
    Write-Output ("{0}: success={1}% ({2}/{3}) charged_total={4}ms (suite={5}ms overhead={6}ms) prompt_tokens={7} completion_tokens={8}" -f $k,$r.success_rate,$r.pass_count,$r.task_count,$r.charged_total_ms,$r.total_wall_ms,$r.switch_overhead_ms,$r.prompt_tokens_total,$r.completion_tokens_total)
}

# final status check
$finalStatus = Get-Status
Write-Output "Final Basalt status: loaded=$($finalStatus.loaded) model=$($finalStatus.model)"
if (-not [bool]$finalStatus.loaded -or $finalStatus.model -ne 'qwen4-local') {
    Write-Error "FINAL STATUS NOT RESTORED"
    exit 1
}
Write-Output "OK"
exit 0