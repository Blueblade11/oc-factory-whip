# Compatibility shim (Factory module split, T068/T312): forwards to the module test suite.
$target = Join-Path $PSScriptRoot '..\modules\factory-tools\tools\context-budget-compact-tests.ps1'
if (-not (Test-Path -LiteralPath $target)) { Write-Error "module source not found: $target"; exit 2 }
if ($MyInvocation.InvocationName -eq '.') { . $target @args }
else {
    try {
        $before = $LASTEXITCODE
        & $target @args
        if ($LASTEXITCODE -ne $before) { exit $LASTEXITCODE }
    }
    catch { Write-Error -ErrorRecord $_; exit 1 }
}
