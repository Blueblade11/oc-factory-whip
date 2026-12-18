<#
.SYNOPSIS
    Hermetic test suite for tools/boundary-check.ps1 (board task T067, phase 2).

.DESCRIPTION
    Exercises the factory-agents / factory-core boundary check against
    TEMPORARY data only - no live config, no network, no machine-specific value.
    Coverage:

      A  clean agent definitions pass
      B  injected `model:` frontmatter fails naming file + line
      C  every provider/model/endpoint/key-path identifier rule fails
      D  generic "model" / "profile" / "selector" wording passes
      E  file handling: agents/*.md default, module text vs binary, .git ignored
      F  fail-closed: missing root, missing explicit target, no target at all
      G  modules/factory-agents and modules/factory-core auto-included when present
      H  the repository's agents/ boundary is clean
      I  doctor integration hook (-BoundaryRoot) reports PASS/FAIL

    Run it with either edition:
      pwsh tools/boundary-check-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tools/boundary-check-tests.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration'))) {
    # module source layout: <repo>/modules/factory-tools/tools -> <repo>
    $repoRoot = Split-Path -Parent (Split-Path -Parent $repoRoot)
}
$boundaryScript = Join-Path $PSScriptRoot 'boundary-check.ps1'
if (-not (Test-Path -LiteralPath $boundaryScript)) { throw "boundary check script not found: $boundaryScript" }
. $boundaryScript

$work = Join-Path $env:TEMP ('opencode\boundary-check-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null
$utf8 = New-Object System.Text.UTF8Encoding($false)

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}
function New-TestRoot {
    # A temp root with an (empty) agents/ dir, like the repo boundary.
    param([string]$Name)
    $root = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path (Join-Path $root 'agents') | Out-Null
    return $root
}
function Write-TestFile {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Text, $utf8)
}
function Write-TestBytes {
    param([string]$Path, [string]$Text)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [System.IO.File]::WriteAllBytes($Path, [System.Text.Encoding]::ASCII.GetBytes($Text))
}
function Get-Patterns {
    param($Result)
    return @($Result.Findings | ForEach-Object { $_.Pattern })
}
function Join-Lines {
    param([string[]]$Lines)
    return ($Lines -join "`n")
}

# ===========================================================================
Write-Host 'A. clean agent definitions pass'
$rootA = New-TestRoot 'clean'
Write-TestFile (Join-Path $rootA 'agents\orchestrator.md') (Join-Lines @(
    '---',
    'description: "Orchestrator: harness coordinator."',
    'mode: all',
    'steps: 500',
    'color: "#e0a53d"',
    '---',
    '',
    'You are the ORCHESTRATOR. The session model comes from the active inference profile;',
    'the dispatch-time selector chooses the worker model and its ordered fallback chain.',
    'model selection is never pinned by hand.'
))
$r = Invoke-BoundaryCheck -Root $rootA
Assert 'A1 clean agents exit 0' ($r.ExitCode -eq 0)
Assert 'A2 clean agents no findings' (@($r.Findings).Count -eq 0)
Assert 'A3 clean agents one file scanned' (@($r.ScannedFiles).Count -eq 1)
Assert 'A4 clean root resolved' ($r.Root -eq [System.IO.Path]::GetFullPath($rootA))

# ===========================================================================
Write-Host 'B. injected model: frontmatter fails naming file + line'
$rootB = New-TestRoot 'model-key'
Write-TestFile (Join-Path $rootB 'agents\bad.md') (Join-Lines @('---', 'mode: subagent', 'model: foo/bar', '---', 'body'))
$r = Invoke-BoundaryCheck -Root $rootB
$mf = @($r.Findings | Where-Object { $_.Pattern -eq 'model:' })
Assert 'B1 model frontmatter fails (exit 1)' ($r.ExitCode -eq 1)
Assert 'B2 model finding reported once' ($mf.Count -eq 1)
Assert 'B3 model finding line 3' ($mf.Count -eq 1 -and $mf[0].Line -eq 3)
Assert 'B4 model finding path relative' ($mf.Count -eq 1 -and $mf[0].Path -eq 'agents/bad.md')

# ===========================================================================
Write-Host 'C. every identifier rule fails'
$cases = @(
    @{ Text = 'basalt/x';                     Expect = @('basalt') },
    @{ Text = 'opencode-go/beam-contributor'; Expect = @('opencode-go') },
    @{ Text = '127.0.0.1:8080';               Expect = @('127.0.0.1', ':8080') },
    @{ Text = 'DeepSeek';                     Expect = @('deepseek') },
    @{ Text = 'api-key';                      Expect = @('api-key') },
    @{ Text = 'qwen4-local';                  Expect = @('qwen4') },
    @{ Text = 'qwen3.5-4b';                   Expect = @('qwen3') },
    @{ Text = 'qwen35-worker';                Expect = @('qwen3', 'qwen35') },
    @{ Text = 'kimi-k3.1-pro';                Expect = @('kimi-k3') },
    @{ Text = 'llama-local/x';                Expect = @('llama-local') },
    @{ Text = 'llama-server';                 Expect = @('llama-server') },
    @{ Text = 'llama.cpp';                    Expect = @('llama.cpp') },
    @{ Text = 'http://10.0.0.18/v1';          Expect = @('10.0.0.') },
    @{ Text = 'http://host:8081/v1';          Expect = @(':8081') },
    @{ Text = 'http://host:8791';             Expect = @(':8791') },
    @{ Text = 'http://host:8090';             Expect = @(':8090') }
)
$ci = 0
foreach ($c in $cases) {
    $ci++
    $rootC = New-TestRoot ("identifier-{0:D2}" -f $ci)
    Write-TestFile (Join-Path $rootC 'agents\probe.md') (Join-Lines @('---', 'mode: subagent', '---', ('Reference: ' + $c.Text)))
    $r = Invoke-BoundaryCheck -Root $rootC
    Assert ("C{0} '{1}' fails" -f $ci, $c.Text) ($r.ExitCode -eq 1)
    $got = Get-Patterns $r
    foreach ($e in $c.Expect) {
        Assert ("C{0} reports '{1}'" -f $ci, $e) ($got -contains $e)
    }
}

# ===========================================================================
Write-Host 'D. generic model/profile/selector wording passes'
$rootD = New-TestRoot 'generic'
Write-TestFile (Join-Path $rootD 'agents\generic.md') (Join-Lines @(
    'The session model is resolved from the active inference profile',
    'by the dispatch-time selector; fall back only along the ordered chain.',
    'A model name is never hard-coded here.'
))
$r = Invoke-BoundaryCheck -Root $rootD
Assert 'D1 generic model/profile/selector wording passes' ($r.ExitCode -eq 0)
Assert 'D2 generic wording no findings' (@($r.Findings).Count -eq 0)

# ===========================================================================
Write-Host 'E. file handling (agents/*.md default, module text vs binary, .git ignored)'
$rootE = New-TestRoot 'file-handling'
Write-TestFile (Join-Path $rootE 'agents\notes.txt') 'basalt'
$r = Invoke-BoundaryCheck -Root $rootE
Assert 'E1 agents/ default scans only *.md (txt ignored)' ($r.ExitCode -eq 0)
Assert 'E2 txt listed as skipped' (@($r.SkippedFiles) -contains 'agents/notes.txt')

$mod = Join-Path $rootE 'modules\factory-agents\agents'
Write-TestFile (Join-Path $mod 'clean.md') 'profile-driven wording only'
Write-TestBytes (Join-Path $mod 'blob.png') 'basalt'
$r = Invoke-BoundaryCheck -Root $rootE
Assert 'E3 module binary file skipped' ($r.ExitCode -eq 0)
Assert 'E4 binary listed as skipped' (@($r.SkippedFiles) -contains 'modules/factory-agents/agents/blob.png')

Write-TestFile (Join-Path $mod 'leak.txt') 'endpoint: basalt'
$r = Invoke-BoundaryCheck -Root $rootE
Assert 'E5 module text file scanned' ($r.ExitCode -eq 1)

Remove-Item -LiteralPath (Join-Path $mod 'leak.txt') -Force
Write-TestFile (Join-Path $rootE '.git\config') 'remote = basalt'
$r = Invoke-BoundaryCheck -Root $rootE
Assert 'E6 .git tree ignored' ($r.ExitCode -eq 0)

# ===========================================================================
Write-Host 'F. fail-closed on missing/unusable targets'
$r = Invoke-BoundaryCheck -Root (Join-Path $work 'does-not-exist')
Assert 'F1 missing root fails closed (exit 2)' ($r.ExitCode -eq 2)
Assert 'F2 missing root error message' ((@($r.Errors) -join ' ') -match 'root path not found')

$rootF = New-TestRoot 'missing-target'
$r = Invoke-BoundaryCheck -Root $rootF -Paths @('agents\missing.md')
Assert 'F3 missing explicit target fails closed (exit 2)' ($r.ExitCode -eq 2)
Assert 'F4 missing target error names the path' ((@($r.Errors) -join ' ') -match 'missing\.md')

$empty = Join-Path $work 'empty-root'
New-Item -ItemType Directory -Force -Path $empty | Out-Null
$r = Invoke-BoundaryCheck -Root $empty
Assert 'F5 no boundary target fails closed (exit 2)' ($r.ExitCode -eq 2)

# ===========================================================================
Write-Host 'G. phase-3 module dirs auto-included when present'
$rootG = New-TestRoot 'modules-agents'
Write-TestFile (Join-Path $rootG 'modules\factory-agents\agents\violation.md') 'provider: basalt'
$r = Invoke-BoundaryCheck -Root $rootG
Assert 'G1 modules/factory-agents auto-included' ($r.ExitCode -eq 1)
Assert 'G2 module violation path reported' ((@($r.Findings)[0].Path) -match '^modules/factory-agents/')

$rootG2 = New-TestRoot 'modules-core'
Write-TestFile (Join-Path $rootG2 'modules\factory-core\engine\readme.md') 'endpoint: http://host:8080'
$r = Invoke-BoundaryCheck -Root $rootG2
Assert 'G3 modules/factory-core auto-included' ($r.ExitCode -eq 1)

# ===========================================================================
Write-Host 'H. repository agents/ boundary is clean'
$r = Invoke-BoundaryCheck -Root $repoRoot
Assert 'H1 repo boundary clean (exit 0)' ($r.ExitCode -eq 0)
Assert 'H2 repo boundary no findings' (@($r.Findings).Count -eq 0)

# ===========================================================================
Write-Host 'I. doctor integration hook (-BoundaryRoot)'
$doctor = Join-Path $repoRoot 'tools\doctor.ps1'
if (-not (Test-Path -LiteralPath $doctor)) {
    Assert 'I0 doctor.ps1 present' $false "not found: $doctor"
}
else {
    # Doctor ends with `exit`, so it must run in a child process.
    $hostExe = (Get-Process -Id $PID).Path
    $emptyLive = Join-Path $work 'live-empty'
    New-Item -ItemType Directory -Force -Path $emptyLive | Out-Null

    $rootViol = New-TestRoot 'doctor-violation'
    Write-TestFile (Join-Path $rootViol 'agents\bad.md') (Join-Lines @('---', 'model: foo/bar', '---'))
    $outViol = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $doctor -BoundaryRoot $rootViol -LiveDir $emptyLive 2>&1 | Out-String
    $codeViol = $LASTEXITCODE
    Assert 'I1 doctor boundary FAIL on violating root' ($outViol -match 'FAIL boundary check')
    Assert 'I2 doctor reports violating file:line' ($outViol -match 'agents/bad\.md:2: model:')
    Assert 'I3 doctor exits non-zero on boundary failure' ($codeViol -ne 0)

    $rootClean = New-TestRoot 'doctor-clean'
    Write-TestFile (Join-Path $rootClean 'agents\ok.md') (Join-Lines @('---', 'mode: subagent', '---', 'session model from profile'))
    $outClean = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $doctor -BoundaryRoot $rootClean -LiveDir $emptyLive 2>&1 | Out-String
    Assert 'I4 doctor boundary PASS on clean root' ($outClean -match 'OK\s+boundary check passed')
    Assert 'I5 doctor clean root has no boundary FAIL' ($outClean -notmatch 'FAIL boundary')
}

# ===========================================================================
Remove-Item -LiteralPath $work -Recurse -Force
Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
