#Requires -Version 7.0
<#
.SYNOPSIS
    Hermetic tests for publish-leak-guard.ps1 and .githooks/pre-push (T985, #952).

.DESCRIPTION
    Exercises visibility resolution, fail-closed refusal on public/unknown
    remotes, human-auth grant acceptance/consumption, journalled override,
    local-only path blacklist, secret-pattern diff scan and hook exit codes
    against TEMPORARY git repos and state dirs only. No network calls, no real
    pushes, no live ~/.config state reads or writes.

    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
if (-not (Test-Path -LiteralPath (Join-Path $repoRoot '.githooks\pre-push'))) {
    $repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
}
$guard = Join-Path $PSScriptRoot 'publish-leak-guard.ps1'
$hook = Join-Path $repoRoot '.githooks\pre-push'
if (-not (Test-Path -LiteralPath $hook)) {
    # module-copy context: hook lives at repo root relative to this worktree
    $hook = Join-Path (Get-Location) '.githooks\pre-push'
}
$humanAuth = Join-Path $repoRoot 'modules\factory-skills\skills\human-auth\human-auth.ps1'
if (-not (Test-Path -LiteralPath $humanAuth)) {
    $humanAuth = Join-Path (Get-Location) 'modules\factory-skills\skills\human-auth\human-auth.ps1'
}
$bootstrap = Join-Path $PSScriptRoot 'bootstrap.ps1'

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$work = Join-Path $env:TEMP ('publish-leak-guard-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

function New-TempGitRepo {
    param([string]$Name, [string]$RemoteUrl = '')
    $dir = Join-Path $work $Name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $null = & git -C $dir init -q 2>&1
    if ($RemoteUrl) { $null = & git -C $dir remote add origin $RemoteUrl 2>&1 }
    return $dir
}

function Invoke-GuardJson {
    param(
        [hashtable]$Params,
        [switch]$SkipRemoteCheck
    )
    $call = @{ Json = $true }
    foreach ($k in $Params.Keys) { $call[$k] = $Params[$k] }
    if ($SkipRemoteCheck) { $call['SkipRemoteCheck'] = $true }
    $paramFile = Join-Path $work ('call-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
    [System.IO.File]::WriteAllText($paramFile, ($call | ConvertTo-Json -Depth 6 -Compress), $utf8NoBom)
    $codeText = ("`$p = Get-Content -LiteralPath '{0}' -Raw | ConvertFrom-Json; `$c = @{{}}; foreach (`$x in `$p.PSObject.Properties) {{ `$c[`$x.Name] = `$x.Value }}; & '{1}' @c; exit `$LASTEXITCODE" -f $paramFile, $guard)
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($codeText))
    $out = & pwsh -NoProfile -EncodedCommand $encoded 2>&1
    $code = $LASTEXITCODE
    $text = ($out | Out-String).Trim()
    $parsed = $null
    try { $parsed = $text | ConvertFrom-Json -ErrorAction Stop } catch { }
    return [pscustomobject]@{ ExitCode = $code; Json = $parsed; Text = $text }
}

$haWrapper = Join-Path $work 'ha-wrap.ps1'
$wrapperBody = @"
param([string]`$Verb, [string]`$ParamJson = '{}')
`$call = @{ Verb = `$Verb }
`$parsed = `$ParamJson | ConvertFrom-Json
foreach (`$p in `$parsed.PSObject.Properties) { `$call[`$p.Name] = `$p.Value }
& '$humanAuth' @call
exit `$LASTEXITCODE
"@
[System.IO.File]::WriteAllText($haWrapper, $wrapperBody, $utf8NoBom)

function New-ApprovedGrant {
    param([string]$StateDir, [string]$TargetSlug)
    $newParams = @{ StateDir = $StateDir; Operation = 'github.push'; Target = $TargetSlug; Scope = @('push', 'public-remote'); Consequences = 'Test public push' }
    $newJson = $newParams | ConvertTo-Json -Depth 6 -Compress
    $newOut = & pwsh -NoProfile -File $haWrapper -Verb new -ParamJson $newJson 2>&1
    $combined = $newOut -join "`n"
    $id = if ($combined -match '(ha-\d{14}-[0-9a-f]{8})') { $Matches[1] } else { '' }
    if (-not $id) { throw "could not create auth grant: $($newOut -join ' | ')" }
    $decideParams = @{ StateDir = $StateDir; Id = $id; Decision = 'approved'; By = 'Blueblade11'; Response = 'Approved: test public push' }
    $null = & pwsh -NoProfile -File $haWrapper -Verb decide -ParamJson ($decideParams | ConvertTo-Json -Depth 6 -Compress) 2>&1
    if ($LASTEXITCODE -ne 0) { throw "could not approve grant $id" }
    return $id
}

Write-Host '=== visibility detection ==='
$r = New-TempGitRepo 'public-heuristic' 'https://github.com/example/public-repo.git'
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; StateDir = (Join-Path $work 'state1'); JournalPath = (Join-Path $work 'j1.jsonl') }
Assert 'GitHub URL heuristic -> public' ($res.ExitCode -eq 1 -and $res.Json.visibility -eq 'public' -and $res.Json.reason -match 'PublicRemoteWithoutGrant') "$($res.Text)"

$r = New-TempGitRepo 'ssh-heuristic' ('git' + '@github.com:example/public-repo.git')
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; StateDir = (Join-Path $work 'state1'); JournalPath = (Join-Path $work 'j1.jsonl') }
Assert 'SCP-like SSH URL parses target and -> public' ($res.ExitCode -eq 1 -and $res.Json.target -eq 'example/public-repo' -and $res.Json.visibility -eq 'public') "$($res.Text)"

$r = New-TempGitRepo 'custom-host' 'https://git.internal.example/team/secret-repo.git'
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; StateDir = (Join-Path $work 'state1'); JournalPath = (Join-Path $work 'j1.jsonl') }
Assert 'Unknown custom host -> unknown (fail-closed)' ($res.ExitCode -eq 1 -and $res.Json.visibility -eq 'unknown') "$($res.Text)"

$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PRIVATE","isPrivate":true}'; StateDir = (Join-Path $work 'state1'); JournalPath = (Join-Path $work 'j1.jsonl') }
Assert 'gh JSON private -> allow' ($res.ExitCode -eq 0 -and $res.Json.visibility -eq 'private') "$($res.Text)"

$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = 'not-json'; StateDir = (Join-Path $work 'state1'); JournalPath = (Join-Path $work 'j1.jsonl') }
Assert 'Invalid gh JSON -> unknown fail-closed' ($res.ExitCode -eq 1 -and $res.Json.visibility -eq 'unknown') "$($res.Text)"

Write-Host '=== grant / override / blacklist ==='
$r = New-TempGitRepo 'grant-test' 'https://github.com/example/public-repo.git'
$state = Join-Path $work 'auth-state'
$journal = Join-Path $work 'override.jsonl'
$slug = 'example/public-repo'
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; StateDir = $state; JournalPath = $journal }
Assert 'Public without grant -> refused' ($res.ExitCode -eq 1 -and $res.Json.reason -match 'PublicRemoteWithoutGrant') "$($res.Text)"

$id = New-ApprovedGrant -StateDir $state -TargetSlug $slug
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; AuthId = $id; HumanAuthScript = $humanAuth; StateDir = $state; JournalPath = $journal }
Assert 'Public with valid grant -> allow (check only)' ($res.ExitCode -eq 0 -and $res.Json.reason -match 'HumanAuthcheck OK') "$($res.Text)"

$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; AuthId = $id; HumanAuthScript = $humanAuth; StateDir = $state; JournalPath = $journal; ConsumeAuth = $true }
Assert 'Public with -ConsumeAuth -> allow and consume' ($res.ExitCode -eq 0 -and $res.Json.reason -match 'HumanAuthconsume OK') "$($res.Text)"
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; AuthId = $id; HumanAuthScript = $humanAuth; StateDir = $state; JournalPath = $journal }
Assert 'Consumed grant cannot be reused' ($res.ExitCode -eq 1) "$($res.Text)"

$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; AllowPublicPush = $true; Reason = 'short'; StateDir = $state; JournalPath = $journal }
Assert 'Override with short reason -> refused' ($res.ExitCode -eq 1 -and $res.Json.reason -match 'OverrideReasonMissingOrTooShort') "$($res.Text)"

$beforeLines = if (Test-Path -LiteralPath $journal) { @(Get-Content -LiteralPath $journal).Count } else { 0 }
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; AllowPublicPush = $true; Reason = 'Owner-approved audit export'; StateDir = $state; JournalPath = $journal }
$afterLines = if (Test-Path -LiteralPath $journal) { @(Get-Content -LiteralPath $journal).Count } else { 0 }
Assert 'Override with reason -> allow and journal' ($res.ExitCode -eq 0 -and $afterLines -eq $beforeLines + 1) "$($res.Text)"

$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; StateDir = $state; JournalPath = (Join-Path $work 'no-such-dir\journal.jsonl') }
Assert 'Unknown visibility + AllowPublicPush still refused' ($res.ExitCode -eq 1) "$($res.Text)"
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; Visibility = 'unknown'; AllowPublicPush = $true; Reason = 'Owner-approved audit export'; StateDir = $state; JournalPath = $journal }
Assert 'Explicit unknown visibility cannot be overridden' ($res.ExitCode -eq 1 -and $res.Json.reason -match 'VisibilityUnknown') "$($res.Text)"

$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PRIVATE","isPrivate":true}'; Changes = @('config/api-key.txt'); StateDir = $state; JournalPath = $journal }
Assert 'Private remote passes even with local-only path' ($res.ExitCode -eq 0) "$($res.Text)"

$id2 = New-ApprovedGrant -StateDir $state -TargetSlug $slug
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; AuthId = $id2; HumanAuthScript = $humanAuth; StateDir = $state; JournalPath = $journal; Changes = @('tools/safe.ps1', 'config/api-key.txt') }
Assert 'Public + valid grant + blacklisted path -> refused' ($res.ExitCode -eq 1 -and $res.Json.reason -match 'LocalOnlyPathsBlocked') "$($res.Text)"
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; AuthId = $id2; HumanAuthScript = $humanAuth; StateDir = $state; JournalPath = $journal; Changes = @('tools/safe.ps1', 'config/api-key.txt'); AllowPath = @('config/api-key.txt') }
Assert 'AllowPath exempts blacklisted path' ($res.ExitCode -eq 0) "$($res.Text)"

$diff = Join-Path $work 'sample.diff'
$fakeTok = ('gh' + 'p_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789')
$diffLine = '+' + '$' + 'tok' + 'en = ''' + $fakeTok + ''''
[System.IO.File]::WriteAllText($diff, ("diff --git a/tools/x.ps1 b/tools/x.ps1`n+++ b/tools/x.ps1`n" + $diffLine + "`n"), $utf8NoBom)
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; AuthId = $id2; HumanAuthScript = $humanAuth; StateDir = $state; JournalPath = $journal; DiffFile = $diff }
Assert 'Secret pattern in diff -> refused' ($res.ExitCode -eq 1 -and $res.Json.reason -match 'SecretPatternDetected') "$($res.Text)"

$changesFile = Join-Path $work 'changes.txt'
[System.IO.File]::WriteAllLines($changesFile, [string[]]@('tools/safe.ps1', 'config/api-key.txt'), $utf8NoBom)
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; AuthId = $id2; HumanAuthScript = $humanAuth; StateDir = $state; JournalPath = $journal; ChangesFile = $changesFile }
Assert 'CI -ChangesFile mode enforces blacklist' ($res.ExitCode -eq 1 -and $res.Json.reason -match 'LocalOnlyPathsBlocked') "$($res.Text)"

Write-Host '=== owner carve-out (Blueblade11) ==='
$r = New-TempGitRepo 'bb-carveout' 'https://github.com/Blueblade11/oc-factory-whip.git'
$res = Invoke-GuardJson -Params @{ RepoRoot = $r; StateDir = (Join-Path $work 'state-bb'); JournalPath = (Join-Path $work 'j-bb.jsonl') }
Assert 'Blueblade11-owned public repo allowed without grant (carve-out)' ($res.ExitCode -eq 0 -and $res.Json.visibility -eq 'public' -and $res.Json.reason -match 'Blueblade11OwnerCarveout') "$($res.Text)"

Write-Host '=== fail-closed path scan ==='
# Create a temp git repo with a pushed branch whose base ref is missing so
# `git diff` fails; guard must refuse instead of skipping the scan.
$fcRepo = New-TempGitRepo 'fail-closed-diff' 'https://github.com/example/public-repo.git'
$gitEmail = ('t' + '@' + 't.invalid')
$null = & git -C $fcRepo -c user.email=$gitEmail -c user.name=t commit --allow-empty -m init 2>&1
$null = & git -C $fcRepo branch -M feature 2>&1
$stdinFc = "refs/heads/feature 1111111111111111111111111111111111111111 refs/heads/feature 0000000000000000000000000000000000000000`n"
$res = Invoke-GuardJson -Params @{ RepoRoot = $fcRepo; VisibilityJson = '{"visibility":"PUBLIC","isPrivate":false}'; StateDir = (Join-Path $work 'state-fc'); JournalPath = (Join-Path $work 'j-fc.jsonl'); Refs = @($stdinFc.Trim()); AllowPublicPush = $true; Reason = 'Owner-approved fail-closed path scan test' }
Assert 'Guard refuses when pushed-path diff fails (fail-closed)' ($res.ExitCode -eq 1 -and $res.Json.reason -match 'GitDiffFailed') "$($res.Text)"
# Function-level check
$directFail = $false
try {
    $null = & $guard 2>&1
} catch { $directFail = $true }
# Call Get-GuardPushedPaths via dot-source in a child to verify it throws.
$codeText = ". '$guard'; try { Get-GuardPushedPaths -Root '$fcRepo' -PushRefs @('$($stdinFc.Trim())'); exit 0 } catch { Write-Output `$_.Exception.Message; exit 9 }"
$encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($codeText))
$out = & pwsh -NoProfile -EncodedCommand $encoded 2>&1
$txt = ($out | Out-String).Trim()
Assert 'Get-GuardPushedPaths throws on failed git diff' ($txt -match 'GitDiffFailed') "$txt"
# (a) New-branch initial push (remote sha zeros): evaluated on branch delta, not GitDiffFailed.
$nbRepo = New-TempGitRepo 'new-branch-repo' 'https://github.com/example/public-repo.git'
$null = & git -C $nbRepo -c user.email=test.invalid -c user.name=t commit --allow-empty -m base 2>&1
$null = & git -C $nbRepo branch -M main 2>&1
$null = & git -C $nbRepo update-ref refs/remotes/origin/main HEAD 2>&1
$null = & git -C $nbRepo checkout -b feature/new-branch 2>&1
[System.IO.File]::WriteAllText((Join-Path $nbRepo 'notes.txt'), 'safe', $utf8NoBom)
$null = & git -C $nbRepo add -- notes.txt 2>&1
$null = & git -C $nbRepo -c user.email=test.invalid -c user.name=t commit -m 'add notes' 2>&1
$nbSha = (& git -C $nbRepo rev-parse HEAD).Trim()
$zeroSha = '0000000000000000000000000000000000000000'
$nbStdin = "refs/heads/feature/new-branch $nbSha refs/heads/feature/new-branch $zeroSha"
$res = Invoke-GuardJson -SkipRemoteCheck -Params @{ RepoRoot = $nbRepo; Refs = @($nbStdin) }
Assert 'New-branch zero-remote push is scanned (no GitDiffFailed)' ($res.ExitCode -eq 0 -and $res.Json.reason -notmatch 'GitDiffFailed') "$($res.Text)"
# delta must be evaluated: blocked path in new branch commit is refused (not GitDiffFailed)
$nbRepo2 = New-TempGitRepo 'new-branch-blocked' 'https://github.com/example/public-repo.git'
$null = & git -C $nbRepo2 -c user.email=test.invalid -c user.name=t commit --allow-empty -m base 2>&1
$null = & git -C $nbRepo2 branch -M main 2>&1
$null = & git -C $nbRepo2 update-ref refs/remotes/origin/main HEAD 2>&1
$null = & git -C $nbRepo2 checkout -b feature/leak 2>&1
[System.IO.File]::WriteAllText((Join-Path $nbRepo2 '.env'), 'x', $utf8NoBom)
$null = & git -C $nbRepo2 add -- .env 2>&1
$null = & git -C $nbRepo2 -c user.email=test.invalid -c user.name=t commit -m 'add env' 2>&1
$nbSha2 = (& git -C $nbRepo2 rev-parse HEAD).Trim()
$nbStdin2 = "refs/heads/feature/leak $nbSha2 refs/heads/feature/leak $zeroSha"
$res = Invoke-GuardJson -SkipRemoteCheck -Params @{ RepoRoot = $nbRepo2; Refs = @($nbStdin2) }
Assert 'New-branch zero-remote push evaluates delta (blocked path refused)' ($res.ExitCode -eq 1 -and $res.Json.reason -match 'LocalOnlyPathsBlocked' -and $res.Json.reason -notmatch 'GitDiffFailed') "$($res.Text)"

# (b) Existing-branch push uses remoteSha..localSha.
$exRepo = New-TempGitRepo 'existing-branch-repo' 'https://github.com/example/public-repo.git'
$null = & git -C $exRepo -c user.email=test.invalid -c user.name=t commit --allow-empty -m base 2>&1
$null = & git -C $exRepo branch -M main 2>&1
[System.IO.File]::WriteAllText((Join-Path $exRepo 'safe.txt'), 'ok', $utf8NoBom)
$null = & git -C $exRepo add -- safe.txt 2>&1
$null = & git -C $exRepo -c user.email=test.invalid -c user.name=t commit -m c1 2>&1
$remoteSha = (& git -C $exRepo rev-parse HEAD).Trim()
[System.IO.File]::WriteAllText((Join-Path $exRepo '.env.local'), 'x', $utf8NoBom)
$null = & git -C $exRepo add -- .env.local 2>&1
$null = & git -C $exRepo -c user.email=test.invalid -c user.name=t commit -m c2 2>&1
$localSha = (& git -C $exRepo rev-parse HEAD).Trim()
$exStdin = "refs/heads/feature/existing $localSha refs/heads/feature/existing $remoteSha"
$res = Invoke-GuardJson -SkipRemoteCheck -Params @{ RepoRoot = $exRepo; Refs = @($exStdin) }
Assert 'Existing-branch push uses remoteSha..localSha (delta blocked path refused)' ($res.ExitCode -eq 1 -and $res.Json.reason -match 'LocalOnlyPathsBlocked' -and $res.Json.reason -notmatch 'GitDiffFailed') "$($res.Text)"

# (c) Genuinely failing git diff still fails closed (bogus SHAs).
$badStdin = "refs/heads/feature/bad deadbeefdeadbeefdeadbeefdeadbeefdeadbeef refs/heads/feature/bad 1111111111111111111111111111111111111111"
$res = Invoke-GuardJson -SkipRemoteCheck -Params @{ RepoRoot = $exRepo; Refs = @($badStdin) }
Assert 'Bogus SHA range still fails closed (GitDiffFailed)' ($res.ExitCode -eq 1 -and $res.Json.reason -match 'GitDiffFailed') "$($res.Text)"

Write-Host '=== hook exit-code contract ==='
$gitExe = (Get-Command git -ErrorAction Stop).Source
$shCandidates = @(
    (Join-Path (Split-Path -Parent $gitExe) '..\bin\sh.exe'),
    'C:\Program Files\Git\bin\sh.exe',
    'C:\Program Files\Git\usr\bin\sh.exe',
    '/bin/sh'
)
$shExe = ''
foreach ($c in $shCandidates) { if (Test-Path -LiteralPath $c) { $shExe = $c; break } }
Assert 'POSIX sh available for hook test' (-not [string]::IsNullOrWhiteSpace($shExe))

$hookRepo = New-TempGitRepo 'hook-repo' 'https://github.com/example/public-repo.git'
New-Item -ItemType Directory -Force -Path (Join-Path $hookRepo '.githooks'), (Join-Path $hookRepo 'tools'), (Join-Path $hookRepo 'modules\factory-tools\tools') | Out-Null
Copy-Item -LiteralPath $hook -Destination (Join-Path $hookRepo '.githooks\pre-push') -Force
Copy-Item -LiteralPath (Join-Path $repoRoot 'tools/publish-leak-guard.ps1') -Destination (Join-Path $hookRepo 'tools\publish-leak-guard.ps1') -Force
Copy-Item -LiteralPath $guard -Destination (Join-Path $hookRepo 'modules\factory-tools\tools\publish-leak-guard.ps1') -Force
$scanner = Join-Path $repoRoot 'tools\push-pii-scrub-scan.ps1'
if (Test-Path -LiteralPath $scanner) { Copy-Item -LiteralPath $scanner -Destination (Join-Path $hookRepo 'tools\push-pii-scrub-scan.ps1') -Force }
$scannerMod = Join-Path $repoRoot 'modules\factory-tools\tools\push-pii-scrub-scan.ps1'
if (Test-Path -LiteralPath $scannerMod) { New-Item -ItemType Directory -Force -Path (Join-Path $hookRepo 'modules\factory-tools\tools') | Out-Null; Copy-Item -LiteralPath $scannerMod -Destination (Join-Path $hookRepo 'modules\factory-tools\tools\push-pii-scrub-scan.ps1') -Force }
$null = & git -C $hookRepo config core.hooksPath .githooks 2>&1
$stdin = "refs/heads/main 0000000000000000000000000000000000000000 refs/heads/main 1111111111111111111111111111111111111111`n"
Push-Location -LiteralPath $hookRepo
try { $hookOut = $stdin | & $shExe '.githooks/pre-push' 2>&1 }
finally { Pop-Location }
$hookCode = $LASTEXITCODE
Assert 'Hook blocks public remote without grant (exit 1)' ($hookCode -eq 1) "$($hookOut -join ' | ')"

$null = & git -C $hookRepo remote set-url origin (Join-Path $work 'local-bare.git') 2>&1
Push-Location -LiteralPath $hookRepo
try { $hookOut = $stdin | & $shExe '.githooks/pre-push' 2>&1 }
finally { Pop-Location }
$hookCode = $LASTEXITCODE
Assert 'Hook allows private local remote (exit 0)' ($hookCode -eq 0) "$($hookOut -join ' | ')"

# Grant-approved push passes via hook wiring.
$hookGrantRepo = New-TempGitRepo 'hook-grant-repo' 'https://github.com/example/public-repo.git'
$gitEmail = ('t' + '@' + 't.invalid')
$null = & git -C $hookGrantRepo -c user.email=$gitEmail -c user.name=t commit --allow-empty -m init 2>&1
$null = & git -C $hookGrantRepo branch -M main 2>&1
$headSha = (& git -C $hookGrantRepo rev-parse HEAD).Trim()
[System.IO.File]::WriteAllText((Join-Path $hookGrantRepo '.git\FETCH_HEAD'), "$headSha`tbranch 'main' of origin`n")
New-Item -ItemType Directory -Force -Path (Join-Path $hookGrantRepo '.githooks'), (Join-Path $hookGrantRepo 'tools'), (Join-Path $hookGrantRepo 'modules\factory-tools\tools') | Out-Null
Copy-Item -LiteralPath $hook -Destination (Join-Path $hookGrantRepo '.githooks\pre-push') -Force
Copy-Item -LiteralPath (Join-Path $repoRoot 'tools\publish-leak-guard.ps1') -Destination (Join-Path $hookGrantRepo 'tools\publish-leak-guard.ps1') -Force
Copy-Item -LiteralPath $guard -Destination (Join-Path $hookGrantRepo 'modules\factory-tools\tools\publish-leak-guard.ps1') -Force
$scanner = Join-Path $repoRoot 'tools\push-pii-scrub-scan.ps1'
if (Test-Path -LiteralPath $scanner) { Copy-Item -LiteralPath $scanner -Destination (Join-Path $hookGrantRepo 'tools\push-pii-scrub-scan.ps1') -Force }
$scannerMod = Join-Path $repoRoot 'modules\factory-tools\tools\push-pii-scrub-scan.ps1'
if (Test-Path -LiteralPath $scannerMod) { New-Item -ItemType Directory -Force -Path (Join-Path $hookGrantRepo 'modules\factory-tools\tools') | Out-Null; Copy-Item -LiteralPath $scannerMod -Destination (Join-Path $hookGrantRepo 'modules\factory-tools\tools\push-pii-scrub-scan.ps1') -Force }
New-Item -ItemType Directory -Force -Path (Join-Path $hookGrantRepo 'skills\human-auth'), (Join-Path $hookGrantRepo 'modules\factory-skills\skills\human-auth') | Out-Null
Copy-Item -LiteralPath $humanAuth -Destination (Join-Path $hookGrantRepo 'skills\human-auth\human-auth.ps1') -Force
Copy-Item -LiteralPath $humanAuth -Destination (Join-Path $hookGrantRepo 'modules\factory-skills\skills\human-auth\human-auth.ps1') -Force
$null = & git -C $hookGrantRepo config core.hooksPath .githooks 2>&1
$hookState = Join-Path $work 'hook-state'
$hookGrantId = New-ApprovedGrant -StateDir $hookState -TargetSlug 'example/public-repo'
$env:PUBLISH_LEAK_GUARD_AUTH_ID = $hookGrantId
$env:PUBLISH_LEAK_GUARD_STATE_DIR = $hookState
$env:PUBLISH_LEAK_GUARD_CONSUME_AUTH = '1'
Push-Location -LiteralPath $hookGrantRepo
try { $hookOut = $stdin | & $shExe '.githooks/pre-push' 2>&1 }
finally { Pop-Location }
$hookCode = $LASTEXITCODE
Remove-Item Env:\PUBLISH_LEAK_GUARD_AUTH_ID -ErrorAction SilentlyContinue
Remove-Item Env:\PUBLISH_LEAK_GUARD_STATE_DIR -ErrorAction SilentlyContinue
Remove-Item Env:\PUBLISH_LEAK_GUARD_CONSUME_AUTH -ErrorAction SilentlyContinue
Assert 'Hook allows public remote with valid grant (exit 0)' ($hookCode -eq 0) "$($hookOut -join ' | ')"

Remove-Item -LiteralPath (Join-Path $hookRepo 'tools\publish-leak-guard.ps1') -Force
Push-Location -LiteralPath $hookRepo
try { $hookOut = $stdin | & $shExe '.githooks/pre-push' 2>&1 }
finally { Pop-Location }
$hookCode = $LASTEXITCODE
Assert 'Hook fails closed when guard script missing (exit 1)' ($hookCode -eq 1) "$($hookOut -join ' | ')"

$bootstrapText = [System.IO.File]::ReadAllText($bootstrap)
if ($bootstrapText -notmatch 'core\.hooksPath') {
    $moduleBootstrap = Join-Path $repoRoot 'modules\factory-tools\tools\bootstrap.ps1'
    if (Test-Path -LiteralPath $moduleBootstrap) { $bootstrapText = [System.IO.File]::ReadAllText($moduleBootstrap) }
}
Assert 'Bootstrap wires core.hooksPath .githooks' ($bootstrapText -match 'core\.hooksPath' -and $bootstrapText -match '\.githooks')

Write-Host ''
Write-Host ("publish-leak-guard-tests: {0} passed, {1} failed" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0
