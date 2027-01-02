# human-auth skill — invocation, security, examples, limitations

## Invocation

Skill id: `human-auth`. Load via `skill` tool or `@human-auth`. Helper: `skills/human-auth/human-auth.ps1` (PowerShell 7).

State dir default: `~/.config/opencode/state/human-auth/` (override with `-StateDir`). Tests are hermetic (temp dirs) and never touch the default.

## Presentation (required): plain-language preamble before the verbatim card

When requesting human authorization, lead with a short plain-language preamble, then show the verbatim ledger card as an appendix. The preamble makes the request comprehensible; the verbatim card preserves auditability. Do not replace the card and do not paraphrase its fields.

The plain-language preamble MUST cover:
1. **What will happen** - the concrete operation in plain terms (what will be done, to which exact target).
2. **Why human authorization is required** - the policy/reason this action cannot proceed without explicit approval.
3. **What changes** - the system/machine/repo state that will change if approved (and what will not change).
4. **Risk and exact scope** - the blast radius, the exact scope boundary, and any irreversible effects.
5. **If you reject** - what happens on rejection (the operation does not run; no state changes; a fresh request is needed to try again).

Immediately after the preamble, present the ledger card **verbatim** (the exact card text produced by `human-auth.ps1 new`).

Lint the composed presentation before sending it to the human (deterministic, read-only, 0-token):

```
human-auth.ps1 lint-preamble -Text "<preamble + verbatim card>"   # or -File <presentation.md>
```

Exit codes: 0 = all five sections present in order with non-empty bodies before the ledger card; 1 = findings listed on stderr; 2 = usage error. The linter never reads or writes ledger state and never changes ledger decision parsing.

### Worked example (config live-deploy authorization)

Plain-language preamble (shown first):

> **What will happen (plain language):** If you approve, I will copy the reviewed config template `config/opencode.json.template` into the live Basalt-Ada config location on this machine (the production config file that Basalt-Ada reads). No other files will be changed.
>
> **Why human authorization is required:** This changes a live, machine-local configuration that affects how Basalt-Ada runs. Live config changes require your explicit approval before execution (human-auth gate).
>
> **What changes:** Only the live config file at the target path is overwritten with the approved template contents. The repo working copy, git history, and running services are not changed by this copy; a restart/reload would be a separate, separately-authorized step if needed.
>
> **Risk and exact scope:** Scope is limited to `deploy,verify` for the single target `local:basalt-ada/config`. Risk: a bad config could prevent Basalt-Ada from loading correctly. The change is reversible by restoring the previous backup of the live config. No secrets are written and no network/publish action occurs.
>
> **If you reject:** Nothing is copied and the live config stays exactly as it is. I will stop and report the rejection; any later attempt will need a fresh authorization request.

Verbatim ledger card (shown immediately after, unchanged/auditable):

```
==================== HUMAN AUTHORIZATION REQUEST ====================
Auth-Id:       ha-20261229220000-00000000
Operation:     config.deploy
Target:        local:basalt-ada/config
Scope:
  - deploy
  - verify
Consequences:  Copy approved config/opencode.json.template to the live Basalt-Ada config path on this machine.
Expires:       2026-12-29T22:15:00Z (900s)
Requester:     Oscar (orchestrator)
---------------------------------------------------------------------
To APPROVE, respond with an explicit, unambiguous approval
(e.g. "approved - <operation> as scoped above").
To REJECT, respond with an explicit rejection and a reason.
Silence, ambiguity, conditions or inferred intent do NOT authorize.
No action will be taken until an explicit approval is recorded.
======================================================================
```

The field values above are illustrative; the real card is the exact output of `human-auth.ps1 new` and must be presented verbatim.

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
.\human-auth.ps1 decide -Id <id> -Decision approved -By Blueblade11 -Response "Approved: merge PR 42"
.\human-auth.ps1 consume -Id <id> -Operation github.pr.merge -Target org/repo#42 -Scope merge,verify
gh pr merge 42 --squash
gh pr view 42 --json state > pr.json
.\human-auth.ps1 verify-result -Id <id> -Artifact pr.json -Expect state=MERGED
.\human-auth.ps1 complete -Id <id> -Outcome success -Evidence "merged PR 42"
```

## Limitations

- Helper does not execute the operation itself; caller must run gh/git commands.
- Read-back verification requires caller-supplied artifact/expectations.
- No distributed locking across machines; single-writer lock is local.
- Time injection via `-Now` is for tests; production uses system clock.