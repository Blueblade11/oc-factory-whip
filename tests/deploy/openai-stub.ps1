<#
.SYNOPSIS
    Hermetic non-Basalt OpenAI-compatible HTTP stub for deployability tests
    (T340/#417 FU-17, #439, T358).

.DESCRIPTION
    Minimal loopback-only HTTP/1.1 stub serving the OpenAI-compatible endpoints
    the shipped harness deploy/probe path calls:

      GET  /v1/models             -> {"object":"list","data":[...]}
      GET  /models                -> same (baseURL-relative probe used by bootstrap.ps1)
      POST /v1/chat/completions   -> deterministic chat.completion JSON
      POST /chat/completions      -> same
      GET  /health                -> {"status":"ok"}

    Uses System.Net.Sockets.TcpListener on an OS-assigned ephemeral loopback port
    (no HTTP.sys URL ACL, no hardcoded port, no real network egress). No real
    provider, inference server, API key or Basalt-Ada identity is used: the
    provider is synthetic ('stub-openai' / 'stub-chat').

    Requests are appended as deterministic lines (no timestamps) to
    -RequestLogPath for hermeticity assertions:

      METHOD|PATH|BEARER_PRESENT|MODEL|EXPECTED_TOKEN

    Launch as a child process with -ReadyPath and -StopPath so the parent test
    can stop it cleanly without process termination:

      powershell -NoProfile -ExecutionPolicy Bypass -File tests/deploy/openai-stub.ps1 `
          -ReadyPath <temp>\stub.ready -StopPath <temp>\stub.stop `
          -RequestLogPath <temp>\stub.requests.log

    The stub writes its base URL (e.g. http://127.0.0.1:54321/v1) to
    -ReadyPath, serves requests until -StopPath appears, then exits 0.

    Compatibility: Windows PowerShell 5.1 and PowerShell 7 (ASCII-only, no
    pwsh-only syntax).
#>
[CmdletBinding()]
param(
    [string]$ProviderId = 'stub-openai',
    [string]$ModelId = 'stub-chat',
    [string]$ExpectedToken = 'stub-token',
    [string]$ReadyPath = '',
    [string]$StopPath = '',
    [string]$RequestLogPath = ''
)

$ErrorActionPreference = 'Stop'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-StubResponse {
    param(
        $Stream,
        [int]$StatusCode,
        [string]$StatusText,
        [string]$Body
    )
    $bytes = $utf8NoBom.GetBytes($Body)
    $reason = switch ($StatusCode) {
        200 { 'OK' }
        404 { 'Not Found' }
        default { 'Error' }
    }
    $head = ('HTTP/1.1 {0} {1}' -f $StatusCode, $reason)
    $header = ($head + "`r`n" +
        'Content-Type: application/json; charset=utf-8' + "`r`n" +
        ('Content-Length: {0}' -f $bytes.Length) + "`r`n" +
        'Connection: close' + "`r`n`r`n")
    $hb = $utf8NoBom.GetBytes($header)
    $Stream.Write($hb, 0, $hb.Length)
    $Stream.Write($bytes, 0, $bytes.Length)
    $Stream.Flush()
}

$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
$listener.Start()
$port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
$baseUrl = ('http://127.0.0.1:{0}/v1' -f $port)

try {
    if ($ReadyPath) {
        [System.IO.File]::WriteAllText($ReadyPath, $baseUrl, $utf8NoBom)
    }

    while (-not ($StopPath -and (Test-Path -LiteralPath $StopPath))) {
        if (-not $listener.Pending()) {
            Start-Sleep -Milliseconds 50
            continue
        }
        $client = $listener.AcceptTcpClient()
        try {
            $stream = $client.GetStream()
            $reader = New-Object System.IO.StreamReader($stream, $utf8NoBom, $false, 1024, $true)
            $requestLine = $reader.ReadLine()
            $headers = @{}
            while ($null -ne $requestLine) {
                $h = $reader.ReadLine()
                if ($null -eq $h -or $h -eq '') { break }
                $idx = $h.IndexOf(':')
                if ($idx -gt 0) {
                    $headers[$h.Substring(0, $idx).Trim().ToLowerInvariant()] = $h.Substring($idx + 1).Trim()
                }
            }
            if (-not $requestLine) { continue }
            $parts = $requestLine -split '\s+'
            $method = if ($parts.Count -ge 1) { $parts[0].ToUpperInvariant() } else { '' }
            $target = if ($parts.Count -ge 2) { $parts[1] } else { '' }
            $path = ($target -split '\?')[0]
            $auth = ''
            if ($headers.ContainsKey('authorization')) { $auth = [string]$headers['authorization'] }
            $bearer = if ($auth -match '^Bearer\s+\S+') { 'yes' } else { 'no' }

            $bodyText = ''
            if ($headers.ContainsKey('content-length')) {
                $len = 0
                if ([int]::TryParse($headers['content-length'], [ref]$len) -and $len -gt 0 -and $len -le 65536) {
                    $chars = New-Object char[] $len
                    $read = 0
                    while ($read -lt $len) {
                        $n = $reader.Read($chars, $read, ($len - $read))
                        if ($n -le 0) { break }
                        $read += $n
                    }
                    $bodyText = (New-Object string($chars, 0, $read))
                }
            }
            $modelSeen = '-'
            if ($bodyText) {
                try {
                    $bodyObj = $bodyText | ConvertFrom-Json
                    if ($bodyObj -and $bodyObj.PSObject.Properties['model']) { $modelSeen = [string]$bodyObj.model }
                }
                catch { $modelSeen = 'unparsed' }
            }
            if ($RequestLogPath) {
                $line = ('{0}|{1}|{2}|{3}|{4}' -f $method, $path, $bearer, $modelSeen, $ExpectedToken)
                [System.IO.File]::AppendAllText($RequestLogPath, ($line + "`n"), $utf8NoBom)
            }

            if ($path -in @('/v1/models', '/models') -and $method -eq 'GET') {
                $payload = [ordered]@{
                    object = 'list'
                    data   = @([ordered]@{
                        id       = $ModelId
                        object   = 'model'
                        owned_by = $ProviderId
                    })
                }
                Write-StubResponse -Stream $stream -StatusCode 200 -Body ($payload | ConvertTo-Json -Depth 8 -Compress)
            }
            elseif ($path -in @('/v1/chat/completions', '/chat/completions') -and $method -eq 'POST') {
                $payload = [ordered]@{
                    id      = 'chatcmpl-stub-0001'
                    object  = 'chat.completion'
                    created = 0
                    model   = $ModelId
                    choices = @([ordered]@{
                        index         = 0
                        message       = [ordered]@{ role = 'assistant'; content = 'stub-ok' }
                        finish_reason = 'stop'
                    })
                    usage   = [ordered]@{ prompt_tokens = 1; completion_tokens = 1; total_tokens = 2 }
                }
                Write-StubResponse -Stream $stream -StatusCode 200 -Body ($payload | ConvertTo-Json -Depth 8 -Compress)
            }
            elseif ($path -eq '/health' -and $method -eq 'GET') {
                Write-StubResponse -Stream $stream -StatusCode 200 -Body '{"status":"ok"}'
            }
            else {
                Write-StubResponse -Stream $stream -StatusCode 404 -Body '{"error":{"message":"not found","type":"stub_error"}}'
            }
        }
        finally {
            try { $client.Close() } catch { }
        }
    }
}
finally {
    try { $listener.Stop() } catch { }
    try { $listener.Server.Dispose() } catch { }
}
exit 0
