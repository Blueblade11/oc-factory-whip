# Compatibility shim (Factory module split, T068 / T579 corrective #513):
# the source now lives in <repo>\tools; this forwards with the identical
# invocation contract (same arguments, same output, same exit code).
$target = Join-Path $PSScriptRoot '..\..\factory-tools\tools\task-complete-guard.ps1'
if (-not (Test-Path -LiteralPath $target)) { Write-Error "module source not found: $target"; exit 2 }
if ($MyInvocation.InvocationName -eq '.') {
    . $target @args
}
else {
    try {
        $before = $LASTEXITCODE
        & $target @args
        if ($LASTEXITCODE -ne $before) { exit $LASTEXITCODE }
    }
    catch {
        Write-Error -ErrorRecord $_
        exit 1
    }
}