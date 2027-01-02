# human-auth workflow

## Detect + identify boundary

Determine the exact operation, target, scope, and consequences. Do not proceed with vague scopes.

## Present (new)

```
human-auth.ps1 new -Operation <op> -Target <target> -Scope <s1>,<s2> -Consequences "<text>" [-TtlSeconds N] [-Now <iso>]
```

Prints an Auth-Id and a presentation card including the scope hash.

**Presentation order (required, D-241):** lead with a plain-language preamble, then show the verbatim ledger card as an appendix. The preamble makes the request comprehensible; the verbatim card preserves auditability. Do not replace the card and do not paraphrase its fields.

The plain-language preamble MUST cover:
1. **What will happen** - the concrete operation in plain terms (what will be done, to which exact target).
2. **Why human authorization is required** - the policy/reason this action cannot proceed without explicit approval.
3. **What changes** - the system/machine/repo state that will change if approved (and what will not change).
4. **Risk and exact scope** - the blast radius, the exact scope boundary, and any irreversible effects.
5. **If you reject** - what happens on rejection (the operation does not run; no state changes; a fresh request is needed to try again).

Immediately after the preamble, present the ledger card **verbatim** (the exact card text produced by `new`).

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

Lint the composed presentation (read-only, 0-token) before sending it to the human:

```
human-auth.ps1 lint-preamble -Text "<preamble + verbatim card>"   # or -File <presentation.md>
```

Exit codes: 0 = all five sections present in order with non-empty bodies before the ledger card; 1 = findings listed on stderr; 2 = usage error. The linter never reads or writes ledger state and never changes decision parsing.

## Approve (decide)

Native ask gate first, then:

```
human-auth.ps1 decide -Id <id> -Decision approved -By <human> -Response "<explicit approval text>"   # or -Decision rejected
```

Only an unambiguous affirmative records Approved. Empty/question/conditional/negative => Rejected (fail-closed). A second decide is refused.

## Execute (check + consume)

```
human-auth.ps1 check -Id <id> -Operation ... -Target ... -Scope ...
human-auth.ps1 consume -Id <id> -Operation ... -Target ... -Scope ...
```

Scope must be re-presented exactly (order-insensitive). Mismatch refuses. Single-use: second consume refused.

## Verify (verify-result)

```
human-auth.ps1 verify-result -Id <id> -Artifact <file.json> -Expect "Key=Value;Key2=Value2"
```

For GitHub, use `-Artifact` with `gh pr view --json` output and `-Expect` pairs (semicolon-separated; nested keys with dots). Wrong expectations fail verification (exit 1).

## Complete / discard

```
human-auth.ps1 complete -Id <id> -Outcome success|failure -Evidence "<text>"
human-auth.ps1 discard -Id <id> [-Reason <text>]
```

Complete auto-discards authorization. Failed operation completes with failure evidence, then requires fresh authorization for retry.

## Expiry / sweep

```
human-auth.ps1 expire [-Now <iso>]
```

Lazy expiry on check/consume; sweep marks overdue. TTL bounds enforced (min/max).

## Redaction

```
human-auth.ps1 redact -Text "<text>"   # or -File <path>
```

Masks tokens/keys/private keys. Ledger stores redacted values only.