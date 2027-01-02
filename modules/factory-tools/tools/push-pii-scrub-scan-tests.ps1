#Requires -Version 5.1
<#
.SYNOPSIS
    Hermetic tests for push-pii-scrub-scan.ps1 (T986 / #953).

.DESCRIPTION
    Synthetic fixtures only. Covers every secret/PII pattern class (positive +
    negative), allowlist parsing/matching/fail-closed behaviour, CLI exit codes
    and a temp git repo exercising the tracked .githooks/pre-push hook through a
    real `git push` to a bare remote (clean pass, email/user-path/token blocked,
    commit-message blocked, allowlisted pass, recorded override).

    Run: pwsh -NoProfile -File tools/push-pii-scrub-scan-tests.ps1
    Exit code 0 = all pass, 1 = at least one failure.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$scanner = Join-Path $PSScriptRoot 'push-pii-scrub-scan.ps1'
if (-not (Test-Path -LiteralPath $scanner)) { throw "scanner not found: $scanner" }
. $scanner

$script:pass = 0
$script:fail = 0
function Assert {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  $Name $Detail" -ForegroundColor Red }
}

$repoRoot = $PSScriptRoot
while ($repoRoot -and -not (Test-Path -LiteralPath (Join-Path $repoRoot 'orchestration') -PathType Container)) {
    $repoRoot = Split-Path -Parent $repoRoot
}
if (-not $repoRoot) { throw 'repo root not found' }
$hostExe = (Get-Process -Id $PID).Path

$work = Join-Path $env:TEMP ('push-pii-scrub-tests-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force -Path $work | Out-Null

function Get-RuleIds {
    param([string]$Text, [object[]]$Rules = $null)
    if ($null -eq $Rules) { $Rules = @(Get-PushScanRules) }
    return @((Test-PushScanText -Text $Text -SourcePath 'fixture.txt' -Rules $Rules) | ForEach-Object { $_.Rule })
}
function Assert-Flags {
    param([string]$Name, [string]$Text, [string]$Rule)
    $ids = @(Get-RuleIds -Text $Text)
    Assert ($Name + " flags $Rule") ($ids -contains $Rule) ("got: " + ($ids -join ','))
}
function Assert-Clean {
    param([string]$Name, [string]$Text)
    $ids = @(Get-RuleIds -Text $Text)
    Assert ($Name + ' clean') ($ids.Count -eq 0) ("got: " + ($ids -join ','))
}
function Invoke-Scanner {
    param([string[]]$ToolArgs = @())
    $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $scanner) + @($ToolArgs)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $hostExe @all 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    return @{ Code = $code; Out = $out }
}

try {
    Write-Host '=== A. secret pattern classes (positive + negative) ==='
    Assert-Flags 'A1 private key block' '-----BEGIN RSA PRIVATE KEY-----' 'private-key-block'
    Assert-Flags 'A2 github token' ('ghp_' + ('A' * 30)) 'github-token'
    Assert-Flags 'A2b github pat' ('github_pat_' + ('B' * 30)) 'github-token'
    Assert-Flags 'A3 sk token' ('sk-' + ('test' * 6)) 'api-key-sk'
    Assert-Flags 'A4 bearer token' ('Bearer ' + ('tok' * 5)) 'bearer-token'
    Assert-Flags 'A5 jwt' ('eyJ' + ('a' * 10) + '.' + ('b' * 10) + '.' + ('c' * 10)) 'jwt'
    Assert-Flags 'A6 aws access key' ('AKIA' + 'ABCDEFGHIJKLMNOP') 'aws-access-key'
    Assert-Flags 'A7 slack token' ('xoxb-' + '1234567890-abcdef') 'slack-token'
    Assert-Flags 'A8 password assignment' (('pass' + 'word=') + 'SuperSecret1') 'password-assignment'
    Assert-Flags 'A8b api key assignment' (('api' + '_key=') + 'abcdef123456') 'password-assignment'
    Assert-Flags 'A9 connection string' 'Server=db.internal.example;Database=app;User Id=app' 'connection-string'
    Assert-Flags 'A10 url userinfo' ('https://user:' + ('Passw0rd' + '@host.example')) 'url-userinfo'
    Assert-Flags 'A11 cli secret arg' ('tool --api-key ' + 'abcdef123456') 'cli-secret-arg'
    Assert-Clean 'A12 plain code with token variable' '$token = Get-AuthToken'
    Assert-Clean 'A13 redacted placeholder' ('pass' + 'word: "***REDACTED***"')
    Assert-Clean 'A14 plain url' 'https://example.com/docs/page'
    Assert-Clean 'A15 plain prose' 'hello world 123'

    Write-Host '=== B. PII / local-state pattern classes (positive + negative) ==='
    Assert-Flags 'B1 email' 'contact: alice@example.com' 'email'
    Assert-Flags 'B2 windows home path' 'C:\Users\alice\project\file.txt' 'home-path-windows'
    Assert-Flags 'B3 unix home path' 'path /home/alice/project/file' 'home-path-unix'
    Assert-Flags 'B4 phone number' 'call 555-123-4567 now' 'phone-number'
    Assert-Flags 'B5 machine hostname' 'host DESKTOP-ABC1234 reported' 'machine-hostname'
    Assert-Flags 'B6 unc host path' '\\fileserver\share\file.txt' 'unc-host-path'
    Assert-Flags 'B7 local state absolute path' 'C:\work\.harness\evidence\x.json' 'local-state-path'
    Assert-Flags 'B7b evidence dir shape' 'folder evidence-t907/item.json' 'local-state-path'
    Assert-Flags 'B8 app data state path' 'C:\work\AppData\Local\opencode\log.txt' 'local-state-path'
    $pnRules = @(Get-PushScanRules -PrivateName @('secret-internal-project'))
    $pnIds = @((Test-PushScanText -Text 'repo secret-internal-project checkout' -SourcePath 'fixture.txt' -Rules $pnRules) | ForEach-Object { $_.Rule })
    Assert 'B9 private name from config' ($pnIds -contains 'private-name') ("got: " + ($pnIds -join ','))
    Assert-Clean 'B10 relative docs path' 'docs/workflow/guide.md'
    Assert-Clean 'B11 version and date' 'version 1.2.3 date 2026-12-29'
    Assert-Clean 'B12 placeholder user path' 'C:\Users\<user>\project'
    Assert-Clean 'B13 relative harness mention' 'see .harness/evidence/readme.md'
    Assert-Clean 'B14 plain prose' 'no sensitive shapes here'

    function Test-Throws {
        param([string]$Name, [scriptblock]$Block)
        $threw = $false
        try { & $Block | Out-Null } catch { $threw = $true }
        Assert $Name $threw
    }

    Write-Host '=== C. allowlist parsing and matching ==='
    $validAllowPath = Join-Path $work 'valid-allow.json'
    $validAllowJson = '{ "schema": 1, "privateNames": ["acme-internal"], "allow": [' +
        '{ "rule": "email", "path": "docs/**", "contains": "public@example.com", "reason": "public author email" },' +
        '{ "path": "tests/fixtures/*.txt", "reason": "synthetic fixtures" } ] }'
    [System.IO.File]::WriteAllText($validAllowPath, $validAllowJson, (New-Object System.Text.UTF8Encoding($false)))
    $al = Read-PushScanAllowlist -Path $validAllowPath
    Assert 'C1 allowlist loads' ($al.Loaded -and @($al.Allow).Count -eq 2)
    Assert 'C2 privateNames parsed' (@($al.PrivateNames) -contains 'acme-internal')
    $f1 = [pscustomobject]@{ Rule = 'email'; Path = 'docs/notes.md'; Line = 3; LineText = 'mail me public@example.com'; Match = 'public@example.com'; Category = 'pii' }
    $m1 = Test-PushFindingAllowed -Finding $f1 -Allowlist $al
    Assert 'C3 rule+path+contains match' ($null -ne $m1 -and $m1.Reason -eq 'public author email')
    $f2 = [pscustomobject]@{ Rule = 'email'; Path = 'docs/notes.md'; Line = 3; LineText = 'mail me other@example.com'; Category = 'pii' }
    Assert 'C4 contains mismatch not allowed' ($null -eq (Test-PushFindingAllowed -Finding $f2 -Allowlist $al))
    $f3 = [pscustomobject]@{ Rule = 'email'; Path = 'src/app.ps1'; Line = 3; LineText = 'public@example.com'; Category = 'pii' }
    Assert 'C5 path mismatch not allowed' ($null -eq (Test-PushFindingAllowed -Finding $f3 -Allowlist $al))
    $f4 = [pscustomobject]@{ Rule = 'github-token'; Path = 'tests/fixtures/a.txt'; Line = 1; LineText = 'ghp_fixture'; Category = 'secret' }
    Assert 'C6 wildcard rule path glob allowed' ($null -ne (Test-PushFindingAllowed -Finding $f4 -Allowlist $al))
    $f5 = [pscustomobject]@{ Rule = 'github-token'; Path = 'tests/fixtures/sub/a.txt'; Line = 1; LineText = 'x'; Category = 'secret' }
    Assert 'C7 single-star glob does not cross slash' ($null -eq (Test-PushFindingAllowed -Finding $f5 -Allowlist $al))

    $badJsonPath = Join-Path $work 'bad-json-allow.json'
    [System.IO.File]::WriteAllText($badJsonPath, '{ "schema": 1, ', (New-Object System.Text.UTF8Encoding($false)))
    Test-Throws 'C8 invalid JSON allowlist throws' { Read-PushScanAllowlist -Path $badJsonPath }
    $noReasonPath = Join-Path $work 'no-reason-allow.json'
    [System.IO.File]::WriteAllText($noReasonPath, '{ "schema": 1, "allow": [ { "rule": "email", "path": "docs/**" } ] }', (New-Object System.Text.UTF8Encoding($false)))
    Test-Throws 'C9 entry without reason throws' { Read-PushScanAllowlist -Path $noReasonPath }
    $noTargetPath = Join-Path $work 'no-target-allow.json'
    [System.IO.File]::WriteAllText($noTargetPath, '{ "schema": 1, "allow": [ { "rule": "email", "reason": "too broad" } ] }', (New-Object System.Text.UTF8Encoding($false)))
    Test-Throws 'C10 entry without path/contains throws' { Read-PushScanAllowlist -Path $noTargetPath }
    $noSchemaPath = Join-Path $work 'no-schema-allow.json'
    [System.IO.File]::WriteAllText($noSchemaPath, '{ "allow": [] }', (New-Object System.Text.UTF8Encoding($false)))
    Test-Throws 'C11 allowlist missing schema throws' { Read-PushScanAllowlist -Path $noSchemaPath }

    function Invoke-Git {
        param([string]$Dir, [string[]]$GitArgs)
        $prev = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $out = & git -C $Dir @GitArgs 2>&1 | Out-String
            $code = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = $prev }
        return @{ Code = $code; Out = $out }
    }
    function New-TestRepo {
        param([string]$Name)
        $root = Join-Path $work $Name
        $remote = Join-Path $work ($Name + '.git')
        New-Item -ItemType Directory -Force -Path $root | Out-Null
        $null = & git init --bare -q $remote
        $null = & git -C $root init -q -b main
        $null = & git -C $root config user.name 'Test User'
        $null = & git -C $root config user.email 'test@example.invalid'
        $null = & git -C $root config core.autocrlf false
        $null = & git -C $root config core.hooksPath .githooks
        [System.IO.File]::WriteAllText((Join-Path $root 'README.md'), "hello world`n", (New-Object System.Text.UTF8Encoding($false)))
        $null = & git -C $root add README.md
        $null = & git -C $root commit -q -m 'initial commit'
        New-Item -ItemType Directory -Force -Path (Join-Path $root '.githooks') | Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot '.githooks\pre-push') -Destination (Join-Path $root '.githooks\pre-push') -Force
        New-Item -ItemType Directory -Force -Path (Join-Path $root 'tools') | Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'tools\push-pii-scrub-scan.ps1') -Destination (Join-Path $root 'tools\push-pii-scrub-scan.ps1') -Force
        Copy-Item -LiteralPath (Join-Path $repoRoot 'tools\publish-leak-guard.ps1') -Destination (Join-Path $root 'tools\publish-leak-guard.ps1') -Force
        $modTools = Join-Path $root 'modules\factory-tools\tools'
        New-Item -ItemType Directory -Force -Path $modTools | Out-Null
        Copy-Item -LiteralPath (Join-Path $repoRoot 'modules\factory-tools\tools\push-pii-scrub-scan.ps1') -Destination (Join-Path $modTools 'push-pii-scrub-scan.ps1') -Force
        Copy-Item -LiteralPath (Join-Path $repoRoot 'modules\factory-tools\tools\publish-leak-guard.ps1') -Destination (Join-Path $modTools 'publish-leak-guard.ps1') -Force
        $null = & git -C $root remote add origin $remote
        return [pscustomobject]@{ Root = $root; Remote = $remote }
    }
    function Write-RepoFile {
        param([string]$Root, [string]$Rel, [string]$Text)
        $full = Join-Path $Root $Rel
        $parent = Split-Path -Parent $full
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        [System.IO.File]::WriteAllText($full, $Text, (New-Object System.Text.UTF8Encoding($false)))
    }

    Write-Host '=== D. temp git repo: CLI exit codes + fail-closed ==='
    $utf8n = New-Object System.Text.UTF8Encoding($false)
    $tr = New-TestRepo 'repo-main'
    $clean = Invoke-Scanner -ToolArgs @('-RepoRoot', $tr.Root, '-Range', 'HEAD')
    Assert 'D1 clean unique-commit scan exits 0' ($clean.Code -eq 0) ("exit=$($clean.Code) out=$($clean.Out)")
    Write-RepoFile -Root $tr.Root -Rel 'notes.txt' -Text "contact alice@example.com`n"
    $null = Invoke-Git $tr.Root @('add', 'notes.txt')
    $stagedRun = Invoke-Scanner -ToolArgs @('-RepoRoot', $tr.Root, '-Staged')
    Assert 'D2 staged email finding exits 1' ($stagedRun.Code -eq 1) ("exit=$($stagedRun.Code) out=$($stagedRun.Out)")
    Assert 'D2 report shows file:line and rule' ($stagedRun.Out -match 'notes\.txt:1 \[email\]')
    Assert 'D2 report redacts the matched value' (-not ($stagedRun.Out -match 'alice@example\.com'))
    $null = Invoke-Git $tr.Root @('reset', '-q')
    $badAllow = Join-Path $work 'bad-cli-allow.json'
    [System.IO.File]::WriteAllText($badAllow, '{ "schema": 1, "allow": [ { "rule": "email", "path": "docs/**" } ] }', $utf8n)
    $r = Invoke-Scanner -ToolArgs @('-RepoRoot', $tr.Root, '-Staged', '-AllowlistPath', $badAllow)
    Assert 'D3 allowlist without reason fails closed (exit 2)' ($r.Code -eq 2) ("exit=$($r.Code) out=$($r.Out)")
    $missing = Invoke-Scanner -ToolArgs @('-RepoRoot', $tr.Root, '-Staged', '-AllowlistPath', (Join-Path $work 'missing-allow.json'))
    Assert 'D4 missing explicit allowlist fails closed (exit 2)' ($missing.Code -eq 2) ("exit=$($missing.Code)")
    $noMode = Invoke-Scanner -ToolArgs @('-RepoRoot', $tr.Root)
    Assert 'D5 no scan mode fails closed (exit 2)' ($noMode.Code -eq 2) ("exit=$($noMode.Code)")
    $notRepo = Invoke-Scanner -ToolArgs @('-RepoRoot', $work, '-Staged')
    Assert 'D6 non-git root fails closed (exit 2)' ($notRepo.Code -eq 2) ("exit=$($notRepo.Code)")
    $badRefs = Join-Path $work 'bad-refs.txt'
    [System.IO.File]::WriteAllText($badRefs, "only two tokens`n", $utf8n)
    $r = Invoke-Scanner -ToolArgs @('-RepoRoot', $tr.Root, '-RefsFile', $badRefs)
    Assert 'D7 malformed ref lines fail closed (exit 2)' ($r.Code -eq 2) ("exit=$($r.Code)")

    function Commit-RepoFile {
        param([string]$Root, [string]$Rel, [string]$Text, [string]$Message)
        Write-RepoFile -Root $Root -Rel $Rel -Text $Text
        $null = Invoke-Git $Root @('add', $Rel)
        $c = Invoke-Git $Root @('commit', '-q', '-m', $Message)
        if ($c.Code -ne 0) { throw ("fixture commit failed: {0}" -f $c.Out) }
    }

    Write-Host '=== E. pre-push hook in a temp repo (real git push to bare remote) ==='
    $h = New-TestRepo 'hook-repo'
    Commit-RepoFile -Root $h.Root -Rel 'docs-note.md' -Text "clean note`n" -Message 'clean change'
    $push = Invoke-Git $h.Root @('push', 'origin', 'main')
    Assert 'E1 clean commit push passes' ($push.Code -eq 0) ("exit=$($push.Code) out=$($push.Out)")
    $cleanBase = (Invoke-Git $h.Root @('rev-parse', 'HEAD')).Out.Trim()

    Commit-RepoFile -Root $h.Root -Rel 'docs-note.md' -Text "contact alice@example.com`n" -Message 'add email fixture'
    $push = Invoke-Git $h.Root @('push', 'origin', 'main')
    Assert 'E2 email commit is blocked' ($push.Code -ne 0) ("exit=$($push.Code) out=$($push.Out)")
    Assert 'E2 hook reports scanner FAIL' ($push.Out -match 'push-pii-scrub-scan: FAIL')
    $remoteSha = (Invoke-Git $h.Remote @('rev-parse', 'main')).Out.Trim()
    $localSha = (Invoke-Git $h.Root @('rev-parse', 'HEAD')).Out.Trim()
    Assert 'E2 blocked commit not pushed to remote' ($remoteSha -ne $localSha)

    $null = Invoke-Git $h.Root @('checkout', '-q', '-b', 'userpath', $cleanBase)
    Commit-RepoFile -Root $h.Root -Rel 'path-note.md' -Text "C:\Users\alice\project\file.txt`n" -Message 'local path fixture'
    $push = Invoke-Git $h.Root @('push', 'origin', 'userpath')
    Assert 'E3 Windows user path commit is blocked' ($push.Code -ne 0) ("exit=$($push.Code) out=$($push.Out)")
    Assert 'E3 hook flags home-path-windows' ($push.Out -match 'home-path-windows')

    $null = Invoke-Git $h.Root @('checkout', '-q', '-b', 'tokencase', $cleanBase)
    Commit-RepoFile -Root $h.Root -Rel 'token-note.txt' -Text (('ghp_' + ('A' * 30)) + "`n") -Message 'token fixture'
    $push = Invoke-Git $h.Root @('push', 'origin', 'tokencase')
    Assert 'E4 token commit is blocked' ($push.Code -ne 0) ("exit=$($push.Code) out=$($push.Out)")
    Assert 'E4 hook flags github-token' ($push.Out -match 'github-token')

    $null = Invoke-Git $h.Root @('checkout', '-q', '-b', 'msgcase', $cleanBase)
    Commit-RepoFile -Root $h.Root -Rel 'msg-note.md' -Text "clean text`n" -Message 'notify alice@example.com about release'
    $push = Invoke-Git $h.Root @('push', 'origin', 'msgcase')
    Assert 'E5 commit message with email is blocked' ($push.Code -ne 0) ("exit=$($push.Code) out=$($push.Out)")
    Assert 'E5 hook scans commit messages' ($push.Out -match 'commit:')

    $null = Invoke-Git $h.Root @('checkout', '-q', '-b', 'allowcase', $cleanBase)
    Write-RepoFile -Root $h.Root -Rel 'tools/push-pii-scrub-allowlist.json' -Text (
        '{ "schema": 1, "allow": [ { "rule": "email", "path": "docs-note.md", "contains": "alice@example.com", "reason": "public fixture email" } ] }'
    )
    Commit-RepoFile -Root $h.Root -Rel 'docs-note.md' -Text "contact alice@example.com`n" -Message 'allowlisted fixture'
    $push = Invoke-Git $h.Root @('push', 'origin', 'allowcase')
    Assert 'E6 allowlisted finding passes push' ($push.Code -eq 0) ("exit=$($push.Code) out=$($push.Out)")
    Assert 'E6 report shows allowlisted count' ($push.Out -match '1 allowlisted')

    $null = Invoke-Git $h.Root @('checkout', '-q', '-b', 'overridecase', $cleanBase)
    Commit-RepoFile -Root $h.Root -Rel 'docs-note.md' -Text "contact bob@example.com`n" -Message 'override fixture'
    $savedOverride = $env:PUSH_PII_SCRUB_OVERRIDE
    $env:PUSH_PII_SCRUB_OVERRIDE = 'documented test override reason'
    try { $push = Invoke-Git $h.Root @('push', 'origin', 'overridecase') }
    finally {
        if ($null -eq $savedOverride) { Remove-Item Env:\PUSH_PII_SCRUB_OVERRIDE -ErrorAction SilentlyContinue }
        else { $env:PUSH_PII_SCRUB_OVERRIDE = $savedOverride }
    }
    Assert 'E7 recorded override allows push' ($push.Code -eq 0) ("exit=$($push.Code) out=$($push.Out)")
    Assert 'E7 report announces OVERRIDE' ($push.Out -match 'push-pii-scrub-scan: OVERRIDE')
    $overrideLog = Join-Path $h.Root '.git\push-pii-scrub-override.log'
    $overrideText = ''
    if (Test-Path -LiteralPath $overrideLog) { $overrideText = [System.IO.File]::ReadAllText($overrideLog) }
    Assert 'E7 override log exists' (Test-Path -LiteralPath $overrideLog)
    Assert 'E7 override log records reason and finding' ($overrideText -match 'documented test override reason' -and $overrideText -match 'email:docs-note.md')

    Write-Host '=== F. root shim, hook and bootstrap wiring ==='
    $shim = Join-Path $repoRoot 'tools\push-pii-scrub-scan.ps1'
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $shimOut = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $shim -RepoRoot $tr.Root -Range 'HEAD' 2>&1 | Out-String
        $shimCode = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prevEap }
    Assert 'F1 root shim forwards and exits 0 on clean scan' ($shimCode -eq 0 -and $shimOut -match 'push-pii-scrub-scan: PASS') ("exit=$shimCode out=$shimOut")
    $bootstrapText = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'modules\factory-tools\tools\bootstrap.ps1'))
    Assert 'F2 bootstrap wires core.hooksPath=.githooks' ($bootstrapText -match 'core\.hooksPath' -and $bootstrapText -match '\.githooks')
    $hookPath = Join-Path $repoRoot '.githooks\pre-push'
    Assert 'F3 tracked pre-push hook exists' (Test-Path -LiteralPath $hookPath)
    $hookText = ''
    if (Test-Path -LiteralPath $hookPath) { $hookText = [System.IO.File]::ReadAllText($hookPath) }
    Assert 'F3 hook invokes the scanner' ($hookText -match 'push-pii-scrub-scan\.ps1')
    Assert 'F3 hook passes refs via -RefsFile' ($hookText -match '-RefsFile')
    $allowPath = Join-Path $repoRoot 'tools\push-pii-scrub-allowlist.json'
    Assert 'F4 repo allowlist exists' (Test-Path -LiteralPath $allowPath)
    if (Test-Path -LiteralPath $allowPath) {
        $repoAllow = Read-PushScanAllowlist -Path $allowPath
        Assert 'F4 repo allowlist parses' ($repoAllow.Loaded)
    }

    Write-Host '=== G. real allowlist regressions: historical public emails + static detector UNC literal ==='
    $realAllow = Read-PushScanAllowlist -Path $allowPath
    $publicNoreply = '1274933+Blueblade11@users.noreply.github.com'
    $coauthorEmail = 'oscar.oc.harness@protonmail.com'
    foreach ($addr in @($publicNoreply, $coauthorEmail)) {
        $entries = @($realAllow.Allow | Where-Object { $_.Rule -eq 'email' -and $_.Contains -eq $addr -and -not [string]::IsNullOrWhiteSpace($_.Reason) })
        Assert ("G1 reasoned email contains entry for " + $addr) ($entries.Count -ge 1) ("entries=" + $entries.Count)
        $fixtureLine = ('Co-authored-by: Public Identity <' + $addr + '>')
        $msgFindings = @(Test-PushScanText -Text $fixtureLine -SourcePath 'commit:0123456789ab' -Rules (Get-PushScanRules) | Where-Object { $_.Rule -eq 'email' })
        $msgAllowed = ($msgFindings.Count -ge 1) -and (@($msgFindings | Where-Object { $null -eq (Test-PushFindingAllowed -Finding $_ -Allowlist $realAllow) }).Count -eq 0)
        Assert ("G2 commit-message email allowlisted by contains: " + $addr) $msgAllowed
    }

    $ra = New-TestRepo 'real-allow-repo'
    $allowText = [System.IO.File]::ReadAllText($allowPath)
    Commit-RepoFile -Root $ra.Root -Rel 'tools/push-pii-scrub-allowlist.json' -Text $allowText -Message 'import repo allowlist'
    $historyMsg = "public co-author identities`n`nCo-authored-by: Blueblade11 <$publicNoreply>`nCo-authored-by: Oscar <$coauthorEmail>"
    Commit-RepoFile -Root $ra.Root -Rel 'docs-note.md' -Text "clean note`n" -Message $historyMsg
    $push = Invoke-Git $ra.Root @('push', 'origin', 'main')
    $passMatch = [regex]::Match($push.Out, 'PASS \((?<lines>\d+) added line\(s\), (?<msgs>\d+) commit message line\(s\) scanned, (?<find>\d+) finding\(s\), (?<allow>\d+) allowlisted\)')
    $g3Ok = ($push.Code -eq 0) -and $passMatch.Success -and ([int]$passMatch.Groups['find'].Value -eq 0) -and ([int]$passMatch.Groups['allow'].Value -ge 2) -and ([int]$passMatch.Groups['msgs'].Value -gt 0)
    Assert 'G3 push accepts historical public emails via reasoned contains entries' $g3Ok ("exit=$($push.Code) out=$($push.Out)")
    $raMain = (Invoke-Git $ra.Root @('rev-parse', 'HEAD')).Out.Trim()

    $defenderRel = 'tools/defender-forbidden-op-guard.ps1'
    $uncEntry = @($realAllow.Allow | Where-Object {
            ($_.Rule -eq '*' -or $_.Rule -eq 'unc-host-path') -and
            (([string]$_.Path) -replace '\\', '/').Trim().ToLowerInvariant() -eq $defenderRel -and
            -not [string]::IsNullOrWhiteSpace($_.Reason)
        })
    Assert 'G4 reasoned path rule exists for static detector' ($uncEntry.Count -ge 1) ("entries=" + $uncEntry.Count)
    $defenderLines = [System.IO.File]::ReadAllLines((Join-Path $repoRoot $defenderRel))
    $uncLine = ''
    foreach ($ln in $defenderLines) {
        $probe = @(Test-PushScanText -Text $ln -SourcePath 'probe.txt' -Rules (Get-PushScanRules) | Where-Object { $_.Rule -eq 'unc-host-path' })
        if ($probe.Count -gt 0) { $uncLine = $ln; break }
    }
    Assert 'G4 static detector contains an UNC pattern literal' (-not [string]::IsNullOrWhiteSpace($uncLine))
    $uncFindings = @()
    if ($uncLine) { $uncFindings = @(Test-PushScanText -Text $uncLine -SourcePath $defenderRel -Rules (Get-PushScanRules) | Where-Object { $_.Rule -eq 'unc-host-path' }) }
    $uncAllowed = ($uncFindings.Count -ge 1) -and (@($uncFindings | Where-Object { $null -eq (Test-PushFindingAllowed -Finding $_ -Allowlist $realAllow) }).Count -eq 0)
    Assert 'G4 static detector UNC literal allowlisted by path rule' ($uncEntry.Count -ge 1 -and $uncAllowed)
    $uncOther = @()
    if ($uncLine) { $uncOther = @(Test-PushScanText -Text $uncLine -SourcePath 'src/other.ps1' -Rules (Get-PushScanRules) | Where-Object { $_.Rule -eq 'unc-host-path' }) }
    Assert 'G4 UNC literal at unallowlisted path is still blocked' ($uncOther.Count -ge 1 -and $null -eq (Test-PushFindingAllowed -Finding $uncOther[0] -Allowlist $realAllow))

    $null = Invoke-Git $ra.Root @('checkout', '-q', '-b', 'msg-email-unlisted', $raMain)
    Commit-RepoFile -Root $ra.Root -Rel 'msg-email.md' -Text "clean text`n" -Message 'notify alice@example.com about release'
    $push = Invoke-Git $ra.Root @('push', 'origin', 'msg-email-unlisted')
    Assert 'G5 unallowlisted email in new commit message is blocked' ($push.Code -ne 0) ("exit=$($push.Code) out=$($push.Out)")
    Assert 'G5 report pins commit-message email finding' ($push.Out -match 'commit:' -and $push.Out -match '\[email\]')
    $remoteBranch = Invoke-Git $ra.Remote @('rev-parse', '--verify', '--quiet', 'refs/heads/msg-email-unlisted')
    Assert 'G5 blocked branch not pushed to remote' ($remoteBranch.Code -ne 0)

    $null = Invoke-Git $ra.Root @('checkout', '-q', '-b', 'msg-pii-unlisted', $raMain)
    Commit-RepoFile -Root $ra.Root -Rel 'msg-pii.md' -Text "clean text`n" -Message 'local path fixture C:\Users\alice\project\file.txt'
    $push = Invoke-Git $ra.Root @('push', 'origin', 'msg-pii-unlisted')
    Assert 'G6 unallowlisted PII in new commit message is blocked' ($push.Code -ne 0) ("exit=$($push.Code) out=$($push.Out)")
    Assert 'G6 report pins commit-message home-path finding' ($push.Out -match 'commit:' -and $push.Out -match '\[home-path-windows\]')
    $remoteBranch = Invoke-Git $ra.Remote @('rev-parse', '--verify', '--quiet', 'refs/heads/msg-pii-unlisted')
    Assert 'G6 blocked branch not pushed to remote' ($remoteBranch.Code -ne 0)
}
finally {
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
Write-Host "Results: $script:pass passed, $script:fail failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
