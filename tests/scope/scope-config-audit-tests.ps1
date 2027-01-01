<#
.SYNOPSIS
    Hermetic tests for tools/scope-config-audit.ps1 (T318 / issue #374).
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# Resolve repo root robustly (works from tests/scope or modules/factory-tools/tools).
$repoRoot = $null
$cur = $PSScriptRoot
while ($cur -and $cur -ne (Split-Path -Parent $cur)) {
    if (Test-Path -LiteralPath (Join-Path $cur 'modules\factory-tools\manifest.json')) { $repoRoot = $cur; break }
    if (Test-Path -LiteralPath (Join-Path $cur '.git')) { $repoRoot = $cur; break }
    $cur = Split-Path -Parent $cur
}
if (-not $repoRoot) { $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path }
$toolModule = Join-Path $repoRoot 'modules\factory-tools\tools\scope-config-audit.ps1'
$toolShim   = Join-Path $repoRoot 'tools\scope-config-audit.ps1'
if (-not (Test-Path -LiteralPath $toolModule)) { throw "tool not found: $toolModule" }

$script:pass = 0
$script:fail = 0
function Assert-True { param([string]$Name,[bool]$Condition,[string]$Detail='')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Assert-Contains { param([string]$Name,[string]$Haystack,[string]$Needle)
    Assert-True -Name $Name -Condition ($Haystack -like "*$Needle*") -Detail "missing: $Needle" }
function Assert-NotContains { param([string]$Name,[string]$Haystack,[string]$Needle)
    Assert-True -Name $Name -Condition (-not ($Haystack -like "*$Needle*")) -Detail "unexpected: $Needle" }

function Invoke-Audit {
    param([hashtable]$Params)
    $args = @()
    foreach ($k in $Params.Keys) { $args += "-$k"; if ($Params[$k] -isnot [switch]) { $args += [string]$Params[$k] } }
    # build command
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Command powershell).Source
    # prefer pwsh if available
    $pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($pwsh) { $psi.FileName = $pwsh.Source }
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$toolModule`" " + ($args -join ' ')
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    return @{ ExitCode = $p.ExitCode; Stdout = $stdout; Stderr = $stderr }
}

# Use direct invocation instead (simpler, same process) by dot-sourcing? Tool exits process on exit. So use & in child via Invoke-Expression in separate scope? We'll call via & and capture $LASTEXITCODE in a scriptblock run in same process but `exit` would exit test process. So must use process. Keep Invoke-Audit.

# Helper to make a temp root
function New-TempRoot { $d = Join-Path ([System.IO.Path]::GetTempPath()) ("sca-" + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $d | Out-Null; return $d }

# F1 clean
$root = New-TempRoot
$globalPath = Join-Path $root 'global.json'
$projectPath = Join-Path $root 'project.json'
$workspacePath = Join-Path $root 'workspace.jsonc'
$cfgTplA = Join-Path $root 'template-a.json'
$cfgTplB = Join-Path $root 'template-b.json'
$manifestPath = Join-Path $root 'manifest.json'
$registryPath = Join-Path $root 'projects.json'
$harnessRoot = Join-Path $root '.harness'
$docsRoot = Join-Path $root 'docs'
New-Item -ItemType Directory -Path $harnessRoot | Out-Null
$factoryDir = Join-Path $root '.factory'
New-Item -ItemType Directory -Path $factoryDir | Out-Null
New-Item -ItemType Directory -Path $docsRoot | Out-Null

$perm = @(@{ action='read'; resource='*.txt'; effect='ask' })
$g = @{ permissions = $perm; model = 'demo-provider/demo-model' }
$p = @{ permissions = @(@{ action='read'; resource='*.txt'; effect='ask' }) }
$w = @{ mcp = @{ servers = @{ foo = @{ command = 'x'; disabled = $false } } } }
$g | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $globalPath
$p | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $projectPath
$w | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $workspacePath
# templates identical
'{ "a": 1 }' | Set-Content -LiteralPath $cfgTplA
'{ "a": 1 }' | Set-Content -LiteralPath $cfgTplB
# manifest empty
'{ "files": [] }' | Set-Content -LiteralPath $manifestPath
# registry
$reg = @{ projects = @(@{ path = $root }) }
$reg | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $registryPath
# engine-pin + factory
'1.0.0' | Set-Content -LiteralPath (Join-Path $harnessRoot 'engine-pin')
@{ engineVersion = '1.0.0' } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $factoryDir 'factory.json')
# docs authority
'array-merge replace model semantics documented' | Set-Content -LiteralPath (Join-Path $docsRoot 'note.md')

# record hashes
$beforeHashes = @{}
foreach ($f in @($globalPath,$projectPath,$workspacePath,$cfgTplA,$cfgTplB,$manifestPath,$registryPath)) {
    $beforeHashes[$f] = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash
}

$r = Invoke-Audit -Params @{
    GlobalPath = $globalPath
    ProjectPath = $projectPath
    WorkspacePath = $workspacePath
    HarnessRoot = $harnessRoot
    RegistryPath = $registryPath
    ConfigTemplatePath = $cfgTplA
    ModuleTemplatePath = $cfgTplB
    ManifestPath = $manifestPath
    DocsRoot = $docsRoot
}
Assert-True 'F1 exit 0' ($r.ExitCode -eq 0) "exit=$($r.ExitCode) stderr=$($r.Stderr)"
Assert-NotContains 'F1 no SCA findings' $r.Stdout 'SCA0'

# F10 hash check
$hashOk = $true
foreach ($f in $beforeHashes.Keys) {
    $now = (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash
    if ($now -ne $beforeHashes[$f]) { $hashOk = $false }
}
Assert-True 'F10 input hashes unchanged' $hashOk ''

# F2 conflict
$root2 = New-TempRoot
$g2 = Join-Path $root2 'global.json'
$p2 = Join-Path $root2 'project.json'
$w2 = Join-Path $root2 'workspace.jsonc'
'{ "permissions": [ { "action": "read", "resource": "*.secret", "effect": "ask" } ] }' | Set-Content -LiteralPath $g2
'{ "permissions": [ { "action": "read", "resource": "*.secret", "effect": "deny" } ] }' | Set-Content -LiteralPath $p2
'{}' | Set-Content -LiteralPath $w2
$h2 = Join-Path $root2 '.harness'; New-Item -ItemType Directory -Path $h2 | Out-Null
$docs2 = Join-Path $root2 'docs'; New-Item -ItemType Directory -Path $docs2 | Out-Null
'array-merge replace model' | Set-Content -LiteralPath (Join-Path $docs2 'n.md')
$r2 = Invoke-Audit -Params @{
    GlobalPath = $g2; ProjectPath = $p2; WorkspacePath = $w2
    HarnessRoot = $h2; DocsRoot = $docs2
    ConfigTemplatePath = $cfgTplA; ModuleTemplatePath = $cfgTplB; ManifestPath = $manifestPath
    FailOn = 'error'
}
Assert-True 'F2 exit 1' ($r2.ExitCode -eq 1) "exit=$($r2.ExitCode)"
Assert-Contains 'F2 SCA003' $r2.Stdout 'SCA003'
Assert-Contains 'F2 SCA004' $r2.Stdout 'SCA004'

# F3 template mismatch
$root3 = New-TempRoot
$a3 = Join-Path $root3 'a.json'; $b3 = Join-Path $root3 'b.json'
'{ "a": 1 }' | Set-Content -LiteralPath $a3
'{ "a": 2 }' | Set-Content -LiteralPath $b3
$r3 = Invoke-Audit -Params @{
    Portable = [switch]::new($true)
    ConfigTemplatePath = $a3; ModuleTemplatePath = $b3; ManifestPath = $manifestPath
}
Assert-True 'F3 exit 1' ($r3.ExitCode -eq 1) "exit=$($r3.ExitCode)"
Assert-Contains 'F3 SCA006' $r3.Stdout 'SCA006'

# F4 CRLF normalized hash not raised
$root4 = New-TempRoot
$file4 = Join-Path $root4 'file.txt'
"line1`r`nline2" | Set-Content -LiteralPath $file4 -NoNewline
# compute normalized hash
$norm = (Get-Content -LiteralPath $file4 -Raw) -replace "`r`n","`n"
$sha = [System.Security.Cryptography.SHA256]::Create()
$bytes = [System.Text.Encoding]::UTF8.GetBytes($norm)
$hash4 = ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-','').ToUpperInvariant()
$man4 = Join-Path $root4 'manifest.json'
@"
{ "files": [ { "src": "file.txt", "dest": "file.txt", "sha256": "$hash4" } ] }
"@ | Set-Content -LiteralPath $man4
$r4 = Invoke-Audit -Params @{
    Portable = [switch]::new($true)
    ManifestPath = $man4
    ConfigTemplatePath = $cfgTplA; ModuleTemplatePath = $cfgTplB
}
Assert-NotContains 'F4 no SCA007' $r4.Stdout 'SCA007'

# F5 malformed JSON in project
$root5 = New-TempRoot
$g5 = Join-Path $root5 'global.json'; $p5 = Join-Path $root5 'project.json'; $w5 = Join-Path $root5 'workspace.jsonc'
'{ "permissions": [] }' | Set-Content -LiteralPath $g5
'{ bad json' | Set-Content -LiteralPath $p5
'{ "permissions": [] }' | Set-Content -LiteralPath $w5
$h5 = Join-Path $root5 '.harness'; New-Item -ItemType Directory -Path $h5 | Out-Null
$docs5 = Join-Path $root5 'docs'; New-Item -ItemType Directory -Path $docs5 | Out-Null
'array-merge replace model' | Set-Content -LiteralPath (Join-Path $docs5 'n.md')
$r5 = Invoke-Audit -Params @{
    GlobalPath = $g5; ProjectPath = $p5; WorkspacePath = $w5
    HarnessRoot = $h5; DocsRoot = $docs5
    ConfigTemplatePath = $cfgTplA; ModuleTemplatePath = $cfgTplB; ManifestPath = $manifestPath
}
Assert-Contains 'F5 SCA001' $r5.Stdout 'SCA001'
# L1/L3 still audited: no crash, output has inputs
Assert-Contains 'F5 has global input' $r5.Stdout 'global'

# F6 redaction
$root6 = New-TempRoot
$g6 = Join-Path $root6 'global.json'
$secretPath = 'C:\Users\<user>\secret.txt'
@{ providers = @{ 'demo-provider' = @{ settings = @{ apiKey = "{file:$secretPath}"; baseURL = 'https://api.example.invalid/v1' } } } } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $g6
$p6 = Join-Path $root6 'project.json'; '{}' | Set-Content -LiteralPath $p6
$w6 = Join-Path $root6 'workspace.jsonc'; '{}' | Set-Content -LiteralPath $w6
$h6 = Join-Path $root6 '.harness'; New-Item -ItemType Directory -Path $h6 | Out-Null
$docs6 = Join-Path $root6 'docs'; New-Item -ItemType Directory -Path $docs6 | Out-Null
'array-merge replace model' | Set-Content -LiteralPath (Join-Path $docs6 'n.md')
$r6 = Invoke-Audit -Params @{
    GlobalPath = $g6; ProjectPath = $p6; WorkspacePath = $w6
    HarnessRoot = $h6; DocsRoot = $docs6
    ConfigTemplatePath = $cfgTplA; ModuleTemplatePath = $cfgTplB; ManifestPath = $manifestPath
    Json = [switch]::new($true)
}
Assert-NotContains 'F6 no home path leak' $r6.Stdout 'C:\Users\<user>'
Assert-NotContains 'F6 no secret file path leak' $r6.Stdout 'secret.txt'
Assert-NotContains 'F6 SCA014 not raised' $r6.Stdout 'SCA014'

# F7 registry missing path
$root7 = New-TempRoot
$reg7 = Join-Path $root7 'projects.json'
@{ projects = @(@{ path = (Join-Path $root7 'does-not-exist') }) } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $reg7
$h7 = Join-Path $root7 '.harness'; New-Item -ItemType Directory -Path $h7 | Out-Null
$r7 = Invoke-Audit -Params @{
    Portable = [switch]::new($true)
    HarnessRoot = $h7
    RegistryPath = $reg7
    ConfigTemplatePath = $cfgTplA; ModuleTemplatePath = $cfgTplB; ManifestPath = $manifestPath
    DocsRoot = $docsRoot
}
Assert-Contains 'F7 SCA012' $r7.Stdout 'SCA012'
Assert-True 'F7 exit 0 (warn only)' ($r7.ExitCode -eq 0) "exit=$($r7.ExitCode)"

# F8 duplicate tuple
$root8 = New-TempRoot
$g8 = Join-Path $root8 'global.json'
@{ permissions = @(
    @{ action='read'; resource='*.x'; effect='ask' },
    @{ action='read'; resource='*.x'; effect='ask' }
) } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $g8
$h8 = Join-Path $root8 '.harness'; New-Item -ItemType Directory -Path $h8 | Out-Null
$docs8 = Join-Path $root8 'docs'; New-Item -ItemType Directory -Path $docs8 | Out-Null
'array-merge replace model' | Set-Content -LiteralPath (Join-Path $docs8 'n.md')
$r8 = Invoke-Audit -Params @{
    GlobalPath = $g8
    HarnessRoot = $h8; DocsRoot = $docs8
    ConfigTemplatePath = $cfgTplA; ModuleTemplatePath = $cfgTplB; ManifestPath = $manifestPath
}
Assert-Contains 'F8 SCA002' $r8.Stdout 'SCA002'

# F9 project with model
$root9 = New-TempRoot
$p9 = Join-Path $root9 'project.json'
@{ model = 'demo/neutral-model'; permissions = @() } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $p9
$h9 = Join-Path $root9 '.harness'; New-Item -ItemType Directory -Path $h9 | Out-Null
$docs9 = Join-Path $root9 'docs'; New-Item -ItemType Directory -Path $docs9 | Out-Null
'array-merge replace model' | Set-Content -LiteralPath (Join-Path $docs9 'n.md')
$r9 = Invoke-Audit -Params @{
    ProjectPath = $p9
    HarnessRoot = $h9; DocsRoot = $docs9
    ConfigTemplatePath = $cfgTplA; ModuleTemplatePath = $cfgTplB; ManifestPath = $manifestPath
}
Assert-Contains 'F9 SCA010' $r9.Stdout 'SCA010'

# Shim test
$shimRun = & pwsh -NoProfile -File $toolShim -Portable -ManifestPath $manifestPath -ConfigTemplatePath $cfgTplA -ModuleTemplatePath $cfgTplB 2>&1
$shimExit = $LASTEXITCODE
Assert-True 'shim runs' ($shimExit -eq 0 -or $shimExit -eq 1) "exit=$shimExit"

# cleanup temp roots best-effort
foreach ($d in @($root,$root2,$root3,$root4,$root5,$root6,$root7,$root8,$root9)) {
    Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "Results: $script:pass passed, $script:fail failed"
if ($script:fail -eq 0) { exit 0 } else { exit 1 }
