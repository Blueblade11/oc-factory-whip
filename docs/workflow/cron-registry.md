# Harness cron registry (T008 / #637)

Owner directive 2026-12-24: harness periodic work runs as **OpenCode crons**
(shell actions, **0 model tokens**) rather than Windows Scheduled Tasks. The
original scheduled tasks were registered on a different machine; this registry
is the authoritative inventory for this machine (Basalt-Ada).

Machine-readable form: [`config/cron-registry.json`](../../config/cron-registry.json).

## Registered crons (UTC)

| Cron name | ID | Schedule | Command | Legacy Windows task | Source doc |
|---|---|---|---|---|---|
| `daily-readme-drift-check` | `aut_2a7b1c359001QRoHKNPt2NxM5k` | `0 8 * * *` | `tools/docs-auto-refresh.ps1` | *(new)* | [`docs-drift-check.md`](docs-drift-check.md) |
| `deepseek-pricegate-watchdog` | `aut_2a7cf600d001MBtF0AZgcsFgRi` | `*/5 * * * *` | `tools/deepseek-gate/watchdog.ps1 -PythonExe "<Python312>\pythonw.exe"` | `DeepSeek-PriceGate-Watchdog` | [`../deepseek-price-gate.md`](../deepseek-price-gate.md) §Watchdog |
| `orchestrator-model-fallback` | `aut_2a7cf6017001b1aGAH2jNg22Xq` | `*/5 * * * *` | `tools/orchestrator-fallback.ps1 -Quiet` | `Orchestrator Model Fallback` | [`orchestrator-fallback.md`](orchestrator-fallback.md) §Deployment |
| `worker-rate-limit-check` | `aut_2a7cf601e001V28GQwCjYszSTZ` | `*/10 * * * *` | `tools/worker-rate-limit-check.ps1` | `OpenCode Worker Rate-Limit Check` | [`worker-model-allocation.md`](worker-model-allocation.md) |
| `worker-model-availability-probe` | `aut_2a7cf6025001sEgsk4e6ShWsNd` | `10 5 * * *` | `tools/worker-model-availability-probe.ps1` | `OpenCode Worker Model Availability Probe` | [`free-model-availability-probe.md`](free-model-availability-probe.md) |
| `grant-new-repo-access` | `aut_2a7cf602b001PIJBkMWywCBCcS` | `0 9 * * *` | `tools/grant-new-repo-access.ps1` | `grant-new-repo-access` | [`github-identity.md`](github-identity.md) |
| `time-routed-model-boundary` | `aut_2a7cf60310014cXQ7NcsJmVusj` | `1 1,4,6,10 * * 1-5` | `tools/model-schedule/set-time-routed-model.ps1 -AtBoundary` | `Time-Routed Model Boundary` | [`../model-time-routing.md`](../model-time-routing.md) §Scheduled trigger |
| `adapter-model-fallback` | `aut_2a7cf6035001Qd3BH3z7DbB7s8` | `*/5 * * * *` | `tools/perry-fallback.ps1 -Quiet` | `Adapter Model Fallback` | [`model-fallback-adapter.md`](model-fallback-adapter.md) |
| `token-spend-alert` | `aut_2b4f4abb4001qhcmGaXZvuvfrr` | `0 6 * * *` | `python tools/token-spend-alert.py --json --quiet` | *(new)* | [`token-efficiency.md`](token-efficiency.md) |
| `daily-rules-token-audit` | `aut_2b507dd19001wRgJe81yTQz3om` | `0 9 * * *` | `tools/rules-token-audit.ps1` | *(new; replaces prompt automation `aut_2aac3e3d5001AD9EGAAu6z9Cgw`, paused/retired 2026-12-27)* | [`harness-token-hygiene.md`](harness-token-hygiene.md) |
| `stale-open-pr-watchdog` *(pending registration)* | *(assigned on create)* | `0 7 * * *` | `tools/stale-open-pr-watchdog.ps1` | *(new)* | [`github-source-of-truth.md`](github-source-of-truth.md) |
| `hung-worker-scan-report` *(pending registration)* | *(assigned on create)* | `*/15 * * * *` | `tools/hung-worker-scan-report.ps1` | *(new)* | [`hung-worker-scan-automation.md`](hung-worker-scan-automation.md) |
| `merge-train` *(pending registration)* | *(assigned on create)* | `*/30 * * * *` | `tools/merge-train.ps1 -Repo Blueblade11/oc-factory-whip -RepoPath . -Fetch -DryRun -Once` | *(new)* | [§Merge drivers and arm-at-push](#merge-drivers-and-arm-at-push) |
| `stack-queue` | `aut_2cc904088001atoUcPz8lUdjvr` | `*/5 * * * *` | `.harness/scripts/stack-queue.ps1 -Rounds 1` (main checkout, absolute) | *(new)* | [§Merge drivers and arm-at-push](#merge-drivers-and-arm-at-push) |
| `stack-queue-arm-only` | `aut_2ce81509a001rbCchVCzvvVg9F` | `* * * * *` | `.harness/scripts/stack-queue.ps1 -Rounds 1 -ArmOnly` (main checkout, absolute) | *(new)* | [§Merge drivers and arm-at-push](#merge-drivers-and-arm-at-push) |
| `swarm-merge-queue-drain` *(paused)* | `aut_2cc1a5413001WlbjupKmkYIRBF` | `*/5 * * * *` | `merge-queue.ps1 -Once` (task worktree, absolute) | *(new)* | [§Merge drivers and arm-at-push](#merge-drivers-and-arm-at-push) |
| `factory-watchdog` | `aut_2ce42e2a0001FcTeGciZQ7MqnC` | `*/10 * * * *` | `.harness/scripts/factory-watchdog.ps1` (main checkout, absolute) | *(new)* | [§Merge drivers and arm-at-push](#merge-drivers-and-arm-at-push) |
| `factory-status-digest` | `aut_2cd604e7d0018A71JsfSD4bMTL` | `*/30 * * * *` | `.harness/scripts/status-digest.ps1` (main checkout, absolute) | *(new)* | [§Merge drivers and arm-at-push](#merge-drivers-and-arm-at-push) |
| `factory-supervisor-tick` *(prompt)* | `aut_2ce42e2ab001TJed3xc6bB99R6` | `*/30 * * * *` | prompt action (supervisor session) — not a shell cron | *(new)* | [§Merge drivers and arm-at-push](#merge-drivers-and-arm-at-push) |
| `factory-supervisor-morning-report` *(prompt, one-shot)* | `aut_2ce42ed18001Z7ZzURUYlXR4uQ` | one-shot `2027-01-01T06:00Z` | prompt action (supervisor session) — not a shell cron | *(new)* | [§Merge drivers and arm-at-push](#merge-drivers-and-arm-at-push) |

Inspect live state with `tools.automation.list` (Code Mode) or
`tools/migrate-scheduled-tasks-to-crons.ps1 -Audit`.

## Operational notes

- Crons are hosted by `opencode.exe serve --service` and persisted in
  `%USERPROFILE%\.local\share\opencode\opencode.db`. They fire only while the
  OpenCode background service is running.
- Every cron uses `action.type = "shell"` — deterministic PowerShell, no model
  inference, no concurrent Basalt-Ada model residency — with the T1155 / #1291
  inventory exception of the two prompt-type supervisor automations
  (`factory-supervisor-tick`, `factory-supervisor-morning-report`), which are
  listed for completeness only.
- `deepseek-pricegate-watchdog` previously had an AtLogOn trigger; with crons,
  logon recovery depends on the OpenCode service being started at logon. On
  this machine `-PythonExe` points at
  `C:\Users\<user>\AppData\Local\Programs\Python\Python312\pythonw.exe`
  because `python.exe` on PATH is the WindowsApps stub with no sibling
  `pythonw.exe`.
- `time-routed-model-boundary` fires at `boundary+60s` UTC for Mon–Fri
  `01:00/04:00/06:00/10:00` windows; `-AtBoundary` default tolerance is 120s
  (T108 / #222).
- `adapter-model-fallback` cadence was undocumented on the source machine;
  5 minutes is a conservative default and is a no-op without an installed
  adapter file.
- `daily-rules-token-audit` (T523 / #682) replaces the old prompt-type
  automation `aut_2aac3e3d5001AD9EGAAu6z9Cgw` ("Daily harness-rules token
  audit"), paused/retired 2026-12-27. It is a shell-only, 0-model-token
  read-only measurement of always-loaded instruction context (`AGENTS.md`,
  `harness-rules` index + event chunks) that writes dated trend reports to
  `.harness/evidence/token-audit/<yyyy-MM-dd>.md`, flags >10% growth or
  threshold breaches and lists T522 offload candidates. No live-config
  writes; any rules change is a repo PR with G7 owner review. Registered
  as OpenCode shell cron `aut_2b507dd19001wRgJe81yTQz3om`.
- `token-spend-alert` (T918 / #835) is registered as OpenCode shell cron
  `aut_2b4f4abb4001qhcmGaXZvuvfrr` (daily 06:00 UTC); see
  [`token-efficiency.md`](token-efficiency.md).
- `hung-worker-scan-report` (T408 / #500) is a zero-token report-only
  hung-worker scan every 15 minutes that appends JSON evidence under
  `.harness/evidence/hung-worker-scan/`; no destructive actions. Pending
  orchestrator registration (create shell cron, record the id here). Optional
  legacy Windows Scheduled Task fallback via
  `tools/hung-worker-scan-scheduler.ps1`; see
  [`hung-worker-scan-automation.md`](hung-worker-scan-automation.md).
- T1155 / #1291 back-fill (2027-01-01): the merge/watchdog/digest/supervisor
  automations that previously existed only live were inventoried here and in
  `config/cron-registry.json` with their ids and cadences. The `.harness/scripts`
  automations (stack-queue, armer, watchdog, digest) run from the main checkout
  and are not tracked by git, so their live commands carry absolute paths; they
  are inventory, not portable payloads for the other-machine migration.
  `factory-supervisor-tick` and `factory-supervisor-morning-report` are
  prompt-type automations (not 0-token shell crons) listed for completeness;
  they are excluded from the migration payload below.
- `merge-train` (T1155 / #1291) is pending orchestrator registration: create
  the `*/30` shell cron post-merge and record the returned id in
  `config/cron-registry.json`. See [§Merge drivers and
  arm-at-push](#merge-drivers-and-arm-at-push).

## Merge drivers and arm-at-push

**Single merge driver.** `stack-queue` (`aut_2cc904088001atoUcPz8lUdjvr`,
`*/5`) is THE routine merge driver: every round it merges all CLEAN PRs via
the PR merge API (`-Rounds 1` already drains the full CLEAN set per round).
`merge-train` is the batched pre-flight driver and its registered cron
invocation is **harmless** (`-DryRun`: select/pre-flight batches through
`shadow-merge-queue.ps1`, no merge API calls, no state writes). Never run
`stack-queue` and a non-DryRun `merge-train` against the same repo
concurrently — both merge through the API, so double-driving wastes merge
attempts and produces fail-closed 405/409 noise. One driver at a time.

**merge-train wiring** (T1146 / #1250 script; T1155 / #1291 registration):

- `-Fetch` refreshes refs before the first pass (`git fetch origin main`, then
  `git fetch origin --prune`). Required because `shadow-merge-queue.ps1` never
  fetches and the origin-main mirror refreshes only 05:15Z daily — without it
  every candidate skips `head not present` on stale refs. Fetch failures are
  logged and the run continues: merge decisions are gated by GitHub-side truth
  (CLEAN state, exact-head selftest, pre-merge recheck), so stale refs can only
  cause skips, never a bad merge.
- Real (non-DryRun) batch merges persist state at
  `<RepoPath>/.harness/merge-train-state.json` (default `-StatePath`): merged
  and ejected PRs survive restarts and a pending-merge crash record is
  reconciled against GitHub on the next run.
- Harmless invocation: `pwsh tools/merge-train.ps1 -Repo <owner/repo>
  -RepoPath <root> -Fetch -DryRun` — documented in the script help and covered
  by hermetic test T7 (plus T9 for the fetch behaviour) in
  `tools/merge-train-tests.ps1`.
- The registered cron must run with the repo root as working directory, or
  pass `-RepoPath` explicitly.

**Arm-at-push rule.** Arm auto-merge immediately after every push
(`gh pr merge <n> --auto --merge`): a PR that greens between `*/5` stacker
ticks would otherwise wait up to 5 minutes for the next tick. The every-minute
`stack-queue-arm-only` armer (`aut_2ce81509a001rbCchVCzvvVg9F`, `-ArmOnly`)
covers that gap. Caveat: `gh pr merge --auto --merge` **fails on already-CLEAN
PRs** (`Pull request is in clean status`) — those cannot be armed and are
merged only by `stack-queue`'s API merge call, so arming matters for PRs that
are still pending/BEHIND.

## Migrating the other machine

When the other machine comes off maintenance, run the deterministic
remediation migration there:

```
pwsh tools/migrate-scheduled-tasks-to-crons.ps1 -Audit   # read-only inventory
pwsh tools/migrate-scheduled-tasks-to-crons.ps1 -DryRun  # emits Code Mode create snippet + planned unregisters; no writes
# Run the emitted Code Mode snippet in that machine's OpenCode session to create/reconcile the crons,
# then export tools.automation.list JSON to cron-inventory.json and verify active crons:
pwsh tools/migrate-scheduled-tasks-to-crons.ps1 -Apply -CronInventory cron-inventory.json
```

`-Apply` does **not** create crons: it confirms each replacement cron is active
in `-CronInventory`, then unregisters the corresponding legacy Windows
Scheduled Task. The migration is **fail-closed**: a task is never unregistered
unless an active cron of the same name is confirmed. `Unregister-ScheduledTask`
requires explicit `-Apply`; there is no automatic deletion on audit or dry run.
