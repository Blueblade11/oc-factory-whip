# Swarm throughput: continuous dispatch and merge queues

On-demand design for reducing swarm dispatch and merge stalls with deterministic,
zero-inference helpers. No model calls are involved in either queue.

## Root causes

| Stall | Evidence | Effect |
| --- | --- | --- |
| Every merge to `main` invalidates open PR checks | `.github/workflows/ci.yml:289-292` aggregates `selftest_ps7`, `dispatch_ps7`, and `targeted_tool_tests` into the required `selftest` check; `modules/factory-tools/tools/merge-readiness.ps1:193-194` requires `mergeable=MERGEABLE` and `mergeStateStatus=CLEAN` | Open PRs go `BEHIND` after each merge and cannot merge until someone updates their base |
| Base updates are manual | `modules/factory-tools/tools/merge-readiness.ps1` is read-only and gates on `CLEAN` (`:187-194`); no tool refreshed `BEHIND` branches | Merge lane drains one PR at a time through manual worktree fetch/merge/push loops |
| Dispatch is snapshot-only | `modules/factory-core/engine/harness.ps1:1951-1980` computes slots and a single `next -Json` result; `tools/auto-dispatch.ps1:321-382` plans only when invoked; `tools/dispatch-queue.ps1:100-157` tickets are added/removed manually | Tasks promoted to `Ready` (or unblocked by deps) wait for the next manual dispatch pass |
| Capacity defaults are static | `modules/factory-core/engine/harness.ps1:1956` (`budgetMax = 20`); `modules/factory-tools/tools/agent-budget.ps1:44` (`MaxTotal = 20`); `tools/auto-dispatch.ps1:361` (`maxParallel = 20`) | Board and budget headroom is only recomputed on demand |
| State lock contention | `modules/factory-core/engine/harness.ps1:1208-1240` (`.harness/state.lock`, 10s default wait); `harness.ps1:7680-7681` runs `Sync-FromGitHub` before `next`/`claim` when GH is authoritative | Concurrent dispatch/sync calls fail or stall on the shared lock |
| Owner lease expires quickly | `modules/factory-core/engine/harness.ps1` (`OwnerTtlMinutes = 3`, idle TTL since the last guarded write — T1208/#1208); `tools/dispatch-gate.ps1` returns `NO-OWNER`/`OWNER-CONFLICT` with exit 2 | Dispatch stays blocked until the owner lease is renewed (a guarded mutation auto-acquires) or expires idle |
| Host-load gate holds without a built-in wait | `tools/dispatch-gate.ps1:177-178` load thresholds; `tools/dispatch-gate.ps1:1186` maps non-`GO` to exit 2 | Callers must poll manually; nothing bounds and retries the wait |
| Stale budget slots suppress dispatch | `modules/factory-core/engine/harness.ps1:4200-4210` counts slots without expiry; reaping only happens inside `agent-budget.ps1` (`modules/factory-tools/tools/agent-budget.ps1:252-260`) | Expired slots can look active and suppress dispatch until reaped |

## `tools/swarm-queue.ps1`

Read-only, deterministic poller that emits dispatch-ready work items for the
orchestrator. It never claims, starts, or merges anything and never waits on CI.

Order of admission checks:

1. **Owner lease** (local check matching the engine: PID liveness, heartbeat age
   <= `-OwnerTtlMinutes`, caller `-SessionID` / `$env:OPENCODE_SESSION_ID`).
   Missing/stale lease -> `NO-OWNER`; other live session or corrupt lease ->
   `OWNER-CONFLICT` (fail closed). Status is returned as `owner.status`.
2. **Harness snapshot** via `harness.ps1 next -Project <p> -Json`. Global pause
   or harness refusal -> `HOLD` with exit 2 (no gate probe).
3. **Slots**: `min(maxParallel - inFlight, budgetSlots)`, optionally capped by
   `-MaxParallel` and `-MaxItems`. Budget state is read read-only from
   `-BudgetStatePath` / `$env:AGENT_BUDGET_STATE_PATH` /
   `orchestration/state/agent-budget.json`; slots whose `lease_expires_at` is in
   the past are ignored, corrupt state grants zero slots.
4. **Dispatch gate** probe: `dispatch-gate.ps1 -Json -NoRecord` (plus `-Now`,
   `-SessionID`, `-OwnerStatePath`). Non-`GO` verdicts hold the queue:
   `HOLD`/`NO-OWNER`/`OWNER-CONFLICT` exit 2, `BLOCK` exit 3.
5. **Task validation** against `.harness/tasks.json`: task must exist, be
   `Ready`, all `deps` must be `Completed`, and claimed `files` must not overlap
   in-flight (`Assigned`/`InProgress`) or already selected tasks. Rejected
   candidates are listed in `deferred` with a reason.

Output is compact canonical JSON (`-Json`) with `generated_at`, `project`,
`dry_run`, `status`, `gate_verdict`, `gate_reason`, `owner`, `board`, `budget`,
`effective_slots`, `items`, `deferred`, and `reason`. `-DryRun` always probes
with `-NoRecord` and reports `dry_run=true`. `-Once` is a single pass; `-Loop`
polls every `-IntervalSec` until items are ready, a stop verdict occurs, or
`-MaxMinutes` elapses (timeout exit 3). Exit codes: 0 GO plan emitted (items may
be empty), 2 HOLD/owner, 3 BLOCK/error/timeout.

## `tools/merge-queue.ps1`

Single pass over open PRs using `gh pr list --state open --json ...`. `selftest
pass` means a rollup entry named/context `selftest` with `SUCCESS`. Only PRs
targeting `-BaseBranch` (default `main`) that are not drafts are eligible.

| PR state | Action |
| --- | --- |
| `mergeStateStatus=CLEAN`, selftest pass, `mergeable=MERGEABLE` | Merge through the PR merge API: `gh pr merge <n> --merge --match-head-commit <sha>` (never `--admin`, never `--auto`) |
| `BEHIND`, selftest pass, `mergeable=MERGEABLE` | Resolve the linked worktree for `refs/heads/<head>` from `git worktree list --porcelain`; require clean status; run `git -C <wt> fetch <remote> <base>`, `git -C <wt> merge --no-edit <remote>/<base>`, then `git -C <wt> push <remote> HEAD:refs/heads/<head>` |
| Merge conflict during base update | Collect conflicted paths with `git diff --name-only --diff-filter=U`, run `git merge --abort`, report `status=conflict` with `conflict_paths` |
| `DIRTY` | Report explicit conflict without touching git |
| Missing/dirty worktree, failed selftest, draft, wrong base, non-mergeable | `blocked` or `skipped` with a reason |

An updated PR is never merged in the same pass: CI must re-run `selftest` on the
new head and the PR must become `CLEAN`. `-DryRun` reports `would-merge` /
`would-update` without running git mutations or `gh pr merge`. Exit codes: 0
pass completed (including reported conflicts), 1 git/gh command failure, 2
usage or `gh` missing/query failure (fail closed).

## Tests and CI wiring

- `tools/swarm-queue-tests.ps1`: hermetic fixtures under `$env:TEMP`; mock
  harness (`MOCK_HARNESS_NEXT_FILE`, `MOCK_HARNESS_EXIT`) and mock gate
  (`MOCK_GATE_VERDICT`, `MOCK_GATE_LOG`, sequence envs). Covers GO plan,
  slot/budget math, expired/corrupt budget, gate verdicts and `-NoRecord`,
  owner lease states, board validation (status, deps, file overlaps), pause,
  harness failure, missing gate, `-DryRun` determinism, and bounded `-Loop`.
- `tools/merge-queue-tests.ps1`: builds a throwaway bare origin, clone, and
  linked worktrees under `$env:TEMP`; mock `gh.cmd` reads
  `MOCK_GH_LIST_JSON` and logs arguments. Covers DryRun inventory, real base
  update, conflict abort and path reporting, PR API merge arguments,
  never-`--admin`, no direct `main` push, merge failure exit 1, missing gh /
  list failure exit 2.
- `.github/workflows/ci.yml` (`dispatch_ps7`, `:228-239`): runs both suites and
  archives logs in `dispatch-logs-pwsh7`. `tools/check.ps1` also maps changed
  sibling scripts to these suites automatically.

## Usage

```powershell
# One pass, machine-readable plan for the orchestrator
pwsh tools/swarm-queue.ps1 -Project . -Once -Json -DryRun

# Bounded wait for gate/slots to open
pwsh tools/swarm-queue.ps1 -Project . -Loop -IntervalSec 45 -MaxMinutes 30 -Json

# Merge queue pass (preview first)
pwsh tools/merge-queue.ps1 -RepoPath . -Once -DryRun
pwsh tools/merge-queue.ps1 -RepoPath . -Repo owner/name -Once -Json
```
