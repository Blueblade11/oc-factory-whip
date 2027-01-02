# human-auth-tests.ps1 - deterministic self-tests for human-auth.ps1.
# Run:  pwsh -File human-auth-tests.ps1      (PowerShell 7)
#       powershell -ExecutionPolicy Bypass -File human-auth-tests.ps1  (PS 5.1)
# Exit code 0 = all pass, 1 = at least one failure.
#
# Hermetic: every test uses its own temporary state directory under $env:TEMP;
# the real state directory (~/.config/opencode/state/human-auth) is never
# touched. The script under test is always invoked in a CHILD PowerShell
# process (same edition as this suite) so `exit N` exit codes are observed
# exactly as a caller would see them.

$ErrorActionPreference = 'Stop'

# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
$pqPath = $null
$pqDir = $PSScriptRoot
for ($i = 0; $i -lt 8 -and $pqDir; $i++) {
    foreach ($cand in @((Join-Path $pqDir 'process-quoting.ps1'), (Join-Path $pqDir 'tools\process-quoting.ps1'))) {
        if (Test-Path -LiteralPath $cand -PathType Leaf) { $pqPath = $cand; break }
    }
    if ($pqPath) { break }
    $pqDir = Split-Path -Parent $pqDir
}
if (-not $pqPath) { throw 'T1005: shared helper process-quoting.ps1 not found' }
. $pqPath

$script:Script = Join-Path $PSScriptRoot 'human-auth.ps1'
$script:Exe = (Get-Process -Id $PID).Path
$script:Pass = 0
$script:Fail = 0
$script:Failures = New-Object System.Collections.Generic.List[string]
$script:TmpRoot = Join-Path $env:TEMP ("human-auth-tests-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $script:TmpRoot | Out-Null

if (-not (Test-Path -LiteralPath $script:Script)) {
    Write-Host "FATAL: script under test not found: $($script:Script)"
    exit 1
}

# ---------------------------------------------------------------------------
# Assertion + invocation helpers
# ---------------------------------------------------------------------------
function Pass-Test([string]$Name) {
    $script:Pass++
    Write-Host "PASS  $Name"
}

function Fail-Test([string]$Name, [string]$Detail = '') {
    $script:Fail++
    $msg = $Name
    if ($Detail) { $msg = "$Name :: $Detail" }
    $script:Failures.Add($msg)
    Write-Host "FAIL  $Name"
    if ($Detail) { Write-Host "      $Detail" }
}

function Assert-True([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if ($Condition) { Pass-Test $Name } else { Fail-Test $Name $Detail }
}

function Assert-Equal([string]$Name, $Actual, $Expected) {
    if ($Actual -eq $Expected) { Pass-Test $Name }
    else { Fail-Test $Name "expected '$Expected' actual '$Actual'" }
}

function Assert-Exit([string]$Name, $Result, [int]$Expected) {
    if ($Result.Code -eq $Expected) { Pass-Test $Name }
    else {
        $snippet = ($Result.Output -replace "\s+", ' ')
        if ($snippet.Length -gt 300) { $snippet = $snippet.Substring(0, 300) }
        Fail-Test $Name "expected exit $Expected, got $($Result.Code); output: $snippet"
    }
}

function Assert-Match([string]$Name, [string]$Text, [string]$Pattern) {
    if ($Text -match $Pattern) { Pass-Test $Name }
    else { Fail-Test $Name "output did not match /$Pattern/ (length $($Text.Length))" }
}

function Assert-NoMatch([string]$Name, [string]$Text, [string]$Pattern) {
    if ($Text -notmatch $Pattern) { Pass-Test $Name }
    else { Fail-Test $Name "output unexpectedly matched /$Pattern/" }
}

function ConvertTo-JsonFileSafe([string]$Path, [string]$Content) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

function New-StateDir {
    $p = Join-Path $script:TmpRoot ("s-" + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    return $p
}

function Invoke-Ha {
    param(
        [string]$StateDir,
        [string]$Verb,
        [hashtable]$Params = @{}
    )
    $payload = @{ Verb = $Verb; StateDir = $StateDir }
    foreach ($k in $Params.Keys) {
        if ($k -eq 'Now') {
            # Prefix prevents ConvertFrom-Json from auto-converting the ISO
            # string to a local DateTime (which would lose the UTC kind).
            $payload['NowIso'] = 'ISO:' + [string]$Params[$k]
        }
        else { $payload[$k] = $Params[$k] }
    }
    $id = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $jsonPath = Join-Path $script:TmpRoot "call-$id.json"
    ConvertTo-JsonFileSafe $jsonPath (ConvertTo-Json $payload -Depth 6 -Compress)
    $wrapPath = Join-Path $script:TmpRoot "wrap-$id.ps1"
    $scriptLit = $script:Script.Replace('"', '""')
    $jsonLit = $jsonPath.Replace('"', '""')
    $wrapper = @"
`$raw = [System.IO.File]::ReadAllText("$jsonLit")
`$p = ConvertFrom-Json `$raw
`$h = @{}
foreach (`$prop in `$p.PSObject.Properties) { `$h[`$prop.Name] = `$prop.Value }
`$verb = [string]`$h['Verb']; `$h.Remove('Verb')
`$sd = [string]`$h['StateDir']; `$h.Remove('StateDir')
if (`$h.ContainsKey('NowIso')) {
    `$iso = [string]`$h['NowIso']
    if (`$iso.StartsWith('ISO:')) { `$iso = `$iso.Substring(4) }
    `$h['Now'] = [DateTime]::Parse(`$iso, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
    `$h.Remove('NowIso')
}
& "$scriptLit" `$verb -StateDir `$sd @h
exit `$LASTEXITCODE
"@
    ConvertTo-JsonFileSafe $wrapPath $wrapper
    # Capture stdout and stderr separately via files. Redirecting a native
    # command's stderr with `2>&1` raises a NativeCommandError under
    # Windows PowerShell 5.1 when $ErrorActionPreference is 'Stop'.
    $outFile = Join-Path $script:TmpRoot "out-$id.txt"
    $errFile = Join-Path $script:TmpRoot "err-$id.txt"
    $proc = Start-QuotedProcess -FilePath $script:Exe -NoNewWindow -Wait -PassThru `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $wrapPath) `
        -RedirectStandardOutput $outFile -RedirectStandardError $errFile
    $out = ''
    if (Test-Path -LiteralPath $outFile) { $out += [System.IO.File]::ReadAllText($outFile) }
    if (Test-Path -LiteralPath $errFile) { $out += [System.IO.File]::ReadAllText($errFile) }
    return @{ Code = $proc.ExitCode; Output = $out }
}

function Get-AuthId([string]$Text) {
    if ($Text -match 'Auth-Id:\s+(ha-[A-Za-z0-9\-]+)') { return $Matches[1] }
    return $null
}

function Read-LedgerRaw([string]$StateDir) {
    $p = Join-Path $StateDir 'ledger.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    return [System.IO.File]::ReadAllText($p)
}

function Read-LedgerObj([string]$StateDir) {
    $raw = Read-LedgerRaw $StateDir
    if ($null -eq $raw) { return $null }
    return ConvertFrom-Json $raw
}

function Get-Record([string]$StateDir, [string]$AuthId) {
    $ledger = Read-LedgerObj $StateDir
    if ($null -eq $ledger) { return $null }
    return $ledger.authorizations.PSObject.Properties[$AuthId].Value
}

function Read-AuditText([string]$StateDir) {
    $p = Join-Path $StateDir 'audit.jsonl'
    if (-not (Test-Path -LiteralPath $p)) { return '' }
    return [System.IO.File]::ReadAllText($p)
}

function Read-AuditEntries([string]$StateDir) {
    $text = Read-AuditText $StateDir
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($line in ($text -split "`r?`n")) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $list.Add((ConvertFrom-Json $line))
    }
    return $list.ToArray()
}

function Format-Iso($Value) {
    $dt = $null
    if ($Value -is [DateTime]) { $dt = $Value }
    else { $dt = [DateTime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind) }
    return $dt.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

function New-Request {
    # Convenience: create an authorization request with valid defaults.
    param(
        [string]$StateDir,
        [string]$Operation = 'merge-pr',
        [string]$Target = 'Blueblade11/oc-factory-whip#100',
        [string[]]$Scope = @('merge via PR API', 'no force push'),
        [string]$Consequences = 'Merges PR #100 into main via the GitHub PR merge API.',
        [int]$TtlSeconds = 900,
        [string]$Now = ''
    )
    $params = @{
        Operation    = $Operation
        Target       = $Target
        Scope        = $Scope
        Consequences = $Consequences
        Requester    = 'Oscar'
        TtlSeconds   = $TtlSeconds
    }
    if ($Now) { $params['Now'] = $Now }
    $r = Invoke-Ha -StateDir $StateDir -Verb 'new' -Params $params
    return $r
}

# Base clock for deterministic TTL tests (string form; converted in the child).
$T0 = '2026-12-16T12:00:00Z'
$T0Plus120 = Format-Iso ([DateTime]::Parse($T0, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).AddSeconds(120).ToString('o'))

Write-Host "== human-auth tests ($($PSVersionTable.PSVersion)) =="

# ===========================================================================
# 1. Explicit approval - full happy path
# ===========================================================================
Write-Host "-- area 1: explicit approval (happy path)"
$s = New-StateDir
$r = New-Request -StateDir $s
Assert-Exit '1.1 new exits 0' $r 0
$authId = Get-AuthId $r.Output
Assert-True '1.2 new prints Auth-Id' ($null -ne $authId) $r.Output
Assert-Match '1.3 new prints presentation card' $r.Output 'HUMAN AUTHORIZATION REQUEST'
Assert-Match '1.4 card shows operation/target/scope' $r.Output 'merge-pr[\s\S]*Blueblade11/oc-factory-whip#100[\s\S]*merge via PR API'
$rec = Get-Record $s $authId
Assert-Equal '1.5 ledger status Pending' $rec.status 'Pending'

$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId }
Assert-Exit '1.6 check before decision refuses (exit 1)' $r 1
Assert-Match '1.7 check refusal says Pending' $r.Output 'Refused\(Pending\)'

$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = 'approved - merge-pr as scoped above' }
Assert-Exit '1.8 explicit approval recorded (exit 0)' $r 0
Assert-Equal '1.9 status Approved' (Get-Record $s $authId).status 'Approved'

$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId }
Assert-Exit '1.10 check (id-only) executable' $r 0
Assert-Match '1.11 check reports Executable' $r.Output 'Executable:'

$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('no force push', 'merge via PR API') }
Assert-Exit '1.12 check with re-presented scope (order-insensitive) executable' $r 0

$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId }
Assert-Exit '1.13 consume without scope re-presentation refused' $r 1
Assert-Equal '1.14 refused consume left status Approved' (Get-Record $s $authId).status 'Approved'

$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '1.15 consume with matching scope succeeds' $r 0
Assert-Equal '1.16 status Consumed' (Get-Record $s $authId).status 'Consumed'
Assert-True '1.17 consumedAt recorded' ($null -ne (Get-Record $s $authId).consumedAt)

$artifact = Join-Path $script:TmpRoot 'gh-pr-100.json'
ConvertTo-JsonFileSafe $artifact '{"number":100,"state":"MERGED","mergeCommit":{"oid":"abc123def4567890"},"mergedBy":{"login":"Blueblade11"},"isDraft":false,"baseRefName":"main"}'
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $artifact; Expect = 'state=MERGED;number=100;mergeCommit.oid=abc123def4567890;mergedBy.login=Blueblade11;isDraft=false'; Evidence = 'gh pr view read-back' }
Assert-Exit '1.18 verify-result success (exit 0)' $r 0
Assert-Equal '1.19 verification outcome verified' (Get-Record $s $authId).verification.outcome 'verified'

$r = Invoke-Ha -StateDir $s -Verb 'complete' -Params @{ Id = $authId; Outcome = 'success'; Evidence = 'PR #100 merged; merge commit abc123def4567890' }
Assert-Exit '1.20 complete success (exit 0)' $r 0
Assert-Equal '1.21 status Completed (auto-discarded)' (Get-Record $s $authId).status 'Completed'

$r = Invoke-Ha -StateDir $s -Verb 'status' -Params @{}
Assert-Exit '1.22 status exits 0' $r 0
Assert-Match '1.23 status shows Completed record' $r.Output 'Completed[\s\S]*merge-pr[\s\S]*Blueblade11/oc-factory-whip#100'

$events = Read-AuditEntries $s
$eventNames = @($events | ForEach-Object { $_.event })
Assert-True '1.24 audit contains created event' ($eventNames -contains 'created')
Assert-True '1.25 audit contains decision event' ($eventNames -contains 'decision')
Assert-True '1.26 audit contains consumed event' ($eventNames -contains 'consumed')
Assert-True '1.27 audit contains verify event' ($eventNames -contains 'verify')
Assert-True '1.28 audit contains completed event' ($eventNames -contains 'completed')

# ===========================================================================
# 2. Rejected authorization
# ===========================================================================
Write-Host "-- area 2: rejected authorization"
$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'rejected'; By = 'Blu'; Response = 'rejected - not now' }
Assert-Exit '2.1 explicit rejection recorded (exit 0)' $r 0
Assert-Equal '2.2 status Rejected' (Get-Record $s $authId).status 'Rejected'
$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId }
Assert-Exit '2.3 check refused on Rejected' $r 1
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '2.4 consume refused on Rejected' $r 1
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $artifact; Expect = 'state=MERGED' }
Assert-Exit '2.5 verify-result refused on Rejected' $r 1
$r = Invoke-Ha -StateDir $s -Verb 'complete' -Params @{ Id = $authId; Outcome = 'failure'; Evidence = 'n/a' }
Assert-Exit '2.6 complete refused on Rejected' $r 1
Assert-Equal '2.7 status still Rejected (never executed)' (Get-Record $s $authId).status 'Rejected'

# ===========================================================================
# 3. Missing or ambiguous approval (fail-closed)
# ===========================================================================
Write-Host "-- area 3: missing / ambiguous approval"
$s = New-StateDir
$r = New-Request -StateDir $s
$idMissing = Get-AuthId $r.Output
$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $idMissing; Decision = 'approved'; By = 'Blu'; Response = '' }
Assert-Exit '3.1 approved decision with empty response refused (exit 1)' $r 1
Assert-Equal '3.2 empty response recorded as Rejected' (Get-Record $s $idMissing).status 'Rejected'

$r = New-Request -StateDir $s
$idAmbig = Get-AuthId $r.Output
$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $idAmbig; Decision = 'approved'; By = 'Blu'; Response = 'maybe later?' }
Assert-Exit '3.3 question response refused (exit 1)' $r 1
Assert-Equal '3.4 question recorded as Rejected' (Get-Record $s $idAmbig).status 'Rejected'

$r = New-Request -StateDir $s
$idCond = Get-AuthId $r.Output
$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $idCond; Decision = 'approved'; By = 'Blu'; Response = 'yes, but only if the tests pass first' }
Assert-Exit '3.5 conditional response refused (exit 1)' $r 1
Assert-Equal '3.6 conditional response recorded as Rejected' (Get-Record $s $idCond).status 'Rejected'

$r = New-Request -StateDir $s
$idNo = Get-AuthId $r.Output
$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $idNo; Decision = 'approved'; By = 'Blu'; Response = 'no, do not merge that' }
Assert-Exit '3.7 negative response refused (exit 1)' $r 1
Assert-Equal '3.8 negative response recorded as Rejected' (Get-Record $s $idNo).status 'Rejected'

$r = New-Request -StateDir $s
$idNoKeyword = Get-AuthId $r.Output
$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $idNoKeyword; Decision = 'approved'; By = 'Blu'; Response = 'ok' }
Assert-Exit '3.9 response without affirmative keyword refused (exit 1)' $r 1
Assert-Equal '3.10 keyword-less response recorded as Rejected' (Get-Record $s $idNoKeyword).status 'Rejected'

$r = New-Request -StateDir $s
$idSilent = Get-AuthId $r.Output
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $idSilent; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '3.11 no decision (silence) -> consume refused' $r 1
Assert-Equal '3.12 silence leaves authorization Pending (never approved)' (Get-Record $s $idSilent).status 'Pending'

$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $idSilent; Decision = 'approved'; By = 'Blu'; Response = 'I approve merging PR #100 as scoped above' }
Assert-Exit '3.13 clear explicit approval accepted (exit 0)' $r 0
Assert-Equal '3.14 explicit approval status Approved' (Get-Record $s $idSilent).status 'Approved'

$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $idSilent; Decision = 'approved'; By = 'Blu'; Response = 'approved again' }
Assert-Exit '3.15 second decide refused (decision already recorded)' $r 1

# ===========================================================================
# 4. Authorization scope enforcement
# ===========================================================================
Write-Host "-- area 4: scope enforcement + hash tamper detection"
$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = 'approved - merge PR #100 as scoped' }

$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#101'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '4.1 check with different target refused' $r 1
Assert-Match '4.2 check refusal reason ScopeMismatch' $r.Output 'ScopeMismatch'

$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push', 'also delete branch') }
Assert-Exit '4.3 check with expanded scope refused' $r 1

$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId; Operation = 'force-push'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '4.4 check with different operation refused' $r 1

$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#101'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '4.5 consume with different target refused (no state change)' $r 1
Assert-Equal '4.6 refused consume leaves status Approved' (Get-Record $s $authId).status 'Approved'

$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API') }
Assert-Exit '4.7 consume with narrowed/subset scope refused' $r 1

$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId; Operation = 'merge-pr' }
Assert-Exit '4.8 partial scope re-presentation -> usage error (exit 2)' $r 2

# scope-hash tamper detection: overwrite stored scopeHash with zeros
$ledgerPath = Join-Path $s 'ledger.json'
$raw = [System.IO.File]::ReadAllText($ledgerPath)
$tampered = [regex]::Replace($raw, '"scopeHash":\s*"[0-9a-f]+"', '"scopeHash": "' + ('0' * 64) + '"')
Assert-True '4.9 tamper setup changed ledger' ($raw -ne $tampered)
ConvertTo-JsonFileSafe $ledgerPath $tampered
$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '4.10 tampered scopeHash -> check refused' $r 1
Assert-Match '4.11 tampered scopeHash reason ScopeMismatch' $r.Output 'ScopeMismatch'
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '4.12 tampered scopeHash -> consume refused' $r 1
Assert-Equal '4.13 tampered consume left status Approved' (Get-Record $s $authId).status 'Approved'

# ===========================================================================
# 5. Authorization reuse prevention
# ===========================================================================
Write-Host "-- area 5: reuse prevention"
$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = 'approved - merge PR #100' }
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '5.1 first consume succeeds' $r 0
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '5.2 second consume refused (single-use)' $r 1
$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId }
Assert-Exit '5.3 check refused after consume' $r 1
Assert-Match '5.4 check reports Consumed' $r.Output 'Refused\(Consumed\)'

$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $artifact; Expect = 'state=MERGED;number=100' }
Assert-Exit '5.5 verify-result succeeds on Consumed' $r 0
$r = Invoke-Ha -StateDir $s -Verb 'complete' -Params @{ Id = $authId; Outcome = 'success'; Evidence = 'done' }
Assert-Exit '5.6 complete succeeds after verification' $r 0
foreach ($verb in @('consume', 'verify-result', 'complete', 'discard')) {
    $p = @{ Id = $authId }
    if ($verb -eq 'consume') { $p.Operation = 'merge-pr'; $p.Target = 'Blueblade11/oc-factory-whip#100'; $p.Scope = @('merge via PR API', 'no force push') }
    if ($verb -eq 'verify-result') { $p.Artifact = $artifact; $p.Expect = 'number=100' }
    if ($verb -eq 'complete') { $p.Outcome = 'failure'; $p.Evidence = 'x' }
    if ($verb -eq 'discard') { $p.Reason = 'x' }
    $r = Invoke-Ha -StateDir $s -Verb $verb -Params $p
    Assert-Exit "5.7 post-complete $verb refused" $r 1
}
# fresh authorization works for a new operation (new id)
$r = New-Request -StateDir $s -Target 'Blueblade11/oc-factory-whip#101'
$newId = Get-AuthId $r.Output
Assert-True '5.8 fresh request produces new id' ($newId -ne $authId -and $null -ne $newId)
$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $newId; Decision = 'approved'; By = 'Blu'; Response = 'approved - merge PR #101' }
Assert-Exit '5.9 fresh authorization approved' $r 0
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $newId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#101'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '5.10 fresh authorization consumes for its own target' $r 0
# old authorization cannot be reused for the new target
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#101'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '5.11 completed authorization cannot be reused for another PR' $r 1

# ===========================================================================
# 6. Expiration / discard behavior
# ===========================================================================
Write-Host "-- area 6: expiration + discard"
$s = New-StateDir
$r = New-Request -StateDir $s -TtlSeconds 60 -Now $T0
$idExp = Get-AuthId $r.Output
$rec = Get-Record $s $idExp
$expIso = Format-Iso $rec.expiresAt
Assert-Equal '6.1 expiresAt = creation + ttl' $expIso '2026-12-16T12:01:00Z'
$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $idExp; Decision = 'approved'; By = 'Blu'; Response = 'approved'; Now = '2026-12-16T12:00:30Z' }
Assert-Exit '6.2 approval within TTL accepted' $r 0
$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $idExp; Now = $T0Plus120 }
Assert-Exit '6.3 check after TTL refused' $r 1
Assert-Match '6.4 check says Expired' $r.Output 'Refused\(Expired\)'
Assert-Equal '6.5 lazy expiry recorded status Expired' (Get-Record $s $idExp).status 'Expired'
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $idExp; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push'); Now = $T0Plus120 }
Assert-Exit '6.6 consume on expired refused' $r 1

# expire sweep
$s = New-StateDir
$r = New-Request -StateDir $s -TtlSeconds 60 -Now $T0
$idA = Get-AuthId $r.Output
$r = New-Request -StateDir $s -TtlSeconds 3600 -Now $T0 -Target 'Blueblade11/oc-factory-whip#102'
$idB = Get-AuthId $r.Output
$r = Invoke-Ha -StateDir $s -Verb 'expire' -Params @{ Now = $T0Plus120 }
Assert-Exit '6.7 expire sweep exits 0' $r 0
Assert-Match '6.8 expire sweep reports one expired' $r.Output '1 authorization\(s\) marked Expired'
Assert-Equal '6.9 overdue Pending marked Expired' (Get-Record $s $idA).status 'Expired'
Assert-Equal '6.10 non-overdue stays Pending' (Get-Record $s $idB).status 'Pending'

# explicit discard
$r = New-Request -StateDir $s
$idD = Get-AuthId $r.Output
$r = Invoke-Ha -StateDir $s -Verb 'discard' -Params @{ Id = $idD; Reason = 'operation cancelled' }
Assert-Exit '6.11 explicit discard exits 0' $r 0
Assert-Equal '6.12 status Discarded' (Get-Record $s $idD).status 'Discarded'
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $idD; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '6.13 consume on Discarded refused' $r 1
$r = Invoke-Ha -StateDir $s -Verb 'discard' -Params @{ Id = $idD; Reason = 'again' }
Assert-Exit '6.14 second discard refused (already finalized)' $r 1

# discard mid-flight (Consumed) abandons the authorization
$s = New-StateDir
$r = New-Request -StateDir $s
$idM = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $idM; Decision = 'approved'; By = 'Blu'; Response = 'approved' }
$null = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $idM; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
$r = Invoke-Ha -StateDir $s -Verb 'discard' -Params @{ Id = $idM; Reason = 'abandoned mid-flight' }
Assert-Exit '6.15 discard a Consumed authorization' $r 0
$r = Invoke-Ha -StateDir $s -Verb 'complete' -Params @{ Id = $idM; Outcome = 'failure'; Evidence = 'abandoned' }
Assert-Exit '6.16 complete refused after discard' $r 1
Assert-Equal '6.17 status Discarded after mid-flight discard' (Get-Record $s $idM).status 'Discarded'

# ===========================================================================
# 7. Failed operations and retries
# ===========================================================================
Write-Host "-- area 7: failed operations + retries"
$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = 'approved - merge PR #100' }
$null = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $artifact; Expect = 'state=OPEN' }
Assert-Exit '7.1 failing verification exits 1' $r 1
Assert-Equal '7.2 verification outcome failed' (Get-Record $s $authId).verification.outcome 'failed'
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $artifact; Expect = 'state=MERGED' }
Assert-Exit '7.2a re-verification after a recorded result refused' $r 1
Assert-Match '7.2b refusal names the existing verification' $r.Output 'already recorded'
$r = Invoke-Ha -StateDir $s -Verb 'complete' -Params @{ Id = $authId; Outcome = 'success'; Evidence = 'claiming success' }
Assert-Exit '7.3 complete success refused after failed verification' $r 1
Assert-Equal '7.4 status still Consumed (not Completed)' (Get-Record $s $authId).status 'Consumed'
$r = Invoke-Ha -StateDir $s -Verb 'complete' -Params @{ Id = $authId; Outcome = 'failure'; Evidence = 'merge API returned 405; PR state OPEN' }
Assert-Exit '7.5 complete failure with evidence accepted' $r 0
Assert-Equal '7.6 failed outcome Completed (authorization discarded)' (Get-Record $s $authId).status 'Completed'
Assert-Equal '7.7 recorded outcome=failure' (Get-Record $s $authId).result.outcome 'failure'
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '7.8 retry with old authorization refused' $r 1

# retry requires a FRESH authorization (new request + approval + consume)
$r = New-Request -StateDir $s
$retryId = Get-AuthId $r.Output
Assert-True '7.9 retry needs a fresh authorization id' ($retryId -ne $authId)
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $retryId; Decision = 'approved'; By = 'Blu'; Response = 'approved - retry merge PR #100' }
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $retryId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '7.10 fresh authorization consumes for the retry' $r 0

# materially different operation/retry never reuses an approval
$r = New-Request -StateDir $s
$diffId = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $diffId; Decision = 'approved'; By = 'Blu'; Response = 'approved' }
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $diffId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#200'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '7.11 materially different target refused' $r 1
$r = Invoke-Ha -StateDir $s -Verb 'complete' -Params @{ Id = $diffId; Outcome = 'success'; Evidence = 'x' }
Assert-Exit '7.12 complete refused while not consumed' $r 1

# ===========================================================================
# 8. Credential and secret redaction
# ===========================================================================
Write-Host "-- area 8: credential + secret redaction"
$ghToken = 'ghp_' + ('A' * 36)
$bearerTok = 'Bearer ' + ('Z' * 24)
$apiAssign = 'api_key=' + ('Q' * 16)
$privKey = '-----BEGIN RSA PRIVATE KEY-----' + "`n" + 'MIIEowIBAAKCAQEA' + "`n" + '-----END RSA PRIVATE KEY-----'

$s = New-StateDir
$r = Invoke-Ha -StateDir $s -Verb 'redact' -Params @{ Text = "token is $ghToken end" }
Assert-Exit '8.1 redact verb exits 0' $r 0
Assert-Match '8.2 github token redacted' $r.Output '\[REDACTED:GITHUB_TOKEN\]'
Assert-NoMatch '8.3 raw github token absent from redact output' $r.Output ([regex]::Escape($ghToken))
$r = Invoke-Ha -StateDir $s -Verb 'redact' -Params @{ Text = "header $bearerTok and $apiAssign" }
Assert-NoMatch '8.4 raw bearer token absent' $r.Output ([regex]::Escape('Z' * 24))
Assert-NoMatch '8.5 raw api key absent' $r.Output ([regex]::Escape('Q' * 16))
$r = Invoke-Ha -StateDir $s -Verb 'redact' -Params @{ Text = $privKey }
Assert-Match '8.6 private key redacted' $r.Output '\[REDACTED:PRIVATE_KEY\]'
Assert-NoMatch '8.7 raw private key body absent' $r.Output 'MIIEowIBAAKCAQEA'

$secretFile = Join-Path $script:TmpRoot 'secret-input.txt'
ConvertTo-JsonFileSafe $secretFile "deploy using $ghToken now"
$r = Invoke-Ha -StateDir $s -Verb 'redact' -Params @{ File = $secretFile }
Assert-Match '8.8 redact -File masks secret' $r.Output '\[REDACTED:GITHUB_TOKEN\]'
Assert-NoMatch '8.9 redact -File raw secret absent' $r.Output ([regex]::Escape($ghToken))

# every recorded field: operation/target/scope/consequences/context/response/evidence
$s = New-StateDir
$r = New-Request -StateDir $s -Operation "merge-pr ($ghToken)" -Target 'Blueblade11/oc-factory-whip#100' -Scope @("merge via PR API ($ghToken)", 'no force push') -Consequences "uses $apiAssign to merge"
Assert-Exit '8.10 new with secret-bearing fields succeeds' $r 0
$authId = Get-AuthId $r.Output
Assert-NoMatch '8.11 raw token absent from new output' $r.Output ([regex]::Escape($ghToken))
$r = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = "approved using $ghToken as scoped" }
Assert-Exit '8.12 decide response with secret approved' $r 0
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = "merge-pr ($ghToken)"; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @("merge via PR API ($ghToken)", 'no force push') }
Assert-Exit '8.13 scope re-presentation with same secret still matches hash' $r 0
$artifactSecret = Join-Path $script:TmpRoot 'artifact-secret.json'
ConvertTo-JsonFileSafe $artifactSecret ('{"number":100,"state":"MERGED","note":"token ' + $ghToken + '"}')
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $artifactSecret; Expect = "state=MERGED;note=token $ghToken"; Evidence = "verified with $bearerTok" }
Assert-Exit '8.14 verify-result with secret-bearing artifact/evidence succeeds' $r 0
$r = Invoke-Ha -StateDir $s -Verb 'complete' -Params @{ Id = $authId; Outcome = 'success'; Evidence = "completed with $privKey" }
Assert-Exit '8.15 complete with secret evidence succeeds' $r 0

$ledgerText = Read-LedgerRaw $s
$auditText = Read-AuditText $s
Assert-NoMatch '8.16 raw github token absent from ledger.json' $ledgerText ([regex]::Escape($ghToken))
Assert-NoMatch '8.17 raw github token absent from audit.jsonl' $auditText ([regex]::Escape($ghToken))
Assert-NoMatch '8.18 raw api key absent from ledger.json' $ledgerText ([regex]::Escape('Q' * 16))
Assert-NoMatch '8.19 raw bearer token absent from ledger.json' $ledgerText ([regex]::Escape('Z' * 24))
Assert-NoMatch '8.20 raw bearer token absent from audit.jsonl' $auditText ([regex]::Escape('Z' * 24))
Assert-NoMatch '8.21 raw private key absent from ledger.json' $ledgerText 'MIIEowIBAAKCAQEA'
Assert-NoMatch '8.22 raw private key absent from audit.jsonl' $auditText 'MIIEowIBAAKCAQEA'
Assert-Match '8.23 redaction markers present in ledger' $ledgerText '\[REDACTED:GITHUB_TOKEN\]'
Assert-Match '8.24 redaction markers present in audit' $auditText '\[REDACTED:GITHUB_TOKEN\]'
$rec = Get-Record $s $authId
Assert-Match '8.25 decision response stored redacted' $rec.decision.response '\[REDACTED:GITHUB_TOKEN\]'
Assert-NoMatch '8.26 verification checks actual stored redacted' (ConvertTo-Json $rec.verification.checks -Depth 6) ([regex]::Escape($ghToken))
Assert-NoMatch '8.27 result evidence stored redacted' ($rec.result.evidence) 'MIIEowIBAAKCAQEA'

# ===========================================================================
# 9. Successful GitHub operation verification (simulated gh pr view fixture)
# ===========================================================================
Write-Host "-- area 9: GitHub operation verification fixture"
$ghFixture = Join-Path $script:TmpRoot 'gh-pr-view-100.json'
ConvertTo-JsonFileSafe $ghFixture '{"number":100,"state":"MERGED","mergedAt":"2026-12-16T12:30:00Z","mergeCommit":{"oid":"9f2c1e4b"},"headRefName":"docs/current-status-reconciliation-20261216","baseRefName":"main","mergedBy":{"login":"Blueblade11"},"isDraft":false}'

$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = 'approved - merge PR #100 via PR API as scoped' }
$null = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $ghFixture; Expect = 'state=MERGED;number=100;mergeCommit.oid=9f2c1e4b;baseRefName=main;mergedBy.login=Blueblade11;isDraft=false'; Evidence = 'gh pr view 100 --json read-back' }
Assert-Exit '9.1 gh pr view fixture verification passes' $r 0
$rec = Get-Record $s $authId
Assert-Equal '9.2 six expectations evaluated' @($rec.verification.checks).Count 6
Assert-True '9.3 every expectation matched' (@($rec.verification.checks | Where-Object { $_.match -ne $true }).Count -eq 0)
$r = Invoke-Ha -StateDir $s -Verb 'complete' -Params @{ Id = $authId; Outcome = 'success'; Evidence = 'PR #100 MERGED, merge commit 9f2c1e4b' }
Assert-Exit '9.4 success completion after verification' $r 0

# wrong expectation -> verification failed -> success completion refused
$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = 'approved' }
$null = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $ghFixture; Expect = 'state=OPEN;mergeCommit.oid=0000' }
Assert-Exit '9.5 wrong expectations fail verification (exit 1)' $r 1
Assert-Match '9.6 failure lists mismatches' $r.Output 'mismatch: state: expected ''OPEN'' actual ''MERGED'''
$r = Invoke-Ha -StateDir $s -Verb 'complete' -Params @{ Id = $authId; Outcome = 'success'; Evidence = 'not actually merged' }
Assert-Exit '9.7 success completion refused after failed verification' $r 1
$r = Invoke-Ha -StateDir $s -Verb 'complete' -Params @{ Id = $authId; Outcome = 'failure'; Evidence = 'PR not in expected state' }
Assert-Exit '9.8 failure completion accepted with evidence' $r 0

# cross-target authorization refused: authorization for #100 never authorizes #101
$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = 'approved - merge PR #100 only' }
$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#101'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '9.9 cross-target check refused' $r 1
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#101'; Scope = @('merge via PR API', 'no force push') }
Assert-Exit '9.10 cross-target consume refused' $r 1
Assert-Equal '9.11 cross-target refusal did not consume' (Get-Record $s $authId).status 'Approved'
$null = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
$fixture101 = Join-Path $script:TmpRoot 'gh-pr-view-101.json'
ConvertTo-JsonFileSafe $fixture101 '{"number":101,"state":"MERGED","mergeCommit":{"oid":"deadbeef"}}'
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $fixture101; Expect = 'number=100' }
Assert-Exit '9.12 verification against wrong-PR read-back fails' $r 1

# verify-result usage errors
$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = 'approved' }
$null = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = (Join-Path $script:TmpRoot 'missing-artifact.json'); Expect = 'state=MERGED' }
Assert-Exit '9.13 missing artifact -> exit 2' $r 2
$badJson = Join-Path $script:TmpRoot 'bad-artifact.json'
ConvertTo-JsonFileSafe $badJson 'not-json{{{'
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $badJson; Expect = 'state=MERGED' }
Assert-Exit '9.14 invalid JSON artifact -> exit 2' $r 2
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $ghFixture; Expect = 'no-equals-sign' }
Assert-Exit '9.15 malformed Expect pair -> exit 2' $r 2
# verify-result before consume is refused
$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = 'approved' }
$r = Invoke-Ha -StateDir $s -Verb 'verify-result' -Params @{ Id = $authId; Artifact = $ghFixture; Expect = 'state=MERGED' }
Assert-Exit '9.16 verify-result before consume refused' $r 1

# ===========================================================================
# Hygiene: usage errors, corrupt state, locking, audit integrity, isolation
# ===========================================================================
Write-Host "-- hygiene"

$s = New-StateDir
$r = Invoke-Ha -StateDir $s -Verb '' -Params @{}
Assert-Exit 'H1 no verb -> exit 2' $r 2
Assert-Match 'H2 no verb lists verbs' $r.Output 'Verbs: new, decide, check'
$r = Invoke-Ha -StateDir $s -Verb 'frobnicate' -Params @{}
Assert-Exit 'H3 unknown verb -> exit 2' $r 2
Assert-Match 'H4 unknown verb message' $r.Output "unknown verb 'frobnicate'"
$r = Invoke-Ha -StateDir $s -Verb 'new' -Params @{ Target = 'x'; Scope = @('s'); Consequences = 'c' }
Assert-Exit 'H5 new missing Operation -> exit 2' $r 2
$r = Invoke-Ha -StateDir $s -Verb 'new' -Params @{ Operation = 'op'; Target = 'x'; Scope = @('s') }
Assert-Exit 'H6 new missing Consequences -> exit 2' $r 2
$r = Invoke-Ha -StateDir $s -Verb 'new' -Params @{ Operation = 'op'; Target = 'x'; Consequences = 'c' }
Assert-Exit 'H7 new without Scope -> exit 2' $r 2
$r = Invoke-Ha -StateDir $s -Verb 'new' -Params @{ Operation = 'op'; Target = 'x'; Scope = @('s'); Consequences = 'c'; TtlSeconds = 5 }
Assert-Exit 'H8 new TTL below minimum -> exit 2' $r 2
$r = Invoke-Ha -StateDir $s -Verb 'new' -Params @{ Operation = 'op'; Target = 'x'; Scope = @('s'); Consequences = 'c'; TtlSeconds = 999999 }
Assert-Exit 'H9 new TTL above maximum -> exit 2' $r 2
$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{}
Assert-Exit 'H10 check without Id -> exit 2' $r 2

# empty state is read-only and reports no records
$s = New-StateDir
$r = Invoke-Ha -StateDir $s -Verb 'status' -Params @{}
Assert-Exit 'H11 status on empty state exits 0' $r 0
Assert-Match 'H12 status empty message' $r.Output 'No authorizations recorded'
Assert-True 'H13 status on empty state creates no ledger' (-not (Test-Path -LiteralPath (Join-Path $s 'ledger.json')))
Assert-True 'H14 status on empty state creates no audit' (-not (Test-Path -LiteralPath (Join-Path $s 'audit.jsonl')))

# unknown authorization id -> exit 2
$r = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = 'ha-does-not-exist' }
Assert-Exit 'H15 unknown auth id -> exit 2' $r 2
Assert-Match 'H16 unknown auth id message' $r.Output 'unknown authorization id'

# a state dir that does not exist yet: clear error, no directory created
$missingDir = Join-Path $script:TmpRoot ('missing-' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$r = Invoke-Ha -StateDir $missingDir -Verb 'check' -Params @{ Id = 'ha-x' }
Assert-Exit 'H16a check on missing state dir -> exit 2' $r 2
Assert-Match 'H16b missing state dir message' $r.Output 'state directory not found'
Assert-True 'H16c missing state dir not created by a refused verb' (-not (Test-Path -LiteralPath $missingDir))
$r = Invoke-Ha -StateDir $missingDir -Verb 'expire' -Params @{}
Assert-Exit 'H16d expire on missing state dir exits 0' $r 0
Assert-Match 'H16e expire on missing state dir reports zero' $r.Output '0 authorization\(s\) marked Expired'

# status is read-only (no audit line, ledger unchanged)
$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$beforeLedger = Read-LedgerRaw $s
$beforeAudit = (Read-AuditEntries $s).Count
$r = Invoke-Ha -StateDir $s -Verb 'status' -Params @{}
Assert-Exit 'H17 status on populated state exits 0' $r 0
Assert-Equal 'H18 status added no audit lines' (Read-AuditEntries $s).Count $beforeAudit
Assert-Equal 'H19 status did not modify ledger' (Read-LedgerRaw $s) $beforeLedger

# corrupt ledger: hard stop, never silently repaired
$s = New-StateDir
$ledgerPath = Join-Path $s 'ledger.json'
ConvertTo-JsonFileSafe $ledgerPath 'this is not json {{{'
$r = Invoke-Ha -StateDir $s -Verb 'status' -Params @{}
Assert-Exit 'H20 corrupt ledger -> exit 2' $r 2
Assert-Match 'H21 corrupt ledger message' $r.Output 'corrupt ledger'
$r = Invoke-Ha -StateDir $s -Verb 'new' -Params @{ Operation = 'op'; Target = 'x'; Scope = @('s'); Consequences = 'c' }
Assert-Exit 'H22 new on corrupt ledger -> exit 2' $r 2
Assert-Equal 'H23 corrupt ledger preserved byte-identical' (Read-LedgerRaw $s) 'this is not json {{{'
$leftovers = @(Get-ChildItem -LiteralPath $s -Filter 'ledger.json.tmp-*' -ErrorAction SilentlyContinue)
Assert-True 'H24 no temp files left after corrupt-ledger refusal' ($leftovers.Count -eq 0) "found $($leftovers.Count) temp file(s)"

# unsupported ledger version -> hard stop
$s = New-StateDir
ConvertTo-JsonFileSafe (Join-Path $s 'ledger.json') '{"version":99,"authorizations":{}}'
$r = Invoke-Ha -StateDir $s -Verb 'status' -Params @{}
Assert-Exit 'H25 unsupported ledger version -> exit 2' $r 2
Assert-Match 'H26 version message' $r.Output 'unsupported or missing ledger version'

# single-writer lock: a held lock blocks a second writer (bounded wait), then works after release
$s = New-StateDir
$null = Invoke-Ha -StateDir $s -Verb 'status' -Params @{}
$lockPath = Join-Path $s 'state.lock'
$lockStream = [System.IO.FileStream]::new($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
try {
    $r = Invoke-Ha -StateDir $s -Verb 'new' -Params @{ Operation = 'op'; Target = 'x'; Scope = @('s'); Consequences = 'c'; LockTimeoutSec = 1 }
    Assert-Exit 'H27 held lock blocks writer (exit 2 after timeout)' $r 2
    Assert-Match 'H28 lock timeout message' $r.Output 'could not acquire the state lock'
}
finally {
    $lockStream.Dispose()
}
$r = Invoke-Ha -StateDir $s -Verb 'new' -Params @{ Operation = 'op'; Target = 'x'; Scope = @('s'); Consequences = 'c'; LockTimeoutSec = 2 }
Assert-Exit 'H29 writer succeeds once lock is released' $r 0

# audit trail append-only integrity: prior content is an immutable prefix
$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$prefix = Read-AuditText $s
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = 'approved' }
$null = Invoke-Ha -StateDir $s -Verb 'check' -Params @{ Id = $authId }
$null = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
$later = Read-AuditText $s
Assert-True 'H30 audit trail is append-only (earlier content is exact prefix)' ($later.StartsWith($prefix))
$entries = Read-AuditEntries $s
Assert-True 'H31 every audit line parses as JSON with at/authId/event' (@($entries | Where-Object { -not $_.at -or -not $_.event }).Count -eq 0)
Assert-True 'H32 audit has no blank lines' (-not ($later -match "`n`r?`n"))
$firstLine = ($later -split "`r?`n")[0]
$null = Invoke-Ha -StateDir $s -Verb 'expire' -Params @{}
$afterExpire = Read-AuditText $s
Assert-Equal 'H33 first audit line immutable after later operations' (($afterExpire -split "`r?`n")[0]) $firstLine

# state-dir isolation: authorizations never leak between state dirs
$sA = New-StateDir
$sB = New-StateDir
$r = New-Request -StateDir $sA
$authId = Get-AuthId $r.Output
$r = Invoke-Ha -StateDir $sB -Verb 'status' -Params @{}
Assert-Exit 'H34 status in other state dir exits 0' $r 0
Assert-Match 'H35 other state dir has no records' $r.Output 'No authorizations recorded'
$r = Invoke-Ha -StateDir $sB -Verb 'check' -Params @{ Id = $authId }
Assert-Exit 'H36 authorization id unknown in other state dir (exit 2)' $r 2
Assert-True 'H37 state dirs isolated on disk' ((Test-Path -LiteralPath (Join-Path $sA 'ledger.json')) -and -not (Test-Path -LiteralPath (Join-Path $sB 'ledger.json')))

# state files: only expected artifacts + no temp leftovers after successful writes
$s = New-StateDir
$r = New-Request -StateDir $s
$authId = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $authId; Decision = 'approved'; By = 'Blu'; Response = 'approved' }
$null = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $authId; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API', 'no force push') }
$names = @(Get-ChildItem -LiteralPath $s -Force | ForEach-Object { $_.Name } | Sort-Object)
$unexpected = @($names | Where-Object { $_ -notin @('ledger.json', 'audit.jsonl', 'state.lock') })
Assert-True 'H38 state dir contains only ledger/audit/lock after successful writes' ($unexpected.Count -eq 0) ("unexpected: " + ($unexpected -join ', '))

# single-element scope survives the JSON ledger round-trip and still matches
$s = New-StateDir
$r = New-Request -StateDir $s -Scope @('merge via PR API')
$idSingle = Get-AuthId $r.Output
$null = Invoke-Ha -StateDir $s -Verb 'decide' -Params @{ Id = $idSingle; Decision = 'approved'; By = 'Blu'; Response = 'approved' }
$r = Invoke-Ha -StateDir $s -Verb 'consume' -Params @{ Id = $idSingle; Operation = 'merge-pr'; Target = 'Blueblade11/oc-factory-whip#100'; Scope = @('merge via PR API') }
Assert-Exit 'H39 single-element scope consume succeeds after ledger round-trip' $r 0

# ===========================================================================
# 10. D-241 lint-preamble (T1112 / #1088): five-part preamble before card
# ===========================================================================
Write-Host "-- area 10: D-241 lint-preamble"

$validPreamble = @'
**What will happen (plain language):** Copy the reviewed file to the target path.
**Why human authorization is required:** Live config changes need explicit approval.
**What changes:** Only the target file is overwritten.
**Risk and exact scope:** Scope is deploy,verify for one target; reversible from backup.
**If you reject:** Nothing changes and a fresh request is needed later.
==================== HUMAN AUTHORIZATION REQUEST ====================
Auth-Id:       ha-20261229220000-00000000
======================================================================
'@
$s = New-StateDir
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{ Text = $validPreamble }
Assert-Exit 'L1 valid preamble + card passes (exit 0)' $r 0
Assert-Match 'L2 pass output names PASS' $r.Output 'lint-preamble: PASS'
Assert-True 'L3 lint-preamble creates no ledger' (-not (Test-Path -LiteralPath (Join-Path $s 'ledger.json')))
Assert-True 'L4 lint-preamble creates no audit' (-not (Test-Path -LiteralPath (Join-Path $s 'audit.jsonl')))

# blockquote + worked-example labels (what will happen (plain language)) accepted
$quotedPreamble = @'
> **What will happen (plain language):** If you approve, I will copy the file.
>
> **Why human authorization is required:** Live config changes require your explicit approval.
>
> **What changes:** Only the live config file is overwritten.
>
> **Risk and exact scope:** Scope is limited to deploy,verify for one target.
>
> **If you reject:** Nothing is copied and the config stays as it is.
==================== HUMAN AUTHORIZATION REQUEST ====================
Auth-Id:       ha-1
======================================================================
'@
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{ Text = $quotedPreamble }
Assert-Exit 'L5 blockquote markdown preamble passes' $r 0

# numbered/bulleted labels accepted
$numberedPreamble = @'
1. **What will happen** - Copy the reviewed file to the target path.
2. **Why human authorization is required** - Live config changes need explicit approval.
3. **What changes** - Only the target file is overwritten.
4. **Risk and exact scope** - One target; reversible from backup.
5. **If you reject** - Nothing changes; a fresh request is needed.
== HUMAN AUTHORIZATION REQUEST ==
'@
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{ Text = $numberedPreamble }
Assert-Exit 'L6 numbered list preamble passes' $r 0

# missing section -> exit 1 and names the missing label
$missingSection = @'
**What will happen:** Copy the file.
**Why human authorization is required:** Needs approval.
**What changes:** Only the target file.
**Risk and exact scope:** One target, reversible.
==================== HUMAN AUTHORIZATION REQUEST ====================
'@
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{ Text = $missingSection }
Assert-Exit 'L7 missing section fails (exit 1)' $r 1
Assert-Match 'L8 missing section named' $r.Output 'missing required preamble section.*If you reject'

# out-of-order sections -> exit 1
$outOfOrder = @'
**What will happen:** Copy the file.
**Why human authorization is required:** Needs approval.
**Risk and exact scope:** One target, reversible.
**What changes:** Only the target file.
**If you reject:** Nothing changes.
==================== HUMAN AUTHORIZATION REQUEST ====================
'@
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{ Text = $outOfOrder }
Assert-Exit 'L9 out-of-order sections fail (exit 1)' $r 1
Assert-Match 'L10 out-of-order finding names order rule' $r.Output 'must appear after'

# empty body -> exit 1
$emptyBody = @'
**What will happen:** Copy the file.
**Why human authorization is required:** Needs approval.
**What changes:**
**Risk and exact scope:** One target, reversible.
**If you reject:** Nothing changes.
==================== HUMAN AUTHORIZATION REQUEST ====================
'@
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{ Text = $emptyBody }
Assert-Exit 'L11 empty section body fails (exit 1)' $r 1
Assert-Match 'L12 empty body finding names section' $r.Output "preamble section 'What changes' has an empty body"

# missing verbatim card -> exit 1
$noCard = @'
**What will happen:** Copy the file.
**Why human authorization is required:** Needs approval.
**What changes:** Only the target file.
**Risk and exact scope:** One target, reversible.
**If you reject:** Nothing changes.
'@
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{ Text = $noCard }
Assert-Exit 'L13 missing verbatim card fails (exit 1)' $r 1
Assert-Match 'L14 missing card finding' $r.Output 'missing verbatim ledger card'

# card placed before the preamble -> exit 1
$cardFirst = @'
==================== HUMAN AUTHORIZATION REQUEST ====================
**What will happen:** Copy the file.
**Why human authorization is required:** Needs approval.
**What changes:** Only the target file.
**Risk and exact scope:** One target, reversible.
**If you reject:** Nothing changes.
'@
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{ Text = $cardFirst }
Assert-Exit 'L15 card before preamble fails (exit 1)' $r 1
Assert-Match 'L16 card-order finding' $r.Output 'appears after the verbatim ledger card'

# -File input works
$presentationPath = Join-Path $script:TmpRoot 'presentation-d241.md'
ConvertTo-JsonFileSafe $presentationPath $validPreamble
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{ File = $presentationPath }
Assert-Exit 'L17 -File valid presentation passes' $r 0

# usage errors -> exit 2
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{}
Assert-Exit 'L18 no Text/File -> exit 2' $r 2
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{ Text = $validPreamble; File = $presentationPath }
Assert-Exit 'L19 Text and File mutually exclusive -> exit 2' $r 2
$r = Invoke-Ha -StateDir $s -Verb 'lint-preamble' -Params @{ File = (Join-Path $script:TmpRoot 'nope-d241.md') }
Assert-Exit 'L20 missing file -> exit 2' $r 2

# cleanup
Remove-Item -LiteralPath $script:TmpRoot -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ""
Write-Host ("{0} passed, {1} failed" -f $script:Pass, $script:Fail)
if ($script:Fail -gt 0) {
    Write-Host "Failures:"
    foreach ($f in $script:Failures) { Write-Host "  - $f" }
    exit 1
}
exit 0
