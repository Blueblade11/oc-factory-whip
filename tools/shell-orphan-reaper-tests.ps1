# Compatibility shim (Factory module split): the source now lives in the
# module tree; this forwards with the identical invocation contract.
$target = Join-Path $PSScriptRoot '..\modules\factory-tools\tools\shell-orphan-reaper-tests.ps1'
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
