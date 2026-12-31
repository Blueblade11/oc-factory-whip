<#
.SYNOPSIS
    Pre-requisite messaging tests for bootstrap.ps1 and doctor.ps1 (T401/#493).

.DESCRIPTION
    Locks the PowerShell 7-only prerequisite contract for the bootstrap/doctor
    pair (G7 paths):
      A  bootstrap module source advertises PowerShell 7 (pwsh) required, refuses
         5.1 via #Requires, and no longer claims PS 5.1 + 7 compatibility
      B  doctor module source advertises PowerShell 7 (pwsh) required and adds a
         pwsh prerequisite check
      C  root shims carry the same PowerShell 7 requirement
      D  factory-tools manifest sha256 values match the edited module sources
      E  runtime: bootstrap dry-run succeeds on pwsh and fails closed with a clear
         pwsh prerequisite message when pwsh is missing from PATH
      F  runtime: doctor reports the pwsh prerequisite on a PowerShell 7 host

    Run with PowerShell 7 (pwsh):
      pwsh tests/bootstrap/prereq-messaging-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$bootstrapModule = Join-Path $repoRoot 'modules\factory-tools\tools\bootstrap.ps1'
$doctorModule = Join-Path $repoRoot 'modules\factory-tools\tools\doctor.ps1'
$bootstrapShim = Join-Path $repoRoot 'tools\bootstrap.ps1'
$doctorShim = Join-Path $repoRoot 'tools\doctor.ps1'
$manifestPath = Join-Path $repoRoot 'modules\factory-tools\manifest.json'
$pwshExe = (Get-Process -Id $PID).Path

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function Read-Text {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path)
}
function Test-DeclaresRequires7 {
    param([string]$Path)
    $first = ((Read-Text $Path) -split "`r?`n")[0].TrimStart([char]0xFEFF).Trim()
    return ($first -eq '#Requires -Version 7.0')
}
function Invoke-Script {
    # Run a PowerShell script in a fresh process; return @{ Code; Out }.
    param([string]$File, [string[]]$ToolArgs = @(), [string]$Exe = $pwshExe)
    $allArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $File) + @($ToolArgs)
    $savedEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @allArgs 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $savedEap }
    return @{ Code = $code; Out = $out }
}

$work = Join-Path $env:TEMP ('prereq-messaging-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$stubBin = Join-Path $work 'stub-bin'
New-Item -ItemType Directory -Force -Path $stubBin | Out-Null
foreach ($stub in @('opencode.cmd', 'git.cmd')) {
    Set-Content -LiteralPath (Join-Path $stubBin $stub) -Encoding ASCII -Value @(
        '@echo off',
        'rem TEST FIXTURE - hermetic stub created by prereq-messaging-tests.ps1.',
        'exit /b 0'
    )
}

$savedPath = $env:PATH
$savedKeyFile = $env:OPENCODE_API_KEY_FILE
$env:PATH = $stubBin + [System.IO.Path]::PathSeparator + $savedPath
$env:OPENCODE_API_KEY_FILE = ''

try {
    Write-Host '=== A. bootstrap module prereq messaging ==='
    $bootText = Read-Text $bootstrapModule
    Assert 'A1 bootstrap module declares #Requires -Version 7.0' (Test-DeclaresRequires7 $bootstrapModule)
    Assert 'A2 bootstrap module advertises PowerShell 7+ (pwsh) required' ($bootText -match 'PowerShell 7\+ \(pwsh\) required')
    Assert 'A3 bootstrap module no longer claims PS5.1+7 compatibility' (-not ($bootText -match 'Windows PowerShell 5\.1 and PowerShell 7'))
    Assert 'A4 bootstrap module drops the no-pwsh-only-cmdlets note' (-not ($bootText -match 'no ternary, no \?\?, no pwsh-only cmdlets'))
    Assert 'A5 bootstrap module drops the PS5.1 PSScriptRoot note' (-not ($bootText -match '\$PSScriptRoot is not reliably available in param defaults on Windows PowerShell'))
    Assert 'A6 bootstrap module requires pwsh via Test-Dependency' ($bootText -match "Test-Dependency 'pwsh'")
    Assert 'A7 bootstrap module has no powershell fallback lookup' (-not ($bootText -match 'Get-Command\s+powershell' -or $bootText -match 'pwsh/powershell'))

    Write-Host '=== B. doctor module prereq messaging ==='
    $docText = Read-Text $doctorModule
    Assert 'B1 doctor module declares #Requires -Version 7.0' (Test-DeclaresRequires7 $doctorModule)
    Assert 'B2 doctor module advertises PowerShell 7+ (pwsh) required' ($docText -match 'PowerShell 7\+ \(pwsh\) required')
    Assert 'B3 doctor module no longer claims PS5.1+7 compatibility' (-not ($docText -match 'Windows PowerShell 5\.1 and PowerShell 7'))
    Assert 'B4 doctor module adds a pwsh prerequisite check' ($docText -match "Get-ToolVersion 'pwsh'")
    Assert 'B5 doctor module drops the PS5.1 PSScriptRoot note' (-not ($docText -match '\$PSScriptRoot is not reliably available in param defaults on Windows PowerShell'))
    Assert 'B6 doctor module drops the PS 5.1 verification note' (-not ($docText -match 'verified on PS 5\.1'))

    Write-Host '=== C. root shims carry the PowerShell 7 requirement ==='
    foreach ($entry in @(
        @{ Label = 'bootstrap'; Path = $bootstrapShim },
        @{ Label = 'doctor'; Path = $doctorShim }
    )) {
        $t = Read-Text $entry.Path
        Assert "C1 $($entry.Label) shim declares #Requires -Version 7.0" (Test-DeclaresRequires7 $entry.Path)
        Assert "C2 $($entry.Label) shim carries no PS5.1 claim" (-not ($t -match 'Windows PowerShell 5\.1'))
    }

    Write-Host '=== D. factory-tools manifest hashes match module sources ==='
    . (Join-Path $repoRoot 'modules\factory-tools\tools\factory-modules.ps1')
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($entry in @(
        @{ Label = 'bootstrap'; Src = 'tools/bootstrap.ps1'; File = $bootstrapModule },
        @{ Label = 'doctor'; Src = 'tools/doctor.ps1'; File = $doctorModule }
    )) {
        $m = @($manifest.files | Where-Object { $_.src -eq $entry.Src })[0]
        $actual = Get-FactoryFileSha256 -Path $entry.File
        Assert "D1 $($entry.Label) manifest sha256 matches module source" ($null -ne $m -and ($m.sha256 -eq $actual)) "manifest=$($m.sha256) actual=$actual"
    }

    Write-Host '=== E. bootstrap runtime prerequisite behaviour (PowerShell 7) ==='
    $liveDry = Join-Path $work 'live-dry'
    New-Item -ItemType Directory -Force -Path $liveDry | Out-Null
    $dry = Invoke-Script -File $bootstrapShim -ToolArgs @('-DryRun', '-LiveDir', $liveDry, '-InferenceBaseUrl', 'http://127.0.0.1:9/v1')
    Assert 'E1 bootstrap dry-run exits 0 on PowerShell 7' ($dry.Code -eq 0) "exit=$($dry.Code) $($dry.Out)"
    Assert 'E2 bootstrap reports pwsh dependency OK' ($dry.Out -match 'dep OK: pwsh') $dry.Out
    Assert 'E3 bootstrap dry-run wrote nothing' (@(Get-ChildItem -LiteralPath $liveDry -Recurse -Force).Count -eq 0)

    # Simulate a host without pwsh on PATH. pwsh prepends its own PSHOME to PATH
    # on startup, so a restricted PATH cannot hide it; instead run bootstrap
    # dot-sourced from a wrapper whose Get-Command hides 'pwsh' (bootstrap's
    # exit code still becomes the wrapper process exit code).
    $liveMissing = Join-Path $work 'live-missing-pwsh'
    New-Item -ItemType Directory -Force -Path $liveMissing | Out-Null
    $wrapper = Join-Path $work 'hide-pwsh-wrapper.ps1'
    $wrapperText = @'
param([string]$BootstrapPath, [string]$LiveDir)
function Get-Command {
    [CmdletBinding()]
    param([Parameter(Position = 0)][string]$Name)
    if ($Name -eq 'pwsh') { return $null }
    Microsoft.PowerShell.Core\Get-Command -Name $Name
}
. $BootstrapPath -DryRun -LiveDir $LiveDir -InferenceBaseUrl 'http://127.0.0.1:9/v1'
$code = if ($null -ne $LASTEXITCODE) { $LASTEXITCODE } else { 0 }
exit $code
'@
    [System.IO.File]::WriteAllText($wrapper, $wrapperText)
    $noPwsh = Invoke-Script -File $wrapper -ToolArgs @($bootstrapModule, $liveMissing)
    Assert 'E4 bootstrap fails closed when pwsh is missing from PATH' ($noPwsh.Code -ne 0) "exit=$($noPwsh.Code) $($noPwsh.Out)"
    Assert 'E5 bootstrap names pwsh as the missing prerequisite' ($noPwsh.Out -match 'pwsh not found on PATH') $noPwsh.Out
    Assert 'E6 bootstrap states PowerShell 5.1 is unsupported' ($noPwsh.Out -match 'Windows PowerShell 5\.1 is not supported') $noPwsh.Out
    Assert 'E7 bootstrap wrote nothing after prereq failure' (@(Get-ChildItem -LiteralPath $liveMissing -Recurse -Force).Count -eq 0)

    Write-Host '=== F. doctor runtime prerequisite behaviour (PowerShell 7) ==='
    $docLive = Join-Path $work 'doctor-live'
    New-Item -ItemType Directory -Force -Path $docLive | Out-Null
    $docRun = Invoke-Script -File $doctorShim -ToolArgs @('-LiveDir', $docLive)
    Assert 'F1 doctor reports the pwsh prerequisite OK' ($docRun.Out -match 'OK\s+pwsh ') $docRun.Out
    Assert 'F2 doctor output carries no PS5.1+7 compatibility claim' (-not ($docRun.Out -match 'Windows PowerShell 5\.1 and PowerShell 7'))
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
