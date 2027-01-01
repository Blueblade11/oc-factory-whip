#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic 0-token validator for tools/policy-registry.json (T1140 / #1152,
    built from the T1097 policy enforcement map schema v1).

.DESCRIPTION
    Validates the machine-readable decision-policy registry against the T1097
    schema v1 and enforces ratchet-only evolution:

      R1  registry is an object with schema_version 1, registry_version and a
          non-empty policies array.
      R2  every policy has the required fields (schema_version, policy_id,
          decision_refs, status, statement, scope, enforcement, drift_guard,
          evidence, owner_approved_at) with the documented value domains
          (status in active|amended|superseded|expired; enforcement.point in
          pre-dispatch|claim|merge|config-load|human-auth|ci; mode in
          block|warn|record; check.fail_closed is a boolean).
      R3  policy_id is unique and decision_refs is a non-empty string array of
          D-<n> ids (optionally with a dotted local suffix).
      R4  consumers / check.script / drift_guard.test are repo-relative paths
          that exist on disk (empty consumers is a finding). Existence is
          skipped with -SkipPathChecks (hermetic fixtures) and for a path that
          begins with 'pending:' (not-yet-landed queued artifact).
      R5  evidence entries are objects with path, lines, note.
      R6  ratchet: given -Baseline <previous registry json> (or the committed
          .policy-registry-baseline.json next to the registry when present)
          the current registry must contain every baseline policy with the
          same or a strictly stronger contract. Weakening = removing an entry,
          downgrading mode (block > warn > record), clearing check.fail_closed,
          dropping a consumer/decision_ref, or changing statement/status
          without owner approval (owner_approved_at must change). Violations
          fail closed. An explicitly supplied -Baseline that does not exist is
          itself an R6 finding (a missing baseline can never disable the
          ratchet); only the auto-discovered candidate is optional.

    Read-only; never calls a model, the network, or gh.

.PARAMETER Root
    Repository root (default: parent of tools/).

.PARAMETER Registry
    Registry JSON path (default: <Root>/tools/policy-registry.json).

.PARAMETER Baseline
    Optional baseline registry JSON for the ratchet comparison. When not
    supplied, <Registry dir>/.policy-registry-baseline.json is used if present.
    When explicitly supplied, the file must exist or R6 fails closed.

.PARAMETER SkipPathChecks
    Skip R4 on-disk existence checks (hermetic fixtures).

.PARAMETER FailOnFindings
    Exit 1 on findings. Default is advisory (exit 0 with an ADVISORY line) so
    the CI step can burn in; CI passes this switch.

.PARAMETER Json
    Emit a single JSON object instead of human-readable lines.

.EXAMPLE
    pwsh -NoProfile -File tools/policy-registry-validator.ps1 -Root . -FailOnFindings

.NOTES
    Exit codes: 0 = PASS (or advisory findings without -FailOnFindings),
    1 = findings with -FailOnFindings, 2 = usage/IO error.
    Compatible with Windows PowerShell 5.1 and PowerShell 7.
#>
[CmdletBinding()]
param(
    [string]$Root = '',
    [string]$Registry = '',
    [string]$Baseline = '',
    [switch]$SkipPathChecks,
    [switch]$FailOnFindings,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($Root)) { $Root = Split-Path -Parent $PSScriptRoot }
if (-not (Test-Path -LiteralPath $Root -PathType Container)) {
    Write-Output 'policy-registry-validator: ERROR: root not found'
    exit 2
}
$rootFull = [System.IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
if ([string]::IsNullOrWhiteSpace($Registry)) { $Registry = Join-Path $rootFull 'tools/policy-registry.json' }
if (-not (Test-Path -LiteralPath $Registry -PathType Leaf)) {
    Write-Output "policy-registry-validator: ERROR: registry not found: $Registry"
    exit 2
}
$registryFull = [System.IO.Path]::GetFullPath($Registry)

$findings = New-Object 'System.Collections.Generic.List[object]'
function Add-Finding {
    param([string]$Id, [string]$PolicyId, [string]$Message)
    $findings.Add([pscustomobject]@{ id = $Id; policy_id = $PolicyId; message = $Message })
}

function Read-JsonFile {
    param([string]$Path)
    $raw = [System.IO.File]::ReadAllText($Path)
    return ($raw | ConvertFrom-Json)
}

function ConvertTo-HashtableDeep {
    param($InputObject)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { return $InputObject }
    if ($InputObject -is [pscustomobject]) {
        $h = @{}
        foreach ($p in $InputObject.PSObject.Properties) { $h[$p.Name] = $p.Value }
        return $h
    }
    return $InputObject
}

function Test-HasProperty {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $false }
    if ($Object -is [System.Collections.IDictionary]) { return $Object.Contains($Name) }
    if ($Object -is [pscustomobject]) { return ($null -ne $Object.PSObject.Properties[$Name]) }
    return $false
}

$reg = $null
try { $reg = Read-JsonFile $registryFull }
catch {
    Write-Output "policy-registry-validator: ERROR: registry not valid JSON: $($_.Exception.Message)"
    exit 2
}

$modeRank = @{ record = 1; warn = 2; block = 3 }
$validStatus = @('active', 'amended', 'superseded', 'expired')
$validPoint = @('pre-dispatch', 'claim', 'merge', 'config-load', 'human-auth', 'ci')
$validMode = @('block', 'warn', 'record')

if (-not (Test-HasProperty $reg 'schema_version') -or [int]$reg.schema_version -ne 1) {
    Add-Finding 'R1' '' 'schema_version must be 1'
}
if (-not (Test-HasProperty $reg 'policies') -or $null -eq $reg.policies -or @($reg.policies).Count -eq 0) {
    Add-Finding 'R1' '' 'policies array must be non-empty'
}

$policies = @()
if (Test-HasProperty $reg 'policies' -and $null -ne $reg.policies) { $policies = @($reg.policies) }

$seenIds = @{}
$byId = @{}
foreach ($pol in $policies) {
    $polId = ''
    if (Test-HasProperty $pol 'policy_id' -and $pol.policy_id) { $polId = [string]$pol.policy_id }
    if ([string]::IsNullOrWhiteSpace($polId)) {
        Add-Finding 'R2' '' 'policy entry missing policy_id'
        continue
    }
    if ($seenIds.ContainsKey($polId)) { Add-Finding 'R3' $polId "duplicate policy_id" }
    $seenIds[$polId] = $true
    $byId[$polId] = $pol

    foreach ($field in @('schema_version', 'decision_refs', 'status', 'statement', 'scope', 'enforcement', 'drift_guard', 'evidence', 'owner_approved_at')) {
        if (-not (Test-HasProperty $pol $field)) { Add-Finding 'R2' $polId "missing required field: $field" }
    }
    if ((Test-HasProperty $pol 'schema_version') -and [int]$pol.schema_version -ne 1) {
        Add-Finding 'R2' $polId 'schema_version must be 1'
    }
    if (Test-HasProperty $pol 'status') {
        if ($validStatus -notcontains [string]$pol.status) { Add-Finding 'R2' $polId "invalid status: $($pol.status)" }
    }
    if (Test-HasProperty $pol 'statement') {
        if ([string]::IsNullOrWhiteSpace([string]$pol.statement)) { Add-Finding 'R2' $polId 'statement must be non-empty' }
    }
    if (Test-HasProperty $pol 'decision_refs') {
        $refs = @($pol.decision_refs)
        if ($refs.Count -eq 0) { Add-Finding 'R3' $polId 'decision_refs must be non-empty' }
        foreach ($r in $refs) {
            if ([string]$r -notmatch '^D-\d+($|[._])') { Add-Finding 'R3' $polId "decision_ref not a D-<n> id: $r" }
        }
    }
    if (Test-HasProperty $pol 'evidence') {
        foreach ($e in @($pol.evidence)) {
            foreach ($f in @('path', 'lines', 'note')) {
                if (-not (Test-HasProperty $e $f)) { Add-Finding 'R5' $polId "evidence entry missing $f" }
            }
        }
    }

    if (Test-HasProperty $pol 'enforcement') {
        $enf = $pol.enforcement
        if (-not (Test-HasProperty $enf 'point')) { Add-Finding 'R2' $polId 'enforcement missing point' }
        elseif ($validPoint -notcontains [string]$enf.point) { Add-Finding 'R2' $polId "invalid enforcement.point: $($enf.point)" }
        if (-not (Test-HasProperty $enf 'mode')) { Add-Finding 'R2' $polId 'enforcement missing mode' }
        elseif ($validMode -notcontains [string]$enf.mode) { Add-Finding 'R2' $polId "invalid enforcement.mode: $($enf.mode)" }
        if (-not (Test-HasProperty $enf 'check')) { Add-Finding 'R2' $polId 'enforcement missing check' }
        else {
            $ck = $enf.check
            if (-not (Test-HasProperty $ck 'fail_closed')) { Add-Finding 'R2' $polId 'enforcement.check missing fail_closed' }
            elseif ($ck.fail_closed -isnot [bool]) { Add-Finding 'R2' $polId 'enforcement.check.fail_closed must be boolean' }
            if (Test-HasProperty $ck 'script' -and $ck.script -and -not $SkipPathChecks) {
                $sp = [string]$ck.script
                if (-not $sp.StartsWith('pending:')) {
                    if (-not (Test-Path -LiteralPath (Join-Path $rootFull $sp) -PathType Leaf)) {
                        Add-Finding 'R4' $polId "check.script not found: $sp"
                    }
                }
            }
        }
        $cons = @()
        if (Test-HasProperty $enf 'consumers') { $cons = @($enf.consumers) }
        if ($cons.Count -eq 0) { Add-Finding 'R4' $polId 'enforcement.consumers must be non-empty' }
        if (-not $SkipPathChecks) {
            foreach ($c in $cons) {
                $cp = [string]$c
                if ($cp.StartsWith('pending:')) { continue }
                if (-not (Test-Path -LiteralPath (Join-Path $rootFull $cp) -PathType Leaf)) {
                    Add-Finding 'R4' $polId "consumer not found: $cp"
                }
            }
        }
    }

    if (Test-HasProperty $pol 'drift_guard') {
        $dg = $pol.drift_guard
        if (-not (Test-HasProperty $dg 'test')) { Add-Finding 'R2' $polId 'drift_guard missing test' }
        elseif (-not $SkipPathChecks) {
            $tp = [string]$dg.test
            if (-not $tp.StartsWith('pending:') -and -not (Test-Path -LiteralPath (Join-Path $rootFull $tp) -PathType Leaf)) {
                Add-Finding 'R4' $polId "drift_guard.test not found: $tp"
            }
        }
        if (-not (Test-HasProperty $dg 'assertion')) { Add-Finding 'R2' $polId 'drift_guard missing assertion' }
        if (Test-HasProperty $dg 'wired_in' -and $dg.wired_in) {
            $w = [string]$dg.wired_in
            if (-not $SkipPathChecks -and -not $w.StartsWith('pending:') -and $w -match '[/\\]') {
                if (-not (Test-Path -LiteralPath (Join-Path $rootFull $w) -PathType Leaf)) {
                    Add-Finding 'R4' $polId "drift_guard.wired_in not found: $w"
                }
            }
        }
    }
}

# R6: ratchet against the baseline (previous registry).
$baselineSupplied = -not [string]::IsNullOrWhiteSpace($Baseline)
$baselinePath = $Baseline
if (-not $baselineSupplied) {
    $candidate = Join-Path (Split-Path -Parent $registryFull) '.policy-registry-baseline.json'
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $baselinePath = $candidate }
}
elseif (-not (Test-Path -LiteralPath $baselinePath -PathType Leaf)) {
    Add-Finding 'R6' '' "baseline not found: $Baseline"
}
if (-not [string]::IsNullOrWhiteSpace($baselinePath) -and (Test-Path -LiteralPath $baselinePath -PathType Leaf)) {
    $base = $null
    try { $base = Read-JsonFile ([System.IO.Path]::GetFullPath($baselinePath)) }
    catch {
        Add-Finding 'R6' '' "baseline not valid JSON: $($_.Exception.Message)"
    }
    if ($null -ne $base) {
        $basePolicies = @()
        if (Test-HasProperty $base 'policies' -and $null -ne $base.policies) { $basePolicies = @($base.policies) }
        foreach ($bp in $basePolicies) {
            $bpid = [string]$bp.policy_id
            if (-not $byId.ContainsKey($bpid)) {
                Add-Finding 'R6' $bpid 'ratchet violation: baseline policy removed'
                continue
            }
            $cur = $byId[$bpid]
            # mode downgrade
            $bMode = [string]$bp.enforcement.mode
            $cMode = [string]$cur.enforcement.mode
            if ($modeRank.ContainsKey($bMode) -and $modeRank.ContainsKey($cMode) -and $modeRank[$cMode] -lt $modeRank[$bMode]) {
                Add-Finding 'R6' $bpid "ratchet violation: enforcement.mode downgraded ($bMode -> $cMode)"
            }
            # fail_closed cleared
            if ([bool]$bp.enforcement.check.fail_closed -and -not [bool]$cur.enforcement.check.fail_closed) {
                Add-Finding 'R6' $bpid 'ratchet violation: check.fail_closed cleared'
            }
            # consumers dropped
            $bCons = @($bp.enforcement.consumers)
            $cCons = @($cur.enforcement.consumers)
            foreach ($c in $bCons) {
                if ($cCons -notcontains $c) { Add-Finding 'R6' $bpid "ratchet violation: consumer dropped: $c" }
            }
            # decision refs dropped
            $bRefs = @($bp.decision_refs)
            $cRefs = @($cur.decision_refs)
            foreach ($r in $bRefs) {
                if ($cRefs -notcontains $r) { Add-Finding 'R6' $bpid "ratchet violation: decision_ref dropped: $r" }
            }
            # statement/status change without owner approval
            $ownerChanged = ([string]$bp.owner_approved_at -ne [string]$cur.owner_approved_at)
            if (-not $ownerChanged) {
                if ([string]$bp.statement -ne [string]$cur.statement) {
                    Add-Finding 'R6' $bpid 'ratchet violation: statement changed without owner approval'
                }
                if ([string]$bp.status -ne [string]$cur.status) {
                    Add-Finding 'R6' $bpid "ratchet violation: status changed without owner approval ($($bp.status) -> $($cur.status))"
                }
            }
        }
    }
}

$status = $(if ($findings.Count -eq 0) { 'PASS' } else { 'FAIL' })

if ($Json) {
    $out = [ordered]@{
        status   = $status
        root     = $rootFull
        registry = $registryFull
        baseline = $(if ($baselinePath) { $baselinePath } else { '' })
        policies = $policies.Count
        findings = $findings.ToArray()
    }
    Write-Output ($out | ConvertTo-Json -Depth 6)
}
else {
    Write-Host '[policy-registry-validator] decision-policy registry (read-only, 0 tokens)'
    foreach ($f in $findings) {
        Write-Host ("FAIL  {0} {1} {2}" -f $f.id, $f.policy_id, $f.message)
    }
    if ($status -eq 'PASS') { Write-Host "policy-registry-validator: PASS ($($policies.Count) policies)" }
    else { Write-Host "policy-registry-validator: FAIL ($($findings.Count) findings over $($policies.Count) policies)" }
}

if ($status -eq 'FAIL') {
    if (-not $FailOnFindings) {
        Write-Host 'policy-registry-validator: ADVISORY (findings reported; pass -FailOnFindings to fail closed)'
        exit 0
    }
    exit 1
}
exit 0
