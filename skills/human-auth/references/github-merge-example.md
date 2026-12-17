# GitHub merge example (human-auth)

One-time permission to merge a specific PR using existing `gh` auth (no duplicate credentials).

1. Create request:
   `human-auth.ps1 new -Operation github.pr.merge -Target owner/repo#123 -Scope merge,verify-readback -Consequences "Merge PR 123"`
2. Human approves via native ask + `decide`.
3. Re-present scope and consume:
   `human-auth.ps1 consume -Id <id> -Operation github.pr.merge -Target owner/repo#123 -Scope merge,verify-readback`
4. Execute merge with `gh pr merge 123 --squash` (uses existing gh auth).
5. Read-back verify:
   `gh pr view 123 --json state,mergedAt,mergeCommit` -> save JSON.
   `human-auth.ps1 verify-result -Id <id> -Outcome success -Evidence "merged" -ArtifactFile pr.json -Expect state=MERGED`
6. Complete:
   `human-auth.ps1 complete -Id <id> -Outcome success -Evidence "merged PR 123"`

Authorization for PR 123 does not authorize PR 124 (target-bound). Cross-target check/consume refused. Conflict resolution stays within approved scope (no force-push/bypass).