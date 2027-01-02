<#
.SYNOPSIS
    Static propagation test for the zero-token idle lease rule (T1028 / #991).

.DESCRIPTION
    Guards the owner directive (2026-12-30) as extended by the idle-TTL lease
    (T1192/D1, issue #1208): while another session holds the board lease, the
    waiting session goes zero-token idle (no polling, no dispatches, no turns);
    the wake-up signals are the holder's explicit release announcement OR the
    lease's idle expiry (an idle holder's lease auto-expires and the next
    mutation auto-acquires - no release announcement is required). A LIVE lease
    is never force-handed off and never re-acquired before idle expiry (D-248).

    The rule must be propagated consistently to:
      - config/AGENTS.md invariant 8 + the module mirror (byte-identical),
      - docs/workflow/harness-owner-lease.md (zero-token-idle section),
      - docs/workflow/dispatch-gate-monitor.md + dispatch-gate-sustained-hold.md
        (OWNER-CONFLICT is a stand-down, not a load HOLD),
      - skills/harness-rules (trigger row + events/lease-contention.md chain),
      - tools/dispatch-gate.ps1 (OWNER-CONFLICT verdict wording),
      - tools/agents-invariant-lint.ps1 (I8 pins the invariant in AGENTS text).

    Read-only and hermetic: no temp dirs, no model, no network. Run with either
    edition:
      pwsh -NoProfile -File tests/docs/lease-contention-doc-tests.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File tests/docs/lease-contention-doc-tests.ps1

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function Read-RepoText {
    param([string]$Relative)
    $full = Join-Path $repoRoot $Relative
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { return $null }
    return [System.IO.File]::ReadAllText($full)
}

try {
    Write-Host 'lease-contention-doc tests:'

    # A. Canonical config/AGENTS.md carries invariant 8 + the trigger pointer.
    $agents = Read-RepoText 'config/AGENTS.md'
    Assert 'A1 config/AGENTS.md present' ($null -ne $agents)
    if ($null -ne $agents) {
        Assert 'A2 invariant 8: lease contention rule present' (($agents -match 'Lease contention') -and ($agents -match 'zero-token idle'))
        Assert 'A3 invariant 8: no polling, no dispatches, no turns' ($agents -match 'no polling, no dispatches, no turns')
        Assert 'A4 invariant 8: never re-acquire an unreleased lease (D-248) + idle-TTL auto-acquire' (($agents -match 'Never re-acquire a lease the holder has not released') -and ($agents -match 'D-248') -and ($agents -match 'idle TTL') -and ($agents -match 'auto-acquires'))
        Assert 'A5 invariant 8: wake-up = explicit release announcement OR idle expiry' (($agents -match 'explicit release announcement') -and ($agents -match 'idle expiry'))
        Assert 'A6 trigger line routes OWNER-CONFLICT' (($agents -match 'lease OWNER-CONFLICT') -and ($agents -match 'harness-owner-lease\.md'))
    }

    # B. Module mirror is byte-identical to the canonical file.
    $canonBytes = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot 'config/AGENTS.md'))
    $mirrorBytes = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot 'modules/factory-config/config/AGENTS.md'))
    $identical = ($canonBytes.Length -eq $mirrorBytes.Length)
    if ($identical) {
        for ($i = 0; $i -lt $canonBytes.Length; $i++) {
            if ($canonBytes[$i] -ne $mirrorBytes[$i]) { $identical = $false; break }
        }
    }
    Assert 'B1 module mirror byte-identical' $identical

    # C. Owner-lease workflow doc carries the zero-token-idle section.
    $leaseDoc = Read-RepoText 'docs/workflow/harness-owner-lease.md'
    Assert 'C1 harness-owner-lease.md present' ($null -ne $leaseDoc)
    if ($null -ne $leaseDoc) {
        Assert 'C2 zero-token-idle section present' ($leaseDoc -match '## Zero-token idle on OWNER-CONFLICT')
        Assert 'C3 section: stand down, no in-turn re-poll' (($leaseDoc -match '(?i)stand down') -and ($leaseDoc -match '(?i)re-poll'))
        Assert 'C4 section: release announcement wake-up' ($leaseDoc -match '(?i)release announcement')
        Assert 'C5 section: D-248 never take over a live lease' ($leaseDoc -match 'D-248')
        Assert 'C6 section: mechanical watcher wait' ($leaseDoc -match 'dispatch-gate-watch\.ps1')
    }

    # D. Dispatch-gate docs state the OWNER-CONFLICT stand-down behaviour.
    foreach ($rel in @('docs/workflow/dispatch-gate-monitor.md', 'docs/workflow/dispatch-gate-sustained-hold.md')) {
        $txt = Read-RepoText $rel
        Assert "D ${rel}: OWNER-CONFLICT zero-token-idle note" (($null -ne $txt) -and ($txt -match 'OWNER-CONFLICT') -and ($txt -match 'zero-token idle') -and ($txt -match 'D-248'))
    }

    # E. harness-rules skill routes the event and the chunk carries the chain.
    $skill = Read-RepoText 'skills/harness-rules/SKILL.md'
    Assert 'E1 SKILL.md trigger row for lease contention' (($null -ne $skill) -and ($skill -match 'Lease contention') -and ($skill -match 'events/lease-contention\.md'))
    $chunk = Read-RepoText 'skills/harness-rules/events/lease-contention.md'
    Assert 'E2 lease-contention chunk present' ($null -ne $chunk)
    if ($null -ne $chunk) {
        Assert 'E3 chunk: zero-token idle + stand down' (($chunk -match 'zero-token idle') -and ($chunk -match 'Stand down'))
        Assert 'E4 chunk: no in-turn re-poll' ($chunk -match '(?i)re-poll')
        Assert 'E5 chunk: release announcement wake-up' ($chunk -match 'release announcement')
        Assert 'E6 chunk: D-248 never re-acquire' (($chunk -match 'D-248') -and ($chunk -match '(?i)never re-acquire'))
        Assert 'E7 chunk: mechanical watcher wait' ($chunk -match 'dispatch-gate-watch\.ps1')
    }

    # F. The gate's OWNER-CONFLICT verdict carries the stand-down wording
    #    (T1192/D5: idle-TTL semantics - an idle holder's lease auto-expires so
    #    no release announcement is required; a LIVE lease is still never
    #    force-handed off).
    $gate = Read-RepoText 'tools/dispatch-gate.ps1'
    Assert 'F1 gate stand-down wording present (idle TTL)' (($null -ne $gate) -and $gate.Contains('zero-token idle') -and $gate.Contains('idle TTL') -and $gate.Contains('auto-expires') -and $gate.Contains('D-248'))

    # G. The invariant lint pins the rule (I8) so weakening AGENTS text fails.
    $lint = Read-RepoText 'tools/agents-invariant-lint.ps1'
    Assert 'G1 agents-invariant-lint has I8 rule' (($null -ne $lint) -and ($lint -match "id = 'I8'") -and ($lint -match 'zero-token idle'))
}
finally {
    Write-Host ''
    Write-Host ("PASS={0} FAIL={1}" -f $script:pass, $script:fail)
}
if ($script:fail -gt 0) { exit 1 }
exit 0