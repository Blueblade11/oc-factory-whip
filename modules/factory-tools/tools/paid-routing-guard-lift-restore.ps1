#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic restore of the TEMPORARY vercel paid-guard lift (T1138, #1132).

.DESCRIPTION
    Owner directive 2026-12-31 (#1132) temporarily lifted
    vercel/deepseek/deepseek-v4.1-flash-1214 out of restricted_paid_models and
    into budget_exempt_models in docs/registries/worker-models/paid-routing-policy.json.
    The policy notes state the restore rule: when the UTC-day spend (daily_usd)
    is below daily_paid_budget_usd again, move the model back into
    restricted_paid_models and remove budget_exempt_models.

    This helper performs exactly that policy-shape restore (0-token, no LLM):

      - moves vercel/deepseek/deepseek-v4.1-flash-1214 back into
        restricted_paid_models (base-model dedupe; other restricted routes
        and their relative order are preserved)
      - removes the model from budget_exempt_models and drops the now-empty
        budget_exempt_models array
      - rewrites `notes` to the restored (non-TEMPORARY) state: the original
        T916 restricted-route rationale plus a RESTORED (T1138, #1132) sentence
      - validates the restored shape before writing (fail closed: no write on a
        policy that does not carry the lift)
      - atomic replace via temp file + Move-Item; a backup of the previous
        policy is written next to it (paid-routing-policy.json.bak-<utc>)
      - idempotent: a policy that already carries the restored shape reports
        changed=false and writes nothing

    It is NOT invoked automatically on the current policy. Restore is
    owner-triggered later: run this script once the UTC-day spend has settled
    below the daily paid cap (see paid-routing-guard.ps1 -Mode report).

    The guard itself (paid-routing-guard.ps1) and the selector
    (worker-model-select.ps1) already honour restricted_paid_models from the
    policy file, so restoring the policy re-enables the restricted guard
    without any code change elsewhere.

.PARAMETER PolicyPath
    Paid routing policy JSON path.
    Default: <RepoRoot>/docs/registries/worker-models/paid-routing-policy.json

.PARAMETER Root
    Repository root (default: derived from script location).

.PARAMETER Model
    Model id to restore (default: vercel/deepseek/deepseek-v4.1-flash-1214).
    Only that model is moved; every other restricted route is preserved.

.PARAMETER WhatIf
    Report the restore decision (shape it would write) without touching the
    file.

.PARAMETER Json
    Emit machine-readable JSON on stdout.

.PARAMETER Quiet
    Suppress the human summary line.

.OUTPUTS
    Exit codes: 0 = changed or already restored, 1 = error (policy missing /
    malformed / does not carry the lift).

.EXAMPLE
    pwsh modules/factory-tools/tools/paid-routing-guard-lift-restore.ps1 -WhatIf
    pwsh modules/factory-tools/tools/paid-routing-guard-lift-restore.ps1
#>
[CmdletBinding()]
param(
    [string]$PolicyPath = '',
    [string]$Root = '',
    [string]$Model = 'vercel/deepseek/deepseek-v4.1-flash-1214',
    [switch]$WhatIf,
    [switch]$Json,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'

function Resolve-RepoRoot {
    param([string]$From)
    if ($From) { return [System.IO.Path]::GetFullPath($From) }
    $here = $PSScriptRoot
    $candidates = @(
        (Join-Path $here '..\..\..'),
        (Join-Path $here '..\..'),
        (Join-Path $here '..')
    )
    foreach ($c in $candidates) {
        $rp = [System.IO.Path]::GetFullPath($c)
        if (Test-Path -LiteralPath (Join-Path $rp '.git')) { return $rp }
        if (Test-Path -LiteralPath (Join-Path $rp 'docs\registries\worker-models')) { return $rp }
    }
    return [System.IO.Path]::GetFullPath((Join-Path $here '..\..\..'))
}

function Get-BaseModelIdValue {
    param([string]$Value)
    if (-not $Value) { return '' }
    return (($Value -split '#')[0]).Trim()
}

function Get-PolicyStringList {
    # Read a JSON array property as a clean string list (empty when absent).
    param($Doc, [string]$Name)
    $out = New-Object System.Collections.Generic.List[string]
    $p = $Doc.PSObject.Properties[$Name]
    if ($null -ne $p -and $null -ne $p.Value) {
        foreach ($v in @($p.Value)) {
            $s = [string]$v
            if ($s) { $out.Add($s) }
        }
    }
    return @($out.ToArray())
}

function New-PolicyStringArray {
    # Return a [string[]] array whose ConvertTo-Json representation is always a
    # JSON array (a single-element array must not collapse to a scalar).
    param([string[]]$Values)
    $vals = @($Values | Where-Object { $_ })
    return ,([string[]]$vals)
}

function New-RestoredPolicy {
    # Pure transform: returns the restored policy object + a summary of what
    # changed. No IO here so tests and -WhatIf exercise the same logic.
    param($Doc, [string]$RestoredModel)

    $targetBase = Get-BaseModelIdValue $RestoredModel
    if (-not $targetBase) { throw 'model id to restore is empty' }

    $restricted = @(Get-PolicyStringList -Doc $Doc -Name 'restricted_paid_models')
    $exempt = @(Get-PolicyStringList -Doc $Doc -Name 'budget_exempt_models')

    $isRestricted = [bool](@($restricted | Where-Object { (Get-BaseModelIdValue $_) -eq $targetBase }).Count -gt 0)
    $isExempt = [bool](@($exempt | Where-Object { (Get-BaseModelIdValue $_) -eq $targetBase }).Count -gt 0)

    # Precondition: the enforcement escapes must be present. Target must not
    # be restricted and must be exempt; anything else is fail-closed.
    if ($isRestricted) {
        return [pscustomobject]@{
            changed = $false
            already_restored = $true
            policy = $Doc
            restricted = $restricted
            exempt = $exempt
            notes = [string]$Doc.notes
            reason = 'policy already carries the restored shape (model is restricted and not budget-exempt)'
        }
    }
    if (-not $isExempt) {
        throw "policy does not carry the TEMPORARY lift for '$RestoredModel': not in restricted_paid_models and not in budget_exempt_models; refusing to restore (fail closed)"
    }

    # 1. restricted_paid_models: restored target first (canonical pre-lift
    #    order), then every other restricted route in its existing order.
    #    Dedupe by base id; no entry is ever dropped.
    $newRestricted = New-Object System.Collections.Generic.List[string]
    $seen = @{}
    $newRestricted.Add($RestoredModel); $seen[$targetBase] = $true
    foreach ($m in @($restricted)) {
        $b = Get-BaseModelIdValue $m
        if (-not $b -or $seen.ContainsKey($b)) { continue }
        $newRestricted.Add($m); $seen[$b] = $true
    }

    # 2. drop the target from budget_exempt_models (other exemptions preserved)
    $newExempt = New-Object System.Collections.Generic.List[string]
    foreach ($m in @($exempt)) {
        if ((Get-BaseModelIdValue $m) -eq $targetBase) { continue }
        if ($newExempt -contains $m) { continue }
        $newExempt.Add($m)
    }

    # 3. notes: strip any prior TEMPORARY lift sentence, append the RESTORED marker.
    $baseNotes = [string]$Doc.notes
    $baseNotes = ($baseNotes -replace '\s*RESTORED \([^)]*\):.*$', '').Trim()
    $baseNotes = ($baseNotes -replace '\s*TEMPORARY \(owner directive 2026-12-31, #1132\):.*?(?:remove budget_exempt_models\.?)?\s*$', '').Trim()
    $restoredNote = "RESTORED (T1138, #1132): vercel/deepseek/deepseek-v4.1-flash-1214 is back in restricted_paid_models and removed from budget_exempt_models (temporary owner-directive lift ended)."
    $newNotes = if ($baseNotes) { "$baseNotes $restoredNote" } else { $restoredNote }

    # 4. rebuild the document preserving top-level field order; drop an
    #    emptied budget_exempt_models array (restore removes the property).
    $out = [ordered]@{}
    $propNames = @($Doc.PSObject.Properties | ForEach-Object { $_.Name })
    foreach ($name in $propNames) {
        if ($name -eq 'restricted_paid_models') {
            $out[$name] = New-PolicyStringArray -Values @($newRestricted.ToArray())
            continue
        }
        if ($name -eq 'budget_exempt_models') {
            if ($newExempt.Count -gt 0) { $out[$name] = New-PolicyStringArray -Values @($newExempt.ToArray()) }
            continue
        }
        if ($name -eq 'notes') {
            $out[$name] = $newNotes
            continue
        }
        $out[$name] = $Doc.PSObject.Properties[$name].Value
    }

    # validate restored shape before returning (fail closed)
    if (-not (@($out.restricted_paid_models) -contains $RestoredModel)) { throw "restore transform failed: '$RestoredModel' missing from restricted_paid_models" }
    if ($out.Contains('budget_exempt_models') -and (@($out.budget_exempt_models) -contains $RestoredModel)) { throw "restore transform failed: '$RestoredModel' still present in budget_exempt_models" }
    if ($newNotes -notmatch 'RESTORED \(T1138') { throw 'restore transform failed: notes lack the RESTORED marker' }

    return [pscustomobject]@{
        changed = $true
        already_restored = $false
        policy = $out
        restricted = @($newRestricted.ToArray())
        exempt = @($newExempt.ToArray())
        notes = $newNotes
        reason = 'restored the temporary lift (model moved to restricted_paid_models; budget_exempt_models cleared)'
    }
}

function Save-PolicyJson {
    # Atomic replace + backup. Deterministic JSON layout matching the existing
    # policy file (2-space indent, same property order as the rebuilt doc).
    param([string]$Path, $Policy)
    $dir = Split-Path -Parent $Path
    $stamp = [DateTimeOffset]::UtcNow.ToString('yyyyMMddTHHmmssZ')
    $backup = Join-Path $dir ("{0}.bak-{1}" -f (Split-Path -Leaf $Path), $stamp)
    Copy-Item -LiteralPath $Path -Destination $backup -Force
    $json = ($Policy | ConvertTo-Json -Depth 10) + "`n"
    $tmp = "$Path.tmp-$PID-$([Guid]::NewGuid().ToString('n'))"
    [System.IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
    return $backup
}

# --- main (only when executed directly; dot-sourcing exposes the transform) ---
if ($MyInvocation.InvocationName -eq '.') { return }

try {
    $repoRoot = Resolve-RepoRoot -From $Root
    if (-not $PolicyPath) { $PolicyPath = Join-Path $repoRoot 'docs\registries\worker-models\paid-routing-policy.json' }
    if (-not (Test-Path -LiteralPath $PolicyPath -PathType Leaf)) { throw "policy file not found: $PolicyPath" }
    $raw = [System.IO.File]::ReadAllText($PolicyPath)
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "policy file is empty: $PolicyPath" }
    $doc = $raw | ConvertFrom-Json
    $res = New-RestoredPolicy -Doc $doc -RestoredModel $Model
    $backupPath = $null
    if ($res.changed -and -not $WhatIf) {
        $backupPath = Save-PolicyJson -Path $PolicyPath -Policy $res.policy
    }
    $report = [ordered]@{
        mode = 'restore'
        ok = $true
        what_if = [bool]$WhatIf
        changed = [bool]($res.changed -and -not $WhatIf)
        would_change = [bool]$res.changed
        already_restored = [bool]$res.already_restored
        model = $Model
        policy_path = $PolicyPath
        backup_path = $backupPath
        restricted_paid_models = @($res.restricted)
        budget_exempt_models = @($res.exempt)
        notes_restored = ([string]$res.notes -match 'RESTORED \(')
        reason = $res.reason
    }
    if ($Json) {
        $report | ConvertTo-Json -Depth 10
    } elseif (-not $Quiet) {
        $state = if ($res.already_restored) { 'ALREADY-RESTORED' } elseif ($WhatIf) { 'WOULD-RESTORE' } else { 'RESTORED' }
        Write-Output ("paid-routing-guard-lift-restore: {0} | model={1} restricted=[{2}] exempt=[{3}] policy={4}" -f $state, $Model, (@($res.restricted) -join ','), (@($res.exempt) -join ','), $PolicyPath)
    }
    exit 0
} catch {
    $msg = $_.Exception.Message
    if ($Json) { ([ordered]@{ mode = 'restore'; ok = $false; error = $msg; policy_path = $PolicyPath }) | ConvertTo-Json -Depth 10 } else { Write-Error $msg }
    exit 1
}
