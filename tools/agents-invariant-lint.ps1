#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic 0-token linter for the always-loaded AGENTS.md invariant
    contract (T1014 / #985).

.DESCRIPTION
    Converts prose invariants in config/AGENTS.md into mechanical checks:

      C1  config/AGENTS.md and modules/factory-config/config/AGENTS.md are
          byte-identical (root/module drift guard also covers this pair).
      I1-I8, L1  required rule phrases for each hard invariant and the loop
          are present, so deleting or weakening a rule line fails.
      C3  forbidden process-kill / gate-bypass phrasings are absent from the
          always-loaded AGENTS text.
      C4  any D-<n> decision-id references in AGENTS resolve to an entry
          heading in docs/DECISIONS.md or .harness/DECISIONS.md.
      C5  every .md basename named in AGENTS trigger lines resolves to a file
          in the repository.
      C6  mechanical hook files named in the enforcement table exist.
      C7  no shipped production .ps1 combines a process/service kill cmdlet
          with an inference-server identifier on the same line.

    Size budgets (global AGENTS.md 8000 bytes, DECISIONS.md, docs/**/*.md)
    and manifest digests are deliberately NOT duplicated here: use
    tools/context-budget-lint.ps1, tools/rules-token-audit.ps1 and
    tools/root-module-drift-guard.ps1 for those.

    Read-only; never calls a model, the network, or gh.

.PARAMETER Root
    Repository root (default: parent of tools/).

.PARAMETER AgentsPath
    Override the canonical AGENTS.md path (hermetic tests).

.PARAMETER MirrorPath
    Override the module mirror path (hermetic tests).

.PARAMETER SkipHooks
    Skip C6/C7 repo-hook and shipped-script checks (hermetic fixtures).

.PARAMETER Json
    Emit a single JSON object instead of human-readable lines.

.PARAMETER FailOnFindings
    T1014 follow-up: explicit fail-closed switch. Findings already exit 1 by
    default, so this switch is idempotent and exists for callers that want
    to state the contract in the command line. The CI advisory step passes
    -Advisory so it can burn in without failing the build.

.PARAMETER Advisory
    CI burn-in switch: on findings print the ADVISORY line and exit 0
    instead of the default exit 1. Ignored when -FailOnFindings is also
    passed (fail-closed wins). Never use for hermetic tests or the guard
    scripts; it exists for the advisory-first CI step only.

.EXAMPLE
    pwsh -NoProfile -File tools/agents-invariant-lint.ps1 -Root .

.EXAMPLE
    pwsh -NoProfile -File tools/agents-invariant-lint.ps1 -Root . -Json

.NOTES
    Exit codes: 0 = PASS, 1 = invariant violation, 2 = usage/IO error.
    Compatible with Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [string]$Root = '.',
    [string]$AgentsPath = '',
    [string]$MirrorPath = '',
    [switch]$SkipHooks,
    [switch]$Json,
    [switch]$FailOnFindings,
    [switch]$Advisory
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($Root) -or -not (Test-Path -LiteralPath $Root -PathType Container)) {
    Write-Output 'agents-invariant-lint: ERROR: root not found'
    exit 2
}
$rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')

function Resolve-InRoot {
    param([string]$Relative)
    return [System.IO.Path]::GetFullPath((Join-Path $rootFull $Relative))
}

if ([string]::IsNullOrWhiteSpace($AgentsPath)) { $AgentsPath = Resolve-InRoot 'config/AGENTS.md' }
if ([string]::IsNullOrWhiteSpace($MirrorPath)) { $MirrorPath = Resolve-InRoot 'modules/factory-config/config/AGENTS.md' }

$checks = New-Object 'System.Collections.Generic.List[object]'
function Add-Check {
    param([string]$Id, [string]$Name, [bool]$Ok, [string]$Detail)
    $checks.Add([pscustomobject]@{
        id     = $Id
        name   = $Name
        status = $(if ($Ok) { 'PASS' } else { 'FAIL' })
        detail = $Detail
    })
}

# C1: byte-identical canonical AGENTS.md and module mirror.
$c1Ok = $false
$c1Detail = 'missing file'
if ((Test-Path -LiteralPath $AgentsPath -PathType Leaf) -and (Test-Path -LiteralPath $MirrorPath -PathType Leaf)) {
    $aBytes = [System.IO.File]::ReadAllBytes($AgentsPath)
    $bBytes = [System.IO.File]::ReadAllBytes($MirrorPath)
    if ($aBytes.Length -ne $bBytes.Length) {
        $c1Detail = "size differs: $($aBytes.Length) vs $($bBytes.Length) bytes"
    }
    else {
        $differs = $false
        for ($i = 0; $i -lt $aBytes.Length; $i++) {
            if ($aBytes[$i] -ne $bBytes[$i]) { $differs = $true; break }
        }
        $c1Ok = -not $differs
        $c1Detail = $(if ($differs) { 'content differs' } else { "$($aBytes.Length) bytes identical" })
    }
}
else {
    $c1Detail = "canonical=$([bool](Test-Path -LiteralPath $AgentsPath -PathType Leaf)) mirror=$([bool](Test-Path -LiteralPath $MirrorPath -PathType Leaf))"
}
Add-Check -Id 'C1' -Name 'canonical AGENTS.md == module mirror' -Ok $c1Ok -Detail $c1Detail

$text = ''
if (Test-Path -LiteralPath $AgentsPath -PathType Leaf) {
    $text = [System.IO.File]::ReadAllText($AgentsPath)
}

# I1-I8, L1: required invariant phrases (case-insensitive).
$required = @(
    @{ id = 'I1'; name = 'no inference-server termination; API profile switch; one resident model'; patterns = @('never terminate inference-server processes', '/v1/load', '/v1/unload', 'one resident model') },
    @{ id = 'I2'; name = 'task state in files; failed work recorded'; patterns = @('Task state lives in files', 'failed work is recorded') },
    @{ id = 'I3'; name = 'stop-all interrupts every child; task-scoped stop is distinct'; patterns = @('Stop-all', 'interrupt EVERY child', 'task-scoped', '\.harness/tasks\.json') },
    @{ id = 'I4'; name = 'shift-left adopt/adapt -> issue + board task'; patterns = @('Shift-left', 'adopt/adapt recommendation', 'issue \+ board task') },
    @{ id = 'I5'; name = 'new project registered; Defender never stopped/disabled'; patterns = @('projects\.json', 'session\.move', 'Never stop/disable Defender services', 'windows-defender-guidance\.md') },
    @{ id = 'I6'; name = 'host safety overlays never deleted or weakened'; patterns = @('Host safety overlays', 'never delete or weaken an active overlay') },
    @{ id = 'I7'; name = 'owner lease; OWNER-CONFLICT stand down; gate never bypassed'; patterns = @('Owner lease', 'OPENCODE_SESSION_ID', 'owner -Action status', 'OWNER-CONFLICT', 'stand down', 'never bypassed') },
    # I8: lease-contention zero-token-idle rule (T1028 / #991, owner directive
    # 2026-12-30) + idle-TTL semantics (T1192/D1, issue #1208): the lease is an
    # idle time slice - wake-up is the release announcement OR idle expiry, and
    # idle expiry auto-acquires; a LIVE lease is still never force-handed off.
    @{ id = 'I8'; name = 'lease contention idle TTL: zero-token idle until release announcement or idle expiry; never re-acquire a live lease'; patterns = @('Lease contention', 'idle TTL', 'zero-token idle', 'no polling, no dispatches, no turns', 'Never re-acquire a lease the holder has not released', 'D-248', 'explicit release announcement', 'idle expiry', 'auto-acquires') },
    @{ id = 'L1'; name = 'loop: independent verifier; no self-verify/bypass; report'; patterns = @('independent `verifier`', 'no self-verify/bypass', 'harness\.ps1 report') }
)
foreach ($rule in $required) {
    $missing = @($rule.patterns | Where-Object { $text -notmatch $_ })
    $ok = ($missing.Count -eq 0)
    $detail = $(if ($ok) { 'all required phrases present' } else { 'missing: ' + ($missing -join ', ') })
    Add-Check -Id $rule.id -Name $rule.name -Ok $ok -Detail $detail
}

# C3: forbidden weakening / process-kill phrasing in AGENTS text.
$forbidden = @(
    'Stop-Process', 'taskkill', 'kill\s+-9',
    '(may|can|allowed to)\s+bypass',
    'self-verify\s+(is\s+)?allowed',
    '(permit|allow)\s+terminating\s+(basalt|inference)'
)
$hits = @($forbidden | Where-Object { $text -match $_ })
Add-Check -Id 'C3' -Name 'no forbidden kill/bypass phrasing in AGENTS' -Ok ($hits.Count -eq 0) -Detail $(if ($hits.Count -eq 0) { 'clean' } else { 'matched: ' + ($hits -join ', ') })

# C4: D-<n> decision-id references resolve to decision entry headings.
$decisionIds = @([regex]::Matches($text, '\bD-\d+\b') | ForEach-Object { $_.Value } | Select-Object -Unique)
$entryIds = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($rel in @('docs/DECISIONS.md', '.harness/DECISIONS.md')) {
    $p = Resolve-InRoot $rel
    if (Test-Path -LiteralPath $p -PathType Leaf) {
        foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText($p), '(?m)^##\s+(D-\d+)\b')) {
            [void]$entryIds.Add($m.Groups[1].Value)
        }
    }
}
$unresolved = @($decisionIds | Where-Object { -not $entryIds.Contains($_) })
Add-Check -Id 'C4' -Name 'decision-id references resolve' -Ok ($unresolved.Count -eq 0) -Detail $(if ($decisionIds.Count -eq 0) { 'no D-<n> references' } elseif ($unresolved.Count -eq 0) { "$($decisionIds.Count) resolved: $($decisionIds -join ', ')" } else { 'unresolved: ' + ($unresolved -join ', ') })

# C5: .md basenames named in AGENTS trigger lines resolve in the repo.
$triggerDocs = @()
$inTriggers = $false
foreach ($line in ($text -split "`r?`n")) {
    if ($line -match '^\*\*Triggers') { $inTriggers = $true; continue }
    if ($inTriggers -and $line -match '^\*\*') { break }
    if ($inTriggers -and $line -match '^\s*-\s') {
        $triggerDocs += @([regex]::Matches($line, '\b[A-Za-z0-9_-]+\.md\b') | ForEach-Object { $_.Value })
    }
}
$triggerDocs = @($triggerDocs | Select-Object -Unique)
$knownDocs = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($f in (Get-ChildItem -LiteralPath $rootFull -Recurse -File -Filter '*.md' -ErrorAction SilentlyContinue)) {
    [void]$knownDocs.Add($f.Name)
}
$missingDocs = @($triggerDocs | Where-Object { -not $knownDocs.Contains($_) })
Add-Check -Id 'C5' -Name 'trigger doc references resolve' -Ok ($missingDocs.Count -eq 0) -Detail $(if ($triggerDocs.Count -eq 0) { 'no trigger docs listed' } elseif ($missingDocs.Count -eq 0) { "$($triggerDocs.Count) resolved" } else { 'missing: ' + ($missingDocs -join ', ') })

if (-not $SkipHooks) {
    # C6: mechanical hook files behind the invariants exist.
    $hooks = @(
        'tools/context-budget-lint.ps1',
        'tools/rules-token-audit.ps1',
        'tools/root-module-drift-guard.ps1',
        'tools/basalt-residency-guard.ps1',
        'tools/config-edit-guard.ps1',
        'tools/dispatch-gate.ps1',
        'skills/harness-rules/SKILL.md',
        'docs/workflow/windows-defender-guidance.md'
    )
    $missingHooks = @($hooks | Where-Object { -not (Test-Path -LiteralPath (Resolve-InRoot $_) -PathType Leaf) })
    Add-Check -Id 'C6' -Name 'mechanical hook files exist' -Ok ($missingHooks.Count -eq 0) -Detail $(if ($missingHooks.Count -eq 0) { "$($hooks.Count) hooks present" } else { 'missing: ' + ($missingHooks -join ', ') })

    # C7: no shipped production .ps1 combines a kill cmdlet with an inference-server identifier.
    $killCmdlet = '(?i)\b(Stop-Process|taskkill|Stop-Service|Restart-Service|Set-Service)\b'
    $serverRef = '(?i)(Basalt-Ada|llama-swap|inference[- ]server|\b8080\b|WinDefend|Windows Defender)'
    $scriptFiles = @()
    foreach ($dir in @('tools', 'modules/factory-tools/tools')) {
        $d = Resolve-InRoot $dir
        if (Test-Path -LiteralPath $d -PathType Container) {
            $scriptFiles += @(Get-ChildItem -LiteralPath $d -File -Filter '*.ps1' -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -notlike '*-tests.ps1' } | ForEach-Object { $_.FullName })
        }
    }
    # C7 detection-only exemption (T1111 / #1087): the static forbidden-op
    # detector keeps forbidden cmdlet names only in literal pattern/regex
    # strings; it is not a kill call. Exact repo-relative paths only.
    $c7StaticDetectorExempt = @(
        'tools/defender-forbidden-op-guard.ps1'
    )
    $rootPrefix = $rootFull.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
    $offenders = @()
    foreach ($file in $scriptFiles) {
        $rel = $file
        if ($file.StartsWith($rootPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $rel = $file.Substring($rootPrefix.Length)
        }
        $relNorm = $rel.Replace('\', '/')
        if ($c7StaticDetectorExempt -contains $relNorm) { continue }
        $lines = @([System.IO.File]::ReadAllLines($file))
        for ($i = 0; $i -lt $lines.Length; $i++) {
            if ($lines[$i] -match $killCmdlet -and $lines[$i] -match $serverRef) {
                $offenders += ("${file}:$($i + 1)")
            }
        }
    }
    Add-Check -Id 'C7' -Name 'no shipped script kills inference server' -Ok ($offenders.Count -eq 0) -Detail $(if ($offenders.Count -eq 0) { "$($scriptFiles.Count) production scripts clean" } else { 'offenders: ' + ($offenders -join ', ') })
}

$failed = @($checks | Where-Object { $_.status -eq 'FAIL' })
$status = $(if ($failed.Count -eq 0) { 'PASS' } else { 'FAIL' })

if ($Json) {
    $out = [ordered]@{
        status = $status
        root   = $rootFull
        checks = $checks.ToArray()
    }
    Write-Output ($out | ConvertTo-Json -Depth 6)
}
else {
    Write-Host '[agents-invariant-lint] AGENTS.md invariant contract (read-only, 0 tokens)'
    foreach ($c in $checks) {
        Write-Host ('{0}  {1,-3} {2} - {3}' -f $c.status, $c.id, $c.name, $c.detail)
    }
    if ($status -eq 'PASS') { Write-Host "agents-invariant-lint: PASS ($($checks.Count) checks)" }
    else { Write-Host ("agents-invariant-lint: FAIL ($($failed.Count) of $($checks.Count) checks)") }
}

# T1014 follow-up: -FailOnFindings promotes the advisory default (exit 0 on
# findings) to fail-closed (exit 1). The JSON output above is unchanged; the
# switch only governs the process exit code.
if ($status -eq 'FAIL') {
    if ($Advisory -and -not $FailOnFindings) {
        # CI burn-in: report the finding via the ADVISORY line and exit 0.
        # In -Json mode the line goes to stderr so stdout stays valid JSON;
        # otherwise it goes to stdout (captured by the test pipeline).
        $advisoryMsg = "agents-invariant-lint: ADVISORY ($($failed.Count) of $($checks.Count) checks failed; pass -FailOnFindings to fail closed)"
        if ($Json) { [Console]::Error.WriteLine($advisoryMsg) } else { Write-Host $advisoryMsg }
        exit 0
    }
    exit 1
}
exit 0
