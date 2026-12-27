#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/token-budget-drift-check.ps1 (T918 / #835).

.DESCRIPTION
    Builds fixture configs under TEMP (no repo or live config is written).
    Covers: clean template+live pass, each of the four budget thresholds
    drifting independently (buffer 30%, keep 15000, max_bytes 20480,
    max_lines 400), missing live config skipped vs -RequireLive failure,
    -SkipLive, JSON shape and missing-template usage error.

    Run with either edition:
      pwsh -NoProfile -File tools/token-budget-drift-check-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/token-budget-drift-check-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$checker = Join-Path $scriptDir 'token-budget-drift-check.ps1'
if (-not (Test-Path -LiteralPath $checker -PathType Leaf)) {
    Write-Error "token-budget-drift-check.ps1 not found: $checker"
    exit 2
}

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Host "  PASS  $Name" }
    else { $script:Fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$work = Join-Path $env:TEMP ('token-budget-drift-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Write-Fixture {
    param([string]$Name, [string]$Buffer = '10%', $Keep = 8000, $MaxBytes = 8192, $MaxLines = 150, [switch]$OmitToolOutput,
          $ModelContext = $null, $ModelInput = $null, $ModelOutput = $null,
          [string]$ModelName = 'm1', [string]$ProviderName = 'p1')
    $path = Join-Path $work $Name
    $compaction = [ordered]@{
        auto       = $true
        background = $true
        buffer     = $Buffer
        keep       = [ordered]@{ tokens = $Keep }
    }
    $doc = [ordered]@{
        '$schema'     = 'https://opencode.ai/config.json'
        default_agent = 'orchestrator'
        compaction    = $compaction
    }
    if (-not $OmitToolOutput) {
        $doc['tool_output'] = [ordered]@{ max_lines = $MaxLines; max_bytes = $MaxBytes }
    }
    if ($null -ne $ModelContext) {
        $doc['providers'] = [ordered]@{
            $ProviderName = [ordered]@{
                models = [ordered]@{
                    $ModelName = [ordered]@{
                        limit = [ordered]@{
                            context = [int]$ModelContext
                            input   = [int]$ModelInput
                            output  = [int]$ModelOutput
                        }
                    }
                }
            }
        }
    }
    [System.IO.File]::WriteAllText($path, ($doc | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

function Invoke-Checker {
    param([hashtable]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = (& $checker @Arguments 2>&1 | Out-String -Width 4096)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    $parsed = $null
    try { $parsed = $out | ConvertFrom-Json } catch { }
    return [pscustomobject]@{ Code = $code; Output = $out; Json = $parsed }
}

try {
    Write-Host 'token-budget-drift-check tests:'
    $cleanT = Write-Fixture 'clean-template.json'
    $cleanL = Write-Fixture 'clean-live.json'

    # A. clean pass (template + live)
    $r = Invoke-Checker @{ TemplatePath = $cleanT; LiveConfigPath = $cleanL; Json = $true }
    Assert 'A1 clean exit 0' ($r.Code -eq 0) $r.Output
    Assert 'A2 clean verdict CLEAN' ($null -ne $r.Json -and $r.Json.verdict -eq 'CLEAN') $r.Output
    Assert 'A3 clean has 8 checks (4 template + 4 live)' ($null -ne $r.Json -and @($r.Json.checks).Count -eq 8) $r.Output

    # B. each threshold drifting independently fails
    $cases = @(
        @{ Name = 'buffer30'; Args = @{ Buffer = '30%' }; Key = 'compaction.buffer' },
        @{ Name = 'keep15000'; Args = @{ Keep = 15000 }; Key = 'compaction.keep.tokens' },
        @{ Name = 'bytes20480'; Args = @{ MaxBytes = 20480 }; Key = 'tool_output.max_bytes' },
        @{ Name = 'lines400'; Args = @{ MaxLines = 400 }; Key = 'tool_output.max_lines' }
    )
    $idx = 0
    foreach ($case in $cases) {
        $idx++
        $fixtureArgs = $case.Args
        $t = Write-Fixture ("drift-$($case.Name).json") @fixtureArgs
        $r = Invoke-Checker @{ TemplatePath = $t; SkipLive = $true; Json = $true }
        $failedKeys = @()
        if ($null -ne $r.Json) { $failedKeys = @($r.Json.checks | Where-Object { -not $_.ok } | ForEach-Object { $_.key }) }
        Assert "B$idx $($case.Name) exits 1 and flags $($case.Key)" ($r.Code -eq 1 -and $r.Json.verdict -eq 'DRIFT' -and ($failedKeys -contains $case.Key)) $r.Output
    }

    $noTool = Write-Fixture 'no-tool-output.json' -OmitToolOutput
    $r = Invoke-Checker @{ TemplatePath = $noTool; SkipLive = $true; Json = $true }
    Assert 'B5 missing tool_output block flags both tool keys' ($r.Code -eq 1 -and @($r.Json.checks | Where-Object { -not $_.ok }).Count -eq 2) $r.Output

    # E. model limit invariant (input + output <= context)
    $validModel = Write-Fixture 'model-valid.json' -ModelContext 100 -ModelInput 70 -ModelOutput 20
    $r = Invoke-Checker @{ TemplatePath = $validModel; SkipLive = $true; Json = $true }
    $modelChecks = @($r.Json.checks | Where-Object { $_.key -like '*.limit' })
    Assert 'E1 valid model entry passes' ($r.Code -eq 0 -and $modelChecks.Count -eq 1 -and $modelChecks[0].ok) $r.Output

    $boundaryModel = Write-Fixture 'model-boundary.json' -ModelContext 100 -ModelInput 80 -ModelOutput 20
    $r = Invoke-Checker @{ TemplatePath = $boundaryModel; SkipLive = $true; Json = $true }
    $modelChecks = @($r.Json.checks | Where-Object { $_.key -like '*.limit' })
    Assert 'E2 boundary (input+output == context) passes' ($r.Code -eq 0 -and $modelChecks.Count -eq 1 -and $modelChecks[0].ok) $r.Output

    $violModel = Write-Fixture 'model-violation.json' -ModelContext 100 -ModelInput 90 -ModelOutput 20
    $r = Invoke-Checker @{ TemplatePath = $violModel; SkipLive = $true; Json = $true }
    $failedKeys = @()
    if ($null -ne $r.Json) { $failedKeys = @($r.Json.checks | Where-Object { -not $_.ok } | ForEach-Object { $_.key }) }
    Assert 'E3 violating model entry flagged' ($r.Code -eq 1 -and $r.Json.verdict -eq 'DRIFT' -and ($failedKeys | Where-Object { $_ -like '*.limit' }).Count -ge 1) $r.Output

    # top-level models shape also supported
    $topDoc = [ordered]@{
        '$schema' = 'https://opencode.ai/config.json'
        default_agent = 'orchestrator'
        compaction = [ordered]@{ auto = $true; background = $true; buffer = '10%'; keep = [ordered]@{ tokens = 8000 } }
        tool_output = [ordered]@{ max_lines = 150; max_bytes = 8192 }
        models = [ordered]@{
            'm2' = [ordered]@{ limit = [ordered]@{ context = 50; input = 40; output = 20 } }
        }
    }
    $topPath = Join-Path $work 'model-top.json'
    [System.IO.File]::WriteAllText($topPath, ($topDoc | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Checker @{ TemplatePath = $topPath; SkipLive = $true; Json = $true }
    Assert 'E4 top-level model violation flagged' ($r.Code -eq 1 -and @($r.Json.checks | Where-Object { -not $_.ok -and $_.key -like 'models.*.limit' }).Count -eq 1) $r.Output

    # C. live config presence modes
    $missingLive = Join-Path $work 'does-not-exist.json'
    $r = Invoke-Checker @{ TemplatePath = $cleanT; LiveConfigPath = $missingLive; Json = $true }
    Assert 'C1 missing live config skipped (exit 0)' ($r.Code -eq 0 -and @($r.Json.skipped).Count -eq 1) $r.Output
    $r = Invoke-Checker @{ TemplatePath = $cleanT; LiveConfigPath = $missingLive; RequireLive = $true; Json = $true }
    Assert 'C2 missing live config fails under -RequireLive' ($r.Code -eq 1 -and $r.Json.verdict -eq 'DRIFT') $r.Output
    $badLive = Write-Fixture 'bad-live.json' -Buffer '30%'
    $r = Invoke-Checker @{ TemplatePath = $cleanT; LiveConfigPath = $badLive; Json = $true }
    Assert 'C3 drifted live config fails' ($r.Code -eq 1 -and @($r.Json.checks | Where-Object { -not $_.ok -and $_.target -eq 'live' }).Count -eq 1) $r.Output

    # D. usage / unreadable input
    $r = Invoke-Checker @{ TemplatePath = (Join-Path $work 'nope.json'); SkipLive = $true }
    Assert 'D1 missing template exits 2' ($r.Code -eq 2) $r.Output
} finally {
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host "RESULT: $($script:Pass) passed, $($script:Fail) failed"
if ($script:Fail -gt 0) { exit 1 }
exit 0
