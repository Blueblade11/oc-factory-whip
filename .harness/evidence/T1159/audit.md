# T1159 post-merge audit of T1139 (#1151) T-17a/T-17a2 de-flake — GAP: PR #1158 NOT MERGED

Base audited: origin/main @ f000fe3 (Merge pull request #1202, 2026-12-31)
Verdict: **GAP** — the T1139 de-flake is not on current main; the audit's
targeted-race + full-suite runs are gated on PR #1158 being merged and were
therefore not executed.

## Exact gap

- T1139 fix commit `55483ef` ("T1139(#1151): de-flake T-17a/T-17a2
  concurrent-claim by quoting space-bearing Start-Process args") is **not an
  ancestor of origin/main** (`git merge-base --is-ancestor 55483ef origin/main`
  exit 1). It is reachable only from `origin/worktree-implementer-adfw74`.
- PR #1158 head = `637f4cd` (merge of origin/main into
  `worktree-implementer-adfw74`); `refs/pull/1158/head` resolves to `637f4cd`.
  `git merge-base --is-ancestor 637f4cd origin/main` exit 1; no merge commit
  for #1158 exists in any ref (`git log --all --grep=#1158` empty).
- PR #1158 branch is 6 commits ahead of its merge-base `08aa742`
  (incl. 55483ef) and **45 commits behind** origin/main @ f000fe3.
- Current main still carries the unquoted Start-Process args at
  `modules/factory-core/engine/harness-tests.ps1` lines ~657-658:
  `-ArgumentList @('-NoProfile', ..., '-File', $script:Harness, 'claim',
  '-Project', $p, ...)` — `$script:Harness` / `$p` split across the
  space-bearing `F:\Opencode Projects\...` path, so both race children die
  before claiming (winners=0, status=Ready) and T-17a/T-17a2 fail on a
  space-bearing checkout root.
- The fixed form in PR #1158 (`$raceArgsA`/`$raceArgsB` quoting any token
  matching `\s`) is absent from main.

## Checks run on current main (worktree root, PowerShell 7)

| Check | Command | Outcome |
|---|---|---|
| Manifest/root-module drift guard | `pwsh -NoProfile -File tools/root-module-drift-guard.ps1` | exit 0 — OK (0 errors) |
| Factory modules verify | `pwsh -NoProfile -File tools/factory-modules.ps1 verify` | exit 0 — PASS: 9 module(s) verified |

Not run (conditional on PR #1158 merge): 12+ consecutive targeted T-17a/T-17a2
race passes, full `harness-tests.ps1`.

## Required follow-up

Merge PR #1158 (or rebase `worktree-implementer-adfw74` onto current main,
resolve/refresh `modules/factory-core/manifest.json` digest for
`engine/harness-tests.ps1` if drifted, then merge), then re-run T1159:
targeted race proof x12+ and full harness-tests.ps1 expecting 0 T-17a/T-17a2
failures.
