# human-auth workflow

## Detect + identify boundary

Determine the exact operation, target, scope, and consequences. Do not proceed with vague scopes.

## Present (new)

```
human-auth.ps1 new -Operation <op> -Target <target> -Scope <s1>,<s2> -Consequences "<text>" [-TtlSeconds N] [-Now <iso>]
```

Prints an Auth-Id and a presentation card including the scope hash. Present this to the human verbatim.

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