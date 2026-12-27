#Requires -Version 5.1
<#
.SYNOPSIS
    Config-drift check for the paid-token budget settings (T918 / #835, T916 audit R1/R3).

.DESCRIPTION
    Read-only, zero-inference guard that asserts the token-budget contract on a
    config template and (by default) the live OpenCode config:

      compaction.buffer      <= 10%     (was 30%: let paid prompts grow to 200-600k)
      compaction.keep.tokens <= 8000    (was 15000)
      tool_output.max_bytes  <= 8192    (was 20480)
      tool_output.max_lines  <= 150     (was 400)

    The template is expected to carry the tightened values. The live config is
    checked when it exists; a missing live config is skipped unless
    -RequireLive is passed (then it is a drift failure).

    The paid-model context cap (~180k) is a provider/model `limit.context` edit
    documented in docs/workflow/token-efficiency.md; the template stays
    provider-neutral so it cannot carry model pins.

.PARAMETER TemplatePath
    Repo config template. Default: <repo>/config/opencode.json.template.

.PARAMETER LiveConfigPath
    Live OpenCode config. Default: <user home>/.config/opencode/opencode.json.

.PARAMETER SkipLive
    Check only the repo template (hermetic/CI).

.PARAMETER RequireLive
    Treat a missing live config as drift instead of skipping it.

.PARAMETER Json
    Emit a single machine-readable JSON object.

.NOTES
    Exit codes: 0 = CLEAN, 1 = DRIFT, 2 = usage/read error.
    Windows PowerShell 5.1 and PowerShell 7 compatible.
#>
[CmdletBinding()]
param(
    [string]$TemplatePath = '',
    [string]$LiveConfigPath = '',
    [switch]$SkipLive,
    [switch]$RequireLive,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$script:MaxBufferPercent = 10.0
$script:MaxKeepTokens = 8000
$script:MaxBytes = 8192
$script:MaxLines = 150

function Get-Prop {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function ConvertTo-Percent {
    param($Value)
    if ($null -eq $Value) { return $null }
    $s = [string]$Value
    if ($s.Trim() -eq '') { return $null }
    if ($s.Trim().EndsWith('%')) {
        $n = 0.0
        if ([double]::TryParse($s.Trim().TrimEnd('%'), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { return $n }
        return $null
    }
    $n = 0.0
    if ([double]::TryParse($s.Trim(), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { return $n }
    return $null
}

$script:Checks = New-Object System.Collections.ArrayList
function Add-Check {
    param([string]$Target, [string]$Key, [string]$Rule, $Actual, [bool]$Ok)
    $null = $script:Checks.Add([pscustomobject]@{
        target   = $Target
        key      = $Key
        rule     = $Rule
        actual   = $Actual
        ok       = $Ok
    })
}

function Test-BudgetConfig {
    param([string]$Target, [string]$Path)
    $raw = Get-Content -LiteralPath $Path -Raw
    $doc = $raw | ConvertFrom-Json

    $compaction = Get-Prop $doc 'compaction'
    $bufferRaw = Get-Prop $compaction 'buffer'
    $bufferPct = ConvertTo-Percent $bufferRaw
    Add-Check $Target 'compaction.buffer' "<= $($script:MaxBufferPercent)%" ([string]$bufferRaw) (($null -ne $bufferPct) -and ($bufferPct -le $script:MaxBufferPercent))

    $keep = Get-Prop $compaction 'keep'
    $keepTokens = Get-Prop $keep 'tokens'
    $keepNum = $null
    if ($null -ne $keepTokens) { $keepNum = [double]$keepTokens }
    Add-Check $Target 'compaction.keep.tokens' "<= $($script:MaxKeepTokens)" ([string]$keepTokens) (($null -ne $keepNum) -and ($keepNum -le $script:MaxKeepTokens))

    $toolOutput = Get-Prop $doc 'tool_output'
    $maxBytes = Get-Prop $toolOutput 'max_bytes'
    $bytesNum = $null
    if ($null -ne $maxBytes) { $bytesNum = [double]$maxBytes }
    Add-Check $Target 'tool_output.max_bytes' "<= $($script:MaxBytes)" ([string]$maxBytes) (($null -ne $bytesNum) -and ($bytesNum -le $script:MaxBytes))

    $maxLines = Get-Prop $toolOutput 'max_lines'
    $linesNum = $null
    if ($null -ne $maxLines) { $linesNum = [double]$maxLines }
    Add-Check $Target 'tool_output.max_lines' "<= $($script:MaxLines)" ([string]$maxLines) (($null -ne $linesNum) -and ($linesNum -le $script:MaxLines))

    # Model limit invariant (T938 / #868): for any model entry declaring all
    # three of context/input/output, input + output must not exceed context.
    # Capped paid entries use input = context - output (180000 - 16384 = 163616).
    $modelTargets = New-Object System.Collections.ArrayList
    $providers = Get-Prop $doc 'providers'
    if ($null -ne $providers) {
        foreach ($provProp in $providers.PSObject.Properties) {
            $provName = $provProp.Name
            $models = Get-Prop $provProp.Value 'models'
            if ($null -eq $models) { continue }
            foreach ($modelProp in $models.PSObject.Properties) {
                $null = $modelTargets.Add(@{ Provider = $provName; Name = $modelProp.Name; Model = $modelProp.Value })
            }
        }
    }
    $topModels = Get-Prop $doc 'models'
    if ($null -ne $topModels) {
        foreach ($modelProp in $topModels.PSObject.Properties) {
            $null = $modelTargets.Add(@{ Provider = ''; Name = $modelProp.Name; Model = $modelProp.Value })
        }
    }
    foreach ($mt in $modelTargets) {
        $limit = Get-Prop $mt.Model 'limit'
        $ctx = Get-Prop $limit 'context'
        $inp = Get-Prop $limit 'input'
        $out = Get-Prop $limit 'output'
        if ($null -eq $ctx -or $null -eq $inp -or $null -eq $out) { continue }
        $ctxN = 0.0; $inpN = 0.0; $outN = 0.0
        [void][double]::TryParse([string]$ctx, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$ctxN)
        [void][double]::TryParse([string]$inp, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$inpN)
        [void][double]::TryParse([string]$out, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$outN)
        $sum = $inpN + $outN
        $ok = $sum -le $ctxN
        if ($mt.Provider) {
            $key = "providers.$($mt.Provider).models.$($mt.Name).limit"
        } else {
            $key = "models.$($mt.Name).limit"
        }
        $actual = "$inp + $out = $sum"
        Add-Check $Target $key 'input + output <= context' $actual $ok
    }
}

$skipped = New-Object System.Collections.ArrayList
$errors = New-Object System.Collections.ArrayList

if (-not $TemplatePath) {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    $TemplatePath = Join-Path (Join-Path $repoRoot 'config') 'opencode.json.template'
}
if (-not $LiveConfigPath) {
    $LiveConfigPath = Join-Path (Join-Path (Join-Path $env:USERPROFILE '.config') 'opencode') 'opencode.json'
}

if (-not (Test-Path -LiteralPath $TemplatePath -PathType Leaf)) {
    $msg = "template not found: $TemplatePath"
    if ($Json) { [pscustomobject]@{ verdict = 'ERROR'; error = $msg; checks = @() } | ConvertTo-Json -Depth 5 }
    else { [Console]::Error.WriteLine($msg) }
    exit 2
}

try {
    Test-BudgetConfig 'template' $TemplatePath
} catch {
    $msg = "template unreadable/invalid JSON: $($_.Exception.Message)"
    if ($Json) { [pscustomobject]@{ verdict = 'ERROR'; error = $msg; checks = @() } | ConvertTo-Json -Depth 5 }
    else { [Console]::Error.WriteLine($msg) }
    exit 2
}

if (-not $SkipLive) {
    if (Test-Path -LiteralPath $LiveConfigPath -PathType Leaf) {
        try {
            Test-BudgetConfig 'live' $LiveConfigPath
        } catch {
            if ($Json) { [pscustomobject]@{ verdict = 'ERROR'; error = "live config invalid JSON: $($_.Exception.Message)"; checks = @($script:Checks) } | ConvertTo-Json -Depth 5 }
            else { [Console]::Error.WriteLine("live config invalid JSON: $($_.Exception.Message)") }
            exit 2
        }
    }
    elseif ($RequireLive) {
        Add-Check 'live' '(config)' 'file exists' $LiveConfigPath $false
    }
    else {
        $null = $skipped.Add([pscustomobject]@{ target = 'live'; path = $LiveConfigPath; reason = 'not found' })
    }
}

$failed = @($script:Checks | Where-Object { -not $_.ok })
$verdict = 'CLEAN'
if ($failed.Count -gt 0) { $verdict = 'DRIFT' }

if ($Json) {
    [pscustomobject]@{
        verdict = $verdict
        checks  = @($script:Checks)
        skipped = @($skipped)
    } | ConvertTo-Json -Depth 6
}
else {
    Write-Output "token-budget-drift-check: $verdict"
    foreach ($c in $script:Checks) {
        $mark = 'PASS'
        if (-not $c.ok) { $mark = 'FAIL' }
        Write-Output ("  {0}  [{1}] {2} = {3} (rule {4})" -f $mark, $c.target, $c.key, $c.actual, $c.rule)
    }
    foreach ($s in $skipped) {
        Write-Output ("  SKIP  [{0}] {1} ({2})" -f $s.target, $s.path, $s.reason)
    }
}

if ($failed.Count -gt 0) { exit 1 }
exit 0
