# Compatibility shim (Factory module split, T068): the source now lives in the
# module tree; this forwards with the identical invocation contract (same
# arguments, same output, same exit code). Dot-sourcing is preserved for callers
# that load the script for its functions. A terminating error is never masked as
# success: it is written through and the shim exits non-zero.
$target = Join-Path $PSScriptRoot '..\..\modules\factory-tools\tools\model-schedule\set-time-routed-model-tests.ps1'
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
