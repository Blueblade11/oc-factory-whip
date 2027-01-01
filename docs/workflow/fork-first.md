# Fork-first workflow (public repos)

Owner directive 2026-12-27 (issue #911 / T1026; resident `AGENTS.md` hard invariant 8).
Applies to all development work on public repositories. See
[`github-identity.md`](github-identity.md) and
[`skills/harness-rules/events/issue-targets.md`](../../skills/harness-rules/events/issue-targets.md).

## Five steps

1. **Fork under `Blueblade11`** the public repo to work on.
2. **Clone that fork locally** — `origin` = the `Blueblade11` fork, `upstream` = the parent.
3. **Issues and PRs live on our fork**, never on the parent. Bug reports needing
   upstream maintainer attention are the explicit owner-directed exception.
4. **Sync fork <-> parent often** — fetch and fast-forward the fork's tracking
   branch from `upstream` before branching; push verified work to the fork.
5. **Draft a PR only AFTER functionality is certified**, for owner review.
   Upstream-facing drafts require explicit owner approval (invariant 7 publish gate).

## Deterministic check (0 LLM tokens)

```powershell
pwsh tools/fork-first-guard.ps1 [-Repo <path>] [-PushRemote <name|url>] [-ApprovedUpstreamReason '<owner grant>']
pwsh tools/fork-first-guard-tests.ps1
```

- `origin` must resolve to a `github.com/Blueblade11/<repo>` remote; when
  `upstream` is set it must be a distinct GitHub parent repo.
- Remotes are compared by parsed `(host, owner, repo)` identity
  (percent-encoded host, owner, and repo segments decoded with
  `[uri]::UnescapeDataString`, lowercased, backslashes converted to slashes,
  repeated `.git` suffixes and trailing slashes stripped, https/ssh/port
  normalized, and GitHub host aliases canonicalized to `github.com`: `www.`,
  trailing dot, and `*.github.com` git hosts such as `ssh.github.com`), so URL,
  host-alias, and percent-encoded-path aliases of `upstream` (e.g.
  `%44umiFlex/pixel-mascots`) are denied by `-PushRemote` and origin
  classification alike. A host that does not decode to a plain hostname, or an
  owner/repo segment that does not decode to a single plain path segment
  (malformed percent escapes such as `%zz`/trailing `%`, double-encoded values
  such as `%2544`, or decoded `/`, `\`, whitespace, control chars, or `%`), is
  unparseable and fails closed.
- Missing, unparseable, or same-as-upstream remotes fail closed (exit 2).
  `-PushRemote upstream` is refused, and an unparseable `-PushRemote` (when
  `upstream` is set) is denied rather than allowed.
- **No `upstream` remote -> ALLOW (intended):** a repo with only a
  `github.com/Blueblade11/<repo>` `origin` is treated as an owned repo / not a
  fork setup. Consequently a direct third-party clone with only `origin` and no
  `upstream` is currently allowed; this is an explicit known limitation of the
  guard, not enforced fork-first on unconfigured clones.
- `-ApprovedUpstreamReason '<owner approval reference>'` is the explicit override
  for approved upstream-facing work; logged as `[ALLOW-OVERRIDE]`. **Known risk:**
  the override is stdout-only and not ledger-bound (any caller can supply a
  reason string; it is not verified against the human-auth ledger).
