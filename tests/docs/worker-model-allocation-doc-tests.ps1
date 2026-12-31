<#
.SYNOPSIS
    Static documentation test for the search-delegation rule (T104 / #218).

.DESCRIPTION
    Guards docs/workflow/worker-model-allocation.md: the owner directive
    (2026-12-18) requires every search operation (websearch/webfetch,
    grep/glob, explore) to run in a subagent explicitly dispatched with the
    search-delegation model from the host adapter (T360 / #441), overriding the
    depth-based rotation for searches only. The rule is instruction-doc policy:
    no model identifier is added to agents/** or the engine (T067/Q-2 invariant,
    D-061).

    Run with either edition:
      pwsh tests/docs/worker-model-allocation-doc-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tests/docs/worker-model-allocation-doc-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$docPath = Join-Path (Join-Path (Join-Path $repoRoot 'docs') 'workflow') 'worker-model-allocation.md'
. (Join-Path (Join-Path $repoRoot 'tests') 'fixtures\host-adapter.ps1')
$hostAdapter = Get-HostTestAdapter -RepoRoot $repoRoot
$searchModel = [string]$hostAdapter.models.remoteFree

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

try {
    Assert 'doc exists' (Test-Path -LiteralPath $docPath) $docPath
    $text = ''
    if (Test-Path -LiteralPath $docPath) { $text = Get-Content -LiteralPath $docPath -Raw }

    # Isolate the search-delegation section so occurrences elsewhere in the doc
    # cannot satisfy a check.
    $section = ''
    $start = $text.IndexOf('## Search delegation')
    # T537/#703: doc merged the rule into the peak-price gate section as a bullet;
    # accept that location so content assertions remain enforced.
    if ($start -lt 0) { $start = $text.IndexOf('## DeepSeek peak-price gate') }
    if ($start -ge 0) {
        $lines = @($text.Substring($start) -split "`r?`n")
        $buf = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($i -gt 0 -and $lines[$i] -match '^## ') { break }
            $buf.Add($lines[$i])
        }
        $section = ($buf -join "`n")
    }

    Assert 'search-delegation section present' ($section.Length -gt 0)
    Assert 'section pins the search-delegation model' ($section -match [regex]::Escape($searchModel))
    Assert 'requires explicit subagent dispatch' ($section -match '(?i)explicitly dispatched')
    Assert 'covers websearch' ($section -match '`websearch`')
    Assert 'covers webfetch' ($section -match '`webfetch`')
    Assert 'covers grep' ($section -match '`grep`')
    Assert 'covers glob' ($section -match '`glob`')
    Assert 'covers explore' ($section -match '`explore`')
    Assert 'states the narrow precedence override' ($section -match '(?i)narrow override')
    # wording drift allowed (#703/T537): accept equivalent 'swap rules still apply' phrasing
    Assert 'keeps rate-limit fallback policy' (($section -match '(?i)rate-limit policy below still applies') -or ($section -match '(?i)rate-limit swap rules still apply'))
    Assert 'states evidence expectations' (($section -match '(?i)session\s*ID') -and ($section -match '(?i)artifact'))
}
finally {
    Write-Host ''
    Write-Host ("PASS={0} FAIL={1}" -f $script:pass, $script:fail)
}
if ($script:fail -gt 0) { exit 1 }
exit 0
