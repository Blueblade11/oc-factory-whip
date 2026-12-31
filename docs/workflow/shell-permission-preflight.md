# Shell permission preflight (on-demand)

Deterministic, zero-inference pre-send guard for shell commands. Task T1141,
issue Blueblade11/oc-factory-whip#1161. On-demand reference: not always-loaded.

## Why

The project `opencode.json` carries shell `deny` globs. When shell deny rules
exist, a command the portable shell scanner cannot analyze is rejected
("Portable shell scanner cannot analyze command: invalid-structure") instead of
falling through to an `ask`. Separately, the deny matcher evaluates each
`;`/`&`/`|` sub-command against `^...$` case-insensitive globs where `*`
becomes `.*`, so `*deploy*` and `*publish*` match anywhere in a sub-command.

`tools/shell-command-preflight.ps1` emulates both stages locally so a command
is rewritten (or avoided) BEFORE it reaches the shell. It uses no inference
(D-255).

## Usage

```powershell
pwsh -NoProfile -File tools/shell-command-preflight.ps1 -Command "<command text>"
pwsh -NoProfile -File tools/shell-command-preflight.ps1 -CommandFile <path> [-MaxFindings 50] [-ConfigPath opencode.json]
```

Exit codes:

| Code | Meaning |
|---|---|
| 0 | clean (no opaque construct, no deny glob matched) |
| 1 | violation: at least one opaque finding or deny-rule match |
| 2 | usage or IO error (bad/missing arguments, missing/invalid config or command file) |

Output is ASCII-only and bounded by `-MaxFindings`; findings print as
`<source>:<line>:<column>: [opaque:<code>|deny:deny-rule] ...; hint: ...` and a
suppression line reports any findings beyond the cap. `-Command` reports the
source label `command`; `-CommandFile` reports the resolved file path.

Rules are read from the project `opencode.json` (`action = shell`,
`effect = deny`): `rm -rf *`, `Remove-Item -Recurse -Force *`,
`git reset --hard *`, `git clean -f*`, `git push --force*`, `gh pr merge*`,
`deploy *`, `deploy-*`, `publish *`, `publish-*`, `npm publish *`, `npm publish`.
Edit/read denies are ignored for shell commands.

The deploy/publish denies are command-position globs (T1141 AC2): they only
match a sub-command that STARTS with `deploy `/`deploy-`/`publish `/`publish-`
(or is the exact command `npm publish`, or starts with `npm publish `). The
words `deploy`/`publish` as data are no longer denied, e.g.
`Select-String -Pattern 'Deploy'` and `Write-Output 'deployed'` pass.

## Exact scanner limits

| Opaque class | Code | Limit / detection | Rewrite hint |
|---|---|---|---|
| Unicode dashes | `non-ascii` | `U+2013`-`U+2015` (en/em dash, horizontal bar) | replace with ASCII `-` |
| Curly quotes | `non-ascii` | `U+2018`-`U+201E` | ASCII apostrophe `'` or double quote `"` (0x22) |
| Control characters | `non-ascii` | `U+0085` (NEL), NUL (0x00), `U+FEFF` (BOM) | remove; save commands as UTF-8 without BOM |
| Trailing chain operator | `trailing-operator` | command ends with `\|`, `\|\|` or `&&` | remove it or add the next command |
| Bare block pipeline/chain | `bare-block-pipe` | `for`/`foreach`/`if`/`while`/`switch (...) { ... }`, `try { ... }`, `do { ... } while (...)` followed by `\|`, `\|\|` or `&&` (nested braces balanced; whitespace/newlines may separate `)` `{` and block from operator; trailing `else`/`elseif`/`catch`/`finally` clauses included; `ForEach-Object` and the `foreach` pipeline alias are commands and stay clean) | wrap in `& { ... } \| ...` / `& { ... } && ...` |
| Nesting depth | `nesting-depth` | `(`/`[`/`{` stack depth > 32 | simplify or move logic to a script file |
| Command length | `length` | more than 65536 characters | split, use a script file, or `-CommandFile` |
| Unterminated quote | `unterminated-quote` | unclosed single or double quoted string | close the quote with a plain ASCII quote |
| Unmatched delimiter | `unmatched-delimiter` | unmatched `{`/`}`/`(`/`)`/`[`/`]` | balance delimiters; wrap blocks in `& { ... }` |

Scanner notes:

- PowerShell single-quote doubling (`''`), double-quote doubling (`""`) and
  backtick escapes inside double quotes are understood; quoted text and `#`
  comments at a token boundary do not trigger structural findings.
- Here-strings (`@'...'@`, `@"..."@`) are masked as a whole: apostrophes,
  quotes, braces and pipes in the body are literal and never produce
  `unterminated-quote` or block findings. A here-string with no closing
  `'@`/`"@` line reports `unterminated-quote` at its opener.
- Sub-command splitting is on `;`, `&`, `|` and newlines. `&&` and `||`
  produce empty segments that are skipped. Matching is anchored
  (`^...$`), case-insensitive, and one matching sub-command denies the call.
- The deny matcher does not parse quotes when splitting, so a literal denied
  token inside quotes is still reported; treat any finding as fail-closed.
- Opaque character findings are reported per occurrence; other classes report
  one finding each.

## Workaround table

| Blocked input | Deterministic rewrite |
|---|---|
| `gh pr merge <n> ...` (`gh pr merge*`) | `gh api repos/<owner>/<repo>/pulls/<n>/merge -X PUT` (add `-f merge_method=squash` etc. as JSON fields) |
| `Remove-Item -Recurse -Force <path>` or `rm -rf <path>` | `[System.IO.Directory]::Delete('<path>', $true)` (or `[System.IO.Directory]::Delete('<path>')` for one empty dir) |
| `deploy <args>`, `deploy-*`, `publish <args>`, `publish-*`, `npm publish [<args>]` | not sanctioned: deploy/publish/release runs need the owner-approved path and explicit owner authorization; the globs are command-position only, so `deploy`/`publish` as data (e.g. `Select-String -Pattern 'Deploy'`, `Write-Output 'deployed'`) now passes |
| Em/en dash or curly quotes in a command | ASCII-only rewrite: `-` for dashes, `'` / `"` for quotes |
| BOM / NEL / NUL in a command string | strip the character; save command files as UTF-8 without BOM |
| Trailing `\|`, `\|\|` or `&&` | remove the trailing operator or complete the pipeline/chain |
| Bare statement block (`for`/`if`/`while`/`switch`/`try`/`do`) followed by `\|`, `\|\|` or `&&` | wrap the statement: `& { for (...) { ... } } \| <next>` (or `&&` / `\|\|`) |
| Nesting depth > 32 | flatten the expression or move it into a script file |
| Command longer than 65536 characters | split into smaller commands or pass a file with `-CommandFile` |
| Unbalanced quote/brace on a multi-line command | close the string/delimiter or move the text into a script file |
| `git reset --hard *`, `git clean -f*`, `git push --force*` | not sanctioned: commit/stash and use a worktree; delete explicit paths; use `--force-with-lease` only with owner approval |

## Sanctioned merge API form

`gh pr merge*` is denied. The sanctioned merge form is:

```powershell
gh api repos/<owner>/<repo>/pulls/<n>/merge -X PUT
```

Optional fields can be passed as JSON body fields (`-f merge_method=squash`,
`-f sha=<head-sha>`). The preflight guard reports this exact replacement for a
`gh pr merge*` match.

## CI wiring

`.github/workflows/ci.yml` runs `tools/shell-command-preflight-tests.ps1` in
the fast `preflight` job and fails closed on a non-zero exit. The CI step runs
the hermetic test suite only; it does not scan the workflow's own commands.
`tools/check.ps1` auto-discovers the same suite (`*-tests.ps1`).

## G7 follow-up (AC2)

The broad `*deploy*` / `*publish*` substring globs in `opencode.json` were
narrowed (G7 owner-approved PR; AC2) to command-position globs: `deploy *`,
`deploy-*`, `publish *`, `publish-*`, `npm publish *`, `npm publish`, keeping
`gh pr merge*` and the other destructive denies. The exact tuples are locked by
`tests/permissions/deny-rules-tests.ps1`, which asserts the narrowed globs and
the removal of the broad substring globs. `config/opencode.json.template` (and
its identical module copy) carries the same shell deny section for fresh
projects.
