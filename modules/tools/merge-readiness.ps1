# Compatibility forwarder (Factory module split, T068): the engine and its
# self-tests resolve helper scripts from the grandparent of the engine dir
# (the orchestration runtime layout). In the module source tree that
# grandparent is modules/, so this forwards to the factory-tools source.
$target = Join-Path $PSScriptRoot '..\factory-tools\tools\merge-readiness.ps1'
if (-not (Test-Path -LiteralPath $target)) { Write-Error "module source not found: $target"; exit 2 }
if ($MyInvocation.InvocationName -eq '.') { . $target @args }
else {
    $before = $LASTEXITCODE
    & $target @args
    if ($LASTEXITCODE -ne $before) { exit $LASTEXITCODE }
}
