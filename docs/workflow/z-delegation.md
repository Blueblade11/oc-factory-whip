# Z-workstream delegation (Vice + Qwen3.5 worker)

> **RETIRED (D-012; final by owner decision 2026-12-23).** `agents/vice.md` and
> `agents/qwen35-worker.md` have been removed from `modules/factory-agents/agents/`
> and the module manifest. This document is retained as historical reference only;
> do not enable the bounded-delegation stack without a fresh owner decision.


Tracking: GitHub issue #142 (task Z004), umbrella #9. Decision: D-020 (2026-12-17).

## Roles

- **Oscar** (`agents/orchestrator.md`) — primary coordinator. Owns planning,
  architectural decisions, acceptance criteria, final review and integration.
  Stays primary.
- **Vice** (`agents/vice.md`) — secondary execution coordinator. Receives
  Oscar's persisted handoff (plan, acceptance criteria, task list), breaks it
  into subtasks, assigns them to Qwen3.5 workers, tracks dependencies/state,
  runs bounded retries, produces a consolidated report. **Must NOT override
  Oscar's architectural decisions or acceptance criteria.** Oscar retains final
  authority.
- **Qwen3.5 worker** (`agents/qwen35-worker.md`) — executes ONE task brief
  from Vice/Oscar on the local worker endpoint. Follows files-in-scope +
  acceptance criteria; reports CHANGED/WHY/EXERCISED/DEVIATIONS/BLOCKER. Cannot
  spawn children (subagent depth 1).

## Model routing

- New provider `qwen35-worker` (OpenAI-compatible) → local llama-server at
  `http://127.0.0.1:8081/v1`, model `qwen3.5-4b`.
- The worker must be started via the Z003 swap lifecycle before any dispatch:
  see `docs/workflow/qwen35-worker-serving.md` (`tools/qwen35-worker/worker-swap.ps1`).
  Lifecycle: Basalt `POST /v1/unload` → start worker → smoke → stop worker →
  Basalt `POST /v1/load`. **Never terminate or restart Basalt processes.**
- One resident model at a time (Basalt rule #2); Oscar (qwen4-local) is offline
  during the worker window.

## Default-disabled gate

Delegation dispatch is **refused unless explicitly enabled**. Default = disabled.

State file (default): `orchestration/state/z-delegation.json` (parameterizable
via `-StatePath` for tests). Absent/missing file = DISABLED. Corrupt file fails
closed (treated as disabled with explicit error).

Tool: `tools/z-delegation-gate.ps1`

Examples:

```powershell
# Status
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\z-delegation-gate.ps1 -Status

# Assert enabled (exit 0 if enabled; non-zero + refusal message if disabled)
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\z-delegation-gate.ps1 -Test

# Enable (requires -Confirm switch OR -Reason; never auto-enables)
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\z-delegation-gate.ps1 -Enable -Reason "owner authorised batch"

# Disable
pwsh -NoProfile -ExecutionPolicy Bypass -File tools\z-delegation-gate.ps1 -Disable
```

Refusal semantics: when disabled, `-Test` prints
`delegation dispatch refused: gate disabled ...` and exits non-zero. Vice checks
the gate before acting and refuses to proceed if disabled.

Automated tests: `tools/z-delegation-gate-tests.ps1` (temp paths only; 25
pass on both Windows PowerShell 5.1 and pwsh 7).

## Safety rules

- Never terminate or restart Basalt-Ada server processes. Model changes are
  API-only (POST /v1/unload, POST /v1/load).
- One resident model at a time; API-only swaps.
- Oscar stays primary; Vice and workers are subordinate.
- Escalate only after the production model is restored.
- Workers do not start/stop the worker themselves.

## Limitations

- Oscar is offline during the worker window.
- Escalation policy is Z005; benchmark is Z006; final verification is Z007.
- Single worker instance on port 8081; `--parallel 1`.

## Deployment note (G7)

`agents/**` and `config/opencode.json.template` are G7 human-approval-required
paths per `docs/workflow/autonomous-merge-policy.md`. Live deployment (copying
agents to `C:\Users\Blu\.config\opencode\agents\`, adding the provider entry to
the live config) happens only after owner merge, as an orchestrator step. No
Basalt changes. No real secrets in config/tests/docs.