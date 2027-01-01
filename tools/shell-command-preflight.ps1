#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministic (zero-inference) pre-send shell command preflight guard.

.DESCRIPTION
    Evaluates a shell command string BEFORE it is sent to the shell, with no
    inference (D-255; T1141 / #1161). Two deterministic stages:

      1. Opaque scanner emulation - flags the constructs the OpenCode portable
         shell scanner cannot analyze:
           - characters in [U+2013-U+2015, U+2018-U+201E, U+0085, U+FEFF, NUL]
           - trailing '|' / '||' / '&&' chain operators
           - bare statement blocks ('for/foreach/if/while/switch (...) { ... }',
             'try { ... }', 'do { ... } while (...)') followed by '|', '||' or '&&'
           - bracket/brace/paren nesting depth > 32
           - command length > 65536
           - unterminated quotes / unmatched braces, brackets or parens
      2. Project shell deny globs - reads the shell/deny permissions from the
         project opencode.json and evaluates each ';'/'&'/'|' (and newline)
         sub-command with the same '^...$' case-insensitive regex semantics
         ('*' -> '.*'). One matching sub-command denies the whole call.

    Every finding carries a file:line:col-style offset, the matched opaque
    class or deny glob, and a deterministic rewrite hint (ASCII-only rewrite,
    'gh api repos/<owner>/<repo>/pulls/<n>/merge -X PUT', ...). Output is
    ASCII-only and bounded by -MaxFindings.

    Exit codes: 0 = clean, 1 = violation, 2 = usage/IO error.

    Dot-source to reuse the checks without running the CLI:
        . ./tools/shell-command-preflight.ps1
        Test-ShellCommandPreflight -Command 'Get-ChildItem tools'

    Limits and workarounds: docs/workflow/shell-permission-preflight.md.
#>
[CmdletBinding()]
param(
    [string]$Command,
    [string]$CommandFile,
    [string]$ConfigPath,
    [int]$MaxFindings = 50
)

$script:ShellPreflightLengthLimit = 65536
$script:ShellPreflightDepthLimit = 32

function Test-OpaqueCharCode {
    <#
    .SYNOPSIS
        True when a UTF-16 code unit is in the opaque scanner character class.
    #>
    param([int]$Code)
    if ($Code -eq 0 -or $Code -eq 0x85 -or $Code -eq 0xFEFF) { return $true }
    if ($Code -ge 0x2013 -and $Code -le 0x2015) { return $true }
    if ($Code -ge 0x2018 -and $Code -le 0x201E) { return $true }
    return $false
}

function Get-OpaqueCharInfo {
    <#
    .SYNOPSIS
        Deterministic name and ASCII-only rewrite hint for an opaque char.
    #>
    param([int]$Code)
    switch ($Code) {
        0x2013 { return @{ Name = 'en dash'; Hint = "ASCII-only rewrite: replace U+2013 (en dash) with '-' (ASCII hyphen)" } }
        0x2014 { return @{ Name = 'em dash'; Hint = "ASCII-only rewrite: replace U+2014 (em dash) with '-' (ASCII hyphen)" } }
        0x2015 { return @{ Name = 'horizontal bar'; Hint = "ASCII-only rewrite: replace U+2015 (horizontal bar) with '-' (ASCII hyphen)" } }
        0x2018 { return @{ Name = 'left single quotation mark'; Hint = "ASCII-only rewrite: replace U+2018 (curly quote) with ASCII apostrophe (0x27)" } }
        0x2019 { return @{ Name = 'right single quotation mark'; Hint = "ASCII-only rewrite: replace U+2019 (curly quote) with ASCII apostrophe (0x27)" } }
        0x201A { return @{ Name = 'single low-9 quotation mark'; Hint = "ASCII-only rewrite: replace U+201A with ASCII comma (0x2C)" } }
        0x201B { return @{ Name = 'single high-reversed-9 quotation mark'; Hint = "ASCII-only rewrite: replace U+201B with ASCII apostrophe (0x27)" } }
        0x201C { return @{ Name = 'left double quotation mark'; Hint = "ASCII-only rewrite: replace U+201C (curly quote) with ASCII double quote (0x22)" } }
        0x201D { return @{ Name = 'right double quotation mark'; Hint = "ASCII-only rewrite: replace U+201D (curly quote) with ASCII double quote (0x22)" } }
        0x201E { return @{ Name = 'double low-9 quotation mark'; Hint = "ASCII-only rewrite: replace U+201E (curly quote) with ASCII double quote (0x22)" } }
        0x0085 { return @{ Name = 'next line control character'; Hint = 'ASCII-only rewrite: remove U+0085; use an ASCII newline or a space' } }
        0xFEFF { return @{ Name = 'byte order mark'; Hint = 'ASCII-only rewrite: remove U+FEFF (BOM); save the command as UTF-8 without BOM' } }
        0x0000 { return @{ Name = 'NUL control character'; Hint = 'ASCII-only rewrite: remove the NUL (0x00) character' } }
        default { return @{ Name = 'opaque character'; Hint = 'ASCII-only rewrite: replace the character with plain ASCII text' } }
    }
}

function Get-ShellTextLineStarts {
    <#
    .SYNOPSIS
        Offsets where each line of the text starts (index 0 is line 1).
    #>
    param([AllowEmptyString()][string]$Text)
    $starts = New-Object 'System.Collections.Generic.List[int]'
    $starts.Add(0)
    $chars = $Text.ToCharArray()
    for ($i = 0; $i -lt $chars.Length; $i++) {
        if ($chars[$i] -eq "`n") { $starts.Add($i + 1) }
    }
    return ,$starts
}

function Get-ShellTextLineColumn {
    <#
    .SYNOPSIS
        1-based line and column for a character offset.
    #>
    param([object]$LineStarts, [int]$Offset)
    if ($Offset -lt 0) { $Offset = 0 }
    $lo = 0
    $hi = $LineStarts.Count - 1
    $line = 1
    while ($lo -le $hi) {
        $mid = [int][Math]::Floor(($lo + $hi) / 2)
        if ($LineStarts[$mid] -le $Offset) { $line = $mid + 1; $lo = $mid + 1 } else { $hi = $mid - 1 }
    }
    $col = ($Offset - $LineStarts[$line - 1]) + 1
    return @{ Line = $line; Column = $col }
}

function Get-ShellStructuralScan {
    <#
    .SYNOPSIS
        Single-pass quote/mask/nesting scan of a command string.

    .DESCRIPTION
        Returns the quoted-position mask plus the first unterminated quote,
        unmatched/mismatched closing delimiter, remaining open delimiter and
        maximum nesting depth. PowerShell single quotes ('') and double quotes
        ('""' and backtick escape) are honored. '#' comments at a token
        boundary are skipped to the end of the line. Here-string literals
        (@'...'@ / @"..."@) are masked as a whole so apostrophes, braces or
        pipes in their bodies are never analyzed as code.
    #>
    param([AllowEmptyString()][string]$Text)
    $n = $Text.Length
    $mask = New-Object 'bool[]' $n
    $chars = $Text.ToCharArray()
    $inSingle = $false
    $inDouble = $false
    $singleStart = -1
    $doubleStart = -1
    $inComment = $false
    $stackChars = New-Object 'System.Collections.Generic.List[char]'
    $stackOffsets = New-Object 'System.Collections.Generic.List[int]'
    $maxDepth = 0
    $maxDepthOffset = -1
    $unmatched = $null
    $unterminated = $null
    $i = 0
    while ($i -lt $n) {
        $ch = $chars[$i]
        if ($inSingle) {
            $mask[$i] = $true
            if ($ch -eq [char]39) {
                if (($i + 1) -lt $n -and $chars[$i + 1] -eq [char]39) { $mask[$i + 1] = $true; $i += 2; continue }
                $inSingle = $false
                $singleStart = -1
            }
            $i++
            continue
        }
        if ($inDouble) {
            $mask[$i] = $true
            if ($ch -eq [char]96) {
                if (($i + 1) -lt $n) { $mask[$i + 1] = $true; $i += 2; continue }
                $i++
                continue
            }
            if ($ch -eq [char]34) {
                if (($i + 1) -lt $n -and $chars[$i + 1] -eq [char]34) { $mask[$i + 1] = $true; $i += 2; continue }
                $inDouble = $false
                $doubleStart = -1
            }
            $i++
            continue
        }
        if ($inComment) {
            $mask[$i] = $true
            if ($ch -eq "`n") { $inComment = $false }
            $i++
            continue
        }
        if ($ch -eq [char]64 -and ($i + 2) -lt $n -and ($chars[$i + 1] -eq [char]39 -or $chars[$i + 1] -eq [char]34) -and ($chars[$i + 2] -eq "`n" -or $chars[$i + 2] -eq "`r")) {
            # PowerShell here-string: '@ or @" opens and the line must end; the
            # matching '@ / "@ terminator sits at the start of a later line.
            # Mask the whole literal so body apostrophes/braces/pipes stay inert.
            $hsQuote = $chars[$i + 1]
            $hsLineEnd = $i + 2
            while ($hsLineEnd -lt $n -and $chars[$hsLineEnd] -ne "`n") { $hsLineEnd++ }
            $hsTerm = -1
            if ($hsLineEnd -lt $n) {
                $cand = $hsLineEnd + 1
                while ($cand -lt $n) {
                    if ($chars[$cand] -eq $hsQuote -and ($cand + 1) -lt $n -and $chars[$cand + 1] -eq [char]64) { $hsTerm = $cand; break }
                    while ($cand -lt $n -and $chars[$cand] -ne "`n") { $cand++ }
                    if ($cand -lt $n) { $cand++ }
                }
            }
            if ($hsTerm -ge 0) {
                $hsEnd = $hsTerm + 2
                for ($k = $i; $k -lt $hsEnd; $k++) { $mask[$k] = $true }
                $i = $hsEnd
                continue
            }
            if ($null -eq $unterminated) {
                if ($hsQuote -eq [char]39) { $unterminated = @{ Offset = $i; Message = 'unterminated single-quoted here-string' } }
                else { $unterminated = @{ Offset = $i; Message = 'unterminated double-quoted here-string' } }
            }
            for ($k = $i; $k -lt $n; $k++) { $mask[$k] = $true }
            $i = $n
            continue
        }
        if ($ch -eq [char]39) { $inSingle = $true; $singleStart = $i; $mask[$i] = $true; $i++; continue }
        if ($ch -eq [char]34) { $inDouble = $true; $doubleStart = $i; $mask[$i] = $true; $i++; continue }
        if ($ch -eq [char]35) {
            $atBoundary = $false
            if ($i -eq 0) { $atBoundary = $true }
            else {
                $prev = $chars[$i - 1]
                if ($prev -eq [char]32 -or $prev -eq "`t" -or $prev -eq "`n" -or $prev -eq "`r" -or $prev -eq ';' -or $prev -eq '&' -or $prev -eq '|' -or $prev -eq '(' -or $prev -eq '{') { $atBoundary = $true }
            }
            if ($atBoundary) { $inComment = $true; $mask[$i] = $true; $i++; continue }
        }
        if ($ch -eq '(' -or $ch -eq '[' -or $ch -eq '{') {
            $stackChars.Add($ch)
            $stackOffsets.Add($i)
            if ($stackChars.Count -gt $maxDepth) {
                $maxDepth = $stackChars.Count
                if ($maxDepth -gt $script:ShellPreflightDepthLimit -and $maxDepthOffset -lt 0) { $maxDepthOffset = $i }
            }
            $i++
            continue
        }
        if ($ch -eq ')' -or $ch -eq ']' -or $ch -eq '}') {
            $want = [char]'('
            if ($ch -eq ']') { $want = [char]'[' }
            elseif ($ch -eq '}') { $want = [char]'{' }
            if ($stackChars.Count -eq 0) {
                if ($null -eq $unmatched) {
                    $unmatched = @{ Offset = $i; Message = ("unmatched closing '{0}'" -f $ch) }
                }
            }
            else {
                $top = $stackChars[$stackChars.Count - 1]
                if ($top -ne $want) {
                    if ($null -eq $unmatched) {
                        $unmatched = @{ Offset = $i; Message = ("mismatched closing '{0}' (innermost open delimiter is '{1}')" -f $ch, $top) }
                    }
                }
                $stackChars.RemoveAt($stackChars.Count - 1)
                $stackOffsets.RemoveAt($stackOffsets.Count - 1)
            }
            $i++
            continue
        }
        $i++
    }
    if ($null -eq $unterminated -and $inSingle -and $singleStart -ge 0) {
        $unterminated = @{ Offset = $singleStart; Message = 'unterminated single-quoted string' }
    }
    elseif ($null -eq $unterminated -and $inDouble -and $doubleStart -ge 0) {
        $unterminated = @{ Offset = $doubleStart; Message = 'unterminated double-quoted string' }
    }
    $openDelimiter = $null
    if ($stackChars.Count -gt 0) {
        $first = $stackChars[0]
        $openDelimiter = @{ Offset = $stackOffsets[0]; Message = ("unmatched opening '{0}' (still open at end of command)" -f $first) }
    }
    return @{
        Mask           = $mask
        MaxDepth       = $maxDepth
        MaxDepthOffset = $maxDepthOffset
        Unterminated   = $unterminated
        Unmatched      = $unmatched
        OpenDelimiter  = $openDelimiter
    }
}

function Find-BareBlockPipelines {
    <#
    .SYNOPSIS
        Offsets of bare statement blocks followed by '|', '||' or '&&'.

    .DESCRIPTION
        A statement block whose end is followed by a chain operator (without an
        '& { ... }' wrapper or subexpression) cannot be analyzed by the
        portable shell scanner. Scans outside quoted/comment/here-string
        positions (Mask).

        Statement forms: 'for/foreach/if/while/switch (...) { ... }',
        'try { ... }' and 'do { ... } while (...)'. Paren keywords must be
        followed by a parenthesized condition, so the 'ForEach-Object' cmdlet
        and the 'foreach' pipeline alias are never reported. Whitespace
        (including newlines) may separate ')' from '{' and the block from the
        operator, and trailing 'else'/'elseif'/'catch'/'finally' clauses are
        followed to their block. Each hit is a hashtable: Offset, Keyword,
        Operator.
    #>
    param([AllowEmptyString()][string]$Text, [bool[]]$Mask)
    $hits = New-Object 'System.Collections.Generic.List[object]'
    $n = $Text.Length
    if ($n -eq 0) { return ,$hits }
    $rx = New-Object System.Text.RegularExpressions.Regex('\b(?:for|foreach|if|while|switch)\b(?=\s*(?:-\w+\s+)*\()|\b(?:try|do)\b(?=\s*\{)', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $rxTail = New-Object System.Text.RegularExpressions.Regex('^(?:elseif|else|catch|finally)\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    $rxWhile = New-Object System.Text.RegularExpressions.Regex('^while\b', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    foreach ($m in $rx.Matches($Text)) {
        $start = $m.Index
        if ($start -lt $Mask.Length -and $Mask[$start]) { continue }
        $kw = $m.Value.ToLowerInvariant()
        $j = $start + $m.Length
        while ($j -lt $n -and ($Text[$j] -eq [char]32 -or $Text[$j] -eq "`t" -or $Text[$j] -eq "`n" -or $Text[$j] -eq "`r")) { $j++ }
        $braceStart = -1
        if ($kw -eq 'try' -or $kw -eq 'do') {
            if ($j -lt $n -and -not $Mask[$j] -and $Text[$j] -eq '{') { $braceStart = $j }
        }
        else {
            # Skip optional -Parameter tokens (e.g. 'switch -Regex (...)').
            while ($j -lt $n -and -not $Mask[$j] -and $Text[$j] -eq '-') {
                $j++
                while ($j -lt $n -and -not $Mask[$j] -and $Text[$j] -ne '(' -and $Text[$j] -ne [char]32 -and $Text[$j] -ne "`t" -and $Text[$j] -ne "`n" -and $Text[$j] -ne "`r") { $j++ }
                while ($j -lt $n -and ($Text[$j] -eq [char]32 -or $Text[$j] -eq "`t" -or $Text[$j] -eq "`n" -or $Text[$j] -eq "`r")) { $j++ }
            }
            if ($j -lt $n -and -not $Mask[$j] -and $Text[$j] -eq '(') {
                $paren = 0
                while ($j -lt $n) {
                    $c = $Text[$j]
                    if ($Mask[$j]) { $j++; continue }
                    if ($c -eq '(') { $paren++; $j++; continue }
                    if ($c -eq ')') { if ($paren -gt 0) { $paren-- }; $j++; continue }
                    if ($paren -eq 0) {
                        if ($c -eq '{') { $braceStart = $j; break }
                        if ($c -eq '}' -or $c -eq '|' -or $c -eq ';' -or $c -eq '&') { break }
                    }
                    $j++
                }
            }
        }
        if ($braceStart -lt 0) { continue }
        $blockStart = $braceStart
        while ($blockStart -ge 0) {
            $depth = 0
            $k = $blockStart
            $braceEnd = -1
            while ($k -lt $n) {
                $c = $Text[$k]
                if (-not $Mask[$k]) {
                    if ($c -eq '{') { $depth++ }
                    elseif ($c -eq '}') {
                        $depth--
                        if ($depth -le 0) { $braceEnd = $k; break }
                    }
                }
                $k++
            }
            if ($braceEnd -lt 0) { break }
            $p = $braceEnd + 1
            while ($p -lt $n -and ($Text[$p] -eq [char]32 -or $Text[$p] -eq "`t" -or $Text[$p] -eq "`n" -or $Text[$p] -eq "`r")) { $p++ }
            $op = ''
            if ($p -lt $n -and -not $Mask[$p]) {
                if ($Text[$p] -eq '|') {
                    if (($p + 1) -lt $n -and $Text[$p + 1] -eq '|' -and -not $Mask[$p + 1]) { $op = '||' } else { $op = '|' }
                }
                elseif ($Text[$p] -eq '&' -and ($p + 1) -lt $n -and $Text[$p + 1] -eq '&' -and -not $Mask[$p + 1]) { $op = '&&' }
            }
            if ($op.Length -gt 0) {
                $hits.Add(@{ Offset = $start; Keyword = $kw; Operator = $op })
                break
            }
            if ($p -ge $n -or $Mask[$p]) { break }
            $tailWhile = $rxWhile.Match($Text.Substring($p))
            if ($tailWhile.Success) {
                # do { ... } while (cond) [op]
                $q = $p + $tailWhile.Length
                while ($q -lt $n -and ($Text[$q] -eq [char]32 -or $Text[$q] -eq "`t" -or $Text[$q] -eq "`n" -or $Text[$q] -eq "`r")) { $q++ }
                if ($q -ge $n -or $Mask[$q] -or $Text[$q] -ne '(') { break }
                $wp = 0
                $closed = $false
                while ($q -lt $n) {
                    $c = $Text[$q]
                    if ($Mask[$q]) { $q++; continue }
                    if ($c -eq '(') { $wp++; $q++; continue }
                    if ($c -eq ')') { $wp--; $q++; if ($wp -le 0) { $closed = $true; break }; continue }
                    $q++
                }
                if (-not $closed) { break }
                while ($q -lt $n -and ($Text[$q] -eq [char]32 -or $Text[$q] -eq "`t" -or $Text[$q] -eq "`n" -or $Text[$q] -eq "`r")) { $q++ }
                $op2 = ''
                if ($q -lt $n -and -not $Mask[$q]) {
                    if ($Text[$q] -eq '|') {
                        if (($q + 1) -lt $n -and $Text[$q + 1] -eq '|' -and -not $Mask[$q + 1]) { $op2 = '||' } else { $op2 = '|' }
                    }
                    elseif ($Text[$q] -eq '&' -and ($q + 1) -lt $n -and $Text[$q + 1] -eq '&' -and -not $Mask[$q + 1]) { $op2 = '&&' }
                }
                if ($op2.Length -gt 0) {
                    $hits.Add(@{ Offset = $start; Keyword = $kw; Operator = $op2 })
                }
                break
            }
            $tail = $rxTail.Match($Text.Substring($p))
            if (-not $tail.Success) { break }
            $q = $p + $tail.Length
            $cp = 0
            $nextBrace = -1
            while ($q -lt $n) {
                $c = $Text[$q]
                if ($Mask[$q]) { $q++; continue }
                if ($c -eq '(') { $cp++; $q++; continue }
                if ($c -eq ')') { if ($cp -gt 0) { $cp-- }; $q++; continue }
                if ($cp -eq 0) {
                    if ($c -eq '{') { $nextBrace = $q; break }
                    if ($c -eq '}' -or $c -eq '|' -or $c -eq ';' -or $c -eq '&') { break }
                }
                $q++
            }
            if ($nextBrace -lt 0) { break }
            $blockStart = $nextBrace
        }
    }
    return ,$hits
}

function Get-ShellSubCommands {
    <#
    .SYNOPSIS
        Split a command into ';'/'&'/'|'/newline sub-commands with offsets.

    .DESCRIPTION
        Mirrors the permission matcher: each sub-command is trimmed and
        evaluated on its own; '&&' and '||' yield empty segments that are
        skipped. Offsets point at the first non-whitespace character.
    #>
    param([AllowEmptyString()][string]$Text)
    $list = New-Object 'System.Collections.Generic.List[object]'
    $n = $Text.Length
    $segStart = 0
    for ($i = 0; $i -le $n; $i++) {
        $isSep = $false
        if ($i -eq $n) { $isSep = $true }
        else {
            $c = $Text[$i]
            if ($c -eq ';' -or $c -eq '&' -or $c -eq '|' -or $c -eq "`n" -or $c -eq "`r") { $isSep = $true }
        }
        if (-not $isSep) { continue }
        if ($i -gt $segStart) {
            $raw = $Text.Substring($segStart, $i - $segStart)
            $trimmed = $raw.Trim()
            if ($trimmed.Length -gt 0) {
                $lead = $raw.Length - $raw.TrimStart().Length
                $list.Add(@{ Text = $trimmed; Offset = ($segStart + $lead) })
            }
        }
        $segStart = $i + 1
    }
    return $list
}

function ConvertTo-ShellDenyRegex {
    <#
    .SYNOPSIS
        Convert a permission glob to the matcher's anchored regex ('*' -> '.*').
    #>
    param([Parameter(Mandatory = $true)][string]$Glob)
    $escaped = [regex]::Escape($Glob)
    $pattern = '^' + $escaped.Replace('\*', '.*') + '$'
    return New-Object System.Text.RegularExpressions.Regex($pattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
}

function Get-ShellDenyRules {
    <#
    .SYNOPSIS
        Load the shell/deny globs from a project opencode.json.
    #>
    param([string]$ConfigFilePath)
    if ([string]::IsNullOrWhiteSpace($ConfigFilePath)) { throw 'config path is empty' }
    if (-not (Test-Path -LiteralPath $ConfigFilePath -PathType Leaf)) { throw ("config not found: {0}" -f $ConfigFilePath) }
    $raw = Get-Content -LiteralPath $ConfigFilePath -Raw -Encoding UTF8
    $cfg = $raw | ConvertFrom-Json
    $rules = @()
    if ($null -eq $cfg) { return @() }
    foreach ($p in @($cfg.permissions)) {
        if ($null -eq $p) { continue }
        $action = ''
        $effect = ''
        $resource = ''
        if ($null -ne $p.action) { $action = [string]$p.action }
        if ($null -ne $p.effect) { $effect = [string]$p.effect }
        if ($null -ne $p.resource) { $resource = [string]$p.resource }
        if ($action -ne 'shell' -or $effect -ne 'deny' -or [string]::IsNullOrEmpty($resource)) { continue }
        $rules += [pscustomobject]@{
            Resource = $resource
            Regex    = (ConvertTo-ShellDenyRegex -Glob $resource)
        }
    }
    return @($rules)
}

function Get-ShellDenyHint {
    <#
    .SYNOPSIS
        Sanctioned replacement or rewrite hint for a matched deny glob.
    #>
    param([string]$Resource)
    $r = ([string]$Resource).Trim().ToLowerInvariant()
    switch ($r) {
        'gh pr merge*' { return 'sanctioned replacement: gh api repos/<owner>/<repo>/pulls/<n>/merge -X PUT' }
        'remove-item -recurse -force *' { return 'sanctioned replacement: [System.IO.Directory]::Delete(''<path>'', $true)' }
        'rm -rf *' { return 'sanctioned replacement: [System.IO.Directory]::Delete(''<path>'', $true)' }
        'deploy *' { return 'not sanctioned: deploy commands require the owner-approved deploy path; never run them from a worker shell' }
        'deploy-*' { return 'not sanctioned: deploy commands require the owner-approved deploy path; never run them from a worker shell' }
        'publish *' { return 'not sanctioned: publish/release commands require owner approval; never run them from a worker shell' }
        'publish-*' { return 'not sanctioned: publish/release commands require owner approval; never run them from a worker shell' }
        'npm publish' { return 'not sanctioned: npm publish requires owner approval; never run it from a worker shell' }
        'npm publish *' { return 'not sanctioned: npm publish requires owner approval; never run it from a worker shell' }
        'git reset --hard *' { return 'not sanctioned: commit or stash first and work in a worktree; never hard-reset in place' }
        'git clean -f*' { return 'not sanctioned: delete explicit paths with [System.IO.Directory]::Delete or targeted single-file removals' }
        'git push --force*' { return 'not sanctioned: use --force-with-lease only with owner approval' }
        default { return 'not sanctioned: choose an equivalent command that does not match the deny glob' }
    }
}

function ConvertTo-AsciiSnippet {
    <#
    .SYNOPSIS
        Replace non-ASCII and control characters so output stays ASCII-only.
    #>
    param([AllowEmptyString()][string]$Text, [int]$MaxLength = 120)
    if ($null -eq $Text) { return '' }
    $chars = $Text.ToCharArray()
    for ($i = 0; $i -lt $chars.Length; $i++) {
        $code = [int]$chars[$i]
        if ($code -lt 32 -or $code -gt 126) { $chars[$i] = [char]63 }
    }
    $clean = -join $chars
    if ($clean.Length -gt $MaxLength) { $clean = $clean.Substring(0, ($MaxLength - 3)) + '...' }
    return $clean
}

function New-ShellPreflightFinding {
    param(
        [string]$Kind,
        [string]$Code,
        [int]$Offset,
        [string]$Message,
        [string]$Hint,
        [string]$Rule = '',
        [string]$SubCommand = ''
    )
    return [pscustomobject]@{
        Kind       = $Kind
        Code       = $Code
        Offset     = $Offset
        Line       = 0
        Column     = 0
        Rule       = $Rule
        SubCommand = $SubCommand
        Message    = $Message
        Hint       = $Hint
    }
}

function Add-ShellPreflightFinding {
    param(
        [hashtable]$State,
        [int]$MaxFindings,
        [object]$Finding
    )
    $pos = Get-ShellTextLineColumn -LineStarts $State.LineStarts -Offset ([int]$Finding.Offset)
    $Finding.Line = [int]$pos.Line
    $Finding.Column = [int]$pos.Column
    $State.Total = [int]$State.Total + 1
    if ($State.Findings.Count -lt $MaxFindings) { [void]$State.Findings.Add($Finding) }
}

function Test-ShellCommandPreflight {
    <#
    .SYNOPSIS
        Evaluate one shell command deterministically (no inference).

    .DESCRIPTION
        Returns PSCustomObject:
            Ok         - true when no opaque construct and no deny glob matched
            Total      - total finding count before -MaxFindings truncation
            Findings   - retained finding objects (at most -MaxFindings)
            Suppressed - count of findings beyond -MaxFindings
            Errors     - formatted 'label:line:col: ...' lines (ASCII-only)
            Label      - source label used in offsets
    #>
    param(
        [AllowEmptyString()][string]$Command = '',
        [string]$SourceLabel = 'command',
        [object[]]$Rules = $null,
        [int]$MaxFindings = 50
    )
    $text = ''
    if ($null -ne $Command) { $text = [string]$Command }
    if ([string]::IsNullOrWhiteSpace($SourceLabel)) { $SourceLabel = 'command' }
    $cap = $MaxFindings
    if ($cap -lt 1) { $cap = 1 }

    $lineStarts = Get-ShellTextLineStarts -Text $text
    $state = @{
        Total      = 0
        Findings   = (New-Object 'System.Collections.ArrayList')
        LineStarts = $lineStarts
    }

    # 1a. Opaque non-ASCII characters (one finding per occurrence, bounded).
    $chars = $text.ToCharArray()
    for ($i = 0; $i -lt $chars.Length; $i++) {
        $code = [int]$chars[$i]
        if (Test-OpaqueCharCode -Code $code) {
            $info = Get-OpaqueCharInfo -Code $code
            $f = New-ShellPreflightFinding -Kind 'opaque' -Code 'non-ascii' -Offset $i `
                -Message ("opaque character U+{0:X4} ({1})" -f $code, $info.Name) -Hint $info.Hint
            Add-ShellPreflightFinding -State $state -MaxFindings $cap -Finding $f
        }
    }

    # 1b. Length limit.
    if ($text.Length -gt $script:ShellPreflightLengthLimit) {
        $f = New-ShellPreflightFinding -Kind 'opaque' -Code 'length' -Offset $script:ShellPreflightLengthLimit `
            -Message ("command length {0} exceeds opaque-scanner limit {1}" -f $text.Length, $script:ShellPreflightLengthLimit) `
            -Hint 'split the command into smaller commands, move it into a script file, or pass it via -CommandFile'
        Add-ShellPreflightFinding -State $state -MaxFindings $cap -Finding $f
    }

    # 1c. Trailing chain/pipeline operator.
    $trimmedEnd = $text.TrimEnd()
    if ($trimmedEnd.Length -gt 0) {
        $op = ''
        if ($trimmedEnd.EndsWith('&&')) { $op = '&&' }
        elseif ($trimmedEnd.EndsWith('||')) { $op = '||' }
        elseif ($trimmedEnd.EndsWith('|')) { $op = '|' }
        if ($op.Length -gt 0) {
            $off = $trimmedEnd.Length - $op.Length
            $f = New-ShellPreflightFinding -Kind 'opaque' -Code 'trailing-operator' -Offset $off `
                -Message ("trailing operator '{0}' with no following command" -f $op) `
                -Hint 'remove the trailing operator or add the command it pipes/chains into; wrap bare blocks in ''& { ... }'''
            Add-ShellPreflightFinding -State $state -MaxFindings $cap -Finding $f
        }
    }

    # 1d. Structural scan: quotes, unmatched delimiters, nesting depth.
    $scan = Get-ShellStructuralScan -Text $text
    if ($null -ne $scan.Unterminated) {
        $f = New-ShellPreflightFinding -Kind 'opaque' -Code 'unterminated-quote' -Offset ([int]$scan.Unterminated.Offset) `
            -Message ([string]$scan.Unterminated.Message) `
            -Hint 'close the quote with a plain ASCII quote; check for stray apostrophes or unmatched backticks'
        Add-ShellPreflightFinding -State $state -MaxFindings $cap -Finding $f
    }
    if ($null -ne $scan.Unmatched) {
        $f = New-ShellPreflightFinding -Kind 'opaque' -Code 'unmatched-delimiter' -Offset ([int]$scan.Unmatched.Offset) `
            -Message ([string]$scan.Unmatched.Message) `
            -Hint 'balance braces/brackets/parens; wrap block statements in ''& { ... }'''
        Add-ShellPreflightFinding -State $state -MaxFindings $cap -Finding $f
    }
    if ($null -ne $scan.OpenDelimiter) {
        $f = New-ShellPreflightFinding -Kind 'opaque' -Code 'unmatched-delimiter' -Offset ([int]$scan.OpenDelimiter.Offset) `
            -Message ([string]$scan.OpenDelimiter.Message) `
            -Hint 'balance braces/brackets/parens; wrap block statements in ''& { ... }'''
        Add-ShellPreflightFinding -State $state -MaxFindings $cap -Finding $f
    }
    if ($scan.MaxDepth -gt $script:ShellPreflightDepthLimit) {
        $depthOff = [int]$scan.MaxDepthOffset
        if ($depthOff -lt 0) { $depthOff = 0 }
        $f = New-ShellPreflightFinding -Kind 'opaque' -Code 'nesting-depth' -Offset $depthOff `
            -Message ("nesting depth {0} exceeds opaque-scanner limit {1}" -f $scan.MaxDepth, $script:ShellPreflightDepthLimit) `
            -Hint 'simplify nested expressions/scripts or move the logic into a script file'
        Add-ShellPreflightFinding -State $state -MaxFindings $cap -Finding $f
    }

    # 1e. Bare statement block pipelines/chains (for/foreach/if/while/switch,
    #     try, do-while) followed by '|', '||' or '&&'.
    $blockHits = Find-BareBlockPipelines -Text $text -Mask $scan.Mask
    foreach ($hit in $blockHits) {
        $kw = [string]$hit.Keyword
        if ([string]::IsNullOrEmpty($kw)) { $kw = 'block' }
        $op = [string]$hit.Operator
        if ([string]::IsNullOrEmpty($op)) { $op = '|' }
        $shape = $kw + ' (...) { ... }'
        if ($kw -eq 'try') { $shape = 'try { ... }' }
        elseif ($kw -eq 'do') { $shape = 'do { ... } while (...)' }
        $classWord = 'pipeline'
        if ($op -eq '&&' -or $op -eq '||') { $classWord = 'chain' }
        $f = New-ShellPreflightFinding -Kind 'opaque' -Code 'bare-block-pipe' -Offset ([int]$hit.Offset) `
            -Message ("bare '{0} {1}' statement {2} cannot be analyzed by the portable shell scanner" -f $shape, $op, $classWord) `
            -Hint ("wrap the block in a subexpression: '& {{ {0} }} {1} <next-command>'" -f $shape, $op)
        Add-ShellPreflightFinding -State $state -MaxFindings $cap -Finding $f
    }

    # 2. Project shell deny globs evaluated per sub-command.
    $ruleList = @()
    if ($null -ne $Rules) { $ruleList = @($Rules) }
    if ($ruleList.Count -gt 0 -and $text.Length -gt 0) {
        foreach ($seg in (Get-ShellSubCommands -Text $text)) {
            foreach ($rule in $ruleList) {
                if ($null -eq $rule) { continue }
                if ($null -eq $rule.Regex) { continue }
                $segText = [string]$seg.Text
                if ($rule.Regex.IsMatch($segText)) {
                    $snippet = ConvertTo-AsciiSnippet -Text $segText -MaxLength 120
                    $f = New-ShellPreflightFinding -Kind 'deny' -Code 'deny-rule' -Offset ([int]$seg.Offset) `
                        -Message ("sub-command '{0}' matches deny glob '{1}'" -f $snippet, $rule.Resource) `
                        -Hint (Get-ShellDenyHint -Resource $rule.Resource) -Rule ([string]$rule.Resource) -SubCommand $snippet
                    Add-ShellPreflightFinding -State $state -MaxFindings $cap -Finding $f
                }
            }
        }
    }

    $sorted = @($state.Findings | Sort-Object @{ Expression = { $_.Offset } }, @{ Expression = { $_.Kind } }, @{ Expression = { $_.Rule } }, @{ Expression = { $_.Code } })
    $total = [int]$state.Total
    $suppressed = $total - $sorted.Count
    if ($suppressed -lt 0) { $suppressed = 0 }

    $errors = @()
    foreach ($f in $sorted) {
        $errors += ("{0}:{1}:{2}: [{3}:{4}] {5}; hint: {6}" -f $SourceLabel, $f.Line, $f.Column, $f.Kind, $f.Code, $f.Message, $f.Hint)
    }
    if ($suppressed -gt 0) {
        $errors += ("... {0} more finding(s) suppressed (raise -MaxFindings to see them)" -f $suppressed)
    }

    return [pscustomobject]@{
        Ok         = ($total -eq 0)
        Total      = $total
        Findings   = @($sorted)
        Suppressed = $suppressed
        Errors     = @($errors)
        Label      = $SourceLabel
    }
}

function Invoke-ShellCommandPreflightCli {
    <#
    .SYNOPSIS
        CLI computation: returns @{ ExitCode; Lines } (0 clean, 1 violation, 2 usage/IO).
    #>
    param(
        [hashtable]$BoundParameters,
        [string]$Command,
        [string]$CommandFile,
        [string]$ConfigPath,
        [int]$MaxFindings
    )
    $hasCommand = $false
    if ($null -ne $BoundParameters -and $BoundParameters.ContainsKey('Command')) { $hasCommand = $true }
    $hasFile = -not [string]::IsNullOrWhiteSpace($CommandFile)
    if ($hasCommand -and $hasFile) {
        return @{ ExitCode = 2; Lines = @('shell-command-preflight: usage error: use either -Command or -CommandFile, not both') }
    }
    if (-not $hasCommand -and -not $hasFile) {
        return @{ ExitCode = 2; Lines = @('shell-command-preflight: usage error: specify -Command <string> or -CommandFile <path>') }
    }
    if ($MaxFindings -lt 1) {
        return @{ ExitCode = 2; Lines = @(("shell-command-preflight: usage error: -MaxFindings must be >= 1 (got {0})" -f $MaxFindings)) }
    }

    $text = ''
    $label = 'command'
    if ($hasFile) {
        if (-not (Test-Path -LiteralPath $CommandFile -PathType Leaf)) {
            return @{ ExitCode = 2; Lines = @(("shell-command-preflight: IO error: command file not found: {0}" -f $CommandFile)) }
        }
        $full = (Resolve-Path -LiteralPath $CommandFile).Path
        $label = $full
        $bytes = [System.IO.File]::ReadAllBytes($full)
        # Decode raw UTF-8 without stripping a BOM so U+FEFF is visible to the scanner.
        $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    }
    else {
        $text = [string]$Command
    }

    $cfgPath = $ConfigPath
    if ([string]::IsNullOrWhiteSpace($cfgPath)) {
        $cfgPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'opencode.json'
    }
    $rules = @()
    try { $rules = @(Get-ShellDenyRules -ConfigFilePath $cfgPath) }
    catch {
        return @{ ExitCode = 2; Lines = @(("shell-command-preflight: IO error: {0}" -f $_.Exception.Message)) }
    }

    $result = Test-ShellCommandPreflight -Command $text -SourceLabel $label -Rules $rules -MaxFindings $MaxFindings
    if ($result.Ok) {
        return @{ ExitCode = 0; Lines = @(("shell-command-preflight: OK (no findings; source {0})" -f $label)) }
    }
    $lines = @(("shell-command-preflight: FAIL ({0} finding(s); source {1})" -f $result.Total, $label))
    foreach ($line in @($result.Errors)) { $lines += ("  " + $line) }
    return @{ ExitCode = 1; Lines = @($lines) }
}

# CLI entry point: run only when invoked as a script (not dot-sourced).
if ($MyInvocation.InvocationName -ne '.') {
    try {
        $run = Invoke-ShellCommandPreflightCli -BoundParameters $PSBoundParameters -Command $Command -CommandFile $CommandFile -ConfigPath $ConfigPath -MaxFindings $MaxFindings
        foreach ($line in @($run.Lines)) { Write-Output $line }
        exit ([int]$run.ExitCode)
    }
    catch {
        Write-Output ("shell-command-preflight: ERROR {0}" -f $_.Exception.Message)
        exit 2
    }
}
