#Requires -Version 5.1
<#
.SYNOPSIS
    Local scoped verification reusing the canonical CI scope selector (T1011 / #982).

.DESCRIPTION
    Computes the changed-path set from a git ref range (default origin/main..HEAD)
    or an explicit file list, invokes tools/select-ci-scope.ps1 -Json (the same
    selector .github/workflows/ci.yml uses), and runs the same suites CI would
    run for that scope. Suite output is redirected to temp files; only a compact
    PASS/FAIL summary is printed. Fail-closed: missing/failing selector, invalid
    scope, empty change set, or a missing step script exit 2 without claiming success.

.EXAMPLE
    pwsh -NoProfile -File tools/local-scoped-verify.ps1
.EXAMPLE
    pwsh -NoProfile -File tools/local-scoped-verify.ps1 -RefRange 'origin/main...HEAD' -Json
.EXAMPLE
    pwsh -NoProfile -File tools/local-scoped-verify.ps1 -Paths tools/check.ps1,docs/workflow/token-efficiency.md
.EXAMPLE
    pwsh -NoProfile -File tools/local-scoped-verify.ps1 -PathFile changed-paths.txt -List
#>
[CmdletBinding()]
param(
    [string]$RefRange = 'origin/main..HEAD',
    [string[]]$Paths = @(),
    [string]$PathFile = '',
    [string]$Root = '',
    [string]$SelectorPath = '',
    [switch]$List,
    [switch]$Json,
    [switch]$KeepLogs
)

$ErrorActionPreference = 'Stop'
if (Test-Path Variable:PSNativeCommandUseErrorActionPreference) {
    $PSNativeCommandUseErrorActionPreference = $false
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = [System.IO.Path]::GetFullPath((Join-Path $scriptDir '..'))
}
if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    Write-Host 'local-scoped-verify: FAIL - root not found'
    exit 2
}
$Root = (Resolve-Path -LiteralPath $Root).Path

if ([string]::IsNullOrWhiteSpace($SelectorPath)) {
    $SelectorPath = Join-Path $Root 'tools\select-ci-scope.ps1'
}

function Get-VerifyHost {
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $cmd = Get-Command 'pwsh' -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
        $cmd = Get-Command 'pwsh.exe' -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    }
    $winPs = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (Test-Path -LiteralPath $winPs) { return $winPs }
    $cmd = Get-Command 'powershell.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return ''
}

function Normalize-VerifyPath([string]$Path) {
    if ($null -eq $Path) { return '' }
    $p = ([string]$Path).Trim() -replace '\\', '/'
    while ($p.StartsWith('./')) { $p = $p.Substring(2) }
    return $p
}

function Get-InputPathList {
    param([string[]]$Items, [string]$File)
    $out = @()
    $candidates = @()
    foreach ($item in @($Items)) {
        if (-not [string]::IsNullOrWhiteSpace($item)) { $candidates += $item }
    }
    if (-not [string]::IsNullOrWhiteSpace($File)) { $candidates += $File }
    foreach ($item in $candidates) {
        $isFile = ($File -and $item -eq $File)
        if (-not $isFile -and (Test-Path -LiteralPath $item -PathType Leaf)) {
            $ext = [System.IO.Path]::GetExtension($item).ToLowerInvariant()
            if ($ext -in @('.txt', '.list')) { $isFile = $true }
        }
        if ($isFile) {
            if (-not (Test-Path -LiteralPath $item -PathType Leaf)) {
                throw "path file not found: $item"
            }
            $out += @(Get-Content -LiteralPath $item | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        } else {
            foreach ($part in ($item -split ',')) {
                $t = $part.Trim()
                if ($t) { $out += $t }
            }
        }
    }
    $normalized = @()
    foreach ($p in $out) {
        $n = Normalize-VerifyPath $p
        if ($n) { $normalized += $n }
    }
    return @($normalized | Select-Object -Unique)
}

function Get-ChangedPaths {
    param([string]$RepoRoot, [string]$Range, [string[]]$Items, [string]$File, [string]$TempDir)
    if (($Items.Count -gt 0) -or (-not [string]::IsNullOrWhiteSpace($File))) {
        return @{ Mode = 'paths'; Paths = @(Get-InputPathList -Items $Items -File $File) }
    }
    if ([string]::IsNullOrWhiteSpace($Range)) {
        throw 'ref range is empty'
    }
    $git = Get-Command 'git' -ErrorAction SilentlyContinue
    if (-not $git) { throw 'git executable not found' }
    $raw = @()
    Push-Location -LiteralPath $RepoRoot
    try {
        $raw = @(& $git.Source diff --name-only $Range)
        $code = $LASTEXITCODE
    } finally {
        Pop-Location
    }
    if ($code -ne 0) {
        throw ("git diff --name-only $Range failed (exit $code): " + ($raw -join ' | '))
    }
    $norm = @()
    foreach ($line in $raw) {
        $p = Normalize-VerifyPath ([string]$line)
        if ($p) { $norm += $p }
    }
    return @{ Mode = 'ref-range'; Paths = @($norm | Select-Object -Unique) }
}

function Invoke-ScopeSelector {
    param([string]$Exe, [string]$Selector, [string[]]$Changed, [string]$TempDir)
    if (-not (Test-Path -LiteralPath $Selector -PathType Leaf)) {
        throw "scope selector not found: $Selector"
    }
    $pathFile = Join-Path $TempDir 'selector-paths.txt'
    [System.IO.File]::WriteAllLines($pathFile, [string[]]$Changed)
    $raw = @(& $Exe -NoProfile -ExecutionPolicy Bypass -File $Selector -PathFile $pathFile -Json 2>&1)
    $code = $LASTEXITCODE
    if ($code -ne 0) {
        throw ("scope selector failed (exit $code): " + (($raw | Select-Object -Last 6) -join ' | '))
    }
    $text = @($raw | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Last 1) -join ''
    $parsed = $null
    try {
        $parsed = $text.Trim() | ConvertFrom-Json -ErrorAction Stop
    } catch {
        throw "scope selector did not return valid JSON: $text"
    }
    $required = @('harness', 'module_layout', 'targeted_tools', 'dispatch', 'docs_only', 'full_fallback')
    foreach ($key in $required) {
        $prop = $parsed.PSObject.Properties[$key]
        if ($null -eq $prop -or ($prop.Value -isnot [bool])) {
            throw "scope selector JSON missing boolean field '$key'"
        }
    }
    return $parsed
}

function Get-ScopedSteps {
    param([string]$RepoRoot, [string[]]$Changed, $Scope)
    $steps = [System.Collections.Generic.List[object]]::new()

    $add = {
        param([string]$Name, [string]$Script, [string[]]$StepArgs)
        $full = Join-Path $RepoRoot $Script
        $steps.Add([ordered]@{
            name    = $Name
            script  = ($Script -replace '\\', '/')
            args    = @($StepArgs)
            missing = (-not (Test-Path -LiteralPath $full -PathType Leaf))
        })
    }

    # CI preflight (always): drift guard, syntax guard on changed .ps1, factory-modules verify.
    & $add 'root-module-drift-guard' 'tools/root-module-drift-guard.ps1' @()
    foreach ($p in $Changed) {
        if (-not $p.ToLowerInvariant().EndsWith('.ps1')) { continue }
        if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot $p) -PathType Leaf)) { continue }
        & $add "syntax-guard: $p" 'tools/syntax-guard.ps1' @('-File', $p)
    }
    & $add 'factory-modules-verify' 'tools/factory-modules.ps1' @('verify')

    # CI selftest_ps7
    if ($Scope.full_fallback -or $Scope.harness) {
        & $add 'harness-tests' 'orchestration/harness/harness-tests.ps1' @()
    }
    if ($Scope.full_fallback -or $Scope.module_layout) {
        & $add 'module-layout-tests' 'tools/module-layout-tests.ps1' @()
    }

    # CI dispatch_ps7
    if ($Scope.full_fallback -or $Scope.dispatch -or $Scope.targeted_tools) {
        & $add 'dispatch-queue-tests' 'tools/dispatch-queue-tests.ps1' @()
        & $add 'dispatch-gate-tests' 'tools/dispatch-gate-tests.ps1' @()
        & $add 'dispatch-turbo-tests' 'tools/dispatch-turbo-tests.ps1' @()
        & $add 'dispatch-gate-owner-tests' 'tools/dispatch-gate-owner-tests.ps1' @()
    }

    # CI targeted_tool_tests
    if ($Scope.full_fallback -or $Scope.targeted_tools) {
        & $add 'targeted-tool-suites' 'tools/check.ps1' (@('-ChangedFiles') + @($Changed) + @('-Quiet'))
    }

    return @($steps.ToArray())
}

function Write-VerifyResult {
    param([object]$Result)
    if ($Json) {
        Write-Output ($Result | ConvertTo-Json -Depth 6 -Compress)
    } else {
        if ($Result.error) {
            Write-Host ("local-scoped-verify: FAIL-CLOSED - {0}" -f $Result.error) -ForegroundColor Red
        } else {
            $s = $Result.scope
            Write-Host ("local-scoped-verify: scope harness={0} module_layout={1} targeted_tools={2} dispatch={3} docs_only={4} full_fallback={5} ({6} changed path(s))" -f `
                $s.harness, $s.module_layout, $s.targeted_tools, $s.dispatch, $s.docs_only, $s.full_fallback, @($Result.changed_paths).Count)
            foreach ($step in @($Result.suites)) {
                if ($step.status -ne 'FAIL') {
                    $label = $(if ($Result.list_only) { 'SEL' } else { 'PASS' })
                    $suffix = $(if ($Result.list_only) { '' } else { (' ({0:N1}s)' -f ($step.duration_ms / 1000.0)) })
                    Write-Host ("  {0}  {1}{2}" -f $label, $step.name, $suffix) -ForegroundColor Green
                } else {
                    Write-Host ("  FAIL  {0} ({1})" -f $step.name, $step.detail) -ForegroundColor Red
                    foreach ($tailLine in @($step.tail)) {
                        if ($tailLine) { Write-Host ("        {0}" -f $tailLine) }
                    }
                    if ($step.log) { Write-Host ("        log: {0}" -f $step.log) }
                }
            }
            if ($Result.list_only) {
                Write-Host ("local-scoped-verify: {0} suite(s) selected" -f $Result.total)
            } else {
                Write-Host ("local-scoped-verify: {0} passed, {1} failed ({2} suites)" -f $Result.passed, $Result.failed, $Result.total)
            }
        }
    }
}

function Exit-FailClosed([string]$Message) {
    Write-VerifyResult -Result ([ordered]@{
        ok = $false
        mode = $mode
        ref_range = $RefRange
        changed_paths = @($changedPaths)
        scope = $null
        suites = @()
        passed = 0
        failed = 0
        total = 0
        list_only = [bool]$List
        error = $Message
        log_dir = ''
    })
    exit 2
}

$mode = 'ref-range'
$changedPaths = @()
$exe = Get-VerifyHost
if (-not $exe) { Exit-FailClosed 'no PowerShell host available' }

$tempDir = Join-Path $env:TEMP ('local-scoped-verify-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
$logDir = Join-Path $tempDir 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null

try {
    try {
        $changeInfo = Get-ChangedPaths -RepoRoot $Root -Range $RefRange -Items $Paths -File $PathFile -TempDir $tempDir
        $mode = [string]$changeInfo.Mode
        $changedPaths = @($changeInfo.Paths)
    } catch {
        Exit-FailClosed $_.Exception.Message
    }

    if ($changedPaths.Count -eq 0) {
        Exit-FailClosed 'no changed paths; scope cannot be determined (fail closed)'
    }

    try {
        $scope = Invoke-ScopeSelector -Exe $exe -Selector $SelectorPath -Changed $changedPaths -TempDir $tempDir
    } catch {
        Exit-FailClosed $_.Exception.Message
    }

    $anyScope = $false
    foreach ($key in @('harness', 'module_layout', 'targeted_tools', 'dispatch', 'docs_only', 'full_fallback')) {
        if ($scope.$key) { $anyScope = $true }
    }
    if (-not $anyScope) {
        Exit-FailClosed 'scope selector returned no active scope (fail closed)'
    }

    $steps = @(Get-ScopedSteps -RepoRoot $Root -Changed $changedPaths -Scope $scope)
    $results = @()
    $passed = 0
    $failed = 0

    if ($List) {
        foreach ($step in $steps) {
            $results += [ordered]@{
                name = $step.name
                script = $step.script
                status = $(if ($step.missing) { 'FAIL' } else { 'SELECT' })
                exit_code = $(if ($step.missing) { 2 } else { 0 })
                duration_ms = 0
                detail = $(if ($step.missing) { 'script missing' } else { 'selected' })
                log = ''
                tail = @()
            }
        }
        $failed = @($results | Where-Object { $_.status -eq 'FAIL' }).Count
        $passed = $results.Count - $failed
        Write-VerifyResult -Result ([ordered]@{
            ok = ($failed -eq 0)
            mode = $mode
            ref_range = $RefRange
            changed_paths = $changedPaths
            scope = $scope
            suites = $results
            passed = $passed
            failed = $failed
            total = $results.Count
            list_only = $true
            error = ''
            log_dir = ''
        })
        if ($failed -gt 0) { exit 2 }
        exit 0
    }

    $idx = 0
    foreach ($step in $steps) {
        $idx++
        $safeName = ($step.name -replace '[^A-Za-z0-9._-]', '_')
        $logFile = Join-Path $logDir ('{0:D2}-{1}.log' -f $idx, $safeName)
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $code = 2
        $tail = @()
        if ($step.missing) {
            $detail = 'step script missing (fail closed)'
            [System.IO.File]::WriteAllText($logFile, "missing: $($step.script)`n")
        } else {
            $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Root $step.script)) + @($step.args)
            & $exe @argv 2>&1 | Out-File -FilePath $logFile -Encoding utf8
            $code = $LASTEXITCODE
            $lines = @(Get-Content -LiteralPath $logFile -ErrorAction SilentlyContinue | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            $tail = @($lines | Select-Object -Last 8)
            $detail = "exit $code"
            if (-not $Json -and $code -ne 0) {
                Write-Host ("  FAIL  {0} ({1})" -f $step.name, $detail) -ForegroundColor Red
                foreach ($line in $tail) { if ($line) { Write-Host ("        {0}" -f $line) } }
                Write-Host ("        log: {0}" -f $logFile)
            }
        }
        $sw.Stop()
        $okStep = ($code -eq 0)
        if ($okStep) { $passed++ } else { $failed++ }
        if (-not $Json -and $okStep) {
            Write-Host ("  PASS  {0} ({1:N1}s)" -f $step.name, ($sw.Elapsed.TotalMilliseconds / 1000.0)) -ForegroundColor Green
        }
        $results += [ordered]@{
            name = $step.name
            script = $step.script
            status = $(if ($okStep) { 'PASS' } else { 'FAIL' })
            exit_code = $code
            duration_ms = [int][Math]::Round($sw.Elapsed.TotalMilliseconds)
            detail = $detail
            log = $(if ($okStep) { '' } else { $logFile })
            tail = $(if ($okStep) { @() } else { $tail })
        }
    }

    Write-VerifyResult -Result ([ordered]@{
        ok = ($failed -eq 0)
        mode = $mode
        ref_range = $RefRange
        changed_paths = $changedPaths
        scope = $scope
        suites = $results
        passed = $passed
        failed = $failed
        total = $results.Count
        list_only = $false
        error = ''
        log_dir = $(if ($failed -gt 0 -or $KeepLogs) { $logDir } else { '' })
    })
    if ($failed -gt 0) { exit 1 }
    exit 0
} finally {
    if ($failed -eq 0 -and -not $KeepLogs) {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
