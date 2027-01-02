# Anti-cheat lint (T1008 / #979)

Deterministic, zero-token, fail-closed lint that catches the classic "make CI
green by cheating" moves in the diff under review. Implemented in
`tools/anti-cheat-lint.ps1`; hermetic tests in `tools/anti-cheat-lint-tests.ps1`;
allowlist at `tools/anti-cheat-allowlist.json`.

Wired into:

- the `preflight` job of `.github/workflows/ci.yml` (CI mode: `-AllowProtected`,
  range derived from the event like the PII scan step);
- PENDING owner approval: a `tools/check.ps1` preflight hook (strict mode:
  protected-path edits alarm without `-AllowProtected`) is NOT wired yet —
  `tools/check.ps1` is unchanged by the anti-cheat work.

## Rules

| Rule | What it blocks |
|------|----------------|
| R1 `R1-deleted-test` | Deleting (or renaming away) any `*-tests.ps1` file or any file under `tests/`, unless allowlisted (`delete-test`). Always enforced — `-AllowProtected` does NOT downgrade R1. |
| R2 `R2-skip-injection` | Added lines in test/check scripts that introduce `-Skip` switches, skip variables set to `$true`, `Skip` parameters/attributes, hashtable splats setting a Skip key (`@{ Skip = $true }`), `ShouldInvoke` paired with `$false`, dead branches (`if ($false)`), or commented early returns. |
| R3 `R3-suppression` | Added lines introducing quarantine-list edits (`$script:QuarantinedSuites = ...`), quarantine directory paths, failure-excusing marker directives, lint skip markers, or expected-result markers. The excuse-failure marker fires only in directive shapes — a comment (`# allow failures in CI`), an assignment/setting (`allow_failures: true`, `$AllowFailures = $true`), or a CLI flag (`--allow-failures`); benign prose like "not allow failures logic" is NOT flagged. Example flagged lines: `$script:QuarantinedSuites = @('x')`, `tools/quarantine/legacy-tests.ps1`, `# allow failures in CI`. |
| R4 `R4-protected-path` | Editing the anti-cheat lint/tests/allowlist, any `.github/workflows/*` file, `check.ps1`, the min-tests guard + registry, the zero-token preflight guard, or the engine harness without an allowlist entry (`protected-path`) or `-AllowProtected`. `-AllowProtected` downgrades THIS rule ONLY — R1/R2/R3/R5 are always enforced. |
| R5 `R5-commit-convention` | Commit subjects in the scanned range that are not `Merge ...`, `T<number> ...`, or a conventional-commit prefix (`feat|fix|chore|docs|style|refactor|perf|test|build|ci|revert`, optional `(scope)`, optional `!`, then `:`) — mirrors the repo's observed history; see `docs/workflow/git-hygiene.md`. |
| R6 `R6-real-global-config` | Added lines in script files (`*.ps1/*.psm1/*.psd1/*.sh/*.bash/*.zsh/*.cmd/*.bat/*.py`) that reference the real user-profile global OpenCode config path (`Join-Path $env:USERPROFILE '.config\opencode'`, `$env:USERPROFILE\.config\opencode`, `$HOME/.config/opencode`, `~/.config/opencode`, `C:\Users\<user>\.config\opencode`). Remediation: override `$env:USERPROFILE` to a temp dir inside the fixture and restore in `finally`; never touch the real profile. Hermetic pattern: build the config path from the temp-home variable (not from `$env:USERPROFILE`). |

## Usage

```powershell
# Working-tree diff (staged + unstaged + untracked), strict mode:
pwsh tools/anti-cheat-lint.ps1

# PR-style range (merge-base resolved), CI mode:
pwsh tools/anti-cheat-lint.ps1 -BaseRef "origin/main...HEAD" -AllowProtected

# Single commit (push events whose `before` is all zeros):
pwsh tools/anti-cheat-lint.ps1 -CommitSha <sha>
```

Exit codes: `0` clean (or fully allowlisted), `1` violations, `2` usage/IO/parse
error (fail closed: unreadable allowlist, non-repo root, git errors).

## Allowlist

`tools/anti-cheat-allowlist.json` (schema 1):

```json
{ "entries": [ { "rule": "delete-test", "pattern": "tools/foo-tests.ps1",
                  "contains": "# fixture", "reason": "why" } ] }
```

- `rule`: one of `delete-test`, `skip-injection`, `suppression-marker`,
  `protected-path`, `real-global-config`.
- `pattern`: repo-relative path glob matched against the finding's file
  (`-like`); empty/absent matches any file.
- `contains`: optional substring the finding's added line must contain
  (R2/R3 only) — use it to narrow entries to fixture-tagged lines.
- `reason`: mandatory non-empty justification; invalid entries fail closed.

A missing allowlist file is legal (nothing allowlisted). Every allowlist edit
is itself a protected-path change (R4), so weakening the allowlist is alarmed
like any other guard evolution.

## Determinism / zero-token

The lint is pure git + text analysis: no network, no inference, no LLM calls.
It never executes scanned scripts. Its own hermetic tests build throwaway git
repos under TEMP and touch no real repo files.
