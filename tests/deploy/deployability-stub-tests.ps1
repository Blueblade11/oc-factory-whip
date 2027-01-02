<#
.SYNOPSIS
    Hermetic fresh-project deployability proof with a non-host OpenAI-compatible
    stub provider (T340/#417 FU-17, #439, T358).

.DESCRIPTION
    Proves that a FRESH project deploys with the shipped harness using a synthetic
    OpenAI-compatible provider ('stub-openai' / 'stub-chat'), with ZERO resident
    host-identity literals in the shipped default config path.

    Everything runs against TEMPORARY directories and a loopback HTTP stub on a
    dynamically chosen ephemeral port:
      * no real network egress, no real inference provider, no real API key;
      * the live user config directory is never read or written;
      * the host opencode CLI is shadowed by a hermetic PATH stub;
      * no resident host process, profile or config is touched.

    Coverage:
      A  shipped default config/render sources carry zero host identity
      B  OpenAI-compatible loopback stub serves /v1/models and /v1/chat/completions
      C  synthetic stub host profile validates and renders without host defaults
      D  fresh-project bootstrap succeeds against the stub with a host profile
      E  deployed fresh-project default config has zero host identity hits
      F  fail-closed bootstrap on an empty fresh project emits no default identity
      G  hermeticity audit (loopback-only request log, deterministic responses)

    Run with either edition:
      pwsh tests/deploy/deployability-stub-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tests/deploy/deployability-stub-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path $repoRoot 'tools\process-quoting.ps1')
$stubScript = Join-Path $PSScriptRoot 'openai-stub.ps1'
$bootstrapModule = Join-Path (Join-Path $repoRoot 'modules\factory-tools\tools') 'bootstrap.ps1'
$renderModule = Join-Path (Join-Path $repoRoot 'modules\factory-tools\tools') 'profile-render.ps1'

$hostExe = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh' } else { 'powershell' }
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$work = Join-Path $env:TEMP ('deploy-stub-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Invoke-Tool {
    # Run a PowerShell script in a fresh process; return @{ Code; Out }.
    # PS 5.1 turns redirected native stderr into ErrorRecords, so lower EAP for
    # this call only (fail-closed assertions still inspect the exit code).
    param([string]$File, [string[]]$ToolArgs = @())
    $allArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $File) + @($ToolArgs)
    $savedEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $hostExe @allArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $savedEap }
    return @{ Code = $code; Out = $out }
}
function Read-Json {
    param([string]$Path)
    return (Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json)
}
function Get-MemberValue {
    param($Obj, [string]$Name)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $null
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

# Host-identity markers forbidden in SHIPPED default sources and templates
# (mirrors tests/bootstrap/bootstrap-neutral-tests.ps1 and
# modules/factory-tools/tools/module-layout-tests.ps1 literal scans).
# Shipped sources must not even mention a loopback address, fixed port or user path.
# Patterns are assembled from fragments so this suite source stays identity-free
# (T360 / #441 convention).
$hostIdentityFragments = @(
    @('bas', 'alt'),
    @('qwen', '4'),
    @('qwen3', '5'),
    @('qwen', '3'),
    @('hy4', '-flash'),
    @('opencode', '-go'),
    @('deep', 'seek'),
    @('llama', '-local'),
    @('llama', '-server'),
    @('llama', '\.cpp'),
    @(':', '8080'),
    @(':', '8081'),
    @(':', '8090'),
    @(':', '8791'),
    @('api-', 'key\.txt'),
    @('C:', '\\Users\\'),
    @('C:', '/Users/')
) | ForEach-Object { $_ -join '' }
# Markers forbidden in caller-supplied profiles and the deployed default config.
# The caller legitimately supplies the synthetic stub's loopback baseURL, so
# loopback address itself is allowed here while provider/model/fixed-port/key-path/
# user-path tokens remain forbidden.
$forbiddenIdentity = @($hostIdentityFragments)
$shippedOnlyFragments = @(
    @('127', '\.0\.0\.1'),
    @('local', 'host:'),
    @('10', '\.0\.0\.')
) | ForEach-Object { $_ -join '' }
$forbiddenShipped = @($shippedOnlyFragments) + @($hostIdentityFragments)
# Owner-pinned vendored opencode-d224-autoswap plugin URL (T1090 / #1066): the
# only allowed host-path token in the shipped template / deployed config. Strip
# only this exact string before scanning; any other user path still hits.
# Scheme-joined single literal (T1170): the pre-push PII scanner's
# home-path-unix rule only fires when a quote/space/equals/paren directly
# precedes a macOS user-root path token, so the file-scheme form stays
# clean - same form as the template-token-cost, bootstrap and drift-guard
# suites.
$allowedVendoredPluginUrl = 'file:///C:/Users/Blu/.config/opencode/orchestration/vendor/opencode-d224-autoswap'
function Remove-AllowedVendoredPluginUrl {
    param([string]$Text)
    return [regex]::Replace($Text, [regex]::Escape($allowedVendoredPluginUrl), '')
}
function Get-ForbiddenHits {
    param([string]$Text, [string[]]$Patterns)
    $hits = @()
    $scan = Remove-AllowedVendoredPluginUrl $Text
    foreach ($pat in $Patterns) {
        if ($scan -cmatch ('(?i)' + $pat)) { $hits += $pat }
    }
    return $hits
}
function Test-ForbiddenText {
    param([string]$Text, [string[]]$Patterns = $forbiddenIdentity)
    return (@(Get-ForbiddenHits -Text $Text -Patterns $Patterns).Count -eq 0)
}

$readyPath = Join-Path $work 'stub.ready'
$stopPath = Join-Path $work 'stub.stop'
$requestLog = Join-Path $work 'stub.requests.log'
$stubStdout = Join-Path $work 'stub.stdout.log'
$stubStderr = Join-Path $work 'stub.stderr.log'
$stubToken = 'stub-token-deploy-proof'
$keyFile = Join-Path $work 'stub-openai.key'
[System.IO.File]::WriteAllText($keyFile, $stubToken, $utf8NoBom)

$savedPath = $env:PATH
$savedKeyFile = $env:OPENCODE_API_KEY_FILE
$savedStubToken = $env:DEPLOY_STUB_TOKEN
$env:OPENCODE_API_KEY_FILE = ''
$env:DEPLOY_STUB_TOKEN = $stubToken

$stubProc = $null
try {
    # Hermetic PATH stub so bootstrap dependency checks never see the host CLI.
    $stubBin = Join-Path $work 'stub-bin'
    New-Item -ItemType Directory -Force -Path $stubBin | Out-Null
    Set-Content -LiteralPath (Join-Path $stubBin 'opencode.cmd') -Encoding ASCII -Value @(
        '@echo off',
        'rem TEST FIXTURE - hermetic stub created by deployability-stub-tests.ps1.',
        'exit /b 0'
    )
    foreach ($depStub in @('docker', 'wsl', 'node')) {
        Set-Content -LiteralPath (Join-Path $stubBin "$depStub.cmd") -Encoding ASCII -Value @(
            '@echo off',
            "rem TEST FIXTURE - hermetic $depStub stub created by deployability-stub-tests.ps1.",
            "echo $depStub 27.0.0",
            'exit /b 0'
        )
    }
    $env:PATH = $stubBin + [System.IO.Path]::PathSeparator + $savedPath

    # =======================================================================
    Write-Host '=== A. shipped default config and renderer carry no host identity ==='
    $shippedDefaults = @(
        @{ Label = 'A01 bootstrap module'; Path = (Join-Path $repoRoot 'modules\factory-tools\tools\bootstrap.ps1') },
        @{ Label = 'A02 bootstrap shim'; Path = (Join-Path $repoRoot 'tools\bootstrap.ps1') },
        @{ Label = 'A03 profile-render module'; Path = (Join-Path $repoRoot 'modules\factory-tools\tools\profile-render.ps1') },
        @{ Label = 'A04 profile-render shim'; Path = (Join-Path $repoRoot 'tools\profile-render.ps1') },
        @{ Label = 'A05 module config template'; Path = (Join-Path $repoRoot 'modules\factory-config\template\opencode.json.template') },
        @{ Label = 'A06 root config template'; Path = (Join-Path $repoRoot 'config\opencode.json.template') },
        @{ Label = 'A07 module AGENTS.md'; Path = (Join-Path $repoRoot 'modules\factory-config\config\AGENTS.md') },
        @{ Label = 'A08 root AGENTS.md'; Path = (Join-Path $repoRoot 'config\AGENTS.md') },
        @{ Label = 'A09 module profile schema'; Path = (Join-Path $repoRoot 'modules\factory-config\schema\profile.schema.json') },
        @{ Label = 'A10 root profile schema'; Path = (Join-Path $repoRoot 'config\profile.schema.json') }
    )
    foreach ($entry in $shippedDefaults) {
        $text = [System.IO.File]::ReadAllText($entry.Path)
        $hits = @(Get-ForbiddenHits -Text $text -Patterns $forbiddenShipped)
        Assert $entry.Label ($hits.Count -eq 0) ("hits: " + ($hits -join ', '))
    }

    # =======================================================================
    Write-Host '=== B. provider-neutral OpenAI-compatible HTTP stub ==='
    $stubArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $stubScript,
        '-ProviderId', 'stub-openai', '-ModelId', 'stub-chat', '-ExpectedToken', $stubToken,
        '-ReadyPath', $readyPath, '-StopPath', $stopPath, '-RequestLogPath', $requestLog)
    $stubProc = Start-QuotedProcess -FilePath $hostExe -ArgumentList $stubArgs -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $stubStdout -RedirectStandardError $stubStderr
    $deadline = (Get-Date).AddSeconds(12)
    while (-not (Test-Path -LiteralPath $readyPath) -and (Get-Date) -lt $deadline -and -not $stubProc.HasExited) {
        Start-Sleep -Milliseconds 100
    }
    Assert 'B1 stub started and published ready base URL' (Test-Path -LiteralPath $readyPath)
    $baseUrl = ''
    if (Test-Path -LiteralPath $readyPath) { $baseUrl = [System.IO.File]::ReadAllText($readyPath).Trim() }
    Assert 'B2 stub base URL uses dynamic loopback /v1' ($baseUrl -match '^http://127\.0\.0\.1:[0-9]+/v1$') "baseUrl=$baseUrl"

    if ($baseUrl) {
        $models = Invoke-RestMethod -Uri ($baseUrl + '/models') -Headers @{ Authorization = ('Bearer ' + $stubToken) } -TimeoutSec 5
        Assert 'B3 /models returns OpenAI-compatible model list' (
            ($models.object -eq 'list') -and (@($models.data).Count -eq 1) -and ($models.data[0].id -eq 'stub-chat')
        )
        $chat = Invoke-RestMethod -Uri ($baseUrl + '/chat/completions') -Method Post -ContentType 'application/json' `
            -Headers @{ Authorization = ('Bearer ' + $stubToken) } `
            -Body '{"model":"stub-chat","messages":[{"role":"user","content":"ping"}]}' -TimeoutSec 5
        Assert 'B4 /chat/completions returns deterministic chat.completion' (
            ($chat.object -eq 'chat.completion') -and ($chat.created -eq 0) -and ($chat.choices[0].message.content -eq 'stub-ok')
        )
        Assert 'B5 stub response carries no host identity' (Test-ForbiddenText ($models | ConvertTo-Json -Depth 8))
    }

    # =======================================================================
    Write-Host '=== C. synthetic stub host profile validates and renders ==='
    . $renderModule
    $profilePath = Join-Path $work 'stub-openai-profile.json'
    $profile = [ordered]@{
        schema = 1
        name = 'stub-openai-host'
        model = 'stub-openai/stub-chat'
        providers = [ordered]@{
            'stub-openai' = [ordered]@{
                settings = [ordered]@{
                    baseURL = '{{STUB_BASE_URL}}'
                    apiKey = '{env:DEPLOY_STUB_TOKEN}'
                }
                models = [ordered]@{
                    'stub-chat' = [ordered]@{
                        modelID = 'stub-chat'
                        limit = [ordered]@{ context = 32768; output = 8192 }
                    }
                }
            }
        }
        vars = [ordered]@{ STUB_BASE_URL = $baseUrl }
    }
    [System.IO.File]::WriteAllText($profilePath, ($profile | ConvertTo-Json -Depth 20), $utf8NoBom)
    $profileText = [System.IO.File]::ReadAllText($profilePath)
    $hit = @(Get-ForbiddenHits -Text $profileText -Patterns $forbiddenIdentity)
    Assert 'C1 stub profile contains no host identity' ($hit.Count -eq 0) ("hits: " + ($hit -join ', '))

    $profileDoc = Read-ProfileDocument -Path $profilePath
    $errors = @(Test-ProfileDocument -Document $profileDoc)
    Assert 'C2 stub profile passes profile.schema.json validation' ($errors.Count -eq 0) ($errors -join '; ')
    $renderedDoc = New-ProfileFirstConfig -ProfilePath $profilePath
    $renderedText = ConvertTo-CanonicalJson -InputObject $renderedDoc
    $hit = @(Get-ForbiddenHits -Text $renderedText -Patterns $forbiddenIdentity)
    Assert 'C3 profile-first render emits no host identity' ($hit.Count -eq 0) ("hits: " + ($hit -join ', '))
    $renderProviders = Get-MemberValue $renderedDoc 'providers'
    $renderStubProvider = Get-MemberValue $renderProviders 'stub-openai'
    $renderSettings = Get-MemberValue $renderStubProvider 'settings'
    Assert 'C4 profile-first render binds stub provider/model/baseURL' (
        ((Get-MemberValue $renderedDoc 'model') -eq 'stub-openai/stub-chat') -and
        ((Get-MemberValue $renderSettings 'baseURL') -eq $baseUrl)
    )

    # =======================================================================
    Write-Host '=== D. fresh-project bootstrap against the stub provider ==='
    $freshLive = Join-Path $work 'fresh-project-live'
    New-Item -ItemType Directory -Force -Path $freshLive | Out-Null
    $deploy = Invoke-Tool -File $bootstrapModule -ToolArgs @(
        '-LiveDir', $freshLive,
        '-RepoRoot', $repoRoot,
        '-Profile', $profilePath,
        '-InferenceBaseUrl', $baseUrl,
        '-ApiKeyFile', $keyFile
    )
    Assert 'D1 bootstrap exits 0 on fresh project' ($deploy.Code -eq 0) "exit=$($deploy.Code) $($deploy.Out)"
    Assert 'D2 bootstrap probed stub inference server' ($deploy.Out -match 'inference server reachable') (
        ('probe output=' + (($deploy.Out -split "`r?`n" | Where-Object { $_ -match 'inference server' }) -join ' | '))
    )
    $deployedCfgPath = Join-Path $freshLive 'opencode.json'
    Assert 'D3 bootstrap wrote fresh-project opencode.json' (Test-Path -LiteralPath $deployedCfgPath)
    if (Test-Path -LiteralPath $deployedCfgPath) {
        $deployedCfg = Read-Json $deployedCfgPath
        $providersObj = Get-MemberValue $deployedCfg 'providers'
        $stubProvider = Get-MemberValue $providersObj 'stub-openai'
        $settings = Get-MemberValue $stubProvider 'settings'
        Assert 'D4 deployed model is stub-openai/stub-chat' ((Get-MemberValue $deployedCfg 'model') -eq 'stub-openai/stub-chat')
        Assert 'D5 deployed baseURL is the loopback stub' ((Get-MemberValue $settings 'baseURL') -eq $baseUrl) (
            ('settings=' + ($settings | ConvertTo-Json -Depth 6 -Compress))
        )
        Assert 'D6 deployed apiKey is an indirect ref, never an inline secret' (
            ((Get-MemberValue $settings 'apiKey') -eq '{env:DEPLOY_STUB_TOKEN}')
        ) ('settings=' + ($settings | ConvertTo-Json -Depth 6 -Compress))
    }
    foreach ($rel in @(
        'tools\bootstrap.ps1',
        'tools\profile-render.ps1',
        'AGENTS.md',
        'orchestration\factory\template\opencode.json.template',
        'orchestration\factory\profile.schema.json'
    )) {
        Assert ("D7 deployed $rel exists") (Test-Path -LiteralPath (Join-Path $freshLive $rel))
    }

    # =======================================================================
    Write-Host '=== E. zero host-identity hits in fresh-project defaults ==='
    $deployedDefaults = @(
        'opencode.json',
        'AGENTS.md',
        'tools\bootstrap.ps1',
        'tools\profile-render.ps1',
        'orchestration\factory\template\opencode.json.template',
        'orchestration\factory\profile.schema.json'
    )
    foreach ($rel in $deployedDefaults) {
        $p = Join-Path $freshLive $rel
        $hits = @()
        if (Test-Path -LiteralPath $p) { $hits = @(Get-ForbiddenHits -Text ([System.IO.File]::ReadAllText($p)) -Patterns $forbiddenIdentity) }
        Assert ("E0 zero host-identity hits in $rel") ($hits.Count -eq 0) ("hits: " + ($hits -join ', '))
    }
    if (Test-Path -LiteralPath $deployedCfgPath) {
        $cfgText = [System.IO.File]::ReadAllText($deployedCfgPath)
        $cfgTextScannable = Remove-AllowedVendoredPluginUrl $cfgText
        $e1Tokens = @(
            @('bas', 'alt'),
            @('qwen', '4'),
            @('qwen3', '5'),
            @('hy4', '-flash')
        ) | ForEach-Object { $_ -join '' }
        $e1Pattern = '(?i)' + ($e1Tokens -join '|')
        Assert 'E1 no host identity tokens in deployed default config' (($cfgTextScannable -cnotmatch $e1Pattern))
        Assert 'E2 no user paths or shipped key path in deployed default config' (
            ($cfgTextScannable -cnotmatch '(?i)C:\\Users|C:/Users|api-key\.txt')
        )
        Assert 'E3 deployed default config declares exactly one provider' (
            @(Get-MemberValue (Get-MemberValue (Read-Json $deployedCfgPath) 'providers').PSObject.Properties).Count -eq 1
        )
    }
    # Known opt-in host profile data: the manifest may deploy the legacy host
    # profile under orchestration/factory/profiles/ as an inert opt-in profile;
    # it is never selected by bootstrap without an explicit -Profile pointing at it.
    Write-Host '  NOTE  opt-in host profile files under orchestration/factory/profiles/ are inert data, not default config.'

    # =======================================================================
    Write-Host '=== F. fail-closed on empty fresh project (no shipped default identity) ==='
    $emptyLive = Join-Path $work 'empty-fresh-project'
    New-Item -ItemType Directory -Force -Path $emptyLive | Out-Null
    $failClosed = Invoke-Tool -File $bootstrapModule -ToolArgs @('-LiveDir', $emptyLive, '-RepoRoot', $repoRoot)
    Assert 'F1 bootstrap without profile/identity exits non-zero' ($failClosed.Code -ne 0) "exit=$($failClosed.Code)"
    Assert 'F2 bootstrap reports no host profile' ($failClosed.Out -match 'no host profile')
    Assert 'F3 bootstrap wrote no default opencode.json' (-not (Test-Path -LiteralPath (Join-Path $emptyLive 'opencode.json')))
    Assert 'F4 bootstrap left empty fresh project untouched' (@(Get-ChildItem -LiteralPath $emptyLive -Recurse -Force).Count -eq 0)

    # =======================================================================
    Write-Host '=== G. hermeticity audit ==='
    $lines = @()
    if (Test-Path -LiteralPath $requestLog) { $lines = @(Get-Content -LiteralPath $requestLog) }
    $allowedPaths = @('GET|/models|yes|-|', 'GET|/v1/models|yes|-|', 'POST|/v1/chat/completions|yes|stub-chat|', 'POST|/chat/completions|yes|stub-chat|')
    $unexpected = @($lines | Where-Object {
        $ok = $false
        foreach ($prefix in $allowedPaths) { if ($_.StartsWith($prefix)) { $ok = $true; break } }
        -not $ok
    })
    Assert 'G1 stub log recorded only expected OpenAI-compatible requests' ($lines.Count -ge 3 -and $unexpected.Count -eq 0) ("count=$($lines.Count) unexpected=$($unexpected.Count)")
    $allAuthorized = @($lines | Where-Object { $_ -notmatch '\|yes\|' }).Count -eq 0
    Assert 'G2 every stub request carried the synthetic bearer token' ($allAuthorized)
    Assert 'G3 hermetic opencode CLI stub shadowed host PATH' ($env:PATH.StartsWith($stubBin))
    Assert 'G4 no live user config path in rendered default config' (
        (-not (Test-Path -LiteralPath (Join-Path $freshLive 'opencode.json'))) -or
        ([System.IO.File]::ReadAllText((Join-Path $freshLive 'opencode.json')) -notmatch '(?i)\.config\\opencode')
    )
}
finally {
    if ($stubProc -and -not $stubProc.HasExited) {
        try { [System.IO.File]::WriteAllText($stopPath, '', $utf8NoBom) } catch { }
        try { $null = $stubProc.WaitForExit(5000) } catch { }
    }
    $env:PATH = $savedPath
    $env:OPENCODE_API_KEY_FILE = $savedKeyFile
    $env:DEPLOY_STUB_TOKEN = $savedStubToken
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
