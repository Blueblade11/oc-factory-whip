# factory-modules-tests.ps1 - dot-source collision + CLI contract tests for
# factory-modules.ps1 (T1165 / issue #1307).
#
# Covers:
# - Dot-sourcing the module copy (directly and via the root compatibility shim)
#   does NOT clobber caller variables that collide case-insensitively with the
#   CLI parameter names ($json, $command, $modulesRoot, $refreshManifest,
#   $checkConvention). A top-level param() block in a dot-sourced script would
#   overwrite them in the caller's scope (the T1165 bug); the fix binds CLI
#   arguments inside a function instead.
# - Caller variable VALUES and TYPES survive (string / hashtable / int / array,
#   never SwitchParameter).
# - Dot-sourcing inside a function scope preserves the function's locals.
# - Exported functions still work after dot-source (Get-FactoryFileSha256,
#   Invoke-FactoryModuleVerify on a synthetic module tree).
# - CLI contract preserved on direct invocation: list / verify /
#   refresh-manifest / check-convention bind -ModulesRoot, -Json,
#   -RefreshManifest, -CheckConvention; unknown command exits 2.
#
# Hermetic: all fixtures are built in TEMP; the repo-tree verify check is
# read-only (same pattern as manifest-digest-tests.ps1 section H).
#
# Run with either edition (module path or root shim path):
#   pwsh modules/factory-tools/tools/factory-modules-tests.ps1
#   pwsh tools/factory-modules-tests.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\factory-modules-tests.ps1
#
# Exit code 0 = all pass, 1 = at least one failure.

[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# This file lives at modules/factory-tools/tools/, so the repo root is three
# levels up. $PSScriptRoot is the script's own directory even when the file is
# invoked through the root compatibility shim.
$repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
$moduleTool = Join-Path $PSScriptRoot 'factory-modules.ps1'
$shimTool = Join-Path $repoRoot 'tools\factory-modules.ps1'
if (-not (Test-Path -LiteralPath $moduleTool)) { throw "factory-modules.ps1 not found: $moduleTool" }
if (-not (Test-Path -LiteralPath $shimTool)) { throw "factory-modules.ps1 shim not found: $shimTool" }

# ---------------------------------------------------------------------------
# T1165 collision sentinels: caller variables whose names collide
# case-insensitively with the factory-modules CLI parameter names. They are
# set BEFORE the dot-source below; a top-level param() block in the
# dot-sourced script would overwrite them (the bug fixed in T1165 / #1307).
# ---------------------------------------------------------------------------
$json = 'CALLER-JSON-SENTINEL'
$command = 'CALLER-COMMAND-SENTINEL'
$modulesRoot = 'CALLER-MODULESROOT-SENTINEL'
$refreshManifest = 'CALLER-REFRESH-SENTINEL'
$checkConvention = 'CALLER-CHECKCONVENTION-SENTINEL'

. $moduleTool   # dot-source the module copy into THIS (caller) scope

$script:Pass = 0
$script:Fail = 0
$script:Failures = @()
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else {
        $script:Fail++; $script:Failures += $Name
        Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red
    }
}

function New-CrlfFile {
    param([string]$Path, [string]$Content)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    # Write with explicit CRLF bytes.
    $normalized = $Content.Replace("`r`n", "`n").Replace("`n", "`r`n")
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $normalized, $utf8NoBom)
}

function New-ManifestJson {
    param([string]$Path, [object]$Manifest)
    $parent = Split-Path -Parent $Path
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    $jsonText = ($Manifest | ConvertTo-Json -Depth 10) + "`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $jsonText, $utf8NoBom)
}

$work = Join-Path $env:TEMP ('factory-modules-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))

try {
    # ========================================================================
    Write-Host 'A. Dot-source preserves caller variables (module copy, direct)'
    $switchType = [System.Management.Automation.SwitchParameter]
    Assert 'A1 $json value preserved' ($json -eq 'CALLER-JSON-SENTINEL') "got '$json'"
    Assert 'A2 $json type preserved (not SwitchParameter)' (($json -is [string]) -and ($json -isnot $switchType)) ($json.GetType().Name)
    Assert 'A3 $command value preserved' ($command -eq 'CALLER-COMMAND-SENTINEL') "got '$command'"
    Assert 'A4 $command type preserved (not SwitchParameter)' (($command -is [string]) -and ($command -isnot $switchType)) ($command.GetType().Name)
    Assert 'A5 $modulesRoot value preserved' ($modulesRoot -eq 'CALLER-MODULESROOT-SENTINEL') "got '$modulesRoot'"
    Assert 'A6 $refreshManifest value preserved' ($refreshManifest -eq 'CALLER-REFRESH-SENTINEL') "got '$refreshManifest'"
    Assert 'A7 $checkConvention value preserved' ($checkConvention -eq 'CALLER-CHECKCONVENTION-SENTINEL') "got '$checkConvention'"
    Assert 'A8 exported functions available after dot-source' ((Get-Command -Name Invoke-FactoryModuleVerify -ErrorAction SilentlyContinue) -ne $null)
    Assert 'A9 Get-FactoryFileSha256 exported after dot-source' ((Get-Command -Name Get-FactoryFileSha256 -ErrorAction SilentlyContinue) -ne $null)

    # ========================================================================
    Write-Host 'B. Re-dot-source with non-string caller types'
    $json = @{ payload = 'HASHTABLE' }
    $command = 42
    $modulesRoot = @('alpha', 'beta')
    . $moduleTool
    Assert 'B1 hashtable $json preserved' (($json -is [hashtable]) -and ($json.payload -eq 'HASHTABLE')) ($json.GetType().Name)
    Assert 'B2 int $command preserved' (($command -is [int]) -and ($command -eq 42)) ($command.GetType().Name)
    Assert 'B3 array $modulesRoot preserved' ((@($modulesRoot).Count -eq 2) -and ($modulesRoot[0] -eq 'alpha')) "count=$(@($modulesRoot).Count)"

    # ========================================================================
    Write-Host 'C. Dot-source inside a function scope preserves function locals'
    $probe = $null
    function Invoke-CollisionProbe {
        param([string]$ToolPath)
        $json = 'FUNC-LOCAL-JSON'
        $command = 'FUNC-LOCAL-COMMAND'
        . $ToolPath
        return [pscustomobject]@{ Json = $json; Command = $command }
    }
    $probe = Invoke-CollisionProbe -ToolPath $moduleTool
    Assert 'C1 function-local $json preserved' ($probe.Json -eq 'FUNC-LOCAL-JSON') "got '$($probe.Json)'"
    Assert 'C2 function-local $command preserved' ($probe.Command -eq 'FUNC-LOCAL-COMMAND') "got '$($probe.Command)'"
    Assert 'C3 caller $json untouched by in-function dot-source' ($json -is [hashtable]) ($json.GetType().Name)

    # ========================================================================
    Write-Host 'D. Dot-source via root compatibility shim preserves caller variables'
    $json = 'SHIM-CALLER-JSON'
    $command = 'SHIM-CALLER-COMMAND'
    . $shimTool
    Assert 'D1 shim dot-source preserves $json' ($json -eq 'SHIM-CALLER-JSON') "got '$json'"
    Assert 'D2 shim dot-source preserves $command' ($command -eq 'SHIM-CALLER-COMMAND') "got '$command'"
    $json = 'SHIM-ARGS-JSON'
    $command = 'SHIM-ARGS-COMMAND'
    . $shimTool 'verify'   # dot-source WITH an argument: must not bind into caller scope
    Assert 'D3 shim dot-source with args preserves $json' ($json -eq 'SHIM-ARGS-JSON') "got '$json'"
    Assert 'D4 shim dot-source with args preserves $command' ($command -eq 'SHIM-ARGS-COMMAND') "got '$command'"
    Assert 'D5 exports available after shim dot-source' ((Get-Command -Name Invoke-FactoryModuleVerify -ErrorAction SilentlyContinue) -ne $null)

    # ========================================================================
    Write-Host 'E. Exported functions work after dot-source (synthetic module tree)'
    New-Item -ItemType Directory -Force -Path $work | Out-Null
    $modRoot = Join-Path $work 'mods-e'
    $modDir = Join-Path $modRoot 'factory-testmod'
    New-Item -ItemType Directory -Force -Path (Join-Path $modDir 'tools') | Out-Null
    New-CrlfFile -Path (Join-Path $modDir 'tools\a.ps1') -Content "Write-Host 'hello'`n"
    $canonA = Get-FactoryFileSha256 -Path (Join-Path $modDir 'tools\a.ps1')
    New-ManifestJson -Path (Join-Path $modDir 'manifest.json') -Manifest ([ordered]@{
        name = 'factory-testmod'; version = '1.0.0'; schema = 1; kind = 'tools'
        install = [ordered]@{ target = 'either' }; requires = @()
        files = @([ordered]@{ src = 'tools/a.ps1'; dest = 'tools/a.ps1'; sha256 = $canonA })
    })
    $ver = Invoke-FactoryModuleVerify -ModulesRoot $modRoot -ExpectedModules @('factory-testmod')
    Assert 'E1 verify OK on synthetic tree after dot-source' ($ver.Ok) ((@($ver.Errors) -join '; '))
    $shaTmp = Join-Path $work 'e-sample.txt'
    New-CrlfFile -Path $shaTmp -Content "x`ny`n"
    $sha = Get-FactoryFileSha256 -Path $shaTmp
    Assert 'E2 Get-FactoryFileSha256 works after dot-source' ($sha -match '^[0-9A-F]{64}$') $sha

    # ========================================================================
    Write-Host 'F. CLI contract preserved (direct invocation, list)'
    $null = & $moduleTool list -ModulesRoot $modRoot
    Assert 'F1 CLI list exit 0' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
    $listJson = & $moduleTool list -ModulesRoot $modRoot -Json
    Assert 'F2 CLI list -Json exit 0' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
    $parsed = $null
    try { $parsed = ($listJson | ConvertFrom-Json) } catch { }
    Assert 'F3 CLI list -Json emits parseable JSON' ($parsed -ne $null)
    Assert 'F4 CLI list -Json includes synthetic module' (@($parsed.modules | Where-Object { $_.name -eq 'factory-testmod' }).Count -eq 1) "modules=$(@($parsed.modules).Count)"

    # ========================================================================
    Write-Host 'G. CLI verify against the repo module tree (read-only consistency)'
    $repoModules = Join-Path $repoRoot 'modules'
    $null = & $moduleTool verify -ModulesRoot $repoModules
    Assert 'G1 CLI verify exit 0 on repo tree (manifest digests consistent)' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"

    # ========================================================================
    Write-Host 'H. Remaining CLI commands, aliases and error contract'
    $null = & $moduleTool check-convention -ModulesRoot $modRoot
    Assert 'H1 check-convention exit 0 on canonical synthetic tree' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
    $refreshParsed = $null
    try { $refreshParsed = (& $moduleTool refresh-manifest -ModulesRoot $modRoot -Json | ConvertFrom-Json) } catch { }
    Assert 'H2 refresh-manifest -Json exit 0' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
    Assert 'H3 refresh-manifest -Json parseable' ($refreshParsed -ne $null)
    Assert 'H4 refresh-manifest idempotent (0 manifests changed)' ([int]$refreshParsed.manifestsChanged -eq 0) "got $($refreshParsed.manifestsChanged)"
    $null = & $moduleTool -RefreshManifest -ModulesRoot $modRoot
    Assert 'H5 -RefreshManifest switch alias exit 0' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
    $null = & $moduleTool -CheckConvention -ModulesRoot $modRoot
    Assert 'H6 -CheckConvention switch alias exit 0' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
    $null = & $moduleTool bogus-command
    Assert 'H7 unknown command exits 2 (actionable usage error)' ($LASTEXITCODE -eq 2) "exit=$LASTEXITCODE"
}
finally {
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ''
Write-Host ("RESULT: {0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    Write-Host ("FAILURES: {0}" -f ($script:Failures -join ', '))
    exit 1
}
exit 0