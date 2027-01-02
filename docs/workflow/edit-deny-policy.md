# Edit-deny policy and commit guard (T1163 / #1305)

The edit deny rules in `opencode.json` (`permissions[]` entries with
`action: "edit"` and `effect: "deny"`) gate the edit tool only. They are not a
shell sandbox: a scripted write (`Set-Content`, redirection, a build step, any
other file-writing command) bypasses them silently. This policy makes the
boundary deterministic and fail-closed.

## Rule

1. Edit-denied paths must not be modified by an agent or automation without an
   explicit owner authorisation for that change.
2. **Shell equivalents are equally forbidden.** Running `powershell`/`pwsh`/
   `bash`/`cmd` to write, patch, or regenerate a denied path (including via
   redirection, `Set-Content`, `Out-File`, patch tools, or formatters) is the
   same violation as using the edit tool on it. The deny list protects the
   file, not the tool that touches it.
3. The only sanctioned route to a denied path is an owner-approval trailer on
   the commit that changes it, backed by a human-auth ledger entry
   (`skills/human-auth/human-auth.ps1`: `new` -> owner `decide -Decision
   approved` -> operation -> `complete -Outcome success -Evidence ...`). The
   trailer cites that evidence:

   ```text
   Owner-Approved: <YYYY-MM-DD> <evidence: human-auth ledger id / approval text>
   ```

   A commit that touches an edit-denied path without a valid trailer fails the
   CI deny-path commit guard.
4. Escalation path when a denied path must change: stop, stage the intended
   change, and escalate to the owner for authorisation. Never write around the
   deny rule (no shell workaround, no `--no-verify`, no trailer fabrication).

## Enforcement

`tools/deny-path-commit-guard.ps1` (tests: `tools/deny-path-commit-guard-tests.ps1`)
scans the commits of a range — the PR diff or push range — and fails when a
commit touches an edit-denied path unless it carries a valid
`Owner-Approved:` trailer (date + non-empty evidence). The deny list is read
at runtime from the repository `opencode.json`, as the UNION of the head's
list and the BASE side's committed list (so clearing `permissions` inside a
PR cannot un-deny paths for its own commits), and the guard fails closed
(exit `2`) if that union is empty. Exit codes: `0` clean, `1` violation, `2`
usage/IO error (fail-closed).

Scope notes:

- Legacy history is grandfathered: only commits inside the audited range are
  scanned, never the whole history.
- Merge commits contribute no paths (their content is attributed to the
  commits they join); conflict resolutions made inside a merge commit are not
  attributed, so keep PR branches linear.
- The guard verifies the trailer contract, not the ledger itself: it never
  checks that a cited `Owner-Approved` evidence string corresponds to a real
  human-auth ledger entry, so a fabricated trailer still passes the guard.
  The guard is a tripwire; verifying the ledger is the reviewer's job per
  AGENTS.md (human-auth gate: `skills/human-auth/human-auth.ps1`, owner
  approval before merge). Note that `tools/check.ps1` and `opencode.json` are
  not in the G7 path set, so no automated G7 ledger check covers them either —
  reviewers must apply the human-auth gate to changes touching any edit-denied
  path.

## Denied paths

The current deny list lives in `opencode.json` under `permissions` (entries
with `action: "edit"` and `effect: "deny"`). Do not duplicate the list here —
the guard reads it live; this section only points at the source of truth.