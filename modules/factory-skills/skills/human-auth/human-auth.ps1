#Requires -Version 7.0
<#
.SYNOPSIS
    human-auth.ps1 - deterministic one-time authorization ledger for the human-auth skill.

.DESCRIPTION
    Enforces the human-auth authorization workflow mechanically (not merely by
    instruction): operation-specific requests, explicit human decisions
    (ambiguity fails closed as rejection), single-use consumption, independent
    outcome verification, redacted evidence recording, TTL expiry and discard.

    This script stores AUTHORIZATION RECORDS ONLY. It never stores, reads,
    copies or manages credentials. Authentication is reused as-is from the
    environment (e.g. existing `gh` auth, OpenCode permission gates).

    State (default <userprofile>\.config\opencode\state\human-auth\):
      ledger.json   authorization records (atomic writes, journal-before-write)
      audit.jsonl   append-only audit trail (never rewritten)
      state.lock    single-writer lock (OS file handle; auto-released on process death)

    Exit codes: 0 = ok/recorded - 1 = refused (denied/expired/consumed/mismatch)
                2 = usage or internal error (corrupt state is NEVER repaired)

    PowerShell 7 (pwsh) only (T400/#492). Time-injectable via -Now for tests.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Verb,

    # Common
    [string]$Id,
    [string]$StateDir,
    [DateTime]$Now,
    [int]$LockTimeoutSec = 10,

    # new
    [string]$Operation,
    [string]$Target,
    [string[]]$Scope,
    [string]$Consequences,
    [int]$TtlSeconds = 900,
    [string]$Requester = 'Oscar',
    [string]$Context,

    # decide
    [ValidateSet('approved', 'rejected')]
    [string]$Decision,
    [string]$Response,
    [string]$By,

    # check / consume / complete / verify-result
    [ValidateSet('success', 'failure')]
    [string]$Outcome,
    [string]$Evidence,
    [string]$Artifact,
    [string]$Expect,

    # discard / expire / redact / status
    [string]$Text,
    [string]$File,
    [string]$Reason
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------
$script:SupportedVerbs = @('new', 'decide', 'check', 'consume', 'verify-result', 'complete', 'discard', 'expire', 'redact', 'status', 'lint-preamble')
$script:LedgerFileName = 'ledger.json'
$script:AuditFileName = 'audit.jsonl'
$script:LockFileName = 'state.lock'
$script:LedgerVersion = 1
$script:MinTtl = 30
$script:MaxTtl = 86400

$script:DefaultStateDir = Join-Path (Join-Path $env:USERPROFILE '.config') (Join-Path 'opencode' (Join-Path 'state' 'human-auth'))

# Secret patterns applied in order. Applied to EVERY operator-supplied text
# before it is written to the ledger or the audit trail.
$script:RedactionPatterns = @(
    @{ Name = 'PRIVATE_KEY';       Pattern = '-----BEGIN[^-\r\n]*PRIVATE KEY-----[\s\S]*?-----END[^-\r\n]*PRIVATE KEY-----' },
    @{ Name = 'GITHUB_TOKEN';      Pattern = 'gh[posu]_[A-Za-z0-9]{36,}' },
    @{ Name = 'GITHUB_PAT';        Pattern = 'github_pat_[A-Za-z0-9_]{22,}' },
    @{ Name = 'ANTHROPIC_KEY';     Pattern = 'sk-ant-[A-Za-z0-9_\-]{20,}' },
    @{ Name = 'AWS_ACCESS_KEY';    Pattern = 'AKIA[0-9A-Z]{16}' },
    @{ Name = 'BEARER';            Pattern = '(?i)\bbearer\s+[A-Za-z0-9._\-=/+]{8,}' },
    @{ Name = 'AUTH_HEADER';       Pattern = '(?i)\bauthorization\s*[:=]\s*[^\s,;]{4,}' },
    @{ Name = 'SECRET_ASSIGNMENT'; Pattern = '(?i)\b(api[_-]?key|apikey|access[_-]?token|access_token|auth[_-]?token|token|password|passwd|pwd|secret|client[_-]?secret)\s*[:=]\s*["'']?[A-Za-z0-9._\-=/+]{6,}' },
    @{ Name = 'URL_CREDENTIALS';   Pattern = 'https?://[^/\s:@"'']+:[^/\s:@"'']+@' }
)

# ---------------------------------------------------------------------------
# Infrastructure helpers
# ---------------------------------------------------------------------------
function Write-Stderr([string]$Message) {
    [Console]::Error.WriteLine($Message)
}

function Get-IsoNow([DateTime]$Value) {
    return $Value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function Convert-IsoToUtc($Value) {
    if ($null -eq $Value) { return $null }
    # PowerShell 7's ConvertFrom-Json turns ISO-8601 strings into DateTime;
    # Windows PowerShell 5.1 leaves them as strings. Handle both without a
    # culture-dependent string cast (which would shift the value by the local
    # UTC offset on non-UTC machines).
    if ($Value -is [DateTime]) { return $Value.ToUniversalTime() }
    $text = [string]$Value
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    $styles = [System.Globalization.DateTimeStyles]::RoundtripKind
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    return [DateTime]::Parse($text, $culture, $styles).ToUniversalTime()
}

function Get-Sha256([string]$Text) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash = $sha.ComputeHash($bytes)
        $sb = New-Object System.Text.StringBuilder
        foreach ($b in $hash) { [void]$sb.Append($b.ToString('x2')) }
        return $sb.ToString()
    }
    finally {
        $sha.Dispose()
    }
}

function Convert-ParsedToHashtable($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [DateTime]) {
        # Normalize back to the canonical UTC ISO string so both editions see
        # the same representation (PS 5.1 already yields strings).
        return $Value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $h = @{}
        foreach ($p in $Value.PSObject.Properties) {
            $h[$p.Name] = Convert-ParsedToHashtable $p.Value
        }
        return $h
    }
    if ($Value -is [byte[]]) { return ,$Value }
    if ($Value -is [System.Array]) {
        $list = New-Object System.Collections.Generic.List[object]
        foreach ($item in $Value) { $list.Add((Convert-ParsedToHashtable $item)) }
        return ,$list.ToArray()
    }
    return $Value
}

function Read-Ledger([string]$Dir) {
    $path = Join-Path $Dir $script:LedgerFileName
    if (-not (Test-Path -LiteralPath $path)) {
        return @{ version = $script:LedgerVersion; updatedAt = $null; authorizations = @{} }
    }
    $raw = [System.IO.File]::ReadAllText($path)
    $parsed = $null
    try {
        $parsed = ConvertFrom-Json $raw
    }
    catch {
        throw "corrupt ledger ($($script:LedgerFileName)): $($_.Exception.Message) - refusing to operate (state is never repaired automatically)"
    }
    if ($null -eq $parsed -or $parsed.version -ne $script:LedgerVersion) {
        throw "unsupported or missing ledger version - refusing to operate"
    }
    $auths = Convert-ParsedToHashtable $parsed.authorizations
    if ($null -eq $auths) { $auths = @{} }
    return @{ version = $script:LedgerVersion; updatedAt = $null; authorizations = $auths }
}

function Write-Ledger([string]$Dir, $Ledger, [string]$NowIso) {
    $Ledger.updatedAt = $NowIso
    $json = ConvertTo-Json $Ledger -Depth 30
    if ($null -eq $json) { throw 'ledger serialization produced no output' }
    $path = Join-Path $Dir $script:LedgerFileName
    $tmp = "$path.tmp-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($tmp, $json, $utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Append-Audit([string]$Dir, $Entry) {
    $path = Join-Path $Dir $script:AuditFileName
    $json = ConvertTo-Json $Entry -Depth 10 -Compress
    if ($null -eq $json) { $json = '{}' }
    $line = $json + [Environment]::NewLine
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::AppendAllText($path, $line, $utf8NoBom)
}

function Enter-StateLock([string]$Dir, [int]$TimeoutSeconds) {
    if (-not (Test-Path -LiteralPath $Dir)) {
        throw "state directory not found: $Dir (no authorizations exist; create one with 'new')"
    }
    $lockPath = Join-Path $Dir $script:LockFileName
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true) {
        try {
            return [System.IO.FileStream]::new(
                $lockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None)
        }
        catch [System.IO.IOException] {
            if ([DateTime]::UtcNow -ge $deadline) {
                throw "could not acquire the state lock within ${TimeoutSeconds}s (another writer holds $lockPath)"
            }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Resolve-StateDir([string]$Requested) {
    if ([string]::IsNullOrWhiteSpace($Requested)) { return $script:DefaultStateDir }
    return $Requested
}

function New-AuthId([DateTime]$Now) {
    $stamp = $Now.ToUniversalTime().ToString('yyyyMMddHHmmss')
    $rand = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    return "ha-$stamp-$rand"
}

function Get-CanonicalScope($Scope) {
    # Ordinal sort keeps the scope hash identical across editions and machine
    # locales (Sort-Object is culture-sensitive).
    $arr = [string[]]@(@($Scope) | ForEach-Object { [string]$_ })
    [System.Array]::Sort($arr, [System.StringComparer]::Ordinal)
    return $arr
}

function Get-ScopeHash([string]$Operation, [string]$Target, $Scope) {
    $joined = (Get-CanonicalScope $Scope) -join "`n"
    $canonical = "$Operation`n$Target`n$joined"
    return Get-Sha256 $canonical
}

function Get-NowUtc($P) {
    if ($null -ne $P.Now -and $P.Now -ne [DateTime]::MinValue) { return $P.Now.ToUniversalTime() }
    return [DateTime]::UtcNow
}

# ---------------------------------------------------------------------------
# Redaction
# ---------------------------------------------------------------------------
function Redact-Text([string]$Value) {
    # NOTE: parameter is deliberately NOT named $Input - that is a PowerShell
    # automatic variable (pipeline enumerator) and would shadow the argument.
    if ($null -eq $Value) { return $null }
    $out = $Value
    foreach ($p in $script:RedactionPatterns) {
        $out = [regex]::Replace($out, $p.Pattern, "[REDACTED:$($p.Name)]")
    }
    return $out
}

# ---------------------------------------------------------------------------
# Approval explicitness classification (fail-closed)
#
# 'explicit'  - contains an affirmative keyword and no negation / uncertainty
#               / conditional marker.
# 'ambiguous' - question, negation, uncertainty, condition, or no affirmative
#               keyword. Never an approval.
# 'missing'   - empty or whitespace response. Never an approval.
# ---------------------------------------------------------------------------
function Get-ApprovalClassification([string]$Response) {
    if ([string]::IsNullOrWhiteSpace($Response)) { return 'missing' }
    $t = $Response.Trim()
    if ($t -match '\?') { return 'ambiguous' }
    if ($t -match "(?i)\b(not|no|never|don't|doesn't|didn't|cannot|can't|won't|maybe|perhaps|possibly|unclear|unsure|guess|think|probably|might|unless|until|if|when|while|although|except|but)\b") {
        return 'ambiguous'
    }
    if ($t -match '(?i)\b(approve|approved|approving|approval|yes|confirm|confirmed|confirmation|proceed|granted|authorized|authorizing)\b') {
        return 'explicit'
    }
    return 'ambiguous'
}

# ---------------------------------------------------------------------------
# Presentation card
# ---------------------------------------------------------------------------
function Format-RequestCard($Record) {
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('==================== HUMAN AUTHORIZATION REQUEST ====================')
    [void]$lines.Add("Auth-Id:       $($Record.id)")
    [void]$lines.Add("Operation:     $($Record.operation)")
    [void]$lines.Add("Target:        $($Record.target)")
    [void]$lines.Add('Scope:')
    foreach ($s in $Record.scope) { [void]$lines.Add("  - $s") }
    [void]$lines.Add("Consequences:  $($Record.consequences)")
    [void]$lines.Add("Expires:       $($Record.expiresAt) ($($Record.ttlSeconds)s)")
    [void]$lines.Add("Requester:     $($Record.requester)")
    if ($Record.context) { [void]$lines.Add("Context:       $($Record.context)") }
    [void]$lines.Add('---------------------------------------------------------------------')
    [void]$lines.Add('To APPROVE, respond with an explicit, unambiguous approval')
    [void]$lines.Add('(e.g. "approved - <operation> as scoped above").')
    [void]$lines.Add('To REJECT, respond with an explicit rejection and a reason.')
    [void]$lines.Add('Silence, ambiguity, conditions or inferred intent do NOT authorize.')
    [void]$lines.Add('No action will be taken until an explicit approval is recorded.')
    [void]$lines.Add('======================================================================')
    return ($lines -join [Environment]::NewLine)
}

# ---------------------------------------------------------------------------
# Record helpers
# ---------------------------------------------------------------------------
function Get-Record([string]$Dir, [string]$Id) {
    $ledger = Read-Ledger $Dir
    if (-not $ledger.authorizations.ContainsKey($Id)) {
        Write-Stderr "human-auth: unknown authorization id '$Id'"
        exit 2
    }
    return $ledger.authorizations[$Id]
}

function Set-Record([string]$Dir, [string]$Id, $Record, [string]$NowIso) {
    $ledger = Read-Ledger $Dir
    $ledger.authorizations[$Id] = $Record
    Write-Ledger $Dir $ledger $NowIso
}

function Test-ScopeMatch($Record, $Operation, $Target, $Scope) {
    $hasOperation = (-not [string]::IsNullOrWhiteSpace($Operation))
    $hasTarget = (-not [string]::IsNullOrWhiteSpace($Target))
    $hasScope = ($null -ne $Scope)
    if (-not $hasOperation -and -not $hasTarget -and -not $hasScope) {
        return $true   # id-binding only: no re-presentation presented
    }
    if (-not $hasOperation -or -not $hasTarget -or -not $hasScope) {
        Write-Stderr 'human-auth: partial scope re-presentation - provide ALL of -Operation, -Target and -Scope together (or none)'
        exit 2
    }
    return (Get-ScopeHash $Operation $Target @($Scope)) -eq $Record.scopeHash
}

# ---------------------------------------------------------------------------
# Verb: new - create a scoped authorization request (status Pending)
# ---------------------------------------------------------------------------
function Invoke-New([hashtable]$P) {
    foreach ($req in @('Operation', 'Target', 'Consequences')) {
        if ([string]::IsNullOrWhiteSpace($P[$req])) {
            Write-Stderr "human-auth new: -$req is required"
            exit 2
        }
    }
    if ($null -eq $P.Scope -or @($P.Scope).Count -lt 1) {
        Write-Stderr 'human-auth new: -Scope requires at least one scope element'
        exit 2
    }
    $ttl = $P.TtlSeconds
    if ($ttl -lt $script:MinTtl -or $ttl -gt $script:MaxTtl) {
        Write-Stderr "human-auth new: -TtlSeconds must be between $($script:MinTtl) and $($script:MaxTtl)"
        exit 2
    }

    $stateDir = Resolve-StateDir $P.StateDir
    if (-not (Test-Path -LiteralPath $stateDir)) {
        [void](New-Item -ItemType Directory -Path $stateDir -Force)
    }
    $lock = Enter-StateLock $stateDir $P.LockTimeoutSec
    try {
        $nowUtc = Get-NowUtc $P
        $id = New-AuthId $nowUtc
        $scopeArr = @($P.Scope | ForEach-Object { [string]$_ })
        # Hash the raw authorization scope; every RECORDED text field is redacted
        # (the hash binds the raw operation/target/scope without storing them).
        $scopeHash = Get-ScopeHash $P.Operation $P.Target $scopeArr
        $scopeDisplay = @($scopeArr | ForEach-Object { Redact-Text $_ })
        $operationDisplay = Redact-Text $P.Operation
        $targetDisplay = Redact-Text $P.Target
        $record = @{
            id           = $id
            operation    = $operationDisplay
            target       = $targetDisplay
            scope        = $scopeDisplay
            scopeHash    = $scopeHash
            consequences = (Redact-Text $P.Consequences)
            ttlSeconds   = $ttl
            requester    = (Redact-Text $P.Requester)
            context      = (Redact-Text $P.Context)
            createdAt    = (Get-IsoNow $nowUtc)
            status       = 'Pending'
            decision     = $null
            consumedAt   = $null
            verification = $null
            result       = $null
            expiresAt    = (Get-IsoNow $nowUtc.AddSeconds($ttl))
        }
        $ledger = Read-Ledger $stateDir
        $ledger.authorizations[$id] = $record
        # Journal-before-write: audit first, then ledger.
        Append-Audit $stateDir @{
            at     = (Get-IsoNow $nowUtc)
            authId = $id
            event  = 'created'
            detail = "operation=$operationDisplay target=$targetDisplay ttl=$ttl"
            actor  = (Redact-Text $P.Requester)
        }
        Write-Ledger $stateDir $ledger (Get-IsoNow $nowUtc)

        Write-Output "Auth-Id: $id"
        Write-Output (Format-RequestCard $record)
        exit 0
    }
    finally {
        $lock.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Verb: decide - record the human's explicit decision
#
# Approval requires an explicit, unambiguous affirmative response; anything
# else (missing, ambiguous, conditional, negative) is recorded as REJECTED -
# fail-closed. Silence is never approval: without a recorded decision the
# authorization stays Pending and every execution verb refuses.
# ---------------------------------------------------------------------------
function Invoke-Decide([hashtable]$P) {
    foreach ($req in @('Id', 'Decision', 'By')) {
        if ([string]::IsNullOrWhiteSpace($P[$req])) {
            Write-Stderr "human-auth decide: -$req is required"
            exit 2
        }
    }
    $stateDir = Resolve-StateDir $P.StateDir
    $lock = Enter-StateLock $stateDir $P.LockTimeoutSec
    try {
        $nowUtc = Get-NowUtc $P
        $record = Get-Record $stateDir $P.Id
        $nowIso = Get-IsoNow $nowUtc

        # Lazy expiry
        if ($record.status -in @('Pending', 'Approved') -and (Convert-IsoToUtc $record.expiresAt) -lt $nowUtc) {
            $record.status = 'Expired'
            Append-Audit $stateDir @{ at = $nowIso; authId = $P.Id; event = 'expired'; detail = 'lazy expiry during decide'; actor = 'system' }
            Set-Record $stateDir $P.Id $record $nowIso
            Write-Stderr "human-auth decide: authorization $($P.Id) has expired - refused"
            exit 1
        }
        if ($record.status -ne 'Pending') {
            Write-Stderr "human-auth decide: authorization $($P.Id) is '$($record.status)' - decision already recorded or operation finalized (refused)"
            Write-Stderr 'human-auth decide: a fresh authorization request is required'
            exit 1
        }

        if ($P.Decision -eq 'rejected') {
            $record.status = 'Rejected'
            $record.decision = @{ decision = 'rejected'; by = (Redact-Text $P.By); response = (Redact-Text $P.Response); at = $nowIso }
            Append-Audit $stateDir @{ at = $nowIso; authId = $P.Id; event = 'decision'; detail = 'decision=rejected'; actor = (Redact-Text $P.By) }
            Set-Record $stateDir $P.Id $record $nowIso
            Write-Output "Decision recorded: rejected ($($P.Id))"
            exit 0
        }

        # approved path
        $classification = Get-ApprovalClassification $P.Response
        if ($classification -eq 'explicit') {
            $record.status = 'Approved'
            $record.decision = @{ decision = 'approved'; by = (Redact-Text $P.By); response = (Redact-Text $P.Response); at = $nowIso }
            $auditDetail = 'decision=approved classification=explicit'
        }
        else {
            # missing / ambiguous / conditional -> fail closed as rejection
            $record.status = 'Rejected'
            $record.decision = @{
                decision = 'rejected'
                by       = (Redact-Text $P.By)
                response = (Redact-Text $P.Response)
                at       = $nowIso
                note     = "fail-closed: classification=$classification; never recorded as approval"
            }
            $auditDetail = "decision=rejected classification=$classification (fail-closed)"
        }
        Append-Audit $stateDir @{ at = $nowIso; authId = $P.Id; event = 'decision'; detail = $auditDetail; actor = (Redact-Text $P.By) }
        Set-Record $stateDir $P.Id $record $nowIso

        if ($record.status -eq 'Approved') {
            Write-Output "Decision recorded: APPROVED ($($P.Id)) - scope is now executable exactly once, via consume"
            exit 0
        }
        Write-Stderr "human-auth decide: approval NOT recorded (classification=$classification) - authorization $($P.Id) marked Rejected (fail-closed)"
        exit 1
    }
    finally {
        $lock.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Verb: check - is this authorization executable right now? (does not consume)
# ---------------------------------------------------------------------------
function Invoke-Check([hashtable]$P) {
    if ([string]::IsNullOrWhiteSpace($P.Id)) { Write-Stderr 'human-auth check: -Id is required'; exit 2 }
    $stateDir = Resolve-StateDir $P.StateDir
    $lock = Enter-StateLock $stateDir $P.LockTimeoutSec
    try {
        $nowUtc = Get-NowUtc $P
        $nowIso = Get-IsoNow $nowUtc
        $record = Get-Record $stateDir $P.Id

        if ($record.status -in @('Pending', 'Approved') -and (Convert-IsoToUtc $record.expiresAt) -lt $nowUtc) {
            $record.status = 'Expired'
            Append-Audit $stateDir @{ at = $nowIso; authId = $P.Id; event = 'expired'; detail = 'lazy expiry during check'; actor = 'system' }
            Set-Record $stateDir $P.Id $record $nowIso
        }

        $reason = $null
        switch ($record.status) {
            'Approved' {
                if (-not (Test-ScopeMatch $record $P.Operation $P.Target $P.Scope)) { $reason = 'ScopeMismatch' }
            }
            'Pending' { $reason = 'Pending' }
            'Rejected' { $reason = 'Rejected' }
            'Consumed' { $reason = 'Consumed' }
            'Completed' { $reason = 'Completed' }
            'Discarded' { $reason = 'Discarded' }
            'Expired' { $reason = 'Expired' }
            default { $reason = "UnknownState:$($record.status)" }
        }

        $presentation = if ($null -ne $P.Scope) { 'triple' } else { 'id-only' }
        $resultText = if ($reason) { "Refused:$reason" } else { 'Executable' }
        Append-Audit $stateDir @{ at = $nowIso; authId = $P.Id; event = 'check'; detail = "result=$resultText presented=$presentation"; actor = 'system' }

        if ($reason) {
            Write-Stderr "human-auth check: Refused($reason) for $($P.Id) - DO NOT EXECUTE"
            Write-Stderr 'human-auth check: any materially different operation requires a fresh authorization'
            exit 1
        }
        Write-Output "Executable: $($record.id) operation=$($record.operation) target=$($record.target)"
        Write-Output ('Scope: ' + (($record.scope | Sort-Object) -join ' | '))
        exit 0
    }
    finally {
        $lock.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Verb: consume - the point of no return (single use)
#
# Marks the authorization Consumed. Call immediately before executing EXACTLY
# the authorized operation. A second consume is always refused.
# ---------------------------------------------------------------------------
function Invoke-Consume([hashtable]$P) {
    if ([string]::IsNullOrWhiteSpace($P.Id)) { Write-Stderr 'human-auth consume: -Id is required'; exit 2 }
    $stateDir = Resolve-StateDir $P.StateDir
    $lock = Enter-StateLock $stateDir $P.LockTimeoutSec
    try {
        $nowUtc = Get-NowUtc $P
        $nowIso = Get-IsoNow $nowUtc
        $record = Get-Record $stateDir $P.Id

        if ($record.status -in @('Pending', 'Approved') -and (Convert-IsoToUtc $record.expiresAt) -lt $nowUtc) {
            $record.status = 'Expired'
            Append-Audit $stateDir @{ at = $nowIso; authId = $P.Id; event = 'expired'; detail = 'lazy expiry during consume'; actor = 'system' }
            Set-Record $stateDir $P.Id $record $nowIso
            Write-Stderr "human-auth consume: authorization $($P.Id) has expired - refused"
            exit 1
        }
        if ($record.status -ne 'Approved') {
            Write-Stderr "human-auth consume: authorization $($P.Id) is '$($record.status)' - only Approved authorizations can be consumed (refused)"
            exit 1
        }
        if ([string]::IsNullOrWhiteSpace($P.Operation) -or [string]::IsNullOrWhiteSpace($P.Target) -or $null -eq $P.Scope) {
            Write-Stderr 'human-auth consume: scope re-presentation is required at the point of no return - provide ALL of -Operation, -Target and -Scope (refused, no state change)'
            exit 1
        }
        if (-not (Test-ScopeMatch $record $P.Operation $P.Target $P.Scope)) {
            Write-Stderr "human-auth consume: presented operation/target/scope does not match the authorized scope - refused (no state change)"
            exit 1
        }
        $record.status = 'Consumed'
        $record.consumedAt = $nowIso
        Append-Audit $stateDir @{ at = $nowIso; authId = $P.Id; event = 'consumed'; detail = "operation=$($record.operation) target=$($record.target)"; actor = 'system' }
        Set-Record $stateDir $P.Id $record $nowIso
        Write-Output "Consumed: $($record.id) - execute EXACTLY: $($record.operation) on $($record.target) with scope: $(($record.scope | Sort-Object) -join ' | ')"
        Write-Output 'human-auth consume: any other operation requires a FRESH authorization'
        exit 0
    }
    finally {
        $lock.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Verb: verify-result - independent verification of the operation outcome
#
# Recorded after execution (status must be Consumed). -Artifact is a read-back
# file (e.g. `gh pr view --json ...` output); -Expect lists key=value pairs
# (dotted paths) that the artifact must satisfy. All match -> verified.
# ---------------------------------------------------------------------------
function Invoke-VerifyResult([hashtable]$P) {
    if ([string]::IsNullOrWhiteSpace($P.Id)) { Write-Stderr 'human-auth verify-result: -Id is required'; exit 2 }
    if ([string]::IsNullOrWhiteSpace($P.Artifact)) { Write-Stderr 'human-auth verify-result: -Artifact is required'; exit 2 }
    if ([string]::IsNullOrWhiteSpace($P.Expect)) { Write-Stderr 'human-auth verify-result: -Expect is required (key=value[;key=value...])'; exit 2 }

    $stateDir = Resolve-StateDir $P.StateDir
    $lock = Enter-StateLock $stateDir $P.LockTimeoutSec
    try {
        $nowUtc = Get-NowUtc $P
        $nowIso = Get-IsoNow $nowUtc
        $record = Get-Record $stateDir $P.Id

        if ($record.status -ne 'Consumed') {
            Write-Stderr "human-auth verify-result: authorization $($P.Id) is '$($record.status)' - verification is recorded after execution (status must be Consumed; refused)"
            exit 1
        }
        if ($null -ne $record.verification) {
            # One verification per authorization. Re-running with weaker or
            # altered expectations after a failed result would be a bypass;
            # any materially different check needs a fresh authorization.
            Write-Stderr "human-auth verify-result: a verification is already recorded for $($P.Id) (outcome=$($record.verification.outcome)) - refused; a fresh authorization is required for a different check"
            exit 1
        }
        if (-not (Test-Path -LiteralPath $P.Artifact)) {
            Write-Stderr "human-auth verify-result: artifact file not found: $($P.Artifact)"
            exit 2
        }
        $artifact = $null
        try {
            $artifact = ConvertFrom-Json ([System.IO.File]::ReadAllText($P.Artifact))
        }
        catch {
            Write-Stderr "human-auth verify-result: artifact is not valid JSON: $($_.Exception.Message)"
            exit 2
        }
        if ($null -eq $artifact) { Write-Stderr 'human-auth verify-result: artifact parsed to null'; exit 2 }

        $allMatch = $true
        $checks = New-Object System.Collections.Generic.List[object]
        foreach ($pair in ($P.Expect -split ';')) {
            $eq = $pair.IndexOf('=')
            if ($eq -lt 1) {
                Write-Stderr "human-auth verify-result: malformed -Expect pair '$pair' (expected key=value)"
                exit 2
            }
            $key = $pair.Substring(0, $eq).Trim()
            $expected = $pair.Substring($eq + 1)
            $found = $true
            $node = $artifact
            foreach ($seg in ($key -split '\.')) {
                $prop = $null
                if ($null -ne $node) { $prop = $node.PSObject.Properties[$seg] }
                if ($null -eq $prop) { $found = $false; break }
                $node = $prop.Value
            }
            if (-not $found -or $null -eq $node) {
                $actualStr = 'null'
            }
            elseif ($node -is [bool]) {
                $actualStr = $node.ToString().ToLowerInvariant()
            }
            else {
                $actualStr = [string]$node
            }
            $match = ($actualStr -eq $expected)
            if (-not $match) { $allMatch = $false }
            $checks.Add(@{
                    key      = (Redact-Text $key)
                    expected = (Redact-Text $expected)
                    actual   = (Redact-Text $actualStr)
                    match    = $match
                })
        }

        $outcome = if ($allMatch) { 'verified' } else { 'failed' }
        $record.verification = @{
            outcome  = $outcome
            at       = $nowIso
            evidence = (Redact-Text $P.Evidence)
            checks   = @($checks.ToArray())
        }
        Append-Audit $stateDir @{ at = $nowIso; authId = $P.Id; event = 'verify'; detail = "outcome=$outcome expectations=$($checks.Count)"; actor = 'system' }
        Set-Record $stateDir $P.Id $record $nowIso

        if ($outcome -eq 'verified') {
            Write-Output "Verification recorded: verified ($($P.Id)) - $($checks.Count) expectation(s) matched"
            exit 0
        }
        Write-Stderr "human-auth verify-result: verification FAILED ($($P.Id)) - recorded; do NOT complete as success"
        foreach ($c in $checks) {
            if (-not $c.match) {
                Write-Stderr ("  mismatch: {0}: expected '{1}' actual '{2}'" -f $c.key, $c.expected, $c.actual)
            }
        }
        exit 1
    }
    finally {
        $lock.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Verb: complete - record the execution outcome and auto-discard
#
# success requires a recorded independent verification (verify-result
# outcome=verified). failure requires evidence. Either way the authorization
# is discarded on completion: no further use is possible.
# ---------------------------------------------------------------------------
function Invoke-Complete([hashtable]$P) {
    if ([string]::IsNullOrWhiteSpace($P.Id)) { Write-Stderr 'human-auth complete: -Id is required'; exit 2 }
    if ([string]::IsNullOrWhiteSpace($P.Outcome)) { Write-Stderr 'human-auth complete: -Outcome is required (success|failure)'; exit 2 }
    if ([string]::IsNullOrWhiteSpace($P.Evidence)) { Write-Stderr 'human-auth complete: -Evidence is required (redaction is applied automatically)'; exit 2 }
    $stateDir = Resolve-StateDir $P.StateDir
    $lock = Enter-StateLock $stateDir $P.LockTimeoutSec
    try {
        $nowUtc = Get-NowUtc $P
        $nowIso = Get-IsoNow $nowUtc
        $record = Get-Record $stateDir $P.Id

        if ($record.status -ne 'Consumed') {
            Write-Stderr "human-auth complete: authorization $($P.Id) is '$($record.status)' - only Consumed authorizations can be completed (refused)"
            exit 1
        }
        if ($P.Outcome -eq 'success' -and ($null -eq $record.verification -or $record.verification.outcome -ne 'verified')) {
            Write-Stderr 'human-auth complete: success completion REQUIRES recorded independent verification (verify-result outcome=verified) - refused'
            Write-Stderr 'human-auth complete: investigate the outcome; if the operation failed, complete with -Outcome failure instead'
            exit 1
        }
        $record.status = 'Completed'
        $record.result = @{
            outcome     = $P.Outcome
            at          = $nowIso
            evidence    = (Redact-Text $P.Evidence)
            discardedAt = $nowIso   # auto-discard on completion
        }
        Append-Audit $stateDir @{ at = $nowIso; authId = $P.Id; event = 'completed'; detail = "outcome=$($P.Outcome) auto-discarded"; actor = 'system' }
        Set-Record $stateDir $P.Id $record $nowIso

        Write-Output "Completed: $($record.id) outcome=$($P.Outcome) - authorization discarded (auto-discard on completion)"
        exit 0
    }
    finally {
        $lock.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Verb: discard - abandon an authorization without executing (or mid-flight)
# ---------------------------------------------------------------------------
function Invoke-Discard([hashtable]$P) {
    if ([string]::IsNullOrWhiteSpace($P.Id)) { Write-Stderr 'human-auth discard: -Id is required'; exit 2 }
    $stateDir = Resolve-StateDir $P.StateDir
    $lock = Enter-StateLock $stateDir $P.LockTimeoutSec
    try {
        $nowUtc = Get-NowUtc $P
        $nowIso = Get-IsoNow $nowUtc
        $record = Get-Record $stateDir $P.Id
        $priorStatus = $record.status
        if ($priorStatus -in @('Completed', 'Discarded')) {
            Write-Stderr "human-auth discard: authorization $($P.Id) is '$priorStatus' - already finalized (refused)"
            exit 1
        }
        $record.status = 'Discarded'
        Append-Audit $stateDir @{ at = $nowIso; authId = $P.Id; event = 'discarded'; detail = "reason=$(Redact-Text $P.Reason) priorStatus=$priorStatus"; actor = 'system' }
        Set-Record $stateDir $P.Id $record $nowIso
        Write-Output "Discarded: $($P.Id) (prior status: $priorStatus)"
        exit 0
    }
    finally {
        $lock.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Verb: expire - TTL sweep (marks overdue Pending/Approved as Expired)
# ---------------------------------------------------------------------------
function Invoke-Expire([hashtable]$P) {
    $stateDir = Resolve-StateDir $P.StateDir
    if (-not (Test-Path -LiteralPath $stateDir)) {
        Write-Output 'Expire sweep: 0 authorization(s) marked Expired'
        exit 0
    }
    $lock = Enter-StateLock $stateDir $P.LockTimeoutSec
    try {
        $nowUtc = Get-NowUtc $P
        $nowIso = Get-IsoNow $nowUtc
        $ledger = Read-Ledger $stateDir
        $expired = 0
        foreach ($id in @($ledger.authorizations.Keys)) {
            $rec = $ledger.authorizations[$id]
            if ($rec.status -in @('Pending', 'Approved') -and (Convert-IsoToUtc $rec.expiresAt) -lt $nowUtc) {
                $rec.status = 'Expired'
                $expired++
                Append-Audit $stateDir @{ at = $nowIso; authId = $id; event = 'expired'; detail = 'expire sweep'; actor = 'system' }
            }
        }
        if ($expired -gt 0) { Write-Ledger $stateDir $ledger $nowIso }
        Write-Output "Expire sweep: $expired authorization(s) marked Expired"
        exit 0
    }
    finally {
        $lock.Dispose()
    }
}

# ---------------------------------------------------------------------------
# Verb: redact - scrub secrets from text or a file (read-only)
# ---------------------------------------------------------------------------
function Invoke-Redact([hashtable]$P) {
    if ([string]::IsNullOrWhiteSpace($P.Text) -and [string]::IsNullOrWhiteSpace($P.File)) {
        Write-Stderr 'human-auth redact: -Text or -File is required'
        exit 2
    }
    if (-not [string]::IsNullOrWhiteSpace($P.Text) -and -not [string]::IsNullOrWhiteSpace($P.File)) {
        Write-Stderr 'human-auth redact: -Text and -File are mutually exclusive'
        exit 2
    }
    if (-not [string]::IsNullOrWhiteSpace($P.File)) {
        if (-not (Test-Path -LiteralPath $P.File)) { Write-Stderr "human-auth redact: file not found: $($P.File)"; exit 2 }
        $P.Text = [System.IO.File]::ReadAllText($P.File)
    }
    Write-Output (Redact-Text $P.Text)
    exit 0
}

# ---------------------------------------------------------------------------
# Verb: lint-preamble - deterministic D-241 presentation preamble check
#
# D-241 (#1088): authorization requests lead with a plain-language five-part
# preamble before the verbatim ledger card:
#   1 What will happen, 2 Why human authorization is required,
#   3 What changes, 4 Risk and exact scope, 5 If you reject.
# This is a read-only lint of -Text / -File; it never touches ledger state or
# decision parsing. Exit codes: 0 pass, 1 findings, 2 usage.
# ---------------------------------------------------------------------------
$script:PreambleSections = @(
    @{ Label = 'What will happen'; Pattern = 'what will happen' },
    @{ Label = 'Why human authorization is required'; Pattern = 'why human authorization is required' },
    @{ Label = 'What changes'; Pattern = 'what changes' },
    @{ Label = 'Risk and exact scope'; Pattern = 'risk and exact scope' },
    @{ Label = 'If you reject'; Pattern = 'if you reject' }
)

function Find-PreambleSectionMatch([string]$Text, [string]$LabelPattern) {
    # A section label must begin a line; markdown quote markers, list bullets
    # and bold/underline emphasis around the label are accepted.
    $rx = '(?im)^[ \t>]*(?:(?:[-*+]|\d+[.)])[ \t]+)?(?:\*\*|__)?[ \t]*' + $LabelPattern + '\b'
    return [regex]::Match($Text, $rx)
}

function Test-PreambleBodyNonEmpty([string]$Text, [int]$Start, [int]$End) {
    if ($End -le $Start) { return $false }
    $body = $Text.Substring($Start, $End - $Start)
    # Punctuation/emphasis/separators alone are not a body: require a letter or digit.
    return ($body -match '[\p{L}\p{N}]')
}

function Invoke-LintPreamble([hashtable]$P) {
    if ([string]::IsNullOrWhiteSpace($P.Text) -and [string]::IsNullOrWhiteSpace($P.File)) {
        Write-Stderr 'human-auth lint-preamble: -Text or -File is required'
        exit 2
    }
    if (-not [string]::IsNullOrWhiteSpace($P.Text) -and -not [string]::IsNullOrWhiteSpace($P.File)) {
        Write-Stderr 'human-auth lint-preamble: -Text and -File are mutually exclusive'
        exit 2
    }
    if (-not [string]::IsNullOrWhiteSpace($P.File)) {
        if (-not (Test-Path -LiteralPath $P.File)) {
            Write-Stderr "human-auth lint-preamble: file not found: $($P.File)"
            exit 2
        }
        $P.Text = [System.IO.File]::ReadAllText($P.File)
    }
    $text = [string]$P.Text
    $findings = New-Object System.Collections.Generic.List[string]

    $cardMatch = [regex]::Match($text, '(?im)^[ \t]*=+[ \t]*HUMAN AUTHORIZATION REQUEST[ \t]*=+[ \t]*\r?$')
    $cardIndex = -1
    if ($cardMatch.Success) { $cardIndex = $cardMatch.Index }
    else { $findings.Add("missing verbatim ledger card ('HUMAN AUTHORIZATION REQUEST' banner)") | Out-Null }

    $found = @()
    foreach ($sec in $script:PreambleSections) {
        $sm = Find-PreambleSectionMatch -Text $text -LabelPattern $sec.Pattern
        $found += @{ Section = $sec; Match = $sm }
        if (-not $sm.Success) { $findings.Add("missing required preamble section: '$($sec.Label)'") | Out-Null }
    }

    $orderList = (($script:PreambleSections | ForEach-Object { $_.Label }) -join ' -> ')
    $prevIdx = -1
    $prevLabel = ''
    foreach ($item in $found) {
        $sm = $item.Match
        if (-not $sm.Success) { continue }
        if ($prevIdx -ge 0 -and $sm.Index -le $prevIdx) {
            $findings.Add("section '$($item.Section.Label)' must appear after '$prevLabel' (required order: $orderList)") | Out-Null
        }
        $prevIdx = $sm.Index
        $prevLabel = $item.Section.Label
        if ($cardIndex -ge 0 -and $sm.Index -gt $cardIndex) {
            $findings.Add("section '$($item.Section.Label)' appears after the verbatim ledger card (preamble must come first)") | Out-Null
        }
    }

    for ($i = 0; $i -lt $found.Count; $i++) {
        $sm = $found[$i].Match
        if (-not $sm.Success) { continue }
        $end = $text.Length
        if ($cardIndex -gt $sm.Index -and $cardIndex -lt $end) { $end = $cardIndex }
        for ($j = 0; $j -lt $found.Count; $j++) {
            if ($j -eq $i) { continue }
            $nm = $found[$j].Match
            if ($nm.Success -and $nm.Index -gt $sm.Index -and $nm.Index -lt $end) { $end = $nm.Index }
        }
        if (-not (Test-PreambleBodyNonEmpty -Text $text -Start ($sm.Index + $sm.Length) -End $end)) {
            $findings.Add("preamble section '$($found[$i].Section.Label)' has an empty body") | Out-Null
        }
    }

    if ($findings.Count -eq 0) {
        Write-Output 'human-auth lint-preamble: PASS (5 preamble sections in order, non-empty, before verbatim ledger card)'
        exit 0
    }
    Write-Stderr "human-auth lint-preamble: FAIL ($($findings.Count) finding(s))"
    foreach ($f in $findings) { Write-Stderr "  - $f" }
    exit 1
}

# ---------------------------------------------------------------------------
# Verb: status - read-only overview (no audit, no state writes)
# ---------------------------------------------------------------------------
function Invoke-Status([hashtable]$P) {
    $stateDir = Resolve-StateDir $P.StateDir
    if (-not (Test-Path -LiteralPath (Join-Path $stateDir $script:LedgerFileName))) {
        Write-Output 'No authorizations recorded (empty state).'
        exit 0
    }
    $ledger = Read-Ledger $stateDir
    if (@($ledger.authorizations.Keys).Count -eq 0) {
        Write-Output 'No authorizations recorded (empty state).'
        exit 0
    }
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($id in ($ledger.authorizations.Keys | Sort-Object)) {
        $r = $ledger.authorizations[$id]
        $verified = '-'
        if ($null -ne $r.verification) { $verified = $r.verification.outcome }
        $result = '-'
        if ($null -ne $r.result) { $result = $r.result.outcome }
        $rows.Add([pscustomobject]@{
                Id        = $r.id
                Status    = $r.status
                Operation = $r.operation
                Target    = $r.target
                Scope     = (($r.scope | Sort-Object) -join ' | ')
                Expires   = $r.expiresAt
                Consumed  = $r.consumedAt
                Verified  = $verified
                Result    = $result
        })
    }
    $rows | Format-Table -AutoSize | Out-String -Width 220 | Write-Output
    exit 0
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------
if ([string]::IsNullOrWhiteSpace($Verb)) {
    Write-Stderr 'human-auth: a verb is required'
    Write-Stderr ('Verbs: ' + ($script:SupportedVerbs -join ', '))
    exit 2
}
if ($script:SupportedVerbs -notcontains $Verb) {
    Write-Stderr "human-auth: unknown verb '$Verb'"
    Write-Stderr ('Verbs: ' + ($script:SupportedVerbs -join ', '))
    exit 2
}

$verbParams = @{
    Id             = $Id
    StateDir       = $StateDir
    Now            = $Now
    LockTimeoutSec = $LockTimeoutSec
    Operation      = $Operation
    Target         = $Target
    Scope          = $Scope
    Consequences   = $Consequences
    TtlSeconds     = $TtlSeconds
    Requester      = $Requester
    Context        = $Context
    Decision       = $Decision
    Response       = $Response
    By             = $By
    Outcome        = $Outcome
    Evidence       = $Evidence
    Artifact       = $Artifact
    Expect         = $Expect
    Text           = $Text
    File           = $File
    Reason         = $Reason
}

try {
    switch ($Verb) {
        'new' { Invoke-New $verbParams }
        'decide' { Invoke-Decide $verbParams }
        'check' { Invoke-Check $verbParams }
        'consume' { Invoke-Consume $verbParams }
        'verify-result' { Invoke-VerifyResult $verbParams }
        'complete' { Invoke-Complete $verbParams }
        'discard' { Invoke-Discard $verbParams }
        'expire' { Invoke-Expire $verbParams }
        'redact' { Invoke-Redact $verbParams }
        'status' { Invoke-Status $verbParams }
        'lint-preamble' { Invoke-LintPreamble $verbParams }
    }
}
catch {
    Write-Stderr "human-auth: $($_.Exception.Message)"
    if ($env:HA_DEBUG_TRACE) { Write-Stderr "$($_.ScriptStackTrace)" }
    exit 2
}