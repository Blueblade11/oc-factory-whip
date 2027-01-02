<#
.SYNOPSIS
    Hermetic tests for provider-neutral bootstrap and profile-first rendering
    (T340/#417 FU-02, #424).

.DESCRIPTION
    Exercises the shipped bootstrap.ps1 and profile-render.ps1 module sources and
    their root-path compatibility shims against TEMPORARY directories and fixture
    profiles only. The live user config (C:\Users\<user>\.config\opencode) is never
    read or written; no real inference server, provider or API key is used.

    Coverage:
      A  shipped defaults contain no host identity (provider/model/endpoint/port/
         key path/user path)
      B  profile-render.ps1 is profile-first and fails closed without a profile
      C  bootstrap.ps1 fails closed without a profile or any sanctioned identity
      D  bootstrap.ps1 with a fixture host profile renders profile identity
      E  bootstrap.ps1 with explicit caller params emits neutral config
      F  bootstrap.ps1 leaves an existing live config's inference unmanaged

    Run with either edition:
      pwsh tests/bootstrap/bootstrap-neutral-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tests/bootstrap/bootstrap-neutral-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$moduleTools = Join-Path (Join-Path $repoRoot 'modules') 'factory-tools'
$bootstrapModule = Join-Path (Join-Path $moduleTools 'tools') 'bootstrap.ps1'
$renderModule = Join-Path (Join-Path $moduleTools 'tools') 'profile-render.ps1'
$bootstrapShim = Join-Path (Join-Path $repoRoot 'tools') 'bootstrap.ps1'
$renderShim = Join-Path (Join-Path $repoRoot 'tools') 'profile-render.ps1'

$hostExe = (Get-Process -Id $PID).Path
$utf8 = New-Object System.Text.UTF8Encoding($false)
$work = Join-Path $env:TEMP ('bootstrap-neutral-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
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
    $p = $Obj.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

# Host-identity markers forbidden in shipped defaults and emitted neutral configs.
# Assembled from fragments so this suite source stays identity-free (T360 / #441).
$forbidden = @(
    (@('bas', 'alt') -join ''),
    (@('qwen', '4') -join ''),
    (@('qwen3', '5') -join ''),
    (@('hy4', '-flash') -join ''),
    (@('opencode', '-go') -join ''),
    '127\.0\.0\.1',
    (@('local', 'host:') -join ''),
    (@('api-', 'key\.txt') -join ''),
    (@('C:', '\\Users\\') -join ''),
    (@('C:', '/Users/') -join ''),
    '\{\{INFERENCE_BASE_URL\}\}',
    '\{\{API_KEY_FILE\}\}'
)
# Owner-pinned vendored opencode-d224-autoswap plugin URL (T1090 / #1066): the
# only allowed host-path token in the shipped template. Strip only this exact
# string before scanning; any other C:/Users/ path still fails.
$allowedVendoredPluginUrl = 'file:///C:/Users/Blu/.config/opencode/orchestration/vendor/opencode-d224-autoswap'
function Remove-AllowedVendoredPluginUrl {
    param([string]$Text)
    return [regex]::Replace($Text, [regex]::Escape($allowedVendoredPluginUrl), '')
}
function Test-ForbiddenText {
    param([string]$Text)
    $scan = Remove-AllowedVendoredPluginUrl $Text
    foreach ($pat in $forbidden) {
        if ($scan -match $pat) { return $pat }
    }
    return ''
}

# Fixture profile: synthetic provider/model/endpoint, no real host identity.
$fixtureProfilePath = Join-Path $work 'fixture-host-profile.json'
$fixture = [ordered]@{
    schema = 1
    name = 'fixture-host'
    model = 'stub-host/stub-chat'
    providers = [ordered]@{
        'stub-host' = [ordered]@{
            settings = [ordered]@{
                baseURL = '{{STUB_BASE_URL}}'
                apiKey = '{env:STUB_API_KEY}'
            }
            models = [ordered]@{
                'stub-chat' = [ordered]@{
                    modelID = 'stub-chat'
                    limit = [ordered]@{ context = 32768; output = 8192 }
                }
            }
        }
    }
    vars = [ordered]@{ STUB_BASE_URL = 'https://inference.example.invalid/v1' }
}
[System.IO.File]::WriteAllText($fixtureProfilePath, ($fixture | ConvertTo-Json -Depth 20), $utf8)

# Hermetic PATH stub so bootstrap dependency checks never see the host CLI.
$stubBin = Join-Path $work 'stub-bin'
New-Item -ItemType Directory -Force -Path $stubBin | Out-Null
Set-Content -LiteralPath (Join-Path $stubBin 'opencode.cmd') -Encoding ASCII -Value @(
    '@echo off',
    'rem TEST FIXTURE - hermetic stub created by bootstrap-neutral-tests.ps1.',
    'exit /b 0'
)
foreach ($stubName in @('docker', 'wsl', 'node')) {
    Set-Content -LiteralPath (Join-Path $stubBin "$stubName.cmd") -Encoding ASCII -Value @(
        '@echo off',
        "rem TEST FIXTURE - hermetic $stubName stub created by bootstrap-neutral-tests.ps1.",
        "echo $stubName 27.0.0",
        'exit /b 0'
    )
}
$savedPath = $env:PATH
$savedKeyFile = $env:OPENCODE_API_KEY_FILE
$env:PATH = $stubBin + [System.IO.Path]::PathSeparator + $savedPath
$env:OPENCODE_API_KEY_FILE = ''

try {
    # =======================================================================
    Write-Host '=== A. shipped defaults carry no host identity ==='
    foreach ($entry in @(
        @{ Label = 'A1 bootstrap module source'; Path = $bootstrapModule },
        @{ Label = 'A2 profile-render module source'; Path = $renderModule },
        @{ Label = 'A3 bootstrap compatibility shim'; Path = $bootstrapShim },
        @{ Label = 'A4 profile-render compatibility shim'; Path = $renderShim }
    )) {
        $text = Get-Content -LiteralPath $entry.Path -Raw
        $hit = Test-ForbiddenText $text
        Assert $entry.Label ($hit -eq '') ("forbidden token: $hit")
    }

    # =======================================================================
    Write-Host '=== B. profile-render is profile-first ==='
    . $renderModule
    $noProfileThrew = $false
    $noProfileMsg = ''
    try { New-ProfileFirstConfig | Out-Null }
    catch { $noProfileThrew = $true; $noProfileMsg = $_.Exception.Message }
    Assert 'B1 New-ProfileFirstConfig fails closed without profile' ($noProfileThrew -and ($noProfileMsg -match 'no host profile')) $noProfileMsg

    $missingThrew = $false
    $missingMsg = ''
    try { New-ProfileFirstConfig -ProfilePath (Join-Path $work 'missing-profile.json') | Out-Null }
    catch { $missingThrew = $true; $missingMsg = $_.Exception.Message }
    Assert 'B2 New-ProfileFirstConfig fails closed on missing profile' ($missingThrew -and ($missingMsg -match 'no host profile')) $missingMsg

    $noProfileRun = Invoke-Tool -File $renderModule
    Assert 'B3 profile-render script without profile exits non-zero' ($noProfileRun.Code -ne 0) "exit=$($noProfileRun.Code)"
    Assert 'B4 profile-render script reports no host profile' ($noProfileRun.Out -match 'no host profile') $noProfileRun.Out

    $baseDocPath = Join-Path $work 'base-existing.json'
    [System.IO.File]::WriteAllText($baseDocPath, '{"model":"keep/me","x-custom":true}', $utf8)
    $renderOut = Join-Path $work 'rendered.json'
    $fixtureRun = Invoke-Tool -File $renderModule -ToolArgs @('-RenderProfile', $fixtureProfilePath, '-RenderBaseConfigPath', $baseDocPath, '-RenderOutPath', $renderOut)
    Assert 'B5 profile-render script with fixture profile exits 0' ($fixtureRun.Code -eq 0) "exit=$($fixtureRun.Code) $($fixtureRun.Out)"
    Assert 'B6 profile-render wrote rendered config' (Test-Path -LiteralPath $renderOut)
    if (Test-Path -LiteralPath $renderOut) {
        $rendered = Read-Json $renderOut
        Assert 'B7 fixture model rendered' ((Get-MemberValue $rendered 'model') -eq 'stub-host/stub-chat')
        $baseURL = Get-MemberValue (Get-MemberValue (Get-MemberValue (Get-MemberValue $rendered 'providers') 'stub-host') 'settings') 'baseURL'
        Assert 'B8 fixture profile var resolved' ($baseURL -eq 'https://inference.example.invalid/v1') "baseURL=$baseURL"
        Assert 'B9 existing unknown key preserved on merge' ((Get-MemberValue $rendered 'x-custom') -eq $true)
    }

    $neutralCfg = Convert-TemplateToConfig -TemplatePath (Join-Path (Join-Path $repoRoot 'config') 'opencode.json.template') -Warn { param($m) }
    $neutralText = ConvertTo-CanonicalJson -InputObject $neutralCfg
    $hit = Test-ForbiddenText $neutralText
    Assert 'B10 default template render emits no forbidden tokens' ($hit -eq '') "token=$hit"
    Assert 'B11 default template render has no providers/model/mcp' (
        (-not (Get-MemberValue $neutralCfg 'providers')) -and
        (-not (Get-MemberValue $neutralCfg 'model')) -and
        (-not (Get-MemberValue $neutralCfg 'mcp'))
    )

    # =======================================================================
    Write-Host '=== C. bootstrap fails closed with no profile / no identity ==='
    $liveNoProfile = Join-Path $work 'live-no-profile'
    New-Item -ItemType Directory -Force -Path $liveNoProfile | Out-Null
    $noProfRun = Invoke-Tool -File $bootstrapModule -ToolArgs @('-LiveDir', $liveNoProfile)
    Assert 'C1 bootstrap without profile exits non-zero' ($noProfRun.Code -ne 0) "exit=$($noProfRun.Code)"
    Assert 'C2 bootstrap reports no host profile' ($noProfRun.Out -match 'no host profile') $noProfRun.Out
    Assert 'C3 bootstrap wrote no opencode.json' (-not (Test-Path -LiteralPath (Join-Path $liveNoProfile 'opencode.json')))
    Assert 'C4 bootstrap left temp LiveDir untouched' (@(Get-ChildItem -LiteralPath $liveNoProfile -Recurse -Force).Count -eq 0)

    # =======================================================================
    Write-Host '=== D. bootstrap with fixture profile renders profile identity ==='
    $liveProfile = Join-Path $work 'live-profile'
    New-Item -ItemType Directory -Force -Path $liveProfile | Out-Null
    $profRun = Invoke-Tool -File $bootstrapModule -ToolArgs @('-LiveDir', $liveProfile, '-Profile', $fixtureProfilePath)
    Assert 'D1 bootstrap with fixture profile exits 0' ($profRun.Code -eq 0) "exit=$($profRun.Code) $($profRun.Out)"
    $profCfgPath = Join-Path $liveProfile 'opencode.json'
    Assert 'D2 bootstrap wrote rendered opencode.json' (Test-Path -LiteralPath $profCfgPath)
    if (Test-Path -LiteralPath $profCfgPath) {
        $profCfg = Read-Json $profCfgPath
        Assert 'D3 profile model applied' ((Get-MemberValue $profCfg 'model') -eq 'stub-host/stub-chat')
        $profBaseUrl = Get-MemberValue (Get-MemberValue (Get-MemberValue (Get-MemberValue $profCfg 'providers') 'stub-host') 'settings') 'baseURL'
        Assert 'D4 profile baseURL applied' ($profBaseUrl -eq 'https://inference.example.invalid/v1') "baseURL=$profBaseUrl"
    }
    foreach ($deployed in @('tools/bootstrap.ps1', 'tools/profile-render.ps1')) {
        $deployedPath = Join-Path $liveProfile $deployed
        $hit = ''
        if (Test-Path -LiteralPath $deployedPath) { $hit = Test-ForbiddenText (Get-Content -LiteralPath $deployedPath -Raw) }
        Assert "D5 deployed $deployed has no forbidden tokens" ($hit -eq '') "token=$hit"
    }

    # Also verify the root shim forwards the fixture-profile flow.
    $liveShim = Join-Path $work 'live-shim'
    New-Item -ItemType Directory -Force -Path $liveShim | Out-Null
    $shimRun = Invoke-Tool -File $bootstrapShim -ToolArgs @('-LiveDir', $liveShim, '-Profile', $fixtureProfilePath)
    Assert 'D6 bootstrap shim exits 0 with fixture profile' ($shimRun.Code -eq 0) "exit=$($shimRun.Code) $($shimRun.Out)"
    Assert 'D7 bootstrap shim rendered fixture model' (
        (Test-Path -LiteralPath (Join-Path $liveShim 'opencode.json')) -and
        ((Get-MemberValue (Read-Json (Join-Path $liveShim 'opencode.json')) 'model') -eq 'stub-host/stub-chat')
    )

    # =======================================================================
    Write-Host '=== E. bootstrap with explicit caller params emits neutral config ==='
    $liveExplicit = Join-Path $work 'live-explicit'
    New-Item -ItemType Directory -Force -Path $liveExplicit | Out-Null
    $explicitRun = Invoke-Tool -File $bootstrapModule -ToolArgs @('-LiveDir', $liveExplicit, '-ApiKeyFile', 'fake-key.txt')
    Assert 'E1 bootstrap with explicit params exits 0' ($explicitRun.Code -eq 0) "exit=$($explicitRun.Code) $($explicitRun.Out)"
    $explicitCfgPath = Join-Path $liveExplicit 'opencode.json'
    Assert 'E2 bootstrap wrote neutral opencode.json' (Test-Path -LiteralPath $explicitCfgPath)
    if (Test-Path -LiteralPath $explicitCfgPath) {
        $explicitText = Get-Content -LiteralPath $explicitCfgPath -Raw
        $hit = Test-ForbiddenText $explicitText
        Assert 'E3 emitted config has no forbidden tokens' ($hit -eq '') "token=$hit"
        $explicitCfg = Read-Json $explicitCfgPath
        Assert 'E4 emitted config has no providers/model/mcp' (
            (-not (Get-MemberValue $explicitCfg 'providers')) -and
            (-not (Get-MemberValue $explicitCfg 'model')) -and
            (-not (Get-MemberValue $explicitCfg 'mcp'))
        )
    }

    # =======================================================================
    Write-Host '=== F. existing live config inference stays unmanaged ==='
    $liveExisting = Join-Path $work 'live-existing'
    New-Item -ItemType Directory -Force -Path $liveExisting | Out-Null
    $existingText = '{"model":"live-host/live-chat","providers":{"live-host":{"settings":{"baseURL":"https://live.example.invalid/v1"}}}}'
    [System.IO.File]::WriteAllText((Join-Path $liveExisting 'opencode.json'), $existingText, $utf8)
    $existingRun = Invoke-Tool -File $bootstrapModule -ToolArgs @('-LiveDir', $liveExisting)
    Assert 'F1 bootstrap with live identity exits 0' ($existingRun.Code -eq 0) "exit=$($existingRun.Code) $($existingRun.Out)"
    Assert 'F2 existing live opencode.json preserved' ((Get-Content -LiteralPath (Join-Path $liveExisting 'opencode.json') -Raw) -eq $existingText)
    Assert 'F3 unmanaged message reported' ($existingRun.Out -match 'unmanaged')

    # =======================================================================
    Write-Host '=== G. Docker Desktop + WSL2 required, Node.js optional ==='
    function New-RestrictedBin {
        # Fresh stub-bin dir containing only the named dependency stubs.
        param([string]$Name, [string[]]$Stubs)
        $dir = Join-Path $work $Name
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        foreach ($s in $Stubs) {
            Set-Content -LiteralPath (Join-Path $dir "$s.cmd") -Encoding ASCII -Value @(
                '@echo off',
                "rem TEST FIXTURE - restricted $s stub.",
                'exit /b 0'
            )
        }
        return $dir
    }
    function Invoke-Restricted {
        param([string]$Dir, [string]$File, [string[]]$ToolArgs = @())
        $saved = $env:PATH
        $env:PATH = $Dir
        try { return (Invoke-Tool -File $File -ToolArgs $ToolArgs) }
        finally { $env:PATH = $saved }
    }
    $baseStubs = @('git', 'pwsh', 'opencode', 'docker', 'wsl', 'node')
    $liveG = Join-Path $work 'live-g'
    New-Item -ItemType Directory -Force -Path $liveG | Out-Null

    $noDocker = New-RestrictedBin 'no-docker' ($baseStubs | Where-Object { $_ -ne 'docker' })
    $noDockerRun = Invoke-Restricted -Dir $noDocker -File $bootstrapModule -ToolArgs @('-DryRun', '-LiveDir', $liveG, '-ApiKeyFile', 'fake-key.txt')
    Assert 'G1 missing docker FAILs the dependency check (non-zero)' ($noDockerRun.Code -ne 0) "exit=$($noDockerRun.Code)"
    Assert 'G2 missing docker message names Docker Desktop + WSL2 with install link' ($noDockerRun.Out -match 'docker.*not found on PATH' -and $noDockerRun.Out -match 'docs\.docker\.com/desktop/install') $noDockerRun.Out
    Assert 'G3 missing docker aborts before any file changes' ($noDockerRun.Out -match 'dependency check failed; aborting') $noDockerRun.Out

    $noWsl = New-RestrictedBin 'no-wsl' ($baseStubs | Where-Object { $_ -ne 'wsl' })
    $noWslRun = Invoke-Restricted -Dir $noWsl -File $bootstrapModule -ToolArgs @('-DryRun', '-LiveDir', $liveG, '-ApiKeyFile', 'fake-key.txt')
    Assert 'G4 missing wsl FAILs the dependency check (non-zero)' ($noWslRun.Code -ne 0) "exit=$($noWslRun.Code)"
    Assert 'G5 missing wsl message names WSL2 with install command' ($noWslRun.Out -match 'wsl.*not found on PATH' -and $noWslRun.Out -match 'wsl --install') $noWslRun.Out

    $noNode = New-RestrictedBin 'no-node' ($baseStubs | Where-Object { $_ -ne 'node' })
    $noNodeRun = Invoke-Restricted -Dir $noNode -File $bootstrapModule -ToolArgs @('-DryRun', '-LiveDir', $liveG, '-ApiKeyFile', 'fake-key.txt')
    Assert 'G6 missing node is WARN-only (bootstrap exits 0)' ($noNodeRun.Code -eq 0) "exit=$($noNodeRun.Code) $($noNodeRun.Out)"
    Assert 'G7 missing node reported as optional WARN' ($noNodeRun.Out -match '\[WARN\].*node .*optional') $noNodeRun.Out

    $allStubs = New-RestrictedBin 'all-stubs' $baseStubs
    $allRun = Invoke-Restricted -Dir $allStubs -File $bootstrapModule -ToolArgs @('-DryRun', '-LiveDir', $liveG, '-ApiKeyFile', 'fake-key.txt')
    Assert 'G8 docker + wsl present: bootstrap exits 0' ($allRun.Code -eq 0) "exit=$($allRun.Code) $($allRun.Out)"
    Assert 'G9 docker and wsl reported as dep OK' (($allRun.Out -match 'dep OK: docker') -and ($allRun.Out -match 'dep OK: wsl')) $allRun.Out
}
finally {
    $env:PATH = $savedPath
    $env:OPENCODE_API_KEY_FILE = $savedKeyFile
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
}

Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
