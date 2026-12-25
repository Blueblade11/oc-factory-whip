#Requires -Version 7.0
<#
.SYNOPSIS
    External tool-output artifact wrapper for brief injection (T511, issue #667).

.DESCRIPTION
    Takes command output via -Text, -InFile or the pipeline (stdin). When the
    UTF-8 byte size exceeds -ThresholdBytes (default 20480 = the live tool_output
    cap), the FULL output is written under
    <Project>/.harness/evidence/tool-output/<sha256>.txt and a bounded summary
    (head + tail lines, byte size, SHA-256, artifact path) is emitted for
    injection into a task brief. When at or below the threshold, the text is
    emitted verbatim and no artifact is written.

    Lines matching tools/context-never-compress.json categories are never
    dropped: any protected line outside the head/tail window is appended
    verbatim in a protected-lines block (explicit exception to the line cap).

    This is a brief-construction tool. It does NOT hook into or modify live
    OpenCode runtime tool_output caps, global config, Basalt or llama-swap.

.EXAMPLE
    pwsh tools/tool-output-artifact.ps1 -Text $bigOutput -Project .

.EXAMPLE
    some-command | pwsh tools/tool-output-artifact.ps1 -Project . -ThresholdBytes 1000

.NOTES
    Compatibility: PowerShell 7 (pwsh) only (T397/#489).
    Exit codes: 0 = ok, 1 = IO error, 2 = usage error.
#>
[CmdletBinding()]
param(
    [string]$Text,
    [Parameter(ValueFromPipeline = $true)]
    [string]$InputObject,
    [string]$InFile,
    [string]$Project = '.',
    [string]$OutRoot,
    [int]$ThresholdBytes = 20480,
    [int]$HeadLines = 20,
    [int]$TailLines = 20,
    [string]$NeverCompressPath,
    [switch]$Json
)

begin {
    $ErrorActionPreference = 'Stop'
    $Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $RepoRoot = Split-Path -Parent $PSScriptRoot
    $captured = New-Object System.Text.StringBuilder
    if ($Text) { [void]$captured.Append($Text) }
    # Native `pwsh -File` does not bind OS stdin to $InputObject; read it explicitly
    # only when redirected (never blocks on an interactive TTY).
    if (-not $InFile -and -not $Text -and -not $MyInvocation.ExpectingInput -and [Console]::IsInputRedirected) {
        [void]$captured.Append([Console]::In.ReadToEnd())
    }
}

process {
    if ($null -ne $InputObject) {
        if ($captured.Length -gt 0) { [void]$captured.Append("`n") }
        [void]$captured.Append($InputObject)
    }
}

end {
    if ($InFile) {
        if (-not (Test-Path -LiteralPath $InFile -PathType Leaf)) { [Console]::Error.WriteLine("input file not found: $InFile"); exit 2 }
        $payload = [System.IO.File]::ReadAllText($InFile, [System.Text.Encoding]::UTF8)
    }
    else { $payload = $captured.ToString() }

    if ($ThresholdBytes -lt 0 -or $HeadLines -lt 0 -or $TailLines -lt 0) { [Console]::Error.WriteLine('threshold and line counts must be non-negative'); exit 2 }
    if (-not (Test-Path -LiteralPath $Project)) { [Console]::Error.WriteLine("project path not found: $Project"); exit 2 }
    $ProjectFull = (Get-Item -LiteralPath $Project).FullName
    if (-not $OutRoot) { $OutRoot = Join-Path $ProjectFull '.harness/evidence/tool-output' }
    $OutFull = [System.IO.Path]::GetFullPath($OutRoot)
    if (-not $NeverCompressPath) { $NeverCompressPath = Join-Path $PSScriptRoot 'context-never-compress.json' }

    $patterns = @()
    if (Test-Path -LiteralPath $NeverCompressPath -PathType Leaf) {
        $cfg = [System.IO.File]::ReadAllText($NeverCompressPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        foreach ($cat in @($cfg.categories)) {
            foreach ($p in @($cat.patterns)) { if ($p) { $patterns += [regex]::new([string]$p) } }
        }
    }

    $normalized = $payload -replace "`r`n", "`n"
    $bytes = $Utf8NoBom.GetByteCount($normalized)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = (($sha.ComputeHash($Utf8NoBom.GetBytes($normalized)) | ForEach-Object { $_.ToString('X2') }) -join '') }
    finally { $sha.Dispose() }
    $lines = @($normalized -split "`n")
    $lineCount = if ($normalized.Length -eq 0) { 0 } else { $lines.Count }
    if ($normalized.EndsWith("`n")) { $lineCount-- }

    if ($bytes -le $ThresholdBytes) {
        $res = [pscustomobject]@{
            Status         = 'inline'
            Bytes          = $bytes
            Lines          = $lineCount
            Sha256         = $hash
            Artifact       = $null
            Summary        = $normalized
            ProtectedLines = 0
            ThresholdBytes = $ThresholdBytes
        }
        if ($Json) { $res | ConvertTo-Json -Depth 4 }
        else { $normalized }
        exit 0
    }

    if (-not (Test-Path -LiteralPath $OutFull)) { New-Item -ItemType Directory -Force -Path $OutFull | Out-Null }
    $artifactPath = Join-Path $OutFull ($hash + '.txt')
    if (-not (Test-Path -LiteralPath $artifactPath -PathType Leaf)) {
        [System.IO.File]::WriteAllText($artifactPath, $normalized, $Utf8NoBom)
    }
    $relArtifact = $artifactPath
    $rootNorm = $ProjectFull.TrimEnd('\', '/')
    if ($artifactPath.StartsWith($rootNorm + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $relArtifact = ($artifactPath.Substring($rootNorm.Length + 1) -replace '\\', '/')
    }
    elseif ($artifactPath.StartsWith($rootNorm + '/', [System.StringComparison]::OrdinalIgnoreCase)) {
        $relArtifact = $artifactPath.Substring($rootNorm.Length + 1)
    }

    $headCount = [Math]::Min($HeadLines, $lines.Count)
    $tailStart = [Math]::Max($headCount, $lines.Count - $TailLines)
    $head = @()
    for ($i = 0; $i -lt $headCount; $i++) { $head += $lines[$i] }
    $tail = @()
    for ($i = $tailStart; $i -lt $lines.Count; $i++) { $tail += $lines[$i] }

    $shown = @{}
    foreach ($l in ($head + $tail)) { $shown[$l] = $true }
    $protected = @()
    foreach ($l in $lines) {
        if ($shown.ContainsKey($l)) { continue }
        foreach ($rx in $patterns) { if ($rx.IsMatch($l)) { $protected += $l; break } }
    }

    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine("[tool-output artifact] bytes=$bytes lines=$lineCount sha256=$hash threshold=$ThresholdBytes")
    [void]$sb.AppendLine("artifact=$relArtifact")
    [void]$sb.AppendLine("--- head ($headCount lines) ---")
    foreach ($l in $head) { [void]$sb.AppendLine($l) }
    if ($tailStart -gt $headCount) { [void]$sb.AppendLine("... ($($tailStart - $headCount) lines omitted) ...") }
    [void]$sb.AppendLine("--- tail ($($tail.Count) lines) ---")
    foreach ($l in $tail) { [void]$sb.AppendLine($l) }
    if ($protected.Count) {
        [void]$sb.AppendLine("--- protected lines (never-compress: $($protected.Count)) ---")
        foreach ($l in $protected) { [void]$sb.AppendLine($l) }
    }
    [void]$sb.AppendLine("[truncated] full output: $relArtifact sha256=$hash")
    $summary = ($sb.ToString() -replace "`r`n", "`n").TrimEnd("`n")

    $res = [pscustomobject]@{
        Status         = 'artifact'
        Bytes          = $bytes
        Lines          = $lineCount
        Sha256         = $hash
        Artifact       = $relArtifact
        Summary        = $summary
        ProtectedLines = $protected.Count
        ThresholdBytes = $ThresholdBytes
    }
    if ($Json) { $res | ConvertTo-Json -Depth 4 }
    else { $summary }
    exit 0
}
