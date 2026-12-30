#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/local-scoped-verify.ps1 (T1011 / issue #982).

.DESCRIPTION
    Builds a temp fixture repo with a stub scope selector and fixture suites,
    then exercises suite selection, pass/fail exit codes, ref-range mode and
    fail-closed behavior without touching the real repo or network.
#>
[CmdletBinding()]
param([string]$VerifierPath = '')

$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $VerifierPath) { $VerifierPath = Join-Path $scriptDir 'local-scoped-verify.ps1' }
if (-not (Test-Path -LiteralPath $VerifierPath -PathType Leaf)) {
    Write-Output "  FATAL  verifier not found: $VerifierPath"
    exit 2
}

$passed = 0
$failed = 0
function Assert([string]$name, [bool]$cond, [string]$detail = '') {
    if ($cond) { $script:passed++; Write-Output "  PASS  $name" }
    else { $script:failed++; Write-Output "  FAIL  $name $detail" }
}

$exe = (Get-Process -Id $PID | Select-Object -ExpandProperty Path)
$work = Join-Path $env:TEMP ('lsv-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
New-Item -ItemType Directory -Path $work -Force | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-Fixture([string]$Path, [string]$Content) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

$fixtureSuites = @(
    'tools/root-module-drift-guard.ps1',
    'tools/factory-modules.ps1',
    'tools/syntax-guard.ps1',
    'orchestration/harness/harness-tests.ps1',
    'tools/module-layout-tests.ps1',
    'tools/dispatch-queue-tests.ps1',
    'tools/dispatch-gate-tests.ps1',
    'tools/dispatch-turbo-tests.ps1',
    'tools/dispatch-gate-owner-tests.ps1',
    'tools/check.ps1'
)

try {
    # Stub selector: echoes configured scope JSON, optionally records received
    # path file and can simulate selector failure or invalid JSON.
    $selector = @'
param([string]$PathFile = '', [string[]]$Paths = @(), [switch]$Json)
$ErrorActionPreference = 'Stop'
if ($PathFile -and $env:LSV_PATHFILE_DUMP) {
    Copy-Item -LiteralPath $PathFile -Destination $env:LSV_PATHFILE_DUMP -Force
}
if ($env:LSV_SELECTOR_EXIT) { Write-Output 'selector-error'; exit ([int]$env:LSV_SELECTOR_EXIT) }
if ($env:LSV_SELECTOR_RAW) { Write-Output $env:LSV_SELECTOR_RAW; exit 0 }
if ($env:LSV_SCOPE_JSON) { Write-Output $env:LSV_SCOPE_JSON; exit 0 }
Write-Output '{"harness":false,"module_layout":false,"targeted_tools":false,"dispatch":false,"docs_only":true,"full_fallback":false}'
exit 0
'@
    Write-Fixture (Join-Path $work 'tools\select-ci-scope.ps1') $selector

    foreach ($rel in $fixtureSuites) {
        $name = [System.IO.Path]::GetFileNameWithoutExtension($rel)
        $body = @"
`$name = '$name'
if (`$env:LSV_RUN_LOG) { Add-Content -LiteralPath `$env:LSV_RUN_LOG -Value `$name }
if (`$env:LSV_FAIL_SUITE -eq `$name) { Write-Output "FIXTURE `$name FAIL"; exit 1 }
Write-Output "FIXTURE `$name OK"
exit 0
"@
        Write-Fixture (Join-Path $work $rel) $body
    }
    Write-Fixture (Join-Path $work 'tools\sample.ps1') "Write-Output 'fixture'`n"
    Write-Fixture (Join-Path $work 'docs\base.md') "# base`n"

    function Invoke-Verifier {
        param([string[]]$VerifierArgs, [hashtable]$EnvMap = @{})
        $saved = @{}
        foreach ($key in $EnvMap.Keys) {
            $saved[$key] = [Environment]::GetEnvironmentVariable($key)
            [Environment]::SetEnvironmentVariable($key, [string]$EnvMap[$key])
        }
        try {
            $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $VerifierPath -Root $work @VerifierArgs 2>&1 | Out-String
            return @{ Code = $LASTEXITCODE; Out = $out; Json = $(try { ($out.Trim() | ConvertFrom-Json -ErrorAction Stop) } catch { $null }) }
        } finally {
            foreach ($key in $EnvMap.Keys) {
                [Environment]::SetEnvironmentVariable($key, $saved[$key])
            }
        }
    }

    $docsScope = '{"harness":false,"module_layout":false,"targeted_tools":false,"dispatch":false,"docs_only":true,"full_fallback":false}'
    $toolScope = '{"harness":false,"module_layout":false,"targeted_tools":true,"dispatch":false,"docs_only":false,"full_fallback":false}'
    $fullScope = '{"harness":true,"module_layout":true,"targeted_tools":true,"dispatch":true,"docs_only":false,"full_fallback":true}'
    $noneScope = '{"harness":false,"module_layout":false,"targeted_tools":false,"dispatch":false,"docs_only":false,"full_fallback":false}'

    # T1 docs-only scope selection via CLI selector reuse.
    $dump1 = Join-Path $work 'dump1.txt'
    $r = Invoke-Verifier -VerifierArgs @('-Paths', 'docs/base.md,tools/sample.ps1', '-List', '-Json') `
        -EnvMap @{ LSV_SCOPE_JSON = $docsScope; LSV_PATHFILE_DUMP = $dump1 }
    $names = @($r.Json.suites | ForEach-Object { $_.name })
    Assert 'T1 exit 0' ($r.Code -eq 0) "exit=$($r.Code)"
    Assert 'T1 mode paths' ($r.Json.mode -eq 'paths')
    Assert 'T1 preflight selected' (($names -contains 'root-module-drift-guard') -and ($names -contains 'factory-modules-verify'))
    Assert 'T1 syntax guard on changed .ps1' ($names -contains 'syntax-guard: tools/sample.ps1') ($names -join ', ')
    Assert 'T1 no test suites for docs scope' (-not ($names | Where-Object { $_ -match 'harness-tests|module-layout-tests|dispatch-|targeted-tool' }))
    Assert 'T1 selector received changed paths' ((Get-Content -LiteralPath $dump1 -Raw) -match 'tools/sample.ps1')

    # T2 targeted_tools selects CI dispatch suites + targeted check.
    $r = Invoke-Verifier -VerifierArgs @('-Paths', 'tools/foo.ps1', '-List', '-Json') -EnvMap @{ LSV_SCOPE_JSON = $toolScope }
    $names = @($r.Json.suites | ForEach-Object { $_.name })
    Assert 'T2 dispatch + targeted selected' (($names -contains 'dispatch-queue-tests') -and ($names -contains 'dispatch-gate-owner-tests') -and ($names -contains 'targeted-tool-suites')) ($names -join ', ')
    Assert 'T2 harness/module tests skipped' (-not ($names -contains 'harness-tests') -and -not ($names -contains 'module-layout-tests'))
    Assert 'T2 suite count 7 (2 preflight + 4 dispatch + 1 targeted)' ($r.Json.total -eq 7) "total=$($r.Json.total)"

    # T3 full_fallback selects every suite.
    $r = Invoke-Verifier -VerifierArgs @('-Paths', 'unknown/foo.ps1', '-List', '-Json') -EnvMap @{ LSV_SCOPE_JSON = $fullScope }
    $names = @($r.Json.suites | ForEach-Object { $_.name })
    Assert 'T3 harness + module layout selected' (($names -contains 'harness-tests') -and ($names -contains 'module-layout-tests'))
    Assert 'T3 all suites selected' ($r.Json.total -eq 9) "total=$($r.Json.total)"

    # T4 execution pass (compact JSON summary + run log).
    $runLog = Join-Path $work 'run4.log'
    if (Test-Path -LiteralPath $runLog) { Remove-Item -LiteralPath $runLog -Force }
    $r = Invoke-Verifier -VerifierArgs @('-Paths', 'docs/base.md', '-Json') `
        -EnvMap @{ LSV_SCOPE_JSON = $docsScope; LSV_RUN_LOG = $runLog }
    $ran = @(Get-Content -LiteralPath $runLog)
    Assert 'T4 pass exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
    Assert 'T4 json ok true' ($r.Json.ok -eq $true)
    Assert 'T4 2 passed 0 failed' (($r.Json.passed -eq 2) -and ($r.Json.failed -eq 0))
    Assert 'T4 ran exact 2 suites' (($ran.Count -eq 2) -and ($ran -contains 'root-module-drift-guard') -and ($ran -contains 'factory-modules')) ($ran -join ',')

    # T5 execution failure: exit 1, summary includes failure and tail.
    $runLog = Join-Path $work 'run5.log'
    if (Test-Path -LiteralPath $runLog) { Remove-Item -LiteralPath $runLog -Force }
    $r = Invoke-Verifier -VerifierArgs @('-Paths', 'docs/base.md,tools/sample.ps1', '-Json') `
        -EnvMap @{ LSV_SCOPE_JSON = $docsScope; LSV_RUN_LOG = $runLog; LSV_FAIL_SUITE = 'factory-modules' }
    $failing = @($r.Json.suites | Where-Object { $_.status -eq 'FAIL' })
    Assert 'T5 fail exit 1' ($r.Code -eq 1) "exit=$($r.Code)"
    Assert 'T5 json ok false' ($r.Json.ok -eq $false)
    Assert 'T5 one failing suite reported' (($failing.Count -eq 1) -and ($failing[0].name -eq 'factory-modules-verify') -and ($failing[0].exit_code -eq 1))
    Assert 'T5 failure tail captured' (($failing.Count -eq 1) -and (($failing[0].tail -join ' ') -match 'FIXTURE factory-modules FAIL'))
    Assert 'T5 all suites still executed' (@(Get-Content -LiteralPath $runLog).Count -eq 3)

    # T6 missing selector -> fail closed, no suites executed.
    $runLog = Join-Path $work 'run6.log'
    if (Test-Path -LiteralPath $runLog) { Remove-Item -LiteralPath $runLog -Force }
    $r = Invoke-Verifier -VerifierArgs @('-Paths', 'docs/base.md', '-SelectorPath', (Join-Path $work 'tools\does-not-exist.ps1'), '-Json') `
        -EnvMap @{ LSV_RUN_LOG = $runLog }
    Assert 'T6 missing selector exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'T6 fail-closed error' ($r.Json.error -match 'scope selector not found')
    Assert 'T6 no suites executed' (-not (Test-Path -LiteralPath $runLog))

    # T7 failing selector -> fail closed.
    $runLog = Join-Path $work 'run7.log'
    if (Test-Path -LiteralPath $runLog) { Remove-Item -LiteralPath $runLog -Force }
    $r = Invoke-Verifier -VerifierArgs @('-Paths', 'docs/base.md', '-Json') `
        -EnvMap @{ LSV_SELECTOR_EXIT = '9'; LSV_RUN_LOG = $runLog }
    Assert 'T7 selector failure exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'T7 selector failure reported' ($r.Json.error -match 'scope selector failed')
    Assert 'T7 no suites executed' (-not (Test-Path -LiteralPath $runLog))

    # T8 invalid selector JSON -> fail closed.
    $r = Invoke-Verifier -VerifierArgs @('-Paths', 'docs/base.md', '-Json') -EnvMap @{ LSV_SELECTOR_RAW = 'not-json' }
    Assert 'T8 invalid JSON exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'T8 invalid JSON reported' ($r.Json.error -match 'valid JSON')

    # T9 all-false scope -> fail closed.
    $r = Invoke-Verifier -VerifierArgs @('-Paths', 'docs/base.md', '-Json') -EnvMap @{ LSV_SCOPE_JSON = $noneScope }
    Assert 'T9 empty scope exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'T9 empty scope reported' ($r.Json.error -match 'no active scope')

    # T10 empty change list -> fail closed.
    $r = Invoke-Verifier -VerifierArgs @('-Paths', '   ', '-Json') -EnvMap @{ LSV_SCOPE_JSON = $docsScope }
    Assert 'T10 empty changes exit 2' ($r.Code -eq 2) "exit=$($r.Code)"
    Assert 'T10 empty changes reported' ($r.Json.error -match 'no changed paths')

    # T11 ref-range mode against a real hermetic git fixture.
    $git = Get-Command 'git' -ErrorAction SilentlyContinue
    if (-not $git) {
        Assert 'T11 git available' $false 'git executable not found'
    } else {
        $gitArgs = @('-C', $work)
        & $git.Source @gitArgs init -q
        & $git.Source @gitArgs config user.email 'fixture@example.invalid'
        & $git.Source @gitArgs config user.name 'Fixture'
        & $git.Source @gitArgs config core.autocrlf false
        & $git.Source @gitArgs add -A
        & $git.Source @gitArgs commit -q -m 'base'
        & $git.Source @gitArgs update-ref 'refs/remotes/origin/main' 'HEAD'
        Write-Fixture (Join-Path $work 'docs\new.md') "# new`n"
        Write-Fixture (Join-Path $work 'tools\added.ps1') "Write-Output 'added'`n"
        & $git.Source @gitArgs add docs/new.md tools/added.ps1
        & $git.Source @gitArgs commit -q -m 'change'

        $r = Invoke-Verifier -VerifierArgs @('-Json', '-List') -EnvMap @{ LSV_SCOPE_JSON = $docsScope }
        $names = @($r.Json.suites | ForEach-Object { $_.name })
        Assert 'T11 ref-range default exit 0' ($r.Code -eq 0) "exit=$($r.Code) out=$($r.Out)"
        Assert 'T11 mode ref-range' ($r.Json.mode -eq 'ref-range' -and $r.Json.ref_range -eq 'origin/main..HEAD')
        Assert 'T11 changed paths from git' ((@($r.Json.changed_paths) -contains 'docs/new.md') -and (@($r.Json.changed_paths) -contains 'tools/added.ps1')) (@($r.Json.changed_paths) -join ',')
        Assert 'T11 syntax-guard step for added .ps1' ($names -contains 'syntax-guard: tools/added.ps1') ($names -join ',')
    }
} finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output ''
Write-Output "Results: $passed passed, $failed failed"
if ($failed -gt 0) { exit 1 }
exit 0
