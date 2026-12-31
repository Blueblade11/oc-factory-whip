#Requires -Version 7.0
# T1169 hermetic benchmark: serial (-Parallel 1) vs bounded-parallel (-Parallel 4)
# for a patched tools/check.ps1 copy. Builds a throwaway fixture tree of
# synthetic suites (fixed sleep so results are deterministic), runs each mode,
# and reports wall-clock ms, exit code and an output hash proving identical
# result ordering. Nothing outside the temp fixture is modified.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$CheckPath,
    [int]$SuiteCount = 8,
    [int]$SleepMs = 1000,
    [string]$OutJson = ''
)

$ErrorActionPreference = 'Stop'
$pwsh = (Get-Command 'pwsh').Source
$base = Join-Path ([System.IO.Path]::GetTempPath()) ('t1169-bench-' + [guid]::NewGuid().ToString('N'))
$fx = Join-Path $base 'fixture'
$null = New-Item -ItemType Directory -Path (Join-Path $fx 'tools') -Force

try {
    for ($i = 1; $i -le $SuiteCount; $i++) {
        $n = 's{0:d2}' -f $i
        $body = @(
            "Start-Sleep -Milliseconds $SleepMs",
            "Write-Host 'bench $n done'",
            "if ('$n' -eq 's05') { Write-Host 'BENCH-FAIL $n'; exit 5 }",
            'exit 0'
        )
        Set-Content -LiteralPath (Join-Path $fx "tools\$n-tests.ps1") -Value $body -Encoding UTF8
    }

    function Invoke-Case {
        param([string]$Label, [string[]]$Extra)
        $argsList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $CheckPath, '-Root', $fx) + $Extra
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $out = & $pwsh @argsList 2>&1 | Out-String
        $sw.Stop()
        $sha = (Get-FileHash -InputStream ([System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes($out))) -Algorithm SHA256).Hash.Substring(0, 16)
        return [pscustomobject]@{
            label    = $Label
            extra    = ($Extra -join ' ')
            wall_ms  = [math]::Round($sw.Elapsed.TotalMilliseconds, 0)
            exit     = $LASTEXITCODE
            output_sha = $sha
        }
    }

    $results = @()
    $results += Invoke-Case 'serial-p1' @('-Parallel', '1')
    $results += Invoke-Case 'parallel-p4-a' @('-Parallel', '4')
    $results += Invoke-Case 'parallel-p4-b' @('-Parallel', '4')

    $results | Format-Table -AutoSize | Out-String -Width 160
    if ($OutJson) { $results | ConvertTo-Json | Set-Content -LiteralPath $OutJson -Encoding UTF8 }
}
finally {
    Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction SilentlyContinue
}
