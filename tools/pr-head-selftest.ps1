#Requires -Version 5.1
<#
.SYNOPSIS
    Exact-head 'selftest' check-run verifier for a PR head SHA (T1181).

.DESCRIPTION
    Deterministic, read-only helper that answers one question: does the
    CURRENT head commit (exact headRefOid, not an older run) carry a
    'selftest' check-run that is completed with conclusion=success?

    GitHub API calls (read-only):
      gh api repos/<owner>/<repo>/commits/<headRefOid>/check-runs \
          --paginate --jq '.check_runs[] | [.id, .name, .status, (.conclusion // ""), .head_sha] | @tsv'
      gh api repos/<owner>/<repo>/pulls/<n> --jq .head.sha   (only with -Pr)

    A check-run only counts when its head_sha equals the requested head SHA
    exactly; runs on any other SHA (stale runs) are ignored. When several
    runs share the check name, the highest check-run id (the newest) wins.

    Exit codes (fail-closed):
      0  'selftest' on the exact head SHA is completed + success
      1  'selftest' missing, pending (queued/in_progress/requested), or not success
      2  usage error, gh missing, or API/parse failure

.PARAMETER Repo
    owner/repo (required).

.PARAMETER Sha
    Exact head commit SHA (40 hex chars) to verify.

.PARAMETER Pr
    PR number; resolves its current head SHA via the pulls API. Mutually
    exclusive with -Sha.

.PARAMETER CheckName
    Check-run name to verify (default 'selftest').

.PARAMETER GhExe
    gh executable (test seam; default 'gh').

.PARAMETER Json
    Emit a single JSON document instead of the human report.

.EXAMPLE
    pwsh tools/pr-head-selftest.ps1 -Repo Blueblade11/oc-factory-whip -Sha <headRefOid>
    pwsh tools/pr-head-selftest.ps1 -Repo Blueblade11/oc-factory-whip -Pr 1234 -Json
#>
[CmdletBinding()]
param(
    [string]$Repo = '',
    [string]$Sha = '',
    [int]$Pr = 0,
    [string]$CheckName = 'selftest',
    [string]$GhExe = 'gh',
    [switch]$Json
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$LASTEXITCODE = 0

function Invoke-Gh {
    param([string[]]$GhArguments)
    try {
        $out = @(& $GhExe @GhArguments 2>&1 | ForEach-Object { "$_" })
        $code = $LASTEXITCODE
    } catch {
        return [pscustomobject]@{ Ok = $false; ExitCode = -1; Output = @($_.Exception.Message) }
    }
    return [pscustomobject]@{ Ok = ($code -eq 0); ExitCode = $code; Output = $out }
}

function Write-SelfTestResult {
    param([System.Collections.IDictionary]$Result, [bool]$JsonOut)
    if ($JsonOut) {
        Write-Output ([pscustomobject]$Result | ConvertTo-Json -Depth 5)
        return
    }
    Write-Host ("pr-head-selftest: state={0} ok={1} repo={2} sha={3} check={4} status={5} conclusion={6} runId={7} runs={8}" -f `
            $Result['state'], $Result['ok'], $Result['repo'], $Result['sha'], $Result['checkName'], `
            $Result['status'], $Result['conclusion'], $Result['runId'], $Result['checkCount'])
    if ($Result['detail']) { Write-Host ("detail: " + $Result['detail']) }
}

$result = [ordered]@{
    ok         = $false
    state      = 'error'
    repo       = $Repo
    sha        = $Sha
    pr         = $Pr
    checkName  = $CheckName
    checkCount = 0
    runId      = 0
    status     = ''
    conclusion = ''
    detail     = ''
}

# --- usage validation (fail-closed, exit 2) ---
$usage = @()
if ([string]::IsNullOrWhiteSpace($Repo) -or ($Repo -notmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')) {
    $usage += '-Repo must be owner/repo'
}
if ($Pr -lt 0) { $usage += '-Pr must be a positive PR number' }
if ([string]::IsNullOrWhiteSpace($Sha) -and $Pr -le 0) {
    $usage += 'one of -Sha or -Pr is required'
}
if (-not [string]::IsNullOrWhiteSpace($Sha) -and $Pr -gt 0) {
    $usage += '-Sha and -Pr are mutually exclusive'
}
if (-not [string]::IsNullOrWhiteSpace($Sha) -and ($Sha -notmatch '^[0-9a-fA-F]{40}$')) {
    $usage += '-Sha must be a 40-hex commit SHA'
}
if ([string]::IsNullOrWhiteSpace($CheckName)) { $usage += '-CheckName must be non-empty' }
if ($usage.Count -gt 0) {
    $result['detail'] = ($usage -join '; ')
    Write-SelfTestResult -Result $result -JsonOut ([bool]$Json)
    [Console]::Error.WriteLine('usage error: ' + $result['detail'])
    exit 2
}

# --- gh availability (fail-closed, exit 2) ---
$ver = Invoke-Gh -GhArguments @('--version')
if (-not $ver.Ok) {
    $result['detail'] = 'gh unavailable: ' + (($ver.Output -join ' ').Trim())
    Write-SelfTestResult -Result $result -JsonOut ([bool]$Json)
    [Console]::Error.WriteLine('api error: ' + $result['detail'])
    exit 2
}

# --- resolve PR current head SHA when -Pr given ---
$headSha = $Sha
if ($Pr -gt 0) {
    $prRes = Invoke-Gh -GhArguments @('api', ("repos/{0}/pulls/{1}" -f $Repo, $Pr), '--jq', '.head.sha')
    if (-not $prRes.Ok) {
        $result['detail'] = 'pulls API failed: ' + (($prRes.Output -join ' ').Trim())
        Write-SelfTestResult -Result $result -JsonOut ([bool]$Json)
        [Console]::Error.WriteLine('api error: ' + $result['detail'])
        exit 2
    }
    $headSha = (($prRes.Output -join '') -replace '"', '').Trim()
    if ($headSha -notmatch '^[0-9a-fA-F]{40}$') {
        $result['detail'] = ("pulls API returned non-SHA head: '{0}'" -f $headSha)
        Write-SelfTestResult -Result $result -JsonOut ([bool]$Json)
        [Console]::Error.WriteLine('api error: ' + $result['detail'])
        exit 2
    }
}
$result['sha'] = $headSha
$shaLower = $headSha.ToLowerInvariant()

# --- fetch check-runs for the exact head SHA ---
$jqExpr = '.check_runs[] | [.id, .name, .status, (.conclusion // ""), .head_sha] | @tsv'
$apiPath = ("repos/{0}/commits/{1}/check-runs" -f $Repo, $headSha)
$cr = Invoke-Gh -GhArguments @('api', $apiPath, '--paginate', '--jq', $jqExpr)
if (-not $cr.Ok) {
    $result['detail'] = 'check-runs API failed: ' + (($cr.Output -join ' ').Trim())
    Write-SelfTestResult -Result $result -JsonOut ([bool]$Json)
    [Console]::Error.WriteLine('api error: ' + $result['detail'])
    exit 2
}

$runs = @()
foreach ($line in $cr.Output) {
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $parts = @($line -split "`t")
    if ($parts.Count -lt 5) {
        $result['detail'] = ("unparseable check-runs output line: '{0}'" -f $line)
        Write-SelfTestResult -Result $result -JsonOut ([bool]$Json)
        [Console]::Error.WriteLine('api error: ' + $result['detail'])
        exit 2
    }
    $runId = [long]0
    try { $runId = [long]$parts[0].Trim() } catch {
        $result['detail'] = ("unparseable check-run id: '{0}'" -f $parts[0])
        Write-SelfTestResult -Result $result -JsonOut ([bool]$Json)
        [Console]::Error.WriteLine('api error: ' + $result['detail'])
        exit 2
    }
    $runs += [pscustomobject]@{
        id         = $runId
        name       = $parts[1].Trim()
        status     = $parts[2].Trim().ToLowerInvariant()
        conclusion = $parts[3].Trim().ToLowerInvariant()
        headSha    = $parts[4].Trim().ToLowerInvariant()
    }
}
$result['checkCount'] = $runs.Count

# exact-head filter: head_sha must equal the requested SHA exactly
$matching = @($runs | Where-Object { $_.headSha -eq $shaLower -and $_.name -eq $CheckName })

if ($matching.Count -eq 0) {
    $otherSha = @($runs | Where-Object { $_.name -eq $CheckName -and $_.headSha -ne $shaLower } | ForEach-Object { $_.headSha } | Select-Object -Unique)
    $result['state'] = 'missing'
    if ($otherSha.Count -gt 0) {
        $result['detail'] = ("'{0}' exists only on other SHA(s): {1}" -f $CheckName, ($otherSha -join ','))
    } else {
        $result['detail'] = ("no '{0}' check-run on head SHA {1}" -f $CheckName, $headSha)
    }
    Write-SelfTestResult -Result $result -JsonOut ([bool]$Json)
    exit 1
}

$latest = @($matching | Sort-Object -Property id -Descending)[0]
$result['runId'] = [long]$latest.id
$result['status'] = $latest.status
$result['conclusion'] = $latest.conclusion

if ($latest.status -eq 'completed' -and $latest.conclusion -eq 'success') {
    $result['ok'] = $true
    $result['state'] = 'success'
    Write-SelfTestResult -Result $result -JsonOut ([bool]$Json)
    exit 0
}
if ($latest.status -ne 'completed') {
    $result['state'] = 'pending'
    $result['detail'] = ("'{0}' is {1}, not completed" -f $CheckName, $latest.status)
    Write-SelfTestResult -Result $result -JsonOut ([bool]$Json)
    exit 1
}
$result['state'] = 'failure'
$detail = $latest.conclusion
if ([string]::IsNullOrWhiteSpace($detail)) { $detail = '(none)' }
$result['detail'] = ("'{0}' completed with conclusion={1}" -f $CheckName, $detail)
Write-SelfTestResult -Result $result -JsonOut ([bool]$Json)
exit 1
