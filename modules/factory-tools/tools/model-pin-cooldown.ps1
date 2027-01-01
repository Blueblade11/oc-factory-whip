#Requires -Version 5.1
<#
.SYNOPSIS
    Dot-source-only cooldown/quota state reader for model pins (T1147 / #1274).

.DESCRIPTION
    Shared helper consulted by the agent-model pin guard
    (tools/check-agent-model-pins.ps1) and by every model-pin writer that must
    refuse to re-pin a cooled-down / quota-exhausted model (T1147 / #1274).

    It reads the canonical worker cooldown registry:

        <repoRoot>/orchestration/state/worker-model-cooldown.json

    (gitignored runtime state, written by tools/worker-rate-limit-check.ps1 and
    read by tools/worker-model-select.ps1). Registry schema:

        models.<providerID/modelID>.cool_off_until          hard cooldown (ISO-8601 UTC)
        soft_backoffs.<providerID/modelID>.soft_backoff_until  soft backoff (ISO-8601 UTC)
        soft_backoffs.<providerID/modelID>.blocks_selection    optional, default $true

    Registry keys are full "providerID/modelID" strings - identical to the
    agents.<name>.model pin values in opencode.json. Pin matching is
    case-insensitive, mirroring the selector's cooldown hashtables
    (tools/worker-model-select.ps1, "rate-limit cooldown state" section).

    A pin is ACTIVE when:
      * models.<pin>.cool_off_until is in the future (hard cooldown), or
      * soft_backoffs.<pin>.soft_backoff_until is in the future AND
        blocks_selection is not $false (selection-blocking soft backoff).

    Invoke-PinCooldownGate wraps the check for writers: it returns a
    proceed / skip / refuse decision the caller must honour before writing any
    pin (skip = log + exit 0 deliberate no-op; refuse = fail closed, non-zero).

    Fail-closed semantics (T1147):
      * registry ABSENT -> no cooldown state recorded anywhere, so no pin can
        name a model with a recorded active cooldown: Status='absent',
        Active=$false. A fresh checkout has no runtime state; failing closed
        there would block every dispatch and every writer on a clean machine.
      * registry UNREADABLE (read error, malformed JSON, non-object root,
        empty file) -> Status='unreadable'. Callers MUST fail closed:
        the guard reports FAIL; writers refuse the write (exit 1).
      * registry OK -> per-pin Active / Kind ('hard'|'soft') / Until.

    This file is dot-source only: it defines functions, performs no I/O and
    exits nothing at load time.

.NOTES
    T1147 / #1274 (cooldown-aware pin guard + writers refusing cooling targets).
    #1248 owns RECORDING weekly-quota resets (resets-at parsing / clamp fix);
    this helper only CONSULTS the registry - it never writes it.
#>

function ConvertFrom-CooldownUtc {
    # ISO-8601 -> UTC DateTime ($null on unparseable input). Mirrors the
    # ConvertTo-UtcOrNull convention in tools/worker-rate-limit-check.ps1.
    param($Value)
    if (-not $Value) { return $null }
    try {
        if ($Value -is [datetime]) { return ([datetime]$Value).ToUniversalTime() }
        return [DateTime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    }
    catch { return $null }
}

function Resolve-ModelPinCooldownRegistryPath {
    # Canonical registry path: <repoRoot>/orchestration/state/worker-model-cooldown.json
    # (the same default tools/worker-rate-limit-check.ps1 and
    # tools/worker-model-select.ps1 derive). repoRoot is derived from this
    # helper's OWN location (modules/factory-tools/tools), so every checkout /
    # worktree resolves its own canonical state root.
    param([string]$Override = '')
    if (-not [string]::IsNullOrWhiteSpace($Override)) { return $Override }
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    return (Join-Path $repoRoot 'orchestration\state\worker-model-cooldown.json')
}

function Get-ModelPinCooldownState {
    <#
    .SYNOPSIS
        Reports the cooldown/quota state of one model pin against the worker
        cooldown registry. Never writes the registry; never exits.

    .DESCRIPTION
        Returns a pscustomobject with:
          Pin          - the pin string that was checked
          RegistryPath - the registry path actually consulted
          Status       - 'ok' | 'absent' | 'unreadable'
          Active       - $true only when Status='ok' AND the pin has an active
                         hard cooldown or selection-blocking soft backoff
          Kind         - 'hard' | 'soft' | '' (when not Active)
          Until        - UTC DateTime of the active record ($null when none)
          Reason       - human-readable detail (safe to log)

        Status='unreadable' means the registry exists but could not be parsed;
        callers MUST fail closed (treat unknown as unsafe), never as "not
        cooling".

    .PARAMETER Pin
        Full "providerID/modelID" pin string (as written in opencode.json
        agents.<name>.model values).

    .PARAMETER RegistryPath
        Optional explicit registry path. Empty => the canonical
        <repoRoot>/orchestration/state/worker-model-cooldown.json.

    .PARAMETER Now
        Optional UTC "now" for deterministic tests. Non-UTC values are
        normalized to UTC. Defaults to [datetime]::UtcNow.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Pin,
        [string]$RegistryPath = '',
        [datetime]$Now = [datetime]::UtcNow
    )

    $resolved = Resolve-ModelPinCooldownRegistryPath -Override $RegistryPath
    if ($Now.Kind -ne [System.DateTimeKind]::Utc) { $Now = $Now.ToUniversalTime() }

    if (-not (Test-Path -LiteralPath $resolved -PathType Leaf)) {
        return [pscustomobject]@{
            Pin          = $Pin
            RegistryPath = $resolved
            Status       = 'absent'
            Active       = $false
            Kind         = ''
            Until        = $null
            Reason       = 'cooldown registry absent - no cooldown state recorded'
        }
    }

    try { $raw = [System.IO.File]::ReadAllText($resolved) }
    catch {
        return [pscustomobject]@{
            Pin          = $Pin
            RegistryPath = $resolved
            Status       = 'unreadable'
            Active       = $false
            Kind         = ''
            Until        = $null
            Reason       = "cooldown registry unreadable: $($_.Exception.Message)"
        }
    }

    $obj = $null
    try { $obj = $raw | ConvertFrom-Json -ErrorAction Stop }
    catch {
        return [pscustomobject]@{
            Pin          = $Pin
            RegistryPath = $resolved
            Status       = 'unreadable'
            Active       = $false
            Kind         = ''
            Until        = $null
            Reason       = "cooldown registry is not valid JSON: $($_.Exception.Message)"
        }
    }
    if ($null -eq $obj -or $obj -isnot [pscustomobject]) {
        return [pscustomobject]@{
            Pin          = $Pin
            RegistryPath = $resolved
            Status       = 'unreadable'
            Active       = $false
            Kind         = ''
            Until        = $null
            Reason       = 'cooldown registry root is not a JSON object'
        }
    }

    $active = $false
    $kind = ''
    $until = $null
    $reason = 'no active cooldown recorded for this pin'

    # Hard cooldowns: models.<pin>.cool_off_until (quota-exhausted-until
    # instants are recorded here by tools/worker-rate-limit-check.ps1).
    if ($obj.models) {
        foreach ($p in @($obj.models.PSObject.Properties)) {
            if ($p.Name -ine $Pin) { continue }
            if (-not $p.Value -or -not $p.Value.PSObject.Properties['cool_off_until']) { continue }
            $u = ConvertFrom-CooldownUtc $p.Value.cool_off_until
            if ($u -and $u -gt $Now) {
                $active = $true
                $kind = 'hard'
                $until = $u
                $reason = "hard cooldown until $($u.ToString('yyyy-MM-ddTHH:mm:ssZ'))"
                break
            }
        }
    }

    # Selection-blocking soft backoffs: soft_backoffs.<pin>.soft_backoff_until
    # with blocks_selection defaulting to $true (same rule as the selector).
    if (-not $active -and $obj.soft_backoffs) {
        foreach ($p in @($obj.soft_backoffs.PSObject.Properties)) {
            if ($p.Name -ine $Pin) { continue }
            if (-not $p.Value -or -not $p.Value.PSObject.Properties['soft_backoff_until']) { continue }
            $blocks = $true
            if ($p.Value.PSObject.Properties['blocks_selection']) { $blocks = [bool]$p.Value.blocks_selection }
            if (-not $blocks) { continue }
            $sUntil = ConvertFrom-CooldownUtc $p.Value.soft_backoff_until
            if ($sUntil -and $sUntil -gt $Now) {
                $active = $true
                $kind = 'soft'
                $until = $sUntil
                $reason = "soft backoff (blocks_selection) until $($sUntil.ToString('yyyy-MM-ddTHH:mm:ssZ'))"
                break
            }
        }
    }

    return [pscustomobject]@{
        Pin          = $Pin
        RegistryPath = $resolved
        Status       = 'ok'
        Active       = [bool]$active
        Kind         = $kind
        Until        = $until
        Reason       = $reason
    }
}

function Test-ModelPinCooldown {
    <#
    .SYNOPSIS
        Boolean convenience wrapper around Get-ModelPinCooldownState.

    .DESCRIPTION
        Returns $true only when Status='ok' AND the pin has an active cooldown.
        THROWS when the registry is unreadable, so a caller can never silently
        treat unknown state as "not cooling" (fail closed, T1147/#1274).
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Pin,
        [string]$RegistryPath = '',
        [datetime]$Now = [datetime]::UtcNow
    )
    $state = Get-ModelPinCooldownState -Pin $Pin -RegistryPath $RegistryPath -Now $Now
    if ($state.Status -eq 'unreadable') {
        throw "cooldown registry unreadable ($($state.RegistryPath)): $($state.Reason) (fail closed)"
    }
    return [bool]$state.Active
}

function Invoke-PinCooldownGate {
    <#
    .SYNOPSIS
        Pre-write cooldown gate for model-pin writers (T1147 / #1274).

    .DESCRIPTION
        Consults the cooldown registry for one target model and returns an
        action decision the writer must honour BEFORE writing any pin:

          Action='proceed' - registry healthy (or absent) and the target has
                             no active cooldown: the write may proceed.
          Action='skip'    - the target has an ACTIVE cooldown/quota exhaustion:
                             the writer MUST NOT write the pin; log the Message
                             as a warning and exit 0 (deliberate no-op, keeps
                             scheduled cron callers quiet during a quota week).
          Action='refuse'  - the registry is UNREADABLE: the writer MUST fail
                             closed (non-zero exit); unknown state is unsafe.

        Registry ABSENT means no cooldown is recorded anywhere, so no pin can
        name a model with a recorded cooldown: Action='proceed' (fresh
        checkouts have no runtime state; blocking them would break every
        dispatch and writer on a clean machine).

        This gate never writes anything and never exits; the caller performs
        the write / logging / exit according to the Action.
    #>
    param(
        [Parameter(Mandatory)]
        [string]$Model,
        [string]$RegistryPath = '',
        [string]$ToolName = 'model-pin writer',
        [datetime]$Now = [datetime]::UtcNow
    )
    $state = Get-ModelPinCooldownState -Pin $Model -RegistryPath $RegistryPath -Now $Now
    if ($state.Status -eq 'unreadable') {
        return [pscustomobject]@{
            Action  = 'refuse'
            State   = $state
            Message = "cooldown registry unreadable ($($state.RegistryPath)): $($state.Reason) - refusing to write pin '$Model' (fail closed, T1147/#1274)"
        }
    }
    if ($state.Active) {
        $untilText = if ($state.Until) { $state.Until.ToString('yyyy-MM-ddTHH:mm:ssZ') } else { 'unknown' }
        return [pscustomobject]@{
            Action  = 'skip'
            State   = $state
            Message = "target model '$Model' is cooling/exhausted ($($state.Kind) cooldown until $untilText) - skipping pin write ($ToolName, T1147/#1274); dispatch-time selection will pick a non-cooled model"
        }
    }
    return [pscustomobject]@{
        Action  = 'proceed'
        State   = $state
        Message = ''
    }
}