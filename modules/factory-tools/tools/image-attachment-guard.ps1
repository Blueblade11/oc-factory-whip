#Requires -Version 7.0
<#
.SYNOPSIS
    Image attachment guard: detect and downscale oversized images before they reach
    vision-capable models (T497 / issue #627).

.DESCRIPTION
    OpenCode 2.6.7 (the client) silently drops oversized image attachments before they
    reach prompt-media, with no owner-visible warning. This host-side guard inspects an
    image's dimensions and byte size, reports which attachments would be dropped/modified,
    and can downscale oversized images (preserving aspect ratio) to fit safe thresholds.

    Small images pass through byte-identical. Downscales are written atomically (temp file
    + rename). Uses only System.Drawing (Windows built-in); no external dependencies.

    Dot-sourceable (defines functions) or runnable as a CLI.

.PARAMETER InputPath
    One or more image file paths to inspect/downscale.

.PARAMETER OutputPath
    Destination path for a single downscaled image. When omitted with a single input, the
    guard writes a downscaled sibling named <name>.guarded<ext> (original left untouched)
    unless -Force is set, in which case it replaces in place atomically. For multiple
    inputs, omit OutputPath and use -Force to downscale in place, or use -Report.

.PARAMETER MaxDimension
    Maximum allowed width/height in pixels. Images whose max dimension exceeds this are
    downscaled to fit. Default: 2048.

.PARAMETER MaxBytes
    Maximum allowed file size in bytes. Images larger than this are downscaled. Default:
    1572864 (1.5 MiB).

.PARAMETER Force
    Allow in-place replacement (atomic temp+rename) when no -OutputPath is given.

.PARAMETER Report
    Report mode (read-only): list each attachment with its dimensions/size and whether it
    would be dropped/modified and why. No files are written.

.PARAMETER WhatIfSupport
    Alias for -WhatIf behavior. Also honored via SupportsShouldProcess (-WhatIf).

.EXAMPLE
    # Report which images would be dropped/modified (no writes)
    pwsh -NoProfile -File tools/image-attachment-guard.ps1 -InputPath .\shot.png -Report

.EXAMPLE
    # Downscale in place (atomic) if oversized
    pwsh -NoProfile -File tools/image-attachment-guard.ps1 -InputPath .\shot.png -Force

.EXAMPLE
    # Downscale to an explicit output path
    pwsh -NoProfile -File tools/image-attachment-guard.ps1 -InputPath .\big.png -OutputPath .\big.safe.png
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(ValueFromPipeline = $true, ValueFromPipelineByPropertyName = $true)]
    [string[]]$InputPath,

    [string]$OutputPath,

    [ValidateRange(1, [int]::MaxValue)]
    [int]$MaxDimension = 2048,

    [ValidateRange(1, [int]::MaxValue)]
    [int]$MaxBytes = 1572864,

    [switch]$Force,

    [switch]$Report,

    [switch]$WhatIfSupport
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Initialize-ImageGuardDrawing {
    <#
    .SYNOPSIS
        Loads System.Drawing (Windows built-in). Idempotent.
    #>
    [CmdletBinding()]
    param()
    if (-not ('System.Drawing.Bitmap' -as [type])) {
        Add-Type -AssemblyName System.Drawing
    }
}

function Get-ImageGuardFormatInfo {
    <#
    .SYNOPSIS
        Resolves encoder/extension/format for a path. Preserves PNG/JPEG format.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )
    $ext = [System.IO.Path]::GetExtension($Path)
    if ([string]::IsNullOrEmpty($ext)) { $ext = '.png' }
    $extLower = $ext.ToLowerInvariant()
    switch ($extLower) {
        '.jpg' {
            $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
            return [pscustomobject]@{ Extension = $ext; Mime = 'image/jpeg'; Codec = $codec; IsJpeg = $true; IsPng = $false; Format = [System.Drawing.Imaging.ImageFormat]::Jpeg }
        }
        '.jpeg' {
            $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
            return [pscustomobject]@{ Extension = $ext; Mime = 'image/jpeg'; Codec = $codec; IsJpeg = $true; IsPng = $false; Format = [System.Drawing.Imaging.ImageFormat]::Jpeg }
        }
        default {
            # Default to PNG (preserves format for .png and any other lossless/unknown).
            $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/png' } | Select-Object -First 1
            return [pscustomobject]@{ Extension = $(if ($extLower -eq '.png') { $ext } else { '.png' }); Mime = 'image/png'; Codec = $codec; IsJpeg = $false; IsPng = $true; Format = [System.Drawing.Imaging.ImageFormat]::Png }
        }
    }
}

function Get-ImageGuardByteLength {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)
    return [int64](Get-Item -LiteralPath $Path -ErrorAction Stop).Length
}

function Test-ImageAttachment {
    <#
    .SYNOPSIS
        Inspects an image and reports whether it would be dropped/modified and why.
    .OUTPUTS
        PSCustomObject with Path, Width, Height, Bytes, MaxDimension, MaxBytes,
        OverDimension, OverBytes, WouldModify, Status, Reason.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [ValidateRange(1, [int]::MaxValue)]
        [int]$MaxDimension = 2048,
        [ValidateRange(1, [int]::MaxValue)]
        [int]$MaxBytes = 1572864
    )
    Initialize-ImageGuardDrawing

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Input image not found: $Path"
    }

    $full = (Resolve-Path -LiteralPath $Path).Path
    $bytes = Get-ImageGuardByteLength -Path $full

    $bmp = $null
    try {
        $bmp = [System.Drawing.Bitmap]::FromFile($full)
        $width = [int]$bmp.Width
        $height = [int]$bmp.Height
    }
    finally {
        if ($null -ne $bmp) { $bmp.Dispose() }
    }

    $overDim = ($width -gt $MaxDimension) -or ($height -gt $MaxDimension)
    $overBytes = $bytes -gt $MaxBytes
    $wouldModify = $overDim -or $overBytes

    $reasons = [System.Collections.Generic.List[string]]::new()
    if ($overDim) { $reasons.Add("max dimension ${width}x${height} exceeds ${MaxDimension}px limit") }
    if ($overBytes) { $reasons.Add("size ${bytes} bytes exceeds ${MaxBytes} byte limit") }

    $status = if ($wouldModify) { 'modify' } else { 'ok' }
    $reason = if ($wouldModify) {
        "WOULD_BE_DROPPED_BY_OPENCODE: $($reasons -join '; '); guard would downscale before dispatch"
    } else {
        'within limits; passes through byte-identical'
    }

    return [pscustomobject]@{
        Path         = $full
        Width        = $width
        Height       = $height
        Bytes        = [int64]$bytes
        MaxDimension = $MaxDimension
        MaxBytes     = $MaxBytes
        OverDimension = [bool]$overDim
        OverBytes    = [bool]$overBytes
        WouldModify  = [bool]$wouldModify
        Status       = $status
        Reason       = $reason
    }
}

function Get-ImageGuardScaledSize {
    <#
    .SYNOPSIS
        Computes a scaled size that fits within MaxDimension preserving aspect ratio.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][int]$Width,
        [Parameter(Mandatory = $true)][int]$Height,
        [Parameter(Mandatory = $true)][int]$MaxDimension
    )
    $maxSide = [Math]::Max($Width, $Height)
    if ($maxSide -le $MaxDimension) {
        return [pscustomobject]@{ Width = $Width; Height = $Height; Scale = 1.0 }
    }
    $scale = [double]$MaxDimension / [double]$maxSide
    $newW = [Math]::Max(1, [int][Math]::Round($Width * $scale))
    $newH = [Math]::Max(1, [int][Math]::Round($Height * $scale))
    # Guard against rounding pushing a side over the limit.
    while (($newW -gt $MaxDimension -or $newH -gt $MaxDimension) -and ($newW -gt 1 -and $newH -gt 1)) {
        if ($newW -gt $MaxDimension) { $newW-- }
        if ($newH -gt $MaxDimension) { $newH-- }
    }
    return [pscustomobject]@{ Width = $newW; Height = $newH; Scale = $scale }
}

function Save-ImageGuardBitmap {
    <#
    .SYNOPSIS
        Saves a bitmap to a path in the requested format (PNG/JPEG preserved).
        For JPEG, quality can be specified (1-100).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Drawing.Bitmap]$Bitmap,
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$FormatInfo,
        [int]$JpegQuality = 90
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }

    if ($FormatInfo.IsJpeg -and $null -ne $FormatInfo.Codec) {
        $encoderParams = New-Object System.Drawing.Imaging.EncoderParameters(1)
        $qualityParam = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [int64]$JpegQuality)
        $encoderParams.Param[0] = $qualityParam
        try {
            $Bitmap.Save($Path, $FormatInfo.Codec, $encoderParams)
        }
        finally {
            $qualityParam.Dispose()
            $encoderParams.Dispose()
        }
    }
    else {
        $Bitmap.Save($Path, $FormatInfo.Format)
    }
}

function New-ImageGuardResizedBitmap {
    <#
    .SYNOPSIS
        Creates a resized bitmap (caller owns/disposes the returned bitmap).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Drawing.Bitmap]$Source,
        [Parameter(Mandatory = $true)][int]$Width,
        [Parameter(Mandatory = $true)][int]$Height
    )
    $dest = New-Object System.Drawing.Bitmap($Width, $Height)
    $dest.SetResolution($Source.HorizontalResolution, $Source.VerticalResolution)
    $g = $null
    try {
        $g = [System.Drawing.Graphics]::FromImage($dest)
        $g.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceCopy
        $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
        $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $destRect = New-Object System.Drawing.Rectangle(0, 0, $Width, $Height)
        $srcRect = New-Object System.Drawing.Rectangle(0, 0, $Source.Width, $Source.Height)
        $g.DrawImage($Source, $destRect, $srcRect, [System.Drawing.GraphicsUnit]::Pixel)
    }
    catch {
        $dest.Dispose()
        throw
    }
    finally {
        if ($null -ne $g) { $g.Dispose() }
    }
    return $dest
}

function Move-ImageGuardFileAtomic {
    <#
    .SYNOPSIS
        Atomically replaces/moves a temp file into place (same-volume rename).
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$TempPath,
        [Parameter(Mandatory = $true)][string]$DestinationPath
    )
    $destDir = Split-Path -Parent $DestinationPath
    if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Path $destDir -Force | Out-Null
    }
    if ($PSCmdlet.ShouldProcess($DestinationPath, 'Replace image atomically')) {
        # .NET move with overwrite=true is atomic on same volume and avoids
        # Move-Item 'file already exists' failures when replacing in place.
        [System.IO.File]::Move($TempPath, $DestinationPath, $true)
    }
}

function Limit-ImageAttachment {
    <#
    .SYNOPSIS
        Downscales an image when it exceeds dimension/byte thresholds. Small images pass
        through byte-identical. Writes atomically (temp + rename).
    .OUTPUTS
        PSCustomObject with Path, OutputPath, OriginalWidth/Height/Bytes, NewWidth/Height/Bytes,
        Modified, Skipped, Reason.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string]$InputPath,
        [string]$OutputPath,
        [ValidateRange(1, [int]::MaxValue)]
        [int]$MaxDimension = 2048,
        [ValidateRange(1, [int]::MaxValue)]
        [int]$MaxBytes = 1572864,
        [switch]$Force
    )
    Initialize-ImageGuardDrawing

    if (-not (Test-Path -LiteralPath $InputPath -PathType Leaf)) {
        throw "Input image not found: $InputPath"
    }

    $sourcePath = (Resolve-Path -LiteralPath $InputPath).Path
    $inspection = Test-ImageAttachment -Path $sourcePath -MaxDimension $MaxDimension -MaxBytes $MaxBytes

    $destPath = $OutputPath
    $inPlace = $false
    if ([string]::IsNullOrWhiteSpace($destPath)) {
        if ($Force) {
            $destPath = $sourcePath
            $inPlace = $true
        }
        else {
            $dir = Split-Path -Parent $sourcePath
            $base = [System.IO.Path]::GetFileNameWithoutExtension($sourcePath)
            $ext = [System.IO.Path]::GetExtension($sourcePath)
            $destPath = Join-Path $dir ("{0}.guarded{1}" -f $base, $ext)
        }
    }
    else {
        # Resolve relative output against current location in a stable way.
        if (-not [System.IO.Path]::IsPathRooted($destPath)) {
            $destPath = Join-Path (Get-Location).Path $destPath
        }
        $destPath = [System.IO.Path]::GetFullPath($destPath)
        $inPlace = ([string]::Equals($sourcePath, $destPath, [System.StringComparison]::OrdinalIgnoreCase))
    }

    if (-not $inspection.WouldModify) {
        # Small image: pass through byte-identical. Do not touch the source.
        if (-not $inPlace) {
            $destDir = Split-Path -Parent $destPath
            if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
                if ($PSCmdlet.ShouldProcess($destDir, 'Create output directory')) {
                    New-Item -ItemType Directory -Path $destDir -Force | Out-Null
                }
            }
            $samePath = [string]::Equals($sourcePath, $destPath, [System.StringComparison]::OrdinalIgnoreCase)
            if (-not $samePath) {
                $doCopy = $true
                if ((Test-Path -LiteralPath $destPath -PathType Leaf) -and (-not $Force)) {
                    # If destination already exists and is byte-identical, skip copy.
                    $destBytes = Get-ImageGuardByteLength -Path $destPath
                    if ($destBytes -eq $inspection.Bytes) {
                        $srcHash = (Get-FileHash -LiteralPath $sourcePath -Algorithm SHA256).Hash
                        $dstHash = (Get-FileHash -LiteralPath $destPath -Algorithm SHA256).Hash
                        if ($srcHash -eq $dstHash) { $doCopy = $false }
                    }
                }
                if ($doCopy) {
                    if ($PSCmdlet.ShouldProcess($destPath, 'Copy image byte-identical (no resize needed)')) {
                        Copy-Item -LiteralPath $sourcePath -Destination $destPath -Force
                    }
                }
            }
        }

        return [pscustomobject]@{
            Path           = $sourcePath
            OutputPath     = $destPath
            OriginalWidth  = $inspection.Width
            OriginalHeight = $inspection.Height
            OriginalBytes  = $inspection.Bytes
            NewWidth       = $inspection.Width
            NewHeight      = $inspection.Height
            NewBytes       = $inspection.Bytes
            Modified       = $false
            Skipped        = $false
            Reason         = 'within limits; passed through byte-identical'
        }
    }

    # Oversized: downscale. Compute target size from dimension limit first.
    $scaled = Get-ImageGuardScaledSize -Width $inspection.Width -Height $inspection.Height -MaxDimension $MaxDimension
    $targetW = [int]$scaled.Width
    $targetH = [int]$scaled.Height

    # If only bytes are over (dimensions within limit), shrink proportionally to approximate the byte budget.
    if ((-not $inspection.OverDimension) -and $inspection.OverBytes) {
        $ratio = [Math]::Sqrt([double]$MaxBytes / [double][Math]::Max(1, $inspection.Bytes))
        # Keep a safety margin so we usually land under the byte cap.
        $ratio = $ratio * 0.90
        if ($ratio -ge 0.98) { $ratio = 0.90 }
        $targetW = [Math]::Max(1, [int][Math]::Floor($inspection.Width * $ratio))
        $targetH = [Math]::Max(1, [int][Math]::Floor($inspection.Height * $ratio))
    }

    $formatInfo = Get-ImageGuardFormatInfo -Path $sourcePath
    # Preserve original extension/format for output when OutputPath was not explicitly given.
    if ([string]::IsNullOrWhiteSpace($OutputPath)) {
        # destPath already has original extension; nothing to do.
    }
    else {
        # Honor the OutputPath's extension when explicit; choose encoder from it.
        $formatInfo = Get-ImageGuardFormatInfo -Path $destPath
    }

    $destDirFinal = Split-Path -Parent $destPath
    if ($destDirFinal -and -not (Test-Path -LiteralPath $destDirFinal)) {
        if ($PSCmdlet.ShouldProcess($destDirFinal, 'Create output directory')) {
            New-Item -ItemType Directory -Path $destDirFinal -Force | Out-Null
        }
    }

    $tmpPath = Join-Path $destDirFinal (".tmp-image-guard-{0}{1}" -f ([guid]::NewGuid().ToString('N')), $formatInfo.Extension)

    $srcBmp = $null
    $srcBmpClone = $null
    $newBmp = $null
    try {
        # Load via clone so the source file is not locked during atomic replace.
        $srcBmp = [System.Drawing.Bitmap]::FromFile($sourcePath)
        $srcBmpClone = New-Object System.Drawing.Bitmap($srcBmp)
        $srcBmp.Dispose()
        $srcBmp = $srcBmpClone
        $srcBmpClone = $null

        $currentW = $targetW
        $currentH = $targetH
        $jpegQuality = 90
        $saved = $false

        for ($attempt = 0; $attempt -lt 6; $attempt++) {
            if ($null -ne $newBmp) { $newBmp.Dispose(); $newBmp = $null }
            $newBmp = New-ImageGuardResizedBitmap -Source $srcBmp -Width $currentW -Height $currentH

            if (Test-Path -LiteralPath $tmpPath) { Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue }
            if ($PSCmdlet.ShouldProcess($destPath, "Downscale image to ${currentW}x${currentH} (attempt $($attempt + 1))")) {
                Save-ImageGuardBitmap -Bitmap $newBmp -Path $tmpPath -FormatInfo $formatInfo -JpegQuality $jpegQuality
            }
            else {
                # -WhatIf: do not write anything.
                $result = [pscustomobject]@{
                    Path           = $sourcePath
                    OutputPath     = $destPath
                    OriginalWidth  = $inspection.Width
                    OriginalHeight = $inspection.Height
                    OriginalBytes  = $inspection.Bytes
                    NewWidth       = $currentW
                    NewHeight      = $currentH
                    NewBytes       = $null
                    Modified       = $true
                    Skipped        = $false
                    Reason         = "would downscale to ${currentW}x${currentH} (WhatIf)"
                }
                return $result
            }

            $newBytes = Get-ImageGuardByteLength -Path $tmpPath
            $withinDim = ($currentW -le $MaxDimension) -and ($currentH -le $MaxDimension)
            $withinBytes = $newBytes -le $MaxBytes
            if ($withinDim -and $withinBytes) {
                $saved = $true
                break
            }

            # Need another pass: shrink further.
            if (-not $withinBytes -and $formatInfo.IsJpeg -and $jpegQuality -gt 60) {
                $jpegQuality -= 10
                continue
            }

            # Scale down further (both for oversized bytes on PNG and stubborn cases).
            $nextW = [Math]::Max(1, [int][Math]::Floor($currentW * 0.85))
            $nextH = [Math]::Max(1, [int][Math]::Floor($currentH * 0.85))
            if ($nextW -eq $currentW -and $nextH -eq $currentH) {
                if ($currentW -gt 1) { $nextW = $currentW - 1 }
                if ($currentH -gt 1) { $nextH = $currentH - 1 }
            }
            if ($nextW -lt 1 -or $nextH -lt 1 -or ($nextW -eq $currentW -and $nextH -eq $currentH)) {
                # Cannot shrink further; accept best effort.
                $saved = $true
                break
            }
            $currentW = $nextW
            $currentH = $nextH
        }

        if (-not $saved) {
            # Last write (best effort) is already at $tmpPath from the loop.
            $saved = Test-Path -LiteralPath $tmpPath
        }

        $finalBytes = $null
        if (Test-Path -LiteralPath $tmpPath) {
            $finalBytes = Get-ImageGuardByteLength -Path $tmpPath
            # Atomic replace/move into place.
            Move-ImageGuardFileAtomic -TempPath $tmpPath -DestinationPath $destPath
        }

        return [pscustomobject]@{
            Path           = $sourcePath
            OutputPath     = $destPath
            OriginalWidth  = $inspection.Width
            OriginalHeight = $inspection.Height
            OriginalBytes  = $inspection.Bytes
            NewWidth       = $currentW
            NewHeight      = $currentH
            NewBytes       = $finalBytes
            Modified       = $true
            Skipped        = $false
            Reason         = "downscaled from $($inspection.Width)x$($inspection.Height)/$($inspection.Bytes)B to ${currentW}x${currentH}/$($finalBytes)B"
        }
    }
    finally {
        if ($null -ne $newBmp) { $newBmp.Dispose() }
        if ($null -ne $srcBmpClone) { $srcBmpClone.Dispose() }
        if ($null -ne $srcBmp) { $srcBmp.Dispose() }
        # Never leave a partial temp file behind.
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-ImageGuard {
    <#
    .SYNOPSIS
        Entry point: report or downscale one or more image attachments.
    .DESCRIPTION
        -Report mode lists each input with status/reason (no writes) — the explicit warning
        surface for what OpenCode would silently drop.
        Otherwise downscales oversized images and passes through small ones byte-identical.
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [Parameter(Mandatory = $true)][string[]]$InputPath,
        [string]$OutputPath,
        [ValidateRange(1, [int]::MaxValue)]
        [int]$MaxDimension = 2048,
        [ValidateRange(1, [int]::MaxValue)]
        [int]$MaxBytes = 1572864,
        [switch]$Force,
        [switch]$Report
    )

    $results = [System.Collections.Generic.List[object]]::new()
    # Accept both native array binding and comma-separated CLI strings.
    $paths = @(
        $InputPath |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_ -split ',' } |
            ForEach-Object { $_.Trim() } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
    if ($paths.Count -eq 0) {
        throw 'No -InputPath provided.'
    }
    if (-not $Report -and $OutputPath -and $paths.Count -gt 1) {
        throw '-OutputPath can only be used with a single -InputPath (or use -Report / -Force for multiple inputs).'
    }

    foreach ($p in $paths) {
        if ($Report) {
            $results.Add((Test-ImageAttachment -Path $p -MaxDimension $MaxDimension -MaxBytes $MaxBytes))
        }
        else {
            $results.Add((Limit-ImageAttachment -InputPath $p -OutputPath $OutputPath -MaxDimension $MaxDimension -MaxBytes $MaxBytes -Force:$Force))
        }
    }

    return @($results.ToArray())
}

# ---------------------------------------------------------------------------
# CLI entry point (runs only when executed directly, not when dot-sourced)
# ---------------------------------------------------------------------------
if ($MyInvocation.InvocationName -ne '.') {
    try {
        $effectiveWhatIf = $WhatIfPreference -or $WhatIfSupport
        if ($effectiveWhatIf) {
            # Honor -WhatIfSupport as an alias by setting WhatIfPreference for the scope.
            $WhatIfPreference = $true
        }

        $paths = @($InputPath | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($paths.Count -eq 0) {
            Write-Error 'No -InputPath provided.'
            exit 2
        }

        $results = Invoke-ImageGuard -InputPath $paths -OutputPath $OutputPath -MaxDimension $MaxDimension -MaxBytes $MaxBytes -Force:$Force -Report:$Report

        if ($Report) {
            foreach ($r in $results) {
                $flag = if ($r.WouldModify) { '[WARN]' } else { '[OK]  ' }
                Write-Output ("{0} {1} ({2}x{3}, {4} bytes) - {5}" -f $flag, $r.Path, $r.Width, $r.Height, $r.Bytes, $r.Reason)
            }
            # Exit non-zero when any attachment would be dropped/modified so callers can gate on it.
            $bad = @($results | Where-Object { $_.WouldModify }).Count
            if ($bad -gt 0) {
                Write-Output ("SUMMARY: {0} of {1} attachment(s) would be dropped/modified by OpenCode; downscale before dispatch." -f $bad, $results.Count)
                exit 1
            }
            Write-Output ("SUMMARY: {0} attachment(s) within limits; no action needed." -f $results.Count)
            exit 0
        }
        else {
            foreach ($r in $results) {
                if ($r.Modified) {
                    Write-Output ("[DOWNSCALED] {0} -> {1} ({2}x{3}/{4}B => {5}x{6}/{7}B)" -f $r.Path, $r.OutputPath, $r.OriginalWidth, $r.OriginalHeight, $r.OriginalBytes, $r.NewWidth, $r.NewHeight, $r.NewBytes)
                }
                else {
                    Write-Output ("[OK] {0} ({1}x{2}, {3} bytes) - {4}" -f $r.Path, $r.OriginalWidth, $r.OriginalHeight, $r.OriginalBytes, $r.Reason)
                }
            }
            exit 0
        }
    }
    catch {
        Write-Error -ErrorRecord $_
        exit 2
    }
}
