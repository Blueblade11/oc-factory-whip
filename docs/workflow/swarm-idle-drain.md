# Swarm idle-capacity drain protocol

On-demand operating doc for the deterministic, zero-inference guard that makes
idle-slot starvation impossible (owner shift-left, 2026-12-31). No model or
LLM is ever invoked by this guard or by the cron commands below (D-255).

## Problem

An orchestrator paused dispatch to wait on CI while `MaxParallel=20` dispatch
slots sat empty and Ready tasks were available. CI and dispatch are independent
lanes: waiting for a check must never stop a dispatch pass.

## Orchestrator rule

**Never pause dispatch to wait on CI - CI is parallel lane.**

- Dispatch Ready, conflict-free tasks whenever free slots exist.
- Let CI run in parallel; the merge queue handles base updates and clean PR
  merges on its own cadence.
- A check still pending is not a reason to leave dispatch slots idle.

## Capacity scope (owner-approved)

- Owner-approved `MaxParallel=40` is the dispatch slot ceiling used by the
  board and agent budget (`effective_slots` from `swarm-queue.ps1`); the
  owner-raised live value is read from the host/board config (`maxParallel`),
  never a hardcoded constant.
- D-249's cap of 2 is scoped to **host-local model/worker slots** (the local
  resident server's max-running/slots=2), not to the swarm board's
  `MaxParallel` or the guard's `effective_slots`. Do not re-apply a cap-2
  limit to swarm dispatch; that stale confusion caused empty slots.

## Guard: `tools/swarm-idle-guard.ps1`

Deterministic, read-only, PS 5.1 + PS 7 compatible. It reads the canonical
queue snapshot from `tools/swarm-queue.ps1 -Once -Json` (or an injected
`-QueueJson` path/inline JSON or `-QueueScript` path for tests), compares
`effective_slots > 0` with `items.Count > 0`, and emits compact canonical JSON.

| Verdict | Condition | Exit |
| --- | --- | --- |
| `IDLE_CAPACITY` | free slots > 0 and dispatch-ready items > 0 | 1 |
| `SATURATED` | items exist but effective slots <= 0 | 0 |
| `EMPTY` | zero dispatch-ready items | 0 |
| `HELD` | queue returned HOLD / NO-OWNER / OWNER-CONFLICT / BLOCK | 0 |
| `ERROR` | parse/IO/queue error (fail closed) | 2 |

`IDLE_CAPACITY` output includes exact `task_ids` and `dispatch_plan` entries
with `task_id`, `agent`, `priority`, `issue`, `files`, a short
`brief_template`, and an `isolation_reminder` (work only inside the worker's
own worktree; never run `git -C` on any path outside it). Non-actionable
outputs carry no dispatch plan; exit 1 is the actionable signal.

Bounded watcher mode for foreground/zero-token waits:
`-Loop -IntervalSec 45 -MaxMinutes N` polls until `IDLE_CAPACITY` (exit 1) or
the deadline (emit last verdict, exit 0). Parse/IO errors still exit 2 at once.

Example:
```powershell
pwsh -NoProfile -File tools/swarm-idle-guard.ps1 -Project . -Once -Json
pwsh -NoProfile -File tools/swarm-idle-guard.ps1 -Project . -Loop -IntervalSec 45 -MaxMinutes 30 -Json
```

## Recommended zero-token cron wiring

Cron entries are shell actions (no model inference, no resident-model calls).
Register through the OpenCode cron mechanism (see `docs/workflow/cron-registry.md`)
with these exact command lines from the repository root:

- (a) Idle-capacity guard, every 5 minutes (`*/5 * * * *`):
  ```
  pwsh -NoProfile -File tools/swarm-idle-guard.ps1 -Project . -Once -Json
  ```
  Exit 1 means dispatch-ready tasks exist with free slots: consume
  `task_ids`/`dispatch_plan` and dispatch immediately (up to `idle_slots`).
- (b) Merge queue pass, every 5 minutes (`*/5 * * * *`):
  ```
  pwsh -NoProfile -File tools/merge-queue.ps1 -RepoPath . -Once
  ```
  Updates BEHIND bases and merges CLEAN PRs through the PR merge API; never
  blocks dispatch and never waits for CI in the same pass.

Both commands are bounded single passes (`-Once`); a failure surfaces as a
nonzero exit code instead of stalling dispatch.

## Tests and CI

- `tools/swarm-idle-guard-tests.ps1`: hermetic temp-fixture suite (both PS 5.1
  and PS 7); covers verdicts/exit codes, exact task IDs and dispatch plan
  fields, `-QueueJson`/`-QueueScript` seams, fail-closed parse/IO errors, and
  bounded `-Loop`.
- `.github/workflows/ci.yml` preflight runs the suite fail-closed on every PR.
## Cron single-instance wrapper for the `*/5` crons (T1174)

Registered `*/5` crons wrap the same two jobs whose direct invocations are
documented in "Recommended zero-token cron wiring" above; the wrapper adds
single-instance locking and a CI gate with 0 model tokens.


On-demand reference for the two zero-token `*/5` cron jobs that keep the swarm
draining while the orchestrator is idle:

| Cron name | Target script | Cadence (UTC) |
|---|---|---|
| `swarm-idle-guard` | `tools/swarm-idle-guard.ps1` | `*/5 * * * *` |
| `merge-queue` | `tools/merge-queue.ps1` | `*/5 * * * *` |

Both jobs are wrapped by the shared deterministic guard
[`tools/cron-single-instance.ps1`](../../tools/cron-single-instance.ps1), which
enforces two invariants with 0 model tokens:

1. **Single instance** - a cron never starts a second copy of itself while an
   earlier invocation is still running.
2. **No base update while PR CI is in progress** - the wrapped run is skipped
   while any open PR has a CI check still pending/queued/in-progress
   (fail-closed when the CI state cannot be probed).

This document is on-demand: it is not always-loaded context.

### Exact `*/5` cron commands

Registered as OpenCode shell automations (`type: "shell"`, UTC, timeout
5 minutes) on Basalt-Ada; the machine repo root is `D:/oc-factory-whip`.
Exact `command` strings:

```text
pwsh -NoProfile -File "D:/oc-factory-whip/tools/cron-single-instance.ps1" -Name swarm-idle-guard -StaleAfterSec 900 -CiGate -Repo Blueblade11/oc-factory-whip -Script "D:/oc-factory-whip/tools/swarm-idle-guard.ps1"
pwsh -NoProfile -File "D:/oc-factory-whip/tools/cron-single-instance.ps1" -Name merge-queue -StaleAfterSec 900 -CiGate -Repo Blueblade11/oc-factory-whip -Script "D:/oc-factory-whip/tools/merge-queue.ps1"
```

Equivalent `config/cron-registry.json` `shell` shorthand (rebased to `$root` by
`tools/migrate-scheduled-tasks-to-crons.ps1`; `-Script` resolves relative to
the repo root when not rooted):

```text
tools/cron-single-instance.ps1 -Name swarm-idle-guard -StaleAfterSec 900 -CiGate -Repo Blueblade11/oc-factory-whip -Script tools/swarm-idle-guard.ps1
tools/cron-single-instance.ps1 -Name merge-queue -StaleAfterSec 900 -CiGate -Repo Blueblade11/oc-factory-whip -Script tools/merge-queue.ps1
```

Code Mode creation payload for each (orchestrator-only, after the target
scripts exist):

```js
await tools.automation.create({
  name: "swarm-idle-guard",
  trigger: { type: "cron", cron: "*/5 * * * *", tz: "UTC" },
  action: { type: "shell", command: 'pwsh -NoProfile -File "D:/oc-factory-whip/tools/cron-single-instance.ps1" -Name swarm-idle-guard -StaleAfterSec 900 -CiGate -Repo Blueblade11/oc-factory-whip -Script "D:/oc-factory-whip/tools/swarm-idle-guard.ps1"' },
  timeout: "5 minutes"
});
await tools.automation.create({
  name: "merge-queue",
  trigger: { type: "cron", cron: "*/5 * * * *", tz: "UTC" },
  action: { type: "shell", command: 'pwsh -NoProfile -File "D:/oc-factory-whip/tools/cron-single-instance.ps1" -Name merge-queue -StaleAfterSec 900 -CiGate -Repo Blueblade11/oc-factory-whip -Script "D:/oc-factory-whip/tools/merge-queue.ps1"' },
  timeout: "5 minutes"
});
```

Arguments for the wrapped script go through `-ScriptArgs` as one quoted
string; the helper tokenizes it (whitespace separated, quotes preserve
spaces), e.g. `-ScriptArgs "-BaseUpdate -Quiet"`.

### Single-instance lock

- Lock file: `<LockDir>/<Name>.lock` (JSON metadata: `name`, `pid`,
  `processStartUtc`, `host`, `startedAtUtc`, `token`, `script`).
- Lock dir default: `$env:OC_CRON_LOCK_DIR`, else
  `<repo>/.harness/cron-locks` (`<repo>` = parent of `tools/`); override with
  `-LockDir` (hermetic tests use a temp dir).
- Acquire is publish-atomic: metadata is written to a temp file and moved to
  `<Name>.lock`; exactly one concurrent contender wins the move.
- If the lock is held by a live, unexpired owner the helper prints
  `cron-single-instance: <name> skip - earlier run still in progress ...` and
  exits 0 without running the wrapped script.
- The lock is released in a `finally` block (also when the wrapped script
  fails); release deletes the file only when its `token` still equals the
  caller's token, so a stolen/reclaimed lock is never deleted by its old
  owner.

#### Crash-safe stale-lock expiry

A lock is judged stale (and reclaimed on the next run) when any of these is
true, checked in this order:

| Reason | Condition | Meaning |
|---|---|---|
| `stale-expired` | lock age > `-StaleAfterSec` (default 900s = 15 min) | hung owner; a `*/5` run should never take 15 min |
| `stale-owner-dead` | owner `pid` does not exist, or its process start time differs from `processStartUtc` (PID reuse) | crashed run; reclaimed immediately, no need to wait for expiry |
| `stale-invalid-metadata` | lock file empty/corrupt/unreadable | crash residue; never published by a healthy acquire |

Reclaim is token-checked: the file is deleted only when the token still
matches the token that was judged stale; the next acquire attempt then
publishes a fresh lock. A crashed `*/5` run therefore never blocks later
runs, and a hung run self-heals after `-StaleAfterSec`.

Inspect a lock without side effects:

```powershell
pwsh -NoProfile -File tools/cron-single-instance.ps1 -Name merge-queue -Status -Json
```

### No base update while PR CI is in progress

`-CiGate` runs `gh pr list --state open --limit 100 --json
number,statusCheckRollup --repo <Repo>` before acquiring the lock and skips
the whole run (exit 0, `skip - ci-in-progress (...)`) while any open PR has a
check that is still running or waiting to run:

- `statusCheckRollup` / `gh pr checks` fields: `status` or `state` in
  `IN_PROGRESS`, `QUEUED`, `PENDING`, `WAITING`, `REQUESTED`, `EXPECTED`, or
  `bucket == "pending"`.
- Completed checks (`COMPLETED` + any conclusion, `SUCCESS`, `FAILURE`,
  `ERROR`) are not in progress.
- Fail-closed: if the CI state cannot be determined (no rollup source, `gh`
  missing/unauthenticated/non-zero exit, invalid JSON) the probe reports
  `InProgress = true` with a non-empty `ProbeError`, and `-CiGate` skips the
  run (`skip - ci-state-unknown (...)`). A base update is never performed on
  an unknown CI state.

`merge-queue` and `swarm-idle-guard` still enforce their own per-PR merge
readiness (CI green, G1-G8); `-CiGate` only guarantees the local base is not
advanced while a PR's CI run is in flight.

### In-script contract (alternative to the CLI wrapper)

If a target script integrates the guard itself instead of being wrapped by
the CLI, it must NOT also be wrapped on the cron command line (one lock per
cron name). Dot-source before declaring script variables (the helper's param
block runs in caller scope), then:

```powershell
. (Join-Path $PSScriptRoot 'cron-single-instance.ps1')
$lock = Enter-CronSingleInstance -Name 'swarm-idle-guard' -StaleAfterSec 900
if (-not $lock.Acquired) { exit 0 }
try {
    # Base-update gate: never advance the base while PR CI is in progress.
    $raw = & gh pr list --state open --limit 100 --json number,statusCheckRollup --repo Blueblade11/oc-factory-whip 2>$null
    $ci = Get-PrCiInProgress -RollupJson ((@($raw)) -join "`n")
    if (-not $ci.InProgress) { Invoke-BaseUpdate }
    else { Write-Host ("skip base update: " + $ci.PendingCount + " pending check(s) " + $ci.ProbeError) }
}
finally { [void](Exit-CronSingleInstance -Lock $lock) }
```

Pure helpers available when dot-sourced: `Get-CronLockPath`,
`Get-CronLockStatus`, `Enter-CronSingleInstance`, `Exit-CronSingleInstance`,
`Get-PrCiInProgress`, `Test-PrCiInProgress`, `Split-CronArgumentString`.

### Helper exit codes (CLI)

| Code | Meaning |
|---|---|
| `0` | wrapped script succeeded, or the run was skipped (lock held / CI busy / CI state unknown) |
| `N` | wrapped script exit code when it ran and failed |
| `2` | usage / IO error (missing `-Name`, invalid name, missing `-Script`) |
| `3` | `-Status` only: lock held by a live owner |

### Tests and deterministic guards

Hermetic (temp lock dir + temp fixture scripts; no network, no `gh`, no
reachable repo state):

```powershell
pwsh -NoProfile -File tools/cron-single-instance-tests.ps1
pwsh -NoProfile -File tools/syntax-guard.ps1 -File tools/cron-single-instance.ps1
pwsh -NoProfile -File tools/syntax-guard.ps1 -File tools/cron-single-instance-tests.ps1
pwsh -NoProfile -File tools/ps1-bom-guard.ps1 -Paths tools/cron-single-instance.ps1
pwsh -NoProfile -File tools/ps1-bom-guard.ps1 -Paths tools/cron-single-instance-tests.ps1
```

`tools/check.ps1 -ChangedFiles` maps `tools/cron-single-instance.ps1` to
`tools/cron-single-instance-tests.ps1` automatically (targeted tool suites).
