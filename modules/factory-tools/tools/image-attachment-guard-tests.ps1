#Requires -Version 7.0
<#
.SYNOPSIS
    Hermetic tests for tools/image-attachment-guard.ps1 (T497 / issue #627).
.DESCRIPTION
    Generates synthetic test images in a temp dir via System.Drawing (no fixtures committed).
    Asserts: small image untouched (byte-identical), oversized image downscaled to <= threshold
    with aspect ratio preserved, format preserved, atomic write (no partial files), -WhatIf
    makes no changes, report mode output correct. Deterministic, no host paths.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
# T1005/#973: shared Start-Process quoting helper (spaced-path safe).
. (Join-Path $PSScriptRoot 'process-quoting.ps1')

$script:Pass = 0
$script:Fail = 0
$script:Failures = @()

function Assert-True {
    param([string]$Name, [bool]$Cond)
    if ($Cond) {
        $script:Pass++
        Write-Host "PASS  $Name"
    }
    else {
        $script:Fail++
        $script:Failures += $Name
        Write-Host "FAIL  $Name"
    }
}

function Assert-Throws {
    param([string]$Name, [scriptblock]$Block)
    $threw = $false
    try { & $Block } catch { $threw = $true }
    Assert-True $Name $threw
}

function New-TestPng {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][int]$Width,
        [Parameter(Mandatory = $true)][int]$Height,
        [int]$NoiseSeed = 1
    )
    $bmp = $null
    $g = $null
    try {
        $bmp = New-Object System.Drawing.Bitmap($Width, $Height, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.Clear([System.Drawing.Color]::FromArgb(255, 30, 60, 90))
        # Deterministic "noise" blocks so the PNG is not trivially tiny/compressible in a degenerate way.
        $rng = [System.Random]::new($NoiseSeed)
        $brush = $null
        try {
            for ($i = 0; $i -lt 120; $i++) {
                $x = $rng.Next(0, [Math]::Max(1, $Width))
                $y = $rng.Next(0, [Math]::Max(1, $Height))
                $w = $rng.Next(1, [Math]::Max(2, [int]($Width / 6)))
                $h = $rng.Next(1, [Math]::Max(2, [int]($Height / 6)))
                $color = [System.Drawing.Color]::FromArgb(255, $rng.Next(0, 256), $rng.Next(0, 256), $rng.Next(0, 256))
                $brush = New-Object System.Drawing.SolidBrush($color)
                $g.FillRectangle($brush, $x, $y, $w, $h)
                $brush.Dispose()
                $brush = $null
            }
        }
        finally {
            if ($null -ne $brush) { $brush.Dispose() }
        }
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    }
    finally {
        if ($null -ne $g) { $g.Dispose() }
        if ($null -ne $bmp) { $bmp.Dispose() }
    }
}

function New-TestJpeg {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][int]$Width,
        [Parameter(Mandatory = $true)][int]$Height,
        [int]$Quality = 92,
        [int]$NoiseSeed = 7
    )
    $bmp = $null
    $g = $null
    $encoderParams = $null
    $qualityParam = $null
    try {
        $bmp = New-Object System.Drawing.Bitmap($Width, $Height, [System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        $g.Clear([System.Drawing.Color]::FromArgb(255, 100, 120, 140))
        $rng = [System.Random]::new($NoiseSeed)
        $brush = $null
        try {
            for ($i = 0; $i -lt 160; $i++) {
                $x = $rng.Next(0, [Math]::Max(1, $Width))
                $y = $rng.Next(0, [Math]::Max(1, $Height))
                $w = $rng.Next(1, [Math]::Max(2, [int]($Width / 5)))
                $h = $rng.Next(1, [Math]::Max(2, [int]($Height / 5)))
                $color = [System.Drawing.Color]::FromArgb(255, $rng.Next(0, 256), $rng.Next(0, 256), $rng.Next(0, 256))
                $brush = New-Object System.Drawing.SolidBrush($color)
                $g.FillRectangle($brush, $x, $y, $w, $h)
                $brush.Dispose()
                $brush = $null
            }
        }
        finally {
            if ($null -ne $brush) { $brush.Dispose() }
        }
        $dir = Split-Path -Parent $Path
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $codec = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' } | Select-Object -First 1
        $encoderParams = New-Object System.Drawing.Imaging.EncoderParameters(1)
        $qualityParam = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [int64]$Quality)
        $encoderParams.Param[0] = $qualityParam
        $bmp.Save($Path, $codec, $encoderParams)
    }
    finally {
        if ($null -ne $qualityParam) { $qualityParam.Dispose() }
        if ($null -ne $encoderParams) { $encoderParams.Dispose() }
        if ($null -ne $g) { $g.Dispose() }
        if ($null -ne $bmp) { $bmp.Dispose() }
    }
}

function Get-ImageMeta {
    param([Parameter(Mandatory = $true)][string]$Path)
    $bmp = $null
    try {
        $bmp = [System.Drawing.Bitmap]::FromFile($Path)
        return [pscustomobject]@{
            Width  = [int]$bmp.Width
            Height = [int]$bmp.Height
            Bytes  = [int64](Get-Item -LiteralPath $Path).Length
        }
    }
    finally {
        if ($null -ne $bmp) { $bmp.Dispose() }
    }
}

function Invoke-GuardCli {
    param([string[]]$Arguments)
    $psExe = 'pwsh'
    $o = [System.IO.Path]::GetTempFileName()
    $e = [System.IO.Path]::GetTempFileName()
    try {
        $argList = @('-NoProfile', '-File', $script:ToolPath) + $Arguments
        $proc = Start-QuotedProcess -FilePath $psExe -ArgumentList $argList -Wait -PassThru -NoNewWindow -RedirectStandardOutput $o -RedirectStandardError $e
        $out = (Get-Content -LiteralPath $o -Raw)
        $err = (Get-Content -LiteralPath $e -Raw)
        return [pscustomobject]@{
            ExitCode = [int]$proc.ExitCode
            Out      = $out
            Err      = $err
            All      = (($out + "`n" + $err).Trim())
        }
    }
    finally {
        Remove-Item -LiteralPath $o, $e -Force -ErrorAction SilentlyContinue
    }
}

# ---------- setup ----------
Add-Type -AssemblyName System.Drawing

$script:ToolPath = Join-Path $PSScriptRoot 'image-attachment-guard.ps1'
if (-not (Test-Path -LiteralPath $script:ToolPath -PathType Leaf)) {
    throw "Tool not found: $script:ToolPath"
}

$work = Join-Path ([System.IO.Path]::GetTempPath()) ("image-guard-tests-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

try {
    # Dot-source the tool for direct function tests.
    . $script:ToolPath

    # ===== 1. Small PNG passes through byte-identical (no resize) =====
    $small = Join-Path $work 'small.png'
    New-TestPng -Path $small -Width 320 -Height 200 -NoiseSeed 11
    $smallBeforeHash = (Get-FileHash -LiteralPath $small -Algorithm SHA256).Hash
    $smallBefore = Get-ImageMeta -Path $small
    $res1 = Limit-ImageAttachment -InputPath $small -MaxDimension 2048 -MaxBytes 1572864
    $smallAfterHash = (Get-FileHash -LiteralPath $small -Algorithm SHA256).Hash
    Assert-True 'small png not modified' ($res1.Modified -eq $false)
    Assert-True 'small png reason mentions byte-identical' ($res1.Reason -match 'byte-identical')
    Assert-True 'small png source hash unchanged' ($smallBeforeHash -eq $smallAfterHash)
    Assert-True 'small png dimensions unchanged' ($res1.NewWidth -eq $smallBefore.Width -and $res1.NewHeight -eq $smallBefore.Height)
    Assert-True 'small png bytes unchanged' ([int64]$res1.NewBytes -eq [int64]$smallBefore.Bytes)

    # ===== 2. Small PNG copied byte-identical when OutputPath differs =====
    $smallOut = Join-Path $work 'small-copy.png'
    $res2 = Limit-ImageAttachment -InputPath $small -OutputPath $smallOut -MaxDimension 2048 -MaxBytes 1572864
    Assert-True 'small copy not modified' ($res2.Modified -eq $false)
    Assert-True 'small copy exists' (Test-Path -LiteralPath $smallOut)
    $smallOutHash = (Get-FileHash -LiteralPath $smallOut -Algorithm SHA256).Hash
    Assert-True 'small copy byte-identical' ($smallBeforeHash -eq $smallOutHash)

    # ===== 3. Oversized-dimension PNG is downscaled to <= threshold, aspect preserved, format preserved =====
    $big = Join-Path $work 'big.png'
    New-TestPng -Path $big -Width 4000 -Height 2000 -NoiseSeed 22
    $bigBefore = Get-ImageMeta -Path $big
    $bigOut = Join-Path $work 'big.safe.png'
    $res3 = Limit-ImageAttachment -InputPath $big -OutputPath $bigOut -MaxDimension 2048 -MaxBytes 1572864
    $bigAfter = Get-ImageMeta -Path $bigOut
    Assert-True 'big png modified' ($res3.Modified -eq $true)
    Assert-True 'big png output exists' (Test-Path -LiteralPath $bigOut)
    Assert-True 'big png within dimension cap' ($bigAfter.Width -le 2048 -and $bigAfter.Height -le 2048)
    Assert-True 'big png max side is 2048' ($bigAfter.Width -eq 2048 -or $bigAfter.Height -eq 2048)
    # aspect ratio preserved (4000x2000 = 2:1)
    $ratioBefore = [double]$bigBefore.Width / [double]$bigBefore.Height
    $ratioAfter = [double]$bigAfter.Width / [double]$bigAfter.Height
    Assert-True 'big png aspect ratio preserved' ([Math]::Abs($ratioBefore - $ratioAfter) -lt 0.02)
    Assert-True 'big png format preserved (.png)' ([System.IO.Path]::GetExtension($bigOut).ToLowerInvariant() -eq '.png')
    Assert-True 'big png bytes reduced' ($bigAfter.Bytes -lt $bigBefore.Bytes)
    Assert-True 'big png source untouched' ((Get-ImageMeta -Path $big).Bytes -eq $bigBefore.Bytes)

    # ===== 4. Oversized JPEG is downscaled and format preserved =====
    $bigJpg = Join-Path $work 'big.jpg'
    New-TestJpeg -Path $bigJpg -Width 3000 -Height 1500 -NoiseSeed 33 -Quality 92
    $bigJpgBefore = Get-ImageMeta -Path $bigJpg
    $bigJpgOut = Join-Path $work 'big.safe.jpg'
    $res4 = Limit-ImageAttachment -InputPath $bigJpg -OutputPath $bigJpgOut -MaxDimension 1024 -MaxBytes 1572864
    $bigJpgAfter = Get-ImageMeta -Path $bigJpgOut
    Assert-True 'big jpg modified' ($res4.Modified -eq $true)
    Assert-True 'big jpg within dimension cap' ($bigJpgAfter.Width -le 1024 -and $bigJpgAfter.Height -le 1024)
    Assert-True 'big jpg aspect ratio preserved' ([Math]::Abs(([double]$bigJpgBefore.Width / $bigJpgBefore.Height) - ([double]$bigJpgAfter.Width / $bigJpgAfter.Height)) -lt 0.02)
    Assert-True 'big jpg format preserved (.jpg)' ([System.IO.Path]::GetExtension($bigJpgOut).ToLowerInvariant() -eq '.jpg')

    # ===== 5. Atomic write: no partial temp files left behind =====
    # Temp leftovers check: ensure no .tmp-image-guard-* remains in work dir.
    $leftovers = @(Get-ChildItem -LiteralPath $work -Filter '.tmp-image-guard-*' -ErrorAction SilentlyContinue)
    Assert-True 'no temp leftovers after success' ($leftovers.Count -eq 0)

    # ===== 6. -WhatIf makes no changes =====
    $whatIfSrc = Join-Path $work 'whatif.png'
    New-TestPng -Path $whatIfSrc -Width 3000 -Height 3000 -NoiseSeed 44
    $whatIfBeforeHash = (Get-FileHash -LiteralPath $whatIfSrc -Algorithm SHA256).Hash
    $whatIfOut = Join-Path $work 'whatif.safe.png'
    $res6 = Limit-ImageAttachment -InputPath $whatIfSrc -OutputPath $whatIfOut -MaxDimension 1024 -MaxBytes 1572864 -WhatIf
    Assert-True 'whatif reports modified' ($res6.Modified -eq $true)
    Assert-True 'whatif does not create output' (-not (Test-Path -LiteralPath $whatIfOut))
    Assert-True 'whatif source hash unchanged' (((Get-FileHash -LiteralPath $whatIfSrc -Algorithm SHA256).Hash) -eq $whatIfBeforeHash)
    $leftoversAfterWhatIf = @(Get-ChildItem -LiteralPath $work -Filter '.tmp-image-guard-*' -ErrorAction SilentlyContinue)
    Assert-True 'no temp leftovers after whatif' ($leftoversAfterWhatIf.Count -eq 0)

    # ===== 7. Report mode output correct (CLI) =====
    $reportSmall = Join-Path $work 'report-small.png'
    $reportBig = Join-Path $work 'report-big.png'
    New-TestPng -Path $reportSmall -Width 640 -Height 480 -NoiseSeed 55
    New-TestPng -Path $reportBig -Width 5000 -Height 4000 -NoiseSeed 66
    # Pass multiple paths as a single comma-separated argument for script CLI binding.
    $cliReport = Invoke-GuardCli -Arguments @('-InputPath', "$reportSmall,$reportBig", '-Report')
    Assert-True 'report exit code is 1 when oversized present' ($cliReport.ExitCode -eq 1)
    Assert-True 'report output contains OK for small' ($cliReport.All -match '\[OK\].*report-small\.png')
    Assert-True 'report output contains WARN for big' ($cliReport.All -match '\[WARN\].*report-big\.png')
    Assert-True 'report output mentions WOULD_BE_DROPPED_BY_OPENCODE' ($cliReport.All -match 'WOULD_BE_DROPPED_BY_OPENCODE')
    Assert-True 'report output has SUMMARY' ($cliReport.All -match 'SUMMARY: 1 of 2 attachment\(s\) would be dropped/modified')

    # ===== 8. Report mode all-ok exits 0 =====
    $cliReportOk = Invoke-GuardCli -Arguments @('-InputPath', $reportSmall, '-Report')
    Assert-True 'report all-ok exit code 0' ($cliReportOk.ExitCode -eq 0)
    Assert-True 'report all-ok summary' ($cliReportOk.All -match 'SUMMARY: 1 attachment\(s\) within limits; no action needed')

    # ===== 9. CLI downscale writes output and preserves format =====
    $cliBig = Join-Path $work 'cli-big.png'
    $cliOut = Join-Path $work 'cli-big.safe.png'
    New-TestPng -Path $cliBig -Width 3000 -Height 1000 -NoiseSeed 77
    $cliRun = Invoke-GuardCli -Arguments @('-InputPath', $cliBig, '-OutputPath', $cliOut, '-MaxDimension', '1000')
    Assert-True 'cli downscale exit 0' ($cliRun.ExitCode -eq 0)
    Assert-True 'cli downscale output exists' (Test-Path -LiteralPath $cliOut)
    $cliOutMeta = Get-ImageMeta -Path $cliOut
    Assert-True 'cli downscale within cap' ($cliOutMeta.Width -le 1000 -and $cliOutMeta.Height -le 1000)
    Assert-True 'cli downscale aspect preserved' ([Math]::Abs((3000/1000) - ($cliOutMeta.Width / [double]$cliOutMeta.Height)) -lt 0.02)
    Assert-True 'cli downscale output line' ($cliRun.All -match '\[DOWNSCALED\]')

    # ===== 10. Test-ImageAttachment returns structured fields =====
    $inspect = Test-ImageAttachment -Path $reportBig -MaxDimension 2048 -MaxBytes 1572864
    Assert-True 'inspect has Width' ($inspect.Width -eq 5000)
    Assert-True 'inspect has Height' ($inspect.Height -eq 4000)
    Assert-True 'inspect OverDimension true' ($inspect.OverDimension -eq $true)
    Assert-True 'inspect WouldModify true' ($inspect.WouldModify -eq $true)
    Assert-True 'inspect Status modify' ($inspect.Status -eq 'modify')
    Assert-True 'inspect Reason mentions dimension' ($inspect.Reason -match 'dimension')

    # ===== 11. Over-bytes but within dimension triggers downscale =====
    # Create a PNG that is within dimension but over a tiny byte cap.
    $fatPng = Join-Path $work 'fat.png'
    New-TestPng -Path $fatPng -Width 800 -Height 600 -NoiseSeed 88
    $fatBefore = Get-ImageMeta -Path $fatPng
    $fatOut = Join-Path $work 'fat.safe.png'
    # Use a tiny MaxBytes to force a size-triggered downscale.
    $res11 = Limit-ImageAttachment -InputPath $fatPng -OutputPath $fatOut -MaxDimension 2048 -MaxBytes 100
    $fatAfter = Get-ImageMeta -Path $fatOut
    Assert-True 'over-bytes triggers modify' ($res11.Modified -eq $true)
    Assert-True 'over-bytes output exists' (Test-Path -LiteralPath $fatOut)
    Assert-True 'over-bytes result smaller or attempted' ($fatAfter.Bytes -lt $fatBefore.Bytes)
    Assert-True 'over-bytes still within dimension cap' ($fatAfter.Width -le 2048 -and $fatAfter.Height -le 2048)

    # ===== 12. Force in-place replacement (atomic) =====
    $inplace = Join-Path $work 'inplace.png'
    New-TestPng -Path $inplace -Width 3000 -Height 1500 -NoiseSeed 99
    $inplaceBefore = Get-ImageMeta -Path $inplace
    $res12 = Limit-ImageAttachment -InputPath $inplace -MaxDimension 1000 -MaxBytes 1572864 -Force
    $inplaceAfter = Get-ImageMeta -Path $inplace
    Assert-True 'inplace modified' ($res12.Modified -eq $true)
    Assert-True 'inplace output path is source' ([string]::Equals($res12.OutputPath, $res12.Path, [System.StringComparison]::OrdinalIgnoreCase))
    Assert-True 'inplace within cap' ($inplaceAfter.Width -le 1000 -and $inplaceAfter.Height -le 1000)
    Assert-True 'inplace bytes changed' ($inplaceAfter.Bytes -ne $inplaceBefore.Bytes)
    $leftoversAfterInplace = @(Get-ChildItem -LiteralPath $work -Filter '.tmp-image-guard-*' -ErrorAction SilentlyContinue)
    Assert-True 'no temp leftovers after inplace' ($leftoversAfterInplace.Count -eq 0)

    # ===== 13. No temp leftovers overall =====
    $allLeftovers = @(Get-ChildItem -LiteralPath $work -Filter '.tmp-image-guard-*' -ErrorAction SilentlyContinue)
    Assert-True 'no temp leftovers final' ($allLeftovers.Count -eq 0)

    # ===== 14. Missing input throws =====
    Assert-Throws 'missing input throws' { Test-ImageAttachment -Path (Join-Path $work 'nope.png') -MaxDimension 2048 -MaxBytes 1572864 }

    # ===== 15. CLI -WhatIfSupport makes no changes =====
    $wis = Join-Path $work 'wis.png'
    $wisOut = Join-Path $work 'wis.safe.png'
    New-TestPng -Path $wis -Width 4096 -Height 2048 -NoiseSeed 123
    $wisHash = (Get-FileHash -LiteralPath $wis -Algorithm SHA256).Hash
    $cliWhatIf = Invoke-GuardCli -Arguments @('-InputPath', $wis, '-OutputPath', $wisOut, '-MaxDimension', '1024', '-WhatIfSupport')
    Assert-True 'cli WhatIfSupport exit 0' ($cliWhatIf.ExitCode -eq 0)
    Assert-True 'cli WhatIfSupport no output file' (-not (Test-Path -LiteralPath $wisOut))
    Assert-True 'cli WhatIfSupport source unchanged' (((Get-FileHash -LiteralPath $wis -Algorithm SHA256).Hash) -eq $wisHash)

}
finally {
    # Best-effort cleanup of temp workspace.
    try { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}

Write-Host ""
Write-Host "Results: $script:Pass passed, $script:Fail failed"
if ($script:Fail -gt 0) {
    $script:Failures | ForEach-Object { Write-Host "  - $_" }
    exit 1
}
else {
    exit 0
}
