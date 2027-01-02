#Requires -Version 7.0
# tools/check.ps1 - the single repository check script (issue #211 / T099).
#
# Purpose: one script that both the harness verify process and CI call. It
# auto-discovers every self-test suite in the tree and runs each in a child
# pwsh (PowerShell 7) process. PowerShell 7 (pwsh) only (T400/#492). Any
# suite failure (or a suite host that cannot start) makes the whole script exit non-zero.
#
# Execution (issue #1287 rec 2): suites are hermetic child processes, so on
#   PS7+ they run in parallel via ForEach-Object -Parallel -ThrottleLimit 6.
#   Results are re-ordered into deterministic selection order before the
#   per-suite OK/FAIL lines and the summary are printed, so aggregation and
#   output order never depend on completion order.
#   (Legacy sequential fallback removed with PS5.1 support, T400/#492.)
#
# Modes:
#   (default)               discover and run every *-tests.ps1 suite under -Root.
#                           Discovery dedupes suites owned by dedicated CI jobs
#                           (issue #1287 rec 3): harness-tests.ps1 and the
#                           dispatch/merge-queue suites are excluded from the
#                           discovered/fallback set because selftest_ps7 and
#                           dispatch_ps7 already run them. Explicit -Suites and
#                           direct changed-file mapping still resolve and run
#                           them (dedupe applies to discovery only).
#   -ChangedFiles <paths>   map changed files to their matching *-tests.ps1 suites
#                           (space-separated or comma-separated path list, or a
#                           file containing one path per line; multiple bare
#                           values bind together - T1159/#1299). Unknown .ps1
#                           changes fall back to the full discovered set (fail
#                           closed).
#   -ChangedFilesPath <f>   point at a path file instead (one path per line).
#                           This is the CI hand-off for the `changes` job's
#                           changed-paths.txt artifact (issue #1287 rec 6): the
#                           artifact is optional input (a caller whose artifact
#                           is absent recomputes the diff itself), but when a
#                           path file IS given and cannot be read, check.ps1
#                           fails closed instead of silently selecting nothing.
#   -Suites <names>         run only the named suites (paths or bare names;
#                           space-separated or comma-separated - T1159/#1299).
#   -List                   print the selected suites and exit.
#   -FailFast               stop after the first failing suite (default OFF for
#                           full local runs; CI targeted_tool_tests enables it).
#                           Implies sequential execution: parallel dispatch
#                           cannot honour "stop before the next suite".
#   -SuiteTimeoutSec <n>    per-suite wall-clock cap in seconds (0 = unlimited,
#                           default). A timed-out suite fails closed (exit code
#                           124) and counts as a failure.
#
# Argument binding (T1159/#1299): every argument arrives in one catch-all and
#   is bound manually - extra bare tokens after -ChangedFiles/-Suites extend
#   those lists instead of silently binding positionally into -Root & friends;
#   unknown parameters, stray tokens and missing values fail closed.
#
# Preflight (deterministic, read-only, fails closed before any suite runs):
#   defender-forbidden-op-guard (always), then deployed-tools-drift-check
#   (T1112 / #1088, D-240) only when a deployed tools directory is configured:
#   -DeployedToolsDir <dir> or DEPLOYED_TOOLS_DIR / OPENCODE_DEPLOYED_TOOLS_DIR.
#   When no deployed directory is configured the drift preflight is skipped
#   explicitly (no host path is assumed).
#
# Usage:  pwsh -NoProfile -File tools/check.ps1 [-Root <repo>] [-ChangedFiles <paths|file>] [-ChangedFilesPath <file>] [-Suites <names>] [-DeployedToolsDir <dir>] [-List] [-Quiet] [-FailFast] [-SuiteTimeoutSec <n>]
# Exit:   0 = all selected suites passed (or none selected in changed mode);
#         1 = any failure, no suites found in full-discovery mode, or bad root.

param(
    # T1159/#1299: single catch-all. Every token (named and bare) arrives here
    # and is bound manually below, deterministically (PowerShell 7 only, T400/#492).
    # The previous CmdletBinding parameter signature could not support
    # the bare multi-value form (-ChangedFiles a b c / -Suites s1 s2): extra
    # bare tokens were silently bound positionally into unrelated parameters
    # ($Root, $ChangedFilesPath, ...), because ParameterAttribute offers no way
    # to disable positional binding and ValueFromRemainingArguments only sees
    # what positional binding left over.
    [Parameter(ValueFromRemainingArguments)]
    [string[]]$RestArgs = @()
)

$ErrorActionPreference = 'Stop'

# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
$quotingHelper = Join-Path $PSScriptRoot 'process-quoting.ps1'
. $quotingHelper

$Root = ''
$ChangedFiles = @()
$ChangedFilesPath = ''
$Suites = @()
$DeployedToolsDir = ''
$List = $false
$Quiet = $false
$FailFast = $false
$SuiteTimeoutSec = 0

$rest = @($RestArgs)
$argIndex = 0
$consuming = $null   # list parameter currently collecting bare tokens
$collected = 0       # values collected by $consuming so far
while ($argIndex -lt $rest.Count) {
    $tok = [string]$rest[$argIndex]
    $argIndex++
    if ($tok.Length -gt 1 -and $tok[0] -eq '-') {
        # A dash token closes any open bare-token collection.
        if ($consuming) {
            if ($collected -eq 0) {
                Write-Host "check: FAIL - missing argument for -$consuming"
                exit 1
            }
            $consuming = $null
        }
        $argName = $tok.Substring(1)
        $inlineValue = $null
        $hasInline = $false
        $colon = $argName.IndexOf(':')
        if ($colon -ge 0) {
            $inlineValue = $argName.Substring($colon + 1)
            $argName = $argName.Substring(0, $colon)
            $hasInline = $true
        }
        switch ($argName) {
            'Root' {
                if (-not $hasInline) {
                    if ($argIndex -ge $rest.Count) { Write-Host 'check: FAIL - missing argument for -Root'; exit 1 }
                    $inlineValue = [string]$rest[$argIndex]; $argIndex++
                }
                $Root = $inlineValue
            }
            'ChangedFilesPath' {
                if (-not $hasInline) {
                    if ($argIndex -ge $rest.Count) { Write-Host 'check: FAIL - missing argument for -ChangedFilesPath'; exit 1 }
                    $inlineValue = [string]$rest[$argIndex]; $argIndex++
                }
                $ChangedFilesPath = $inlineValue
            }
            'DeployedToolsDir' {
                if (-not $hasInline) {
                    if ($argIndex -ge $rest.Count) { Write-Host 'check: FAIL - missing argument for -DeployedToolsDir'; exit 1 }
                    $inlineValue = [string]$rest[$argIndex]; $argIndex++
                }
                $DeployedToolsDir = $inlineValue
            }
            'List' {
                if ($hasInline) { Write-Host 'check: FAIL - switch -List does not take a value'; exit 1 }
                $List = $true
            }
            'Quiet' {
                if ($hasInline) { Write-Host 'check: FAIL - switch -Quiet does not take a value'; exit 1 }
                $Quiet = $true
            }
            'FailFast' {
                if ($hasInline) { Write-Host 'check: FAIL - switch -FailFast does not take a value'; exit 1 }
                $FailFast = $true
            }
            'SuiteTimeoutSec' {
                if (-not $hasInline) {
                    if ($argIndex -ge $rest.Count) { Write-Host 'check: FAIL - missing argument for -SuiteTimeoutSec'; exit 1 }
                    $inlineValue = [string]$rest[$argIndex]; $argIndex++
                }
                $parsed = 0
                if (-not [int]::TryParse($inlineValue, [System.Globalization.NumberStyles]::Integer, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsed) -or $parsed -lt 0) {
                    Write-Host "check: FAIL - invalid -SuiteTimeoutSec value: $inlineValue"
                    exit 1
                }
                $SuiteTimeoutSec = $parsed
            }
            'ChangedFiles' {
                if ($hasInline) { $ChangedFiles = @($ChangedFiles) + @($inlineValue) }
                else { $consuming = 'ChangedFiles'; $collected = 0 }
            }
            'Suites' {
                if ($hasInline) { $Suites = @($Suites) + @($inlineValue) }
                else { $consuming = 'Suites'; $collected = 0 }
            }
            default {
                Write-Host "check: FAIL - unknown parameter: -$argName"
                exit 1
            }
        }
    } else {
        # Bare argument: extends the currently consuming list parameter, else stray.
        if ($consuming) {
            if ($consuming -eq 'ChangedFiles') { $ChangedFiles = @($ChangedFiles) + @($tok) }
            else { $Suites = @($Suites) + @($tok) }
            $collected++
        } else {
            Write-Host "check: FAIL - unexpected extra argument: $tok"
            exit 1
        }
    }
}
if ($consuming -and $collected -eq 0) {
    Write-Host "check: FAIL - missing argument for -$consuming"
    exit 1
}

if (-not $Root) {
    $Root = Split-Path -Parent $PSScriptRoot
}
if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    Write-Host "check: root not found: $Root"
    exit 1
}
$Root = (Resolve-Path -LiteralPath $Root).Path

# Quarantined suites (#703 / T537): pre-existing broken or env-dependent on bare runners.
# Class A (broken on origin/main at issue time): fixed/confirmed passing on current main
#   and REMOVED from quarantine in this PR (re-enabled):
#   - tests/docs/worker-model-allocation-doc-tests.ps1 (doc-section locator + wording drift)
#   - tools/async-dispatch-invariants-tests.ps1 (stale location-specific assertions; contract now in async-orchestration.md)
#   - tools/dispatch-telemetry-tests.ps1 (passes on current main)
#   - tools/project-policy-guard-tests.ps1 (C2 narrowed to project-specific rule/binary; global AGENTS now carries generic overlay pointer)
#   - tools/turbo-state-hygiene-tests.ps1 (passes on current main)
#   - tools/worker-dispatch-retry-tests.ps1 (passes on current main)
#   - tools/worker-model-allocation-tests.ps1 (passes on current main)
#   - tools/worker-model-availability-probe-tests.ps1 (passes on current main)
#   - tools/worker-rate-limit-check-tests.ps1 (passes on current main)
# Class B (proved hermetic on bare runner in #726 / T553):
$script:QuarantinedSuites = @()
# Fallback-discovery dedupe (issue #1287 rec 3): these suites are covered by
# dedicated CI jobs (selftest_ps7 runs harness-tests.ps1; dispatch_ps7 runs the
# dispatch/merge-queue suites below), so Get-CheckSuites excludes them from the
# discovered/fallback set instead of re-running them there. The exclusion is
# discovery-only: explicit -Suites and direct changed-file mapping still
# resolve and run them. Callers that need the complete set (name resolution)
# pass -ForResolve.
$script:DedupedDiscoverySuites = @(
    'orchestration/harness/harness-tests.ps1'
    'tools/dispatch-queue-tests.ps1'
    'tools/dispatch-gate-tests.ps1'
    'tools/dispatch-turbo-tests.ps1'
    'tools/dispatch-gate-owner-tests.ps1'
    'tools/swarm-queue-tests.ps1'
    'tools/merge-queue-tests.ps1'
)
function Get-CheckSuites {
    param([string]$Base, [switch]$ForResolve)
    $found = @()
    $engineSuite = Join-Path $Base 'orchestration\harness\harness-tests.ps1'
    if (Test-Path -LiteralPath $engineSuite -PathType Leaf) { $found += $engineSuite }
    foreach ($dir in @('tools', 'tests', 'skills')) {
        $scanDir = Join-Path $Base $dir
        if (Test-Path -LiteralPath $scanDir -PathType Container) {
            Get-ChildItem -LiteralPath $scanDir -Recurse -File -Filter '*-tests.ps1' -ErrorAction SilentlyContinue |
                ForEach-Object { $found += $_.FullName }
        }
    }
    $all = @($found | Sort-Object -Unique)
    if (-not $ForResolve) {
        $all = @($all | Where-Object {
            $rel = $_.Substring($Base.Length).TrimStart('\', '/') -replace '\\', '/'
            -not ($script:DedupedDiscoverySuites -contains $rel)
        })
    }
    return $all
}

function Resolve-SuitePath {
    param([string]$Base, [string]$Name)
    if ([System.IO.Path]::IsPathRooted($Name)) { return $Name }
    $candidate = Join-Path $Base $Name
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return (Resolve-Path -LiteralPath $candidate).Path }
    $all = @(Get-CheckSuites -Base $Base -ForResolve)
    $match = @($all | Where-Object { [System.IO.Path]::GetFileName($_) -ieq $Name }) | Select-Object -First 1
    if ($match) { return $match }
    return $candidate
}

function Test-SuiteRequiresPs7 {
    param([string]$Path)
    try { $lines = @(Get-Content -LiteralPath $Path -TotalCount 8 -ErrorAction Stop) } catch { return $false }
    foreach ($line in $lines) { if ($line -match '#Requires\s+-Version\s+7') { return $true } }
    return $false
}

function Get-SuiteHost {
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $cmd = Get-Command 'pwsh' -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
        $cmd = Get-Command 'pwsh.exe' -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
    } else {
        $winPs = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (Test-Path -LiteralPath $winPs) { return $winPs }
    }
    $cmd = Get-Command 'powershell.exe' -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return ''
}

function ConvertTo-ProcessArg {
    # CI(#8857ccd): quote one argument for a native child -ArgumentList string.
    # Empty -> '""'; no special chars -> as-is; otherwise escape backslashes
    # before quotes and double trailing backslashes, then wrap in quotes.
    param([string]$Arg)
    if ($null -eq $Arg -or $Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $escaped = $Arg -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Get-SuiteArgLine {
    # CI(#8857ccd): the child argument line for one suite, precomputed in the
    # parent scope so -Parallel runspaces (which cannot call parent functions)
    # can Start-Process with the identical, correctly quoted invocation.
    param([string]$SuitePath)
    return (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $SuitePath) | ForEach-Object { ConvertTo-ProcessArg $_ }) -join ' '
}

function Invoke-SuiteTimed {
    # CI(#8857ccd): run one suite as a child process with a wall-clock cap.
    # 0 = unlimited. A timed-out suite is killed, fails closed with exit code
    # 124 and counts as a failure.
    param([string]$Exe, [string]$SuitePath, [int]$TimeoutSec)
    $outFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    $argLine = Get-SuiteArgLine -SuitePath $SuitePath
    $proc = $null
    $timedOut = $false
    $code = 1
    $lines = @()
    try {
        $proc = Start-QuotedProcess -FilePath $Exe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $SuitePath) -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        if ($TimeoutSec -gt 0) {
            if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
                $timedOut = $true
                try { $proc.Kill($true) } catch { try { $proc.Kill() } catch { } }
                try { [void]$proc.WaitForExit(5000) } catch { }
            }
        }
        if (-not $timedOut) {
            $proc.WaitForExit()
            $code = [int]$proc.ExitCode
        } else {
            $code = 124
        }
        foreach ($f in @($outFile, $errFile)) {
            if (Test-Path -LiteralPath $f) {
                $raw = @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue)
                if ($raw.Count -gt 0) { $lines += $raw }
            }
        }
    } finally {
        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
    }
    return [pscustomobject]@{ ExitCode = $code; Output = @($lines); TimedOut = $timedOut }
}

function Get-ChangedPathList {
    param([string[]]$Paths, [string]$PathFile)
    $out = @()
    $candidates = @($Paths)
    if ($PathFile) { $candidates += $PathFile }
    foreach ($item in $candidates) {
        if ([string]::IsNullOrWhiteSpace($item)) { continue }
        $isPathFile = $false
        if ($PathFile -and $item -eq $PathFile -and (Test-Path -LiteralPath $item -PathType Leaf)) { $isPathFile = $true }
        elseif (Test-Path -LiteralPath $item -PathType Leaf) {
            $ext = [System.IO.Path]::GetExtension($item).ToLowerInvariant()
            if ($ext -in @('.txt', '.list')) { $isPathFile = $true }
        }
        if ($isPathFile) {
            $out += @(Get-Content -LiteralPath $item | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        } else {
            $out += $item
        }
    }
    $split = @()
    foreach ($o in $out) {
        # Split on comma and/or whitespace. Whitespace split is required because
        # PowerShell can coerce a [string[]] into one space-joined element when a
        # script is invoked in-process with an unknown named param captured by
        # ValueFromRemainingArguments (CI: -ChangedFiles $pathsArray). Comma-split
        # remains for the documented comma-joined form. Tokens containing embedded
        # whitespace are therefore not representable as a single path here; repo
        # paths are space-free.
        $hadWhitespaceCoercion = ($o -match '\s') -and ($o -match '[,/]') -and ($o -notmatch '[\r\n]')
        $parts = @($o -split '[,\s]+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($hadWhitespaceCoercion -and $parts.Count -gt 1) {
            # Visible warning (not fatal): signals the array-coercion shape was seen.
            Write-Host "check: WARN -ChangedFiles received a space-joined blob; split into $($parts.Count) path(s) (pass paths as separate args or a comma-joined string to avoid coercion)"
        }
        foreach ($part in $parts) {
            $t = $part.Trim()
            if ($t) { $split += $t }
        }
    }
    # Fail closed on unparseable blobs: a token that still contains whitespace
    # after split (should not happen) or is empty is ignored by the split above;
    # a non-empty original that yielded nothing is unparseable.
    $nonEmptyIn = @($out | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    if ($nonEmptyIn.Count -gt 0 -and $split.Count -eq 0) {
        throw "check: FAIL - ChangedFiles value(s) were unparseable (no path tokens after split)"
    }
    return @($split | Select-Object -Unique)
}

function Map-ChangedFilesToSuites {
    param([string]$Base, [string[]]$Changed)
    $mapped = @()
    $unknownPs1 = $false
    foreach ($raw in $Changed) {
        $p = $raw.Trim() -replace '\\', '/'
        while ($p.StartsWith('./')) { $p = $p.Substring(2) }
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        if ($p -like '*-tests.ps1') {
            $full = Join-Path $Base $p
            if (Test-Path -LiteralPath $full -PathType Leaf) { $mapped += (Resolve-Path -LiteralPath $full).Path }
            continue
        }
        if (-not $p.ToLowerInvariant().EndsWith('.ps1')) { continue }
        $dir = Split-Path -Parent $p
        $baseName = [System.IO.Path]::GetFileNameWithoutExtension($p)
        $testRel = if ($dir) { Join-Path $dir ($baseName + '-tests.ps1') } else { ($baseName + '-tests.ps1') }
        $testFull = Join-Path $Base $testRel
        if (Test-Path -LiteralPath $testFull -PathType Leaf) {
            $mapped += (Resolve-Path -LiteralPath $testFull).Path
        } else {
            $unknownPs1 = $true
        }
    }
    return @{ Suites = @($mapped | Sort-Object -Unique); UnknownPs1 = $unknownPs1 }
}

function Get-OrderedSuites {
    # Deterministic fail-fast ordering (issue #1405): suites directly targeted by
    # the changed-file mapping run FIRST (most likely to fail on the triggering
    # change), then remaining suites cheap-first by file size (bytes) so a red PR
    # surfaces in minutes rather than after the alphabet tail. Tie-break: relative
    # path (ordinal) for full determinism. No random/hash-of-time key.
    param(
        [string]$Base,
        [string[]]$Suites,
        [string[]]$PrioritySuites = @()
    )
    $prioSet = @{}
    foreach ($p in @($PrioritySuites)) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $prioSet[$p.ToLowerInvariant()] = $true
    }
    $decorated = @()
    foreach ($s in @($Suites)) {
        if ([string]::IsNullOrWhiteSpace($s)) { continue }
        $isPrio = $prioSet.ContainsKey($s.ToLowerInvariant())
        $len = [long]0
        try { $len = [long](Get-Item -LiteralPath $s -ErrorAction Stop).Length } catch { $len = [long]0 }
        $rel = $s
        if ($s.StartsWith($Base, [System.StringComparison]::OrdinalIgnoreCase)) {
            $rel = $s.Substring($Base.Length).TrimStart('\', '/')
        }
        $decorated += [pscustomobject]@{
            Path       = $s
            IsPriority = $isPrio
            Length     = $len
            Rel        = ($rel -replace '\\', '/')
        }
    }
    $ordered = @(
        $decorated |
            Sort-Object -Property @{ Expression = { if ($_.IsPriority) { 0 } else { 1 } } }, @{ Expression = { $_.Length } }, @{ Expression = { $_.Rel } } |
            ForEach-Object { $_.Path }
    )
    return @($ordered)
}

$mode = 'all'
$selectedSuites = @()
$fullFallback = $false

if ($Suites.Count -gt 0) {
    $mode = 'suites'
    # T1159/#1299: -Suites accepts the same comma/whitespace-joined form as -ChangedFiles.
    $suiteNames = @()
    foreach ($s in $Suites) {
        foreach ($part in ($s -split '[,\s]+')) {
            $t = $part.Trim()
            if ($t) { $suiteNames += $t }
        }
    }
    foreach ($s in $suiteNames) { $selectedSuites += (Resolve-SuitePath -Base $Root -Name $s) }
    $selectedSuites = @($selectedSuites | Sort-Object -Unique)
} elseif ($ChangedFiles.Count -gt 0 -or $ChangedFilesPath) {
    $mode = 'changed'
    # Issue #1287 rec 6: a given -ChangedFilesPath (e.g. the `changes` job's
    # changed-paths.txt artifact) must exist; fail closed rather than silently
    # selecting nothing. The artifact itself is optional at the caller level:
    # when it is absent the caller recomputes the diff and passes -ChangedFiles
    # instead (no silent fail-open here).
    if ($ChangedFilesPath -and -not (Test-Path -LiteralPath $ChangedFilesPath -PathType Leaf)) {
        Write-Host "check: FAIL - ChangedFilesPath not found: $ChangedFilesPath"
        exit 1
    }
    $changed = @(Get-ChangedPathList -Paths $ChangedFiles -PathFile $ChangedFilesPath)
    $map = Map-ChangedFilesToSuites -Base $Root -Changed $changed
    if ($map.UnknownPs1) {
        $fullFallback = $true
        $all = @(Get-CheckSuites -Base $Root)
        # Keep directly-mapped suites first even on fallback (fail-fast finds
        # regressions in the changed area before the rest of the fallback set).
        $selectedSuites = @(Get-OrderedSuites -Base $Root -Suites $all -PrioritySuites $map.Suites)
    } else {
        # Changed-mode: only mapped suites selected; order deterministically
        # (cheap-first, name tie-break) for fail-fast.
        $selectedSuites = @(Get-OrderedSuites -Base $Root -Suites $map.Suites -PrioritySuites $map.Suites)
    }
} else {
    $selectedSuites = @(Get-CheckSuites -Base $Root)
}

if ($List) {
    foreach ($s in $selectedSuites) { Write-Host ($s.Substring($Root.Length).TrimStart('\', '/')) }
    Write-Host "check: $($selectedSuites.Count) suite(s) selected"
    exit 0
}

if ($mode -eq 'all' -and $selectedSuites.Count -eq 0) {
    Write-Host 'check: FAIL - no test suites discovered'
    exit 1
}

# Apply quarantine (#703).
$filtered = @()
foreach ($s in $selectedSuites) {
    $rel = ($s.Substring($Root.Length).TrimStart('\', '/')) -replace '\\','/'
    if ($script:QuarantinedSuites -contains $rel) {
        Write-Host "QUARANTINED (#703): $rel - reason: see issue #703 / T537"
    } else { $filtered += $s }
}
$selectedSuites = @($filtered)

$hostExe = Get-SuiteHost
if (-not $hostExe) {
    Write-Host 'check: FAIL - no PowerShell host available to run suites'
    exit 1
}

# Preflight: deterministic AST forbidden-op guard (T1111 / #1087).
# Fail closed before running suites when a script contains a forbidden
# Defender stop/disable/reconfigure operation (D-239).
$forbiddenGuard = Join-Path $PSScriptRoot 'defender-forbidden-op-guard.ps1'
if (-not (Test-Path -LiteralPath $forbiddenGuard -PathType Leaf)) {
    Write-Host "check: FAIL preflight guard missing: $forbiddenGuard"
    exit 1
}
if (-not $Quiet) { Write-Host 'check: preflight defender-forbidden-op-guard' }
$preflightOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $forbiddenGuard -RepoRoot $Root 2>&1
$preflightCode = $LASTEXITCODE
if ($preflightCode -ne 0) {
    Write-Host "check: FAIL preflight defender-forbidden-op-guard (exit $preflightCode)"
    @($preflightOut | Where-Object { $_ } | Select-Object -Last 20) | ForEach-Object { Write-Host "    $_" }
    exit 1
}

# Preflight: deployed-tools drift guard (T1112 / #1088, D-240).
# Deterministic, read-only. Runs only when a deployed tools directory is
# configured via -DeployedToolsDir or the DEPLOYED_TOOLS_DIR /
# OPENCODE_DEPLOYED_TOOLS_DIR environment variables; otherwise it is skipped
# explicitly (no host path is assumed). When configured, any non-zero checker
# exit fails closed: 1 = drift (missing-in-deployed / hash-drift), 2 = usage/IO.
$driftDir = $DeployedToolsDir
if ([string]::IsNullOrWhiteSpace($driftDir)) {
    $driftDir = [Environment]::GetEnvironmentVariable('DEPLOYED_TOOLS_DIR')
    if ([string]::IsNullOrWhiteSpace($driftDir)) {
        $driftDir = [Environment]::GetEnvironmentVariable('OPENCODE_DEPLOYED_TOOLS_DIR')
    }
}
if ([string]::IsNullOrWhiteSpace($driftDir)) {
    if (-not $Quiet) { Write-Host 'check: preflight deployed-tools-drift skipped (DEPLOYED_TOOLS_DIR unset)' }
}
else {
    $driftChecker = Join-Path $PSScriptRoot 'deployed-tools-drift-check.ps1'
    if (-not (Test-Path -LiteralPath $driftChecker -PathType Leaf)) {
        Write-Host "check: FAIL preflight deployed-tools-drift checker missing: $driftChecker"
        exit 1
    }
    if (-not $Quiet) { Write-Host 'check: preflight deployed-tools-drift' }
    $driftOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $driftChecker -RepoRoot $Root -DeployedToolsDir $driftDir -VerifyHashes 2>&1
    $driftCode = $LASTEXITCODE
    if ($driftCode -ne 0) {
        Write-Host "check: FAIL preflight deployed-tools-drift (exit $driftCode)"
        @($driftOut | Where-Object { $_ } | Select-Object -Last 20) | ForEach-Object { Write-Host "    $_" }
        exit 1
    }
    if (-not $Quiet) {
        $driftSummary = @($driftOut | Where-Object { $_ -match '^SUMMARY ' } | Select-Object -Last 1)
        if ($driftSummary.Count -gt 0) { Write-Host "  OK  $($driftSummary[0])" }
        else { Write-Host '  OK  deployed-tools-drift clean' }
    }
}

# Preflight: global OpenCode config tamper guard (T1397 / #1410).
# Deterministic, zero-token, fail-closed when a host snapshot manifest exists.
# CI/fresh-env safe: if no manifest exists, SKIP with a clear note (the guard
# CLI itself remains fail-closed on missing manifest; only this wiring skips).
$gcGuard = Join-Path $PSScriptRoot 'global-config-tamper-guard.ps1'
$gcManifest = Join-Path $Root 'orchestration/state/global-config-snapshot/manifest.json'
if (-not (Test-Path -LiteralPath $gcGuard -PathType Leaf)) {
    Write-Host "check: FAIL preflight global-config-tamper-guard missing: $gcGuard"
    exit 1
}
if (-not (Test-Path -LiteralPath $gcManifest -PathType Leaf)) {
    if (-not $Quiet) { Write-Host "check: preflight global-config-tamper-guard skipped (no host snapshot manifest: $gcManifest)" }
} else {
    if (-not $Quiet) { Write-Host 'check: preflight global-config-tamper-guard' }
    $gcArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $gcGuard, '-Mode', 'check', '-ManifestPath', $gcManifest, '-SnapshotRoot', (Join-Path $Root 'orchestration/state/global-config-snapshot/files'), '-JournalPath', (Join-Path $Root 'orchestration/state/global-config-snapshot/journal.jsonl'))
    if (-not [string]::IsNullOrWhiteSpace($env:OPENCODE_GLOBAL_CONFIG_ROOT)) { $gcArgs += @('-ConfigRoot', $env:OPENCODE_GLOBAL_CONFIG_ROOT) }
    $gcOut = & $hostExe @gcArgs 2>&1
    $gcCode = $LASTEXITCODE
    if ($gcCode -ne 0) {
        Write-Host "check: FAIL preflight global-config-tamper-guard (exit $gcCode)"
        @($gcOut | Where-Object { $_ } | Select-Object -Last 30) | ForEach-Object { Write-Host "    $_" }
        exit 1
    }
    if (-not $Quiet) {
        $gcSummary = @($gcOut | Where-Object { $_ -match '^global-config-tamper-guard:' } | Select-Object -Last 1)
        if ($gcSummary.Count -gt 0) { Write-Host "  OK  $($gcSummary[0])" }
        else { Write-Host '  OK  global-config-tamper-guard clean' }
    }
}

$passed = 0
$failed = 0
$skipped = 0
$failedNames = @()

# T1397/#1410: sandbox USERPROFILE/HOME for suite child processes so a buggy
# test cannot clobber the real global OpenCode config. Minimal, separate area
# (env wrap around suite invocation) to avoid merge conflict with PR #1412.
$__origUserProfile = $env:USERPROFILE
$__origHome = $env:HOME
$__suiteSandboxHome = Join-Path ([IO.Path]::GetTempPath()) ('oc-check-home-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $__suiteSandboxHome -Force | Out-Null
$env:USERPROFILE = $__suiteSandboxHome
$env:HOME = $__suiteSandboxHome

# Build the execution plan in deterministic selection order. PS7-only suites
# are skipped (not run) when the invoking host is not PS7.
$plan = @()
$planIndex = 0
foreach ($suite in $selectedSuites) {
    $rel = $suite.Substring($Root.Length).TrimStart('\', '/')
    # T1161/#1029: both operands MUST be parenthesised. Unparenthesised, the
    # call parses in command mode and swallows the following -and/-ne tokens as
    # its own parameters (CommandParameterAst), so the whole condition
    # degenerates to the bare function result and PS7-only suites are wrongly
    # skipped on a PS7 host.
    if ((Test-SuiteRequiresPs7 -Path $suite) -and ($PSVersionTable.PSEdition -ne 'Core')) {
        $skipped++
        Write-Host "check: SKIP (PS7-only) $rel"
        continue
    }
    $plan += [pscustomobject]@{ Index = $planIndex; Rel = $rel; Path = $suite; ArgLine = (Get-SuiteArgLine -SuitePath $suite) }
    $planIndex++
}

# Run the suites (issue #1287 rec 2). On PS7+ the hermetic child-process suites
# run through ForEach-Object -Parallel (throttle 6); results carry their plan
# index so they can be re-sorted into deterministic selection order no matter
# which suite finishes first (deterministic plan-order re-sort).
# PowerShell 7 (pwsh) only (T400/#492); parallel dispatch is the default.
# aggregation (per-suite result lines printed in plan order).
# CI(#8857ccd): -FailFast forces the sequential path - parallel dispatch
# cannot honour "stop before the next suite starts".
$useParallel = ($PSVersionTable.PSEdition -eq 'Core') -and ($plan.Count -gt 1) -and (-not $FailFast)
$results = @()
$stoppedEarly = $false
if ($useParallel) {
    if (-not $Quiet) {
        foreach ($p in $plan) { Write-Host "check: running $($p.Rel)" }
    }
    $results = @(
        $plan |
            ForEach-Object -Parallel {
                . $using:quotingHelper
                $code = 0
                $timedOut = $false
                $output = @()
                if ($using:suiteTimeoutSec -gt 0) {
                    # CI(#8857ccd): wall-clock cap per suite; timed out -> kill,
                    # fail closed with exit code 124. ArgLine is precomputed in
                    # the parent (runspaces cannot call parent functions).
                    $outFile = [System.IO.Path]::GetTempFileName()
                    $errFile = [System.IO.Path]::GetTempFileName()
                    try {
                        $proc = Start-QuotedProcess -FilePath $using:hostExe -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $_.Path) -PassThru -NoNewWindow -RedirectStandardOutput $outFile -RedirectStandardError $errFile
                        if (-not $proc.WaitForExit($using:suiteTimeoutSec * 1000)) {
                            $timedOut = $true
                            try { $proc.Kill($true) } catch { try { $proc.Kill() } catch { } }
                            try { [void]$proc.WaitForExit(5000) } catch { }
                        }
                        if ($timedOut) { $code = 124 } else { $code = [int]$proc.ExitCode }
                        foreach ($f in @($outFile, $errFile)) {
                            if (Test-Path -LiteralPath $f) {
                                $raw = @(Get-Content -LiteralPath $f -ErrorAction SilentlyContinue)
                                if ($raw.Count -gt 0) { $output += $raw }
                            }
                        }
                    } finally {
                        Remove-Item -LiteralPath $outFile, $errFile -Force -ErrorAction SilentlyContinue
                    }
                } else {
                    $output = & $using:hostExe -NoProfile -ExecutionPolicy Bypass -File $_.Path 2>&1
                    $code = $LASTEXITCODE
                }
                # NOTE: no nested scriptblocks using $_ in here - automatic $_
                # binding inside nested pipelines of a -Parallel block proved
                # unreliable (empty lines); the explicit foreach below is the
                # deterministic form.
                $tail = @()
                foreach ($line in @($output)) {
                    if ($line) { $tail += [string]$line }
                }
                $tail = @($tail | Select-Object -Last 20)
                [pscustomobject]@{ Index = $_.Index; Rel = $_.Rel; Code = $code; TimedOut = $timedOut; Tail = $tail }
            } -ThrottleLimit 6 |
            Sort-Object -Property Index
    )
} else {
    foreach ($p in $plan) {
        if (-not $Quiet) { Write-Host "check: running $($p.Rel)" }
        $timedOut = $false
        if ($SuiteTimeoutSec -gt 0) {
            # CI(#8857ccd): per-suite wall-clock cap via the timed child helper.
            $res = Invoke-SuiteTimed -Exe $hostExe -SuitePath $p.Path -TimeoutSec $SuiteTimeoutSec
            $output = @($res.Output)
            $code = [int]$res.ExitCode
            $timedOut = [bool]$res.TimedOut
        } else {
            $output = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $p.Path 2>&1
            $code = $LASTEXITCODE
        }
        $tail = @()
        foreach ($line in @($output)) {
            if ($line) { $tail += [string]$line }
        }
        $tail = @($tail | Select-Object -Last 20)
        $results += [pscustomobject]@{ Index = $p.Index; Rel = $p.Rel; Code = $code; TimedOut = $timedOut; Tail = $tail }
        # CI(#8857ccd): fail-fast stops collection after the first failing suite.
        if ($FailFast -and $code -ne 0) { $stoppedEarly = $true; break }
    }
}

foreach ($r in $results) {
    if ($r.Code -eq 0 -and -not $r.TimedOut) {
        $passed++
        if (-not $Quiet) {
            $tail2 = @($r.Tail | Select-Object -Last 2)
            if ($tail2.Count -gt 0) { Write-Host "  OK  $($tail2 -join ' | ')" }
        }
    } else {
        $failed++
        $failedNames += $r.Rel
        if ($r.TimedOut) { Write-Host "  FAIL $($r.Rel) (timeout after $SuiteTimeoutSec s)" }
        else { Write-Host "  FAIL $($r.Rel) (exit $($r.Code))" }
        foreach ($line in $r.Tail) { Write-Host "    $line" }
    }
}

Write-Host "check: $passed passed, $failed failed, $skipped skipped ($($selectedSuites.Count) suites)"
if ($stoppedEarly) { Write-Host 'check: FAILFAST stopped after first failing suite' }

# T1397/#1410: restore sandboxed env.
$env:USERPROFILE = $__origUserProfile
$env:HOME = $__origHome
if ($__suiteSandboxHome -and (Test-Path -LiteralPath $__suiteSandboxHome)) {
    Remove-Item -LiteralPath $__suiteSandboxHome -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failed -gt 0) {
    Write-Host "check: FAILED suites: $($failedNames -join ', ')"
    exit 1
}
exit 0
