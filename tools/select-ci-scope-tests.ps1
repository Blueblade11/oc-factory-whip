#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/select-ci-scope.ps1 (T525 / issue #684).
#>
[CmdletBinding()]
param([string]$SelectorPath = '')
$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $SelectorPath) { $SelectorPath = Join-Path $scriptDir 'select-ci-scope.ps1' }

. $SelectorPath

$passed = 0; $failed = 0
function Assert([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:passed++; Write-Output "  PASS  $name" }
    else { $script:failed++; Write-Output "  FAIL  $name $detail" }
}

function Scope([string[]]$paths) { return (Get-CiScope -InputPaths $paths) }

# T1 docs-only
$s = Scope @('README.md', 'docs/guide.md')
Assert 'T1 docs-only: harness false' (-not $s.harness)
Assert 'T1 docs-only: module_layout false' (-not $s.module_layout)
Assert 'T1 docs-only: targeted_tools false' (-not $s.targeted_tools)
Assert 'T1 docs-only: dispatch false' (-not $s.dispatch)
Assert 'T1 docs-only: docs_only true' ($s.docs_only)
Assert 'T1 docs-only: full_fallback false' (-not $s.full_fallback)

# T2 harness engine
$s = Scope @('modules/factory-core/engine/foo.ps1', 'orchestration/harness/harness-tests.ps1')
Assert 'T2 harness: harness true' ($s.harness)
Assert 'T2 harness: full_fallback false' (-not $s.full_fallback)
Assert 'T2 harness: docs_only false' (-not $s.docs_only)

# T3 module layout
$s = Scope @('modules/foo/bar.ps1', 'tools/bootstrap.ps1', 'config/AGENTS.md', 'config/local/x.json', 'tools/doctor.ps1')
Assert 'T3 module: module_layout true' ($s.module_layout)
Assert 'T3 module: harness false' (-not $s.harness)

# T4 targeted tool
$s = Scope @('tools/foo.ps1')
Assert 'T4 tool: targeted_tools true' ($s.targeted_tools)
Assert 'T4 tool: docs_only false' (-not $s.docs_only)
Assert 'T4 tool: full_fallback false' (-not $s.full_fallback)

# T4b dispatch scope
$s = Scope @('tools/dispatch-queue.ps1', 'tools/dispatch-turbo.json')
Assert 'T4b dispatch: dispatch true' ($s.dispatch)
Assert 'T4b dispatch: targeted_tools true' ($s.targeted_tools)
Assert 'T4b dispatch: docs_only false' (-not $s.docs_only)

# T4c non-dispatch tool
$s = Scope @('tools/foo.ps1')
Assert 'T4c non-dispatch: dispatch false' (-not $s.dispatch)

# T5 unknown ps1 -> fail closed
$s = Scope @('scripts/random.ps1')
Assert 'T5 unknown ps1: full_fallback true' ($s.full_fallback)
Assert 'T5 unknown ps1: docs_only false' (-not $s.docs_only)

# T6 mixed unknown + docs
$s = Scope @('README.md', 'foo.ps1')
Assert 'T6 mixed: full_fallback true' ($s.full_fallback)
Assert 'T6 mixed: docs_only false' (-not $s.docs_only)

# T7 decision-gate -> harness
$s = Scope @('tools/decision-gate.ps1')
Assert 'T7 decision-gate: harness true' ($s.harness)
Assert 'T7 decision-gate: targeted_tools true' ($s.targeted_tools)

# T8 state_index
$s = Scope @('modules/factory-core/engine/state_index.sqlite')
Assert 'T8 state_index: harness true' ($s.harness)

# T9 manifest
$s = Scope @('modules/x/manifest.json')
Assert 'T9 manifest: module_layout true' ($s.module_layout)

# T10 unknown non-ps1 -> docs_only
$s = Scope @('random.txt')
Assert 'T10 non-ps1 unknown: docs_only true' ($s.docs_only)
Assert 'T10 non-ps1 unknown: full_fallback false' (-not $s.full_fallback)

# T11 empty
$s = Scope @()
Assert 'T11 empty: all false' (-not ($s.harness -or $s.module_layout -or $s.targeted_tools -or $s.docs_only -or $s.full_fallback))

# T12 compat nested tool
$s = Scope @('modules/factory-tools/tools/foo.ps1')
Assert 'T12 nested tool: targeted_tools true' ($s.targeted_tools)
Assert 'T12 nested tool: full_fallback false' (-not $s.full_fallback)

# T13 CLI json smoke (single path)
$exe = (Get-Process -Id $PID | Select-Object -ExpandProperty Path)
$raw = & $exe -NoProfile -ExecutionPolicy Bypass -File $SelectorPath -Json -Paths 'tools/foo.ps1' 2>&1 | Out-String
Assert 'T13 CLI runs' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
$obj = $raw.Trim() | ConvertFrom-Json
Assert 'T13 CLI targeted_tools true' ($obj.targeted_tools -eq $true)
Assert 'T13 CLI docs_only false' ($obj.docs_only -eq $false)

# T13b CLI via stdin multi-path
$stdinInput = "tools/foo.ps1`nREADME.md"
$rawb = $stdinInput | & $exe -NoProfile -ExecutionPolicy Bypass -File $SelectorPath -Json 2>&1 | Out-String
Assert 'T13b stdin runs' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
$objb = $rawb.Trim() | ConvertFrom-Json
Assert 'T13b stdin targeted_tools true' ($objb.targeted_tools -eq $true)
Assert 'T13b stdin docs_only false' ($objb.docs_only -eq $false)

# T14 CLI pathfile
$work = Join-Path $env:TEMP ('selscope-' + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Path $work -Force | Out-Null
try {
    $pf = Join-Path $work 'paths.txt'
    "scripts/x.ps1" | Set-Content -LiteralPath $pf -Encoding UTF8
    $raw2 = & $exe -NoProfile -ExecutionPolicy Bypass -File $SelectorPath -PathFile $pf -Json 2>&1 | Out-String
    Assert 'T14 pathfile runs' ($LASTEXITCODE -eq 0) "exit=$LASTEXITCODE"
    $obj2 = $raw2.Trim() | ConvertFrom-Json
    Assert 'T14 pathfile full_fallback true' ($obj2.full_fallback -eq $true)
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output ''
Write-Output "Results: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
