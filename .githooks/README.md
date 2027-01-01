# .githooks (T1020/#992)

Shared local hook entrypoint (warn-only unless explicitly graduated).

## Install (one-time per clone/worktree)

```sh
git config core.hooksPath .githooks
```

## Current gates

- `pre-push` section 1: markdown token-delta gate (warn-only, T1020/#992). Reports per-file bytes + chars/4 token delta vs base for changed `*.md`; flags always-loaded budget breaches but **never blocks** the push.
- `pre-push` section 2: secret + PII diff scan (**blocking**, T986/#953 via `tools/push-pii-scrub-scan.ps1`). Fails the push on any non-allowlisted finding; recorded override: `PUSH_PII_SCRUB_OVERRIDE="reason (8+ chars)" git push`.

## Notes

- Warn-only gates stay warn-only by default; graduation to blocking requires an explicit owner-reviewed decision (the #953 PII scan is already blocking per its own issue).
- Future sections: #990 clot advisory (add to the same pre-push entrypoint).
