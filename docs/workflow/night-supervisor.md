# Night supervisor (`supervisor` / Nathan)

Task T1151, issue [#1284](https://github.com/Blueblade11/oc-factory-whip/issues/1284).
Canonical records: `.harness/DECISIONS.md`, `.harness/evidence/`,
[agent-orchestration-policy.md](agent-orchestration-policy.md).

The `supervisor` agent keeps the factory pumping through the night shift. It is
a **control-plane deputy at orchestrator level, except merges**:

- zero-token watchdog monitoring first (`tools/factory-watchdog.ps1`);
- stuck/dead subagent sessions: interrupt and re-dispatch a fresh short brief;
- dead or paused automations: resume/mend; rate-limit storms: route along the
  dispatch fallback chain, never to paid routes;
- owner-only items (spend, permissions, vision, G7 paths) go to
  `<project>\.harness\NEEDS-OWNER.md`; it never merges, never touches G7
  without the owner, never terminates the inference server or edits host config;
- every action is one line in `<project>\.harness\WATCHDOG-LOG.md`;
- the shift ends with a `Morning report` section appended to
  `<project>\.harness\STATUS.md`, an overnight summary line in `WATCHDOG-LOG.md`,
  and a short prompt to the orchestrator session.

The role brief is `modules/factory-agents/agents/supervisor.md` (deployed to
`<LiveDir>\agents\supervisor.md` by `tools/bootstrap.ps1`). The file carries no
`model:` pin: the role pin lives in the host profile (`agents.supervisor.model`
in `config/profiles/legacy-basalt.json`, same model as `agents.orchestrator`),
matching the provider-neutral `config/opencode.json.template` design.

## Zero-token watchdog (`tools/factory-watchdog.ps1`)

Deterministic, no inference. Writes `<project>\.harness\WATCHDOG.md`, prints
`note:` / `ALERT:` lines and ends with `ALERTS: <n>`.

| Exit | Meaning |
|---|---|
| 0 | clear - a supervisor tick is a no-op (`clear` reply, no tool calls) |
| 2 | one or more alerts |

Checks: host CPU and free memory thresholds; open PR queue (`CLEAN` +
exact-head `selftest` green but unmerged) and merge cadence while non-DIRTY PRs
wait; stack-queue log freshness (> 20 min stale or missing); orphaned shell
candidates (`tools/orphan-process-cleanup.ps1 -Audit`, read-only); session-store
rate-limit/quota probe (synthetic background-result rows with `state=error` and
limit keywords in the last 45 min). All probes are injectable (`-GhCommand`,
`-CpuPercentOverride`, `-FreeMemGBOverride`, `-StackQueueLogPath`,
`-PythonCommand`, `-OrphanAuditScript`, ...) so `tools/factory-watchdog-tests.ps1`
runs hermetically against computer-generated inputs.

## Shift launcher (`tools/night-supervisor.ps1`)

```powershell
pwsh -NoProfile -File tools\night-supervisor.ps1                 # 8-hour shift from now
pwsh -NoProfile -File tools\night-supervisor.ps1 -Hours 6        # custom window
pwsh -NoProfile -File tools\night-supervisor.ps1 -UntilLocal 06:30   # local wall-clock end
pwsh -NoProfile -File tools\night-supervisor.ps1 -Hours 8 -DryRun    # print plan + payloads only
```

`-Hours` (default 8, 1-24) and `-UntilLocal` (`HH:mm`, local time; a time
already passed means the next day) are mutually exclusive. The launcher creates
the supervisor session on the orchestrator model and registers three
automations, all expiring at the shift end:

| Automation | Trigger | Action |
|---|---|---|
| `factory-watchdog (zero-token, 10 min)` | cron `*/10 * * * *` (UTC) | shell: `pwsh -NoProfile -ExecutionPolicy Bypass -File "<project>\tools\factory-watchdog.ps1" -Project "<project>"`, timeout `5 minutes` |
| `factory supervisor tick (30 min)` | cron `*/30 * * * *` (UTC) | prompt to the supervisor session: read `WATCHDOG.md` + `STATUS.md`; no alerts -> reply `clear` and stop; alerts -> diagnose/fix per role brief, log to `WATCHDOG-LOG.md`, prompt the orchestrator only if it must act |
| `factory supervisor morning report (<HH:mm>Z)` | `at` the shift end (UTC) | prompt to the supervisor session: append the `Morning report` section to `STATUS.md`, add an overnight summary line to `WATCHDOG-LOG.md`, prompt the orchestrator with a summary, stop dispatching |

### Mechanism

The launcher drives the running OpenCode background service through the CLI's
`opencode api` subcommand (the CLI owns service auth, so no key or port is
handled by the script):

| Call | Purpose |
|---|---|
| `GET /api/experimental/automation` | live-shift check (idempotency, partial-shift repair) |
| `POST /api/session` | create the supervisor session (`agent: "supervisor"`, `model: {providerID, id[, variant]}`, `location.directory`) |
| `POST /api/experimental/automation` | register each automation |

Model resolution: `-Model <providerID>/<modelID>[#variant]`, else
`agents.orchestrator.model` from the host config (`-ConfigPath`, default
`~\.config\opencode\opencode.json`), else top-level `model`. The orchestrator
session id for prompts comes from `-OrchestratorSession`, the
`OPENCODE_SESSION_ID` environment variable, or the words "the orchestrator".

Exact payloads (also printed by `-DryRun`):

```json
// POST /api/session
{ "title": "Night supervisor shift (Nathan)", "agent": "supervisor",
  "model": { "id": "<modelID>", "providerID": "<providerID>" },
  "location": { "directory": "<project>" } }

// POST /api/experimental/automation - watchdog
{ "name": "factory-watchdog (zero-token, 10 min)", "directory": "<project>",
  "trigger": { "type": "cron", "cron": "*/10 * * * *", "tz": "UTC" },
  "action": { "type": "shell", "command": "pwsh -NoProfile -ExecutionPolicy Bypass -File \"<project>\\tools\\factory-watchdog.ps1\" -Project \"<project>\"" },
  "timeout": "5 minutes", "expires": "<end ISO UTC>" }

// POST /api/experimental/automation - tick
{ "name": "factory supervisor tick (30 min)",
  "trigger": { "type": "cron", "cron": "*/30 * * * *", "tz": "UTC" },
  "action": { "type": "prompt", "prompt": "Supervisor tick. Read <project>\\.harness\\WATCHDOG.md and STATUS.md. ...",
              "to": { "session": "<supervisor session id>" } },
  "expires": "<end ISO UTC>" }

// POST /api/experimental/automation - morning report
{ "name": "factory supervisor morning report (<HH:mm>Z)",
  "trigger": { "type": "at", "at": "<end ISO UTC>", "tz": "UTC" },
  "action": { "type": "prompt", "prompt": "Morning report time. Append a 'Morning report' section to <project>\\.harness\\STATUS.md: ...",
              "to": { "session": "<supervisor session id>" } } }
```

The same payloads can be replayed by hand:
`opencode api post /api/experimental/automation --data '<json>'`.

### Idempotency and state

Active automations are matched by name (`status` active, `expires` in the
future):

- all three live -> the launcher reports the live shift and exits 0 (no
  session, no new automations);
- partial shift -> only the missing automations are created; an existing
  supervisor session is reused (from the live prompt automation, else from the
  state file while that shift's `endAt` is still in the future);
- no live automations (fresh night or expired shift) -> new session + three
  automations.

The launcher also writes `<project>\.harness\night-supervisor.json` (ignored by
git with the rest of `.harness/`) recording the session id, window, model and
automation ids. If the live automation list cannot be read, a real run fails
closed with exit 1 (never duplicates automations); `-DryRun` warns and prints
the plan.

Exit codes: 0 = live shift / no-op / dry-run ok, 1 = runtime failure,
2 = usage error. `tools/night-supervisor-tests.ps1` exercises all branches with
a fake `opencode` command (no service, config or network access).
