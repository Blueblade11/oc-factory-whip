#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/docs-drift-check.ps1 (T504 / #636, findings D2-D3).

.DESCRIPTION
    Builds minimal fixture repositories under TEMP (no repo files are written,
    no gh is invoked). Covers:
    - model ID boundary on trailing punctuation ('.' and '-') on both the
      README and catalog/selector extraction passes, plus genuine unknown IDs
    - engine verb boundary so verbs inside hyphenated words do not count
    - baseline CLEAN / MINOR verdicts and JSON report shape

    Run with either edition:
      pwsh -NoProfile -File tools/docs-drift-check-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/docs-drift-check-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$checker = Join-Path $scriptDir 'docs-drift-check.ps1'
if (-not (Test-Path -LiteralPath $checker -PathType Leaf)) {
    Write-Error "docs-drift-check.ps1 not found: $checker"
    exit 2
}

$repoRoot = Split-Path -Parent $scriptDir
. (Join-Path $repoRoot 'tests\fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$residentModel = [string]$hostAdapter.models.resident
$freeModel = [string]$hostAdapter.models.remoteFree
$remoteFallback = [string]$hostAdapter.models.remoteFallback
$unknownModel = ([string]$hostAdapter.providers.resident) + '/unknown-model'

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('docs-drift-check-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Write-File {
    param([string]$Path, [string]$Content)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

$engineStub = @'
Write-Output 'README drift-check fixture engine v1.2.3'
Write-Output '  init - initialise'
Write-Output '  add - add task'
Write-Output '  list - list tasks'
Write-Output '  report - report state'
'@

function New-Fixture {
    param(
        [string]$Name,
        [string]$ExtraReadme = '',
        [string]$ExtraSelector = '',
        $ReadmeOverride = $null
    )
    $root = Join-Path $work $Name
    Write-File (Join-Path $root 'modules\factory-core\manifest.json') '{"name":"factory-core","version":"1.0.0","schema":1,"kind":"core"}'
    Write-File (Join-Path $root 'modules\factory-core\engine\harness.ps1') $engineStub
    Write-File (Join-Path $root 'modules\factory-agents\manifest.json') '{"name":"factory-agents","version":"1.0.0","schema":1,"kind":"agents"}'
    Write-File (Join-Path $root 'modules\factory-agents\agents\writer.md') "---`nmodel: $residentModel`n---`n"
    Write-File (Join-Path $root 'modules\factory-config\template\opencode.json.template') ('{"model":"' + $residentModel + '"}')
    Write-File (Join-Path $root 'modules\factory-tools\tools\worker-model-select.ps1') ("# rotation: $residentModel, $freeModel`n" + $ExtraSelector)
    if ($null -eq $ReadmeOverride) {
        $readme = @"
# Fixture README

Canonical paths: modules/factory-core/engine, modules/factory-agents.
Live agent: writer. Engine version 1.2.3; verbs init, add, list, report.
Model: $residentModel.
$ExtraReadme
"@
    }
    else { $readme = $ReadmeOverride }
    Write-File (Join-Path $root 'README.md') $readme
    return $root
}

function Invoke-Checker {
    param([string]$Root)
    $out = (& $checker -Root $Root -Json 2>&1 | Out-String -Width 4096)
    $parsed = $null
    try { $parsed = $out | ConvertFrom-Json } catch { }
    return [pscustomobject]@{ Code = $LASTEXITCODE; Output = $out; Json = $parsed }
}

function Get-Kinds {
    param($Json)
    if ($null -eq $Json -or $null -eq $Json.findings) { return @() }
    return @($Json.findings | ForEach-Object { $_.kind })
}

try {
    Write-Host 'docs-drift-check tests (D2 model boundary, D3 verb boundary):'

    # --- A. baseline: sentence-period after a model ID must not be swallowed ---
    $base = New-Fixture 'baseline'
    $r = Invoke-Checker $base
    Assert 'A1 baseline clean exit 0' ($r.Code -eq 0) $r.Output
    Assert 'A2 baseline CLEAN verdict' ($null -ne $r.Json -and $r.Json.verdict -eq 'CLEAN') $r.Output
    Assert 'A3 baseline has no model-pin-drift' ((Get-Kinds $r.Json) -notcontains 'model-pin-drift') $r.Output

    # --- B. D2: trailing punctuation on README and catalog sides ---
    $dash = New-Fixture 'trailing-dash' -ExtraReadme ("Fallback: $freeModel-")
    $r = Invoke-Checker $dash
    Assert 'B1 trailing dash not swallowed from README model ID' ($r.Code -eq 0 -and (Get-Kinds $r.Json) -notcontains 'model-pin-drift') $r.Output

    $catPunct = New-Fixture 'catalog-punct' `
        -ExtraSelector ("# historical note: $remoteFallback.") `
        -ExtraReadme ('Escalation uses `' + $remoteFallback + '` only.')
    $r = Invoke-Checker $catPunct
    Assert 'B2 trailing period not swallowed from catalog model ID' ($r.Code -eq 0 -and (Get-Kinds $r.Json) -notcontains 'model-pin-drift') $r.Output

    $unknown = New-Fixture 'unknown-model' -ExtraReadme ("Legacy pin: $unknownModel. Retired.")
    $r = Invoke-Checker $unknown
    $msg = @($r.Json.findings | Where-Object { $_.kind -eq 'model-pin-drift' } | ForEach-Object { $_.message }) -join '; '
    Assert 'B3 genuinely unknown model still flagged' ($r.Code -eq 1 -and $msg -match [regex]::Escape($unknownModel) -and $msg -notmatch 'unknown-model\.') $r.Output

    # --- C. D3: verb name inside a hyphenated word is not a verb mention ---
    $hyphenReadme = @"
# Fixture README

Canonical paths: modules/factory-core/engine, modules/factory-agents.
Live agent: writer. Engine version 1.2.3.
Hyphenated only: pre-init-check, docs-drift-report.json, re-add-note, task-list-view.
Model: $residentModel.
"@
    $hyph = New-Fixture 'hyphen-verbs' -ReadmeOverride $hyphenReadme
    $r = Invoke-Checker $hyph
    $verbMsgs = @($r.Json.findings | Where-Object { $_.kind -eq 'verb-list' } | ForEach-Object { $_.message }) -join '; '
    Assert 'C1 verb-list flags all omitted verbs' ($r.Json.verdict -eq 'MINOR' -and $verbMsgs -match 'init' -and $verbMsgs -match 'add' -and $verbMsgs -match 'list' -and $verbMsgs -match 'report') $r.Output
    Assert 'C2 MINOR exit code is 0' ($r.Code -eq 0) $r.Output
    Assert 'C3 no false model-pin-drift' ((Get-Kinds $r.Json) -notcontains 'model-pin-drift') $r.Output
}
finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "RESULT: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
