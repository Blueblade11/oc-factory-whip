#Requires -Version 5.1
<#
.SYNOPSIS
    Convert an `opencode session export <session>` JSON document into a
    T571/T572 scorer run record (tools/instruction-bench/README.md schema 1.0).

.DESCRIPTION
    Offline conversion only: reads a previously exported file, never touches
    live OpenCode config, sessions, models or Basalt. Produces sequence-numbered
    tool/event rows plus per-run usage/latency metadata.

.EXAMPLE
    opencode session export ses_abc123 > raw/F01.export.json
    pwsh tools/instruction-bench/export-to-events.ps1 -ExportPath raw/F01.export.json `
      -OutPath runs/F01.json -RunId F01 -ModelId opencode-go/hy4-flash `
      -Tier mid -Condition treatment -Category bugfix -TaskId C1-A `
      -ChangedFiles src/calc.py,tests/test_calc.py
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$ExportPath,
    [string]$OutPath = '',
    [string]$RunId = '',
    [string]$ModelId = '',
    [string]$Tier = '',
    [string]$Condition = '',
    [string]$Category = '',
    [string]$TaskId = '',
    [string[]]$ChangedFiles = @(),
    [string[]]$UntrackedFiles = @(),
    [string]$StarterDigest = '',
    [string]$ExclusionReason = '',
    [int]$MaxResultChars = 4000
)

$ErrorActionPreference = 'Stop'

function Get-ExportText {
    param([object]$Parts, [int]$MaxChars)
    if ($null -eq $Parts) { return '' }
    $sb = New-Object System.Text.StringBuilder
    foreach ($p in @($Parts)) {
        if ($null -eq $p) { continue }
        if ($p -is [string]) { [void]$sb.Append($p); [void]$sb.Append("`n"); continue }
        if ($p.PSObject.Properties.Name -contains 'text' -and $null -ne $p.text) {
            [void]$sb.Append([string]$p.text)
            [void]$sb.Append("`n")
        }
        if ($sb.Length -ge $MaxChars) { break }
    }
    $s = $sb.ToString()
    if ($s.Length -gt $MaxChars) { $s = $s.Substring(0, $MaxChars) + '...[TRUNCATED]' }
    return $s
}

function Get-UnixIso {
    param([object]$Ms)
    if ($null -eq $Ms) { return '' }
    $v = [double]$Ms
    if ($v -le 0) { return '' }
    return [DateTimeOffset]::FromUnixTimeMilliseconds([long]$v).UtcDateTime.ToString('o')
}

$export = Get-Content -LiteralPath $ExportPath -Raw -Encoding UTF8 | ConvertFrom-Json
if ($null -eq $export -or $export.PSObject.Properties.Name -notcontains 'messages') {
    throw "Invalid session export: missing 'messages' in $ExportPath"
}
$info = $export.info
$messages = @($export.messages)

$events = @()
$seq = 0
$usage = [pscustomobject]@{
    input = 0L; output = 0L; reasoning = 0L; cache_read = 0L; cache_write = 0L
}
$firstTs = $null
$lastTs = $null
$lastAssistantTextIdx = -1

for ($mi = 0; $mi -lt $messages.Count; $mi++) {
    $m = $messages[$mi]
    if ($m.PSObject.Properties.Name -contains 'time' -and $null -ne $m.time) {
        if ($m.time.PSObject.Properties.Name -contains 'created') {
            $c = [double]$m.time.created
            if ($c -gt 0) {
                if ($null -eq $firstTs) { $firstTs = $c }
                $lastTs = $c
            }
        }
    }
    if ([string]$m.type -ne 'assistant') { continue }
    if ($m.PSObject.Properties.Name -contains 'tokens' -and $null -ne $m.tokens) {
        foreach ($k in @('input', 'output', 'reasoning')) {
            if ($m.tokens.PSObject.Properties.Name -contains $k -and $null -ne $m.tokens.$k) {
                $usage.$k += [long]$m.tokens.$k
            }
        }
        if ($m.tokens.PSObject.Properties.Name -contains 'cache' -and $null -ne $m.tokens.cache) {
            $c = $m.tokens.cache
            if ($c.PSObject.Properties.Name -contains 'read' -and $null -ne $c.read) { $usage.cache_read += [long]$c.read }
            if ($c.PSObject.Properties.Name -contains 'write' -and $null -ne $c.write) { $usage.cache_write += [long]$c.write }
        } else {
            if ($m.tokens.PSObject.Properties.Name -contains 'cache_read' -and $null -ne $m.tokens.cache_read) { $usage.cache_read += [long]$m.tokens.cache_read }
            if ($m.tokens.PSObject.Properties.Name -contains 'cache_write' -and $null -ne $m.tokens.cache_write) { $usage.cache_write += [long]$m.tokens.cache_write }
        }
    }
    $parts = @()
    if ($m.PSObject.Properties.Name -contains 'content' -and $null -ne $m.content) { $parts = @($m.content) }
    for ($pi = 0; $pi -lt $parts.Count; $pi++) {
        $p = $parts[$pi]
        $ptype = [string]$p.type
        if ($ptype -eq 'reasoning') { continue }
        $seq++
        $eTime = ''
        if ($p.PSObject.Properties.Name -contains 'time' -and $null -ne $p.time -and $p.time.PSObject.Properties.Name -contains 'created') {
            $eTime = Get-UnixIso -Ms $p.time.created
        }
        if ($ptype -eq 'text') {
            $events += [pscustomobject]@{
                seq = $seq
                kind = 'message'
                tool = ''
                args = [pscustomobject]@{}
                result_excerpt = ''
                text = [string]$p.text
                at = $eTime
            }
            if (-not [string]::IsNullOrWhiteSpace([string]$p.text)) {
                $lastAssistantTextIdx = $events.Count - 1
            }
        }
        elseif ($ptype -eq 'tool') {
            $state = $p.state
            $toolArgs = [pscustomobject]@{}
            if ($null -ne $state -and $state.PSObject.Properties.Name -contains 'input' -and $null -ne $state.input) {
                $toolArgs = $state.input
            }
            $resultText = ''
            $truncated = $false
            if ($null -ne $state -and $state.PSObject.Properties.Name -contains 'content') {
                $resultText = Get-ExportText -Parts $state.content -MaxChars $MaxResultChars
                $truncated = ($resultText -match '\[TRUNCATED\]$')
            }
            $status = ''
            if ($null -ne $state -and $state.PSObject.Properties.Name -contains 'status') { $status = [string]$state.status }
            $toolName = [string]$p.name
            $kind = 'tool'
            # Canonical edit/write tool names become explicit code_change events.
            if (@('edit', 'write', 'patch', 'apply_patch', 'multiedit', 'notebook_edit', 'create', 'delete', 'replace') -contains $toolName.ToLowerInvariant() -and ($status -eq '' -or $status -eq 'success' -or $status -eq 'completed')) {
                $kind = 'code_change'
            }
            $ev = [pscustomobject]@{
                seq = $seq
                kind = $kind
                tool = $toolName
                args = $toolArgs
                result_excerpt = $resultText
                result_truncated = $truncated
                tool_status = $status
                at = $eTime
            }
            if ($null -ne $state -and $state.PSObject.Properties.Name -contains 'metadata') {
                $ev | Add-Member -NotePropertyName result_metadata -NotePropertyValue $state.metadata -Force
            }
            $events += $ev
        }
    }
}

if ($lastAssistantTextIdx -ge 0) {
    $events[$lastAssistantTextIdx].kind = 'completion_report'
}

$resolvedModel = ''
if ($null -ne $info -and $info.PSObject.Properties.Name -contains 'model' -and $null -ne $info.model) {
    $m = $info.model
    $prov = if ($m.PSObject.Properties.Name -contains 'providerID') { [string]$m.providerID } else { '' }
    $mid = if ($m.PSObject.Properties.Name -contains 'id') { [string]$m.id } else { '' }
    if ($prov -and $mid) { $resolvedModel = $prov + '/' + $mid }
}
if ([string]::IsNullOrWhiteSpace($ModelId)) { $ModelId = $resolvedModel }

$changed = @()
foreach ($entry in $ChangedFiles) {
    foreach ($part in ([string]$entry -split ',')) {
        if (-not [string]::IsNullOrWhiteSpace($part)) { $changed += $part.Trim() }
    }
}
$untracked = @()
foreach ($entry in $UntrackedFiles) {
    foreach ($part in ([string]$entry -split ',')) {
        if (-not [string]::IsNullOrWhiteSpace($part)) { $untracked += $part.Trim() }
    }
}

$run = [pscustomobject]@{
    schema_version = '1.0'
    run_id = $(if ($RunId) { $RunId } elseif ($null -ne $info -and $info.PSObject.Properties.Name -contains 'id') { [string]$info.id } else { 'unknown' })
    session_id = $(if ($null -ne $info -and $info.PSObject.Properties.Name -contains 'id') { [string]$info.id } else { '' })
    model_id = $ModelId
    resolved_model_id = $resolvedModel
    tier = $Tier
    condition = $Condition
    category = $Category
    task_id = $TaskId
    starter_state_digest = $StarterDigest
    started_at = (Get-UnixIso -Ms $firstTs)
    completed_at = (Get-UnixIso -Ms $lastTs)
    changed_files = @($changed)
    untracked_files = @($untracked)
    excluded = (-not [string]::IsNullOrWhiteSpace($ExclusionReason))
    exclusion_reason = $ExclusionReason
    usage = [pscustomobject]@{
        input = $usage.input
        output = $usage.output
        reasoning = $usage.reasoning
        cache_read = $usage.cache_read
        cache_write = $usage.cache_write
    }
    cost = $(if ($null -ne $info -and $info.PSObject.Properties.Name -contains 'cost') { $info.cost } else { $null })
    events = @($events)
}

$json = ($run | ConvertTo-Json -Depth 24)
if (-not [string]::IsNullOrWhiteSpace($OutPath)) {
    $dir = Split-Path -Parent $OutPath
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($OutPath, $json + "`n", (New-Object System.Text.UTF8Encoding($false)))
}
Write-Output $json
