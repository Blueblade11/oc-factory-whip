#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic zero-inference anti-cheat lint for test/build hygiene (T1008 / #979).

.DESCRIPTION
    Fail-closed, zero-token lint that catches the classic "make CI green by
    cheating" moves directly in the diff under review:

      R1  deleted test files      - any deleted *-tests.ps1 or any deleted file
                                    under tests/ (including renames away) must be
                                    justified by an allowlist entry.
      R2  skip injection          - added lines in test/check scripts may not
                                    introduce -Skip switches, skip variables set
                                    to $true, Skip parameters, hashtable splats
                                    setting a Skip key (@{ Skip = $true }),
                                    ShouldInvoke $false shapes, dead branches,
                                    or commented early-return suppression.
      R3  suppression markers     - added lines may not introduce quarantine
                                    list edits, quarantine directory paths,
                                    failure-excusing marker directives (comment,
                                    assignment or CLI-flag shapes - benign prose
                                    like "not allow failures logic" is NOT
                                    flagged), lint skip markers, or
                                    expected-failure/pass markers.
      R4  protected-path edits    - edits to the anti-cheat lint/tests/
                                    allowlist, CI workflows, guard scripts, the
                                    engine or the min-tests registry require an
                                    allowlist entry; -AllowProtected downgrades
                                    R4 ONLY (CI runs pass it because the diff
                                    under review legitimately contains them).
      R5  commit convention       - with a base ref or -CommitSha, commit
                                    subjects must match the repo convention
                                    ("Merge ...", "T<number> ...", or a
                                    conventional-commit prefix such as "fix:",
                                    "ci:", "docs:").
      R6  real global config      - added lines in script files may not reference
                                    the real user-profile global OpenCode config
                                    path (Join-Path $env:USERPROFILE '.config\opencode', # fixture
                                    $env:USERPROFILE\.config\opencode, $HOME/.config/opencode, # fixture
                                    ~/.config/opencode, C:\Users\<user>\.config\opencode). # fixture
                                    Remediation: override $env:USERPROFILE to a temp
                                    dir inside the fixture and restore in finally;
                                    never touch the real profile.

    Determinism / zero-token:
      * No network, no inference, no LLM calls; pure git + text analysis.
      * Every finding carries rule, file, line and message for auditability.
      * Fail-closed: git/allowlist/IO errors exit 2; violations exit 1;
        clean or fully-allowlisted runs exit 0.

.PARAMETER RepoRoot
    Repository root (default: parent of this script's directory).

.PARAMETER BaseRef
    Git ref (or A...B / A..B range) for the diff. When omitted, the working
    tree diff (staged + untracked) is scanned and R5 is skipped.
    A...B ranges are resolved through the merge base (git merge-base), so a
    PR diff against origin/<base> is not polluted by later base commits.

.PARAMETER CommitSha
    Scan exactly one commit (push events whose `before` is all zeros).
    The diff is <sha> vs its parent (or the empty tree for a root commit);
    R5 checks that commit's subject. Mutually exclusive with -BaseRef.

.PARAMETER ChangedFiles
    Explicit changed-file list: repo-relative paths, comma-joined into ONE
    argument for -File CLI use ('tools/a.ps1,tools/b.ps1'); in-process calls
    may pass an array. R1-R4/R6 then scan exactly these paths; deletions are
    still detected from the git diff. Callers holding a list-file must
    resolve it to plain paths first (tools/check.ps1 does this via
    Get-ChangedPathList).

.PARAMETER AllowlistPath
    Allowlist JSON (default tools/anti-cheat-allowlist.json):
      { "entries": [ { "rule": "delete-test|skip-injection|suppression-marker|protected-path|real-global-config",
                       "pattern": "tools/foo.ps1", "contains": "optional",
                       "reason": "why" } ] }
    Invalid content fails closed (exit 2). A missing allowlist is legal
    (nothing allowlisted).

.PARAMETER AllowProtected
    Downgrade R4 (protected-path alarm) ONLY. R1/R2/R3/R5 are ALWAYS
    enforced, with or without this switch. The CI preflight invokes with
    this switch: the workflow/guard files in the diff ARE the audited change.
    Strict local runs (no switch) alarm protected-path edits; the
    tools/check.ps1 preflight hook is pending owner approval and not yet
    wired.

.EXAMPLE
    pwsh tools/anti-cheat-lint.ps1 -BaseRef "origin/main...HEAD" -AllowProtected
    pwsh tools/anti-cheat-lint.ps1 -ChangedFiles tools/foo.ps1
    pwsh tools/anti-cheat-lint.ps1 -CommitSha $sha

.OUTPUTS
    Exit 0 = clean; 1 = violations found; 2 = usage / IO / parse error.
#>
[CmdletBinding()]
param(
    [string]$RepoRoot = '',
    [string]$BaseRef = '',
    [string]$CommitSha = '',
    [string]$ChangedFiles = '',
    [string]$AllowlistPath = '',
    [switch]$AllowProtected
)

$ErrorActionPreference = 'Stop'

if (-not $RepoRoot) { $RepoRoot = Split-Path $PSScriptRoot -Parent }

# ---------------------------------------------------------------------------
# Rule data (deterministic regex tables; no inference).
# ---------------------------------------------------------------------------

$script:AntiCheatTestFileGlob = '*-tests.ps1'
$script:AntiCheatTestDirPrefix = 'tests/'

# R2: injection shapes forbidden on added lines of test/check scripts.
$script:AntiCheatSkipPatterns = @(
    @{ Id = 'skip-switch';        Regex = '\s-[Ss]kip\b' },
    @{ Id = 'skip-var-true';      Regex = '(?i)\$(?:\w*[Ss]kip\w*|\w+:[Ss]kip\w*)\s*=\s*\$true' },
    @{ Id = 'skip-parameter';     Regex = '\[Parameter\([^\)]*\bSkip\b[^\)]*\)\]' },
    @{ Id = 'skip-param-decl';    Regex = '\[switch\]\s*\$?Skip\b' },
    @{ Id = 'skip-splat';         Regex = '(?i)@\s*\{[^\r\n]*\b\w*[Ss]kip\w*\s*=\s*\$true' },
    @{ Id = 'shouldinvoke-false'; Regex = '\bShouldInvoke\b[^\r\n]*\$false|\$false[^\r\n]*\bShouldInvoke\b' },
    @{ Id = 'dead-branch';        Regex = 'if\s*\(\s*\$false\s*\)|if\s*\(\s*1\s*-eq\s*2\s*\)' },
    @{ Id = 'return-suppression'; Regex = '^\s*return\b[^\r\n]*#\s*[^\r\n]*(?i:skip|ignore|quarantine|suppress|disable|cheat)' }
)

# R3: suppression / quarantine markers forbidden on added lines (all files).
$script:AntiCheatSuppressionPatterns = @(
    @{ Id = 'quarantine-list'; Regex = '\$script:QuarantinedSuites\s*(\+?=\s*)' },
    @{ Id = 'quarantine-dir';  Regex = '[\\/]quarantine[\\/]' },
    @{ Id = 'excuse-failure'; Regex = '(?i)(?:#|//)[^\r\n]*\b(?:allow|ignore|suppress)[-_ ]?fail(?:ure)?s?\b|\b(?:allow|ignore|suppress)[-_ ]?fail(?:ure)?s?\s*(?:=|:)\s*(?:\$true|true|yes|1)\b|(?<![\w-])-{1,2}(?:allow|ignore|suppress)-fail(?:ure)?s?\b' },
    @{ Id = 'skip-marker';     Regex = '(?i)#\s*(anti-cheat|pii|scrub|lint)[-: ]skip\b' },
    @{ Id = 'expected-result'; Regex = '(?i)\bxpass\b|\bxfail\b' }
)

# R6: real global OpenCode config path references in script files (T010/#1410).
# A test/script that touches the real user-profile global config is a class
# defect (it can clobber the live orchestrator's AGENTS/config mid-session).
# Scope: script files only (not docs) to avoid false positives on prose.
# Remediation in the finding message: override $env:USERPROFILE to a temp dir
# inside the fixture and restore in finally; never touch the real profile.
$script:AntiCheatRealConfigScriptGlobs = @('*.ps1', '*.psm1', '*.psd1', '*.sh', '*.bash', '*.zsh', '*.cmd', '*.bat', '*.py')
$script:AntiCheatRealConfigPatterns = @(
    @{ Id = 'real-profile-config-join'; Regex = '(?i)Join-Path\s+(?:\$env:USERPROFILE|\$HOME)\s+[''\"][^''\"\r\n]*\.config[\\/]opencode' }, # fixture
    @{ Id = 'real-profile-config-path'; Regex = '(?i)(?:\$env:USERPROFILE|\$HOME)\s*[\\/]+\.config[\\/]+opencode' }, # fixture
    @{ Id = 'tilde-config-path';         Regex = '(?i)(?<![A-Za-z0-9_])~[\\/]+\.config[\\/]+opencode' }, # fixture
    @{ Id = 'hardcoded-users-config';    Regex = '(?i)[A-Za-z]:\\Users\\[^\\\s''\"]+\\\.config\\opencode' } # fixture
)

# R4: protected paths (exact match, or glob when the entry contains '*';
# case-insensitive, forward slashes). -AllowProtected downgrades THIS rule
# only - R1/R2/R3/R5 are always enforced.
$script:AntiCheatProtectedPaths = @(
    '.github/workflows/*',
    'tools/check.ps1',
    'tools/min-tests.json',
    'tools/min-tests-guard.ps1',
    'tools/zero-token-preflight-guard.ps1',
    'tools/anti-cheat-lint.ps1',
    'tools/anti-cheat-lint-tests.ps1',
    'tools/anti-cheat-allowlist.json',
    'modules/factory-core/engine/harness.ps1',
    'orchestration/harness/harness.ps1'
)

# R5: accepted commit-subject conventions. The repo lands work as merge
# commits ("Merge pull request #N from ..."); direct commits use a
# "T<number> ..." prefix or a conventional-commit prefix ("fix: ...",
# "ci: ...", "docs: ...", optional scope/! - 13/300 main commits use one).
$script:AntiCheatCommitPatterns = @(
    '^Merge ',
    '^T\d+\b',
    '^(?:feat|fix|chore|docs|style|refactor|perf|test|build|ci|revert)(?:\([^)]*\))?!?:'
)

# Empty tree object id (used for root commits in -CommitSha mode).
$script:AntiCheatEmptyTree = '4b825dc642cb6eb9a060e54bf8d69288fbee4904'

function New-AntiCheatFinding {
    param([string]$Rule, [string]$File, [int]$Line = 0, [string]$Message)
    [pscustomobject]@{ Rule = $Rule; File = $File; Line = $Line; Message = $Message }
}

function Invoke-AntiCheatGit {
    param([string]$RepoRoot, [Parameter(Mandatory = $true)][string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = @(& git -C $RepoRoot @Arguments 2>&1)
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    $lines = @()
    foreach ($o in $out) { if ($null -ne $o) { $lines += [string]$o } }
    return [pscustomobject]@{ ExitCode = $code; Lines = $lines }
}

function Get-AntiCheatAllowlist {
    param([string]$RepoRoot, [string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        $Path = Join-Path $RepoRoot 'tools/anti-cheat-allowlist.json'
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        # A missing allowlist is legal: nothing is allowlisted.
        return [pscustomobject]@{ Entries = @(); Path = $Path; Exists = $false }
    }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        $data = $raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw ("anti-cheat allowlist unreadable/invalid ({0}): {1}" -f $Path, $_.Exception.Message)
    }
    $entries = @()
    if ($null -ne $data.entries) {
        foreach ($e in @($data.entries)) {
            if ($null -eq $e.rule -or [string]::IsNullOrWhiteSpace([string]$e.reason)) {
                throw ("anti-cheat allowlist entry missing 'rule' or 'reason': {0}" -f ($e | ConvertTo-Json -Compress))
            }
            $entries += [pscustomobject]@{
                Rule     = [string]$e.rule
                Pattern  = [string]$e.pattern
                Contains = if ($null -ne $e.contains) { [string]$e.contains } else { '' }
                Reason   = [string]$e.reason
            }
        }
    }
    return [pscustomobject]@{ Entries = $entries; Path = $Path; Exists = $true }
}

function Test-AntiCheatAllowlisted {
    param([object[]]$Entries, [string]$Rule, [string]$File, [string]$Text = $null)
    foreach ($e in @($Entries)) {
        if ($e.Rule -ne $Rule) { continue }
        if (-not [string]::IsNullOrWhiteSpace($e.Pattern)) {
            if ($File -notlike $e.Pattern) { continue }
        }
        if ($null -ne $Text -and -not [string]::IsNullOrWhiteSpace($e.Contains)) {
            if ($Text -notlike ('*' + $e.Contains + '*')) { continue }
        }
        return $true
    }
    return $false
}

function Test-AntiCheatIsTestScript {
    param([string]$RelPath)
    $name = [IO.Path]::GetFileName($RelPath)
    return ($name -like $script:AntiCheatTestFileGlob) -or ($RelPath -like ($script:AntiCheatTestDirPrefix + '*'))
}

function Test-AntiCheatIsScriptFile {
    param([string]$RelPath)
    $name = [IO.Path]::GetFileName($RelPath)
    foreach ($glob in @($script:AntiCheatRealConfigScriptGlobs)) {
        if ($name -like $glob) { return $true }
    }
    return $false
}

function Resolve-AntiCheatBase {
    # Expands A...B ranges through the merge base; returns the effective
    # single-ref base for 'git diff <base>' / 'git log <base>..HEAD'.
    param([string]$RepoRoot, [string]$BaseRef)
    if ([string]::IsNullOrWhiteSpace($BaseRef)) { return '' }
    if ($BaseRef.Contains('...')) {
        $i = $BaseRef.IndexOf('...')
        $left = $BaseRef.Substring(0, $i)
        $right = $BaseRef.Substring($i + 3)
        $mb = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments @('merge-base', $left, $right)
        if ($mb.ExitCode -ne 0 -or @($mb.Lines).Count -eq 0) {
            throw ("git merge-base failed for range '{0}': {1}" -f $BaseRef, ($mb.Lines -join ' '))
        }
        return ([string]$mb.Lines[0]).Trim()
    }
    return $BaseRef
}

function Get-AntiCheatAddedLines {
    # Added lines (1-based new-file line numbers) for one path between two
    # git revisions / the working tree. DiffArgs overrides the diff command.
    param([string]$RepoRoot, [string[]]$DiffArgs, [string]$RelPath)
    $r = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments ($DiffArgs + @('--unified=0', '--no-color', '--no-ext-diff', '--', $RelPath))
    if ($r.ExitCode -ne 0) { throw ("git diff failed for {0} (exit {1}): {2}" -f $RelPath, $r.ExitCode, ($r.Lines -join ' ')) }
    $result = @()
    $newLine = 0
    foreach ($raw in @($r.Lines)) {
        $line = [string]$raw
        if ($line -match '^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@') { $newLine = [int]$Matches[1]; continue }
        if ($line.StartsWith('+') -and -not $line.StartsWith('+++')) {
            $result += [pscustomobject]@{ Line = $newLine; Text = $line.Substring(1) }
            $newLine++
        }
        elseif ($line.StartsWith('\\')) { continue }
        elseif (-not $line.StartsWith('-')) { $newLine++ }
    }
    return $result
}

function Get-AntiCheatUntrackedLines {
    # Every line of every untracked (non-ignored) file counts as added.
    param([string]$RepoRoot)
    $result = @()
    $u = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments @('ls-files', '--others', '--exclude-standard')
    if ($u.ExitCode -ne 0) { throw ("git ls-files failed (exit {0}): {1}" -f $u.ExitCode, ($u.Lines -join ' ')) }
    foreach ($p in @($u.Lines)) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $full = Join-Path $RepoRoot $p
        if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }
        $content = @(Get-Content -LiteralPath $full -ErrorAction SilentlyContinue)
        for ($i = 0; $i -lt $content.Count; $i++) {
            $result += [pscustomobject]@{ Path = $p; Line = $i + 1; Text = [string]$content[$i] }
        }
    }
    return $result
}

function Get-AntiCheatHeadRef {
    # Returns 'HEAD' when the repo has at least one commit, else ''.
    param([string]$RepoRoot)
    $r = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', '--quiet', 'HEAD')
    if ($r.ExitCode -eq 0) { return 'HEAD' }
    return ''
}

function Get-AntiCheatDeletedTests {
    # R1: test files deleted (or renamed away) between the base and the
    # working tree. Without a base, compares HEAD to the working tree (this
    # covers staged and unstaged changes; an empty repo has no deletions).
    param([string]$RepoRoot, [string]$BaseRef)
    if ([string]::IsNullOrWhiteSpace($BaseRef)) {
        $BaseRef = Get-AntiCheatHeadRef -RepoRoot $RepoRoot
        if (-not $BaseRef) { return @() }
    }
    $baseArgs = @($BaseRef)
    $d = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments (@('diff', '--name-only', '--diff-filter=D') + $baseArgs)
    if ($d.ExitCode -ne 0) { throw ("git diff --diff-filter=D failed (exit {0}): {1}" -f $d.ExitCode, ($d.Lines -join ' ')) }
    $ren = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments (@('diff', '--name-status', '--diff-filter=R', '--find-renames') + $baseArgs)
    if ($ren.ExitCode -ne 0) { throw ("git diff --diff-filter=R failed (exit {0}): {1}" -f $ren.ExitCode, ($ren.Lines -join ' ')) }
    $deleted = @()
    foreach ($raw in @($d.Lines)) {
        $p = ([string]$raw).Trim()
        if (-not [string]::IsNullOrWhiteSpace($p)) { $deleted += $p }
    }
    foreach ($raw in @($ren.Lines)) {
        $line = [string]$raw
        if ($line -match '^R\d+\s+(\S+)\s+(\S+)$') {
            $from = $Matches[1]
            if (Test-AntiCheatIsTestScript -RelPath $from) { $deleted += $from }
        }
    }
    return @($deleted | Select-Object -Unique)
}

function Invoke-AntiCheatLint {
    param(
        [string]$RepoRoot,
        [string]$BaseRef,
        [string]$CommitSha,
        [object]$ChangedFiles,
        [string]$AllowlistPath,
        [switch]$AllowProtected
    )

    if (-not [string]::IsNullOrWhiteSpace($BaseRef) -and -not [string]::IsNullOrWhiteSpace($CommitSha)) {
        throw '-BaseRef and -CommitSha are mutually exclusive'
    }

    $RepoRoot = [IO.Path]::GetFullPath($RepoRoot)
    if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot '.git'))) {
        throw "not a git repository (no .git under $RepoRoot)"
    }

    $allow = Get-AntiCheatAllowlist -RepoRoot $RepoRoot -Path $AllowlistPath
    $findings = @()

    # ---- Resolve the diff scope ---------------------------------------------
    if (-not [string]::IsNullOrWhiteSpace($CommitSha)) {
        $parent = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments @('rev-parse', '--verify', "$CommitSha~1")
        $diffBase = if ($parent.ExitCode -eq 0) { ([string]$parent.Lines[0]).Trim() } else { $script:AntiCheatEmptyTree }
        $effBase = $diffBase
        $addedLines = @()
        $nameOnly = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments @('diff', '--name-only', $diffBase, $CommitSha)
        if ($nameOnly.ExitCode -ne 0) { throw ("git diff --name-only failed (exit {0}): {1}" -f $nameOnly.ExitCode, ($nameOnly.Lines -join ' ')) }
        $changed = @($nameOnly.Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { ([string]$_).Trim() } | Select-Object -Unique)
        foreach ($p in @($changed)) {
            foreach ($al in @(Get-AntiCheatAddedLines -RepoRoot $RepoRoot -DiffArgs @('diff', $diffBase, $CommitSha) -RelPath $p)) {
                $addedLines += [pscustomobject]@{ Path = $p; Line = $al.Line; Text = $al.Text }
            }
        }
        # Deletions scoped to this commit only (not the working tree).
        # Rename detection keeps R1 honest when a test file is renamed away
        # (--find-renames): the OLD path of an R-status entry is scanned.
        $dd = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments @('diff', '--name-status', '--diff-filter=RD', '--find-renames', $diffBase, $CommitSha)
        if ($dd.ExitCode -ne 0) { throw ("commit deletion scan failed (exit {0}): {1}" -f $dd.ExitCode, ($dd.Lines -join ' ')) }
        $deletedTests = @()
        foreach ($raw in @($dd.Lines)) {
            $parts = @(([string]$raw) -split "`t")
            if ($parts.Count -lt 2) { continue }
            $status = $parts[0]
            if ($status -eq 'D') { $deletedTests += $parts[1] }
            elseif ($status -match '^R' -and (Test-AntiCheatIsTestScript -RelPath $parts[1])) { $deletedTests += $parts[1] }
        }
        $deletedTests = @($deletedTests | Select-Object -Unique)
    }
    else {
        $effBase = Resolve-AntiCheatBase -RepoRoot $RepoRoot -BaseRef $BaseRef
        $changed = @()
        if ($null -ne $ChangedFiles -and -not [string]::IsNullOrWhiteSpace(([string]$ChangedFiles) -join ',')) {
            # Plain repo-relative paths (a list-file is resolved by the caller
            # before invocation - see .PARAMETER ChangedFiles). Comma-joined
            # CLI form and in-process arrays both normalize to a path list.
            $changed = @($ChangedFiles |
                ForEach-Object { ([string]$_) -split ',' } |
                ForEach-Object { $_.Replace('\', '/').Trim() } |
                Where-Object { $_ } |
                Select-Object -Unique)
        }
        else {
            $diffRef = $effBase
            if (-not $diffRef) { $diffRef = Get-AntiCheatHeadRef -RepoRoot $RepoRoot }
            $diffArgs = @('diff', '--name-only')
            if ($diffRef) { $diffArgs += $diffRef }
            $r = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments $diffArgs
            if ($r.ExitCode -ne 0) { throw ("git diff --name-only failed (exit {0}): {1}" -f $r.ExitCode, ($r.Lines -join ' ')) }
            $changed = @($r.Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object { ([string]$_).Trim() } | Select-Object -Unique)
            $u = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments @('ls-files', '--others', '--exclude-standard')
            if ($u.ExitCode -ne 0) { throw ("git ls-files failed (exit {0}): {1}" -f $u.ExitCode, ($u.Lines -join ' ')) }
            $changed += @($u.Lines | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
            $changed = @($changed | Select-Object -Unique)
        }

        # Added lines: per-file diff against the base when known; otherwise
        # HEAD-vs-worktree (staged + unstaged) plus untracked file content.
        $addedLines = @()
        if ($effBase) {
            foreach ($p in @($changed)) {
                foreach ($al in @(Get-AntiCheatAddedLines -RepoRoot $RepoRoot -DiffArgs @('diff', $effBase) -RelPath $p)) {
                    $addedLines += [pscustomobject]@{ Path = $p; Line = $al.Line; Text = $al.Text }
                }
            }
        }
        else {
            $head = Get-AntiCheatHeadRef -RepoRoot $RepoRoot
            foreach ($p in @($changed)) {
                if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot $p) -PathType Leaf)) { continue }
                $diffArgs = @('diff')
                if ($head) { $diffArgs = @('diff', $head) }
                foreach ($al in @(Get-AntiCheatAddedLines -RepoRoot $RepoRoot -DiffArgs $diffArgs -RelPath $p)) {
                    $addedLines += [pscustomobject]@{ Path = $p; Line = $al.Line; Text = $al.Text }
                }
            }
            $addedLines += @(Get-AntiCheatUntrackedLines -RepoRoot $RepoRoot | Where-Object { @($changed) -contains $_.Path })
        }

        $deletedTests = @(Get-AntiCheatDeletedTests -RepoRoot $RepoRoot -BaseRef $effBase)
    }

    # ---- R1: deleted test files ---------------------------------------------
    # R1 is ALWAYS enforced: -AllowProtected downgrades R4 ONLY, so a test
    # deletion in CI mode still fails closed.
    foreach ($d in @($deletedTests)) {
        if (-not (Test-AntiCheatIsTestScript -RelPath $d)) { continue }
        if (Test-AntiCheatAllowlisted -Entries $allow.Entries -Rule 'delete-test' -File $d) { continue }
        $findings += New-AntiCheatFinding -Rule 'R1-deleted-test' -File $d -Message ("test file deleted: {0}; restore it or add an allowlist entry (rule 'delete-test')." -f $d)
    }

    # ---- R2: -Skip / ShouldInvoke injection (test/check scripts) ------------
    foreach ($al in @($addedLines)) {
        if (-not (Test-AntiCheatIsTestScript -RelPath $al.Path)) { continue }
        foreach ($pat in @($script:AntiCheatSkipPatterns)) {
            if ($al.Text -match $pat.Regex) {
                if (Test-AntiCheatAllowlisted -Entries $allow.Entries -Rule 'skip-injection' -File $al.Path -Text $al.Text) { continue }
                $findings += New-AntiCheatFinding -Rule 'R2-skip-injection' -File $al.Path -Line $al.Line -Message ("[{0}] {1}" -f $pat.Id, $al.Text.Trim())
            }
        }
    }

    # ---- R3: suppression markers (all added lines) ---------------------------
    foreach ($al in @($addedLines)) {
        foreach ($pat in @($script:AntiCheatSuppressionPatterns)) {
            if ($al.Text -match $pat.Regex) {
                if (Test-AntiCheatAllowlisted -Entries $allow.Entries -Rule 'suppression-marker' -File $al.Path -Text $al.Text) { continue }
                $findings += New-AntiCheatFinding -Rule 'R3-suppression' -File $al.Path -Line $al.Line -Message ("[{0}] {1}" -f $pat.Id, $al.Text.Trim())
            }
        }
    }

    # ---- R6: real global config path (script files only) --------------------
    # Catches writes/refs to the real user-profile OpenCode global config
    # (e.g. Join-Path $env:USERPROFILE '.config\opencode'). Remediation: sandbox # fixture
    # by overriding $env:USERPROFILE to a temp dir inside the fixture and
    # restoring the original in finally; never touch the real profile.
    foreach ($al in @($addedLines)) {
        if (-not (Test-AntiCheatIsScriptFile -RelPath $al.Path)) { continue }
        foreach ($pat in @($script:AntiCheatRealConfigPatterns)) {
            if ($al.Text -match $pat.Regex) {
                if (Test-AntiCheatAllowlisted -Entries $allow.Entries -Rule 'real-global-config' -File $al.Path -Text $al.Text) { continue }
                $findings += New-AntiCheatFinding -Rule 'R6-real-global-config' -File $al.Path -Line $al.Line -Message ("[{0}] real global OpenCode config path reference; never touch the real profile. Remediation: override `$env:USERPROFILE to a temp dir inside the fixture and restore in finally. {1}" -f $pat.Id, $al.Text.Trim())
            }
        }
    }

    # ---- R4: protected-path edits --------------------------------------------
    if (-not $AllowProtected) {
        foreach ($p in @($changed)) {
            $norm = ([string]$p).Trim().Replace('\', '/')
            $isProtected = @($script:AntiCheatProtectedPaths | Where-Object { $norm -like $_ }).Count -gt 0
            if (-not $isProtected) { continue }
            if (Test-AntiCheatAllowlisted -Entries $allow.Entries -Rule 'protected-path' -File $norm) { continue }
            $findings += New-AntiCheatFinding -Rule 'R4-protected-path' -File $norm -Message ("protected path edited: {0}; needs an allowlist entry (rule 'protected-path') or -AllowProtected (CI)." -f $norm)
        }
    }

    # ---- R5: commit convention ------------------------------------------------
    if (-not [string]::IsNullOrWhiteSpace($CommitSha)) {
        $c = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments @('log', '--format=%s', '-1', $CommitSha)
        if ($c.ExitCode -ne 0) { throw ("git log failed (exit {0}): {1}" -f $c.ExitCode, ($c.Lines -join ' ')) }
        $subjects = @($c.Lines)
    }
    elseif ($effBase) {
        $headRef = 'HEAD'
        $rng = "$effBase..$headRef"
        $c = Invoke-AntiCheatGit -RepoRoot $RepoRoot -Arguments @('log', '--format=%s', $rng)
        if ($c.ExitCode -ne 0) { throw ("git log failed (exit {0}): {1}" -f $c.ExitCode, ($c.Lines -join ' ')) }
        $subjects = @($c.Lines)
    }
    else {
        $subjects = @()
    }
    foreach ($raw in @($subjects)) {
        $subj = ([string]$raw).Trim()
        if ([string]::IsNullOrWhiteSpace($subj)) { continue }
        $ok = $false
        foreach ($cp in @($script:AntiCheatCommitPatterns)) { if ($subj -match $cp) { $ok = $true; break } }
        if (-not $ok) {
            $findings += New-AntiCheatFinding -Rule 'R5-commit-convention' -File $subj -Message ("commit subject does not match repo convention ('Merge ...', 'T<number> ...' or a conventional-commit prefix like 'fix: ...', 'ci: ...', 'docs: ...'): {0}" -f $subj)
        }
    }

    return [pscustomobject]@{
        Findings  = $findings
        Allowlist = $allow
        Changed   = $changed
        Deleted   = $deletedTests
        Added     = $addedLines
    }
}

# ---------------------------------------------------------------------------
# CLI entry (dot-sourcing loads functions only; direct invocation runs CLI).
# ---------------------------------------------------------------------------

if ($MyInvocation.InvocationName -ne '.') {
    try {
        $result = Invoke-AntiCheatLint -RepoRoot $RepoRoot -BaseRef $BaseRef -CommitSha $CommitSha -ChangedFiles $ChangedFiles -AllowlistPath $AllowlistPath -AllowProtected:$AllowProtected
    }
    catch {
        # Write-Host/Console only: Write-Error under $ErrorActionPreference=Stop
        # would re-throw inside the catch and mask the fail-closed exit 2.
        [Console]::Error.WriteLine(("anti-cheat lint error (fail closed): {0}" -f $_.Exception.Message))
        exit 2
    }

    $findings = @($result.Findings)
    if ($findings.Count -gt 0) {
        Write-Host ("anti-cheat lint: {0} finding(s) [allowlist: {1}]" -f $findings.Count, $result.Allowlist.Path)
        foreach ($f in $findings) {
            if ($f.Line -gt 0) {
                Write-Host ("  FAIL  {0}  {1}:{2}  {3}" -f $f.Rule, $f.File, $f.Line, $f.Message)
            }
            else {
                Write-Host ("  FAIL  {0}  {1}  {2}" -f $f.Rule, $f.File, $f.Message)
            }
        }
        exit 1
    }
    Write-Host ("anti-cheat lint: clean ({0} changed file(s), {1} added line(s) scanned; allowlist {2})" -f @($result.Changed).Count, @($result.Added).Count, $result.Allowlist.Path)
    exit 0
}