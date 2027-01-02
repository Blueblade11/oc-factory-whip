# Public-remote leak guard (pre-push hook + CI mirror)

Fail-closed guard for pushes to public remotes (T985, #952). Enforces the owner
publish gate (invariant #7, `docs/workflow/human-auth.md`) at the git-native
layer, outside the OpenCode shell permission layer.

## Components

- `tools/publish-leak-guard.ps1` (module source:
  `modules/factory-tools/tools/publish-leak-guard.ps1`) - visibility resolution,
  authorization check, local-only path blacklist, secret-pattern diff scan.
- `.githooks/pre-push` - fast POSIX hook forwarding git's stdin ref lines to the
  guard; installed via `git config core.hooksPath .githooks`.
- `modules/factory-tools/tools/bootstrap.ps1` - sets `core.hooksPath .githooks`
  on the repo checkout when `.githooks/pre-push` is present.
- `.github/workflows/ci.yml` - `Public-remote leak scan` step runs the same tool
  over PR/push diffs with `-SkipRemoteCheck` (G7 `.github/**` review required).

## Visibility resolution (fail-closed)

1. Explicit `-Visibility public|private|unknown` (or `-VisibilityJson` in tests).
2. `gh repo view --repo <owner/name> --json visibility,isPrivate` for hosted remotes.
3. Deterministic URL heuristic: public hosts (`github.com`, `gitlab.com`,
   `bitbucket.org`, `codeberg.org`) => `public`; local/file/loopback => `private`;
   all other hosts => `unknown`.

`private` => allow. `public` => require grant or journalled override, EXCEPT
remotes/repos owned by `Blueblade11`, which are exempt from the grant
requirement per the owner 2026-12-29 carve-out (audit note recorded in the
guard reason/output). `unknown` => refuse unconditionally (even with
`-AllowPublicPush`). Missing push remote, multiple push URLs, or unparseable
target also refuse.

## Authorization for public remotes

Preferred: single-use human-auth grant (target-bound, unexpired, `Approved`):

```powershell
# Create and approve via skills/human-auth/human-auth.ps1, then verify:
pwsh tools/publish-leak-guard.ps1 -AuthId ha-YYYYMMDDHHMMSS-XXXXXXXX
# Consume at the point of no return, immediately before git push:
pwsh tools/publish-leak-guard.ps1 -AuthId ha-YYYYMMDDHHMMSS-XXXXXXXX -ConsumeAuth
```

Canonical grant scope: `-Operation github.push -Target <owner/repo> -Scope push,public-remote`.
`-AuthId` calls `human-auth.ps1 check` (no state change); `-ConsumeAuth` calls
`consume`. A consumed, expired, pending, rejected, or mismatched grant refuses.

## Owner carve-out (Blueblade11)

Pushes to remotes/repos whose owner segment is `Blueblade11` are exempt from
the human-auth grant requirement (owner directive 2026-12-29). The guard records
an audit note (`Blueblade11OwnerCarveout`) in the reason/output. Local-only path
blacklist and secret-pattern scan still apply. All other owners remain fail-closed
and require a grant or journalled override.

Explicit override (owner-only, rare): `-AllowPublicPush -Reason '<>=10 chars>'`.
Appends a JSON line to `~/.config/opencode/state/publish-leak-guard/override.jsonl`
(or `-JournalPath`) with timestamp, target, reason, refs, and changed paths. A
missing reason or failed journal write refuses (fail-closed).

## Local-only path blacklist and secret scan

Applies to public / CI-mirror mode on `-Changes` or pushed-file diffs:

- `.env`, `.env.*`, `*api-key*.txt`, `.pem`, `.key`, `.pfx`, `.p12`, `.secret`,
  `.token`, `.credential`, `state/human-auth/`, `.config/`,
  `.harness/evidence/<task>/raw-*`, `secrets.*`, `*.local.json`, `*.local.yml`.
- High-confidence secret markers in added diff lines: PEM private-key headers,
  `ghp_`, `gho_`, `github_pat_`, `sk-`, long `Bearer` tokens.

Allowlist: `-AllowPath <glob>` (repeatable) exempts specific repo-relative paths
(e.g. `-AllowPath 'docs/workflow/*.md'`). Do not add local state or keys.

## Install and test

```powershell
git config core.hooksPath .githooks
pwsh tools/publish-leak-guard.ps1 -Json        # inspect current checkout decision
pwsh tools/publish-leak-guard-tests.ps1        # hermetic suite (TEMP fixtures only)
```

Exit codes: `0` allowed, `1` refused (fail-closed), `2` usage/internal error.

## Limitations

- Visibility from `gh` reflects GitHub at call time; offline heuristic is
  deliberately conservative (unknown hosts refuse).
- The guard does not execute `git push` or `gh`; callers still follow the
  human-auth publish gate and fork-first policy (invariant #8).
- Local path/diff scanning covers explicit `-Changes`, pushed commits, or
  `-DiffFile`; it is not a full historical repository secret scrub.
- `Get-GuardPushedPaths` fails closed: if `git diff` fails for any pushed ref
  (missing base/`FETCH_HEAD`), the guard refuses instead of skipping the scan.
