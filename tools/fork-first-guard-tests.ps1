#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for tools/fork-first-guard.ps1 (T1026 / #911; T1036 / #1006).

.DESCRIPTION
    Uses TEMP git fixtures with local remote URLs only (no network, no gh).
    Covers: Blueblade11 fork + parent ALLOW, non-Blueblade11 origin with
    upstream DENY, origin==upstream DENY (including alias/identity forms),
    missing/unparseable remotes DENY (fail-closed), no-upstream ALLOW,
    -PushRemote upstream DENY (exact, name, URL, GitHub host aliases, and
    percent-encoded host aliases), unparseable PushRemote DENY (fail-closed),
    unrelated third-party and Blueblade11 fork pushes ALLOW, and
    -ApprovedUpstreamReason override ALLOW-OVERRIDE (T1059 / #1030), and
    percent-encoded owner/repo path segments (T1065 / #1039).

    Run: pwsh tools/fork-first-guard-tests.ps1
    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'

$guard = Join-Path $PSScriptRoot 'fork-first-guard.ps1'
if (-not (Test-Path -LiteralPath $guard)) { throw "guard not found: $guard" }
$hostExe = (Get-Process -Id $PID).Path

$script:Pass = 0
$script:Fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:Pass++; Write-Output "  PASS  $Name" }
    else { $script:Fail++; Write-Output "  FAIL  $Name $Detail" }
}
function Invoke-Guard {
    param([string]$Repo, [string[]]$Extra = @())
    $argsList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $guard, '-Repo', $Repo) + $Extra
    $out = & $hostExe @argsList 2>&1 | Out-String
    return [pscustomobject]@{ Exit = $LASTEXITCODE; Out = $out }
}
function New-GitFixture {
    param([string]$Name)
    $p = Join-Path $script:Work $Name
    New-Item -ItemType Directory -Force -Path $p | Out-Null
    $null = & git init -q $p 2>&1
    return $p
}
function Add-Remote {
    param([string]$Repo, [string]$Name, [string]$Url)
    $null = & git -C $Repo remote add $Name $Url 2>&1
}

$script:Work = Join-Path $env:TEMP ('fork-first-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $script:Work | Out-Null
try {
    $good = New-GitFixture 'good-fork'
    Add-Remote $good 'origin' 'https://github.com/Blueblade11/pixel-mascots.git'
    Add-Remote $good 'upstream' 'https://github.com/DumiFlex/pixel-mascots.git'
    $r = Invoke-Guard $good
    Assert 'A1 Blueblade11 fork + parent ALLOW' ($r.Exit -eq 0 -and $r.Out -match '\[ALLOW\]') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'origin')
    Assert 'A2 push to origin ALLOW' ($r.Exit -eq 0 -and $r.Out -match '\[ALLOW\]') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'upstream')
    Assert 'A3 push to upstream DENY' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]') $r.Out

    # T1036 / #1006: -PushRemote URL-alias bypass must be closed by identity comparison.
    $upstreamAliases = @(
        @{ Name = 'A4 exact upstream URL DENY';             Url = 'https://github.com/DumiFlex/pixel-mascots.git' },
        @{ Name = 'A5 https no-.git alias DENY';            Url = 'https://github.com/DumiFlex/pixel-mascots' },
        @{ Name = 'A6 ssh scp alias DENY';                  Url = 'git@github.com:DumiFlex/pixel-mascots.git' },
        @{ Name = 'A7 ssh scp no-.git alias DENY';          Url = 'git@github.com:DumiFlex/pixel-mascots' },
        @{ Name = 'A8 ssh:// scheme + port alias DENY';     Url = 'ssh://git@github.com:22/DumiFlex/pixel-mascots.git' },
        @{ Name = 'A9 mixed-case alias DENY';               Url = 'https://GitHub.COM/dumiflex/Pixel-Mascots.GIT' },
        @{ Name = 'A10 trailing-slash alias DENY';          Url = 'https://github.com/DumiFlex/pixel-mascots/' },
        @{ Name = 'A11 https port alias DENY';              Url = 'https://github.com:443/DumiFlex/pixel-mascots.git' },
        @{ Name = 'A12 trailing-slash + .git alias DENY';   Url = 'https://github.com/DumiFlex/pixel-mascots.git/' },
        # T1043 / #1014: GitHub host aliases and suffix/separator variants.
        @{ Name = 'A15 www.github.com PushRemote DENY';     Url = 'https://www.github.com/DumiFlex/pixel-mascots.git' },
        @{ Name = 'A16 github.com. trailing dot DENY';      Url = 'https://github.com./DumiFlex/pixel-mascots.git' },
        @{ Name = 'A17 ssh.github.com:443 PushRemote DENY'; Url = 'ssh://git@ssh.github.com:443/DumiFlex/pixel-mascots.git' },
        @{ Name = 'A18 www.github.com + port DENY';         Url = 'https://www.github.com:443/DumiFlex/pixel-mascots.git' },
        @{ Name = 'A19 ssh.github.com scp alias DENY';      Url = 'git@ssh.github.com:DumiFlex/pixel-mascots.git' },
        @{ Name = 'A20 other *.github.com git host DENY';   Url = 'ssh://git@gist.github.com:22/DumiFlex/pixel-mascots.git' },
        @{ Name = 'A21 double-.git suffix DENY';            Url = 'https://github.com/DumiFlex/pixel-mascots.git.git' },
        @{ Name = 'A22 backslash path DENY';                Url = 'https://github.com\DumiFlex\pixel-mascots.git' },
        @{ Name = 'A23 scp backslash path DENY';            Url = 'git@github.com:DumiFlex\pixel-mascots.git' },
        @{ Name = 'A24 alias host + case + slash DENY';     Url = 'https://WWW.GitHub.COM./DumiFlex/Pixel-Mascots/' },
        # T1059 / #1030: percent-encoded host aliases must not fail open.
        @{ Name = 'A29 percent-encoded www.github.com DENY';      Url = 'https://%77%77%77.github.com/DumiFlex/pixel-mascots.git' },
        @{ Name = 'A30 percent-encoded %67ithub.com DENY';        Url = 'https://%67ithub.com/DumiFlex/pixel-mascots.git' },
        @{ Name = 'A31 mixed-case encoded host DENY';             Url = 'https://%57wW.%67ITHUB.com/DumiFlex/Pixel-Mascots.git' },
        @{ Name = 'A32 encoded dot + scp-style host DENY';        Url = 'git@%77%77%77%2e%67ithub.com:DumiFlex/pixel-mascots.git' }
    )
    foreach ($case in $upstreamAliases) {
        $r = Invoke-Guard $good @('-PushRemote', $case.Url)
        Assert $case.Name ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'upstream parent') $r.Out
    }
    $r = Invoke-Guard $good @('-PushRemote', 'https://github.com/OtherOrg/unrelated-repo.git')
    Assert 'A13 unrelated third-party push ALLOW' ($r.Exit -eq 0 -and $r.Out -match '\[ALLOW\]') $r.Out
    # T1059 / #1030: unparseable / double-encoded push targets fail closed.
    $r = Invoke-Guard $good @('-PushRemote', 'https://%2567ithub.com/DumiFlex/pixel-mascots.git')
    Assert 'A33 double-encoded PushRemote DENY (fail-closed)' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'not a parseable') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'not a url %zz')
    Assert 'A34 unparseable PushRemote DENY (fail-closed)' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'not a parseable') $r.Out
    # Legimate Blueblade11 fork pushes still ALLOW (including encoded host form).
    $r = Invoke-Guard $good @('-PushRemote', 'https://github.com/Blueblade11/pixel-mascots.git')
    Assert 'A35 fork URL push ALLOW' ($r.Exit -eq 0 -and $r.Out -match '\[ALLOW\]') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'https://%77%77%77.github.com/Blueblade11/pixel-mascots.git')
    Assert 'A36 percent-encoded fork host push ALLOW' ($r.Exit -eq 0 -and $r.Out -match '\[ALLOW\]') $r.Out

    # T1065 / #1039: percent-encoded owner/repo path segments must be decoded
    # before upstream identity comparison; malformed/double encoding fails closed.
    $r = Invoke-Guard $good @('-PushRemote', 'https://github.com/%44umiFlex/pixel-mascots.git')
    Assert 'A38 percent-encoded upstream owner push DENY' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'upstream parent') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'https://github.com/DumiFlex/pixel-%6Dascots.git')
    Assert 'A39 percent-encoded upstream repo push DENY' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'upstream parent') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'https://github.com/%44%75%6D%69%46%6C%65%78/pixel-mascots.git')
    Assert 'A40 fully percent-encoded upstream owner push DENY' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'upstream parent') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'https://github.com/DumiFlex/pixel-%6Dascots%2Egit')
    Assert 'A41 percent-encoded .git suffix upstream push DENY' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'upstream parent') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'https://github.com/%2544umiFlex/pixel-mascots.git')
    Assert 'A42 double-encoded upstream owner DENY (fail-closed)' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'not a parseable') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'https://github.com/DumiFlex/pixel-%256Dascots.git')
    Assert 'A43 double-encoded upstream repo DENY (fail-closed)' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'not a parseable') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'https://github.com/Dumi%zzFlex/pixel-mascots.git')
    Assert 'A44 malformed owner escape %zz DENY (fail-closed)' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'not a parseable') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'https://github.com/DumiFlex/pixel-mascots%')
    Assert 'A45 trailing % in repo DENY (fail-closed)' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'not a parseable') $r.Out
    $r = Invoke-Guard $good @('-PushRemote', 'https://github.com/%42lueblade11/pixel-%6Dascots.git')
    Assert 'A46 percent-encoded fork owner/repo push ALLOW' ($r.Exit -eq 0 -and $r.Out -match '\[ALLOW\]') $r.Out

    $encodedClassify = New-GitFixture 'encoded-path-classify'
    Add-Remote $encodedClassify 'origin' 'https://github.com/%42lueblade11/pixel-mascots.git'
    Add-Remote $encodedClassify 'upstream' 'https://github.com/%44umiFlex/pixel-%6Dascots.git'
    $r = Invoke-Guard $encodedClassify
    Assert 'A47 encoded fork origin + encoded parent upstream ALLOW' ($r.Exit -eq 0 -and $r.Out -match '\[ALLOW\]') $r.Out
    $r = Invoke-Guard $encodedClassify @('-PushRemote', 'https://github.com/DumiFlex/pixel-mascots.git')
    Assert 'A48 plain upstream push DENY against encoded upstream' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'upstream parent') $r.Out

    $encodedOrigin = New-GitFixture 'encoded-upstream-origin'
    Add-Remote $encodedOrigin 'origin' 'https://github.com/%44umiFlex/pixel-mascots.git'
    Add-Remote $encodedOrigin 'upstream' 'https://github.com/DumiFlex/pixel-mascots.git'
    $r = Invoke-Guard $encodedOrigin
    Assert 'B4 encoded upstream origin DENY' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]') $r.Out

    Add-Remote $good 'parent-alias' 'git@github.com:DumiFlex/pixel-mascots'
    $r = Invoke-Guard $good @('-PushRemote', 'parent-alias')
    Assert 'A14 configured remote alias to upstream DENY' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]') $r.Out

    # Configured remotes pointing at GitHub host aliases of upstream must also DENY.
    $aliasConfigured = @(
        @{ Name = 'A25 configured remote www.github.com DENY';     Remote = 'www-upstream';    Url = 'https://www.github.com/DumiFlex/pixel-mascots.git' },
        @{ Name = 'A26 configured remote github.com. DENY';        Remote = 'dot-upstream';    Url = 'https://github.com./DumiFlex/pixel-mascots.git' },
        @{ Name = 'A27 configured remote ssh.github.com DENY';     Remote = 'ssh-upstream';    Url = 'ssh://git@ssh.github.com:443/DumiFlex/pixel-mascots.git' },
        @{ Name = 'A28 configured remote double-.git/backslash DENY'; Remote = 'suffix-upstream'; Url = 'https://github.com\DumiFlex\pixel-mascots.git.git' },
        @{ Name = 'A37 configured remote percent-encoded host DENY'; Remote = 'encoded-upstream'; Url = 'https://%77%77%77.github.com/DumiFlex/pixel-mascots.git' }
    )
    foreach ($case in $aliasConfigured) {
        Add-Remote $good $case.Remote $case.Url
        $r = Invoke-Guard $good @('-PushRemote', $case.Remote)
        Assert $case.Name ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'upstream parent') $r.Out
    }

    $bad = New-GitFixture 'bad-origin'
    Add-Remote $bad 'origin' 'https://github.com/DumiFlex/pixel-mascots.git'
    Add-Remote $bad 'upstream' 'https://github.com/DumiFlex/pixel-mascots.git'
    $r = Invoke-Guard $bad
    Assert 'B1 non-Blueblade11 origin with upstream DENY' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'fork-first') $r.Out
    $r = Invoke-Guard $bad @('-ApprovedUpstreamReason', 'owner grant #911')
    Assert 'B2 approved override ALLOW-OVERRIDE' ($r.Exit -eq 0 -and $r.Out -match '\[ALLOW-OVERRIDE\]') $r.Out
    $r = Invoke-Guard $bad @('-ApprovedUpstreamReason', '   ')
    Assert 'B3 whitespace override ignored (fail-closed)' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]') $r.Out

    $same = New-GitFixture 'same-repo'
    Add-Remote $same 'origin' 'git@github.com:Blueblade11/oc-factory-whip.git'
    Add-Remote $same 'upstream' 'https://github.com/Blueblade11/oc-factory-whip.git'
    $r = Invoke-Guard $same
    Assert 'C1 origin == upstream DENY' ($r.Exit -eq 2 -and $r.Out -match 'same repository') $r.Out

    $aliasSame = New-GitFixture 'alias-same-repo'
    Add-Remote $aliasSame 'origin' 'git@github.com:Blueblade11/oc-factory-whip'
    Add-Remote $aliasSame 'upstream' 'https://GitHub.COM:443/Blueblade11/OC-Factory-Whip.GIT/'
    $r = Invoke-Guard $aliasSame
    Assert 'C1b origin == upstream via alias DENY' ($r.Exit -eq 2 -and $r.Out -match 'same repository') $r.Out

    $aliasHostSame = New-GitFixture 'alias-host-same-repo'
    Add-Remote $aliasHostSame 'origin' 'https://www.github.com/Blueblade11/oc-factory-whip.git'
    Add-Remote $aliasHostSame 'upstream' 'https://github.com/Blueblade11/oc-factory-whip.git'
    $r = Invoke-Guard $aliasHostSame
    Assert 'C3 origin == upstream via GitHub host alias DENY' ($r.Exit -eq 2 -and $r.Out -match 'same repository') $r.Out

    $encodedSame = New-GitFixture 'encoded-host-same-repo'
    Add-Remote $encodedSame 'origin' 'https://github.com/Blueblade11/oc-factory-whip.git'
    Add-Remote $encodedSame 'upstream' 'https://%67ithub.com/Blueblade11/OC-Factory-Whip.GIT/'
    $r = Invoke-Guard $encodedSame
    Assert 'C3b origin == upstream via percent-encoded host DENY' ($r.Exit -eq 2 -and $r.Out -match 'same repository') $r.Out

    $aliasFork = New-GitFixture 'alias-host-fork'
    Add-Remote $aliasFork 'origin' 'https://www.github.com/Blueblade11/pixel-mascots.git'
    Add-Remote $aliasFork 'upstream' 'https://github.com./DumiFlex/pixel-mascots.git'
    $r = Invoke-Guard $aliasFork
    Assert 'C4 alias-host Blueblade11 fork + canonical parent ALLOW' ($r.Exit -eq 0 -and $r.Out -match '\[ALLOW\]') $r.Out
    $r = Invoke-Guard $aliasFork @('-PushRemote', 'ssh://git@ssh.github.com:443/DumiFlex/pixel-mascots.git')
    Assert 'C5 alias-host upstream push DENY' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]' -and $r.Out -match 'upstream parent') $r.Out

    $ssh = New-GitFixture 'ssh-fork'
    Add-Remote $ssh 'origin' 'git@github.com:Blueblade11/pixel-mascots.git'
    Add-Remote $ssh 'upstream' 'ssh://git@github.com/DumiFlex/pixel-mascots.git'
    $r = Invoke-Guard $ssh
    Assert 'C2 SSH fork + parent ALLOW' ($r.Exit -eq 0 -and $r.Out -match '\[ALLOW\]') $r.Out

    $noUp = New-GitFixture 'no-upstream'
    Add-Remote $noUp 'origin' 'https://github.com/Blueblade11/oc-factory-whip.git'
    $r = Invoke-Guard $noUp
    Assert 'D1 no upstream ALLOW' ($r.Exit -eq 0 -and $r.Out -match '\[ALLOW\]') $r.Out

    $noOrigin = New-GitFixture 'no-origin'
    Add-Remote $noOrigin 'upstream' 'https://github.com/DumiFlex/pixel-mascots.git'
    $r = Invoke-Guard $noOrigin
    Assert 'D2 missing origin DENY (fail-closed)' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]') $r.Out

    $weird = New-GitFixture 'weird-upstream'
    Add-Remote $weird 'origin' 'https://github.com/Blueblade11/pixel-mascots.git'
    Add-Remote $weird 'upstream' 'not-a-url'
    $r = Invoke-Guard $weird
    Assert 'D3 unparseable upstream DENY (fail-closed)' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]') $r.Out

    $r = Invoke-Guard (Join-Path $script:Work 'does-not-exist')
    Assert 'D4 missing repo path DENY (fail-closed)' ($r.Exit -eq 2 -and $r.Out -match '\[DENY\]') $r.Out
}
finally {
    Remove-Item -LiteralPath $script:Work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Output "TOTAL: pass=$script:Pass fail=$script:Fail"
if ($script:Fail -gt 0) { exit 1 }
exit 0
