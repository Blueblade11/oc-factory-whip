# Compatibility shim (Factory module split, T068): the source now lives in the
# module tree; this forwards with the identical invocation contract (same
# arguments, same output, same exit code). Dot-sourcing is preserved for callers
# that load the script for its functions. A terminating error is never masked as
# success: it is written through and the shim exits non-zero.
#
# Argument forwarding (T348/#429): callers that splat a hashtable into this shim
# produce tokens like '-Name:' followed by the value (switches: '-Switch:' True/
# False), which an array splat forwards as stray positional values. The shim
# therefore re-pairs '-Name[:]  value' tokens into a hashtable splat so every
# parameter arrives intact. Bare '-Switch' tokens default to $true.
$target = Join-Path $PSScriptRoot '..\modules\factory-tools\tools\worker-model-record-exhaustion.ps1'
if (-not (Test-Path -LiteralPath $target)) { Write-Error "module source not found: $target"; exit 2 }
if ($MyInvocation.InvocationName -eq '.') {
    . $target @args
}
else {
    try {
        $before = $LASTEXITCODE
        $named = @{}
        $positional = New-Object System.Collections.Generic.List[object]
        for ($i = 0; $i -lt $args.Count; $i++) {
            $tok = $args[$i]
            if (($tok -is [string]) -and ($tok -match '^-([A-Za-z][A-Za-z0-9_]*):?$')) {
                $name = $Matches[1]
                $value = $true
                if (($i + 1) -lt $args.Count) {
                    $next = $args[$i + 1]
                    $nextIsParam = ($next -is [string]) -and $next.StartsWith('-')
                    if (-not $nextIsParam) { $value = $next; $i++ }
                }
                $named[$name] = $value
            } else {
                $positional.Add($tok)
            }
        }
        if ($positional.Count -gt 0) { & $target @named @($positional.ToArray()) }
        else { & $target @named }
        if ($LASTEXITCODE -ne $before) { exit $LASTEXITCODE }
    }
    catch {
        Write-Error -ErrorRecord $_
        exit 1
    }
}
