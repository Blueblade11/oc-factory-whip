#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic merge-proof guard (T494, issue #625).

.DESCRIPTION
    Fail-closed helpers that prevent stamping merge/complete/issue-close on an
    unconfirmed or failed PR merge. Every success path requires machine-checkable
    proof: merge API exit 0 AND response merged=true AND a non-empty merge SHA AND
    a re-read confirming the PR/branch is actually merged at that SHA on the base.

    Hermetic tests: tools/merge-proof-tests.ps1 (stubbed gh/git, no network).
    Compatibility: Windows PowerShell 5.1 and PowerShell 7 (pwsh).

.FUNCTIONS
    Invoke-VerifiedMerge  - merge via PR merge API, then require full proof.
    Assert-MergeProof     - assert all proof elements; machine-readable result.
    Test-AdmissionProof   - parse/verify admission proof without truncation misreads.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function Get-MergeProofGitExe {
    # Resolve git.exe explicitly so tests can stub via PATH and so we do not
    # accidentally invoke a different git shim.
    $cmd = Get-Command -Name 'git' -CommandType Application,ExternalScript -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { return $cmd.Source }
    return 'git'
}

function Invoke-MergeProofNative {
    <#
    .SYNOPSIS
        Run a native command, capture ALL output (stdout+stderr merged as text),
        and return exit code + text. Never throws on non-zero exit; callers decide.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @()
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $FilePath @Arguments 2>&1 | ForEach-Object { "$_" }
        $code = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prev
    }
    $text = ($output -join "`n")
    return [pscustomobject]@{
        ExitCode = [int]$code
        Text     = [string]$text
        Lines    = @($output)
    }
}

function ConvertFrom-MergeProofJson {
    <#
    .SYNOPSIS
        Parse JSON text fail-closed. Returns $null on parse failure when
        -AllowNull is set; otherwise throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$Text,
        [switch]$AllowNull
    )
    $trimmed = ([string]$Text).Trim()
    if (-not $trimmed) {
        if ($AllowNull) { return $null }
        throw 'merge-proof: expected JSON but got empty output.'
    }
    try {
        # ConvertFrom-Json on PS5.1 returns arrays differently for single-element
        # arrays; -NoEnumerate is not available on PS5.1, so use the default.
        return $trimmed | ConvertFrom-Json
    }
    catch {
        if ($AllowNull) { return $null }
        throw "merge-proof: JSON parse failed: $($_.Exception.Message). Raw: $trimmed"
    }
}

function Get-MergeProofProperty {
    <#
    .SYNOPSIS
        Read a property from a PSCustomObject/hashtable case-insensitively.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Object,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        foreach ($k in $Object.Keys) { if ([string]$k -ieq $Name) { return $Object[$k] } }
        return $null
    }
    $prop = $Object.PSObject.Properties | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1
    if ($prop) { return $prop.Value }
    return $null
}

function Test-MergeProofMergedFlag {
    <#
    .SYNOPSIS
        Strictly interpret a merge API `merged` flag. Only JSON boolean true or
        the literal string "true" (case-insensitive) pass; every other value
        (including "false", 0, 1, arrays, null) fails closed. PowerShell's
        [bool] coercion treats the string "false" as true, so it is never used.
    #>
    [CmdletBinding()]
    param($Value)
    if ($null -eq $Value) { return $false }
    if ($Value -is [bool]) { return [bool]$Value }
    if ($Value -is [string]) { return ([string]$Value).Trim().ToLowerInvariant() -eq 'true' }
    return $false
}

function Get-MergeProofDetailSha {
    <#
    .SYNOPSIS
        Extract a merge commit SHA from a real harness journal `detail` string
        (e.g. "type=merge detail=PR #610 squash-merged at <40-hex> ...").
        Returns '' when the detail carries no SHA (e.g. "type=merge detail='pr=652'").
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Detail)
    $d = [string]$Detail
    if (-not $d) { return '' }
    $patterns = @(
        '(?i)\b(?:merge[-_]?sha|merge[-_]?commit|sha|commit)\s*[:=]\s*["'']?([0-9a-f]{7,40})\b',
        '(?i)\b(?:squash-)?merged\s+at\s+([0-9a-f]{7,40})\b',
        '(?i)\bmerged\s+([0-9a-f]{7,40})\b',
        '(?i)\b([0-9a-f]{40})\b'
    )
    foreach ($pattern in $patterns) {
        $m = [regex]::Match($d, $pattern)
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return ''
}

function New-MergeProofResult {
    [CmdletBinding()]
    param(
        [bool]$Ok,
        [string]$Reason,
        [string]$Sha = '',
        [string]$Repo = '',
        [int]$Pr = 0,
        [string]$State = '',
        [string]$MergeCommitSha = '',
        [string]$Base = '',
        [string]$BaseRef = '',
        [object]$MergeResponse = $null,
        [object]$PrView = $null,
        [string[]]$Evidence = @()
    )
    return [pscustomobject]@{
        ok             = [bool]$Ok
        reason         = [string]$Reason
        sha            = [string]$Sha
        repo           = [string]$Repo
        pr             = [int]$Pr
        state          = [string]$State
        mergeCommitSha = [string]$MergeCommitSha
        base           = [string]$Base
        baseRef        = [string]$BaseRef
        evidence       = @($Evidence)
        mergeResponse  = $MergeResponse
        prView         = $PrView
    }
}

function Format-MergeProofResult {
    [CmdletBinding()]
    param([Parameter(Mandatory)]$Result)
    $status = if ($Result.ok) { 'PASS' } else { 'FAIL' }
    $sha = if ($Result.sha) { $Result.sha } else { '' }
    $line = "MERGE_PROOF $status repo=$($Result.repo) pr=$($Result.pr) sha=$sha reason=$($Result.reason)"
    return $line
}

function Assert-MergeProof {
    <#
    .SYNOPSIS
        Assert all merge proof elements. Fail-closed.

    .DESCRIPTION
        Validates:
          - merge response (when provided): merged=true and sha non-empty
          - expected SHA is non-empty
          - PR view (gh pr view): state=CLOSED, merged=true, mergeCommit matches SHA
          - SHA is ancestor of base ref (git merge-base --is-ancestor) confirming
            the merge SHA is on the base branch

        Returns a machine-readable result object. Throws on failure unless -NoThrow.

    .PARAMETER MergeResponse
        The merge API response (JSON string or parsed object). When provided, its
        merged/sha fields are validated as proof elements.

    .PARAMETER NoThrow
        Return the fail result object instead of throwing. Default: throw on fail.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][int]$Pr,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Sha,
        [string]$Base = 'main',
        [string]$BaseRef = '',
        [object]$MergeResponse = $null,
        [string]$GhExe = 'gh',
        [string]$RepoPath = '',
        [switch]$NoThrow
    )

    $evidence = @()
    $expectedSha = ([string]$Sha).Trim()
    $effectiveBaseRef = if ($BaseRef) { [string]$BaseRef } else { "origin/$Base" }

    # 0) Expected SHA must be present
    if (-not $expectedSha) {
        $r = New-MergeProofResult -Ok $false -Reason 'missing-expected-sha' -Repo $Repo -Pr $Pr -Sha $expectedSha -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence
        $line = Format-MergeProofResult $r
        Write-Output $line
        if ($NoThrow) { return $r }
        throw "merge-proof: FAIL - missing expected SHA. $line"
    }
    $evidence += "expected_sha=$expectedSha"

    # 1) Validate merge response when provided
    $mergeObj = $null
    if ($null -ne $MergeResponse) {
        if ($MergeResponse -is [string]) {
            $mergeObj = ConvertFrom-MergeProofJson -Text $MergeResponse -AllowNull
        } else {
            $mergeObj = $MergeResponse
        }
        if ($null -eq $mergeObj) {
            $r = New-MergeProofResult -Ok $false -Reason 'merge-response-unparseable' -Repo $Repo -Pr $Pr -Sha $expectedSha -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence -MergeResponse $MergeResponse
            $line = Format-MergeProofResult $r
            Write-Output $line
            if ($NoThrow) { return $r }
            throw "merge-proof: FAIL - merge response unparseable. $line"
        }
        $mergedFlag = Get-MergeProofProperty -Object $mergeObj -Name 'merged'
        $respSha = [string](Get-MergeProofProperty -Object $mergeObj -Name 'sha')
        $respSha = $respSha.Trim()
        $mergedBool = Test-MergeProofMergedFlag -Value $mergedFlag
        $evidence += "merge_response.merged=$mergedBool"
        $evidence += "merge_response.sha=$respSha"
        if (-not $mergedBool) {
            $r = New-MergeProofResult -Ok $false -Reason 'merge-response-not-merged' -Repo $Repo -Pr $Pr -Sha $expectedSha -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence -MergeResponse $mergeObj
            $line = Format-MergeProofResult $r
            Write-Output $line
            if ($NoThrow) { return $r }
            throw "merge-proof: FAIL - merge API response merged!=true. $line"
        }
        if (-not $respSha) {
            $r = New-MergeProofResult -Ok $false -Reason 'merge-response-missing-sha' -Repo $Repo -Pr $Pr -Sha $expectedSha -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence -MergeResponse $mergeObj
            $line = Format-MergeProofResult $r
            Write-Output $line
            if ($NoThrow) { return $r }
            throw "merge-proof: FAIL - merge API response missing sha. $line"
        }
        if ($respSha -ne $expectedSha) {
            $r = New-MergeProofResult -Ok $false -Reason 'merge-response-sha-mismatch' -Repo $Repo -Pr $Pr -Sha $expectedSha -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence -MergeResponse $mergeObj
            $line = Format-MergeProofResult $r
            Write-Output $line
            if ($NoThrow) { return $r }
            throw "merge-proof: FAIL - merge response sha '$respSha' != expected '$expectedSha'. $line"
        }
    }

    # 2) Re-read PR state via gh pr view
    $prArgs = @('pr', 'view', "$Pr", '--repo', $Repo, '--json', 'state,mergedAt,mergedBy,mergeCommit')
    $prRun = Invoke-MergeProofNative -FilePath $GhExe -Arguments $prArgs
    $evidence += "gh_pr_view.exit_code=$($prRun.ExitCode)"
    if ($prRun.ExitCode -ne 0) {
        $r = New-MergeProofResult -Ok $false -Reason 'pr-view-failed' -Repo $Repo -Pr $Pr -Sha $expectedSha -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence -MergeResponse $mergeObj
        $line = Format-MergeProofResult $r
        Write-Output $line
        if ($NoThrow) { return $r }
        throw "merge-proof: FAIL - gh pr view failed (exit $($prRun.ExitCode)): $($prRun.Text). $line"
    }
    $prObj = ConvertFrom-MergeProofJson -Text $prRun.Text -AllowNull
    if ($null -eq $prObj) {
        $r = New-MergeProofResult -Ok $false -Reason 'pr-view-unparseable' -Repo $Repo -Pr $Pr -Sha $expectedSha -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence -MergeResponse $mergeObj
        $line = Format-MergeProofResult $r
        Write-Output $line
        if ($NoThrow) { return $r }
        throw "merge-proof: FAIL - gh pr view output unparseable. $line"
    }

    $state = [string](Get-MergeProofProperty -Object $prObj -Name 'state')
    $state = $state.Trim().ToUpperInvariant()
    $mergeCommit = Get-MergeProofProperty -Object $prObj -Name 'mergeCommit'
    $mergeCommitOid = ''
    if ($null -ne $mergeCommit) {
        $mergeCommitOid = [string](Get-MergeProofProperty -Object $mergeCommit -Name 'oid')
        $mergeCommitOid = $mergeCommitOid.Trim()
    }
    $mergedAt = [string](Get-MergeProofProperty -Object $prObj -Name 'mergedAt')
    $evidence += "pr.state=$state"
    $evidence += "pr.mergeCommit.oid=$mergeCommitOid"
    $evidence += "pr.mergedAt=$mergedAt"

    if ($state -ne 'MERGED' -and $state -ne 'CLOSED') {
        $r = New-MergeProofResult -Ok $false -Reason 'pr-not-merged-state' -Repo $Repo -Pr $Pr -Sha $expectedSha -State $state -MergeCommitSha $mergeCommitOid -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence -MergeResponse $mergeObj -PrView $prObj
        $line = Format-MergeProofResult $r
        Write-Output $line
        if ($NoThrow) { return $r }
        throw "merge-proof: FAIL - PR state '$state' is not MERGED/CLOSED. $line"
    }
    # gh pr view reports state MERGED for merged PRs; CLOSED can also mean closed-without-merge.
    # Require mergeCommit oid presence as proof of actual merge.
    if (-not $mergeCommitOid) {
        $r = New-MergeProofResult -Ok $false -Reason 'pr-missing-merge-commit' -Repo $Repo -Pr $Pr -Sha $expectedSha -State $state -MergeCommitSha $mergeCommitOid -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence -MergeResponse $mergeObj -PrView $prObj
        $line = Format-MergeProofResult $r
        Write-Output $line
        if ($NoThrow) { return $r }
        throw "merge-proof: FAIL - PR has no mergeCommit.oid (not actually merged). $line"
    }
    if ($mergeCommitOid -ne $expectedSha) {
        $r = New-MergeProofResult -Ok $false -Reason 'pr-merge-sha-mismatch' -Repo $Repo -Pr $Pr -Sha $expectedSha -State $state -MergeCommitSha $mergeCommitOid -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence -MergeResponse $mergeObj -PrView $prObj
        $line = Format-MergeProofResult $r
        Write-Output $line
        if ($NoThrow) { return $r }
        throw "merge-proof: FAIL - PR mergeCommit.oid '$mergeCommitOid' != expected '$expectedSha'. $line"
    }

    # 3) Confirm SHA is on the base (ancestor of base ref) via git
    $gitExe = Get-MergeProofGitExe
    $gitArgs = @()
    if ($RepoPath) {
        $gitArgs += @('-C', $RepoPath)
    }
    $gitArgs += @('merge-base', '--is-ancestor', $expectedSha, $effectiveBaseRef)
    $gitRun = Invoke-MergeProofNative -FilePath $gitExe -Arguments $gitArgs
    $evidence += "git_merge_base_is_ancestor.exit_code=$($gitRun.ExitCode)"
    $evidence += "base_ref=$effectiveBaseRef"
    if ($gitRun.ExitCode -ne 0) {
        $detail = $gitRun.Text.Trim()
        $r = New-MergeProofResult -Ok $false -Reason 'sha-not-on-base' -Repo $Repo -Pr $Pr -Sha $expectedSha -State $state -MergeCommitSha $mergeCommitOid -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence -MergeResponse $mergeObj -PrView $prObj
        $line = Format-MergeProofResult $r
        Write-Output $line
        if ($NoThrow) { return $r }
        throw "merge-proof: FAIL - SHA '$expectedSha' is not an ancestor of '$effectiveBaseRef' (exit $($gitRun.ExitCode)). $detail. $line"
    }

    $evidence += 'proof=all-elements-confirmed'
    $ok = New-MergeProofResult -Ok $true -Reason 'verified' -Repo $Repo -Pr $Pr -Sha $expectedSha -State $state -MergeCommitSha $mergeCommitOid -Base $Base -BaseRef $effectiveBaseRef -Evidence $evidence -MergeResponse $mergeObj -PrView $prObj
    $okLine = Format-MergeProofResult $ok
    Write-Output $okLine
    return $ok
}

function Invoke-VerifiedMerge {
    <#
    .SYNOPSIS
        Execute PR merge via GitHub API and require deterministic proof before success.

    .DESCRIPTION
        Fail-closed merge executor:
          1. Calls `gh api -X PUT repos/<repo>/pulls/<pr>/merge -f merge_method=<method>`
          2. Requires exit code 0
          3. Requires response JSON merged=true and non-empty sha
          4. Re-reads PR and verifies SHA is on the base (Assert-MergeProof)
        Any missing/failed element throws. Prints the SHA only on confirmed success.

    .PARAMETER Repo
        GitHub repo in owner/repo form.

    .PARAMETER Pr
        Pull request number.

    .PARAMETER Method
        Merge method (squash|merge|rebase). Default: squash.

    .PARAMETER ExpectedMerged
        When true (default), require merged=true in response.

    .PARAMETER Base
        Expected base branch name (default: main).

    .PARAMETER BaseRef
        Git ref to verify ancestry against (default: origin/<Base>).

    .PARAMETER GhExe
        gh executable (default: gh). Tests may stub via PATH.

    .PARAMETER RepoPath
        Local repo path for git ancestry check.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][int]$Pr,
        [string]$Method = 'squash',
        [bool]$ExpectedMerged = $true,
        [string]$Base = 'main',
        [string]$BaseRef = '',
        [string]$GhExe = 'gh',
        [string]$RepoPath = ''
    )

    $effectiveBaseRef = if ($BaseRef) { [string]$BaseRef } else { "origin/$Base" }
    $apiPath = "repos/$Repo/pulls/$Pr/merge"
    $args = @('api', '-X', 'PUT', $apiPath, '-f', "merge_method=$Method")

    $run = Invoke-MergeProofNative -FilePath $GhExe -Arguments $args
    if ($run.ExitCode -ne 0) {
        # Fail closed: include full output for diagnosis (no truncation).
        $r = New-MergeProofResult -Ok $false -Reason 'merge-api-failed' -Repo $Repo -Pr $Pr -Base $Base -BaseRef $effectiveBaseRef -Evidence @("gh_api.exit_code=$($run.ExitCode)", "gh_api.output=$($run.Text)")
        $line = Format-MergeProofResult $r
        Write-Output $line
        throw "merge-proof: FAIL - merge API call failed (exit $($run.ExitCode)). $($run.Text). $line"
    }

    $mergeObj = ConvertFrom-MergeProofJson -Text $run.Text -AllowNull
    if ($null -eq $mergeObj) {
        $r = New-MergeProofResult -Ok $false -Reason 'merge-response-unparseable' -Repo $Repo -Pr $Pr -Base $Base -BaseRef $effectiveBaseRef -Evidence @("gh_api.exit_code=0", "gh_api.output=$($run.Text)")
        $line = Format-MergeProofResult $r
        Write-Output $line
        throw "merge-proof: FAIL - merge API returned unparseable JSON. $($run.Text). $line"
    }

    $mergedFlag = Get-MergeProofProperty -Object $mergeObj -Name 'merged'
    $sha = [string](Get-MergeProofProperty -Object $mergeObj -Name 'sha')
    $sha = $sha.Trim()
    $mergedBool = Test-MergeProofMergedFlag -Value $mergedFlag

    if ($ExpectedMerged -and -not $mergedBool) {
        $r = New-MergeProofResult -Ok $false -Reason 'merge-response-not-merged' -Repo $Repo -Pr $Pr -Sha $sha -Base $Base -BaseRef $effectiveBaseRef -MergeResponse $mergeObj -Evidence @('gh_api.exit_code=0', "merge_response.merged=$mergedBool")
        $line = Format-MergeProofResult $r
        Write-Output $line
        throw "merge-proof: FAIL - merge API response merged!=true. $($run.Text). $line"
    }
    if (-not $sha) {
        $r = New-MergeProofResult -Ok $false -Reason 'merge-response-missing-sha' -Repo $Repo -Pr $Pr -Sha $sha -Base $Base -BaseRef $effectiveBaseRef -MergeResponse $mergeObj -Evidence @('gh_api.exit_code=0', "merge_response.merged=$mergedBool", 'merge_response.sha=')
        $line = Format-MergeProofResult $r
        Write-Output $line
        throw "merge-proof: FAIL - merge API response missing sha. $($run.Text). $line"
    }

    # Re-read PR/branch and confirm SHA is on base. This is the deterministic proof.
    $proof = Assert-MergeProof -Repo $Repo -Pr $Pr -Sha $sha -Base $Base -BaseRef $effectiveBaseRef -MergeResponse $mergeObj -GhExe $GhExe -RepoPath $RepoPath

    # Print the SHA only on confirmed success (issue requirement).
    Write-Output $sha
    return $proof
}

function Test-AdmissionProof {
    <#
    .SYNOPSIS
        Verify merge-admission proof. Fail-closed.

    .DESCRIPTION
        Two modes (can be combined):

        Record mode (-Project -Id [-Ref]):
          Reads .harness/evidence/admission/<id>-<ref>/record.json and asserts
          verdict=ACCEPT. Missing/unreadable/non-ACCEPT = FAIL. Also flags merge
          or complete events in the real harness journal ({at, cmd, task, detail})
          whose timestamp precedes the ACCEPT admission record for the task
          (timestamp-ordering guard; merge SHA extracted from detail as evidence).

        Output mode (-AdmissionOutput / -AdmissionOutputPath):
          Parses merge-admission output WITHOUT truncation misreads. Captures the
          full output, requires an explicit ACCEPT or REJECT marker, and fails
          closed on missing/ambiguous/truncated markers.

        Returns a machine-readable result object. Throws on failure unless -NoThrow.
    #>
    [CmdletBinding()]
    param(
        [string]$Project,
        [string]$Id,
        [string]$Ref,
        [string]$JournalPath,
        [object]$AdmissionOutput,
        [string]$AdmissionOutputPath,
        [switch]$NoThrow
    )

    $evidence = @()
    $ok = $true
    $reasons = @()
    $verdict = ''
    $recordPath = ''
    $mode = @()

    # --- Output parsing mode (prompt requirement: no truncation misreads) ---
    $hasOutput = $null -ne $AdmissionOutput -or $AdmissionOutputPath
    if ($hasOutput) {
        $mode += 'output'
        $raw = ''
        if ($AdmissionOutputPath) {
            if (-not (Test-Path -LiteralPath $AdmissionOutputPath)) {
                $ok = $false; $reasons += "admission-output-missing:$AdmissionOutputPath"
            } else {
                $raw = Get-Content -LiteralPath $AdmissionOutputPath -Raw
            }
        } elseif ($null -ne $AdmissionOutput) {
            if ($AdmissionOutput -is [System.Array]) { $raw = ($AdmissionOutput | ForEach-Object { "$_" }) -join "`n" }
            else { $raw = [string]$AdmissionOutput }
        }
        $rawText = [string]$raw
        $evidence += "output_length=$($rawText.Length)"
        # Explicit markers only. Do not guess from partial/truncated text.
        $hasAccept = $rawText -match '(?m)(^merge-admission\s+ACCEPT\b|\"verdict\"\s*:\s*\"ACCEPT\"|\bverdict=ACCEPT\b)'
        $hasReject = $rawText -match '(?m)(^merge-admission\s+REJECTED\b|merge-admission:\s*REJECT|\"verdict\"\s*:\s*\"REJECT\"|\bverdict=REJECT\b)'
        $evidence += "output_has_accept=$hasAccept"
        $evidence += "output_has_reject=$hasReject"
        if ($hasAccept -and $hasReject) {
            $ok = $false; $reasons += 'admission-output-ambiguous'
            $verdict = 'AMBIGUOUS'
        } elseif ($hasAccept) {
            $verdict = 'ACCEPT'
        } elseif ($hasReject) {
            $ok = $false; $reasons += 'admission-output-reject'
            $verdict = 'REJECT'
        } else {
            $ok = $false; $reasons += 'admission-output-unparseable-or-truncated'
            $verdict = 'UNKNOWN'
        }
    }

    # --- Record mode (issue requirement) ---
    $recordVerdict = ''
    $recordObj = $null
    $resolvedRecordPath = ''
    if ($Project -and $Id) {
        $mode += 'record'
        $harnessDir = Join-Path $Project '.harness'
        $admRoot = Join-Path $harnessDir 'evidence\admission'
        $candidates = @()
        if ($Ref) {
            $dirName = "$Id-$Ref" -replace '[^A-Za-z0-9._-]', '-'
            $candidates += (Join-Path $admRoot (Join-Path $dirName 'record.json'))
        } else {
            if (Test-Path -LiteralPath $admRoot) {
                $dirs = @(Get-ChildItem -LiteralPath $admRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "$Id-*" } | Sort-Object Name)
                foreach ($d in $dirs) { $candidates += (Join-Path $d.FullName 'record.json') }
            }
        }
        $evidence += "record_candidates=$($candidates.Count)"
        if ($candidates.Count -eq 0) {
            $ok = $false; $reasons += 'admission-record-missing'
        } else {
            # Pick the newest ACCEPT record by generatedAt if multiple; otherwise evaluate each.
            $acceptRecords = @()
            $anyRecord = $false
            foreach ($cand in $candidates) {
                if (-not (Test-Path -LiteralPath $cand)) { continue }
                $anyRecord = $true
                try {
                    $rec = Get-Content -LiteralPath $cand -Raw | ConvertFrom-Json
                } catch {
                    $ok = $false; $reasons += "admission-record-unreadable:$cand"
                    continue
                }
                $rv = [string](Get-MergeProofProperty -Object $rec -Name 'verdict')
                $rv = $rv.Trim().ToUpperInvariant()
                if ($rv -eq 'ACCEPT') {
                    $acceptRecords += [pscustomobject]@{ Path = $cand; Record = $rec }
                } elseif ($rv -eq 'REJECT') {
                    $evidence += "record_reject=$cand"
                    # a REJECT record exists; only fail if no ACCEPT record is found for this ref selection
                } else {
                    $ok = $false; $reasons += "admission-record-invalid-verdict:$cand"
                }
            }
            if (-not $anyRecord) {
                $ok = $false; $reasons += 'admission-record-missing'
            } elseif ($acceptRecords.Count -gt 0) {
                # use latest ACCEPT by generatedAt
                $picked = $acceptRecords | Sort-Object {
                    $ga = [string](Get-MergeProofProperty -Object $_.Record -Name 'generatedAt')
                    if ($ga) { try { [DateTime]::Parse($ga, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) } catch { [DateTime]::MinValue } } else { [DateTime]::MinValue }
                } -Descending | Select-Object -First 1
                $recordObj = $picked.Record
                $resolvedRecordPath = $picked.Path
                $recordVerdict = 'ACCEPT'
                $recordPath = $resolvedRecordPath
                $evidence += "record_accept=$resolvedRecordPath"
            } else {
                $ok = $false; $reasons += 'admission-record-not-accepted'
                $recordVerdict = 'REJECT'
                # report the first candidate for diagnostics
                $resolvedRecordPath = @($candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1)
                $recordPath = [string]$resolvedRecordPath
            }
        }

        # Timestamp ordering check against the REAL harness journal schema emitted by
        # Write-Journal (modules/factory-core/engine/harness.ps1): {at, cmd, task, detail}.
        # Merge/complete stamps preceding the admission ACCEPT record are premature.
        if ($recordVerdict -eq 'ACCEPT' -and $recordObj) {
            $genAtRaw = [string](Get-MergeProofProperty -Object $recordObj -Name 'generatedAt')
            $genAt = $null
            if ($genAtRaw) {
                try { $genAt = [DateTime]::Parse($genAtRaw, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) } catch { $genAt = $null }
            }
            if ($genAt) {
                $jPath = $JournalPath
                if (-not $jPath) { $jPath = Join-Path $harnessDir 'journal.jsonl' }
                if (Test-Path -LiteralPath $jPath) {
                    $journalLines = @(Get-Content -LiteralPath $jPath -ErrorAction Stop)
                    foreach ($jl in $journalLines) {
                        $t = ([string]$jl).Trim()
                        if (-not $t) { continue }
                        try { $je = $t | ConvertFrom-Json } catch { continue }
                        if ($null -eq $je) { continue }
                        $jCmd = [string](Get-MergeProofProperty -Object $je -Name 'cmd')
                        $jTask = [string](Get-MergeProofProperty -Object $je -Name 'task')
                        $jDetail = [string](Get-MergeProofProperty -Object $je -Name 'detail')
                        if ($jTask -ne $Id) { continue }

                        # cmd='merge'/'complete' (Set-TaskStatus) or cmd='event' with a
                        # standalone type=merge detail (NOT type=merge-admission).
                        $isMergeEvent = $false
                        if ($jCmd -in @('merge', 'merged', 'pr-merge', 'complete')) {
                            $isMergeEvent = $true
                        } elseif ($jCmd -eq 'event' -and $jDetail -match '(?i)\btype=merge(?![\w-])') {
                            $isMergeEvent = $true
                        }
                        if (-not $isMergeEvent) { continue }

                        $jAtRaw = [string](Get-MergeProofProperty -Object $je -Name 'at')
                        $jAt = $null
                        if ($jAtRaw) {
                            try { $jAt = [DateTime]::Parse($jAtRaw, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal) } catch { $jAt = $null }
                        }
                        $jSha = Get-MergeProofDetailSha -Detail $jDetail
                        if ($null -eq $jAt) {
                            # Fail closed: a merge/complete stamp without a valid
                            # timestamp cannot be proven to follow the ACCEPT record.
                            $ok = $false
                            $reasons += "merge-event-missing-timestamp:$jCmd"
                            $evidence += "premature_merge_event=unparseable-at|$jCmd|sha=$jSha"
                            continue
                        }
                        if ($jAt -lt $genAt) {
                            $ok = $false
                            $reasons += "merge-event-precedes-accept:$jAtRaw"
                            $evidence += "premature_merge_event=$jAtRaw|cmd=$jCmd|sha=$jSha"
                        } else {
                            $evidence += "merge_event_after_accept=$jAtRaw|cmd=$jCmd|sha=$jSha"
                        }
                    }
                } else {
                    $evidence += 'journal_missing=skip_timestamp_check'
                }
            } else {
                $evidence += 'record_generatedAt_missing=skip_timestamp_check'
            }
        }
    }

    if ($mode.Count -eq 0) {
        $ok = $false
        $reasons += 'no-input: provide -Project/-Id or -AdmissionOutput/-AdmissionOutputPath'
    }

    # Consolidate verdict
    $finalVerdict = $verdict
    if (-not $finalVerdict) { $finalVerdict = $recordVerdict }
    if (-not $finalVerdict) { $finalVerdict = 'UNKNOWN' }

    $result = [pscustomobject]@{
        ok         = [bool]$ok
        verdict    = [string]$finalVerdict
        reasons    = @($reasons)
        recordPath = [string]$recordPath
        mode       = @($mode)
        evidence   = @($evidence)
    }

    $status = if ($ok) { 'PASS' } else { 'FAIL' }
    $reasonText = if ($reasons.Count -gt 0) { ($reasons -join ';') } else { 'ok' }
    $line = "ADMISSION_PROOF $status verdict=$finalVerdict reason=$reasonText record=$recordPath"
    Write-Output $line

    if (-not $ok -and -not $NoThrow) {
        throw "merge-proof: admission proof FAIL - $reasonText. $line"
    }
    return $result
}
