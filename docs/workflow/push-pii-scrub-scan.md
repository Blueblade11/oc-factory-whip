# Push secret + PII diff scan (T986 / #953)

Deterministic, fail-closed pre-push scanner for secrets and PII/local-state
shapes, mirrored in CI. It scans the lines added by the commits/diff being
pushed (plus commit messages) and exits non-zero when any finding is not
allowlisted. No inference is involved.

## Tool

`tools/push-pii-scrub-scan.ps1` (module source:
`modules/factory-tools/tools/push-pii-scrub-scan.ps1`; tests:
`tools/push-pii-scrub-scan-tests.ps1`). Compatible with PowerShell 5.1 and 7.

Modes (select exactly one):

| Mode | Use |
|---|---|
| `-Staged` | scan the staged diff (`git diff --cached`) |
| `-Range <a..b\|a...b\|rev>` | scan commits in a range (single rev = commits not in remotes) |
| `-Base <a> -Head <b>` | scan commits in `a..b` (zero base = commits not in remotes) |
| `-RefsFile <path>` / `-RefsFromStdin` | scan pre-push ref lines from git |

Exit codes: `0` clean or fully allowlisted, `1` unallowlisted findings, `2`
usage/IO/scanner/allowlist error (fail-closed). The report lists
`file:line [rule] (category)` and never prints the matched value.

## Pattern classes

Secret rules (reuse and extend `tools/secret-redaction.ps1` shapes):

- `private-key-block` - `-----BEGIN ... PRIVATE KEY-----` blocks
- `github-token` - `ghp_`/`gho_`/`ghu_`/`ghs_`/`ghr_` tokens, `github_pat_` tokens
- `api-key-sk` - `sk-...` API keys
- `bearer-token` - `Bearer <token>` values
- `jwt` - three-segment `eyJ...` JWTs
- `aws-access-key` - `AKIA...` keys
- `slack-token` - `xox?-...` tokens
- `password-assignment` - `password=`, `pwd:`, `api_key=`, `token=`, `secret=` values
- `connection-string` - `Server=...;Database=...` / `User Id=` / `Password=` chains
- `url-userinfo` - `scheme://user:pass@host` credentials
- `cli-secret-arg` - `--api-key <value>`, `--token <value>`, `--password <value>`

PII / local-state rules:

- `email` - email addresses (public author emails can be allowlisted)
- `home-path-windows` - `C:\Users\<name>` absolute home paths
- `home-path-unix` - `/home/<name>` and `/Users/<name>` absolute paths
- `phone-number` - `555-123-4567`-shaped numbers
- `machine-hostname` - `DESKTOP-xxxxxxx` / `LAPTOP-xxxxxxx` host names
- `unc-host-path` - `\\host\share` UNC paths
- `local-state-path` - absolute paths into `.harness/`, `evidence-tNNN`,
  `AppData\Local\opencode`, `.local/share/opencode`, or `evidence-tNNN` dirs
- `private-name` - literal private repo/project names from `privateNames`

Placeholders such as `C:\Users\<user>` and redacted values such as
`password: "***REDACTED***"` are not flagged.

## Allowlist

Default file: `tools/push-pii-scrub-allowlist.json` (override with
`-AllowlistPath`). Schema:

```json
{
  "schema": 1,
  "privateNames": ["internal-project-name"],
  "allow": [
    { "rule": "email", "path": "docs/**", "contains": "public@example.com", "reason": "public author email" },
    { "path": "tests/fixtures/*.txt", "reason": "synthetic fixtures" }
  ]
}
```

Rules for entries:

- `reason` is required and non-empty; `rule` defaults to `*`.
- At least `path` or `contains` is required; both must match when present.
- `path` is a repo-relative glob (`*` within a segment, `**` across segments).
- `contains` is an exact (case-sensitive) substring of the added line.
- Malformed JSON, missing reasons or entries without `path`/`contains` fail
  closed (exit `2`).

## Install (hook) and CI mirror

- Hook: `.githooks/pre-push` invokes the scanner with the pushed refs.
  Enable it per clone with `git config core.hooksPath .githooks`;
  `tools/bootstrap.ps1` sets this automatically for a primary checkout
  (worktrees share the repo config and inherit it).
- CI: `.github/workflows/ci.yml` preflight runs the same scanner over the
  PR/push diff as a second line (`.github/**` is G7, human review on merge).

## Override (recorded)

For a legitimate exception, push with a documented reason:

```powershell
$env:PUSH_PII_SCRUB_OVERRIDE = "reason recorded in the override log"
git push
```

A reason of at least 8 characters suppresses findings, appends a record to
`<git-dir>/push-pii-scrub-override.log` (UTC time, reason, finding summary),
and exits 0. Shorter or empty reasons do not override.

## Tests

```powershell
pwsh -NoProfile -File tools/push-pii-scrub-scan-tests.ps1
```

Covers every pattern class (positive and negative), allowlist
parsing/matching/fail-closed behaviour, CLI exit codes and the tracked hook in
a temp repo with a real `git push` to a bare remote (clean pass, email,
user-path and token commits blocked, commit-message scan, allowlisted pass,
recorded override).
