<#
.SYNOPSIS
    Local/remote orchestrator toggle (#314): flips ONLY the top-level `model`
    and `agents.orchestrator.model` fields of an OpenCode config.

.DESCRIPTION
    One command to move the orchestrator between the remote default and the
    local Basalt-Ada model:

        Remote : model = agents.orchestrator.model = opencode-go/hy4-flash
        Local  : model = agents.orchestrator.model = basalt/qwen4-local

    Modes:
        -Mode Status   read-only report of the current mode and both values (default)
        -Mode Remote   force the remote values
        -Mode Local    force the local values
        -Mode Toggle   flip Remote <-> Local

    CONFIG-ONLY by design: this tool never starts, stops, restarts, loads or
    unloads any server process. In Remote mode nothing routes to a local server;
    a local server that happens to be running is left completely untouched.

    Scope is exactly two fields: the top-level `model` and
    `agents.orchestrator.model`. Workers, `plan`, `time-routed`, MCPs,
    providers and every other config entry are never touched.

    Safety rails:
      * brace/string-aware TARGETED text edit: formatting, key order, line
        endings and the UTF-8 BOM state are preserved;
      * post-edit JSON validation plus a STRUCTURAL GUARD: original and edited
        JSON are parsed, both managed fields removed, and the remainder must be
        identical - any other difference fails closed;
      * both current values must already be one of the two managed models AND
        agree with each other; an operator pin, a mixed state, a missing field
        or a duplicate key fails closed with no write;
      * timestamped backup before every write
        (default: <config dir>\backups\local-remote-toggle\<UTC stamp>\);
      * ATOMIC write (temp file in the same directory, then move over the
        target) plus read-back verification; a failed read-back restores the
        backup and fails the run - the config is never left half-written;
      * idempotent: the requested mode is already in place -> no write, no backup.

.PARAMETER Mode
    Status (default), Remote, Local or Toggle.

.PARAMETER ConfigPath
    OpenCode config file. Default: <home>\.config\opencode\opencode.json
    (the live config on this machine). Tests MUST pass a fixture copy here and
    never the live file.

.PARAMETER BackupDir
    Backup base directory. Default:
    <config dir>\backups\local-remote-toggle.
    Every write creates a timestamped subdirectory holding a copy of the
    original config. Ignored by -Mode Status (read-only, no backup).

.EXAMPLE
    # What mode am I in? (read-only)
    pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote.ps1 -Mode Status

.EXAMPLE
    # Switch the orchestrator to the local Basalt-Ada model:
    pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote.ps1 -Mode Local

.EXAMPLE
    # Flip whichever mode is active:
    pwsh modules\factory-skills\skills\local-remote-toggle\toggle-local-remote.ps1 -Mode Toggle

.OUTPUTS
    Exit codes: 0 = success (status printed, mode applied, or already in the
    requested mode); 1 = error (no write, or the write was rolled back from the
    backup).

.NOTES
    Issue #314 (board task T227). Deterministic helper of the
    `local-remote-toggle` skill. Tests (hermetic fixtures only, the live config
    is never written): toggle-local-remote-tests.ps1 beside this file.
    Usage/trigger phrases: SKILL.md beside this file.
#>
[CmdletBinding()]
param(
    [ValidateSet('Status', 'Remote', 'Local', 'Toggle')]
    [string]$Mode = 'Status',
    [string]$ConfigPath = (Join-Path $env:USERPROFILE '.config\opencode\opencode.json'),
    [string]$BackupDir
)

$ErrorActionPreference = 'Stop'

$script:RemoteModel = 'opencode-go/hy4-flash'
$script:LocalModel = 'basalt/qwen4-local'
$script:ManagedModels = @($script:RemoteModel, $script:LocalModel)

function Fail {
    param([string]$Message)
    Write-Output "[local-remote] ERROR: $Message"
    exit 1
}

function Write-Info {
    param([string]$Message)
    Write-Output "[local-remote] $Message"
}

function Read-JsonText {
    # Reads a file as UTF-8 text, stripping a leading BOM. Returns @{ Text; HasBom }.
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    if ($hasBom) { $text = $text.Substring(1) }
    return @{ Text = $text; HasBom = $hasBom }
}

function Get-StringSpan {
    # Given the index of an opening quote, returns @{ Start; End } with End at the
    # closing quote (inclusive), or $null when unterminated. Escape aware.
    param([string]$Text, [int]$QuoteIndex)
    $i = $QuoteIndex + 1
    while ($i -lt $Text.Length) {
        $c = $Text[$i]
        if ($c -eq '\') { $i += 2; continue }
        if ($c -eq '"') { return @{ Start = $QuoteIndex; End = $i } }
        $i++
    }
    return $null
}

function Find-DirectMember {
    <#
        Direct members of the JSON object starting at $OpenIndex (the '{').
        Returns an array of @{ Key; ValueStart; ValueEnd; IsString; Value } for
        members named $Name. ValueEnd is exclusive; for non-string values it is
        $null. Brace/bracket and string aware; the document is assumed to be
        valid JSON (callers parse it first).
    #>
    param([string]$Text, [int]$OpenIndex, [string]$Name)
    $found = @()
    $i = $OpenIndex + 1
    $depth = 1
    while ($i -lt $Text.Length) {
        $c = $Text[$i]
        if ($c -eq '"') {
            $span = Get-StringSpan $Text $i
            if ($null -eq $span) { throw 'unterminated JSON string' }
            $j = $span.End + 1
            while ($j -lt $Text.Length -and [char]::IsWhiteSpace($Text[$j])) { $j++ }
            if ($depth -eq 1 -and $j -lt $Text.Length -and $Text[$j] -eq ':') {
                $key = $Text.Substring($span.Start + 1, $span.End - $span.Start - 1)
                $k = $j + 1
                while ($k -lt $Text.Length -and [char]::IsWhiteSpace($Text[$k])) { $k++ }
                if ($k -lt $Text.Length -and $Text[$k] -eq '"') {
                    $vspan = Get-StringSpan $Text $k
                    if ($null -eq $vspan) { throw 'unterminated JSON string value' }
                    if ($key -eq $Name) {
                        $found += @{
                            Key        = $key
                            ValueStart = $k
                            ValueEnd   = $vspan.End + 1
                            IsString   = $true
                            Value      = $Text.Substring($vspan.Start + 1, $vspan.End - $vspan.Start - 1)
                        }
                    }
                    $i = $vspan.End + 1
                    continue
                }
                if ($key -eq $Name) {
                    $found += @{ Key = $key; ValueStart = $k; ValueEnd = $null; IsString = $false; Value = $null }
                }
                $i = $k
                continue
            }
            $i = $span.End + 1
            continue
        }
        if ($c -eq '{' -or $c -eq '[') { $depth++ }
        elseif ($c -eq '}' -or $c -eq ']') {
            $depth--
            if ($depth -eq 0) { break }
        }
        $i++
    }
    return @($found)
}

function Get-RootOpenIndex {
    param([string]$Text)
    $i = $Text.IndexOf('{')
    if ($i -lt 0) { throw 'config has no JSON object' }
    return $i
}

function Get-RequiredStringMember {
    param([string]$Text, [int]$OpenIndex, [string]$Name, [string]$Context)
    $hits = @(Find-DirectMember -Text $Text -OpenIndex $OpenIndex -Name $Name)
    if ($hits.Count -eq 0) { throw "$Context is missing the '$Name' field - refusing to guess" }
    if ($hits.Count -gt 1) { throw "$Context has $($hits.Count) '$Name' fields - ambiguous, refusing to edit" }
    if (-not $hits[0].IsString) { throw "$Context '$Name' is not a JSON string - refusing to edit" }
    return $hits[0]
}

function Get-RequiredObjectMember {
    param([string]$Text, [int]$OpenIndex, [string]$Name, [string]$Context)
    $hits = @(Find-DirectMember -Text $Text -OpenIndex $OpenIndex -Name $Name)
    if ($hits.Count -eq 0) { throw "$Context is missing the '$Name' object - refusing to guess" }
    if ($hits.Count -gt 1) { throw "$Context has $($hits.Count) '$Name' objects - ambiguous, refusing to edit" }
    if ($hits[0].IsString -or $Text[$hits[0].ValueStart] -ne '{') { throw "$Context '$Name' is not a JSON object - refusing to edit" }
    return $hits[0].ValueStart
}

function Get-ManagedValues {
    # @{ Top; Orchestrator } from a parsed config ($null when a field is absent).
    param($Parsed)
    $top = $null
    $orch = $null
    $topProp = $Parsed.PSObject.Properties['model']
    if ($topProp) { $top = [string]$topProp.Value }
    $agentsProp = $Parsed.PSObject.Properties['agents']
    if ($agentsProp) {
        $orchProp = $agentsProp.Value.PSObject.Properties['orchestrator']
        if ($orchProp) {
            $modelProp = $orchProp.Value.PSObject.Properties['model']
            if ($modelProp) { $orch = [string]$modelProp.Value }
        }
    }
    return @{ Top = $top; Orchestrator = $orch }
}

function Get-ManagedMode {
    # Remote/Local only when BOTH fields hold the same managed model.
    param($Values)
    if ($null -eq $Values.Top -or $null -eq $Values.Orchestrator) { return 'Incomplete' }
    if ($Values.Top -eq $script:RemoteModel -and $Values.Orchestrator -eq $script:RemoteModel) { return 'Remote' }
    if ($Values.Top -eq $script:LocalModel -and $Values.Orchestrator -eq $script:LocalModel) { return 'Local' }
    if ($script:ManagedModels -contains $Values.Top -and $script:ManagedModels -contains $Values.Orchestrator) { return 'Mixed' }
    return 'Unexpected'
}

function Remove-ManagedFields {
    # Drops the two managed fields from a parsed config (structural guard).
    param($Object)
    $topProp = $Object.PSObject.Properties['model']
    if ($topProp) { $Object.PSObject.Properties.Remove('model') }
    $agentsProp = $Object.PSObject.Properties['agents']
    if ($agentsProp) {
        $orchProp = $agentsProp.Value.PSObject.Properties['orchestrator']
        if ($orchProp) {
            $modelProp = $orchProp.Value.PSObject.Properties['model']
            if ($modelProp) { $orchProp.Value.PSObject.Properties.Remove('model') }
        }
    }
}

function Format-ManagedValue {
    param([string]$Value)
    if ($null -eq $Value) { return '<not set>' }
    return $Value
}

# ------------------------------------------------------------------- read ------

if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
    Fail "config not found: $ConfigPath"
}

$read = Read-JsonText $ConfigPath
$originalText = $read.Text
$hasBom = $read.HasBom
try { $originalObj = $originalText | ConvertFrom-Json }
catch { Fail "config is not valid JSON - refusing to proceed: $($_.Exception.Message)" }
if ($null -eq $originalObj -or $originalObj -isnot [pscustomobject]) {
    Fail "config must parse to a JSON object: $ConfigPath"
}

$values = Get-ManagedValues $originalObj
$currentMode = Get-ManagedMode $values

# --------------------------------------------------------------- status -------

if ($Mode -eq 'Status') {
    Write-Info "config                    : $ConfigPath"
    Write-Info "mode                      : $currentMode"
    Write-Info "model                     : $(Format-ManagedValue $values.Top)"
    Write-Info "agents.orchestrator.model : $(Format-ManagedValue $values.Orchestrator)"
    if ($currentMode -notin @('Remote', 'Local')) {
        Write-Info 'note                      : write modes refuse this state (both fields must hold the same managed model)'
    }
    exit 0
}

# ------------------------------------------------------------ write path ------

if ($currentMode -notin @('Remote', 'Local')) {
    Fail ("unexpected current values (model='$(Format-ManagedValue $values.Top)', " +
        "agents.orchestrator.model='$(Format-ManagedValue $values.Orchestrator)') - expected both to be " +
        "'$($script:RemoteModel)' or both '$($script:LocalModel)'; refusing to write")
}

if ($Mode -eq 'Toggle') {
    $targetMode = $(if ($currentMode -eq 'Remote') { 'Local' } else { 'Remote' })
}
else {
    $targetMode = $Mode
}
$targetModel = $(if ($targetMode -eq 'Remote') { $script:RemoteModel } else { $script:LocalModel })

if ($currentMode -eq $targetMode) {
    Write-Info "no change: already $targetMode (model and agents.orchestrator.model = $targetModel)"
    exit 0
}

# Locate the two managed fields in the ORIGINAL text (targeted edit).
try {
    $rootOpen = Get-RootOpenIndex $originalText
    $topMember = Get-RequiredStringMember -Text $originalText -OpenIndex $rootOpen -Name 'model' -Context 'top-level'
    $agentsOpen = Get-RequiredObjectMember -Text $originalText -OpenIndex $rootOpen -Name 'agents' -Context 'top-level'
    $orchOpen = Get-RequiredObjectMember -Text $originalText -OpenIndex $agentsOpen -Name 'orchestrator' -Context 'agents'
    $orchMember = Get-RequiredStringMember -Text $originalText -OpenIndex $orchOpen -Name 'model' -Context 'agents.orchestrator'
}
catch { Fail "$($_.Exception.Message) in $ConfigPath" }

# Apply the later span first so the earlier index stays valid.
$escaped = $targetModel.Replace('\', '\\').Replace('"', '\"')
$replacements = @(
    @{ Start = [int]$topMember.ValueStart; End = [int]$topMember.ValueEnd; Text = '"' + $escaped + '"' },
    @{ Start = [int]$orchMember.ValueStart; End = [int]$orchMember.ValueEnd; Text = '"' + $escaped + '"' }
) | Sort-Object { $_.Start } -Descending

$newText = $originalText
foreach ($r in $replacements) {
    $newText = $newText.Substring(0, $r.Start) + $r.Text + $newText.Substring($r.End)
}

# Post-edit JSON validation + structural guard.
try { $newObj = $newText | ConvertFrom-Json }
catch { Fail 'edited config failed JSON validation - refusing to write.' }
$newValues = Get-ManagedValues $newObj
if ($newValues.Top -ne $targetModel -or $newValues.Orchestrator -ne $targetModel) {
    Fail 'edited config does not contain the target values - refusing to write.'
}
$guardA = $originalText | ConvertFrom-Json
$guardB = $newText | ConvertFrom-Json
Remove-ManagedFields $guardA
Remove-ManagedFields $guardB
if (($guardA | ConvertTo-Json -Depth 100) -cne ($guardB | ConvertTo-Json -Depth 100)) {
    Fail 'structural guard mismatch - something besides the two managed fields would change. Refusing to write.'
}

# Backup (only when a write is actually about to happen).
if ([string]::IsNullOrEmpty($BackupDir)) {
    $BackupDir = Join-Path (Split-Path -Parent $ConfigPath) 'backups\local-remote-toggle'
}
$stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMdd-HHmmss-fff')
$backupPath = Join-Path $BackupDir $stamp
$suffix = 1
while (Test-Path -LiteralPath $backupPath) {
    $backupPath = Join-Path $BackupDir ("$stamp-$suffix")
    $suffix++
}
New-Item -ItemType Directory -Force -Path $backupPath | Out-Null
$backupFile = Join-Path $backupPath (Split-Path -Leaf $ConfigPath)
Copy-Item -LiteralPath $ConfigPath -Destination $backupFile

# Atomic write: temp file in the same directory, then move over the target.
$tmp = "$ConfigPath.local-remote-$PID.tmp"
$enc = New-Object System.Text.UTF8Encoding($hasBom)
try {
    [System.IO.File]::WriteAllText($tmp, $newText, $enc)
    Move-Item -LiteralPath $tmp -Destination $ConfigPath -Force
}
catch {
    if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    Fail "atomic write failed (config unchanged): $($_.Exception.Message)"
}

# Read-back verification; restore the backup if the file does not hold exactly
# the intended change.
$readBackOk = $false
$readBackValues = $null
try {
    $readBack = Read-JsonText $ConfigPath
    $readBackObj = $readBack.Text | ConvertFrom-Json
    $readBackValues = Get-ManagedValues $readBackObj
    $readBackGuard = $readBack.Text | ConvertFrom-Json
    Remove-ManagedFields $readBackGuard
    $readBackOk = ($readBackValues.Top -eq $targetModel) -and
                  ($readBackValues.Orchestrator -eq $targetModel) -and
                  (($readBackGuard | ConvertTo-Json -Depth 100) -ceq ($guardA | ConvertTo-Json -Depth 100))
}
catch { $readBackOk = $false }
if (-not $readBackOk) {
    Copy-Item -LiteralPath $backupFile -Destination $ConfigPath -Force
    Fail "read-back verification failed - config restored from backup: $backupFile"
}

Write-Info ("mode   : {0} -> {1}" -f $currentMode, $targetMode)
Write-Info ("before : model={0}; agents.orchestrator.model={1}" -f $values.Top, $values.Orchestrator)
Write-Info ("after  : model={0}; agents.orchestrator.model={1}" -f $readBackValues.Top, $readBackValues.Orchestrator)
Write-Info ("backup : {0}" -f $backupFile)
exit 0
