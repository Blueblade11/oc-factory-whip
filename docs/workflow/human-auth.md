# human-auth skill — invocation, security, examples, limitations

## Invocation

Skill id: `human-auth`. Load via `skill` tool or `@human-auth`. Helper: `skills/human-auth/human-auth.ps1` (PS 5.1 + 7).

State dir default: `~/.config/opencode/state/human-auth/` (override with `-StateDir`). Tests are hermetic (temp dirs) and never touch the default.

## Security behaviour

- Operation-specific, target-bound, single-use authorizations.
- Explicit approval only; silence/ambiguity/missing => Rejected (fail-closed).
- No blanket/persistent escalation; no reuse; failed ops discard authorization.
- Never stores credentials; all recorded fields redacted.
- Never bypasses repo policy/branch protection/required checks.
- Corrupt ledger is a hard stop (exit 2), never silently repaired.

## Examples

Happy path merge:

```
$ r = .\human-auth.ps1 new -Operation github.pr.merge -Target org/repo#42 -Scope merge,verify -Consequences "Merge PR 42"
# present card; human approves
.\human-auth.ps1 decide -Id <id> -Response "Approved: merge PR 42"
.\human-auth.ps1 consume -Id <id> -Operation github.pr.merge -Target org/repo#42 -Scope merge,verify
gh pr merge 42 --squash
gh pr view 42 --json state > pr.json
.\human-auth.ps1 verify-result -Id <id> -Outcome success -Evidence "merged" -ArtifactFile pr.json -Expect state=MERGED
.\human-auth.ps1 complete -Id <id> -Outcome success -Evidence "merged PR 42"
```

## Limitations

- Helper does not execute the operation itself; caller must run gh/git commands.
- Read-back verification requires caller-supplied artifact/expectations.
- No distributed locking across machines; single-writer lock is local.
- Time injection via `-Now` is for tests; production uses system clock.