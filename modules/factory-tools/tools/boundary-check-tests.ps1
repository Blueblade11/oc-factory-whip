<#
.SYNOPSIS
    Hermetic test suite for tools/boundary-check.ps1 (board task T067, phase 2;
    host-agnostic defaults + host profile: T353 / issue #434).

.DESCRIPTION
    Exercises the factory-agents / factory-core boundary check against
    TEMPORARY data only - no live config, no network, no machine-specific value,
    no host profile installed on the machine (all profile fixtures are synthetic
    and live under the temp work directory). Coverage:

      A  clean agent definitions pass
      B  injected `model:` frontmatter fails naming file + line
      C  the generic identifier defaults fail (credential token, loopback,
         private IPv4 ranges)
      D  generic wording passes; arbitrary host-like identity is NOT known
         without a host profile (nothing host-specific is hardcoded)
      E  file handling: agents/*.md default, module text vs binary, .git ignored
      F  fail-closed: missing root, missing explicit target, no target at all
      G  modules/factory-agents and modules/factory-core auto-included when present
      H  the repository's boundary is clean under the generic defaults
      I  doctor integration hook (-BoundaryRoot) reports PASS/FAIL
      J  host profile rules drive host-specific detection
      K  host profile validation fails closed (malformed/invalid profile)
      L  host profile resolution order (-HostProfilePath > env > default),
         -NoHostProfile, and explicit missing sources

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
function New-ProfileFile {
    # Synthetic host profile (never a real provider/model/endpoint): a JSON
    # object with the given identifier rules, written under the temp work dir.
    param([string]$Name, [object[]]$Rules)
    $path = Join-Path $work $Name
    $ruleJson = @($Rules | ForEach-Object {
        '    { "label": "' + $_.Label + '", "pattern": "' + $_.Pattern + '" }'
    }) -join ",`n"
    Write-TestFile $path ("{`n  `"schema`": 1,`n  `"identifierRules`": [`n" + $ruleJson + "`n  ]`n}")
    return $path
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
$r = Invoke-BoundaryCheck -Root $rootA -NoHostProfile
Assert 'A1 clean agents exit 0' ($r.ExitCode -eq 0)
Assert 'A2 clean agents no findings' (@($r.Findings).Count -eq 0)
Assert 'A3 clean agents one file scanned' (@($r.ScannedFiles).Count -eq 1)
Assert 'A4 clean root resolved' ($r.Root -eq [System.IO.Path]::GetFullPath($rootA))
Assert 'A5 no host profile loaded' ($null -eq $r.HostProfile)

# ===========================================================================
Write-Host 'B. injected model: frontmatter fails naming file + line'
$rootB = New-TestRoot 'model-key'
Write-TestFile (Join-Path $rootB 'agents\bad.md') (Join-Lines @('---', 'mode: subagent', 'model: foo/bar', '---', 'body'))
$r = Invoke-BoundaryCheck -Root $rootB -NoHostProfile
$mf = @($r.Findings | Where-Object { $_.Pattern -eq 'model:' })
Assert 'B1 model frontmatter fails (exit 1)' ($r.ExitCode -eq 1)
Assert 'B2 model finding reported once' ($mf.Count -eq 1)
Assert 'B3 model finding line 3' ($mf.Count -eq 1 -and $mf[0].Line -eq 3)
Assert 'B4 model finding path relative' ($mf.Count -eq 1 -and $mf[0].Path -eq 'agents/bad.md')

# ===========================================================================
Write-Host 'C. generic identifier defaults fail'
$cases = @(
    @{ Text = 'key file: api-key.txt';   Expect = @('api-key') },
    @{ Text = 'http://127.0.0.1/v1';     Expect = @('loopback') },
    @{ Text = 'http://10.1.2.3/v1';      Expect = @('private-ipv4') },
    @{ Text = 'http://172.20.0.5:9100';  Expect = @('private-ipv4') },
    @{ Text = 'http://192.168.1.10';     Expect = @('private-ipv4') }
)
$ci = 0
foreach ($c in $cases) {
    $ci++
    $rootC = New-TestRoot ("identifier-{0:D2}" -f $ci)
    Write-TestFile (Join-Path $rootC 'agents\probe.md') (Join-Lines @('---', 'mode: subagent', '---', ('Reference: ' + $c.Text)))
    $r = Invoke-BoundaryCheck -Root $rootC -NoHostProfile
    Assert ("C{0} '{1}' fails" -f $ci, $c.Text) ($r.ExitCode -eq 1)
    $got = Get-Patterns $r
    foreach ($e in $c.Expect) {
        Assert ("C{0} reports '{1}'" -f $ci, $e) ($got -contains $e)
    }
}

# ===========================================================================
Write-Host 'D. generic wording passes; no host-specific default knowledge'
$rootD = New-TestRoot 'generic'
Write-TestFile (Join-Path $rootD 'agents\generic.md') (Join-Lines @(
    'The session model is resolved from the active inference profile',
    'by the dispatch-time selector; fall back only along the ordered chain.',
    'A model name is never hard-coded here.',
    'Providers, endpoints, ports and key files are described generically.'
))
$r = Invoke-BoundaryCheck -Root $rootD -NoHostProfile
Assert 'D1 generic model/profile/selector wording passes' ($r.ExitCode -eq 0)
Assert 'D2 generic wording no findings' (@($r.Findings).Count -eq 0)

$rootD2 = New-TestRoot 'not-hardcoded'
Write-TestFile (Join-Path $rootD2 'agents\hostish.md') 'demo-provider/demo-model via http://203.0.113.10:4321/v1'
$r = Invoke-BoundaryCheck -Root $rootD2 -NoHostProfile
Assert 'D3 arbitrary host-like identity passes without a host profile' ($r.ExitCode -eq 0)
Assert 'D4 no findings for identity the shipped defaults do not know' (@($r.Findings).Count -eq 0)

$rootD3 = New-TestRoot 'not-private'
Write-TestFile (Join-Path $rootD3 'agents\public.md') 'public addresses only: http://172.15.0.1 http://203.0.113.20'
$r = Invoke-BoundaryCheck -Root $rootD3 -NoHostProfile
Assert 'D5 non-private addresses are not flagged' ($r.ExitCode -eq 0)

# ===========================================================================
Write-Host 'E. file handling (agents/*.md default, module text vs binary, .git ignored)'
$rootE = New-TestRoot 'file-handling'
Write-TestFile (Join-Path $rootE 'agents\notes.txt') '127.0.0.1'
$r = Invoke-BoundaryCheck -Root $rootE -NoHostProfile
Assert 'E1 agents/ default scans only *.md (txt ignored)' ($r.ExitCode -eq 0)
Assert 'E2 txt listed as skipped' (@($r.SkippedFiles) -contains 'agents/notes.txt')

$mod = Join-Path $rootE 'modules\factory-agents\agents'
Write-TestFile (Join-Path $mod 'clean.md') 'profile-driven wording only'
Write-TestBytes (Join-Path $mod 'blob.png') '127.0.0.1'
$r = Invoke-BoundaryCheck -Root $rootE -NoHostProfile
Assert 'E3 module binary file skipped' ($r.ExitCode -eq 0)
Assert 'E4 binary listed as skipped' (@($r.SkippedFiles) -contains 'modules/factory-agents/agents/blob.png')

Write-TestFile (Join-Path $mod 'leak.txt') 'endpoint: 127.0.0.1'
$r = Invoke-BoundaryCheck -Root $rootE -NoHostProfile
Assert 'E5 module text file scanned' ($r.ExitCode -eq 1)

Remove-Item -LiteralPath (Join-Path $mod 'leak.txt') -Force
Write-TestFile (Join-Path $rootE '.git\config') 'remote = 127.0.0.1'
$r = Invoke-BoundaryCheck -Root $rootE -NoHostProfile
Assert 'E6 .git tree ignored' ($r.ExitCode -eq 0)

# ===========================================================================
Write-Host 'F. fail-closed on missing/unusable targets'
$r = Invoke-BoundaryCheck -Root (Join-Path $work 'does-not-exist') -NoHostProfile
Assert 'F1 missing root fails closed (exit 2)' ($r.ExitCode -eq 2)
Assert 'F2 missing root error message' ((@($r.Errors) -join ' ') -match 'root path not found')

$rootF = New-TestRoot 'missing-target'
$r = Invoke-BoundaryCheck -Root $rootF -Paths @('agents\missing.md') -NoHostProfile
Assert 'F3 missing explicit target fails closed (exit 2)' ($r.ExitCode -eq 2)
Assert 'F4 missing target error names the path' ((@($r.Errors) -join ' ') -match 'missing\.md')

$empty = Join-Path $work 'empty-root'
New-Item -ItemType Directory -Force -Path $empty | Out-Null
$r = Invoke-BoundaryCheck -Root $empty -NoHostProfile
Assert 'F5 no boundary target fails closed (exit 2)' ($r.ExitCode -eq 2)

# ===========================================================================
Write-Host 'G. phase-3 module dirs auto-included when present'
$rootG = New-TestRoot 'modules-agents'
Write-TestFile (Join-Path $rootG 'modules\factory-agents\agents\violation.md') 'provider: 127.0.0.1'
$r = Invoke-BoundaryCheck -Root $rootG -NoHostProfile
Assert 'G1 modules/factory-agents auto-included' ($r.ExitCode -eq 1)
Assert 'G2 module violation path reported' ((@($r.Findings)[0].Path) -match '^modules/factory-agents/')

$rootG2 = New-TestRoot 'modules-core'
Write-TestFile (Join-Path $rootG2 'modules\factory-core\engine\readme.md') 'endpoint: http://10.9.8.7'
$r = Invoke-BoundaryCheck -Root $rootG2 -NoHostProfile
Assert 'G3 modules/factory-core auto-included' ($r.ExitCode -eq 1)

# ===========================================================================
Write-Host 'H. repository boundary is clean under the generic defaults'
$r = Invoke-BoundaryCheck -Root $repoRoot -NoHostProfile
Assert 'H1 repo boundary clean (exit 0)' ($r.ExitCode -eq 0) ((@($r.Findings | ForEach-Object { "$($_.Path):$($_.Line): $($_.Pattern)" })) -join '; ')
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
    # Keep the child hermetic: a never-matching profile, so no host profile that
    # happens to be installed on this machine can influence the result.
    $profileNever = New-ProfileFile 'profile-never.json' @(@{ Label = 'never-match'; Pattern = 'zzz-never-matches-zzz' })
    $savedProfileEnv = $env:OPENCODE_BOUNDARY_HOST_PROFILE
    $env:OPENCODE_BOUNDARY_HOST_PROFILE = $profileNever
    try {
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
    finally {
        $env:OPENCODE_BOUNDARY_HOST_PROFILE = $savedProfileEnv
    }
}

# ===========================================================================
Write-Host 'J. host profile rules drive host-specific detection'
$profileJ = New-ProfileFile 'profile-j.json' @(
    @{ Label = 'demo-provider'; Pattern = '(?i)demo-provider' },
    @{ Label = ':4321';         Pattern = ':4321' },
    @{ Label = 'demo-key';      Pattern = '(?i)demo-key' }
)

$rootJ = New-TestRoot 'host-rules'
Write-TestFile (Join-Path $rootJ 'agents\host.md') 'reference: demo-provider/demo-model'
$r = Invoke-BoundaryCheck -Root $rootJ -HostProfilePath $profileJ
$gotJ = Get-Patterns $r
Assert 'J1 profile rule makes host identity fail (exit 1)' ($r.ExitCode -eq 1)
Assert 'J2 profile rule label reported' ($gotJ -contains 'demo-provider')
Assert 'J3 resolved host profile reported' ($r.HostProfile -eq $profileJ)

$rootJ2 = New-TestRoot 'host-port'
Write-TestFile (Join-Path $rootJ2 'agents\port.md') 'endpoint: http://example.test:4321/v1'
$r = Invoke-BoundaryCheck -Root $rootJ2 -HostProfilePath $profileJ
Assert 'J4 profile endpoint/port rule reported' ((Get-Patterns $r) -contains ':4321')

$rootJ3 = New-TestRoot 'host-combined'
Write-TestFile (Join-Path $rootJ3 'agents\both.md') (Join-Lines @('key: api-key.txt', 'secret: demo-key.txt'))
$r = Invoke-BoundaryCheck -Root $rootJ3 -HostProfilePath $profileJ
$gotJ3 = Get-Patterns $r
Assert 'J5 profile rules extend the generic defaults' (($gotJ3 -contains 'api-key') -and ($gotJ3 -contains 'demo-key'))

$r = Invoke-BoundaryCheck -Root $rootJ -Paths @('agents\host.md') -HostProfilePath $profileJ
Assert 'J6 profile applies to explicit -Paths scans' (($r.ExitCode -eq 1) -and ((Get-Patterns $r) -contains 'demo-provider'))

# CLI plumbing: the host profile parameter reaches the check through the CLI block.
$hostExeJ = (Get-Process -Id $PID).Path
& $hostExeJ -NoProfile -ExecutionPolicy Bypass -File $boundaryScript -Root $rootJ -HostProfilePath $profileJ *> $null
Assert 'J7 CLI -HostProfilePath: exit 1 on host identity' ($LASTEXITCODE -eq 1)
& $hostExeJ -NoProfile -ExecutionPolicy Bypass -File $boundaryScript -Root $rootJ -NoHostProfile *> $null
Assert 'J8 CLI -NoHostProfile: exit 0 without host rules' ($LASTEXITCODE -eq 0)

# ===========================================================================
Write-Host 'K. host profile validation fails closed'
$rootK = New-TestRoot 'profile-invalid'
function Assert-ProfileError {
    param([string]$Name, [string]$Json, [string]$Expect, [string]$FileName)
    $p = Join-Path $work $FileName
    Write-TestFile $p $Json
    $res = Invoke-BoundaryCheck -Root $rootK -HostProfilePath $p
    Assert "$Name exit 2" ($res.ExitCode -eq 2) "exit=$($res.ExitCode) errors=$(@($res.Errors) -join '; ')"
    Assert "$Name error mentions '$Expect'" ((@($res.Errors) -join ' ') -match $Expect)
}
Assert-ProfileError -Name 'K1 empty file' -FileName 'bad-empty.json' -Json '' -Expect 'empty'
Assert-ProfileError -Name 'K2 malformed JSON' -FileName 'bad-json.json' -Json '{ not json' -Expect 'not valid JSON'
Assert-ProfileError -Name 'K3 non-object document' -FileName 'bad-array.json' -Json '[{"label":"a","pattern":"b"}]' -Expect 'must be a JSON object'
Assert-ProfileError -Name 'K4 unknown top-level key' -FileName 'bad-topkey.json' -Json '{"identifierRules":[{"label":"a","pattern":"b"}],"extra":1}' -Expect 'unknown key'
Assert-ProfileError -Name 'K5 unsupported schema' -FileName 'bad-schema.json' -Json '{"schema":2,"identifierRules":[{"label":"a","pattern":"b"}]}' -Expect 'schema'
Assert-ProfileError -Name 'K6 missing identifierRules' -FileName 'bad-norules.json' -Json '{"schema":1}' -Expect "must define 'identifierRules'"
Assert-ProfileError -Name 'K7 empty identifierRules' -FileName 'bad-emptyrules.json' -Json '{"identifierRules":[]}' -Expect 'at least one rule'
Assert-ProfileError -Name 'K8 rule not an object' -FileName 'bad-rulestr.json' -Json '{"identifierRules":["a"]}' -Expect 'must be JSON objects'
Assert-ProfileError -Name 'K9 rule unknown key' -FileName 'bad-rulekey.json' -Json '{"identifierRules":[{"label":"a","pattern":"b","extra":1}]}' -Expect 'unknown key'
Assert-ProfileError -Name 'K10 rule missing label' -FileName 'bad-nolabel.json' -Json '{"identifierRules":[{"pattern":"b"}]}' -Expect "'label'"
Assert-ProfileError -Name 'K11 rule missing pattern' -FileName 'bad-nopattern.json' -Json '{"identifierRules":[{"label":"a"}]}' -Expect "'pattern'"
Assert-ProfileError -Name 'K12 invalid regex' -FileName 'bad-regex.json' -Json '{"identifierRules":[{"label":"a","pattern":"("}]}' -Expect 'invalid regex'
Assert-ProfileError -Name 'K13 label wrong type' -FileName 'bad-labeltype.json' -Json '{"identifierRules":[{"label":7,"pattern":"b"}]}' -Expect "'label'"

$missingProfile = Join-Path $work 'profile-missing.json'
$r = Invoke-BoundaryCheck -Root $rootK -HostProfilePath $missingProfile
Assert 'K14 explicit missing profile fails closed (exit 2)' ($r.ExitCode -eq 2)
Assert 'K15 explicit missing profile error names the path' ((@($r.Errors) -join ' ') -match 'host profile not found')

# ===========================================================================
Write-Host 'L. host profile resolution order and -NoHostProfile'
$profileL1 = New-ProfileFile 'profile-env.json' @(@{ Label = 'env-rule'; Pattern = 'env-marker' })
$profileL2 = New-ProfileFile 'profile-param.json' @(@{ Label = 'param-rule'; Pattern = 'param-marker' })
$rootL = New-TestRoot 'resolution'
Write-TestFile (Join-Path $rootL 'agents\probe.md') 'env-marker and param-marker'

$savedProfileEnv = $env:OPENCODE_BOUNDARY_HOST_PROFILE
try {
    $env:OPENCODE_BOUNDARY_HOST_PROFILE = $profileL1
    $r = Invoke-BoundaryCheck -Root $rootL
    $gotL = Get-Patterns $r
    Assert 'L1 environment profile loaded' ($gotL -contains 'env-rule')
    Assert 'L2 environment profile path reported' ($r.HostProfile -eq $profileL1)

    $r = Invoke-BoundaryCheck -Root $rootL -HostProfilePath $profileL2
    $gotL = Get-Patterns $r
    Assert 'L3 explicit parameter wins over environment' (($gotL -contains 'param-rule') -and ($gotL -notcontains 'env-rule'))
    Assert 'L4 explicit parameter profile path reported' ($r.HostProfile -eq $profileL2)

    $r = Invoke-BoundaryCheck -Root $rootL -NoHostProfile
    Assert 'L5 -NoHostProfile ignores the environment profile (exit 0)' ($r.ExitCode -eq 0)
    Assert 'L6 -NoHostProfile reports no host profile' ($null -eq $r.HostProfile)

    $r = Invoke-BoundaryCheck -Root $rootL -HostProfilePath $profileL2 -NoHostProfile
    Assert 'L7 -NoHostProfile with -HostProfilePath fails closed (exit 2)' ($r.ExitCode -eq 2)
    Assert 'L8 conflict error reported' ((@($r.Errors) -join ' ') -match 'cannot be combined')

    $env:OPENCODE_BOUNDARY_HOST_PROFILE = $missingProfile
    $r = Invoke-BoundaryCheck -Root $rootL
    Assert 'L9 missing environment profile fails closed (exit 2)' ($r.ExitCode -eq 2)
    Assert 'L10 missing environment profile error names the path' ((@($r.Errors) -join ' ') -match 'host profile not found')
}
finally {
    $env:OPENCODE_BOUNDARY_HOST_PROFILE = $savedProfileEnv
}

# ===========================================================================
Remove-Item -LiteralPath $work -Recurse -Force
Write-Host ''
Write-Host ("Results: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
