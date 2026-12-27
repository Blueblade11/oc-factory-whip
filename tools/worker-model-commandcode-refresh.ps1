#Requires -Version 7.0
<#
.SYNOPSIS
    Daily Command Code free-model diff/refresh tool (T584, issue #775).

.DESCRIPTION
    Fetches the public Command Code model catalog
    (https://api.commandcode.ai/provider/v1/models, no API key), computes the
    free-model set (ids ending in ':free'), and diffs it against the stored
    Command Code free entries in model-category-buckets.json (buckets.free.entries)
    and infinite-quota-registry.json (eligible commandcode entries).

    On a non-empty diff (normal mode):
      - writes an immutable raw catalog snapshot AND a diff record under
        <RegistryDir>/snapshots/;
      - atomically updates ONLY the commandcode entries in the bucket free
        bucket and the infinite-quota registry (adds, removes from the bucket,
        marks disappeared registry entries ineligible).

    On EVERY normal run (including no-diff):
      - refreshes retrieved_at and last_verified_at to -Now (default UTC now)
        for matched commandcode free registry entries so they stay within the
        selector's max_age_days (7) freshness window.

    Other providers' entries are never modified (surgical JSON text patches keep
    untouched entries byte-identical). -Check is strictly read-only: it reports
    the diff and freshness without writing anything (exit 1 when diff non-empty,
    exit 0 when in sync). No credentials are read, logged or emitted.

.PARAMETER ModelsFixturePath
    Offline catalog fixture (hermetic tests); skips the network fetch.

.PARAMETER RegistryDir
    Registry directory (default docs/registries/worker-models).

.PARAMETER Now
    Injectable UTC timestamp for deterministic tests.

.PARAMETER Check
    Read-only diff report; no snapshot, no registry/bucket writes.

.EXAMPLE
    pwsh tools/worker-model-commandcode-refresh.ps1
    pwsh tools/worker-model-commandcode-refresh.ps1 -Check
#>
[CmdletBinding()]
param(
    [string]$ModelsFixturePath = '',
    [string]$RegistryDir = 'docs/registries/worker-models',
    [string]$Now = $null,
    [switch]$Check,
    [string]$ModelsUrl = 'https://api.commandcode.ai/provider/v1/models',
    [int]$TimeoutSec = 20
)

$ErrorActionPreference = 'Stop'
$provider = 'commandcode'
$sourceUrl = 'https://api.commandcode.ai/provider/v1/models'

function Get-UtcNow {
    if ($Now) {
        return [DateTime]::Parse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    }
    return [DateTime]::UtcNow
}
function Format-Iso([DateTime]$d) { $d.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') }
function Write-JsonLine($obj) { Write-Output ($obj | ConvertTo-Json -Depth 20) }
function Write-FailureAndExit {
    param([int]$Code, [string]$Reason, [string]$Detail = '')
    Write-JsonLine ([ordered]@{
        tool = 'worker-model-commandcode-refresh'
        status = 'error'
        exit_code = $Code
        reason = $Reason
        detail = $Detail
    })
    exit $Code
}

function Resolve-RegistryDir {
    param([string]$Dir)
    if ([System.IO.Path]::IsPathRooted($Dir)) { return $Dir }
    $cwd = Join-Path (Get-Location).Path $Dir
    if (Test-Path -LiteralPath $cwd -PathType Container) { return $cwd }
    $scriptDir = Split-Path -Parent $PSScriptRoot
    $candidate = Join-Path $scriptDir $Dir
    if (Test-Path -LiteralPath $candidate -PathType Container) { return $candidate }
    return $cwd
}

function Write-AtomicText {
    param([string]$Path, [string]$Text, [bool]$Crlf)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $content = if ($Crlf) { $Text.Replace("`r`n", "`n").Replace("`n", "`r`n") } else { $Text.Replace("`r`n", "`n") }
    $tmp = "$Path.tmp-$PID-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    [System.IO.File]::WriteAllText($tmp, $content, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Read-JsonText {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "missing file: $Path" }
    $raw = [System.IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($raw)) { throw "empty file: $Path" }
    $parsed = $raw | ConvertFrom-Json
    if ($null -eq $parsed) { throw "invalid JSON: $Path" }
    return [pscustomobject]@{ Text = $raw.Replace("`r`n", "`n"); Json = $parsed; Crlf = ($raw -match "`r`n"); Path = $Path }
}

# --- minimal surgical JSON text helpers (untouched entries keep exact bytes) ---
function Get-InnermostSpan {
    param([string]$Text, [int]$IndexInside, [char]$Open, [char]$Close)
    $stack = New-Object System.Collections.Generic.List[int]
    $inString = $false; $escaped = $false
    for ($i = 0; $i -le $IndexInside -and $i -lt $Text.Length; $i++) {
        $ch = $Text[$i]
        if ($inString) {
            if ($escaped) { $escaped = $false }
            elseif ($ch -eq '\') { $escaped = $true }
            elseif ($ch -eq '"') { $inString = $false }
            continue
        }
        if ($ch -eq '"') { $inString = $true }
        elseif ($ch -eq $Open) { $stack.Add($i) }
        elseif ($ch -eq $Close -and $stack.Count -gt 0) { $stack.RemoveAt($stack.Count - 1) }
    }
    if ($stack.Count -eq 0) { return $null }
    $start = $stack[$stack.Count - 1]
    $depth = 0; $inString = $false; $escaped = $false
    for ($i = $start; $i -lt $Text.Length; $i++) {
        $ch = $Text[$i]
        if ($inString) {
            if ($escaped) { $escaped = $false }
            elseif ($ch -eq '\') { $escaped = $true }
            elseif ($ch -eq '"') { $inString = $false }
            continue
        }
        if ($ch -eq '"') { $inString = $true }
        elseif ($ch -eq $Open) { $depth++ }
        elseif ($ch -eq $Close) {
            $depth--
            if ($depth -eq 0) { return @{ start = $start; length = ($i - $start + 1) } }
        }
    }
    return $null
}

function Get-ArrayInfo {
    param([string]$Text, [string]$Key, [string]$ParentKey = '')
    $searchFrom = 0
    if ($ParentKey) {
        $pm = [regex]::Match($Text, '"' + [regex]::Escape($ParentKey) + '"\s*:\s*\{')
        if (-not $pm.Success) { return $null }
        $searchFrom = $pm.Index
    }
    $km = [regex]::Match($Text.Substring($searchFrom), '"' + [regex]::Escape($Key) + '"\s*:\s*\[')
    if (-not $km.Success) { return $null }
    $arrayStart = $searchFrom + $km.Index + $km.Length - 1
    $arraySpan = Get-InnermostSpan -Text $Text -IndexInside $arrayStart -Open '[' -Close ']'
    if ($null -eq $arraySpan) { return $null }
    $arrayEnd = $arraySpan.start + $arraySpan.length - 1
    $elements = New-Object System.Collections.Generic.List[object]
    $depth = 0; $elemStart = -1; $inString = $false; $escaped = $false
    for ($i = $arrayStart + 1; $i -lt $arrayEnd; $i++) {
        $ch = $Text[$i]
        if ($inString) {
            if ($escaped) { $escaped = $false }
            elseif ($ch -eq '\') { $escaped = $true }
            elseif ($ch -eq '"') { $inString = $false }
            continue
        }
        if ($ch -eq '"') { $inString = $true }
        elseif ($ch -eq '{' -or $ch -eq '[') {
            if ($depth -eq 0 -and $ch -eq '{') { $elemStart = $i }
            $depth++
        }
        elseif ($ch -eq '}' -or $ch -eq ']') {
            $depth--
            if ($depth -eq 0 -and $elemStart -ge 0) {
                $elements.Add(@{ start = $elemStart; length = ($i - $elemStart + 1); text = $Text.Substring($elemStart, $i - $elemStart + 1) })
                $elemStart = -1
            }
        }
    }
    $lineStart = $Text.LastIndexOf("`n", $arrayStart) + 1
    $prefix = $Text.Substring($lineStart, $arrayStart - $lineStart)
    $arrayIndent = if ($prefix -match '^([ \t]*)') { $Matches[1] } else { '' }
    $elemIndent = if ($elements.Count -gt 0) {
        $elLineStart = $Text.LastIndexOf("`n", $elements[0].start) + 1
        $Text.Substring($elLineStart, $elements[0].start - $elLineStart)
    } else { $arrayIndent + '  ' }
    return [pscustomobject]@{
        start = $arrayStart
        end = $arrayEnd
        array_indent = $arrayIndent
        elem_indent = $elemIndent
        elements = $elements.ToArray()
    }
}

function Set-JsonStringField {
    param([string]$Block, [string]$Field, [string]$Value)
    $escapedValue = $Value.Replace('\', '\\').Replace('"', '\"')
    $rx = [regex]('("' + [regex]::Escape($Field) + '"\s*:\s*)"(?:[^"\\]|\\.)*"')
    if (-not $rx.IsMatch($Block)) { return $null }
    return $rx.Replace($Block, ('${1}"' + $escapedValue + '"'), 1)
}

function Format-JsonBlock {
    param([object]$Value, [string]$Indent)
    $json = $Value | ConvertTo-Json -Depth 20
    $lines = $json.Replace("`r`n", "`n").Split("`n")
    return (($lines | ForEach-Object { $Indent + $_ }) -join "`n")
}

function Rebuild-ArrayText {
    param([string]$Text, $ArrayInfo, [string[]]$Blocks)
    $body = if ($Blocks.Count -gt 0) { "`n" + ($Blocks -join ",`n") + "`n" + $ArrayInfo.array_indent } else { '' }
    return $Text.Substring(0, $ArrayInfo.start) + '[' + $body + ']' + $Text.Substring($ArrayInfo.end + 1)
}

# --- load inputs ----------------------------------------------------------------
$nowUtc = Get-UtcNow
$nowIso = Format-Iso $nowUtc
$regPath = Resolve-RegistryDir -Dir $RegistryDir
$infPath = Join-Path $regPath 'infinite-quota-registry.json'
$bucketPath = Join-Path $regPath 'model-category-buckets.json'
$snapshotsDir = Join-Path $regPath 'snapshots'

try {
    $inf = Read-JsonText -Path $infPath
    $bucket = Read-JsonText -Path $bucketPath
} catch {
    Write-FailureAndExit 2 'input_error' $_.Exception.Message
}

try {
    if ($ModelsFixturePath) {
        if (-not (Test-Path -LiteralPath $ModelsFixturePath -PathType Leaf)) { throw "models fixture not found: $ModelsFixturePath" }
        $catalogRaw = [System.IO.File]::ReadAllText($ModelsFixturePath)
    } else {
        $catalogRaw = (Invoke-WebRequest -Uri $ModelsUrl -UseBasicParsing -TimeoutSec $TimeoutSec -Method Get).Content
    }
    $catalog = $catalogRaw | ConvertFrom-Json
    if ($null -eq $catalog -or $null -eq $catalog.data) { throw 'catalog missing data array' }
} catch {
    Write-FailureAndExit 3 'fetch_error' $_.Exception.Message
}

$liveMap = [ordered]@{}
foreach ($m in @($catalog.data)) {
    $id = [string]$m.id
    if ($id -and $id.EndsWith(':free', [System.StringComparison]::OrdinalIgnoreCase)) {
        $liveMap[$id] = [ordered]@{
            id = $id
            name = if ($m.name) { [string]$m.name } else { $id }
            context_length = if ($m.context_length) { [int64]$m.context_length } else { $null }
        }
    }
}
$liveIds = @($liveMap.Keys | Sort-Object)

try {
    $infArray = Get-ArrayInfo -Text $inf.Text -Key 'entries'
    $bucketArray = Get-ArrayInfo -Text $bucket.Text -Key 'entries' -ParentKey 'free'
    if ($null -eq $infArray -or $null -eq $bucketArray) { throw 'could not locate entries arrays' }
} catch {
    Write-FailureAndExit 2 'input_error' "JSON structure error: $($_.Exception.Message)"
}

# Current stored commandcode free entries (union of bucket free.entries + eligible registry entries).
$storedRegistry = [ordered]@{}
$storedBucket = [ordered]@{}
$registryBlocksToRemove = @()
foreach ($el in @($infArray.elements)) {
    try { $obj = $el.text | ConvertFrom-Json } catch { continue }
    if ([string]$obj.provider -ne $provider) { continue }
    $mid = [string]$obj.model_id
    if (-not $mid) { continue }
    if ([string]$obj.eligibility_status -eq 'eligible') {
        $storedRegistry[$mid] = $obj
    }
}
foreach ($el in @($bucketArray.elements)) {
    try { $obj = $el.text | ConvertFrom-Json } catch { continue }
    $prov = [string]$obj.provider
    $mid = [string]$obj.model
    if (-not $prov -and $mid -match '^([^/]+)/') { $prov = $Matches[1] }
    if ($prov -ne $provider) { continue }
    if ($mid -match '^commandcode/(.+)$') { $mid = $Matches[1] }
    if ($mid) { $storedBucket[$mid] = $obj }
}
$storedSet = @(@($storedRegistry.Keys) + @($storedBucket.Keys) | Sort-Object -Unique)
$liveSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$liveIds, [System.StringComparer]::Ordinal)
$storedHashSet = [System.Collections.Generic.HashSet[string]]::new([string[]]$storedSet, [System.StringComparer]::Ordinal)
$added = @($liveIds | Where-Object { -not $storedHashSet.Contains($_) })
$removed = @($storedSet | Where-Object { -not $liveSet.Contains($_) })
$unchanged = @($liveIds | Where-Object { $storedHashSet.Contains($_) })
$diffChanged = (($added.Count -gt 0) -or ($removed.Count -gt 0))

$stamp = $nowUtc.ToString('yyyyMMddTHHmmssZ')
$snapshotPath = $null
$diffRecordPath = $null

if ($Check) {
    Write-JsonLine ([ordered]@{
        tool = 'worker-model-commandcode-refresh'
        status = 'checked'
        checked_at = $nowIso
        source_url = $sourceUrl
        fixture = [bool]$ModelsFixturePath
        check_only = $true
        provider = $provider
        free_count = $liveIds.Count
        current = @($storedSet)
        live = @($liveIds)
        added = @($added)
        removed = @($removed)
        unchanged = @($unchanged)
        diff_changed = [bool]$diffChanged
        refreshed_timestamps = 0
        snapshot = $null
        diff_record = $null
        exit_code = if ($diffChanged) { 1 } else { 0 }
    })
    if ($diffChanged) { exit 1 }
    exit 0
}

# --- immutable snapshot + diff record (only when diff is non-empty) -------------
if ($diffChanged) {
    try {
        if (-not (Test-Path -LiteralPath $snapshotsDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $snapshotsDir | Out-Null
        }
        $snapshotPath = Join-Path $snapshotsDir "$stamp-commandcode-models.json"
        $suffix = 1
        while (Test-Path -LiteralPath $snapshotPath -PathType Leaf) {
            $snapshotPath = Join-Path $snapshotsDir "$stamp-commandcode-models-$suffix.json"
            $suffix++
        }
        Write-AtomicText -Path $snapshotPath -Text ($catalog | ConvertTo-Json -Depth 20) -Crlf $false

        $diffRecord = [ordered]@{
            schema_version = '1.0'
            kind = 'commandcode-free-model-diff'
            generated_at = $nowIso
            provider = $provider
            source_url = $sourceUrl
            fixture = [bool]$ModelsFixturePath
            snapshot = $snapshotPath
            current = @($storedSet)
            live = @($liveIds)
            added = @($added)
            removed = @($removed)
            unchanged = @($unchanged)
            diff_changed = $true
        }
        $diffRecordPath = Join-Path $snapshotsDir "$stamp-commandcode-free-diff.json"
        $suffix = 1
        while (Test-Path -LiteralPath $diffRecordPath -PathType Leaf) {
            $diffRecordPath = Join-Path $snapshotsDir "$stamp-commandcode-free-diff-$suffix.json"
            $suffix++
        }
        Write-AtomicText -Path $diffRecordPath -Text ($diffRecord | ConvertTo-Json -Depth 20) -Crlf $false
    } catch {
        Write-FailureAndExit 4 'snapshot_error' $_.Exception.Message
    }
}

# --- surgical registry + bucket update ----------------------------------------
function New-CommandcodeRegistryEntry {
    param([string]$ModelId, $Meta, [string]$Timestamp)
    $corrob = if ($Meta.context_length) {
        "Command Code public provider catalog: $($Meta.name), ctx $($Meta.context_length) (T584 daily diff)"
    } else {
        "Command Code public provider catalog: $($Meta.name) (T584 daily diff)"
    }
    return [ordered]@{
        model_id = $ModelId
        provider = $provider
        type = 'chat'
        eligibility_status = 'eligible'
        cost_input_per_1m = 0
        cost_output_per_1m = 0
        monthly_usage = $null
        source_urls = @($sourceUrl)
        evidence = 'free tier (:free id) - $0 per request'
        retrieved_at = $Timestamp
        last_verified_at = $Timestamp
        caveats = @()
        docs_corroboration = $corrob
    }
}

function New-CommandcodeBucketEntry {
    param([string]$ModelId, $Meta)
    $note = if ($Meta.context_length) {
        "Command Code free tier (:free id); $($Meta.name), ctx $($Meta.context_length); no thinking variants exposed (T584 daily diff)"
    } else {
        "Command Code free tier (:free id); $($Meta.name); no thinking variants exposed (T584 daily diff)"
    }
    return [ordered]@{
        model = "$provider/$ModelId"
        provider = $provider
        variants = @()
        default_variant = $null
        cost_input_per_1m = 0
        cost_output_per_1m = 0
        source_url = $sourceUrl
        note = $note
    }
}

$refreshedTimestamps = 0
$newInfText = $inf.Text
$infElements = @($infArray.elements)
for ($i = 0; $i -lt $infElements.Count; $i++) {
    $el = $infElements[$i]
    try { $obj = $el.text | ConvertFrom-Json } catch { continue }
    if ([string]$obj.provider -ne $provider) { continue }
    $mid = [string]$obj.model_id
    if (-not $mid) { continue }
    $newBlock = $null
    if ($liveSet.Contains($mid) -and [string]$obj.eligibility_status -eq 'eligible') {
        $newBlock = Set-JsonStringField -Block $el.text -Field 'last_verified_at' -Value $nowIso
        if ($newBlock) { $newBlock = Set-JsonStringField -Block $newBlock -Field 'retrieved_at' -Value $nowIso }
        if ($newBlock -and $newBlock -ne $el.text) { $refreshedTimestamps++ }
    } elseif ($storedHashSet.Contains($mid) -and [string]$obj.eligibility_status -eq 'eligible') {
        # disappeared from the live :free catalog: mark ineligible (audit trail), drop from FREE rotation
        $newBlock = Set-JsonStringField -Block $el.text -Field 'eligibility_status' -Value 'ineligible'
        if ($newBlock) { $newBlock = Set-JsonStringField -Block $newBlock -Field 'evidence' -Value 'not present in Command Code :free catalog (T584 daily diff)' }
        if ($newBlock) { $newBlock = Set-JsonStringField -Block $newBlock -Field 'last_verified_at' -Value $nowIso }
        if ($newBlock) { $newBlock = Set-JsonStringField -Block $newBlock -Field 'retrieved_at' -Value $nowIso }
    }
    if ($newBlock -and $newBlock -ne $el.text) {
        $newInfText = $newInfText.Remove($el.start, $el.length).Insert($el.start, $newBlock)
        # offsets after this element shift; recompute array spans before subsequent patches
        $infArray = Get-ArrayInfo -Text $newInfText -Key 'entries'
        $infElements = @($infArray.elements)
    }
}

# append registry entries for added free ids (and eligible entries missing from registry)
$newInfArray = Get-ArrayInfo -Text $newInfText -Key 'entries'
$infAppend = New-Object System.Collections.Generic.List[string]
foreach ($id in $liveIds) {
    if ($storedRegistry.Contains($id)) { continue }
    $infAppend.Add((Format-JsonBlock -Value (New-CommandcodeRegistryEntry -ModelId $id -Meta $liveMap[$id] -Timestamp $nowIso) -Indent $newInfArray.elem_indent))
}
if ($infAppend.Count -gt 0) {
    $newInfText = Rebuild-ArrayText -Text $newInfText -ArrayInfo $newInfArray -Blocks (@($newInfArray.elements | ForEach-Object { $_.text }) + @($infAppend.ToArray()))
}

# bucket: keep non-commandcode entries verbatim, emit current live commandcode free entries
$newBucketText = $bucket.Text
$bucketArray = Get-ArrayInfo -Text $newBucketText -Key 'entries' -ParentKey 'free'
$keptBlocks = New-Object System.Collections.Generic.List[string]
foreach ($el in @($bucketArray.elements)) {
    try { $obj = $el.text | ConvertFrom-Json } catch { $keptBlocks.Add($el.text); continue }
    $prov = [string]$obj.provider
    $mid = [string]$obj.model
    if (-not $prov -and $mid -match '^([^/]+)/') { $prov = $Matches[1] }
    if ($prov -eq $provider) { continue }
    $keptBlocks.Add($el.text)
}
foreach ($id in $liveIds) {
    $keptBlocks.Add((Format-JsonBlock -Value (New-CommandcodeBucketEntry -ModelId $id -Meta $liveMap[$id]) -Indent $bucketArray.elem_indent))
}
$newBucketText = Rebuild-ArrayText -Text $newBucketText -ArrayInfo $bucketArray -Blocks $keptBlocks.ToArray()

# validate results before any write (fail closed on corrupt JSON)
try {
    $null = $newInfText | ConvertFrom-Json
    $null = $newBucketText | ConvertFrom-Json
} catch {
    Write-FailureAndExit 5 'write_validation_error' $_.Exception.Message
}

if ($newInfText -ne $inf.Text) { Write-AtomicText -Path $infPath -Text $newInfText -Crlf $inf.Crlf }
if ($newBucketText -ne $bucket.Text) { Write-AtomicText -Path $bucketPath -Text $newBucketText -Crlf $bucket.Crlf }

Write-JsonLine ([ordered]@{
    tool = 'worker-model-commandcode-refresh'
    status = if ($diffChanged) { 'applied' } else { 'refreshed' }
    checked_at = $nowIso
    source_url = $sourceUrl
    fixture = [bool]$ModelsFixturePath
    check_only = $false
    provider = $provider
    free_count = $liveIds.Count
    current = @($storedSet)
    live = @($liveIds)
    added = @($added)
    removed = @($removed)
    unchanged = @($unchanged)
    diff_changed = [bool]$diffChanged
    refreshed_timestamps = $refreshedTimestamps
    snapshot = $snapshotPath
    diff_record = $diffRecordPath
    exit_code = 0
})
exit 0
