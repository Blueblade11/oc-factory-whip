#Requires -Version 5.1
<#
.SYNOPSIS
    Keeps OscarOcHarness granted collaborator access to new repositories owned by
    Blueblade11 (the human operator's account).

.DESCRIPTION
    GitHub has NO native mechanism that auto-grants a collaborator to a user's newly
    created repositories (orgs/teams are the native path, but repos here are
    user-owned and ownership transfer is prohibited). This script closes the gap by
    polling:

      1. (as the OWNER account)  list the owner's repos, diff against a local
         baseline of already-granted repos.
      2. (as the OWNER account)  for each NEW repo where the invitee is not yet a
         collaborator: PUT /repos/{owner}/{repo}/collaborators/{invitee}.
      3. (as the INVITEE account) accept any pending invitation for that repo
         (PATCH /user/repository_invitations/{id}), then verify
         GET /repos/{owner}/{repo} reports permissions.push == true.
      4. Only repos verified as granted are added to the baseline.

    Idempotent: re-inviting an existing pending invitation is a no-op (204); repos
    already collaborators are skipped. EXISTING repos are never touched unless
    -All is passed explicitly. No ownership is ever transferred.

    Account handling: the script temporarily switches the active gh account
    (gh auth switch) and restores the originally active account in a finally block.
    Both accounts must be logged in on this machine (gh auth status).

    Known limitation: if the invitee's token is a FINE-GRAINED PAT it may not be
    able to see/accept repository invitations (accept = PATCH
    /user/repository_invitations/{id} requires user-level invitation support).
    The script then reports the repo as "invited, accept manually via the web UI"
    and does NOT baseline it (so it is retried on the next run). A classic PAT with
    `repo` scope for the invitee supports the full automatic flow.

.PARAMETER Owner
    Repo owner account (default Blueblade11). Must be logged in to gh.

.PARAMETER Invitee
    Account to grant (default OscarOcHarness). Must be logged in to gh.

.PARAMETER Permission
    Collaboration permission: pull, triage, push, maintain, admin (default push).

.PARAMETER Baseline
    Baseline JSON file (default: repo-access-baseline.json beside this script).

.PARAMETER All
    Also process repos already in the baseline (explicit authorisation to touch
    existing repos). Default: only repos missing from the baseline.

.PARAMETER SeedBaseline
    Record the owner's current repos into the baseline as "existing" and grant
    nothing (initialisation path).

.PARAMETER DryRun
    Print the planned actions without switching accounts or writing anything.

.EXAMPLE
    pwsh tools/grant-new-repo-access.ps1 -SeedBaseline   # initialise once
    pwsh tools/grant-new-repo-access.ps1                 # scheduled runs

.NOTES
    Compatibility: Windows PowerShell 5.1 and PowerShell 7. Exit 0 = success
    (including "nothing new"), 1 = failure. See docs/workflow/github-identity.md.
#>
[CmdletBinding()]
param(
    [string]$Owner = 'Blueblade11',
    [string]$Invitee = 'OscarOcHarness',
    [string]$Permission = 'push',
    [string]$Baseline,
    [switch]$All,
    [switch]$SeedBaseline,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
if (-not $Baseline) { $Baseline = Join-Path $PSScriptRoot 'repo-access-baseline.json' }

function Current-GhLogin {
    $out = & gh api user --jq '.login' 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return ($out | Select-Object -First 1)
}

function Ensure-GhAccount {
    param([string]$Account)
    $cur = Current-GhLogin
    if ($cur -eq $Account) { return }
    & gh auth switch --user $Account *>$null
    $now = Current-GhLogin
    if ($now -ne $Account) {
        throw "Cannot switch gh account to '$Account' (logged in? run: gh auth login --user $Account). Active account is '$cur'."
    }
}

function Get-OwnerRepos {
    param([string]$OwnerName)
    $lines = & gh api "users/$OwnerName/repos?per_page=100&sort=created&direction=desc" --paginate --jq '.[].full_name' 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Cannot list repos of '$OwnerName' (gh api failed; logged in as this account?)" }
    return @($lines | Where-Object { $_ })
}

function Test-InviteeHasPush {
    param([string]$FullName)
    $perm = & gh api "repos/$FullName" --jq '.permissions.push' 2>$null
    return ($LASTEXITCODE -eq 0) -and ("$perm" -eq 'True')
}

# --- load baseline ----------------------------------------------------------------
$baselineRepos = @()
if (Test-Path -LiteralPath $Baseline) {
    try {
        $bj = Get-Content -LiteralPath $Baseline -Raw -Encoding UTF8 | ConvertFrom-Json
        $baselineRepos = @($bj.repos) | Where-Object { $_ }
    }
    catch { Write-Warning "Baseline unreadable ($Baseline): $($_.Exception.Message) — treating as empty." }
}

if ($SeedBaseline) {
    $act0 = Current-GhLogin
    Ensure-GhAccount $Owner
    try {
        $repos = Get-OwnerRepos -OwnerName $Owner
        $obj = [ordered]@{ owner = $Owner; invitee = $Invitee; seededAt = (Get-Date).ToUniversalTime().ToString('o'); repos = @($repos) }
        $obj | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Baseline -Encoding UTF8
        Write-Host "[grant] baseline seeded: $($repos.Count) repo(s) recorded as existing; nothing granted."
    }
    finally {
        if ((Current-GhLogin) -ne $act0) { & gh auth switch --user $act0 *>$null }
    }
    exit 0
}

$activeBefore = Current-GhLogin
if (-not $activeBefore) { throw 'No active gh account (gh auth status). Log in first.' }
if ($DryRun) {
    # No account switching in DryRun: list via the active account (owner's public
    # repos are visible; private ones are not — DryRun may under-report).
    $repos = @(Get-OwnerRepos -OwnerName $Owner)
    $targets = if ($All) { $repos } else { @($repos | Where-Object { $baselineRepos -notcontains $_ }) }
    Write-Host "[grant] DRY RUN (active account: $activeBefore). New/target repos: $($targets.Count)"
    foreach ($r in $targets) { Write-Host "  would ensure $Invitee has $Permission on $r" }
    exit 0
}

$exitCode = 0
$granted = New-Object System.Collections.ArrayList
try {
    Ensure-GhAccount $Owner
    $repos = Get-OwnerRepos -OwnerName $Owner
    $targets = if ($All) { $repos } else { @($repos | Where-Object { $baselineRepos -notcontains $_ }) }
    if (-not $targets.Count) {
        Write-Host "[grant] nothing new ($($repos.Count) repo(s) all baselined)."
        exit 0
    }
    Write-Host "[grant] processing $($targets.Count) repo(s) as $Owner ..."

    # Phase 1 (as owner): invite where missing; never re-send a pending invitation.
    foreach ($repo in $targets) {
        $isCollab = $false
        & gh api "repos/$repo/collaborators/$Invitee" *>$null
        if ($LASTEXITCODE -eq 0) { $isCollab = $true }
        if ($isCollab) { Write-Host "  $repo : already a collaborator — skip invite"; continue }
        $pending = 0
        $pendingOut = & gh api "repos/$repo/invitations" --jq ".[] | select(.user.login == \"$Invitee\") | .id" 2>$null
        if ($LASTEXITCODE -eq 0 -and $pendingOut) { $pending = @($pendingOut).Count }
        if ($pending -gt 0) { Write-Host "  $repo : invitation already pending — not re-sent (phase 2 accepts)"; continue }
        & gh api -X PUT "repos/$repo/collaborators/$Invitee" -f "permission=$Permission" *>$null
        if ($LASTEXITCODE -eq 0) { Write-Host "  $repo : invitation sent ($Permission)" }
        else { Write-Warning "  $repo : invite failed (exit $LASTEXITCODE)"; $exitCode = 1 }
    }

    # Phase 2 (as invitee): accept invitations + verify.
    Ensure-GhAccount $Invitee
    foreach ($repo in $targets) {
        $invId = & gh api user/repository_invitations --jq ".[] | select(.repository.full_name == \"$repo\") | .id" 2>$null
        if ($LASTEXITCODE -eq 0 -and $invId) {
            foreach ($id in @($invId)) {
                & gh api -X PATCH "user/repository_invitations/$id" *>$null
                if ($LASTEXITCODE -ne 0) { Write-Warning "  $repo : accepting invitation $id failed (fine-grained token limitation?) — accept manually via web UI" ; $exitCode = 1 }
            }
        }
        if (Test-InviteeHasPush -FullName $repo) {
            Write-Host "  $repo : VERIFIED ($Invitee has push)"
            [void]$granted.Add($repo)
        }
        else {
            Write-Warning "  $repo : NOT granted yet (invitation pending or token cannot accept) — not baselined; retried next run"
            $exitCode = 1
        }
    }
}
finally {
    # Restore the originally active account (best effort).
    if ((Current-GhLogin) -ne $activeBefore) { & gh auth switch --user $activeBefore *>$null }
}

# --- update baseline (only verified-granted repos) ----------------------------------
if ($granted.Count -gt 0) {
    $merged = @($baselineRepos) + @($granted) | Sort-Object -Unique
    $obj = [ordered]@{ owner = $Owner; invitee = $Invitee; updatedAt = (Get-Date).ToUniversalTime().ToString('o'); repos = @($merged) }
    $obj | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $Baseline -Encoding UTF8
    Write-Host "[grant] baseline updated: $($merged.Count) repo(s) total."
}
Write-Host "[grant] done (exit $exitCode)."
exit $exitCode