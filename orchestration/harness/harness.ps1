# Compatibility shim (Factory module split, T068) + bounded report rendering
# (T511, issue #667; T557, issue #739): the canonical engine lives in the
# module tree; this forwards with the identical invocation contract (same
# arguments, same output, same exit code). Bounded report rendering now lives in
# the canonical module engine's report path; this shim is a thin forwarder,
# including -KeepCompleted/-KeepMilestones pass-through. Dot-sourcing is
# preserved for callers that load the script for its functions. A terminating
# error is never masked as success: it is written through and the shim exits
# non-zero.
$target = Join-Path $PSScriptRoot '..\..\modules\factory-core\engine\harness.ps1'
if (-not (Test-Path -LiteralPath $target)) { Write-Error "module source not found: $target"; exit 2 }

if ($MyInvocation.InvocationName -eq '.') {
    . $target @args
}
else {
    try {
        $global:LASTEXITCODE = 0
        & $target @args
        # T1199 (#1139): forward the engine's exit code (help/success 0, unknown
        # verb 1) instead of leaking the last native command's exit code.
        if ($LASTEXITCODE) { exit $LASTEXITCODE }
        exit 0
    }
    catch {
        Write-Error -ErrorRecord $_
        exit 1
    }
}