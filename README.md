# oc-factory-whip

A local OpenCode v2 execution harness: one orchestrator agent (Oscar) coordinates specialised
subagents over a deterministic PowerShell 7+ task-board engine (`EngineVersion` 2.3.0), with git
worktree isolation for file-modifying subagents.

- Protocol: [`modules/factory-core/engine/README.md`](modules/factory-core/engine/README.md) · Architecture: [`ARCHITECTURE.md`](ARCHITECTURE.md)
- Worker routing: [`docs/workflow/worker-model-allocation.md`](docs/workflow/worker-model-allocation.md)
- Board authority: [`docs/workflow/github-source-of-truth.md`](docs/workflow/github-source-of-truth.md) · Merge gates: [`docs/workflow/autonomous-merge-policy.md`](docs/workflow/autonomous-merge-policy.md)

## Repository layout

The repository is the canonical **source**; a live installation (`%USERPROFILE%\.config\opencode\`)
is a deployed copy (D-006). There is **no root `agents/` directory**: agents ship inside
`modules/factory-agents/`. Factory modules live under `modules/` (split T068).

| Path | Role |
|---|---|
| `modules/factory-agents/agents/` | `orchestrator.md`, `implementer.md`, `verifier.md`, `documenter.md` (no `model:` pins, T067) |
| `modules/factory-core/engine/` | Canonical engine: `harness.ps1` (36 verbs), `harness-tests.ps1`, `templates/`, protocol `README.md` |
| `modules/` | Factory modules: `factory-adapters/`, `factory-agents/`, `factory-commands/`, `factory-config/`, `factory-core/`, `factory-monitor/`, `factory-skills/`, `factory-themes/`, `factory-tools/` (each with `manifest.json`) |
| `tools/` | CLI entry points and compat shims (sources in `modules/factory-tools/tools/`): deployment, dispatch gate, routing (`worker-model-select.ps1`, `worker-rate-limit-check.ps1`, `paid-routing-guard.ps1`), guards, plus the deterministic checks listed below |
| `config/` | `opencode.json.template`, `AGENTS.md`, `profiles/`, `profile.schema.json` |
| `docs/` | `DECISIONS.md`, `ISSUE_POLICY.md`, `workflow/`, `reports/`, `registries/`, `features/` |
| `skills/`, `tests/`, `.github/workflows/`, `.harness/` | Bundled skills, layer tests, CI workflows, task board mirror |
| `orchestration/harness/` | Audit + archive: `HARNESS_AUDIT_REPORT.md`, `selftest-results/`, PDG baselines |
| `orchestration/retired/` | Immutable history of the retired 2026-12-12 Ollama stack; do not use or re-point |

## Agent roster

| Agent | Mode | Model selection | Responsibility | Writes files? | Worktree-isolated |
|---|---|---|---|---|---|
| `orchestrator` | primary | host primary / session model | Plan, decompose, dispatch, gate verification, integrate, report | merges only | No |
| `supervisor` (Nathan) | primary-capable (`mode: all`) | host profile pin (`agents.supervisor.model`, same as orchestrator) | Night-shift control-plane deputy: zero-token watchdog monitoring, stuck-session/automation repair, morning report; never merges | `.harness/WATCHDOG*.md`, `.harness/NEEDS-OWNER.md`, `.harness/STATUS.md` | No |
| `implementer` | subagent | dispatch-time chain | Features, fixes, refactors, debugging | Yes | Yes |
| `general` | subagent | dispatch-time chain | General coding fallback | Yes | Yes |
| `build` | primary-capable | dispatch-time chain | Built-in coding agent | Yes | Yes (as subagent) |
| `verifier` | subagent | dispatch-time chain | Verification stages 1-6; never fixes code | `.harness/evidence/**` | No |
| `documenter` | subagent | dispatch-time chain | PROJECT/DECISIONS/TEST_RESULTS/CHANGELOG records | `.harness/*.md` | No |
| `plan` (Perry) | primary | host-approved external pin (sole pinned exception) | Read-only planning | No | No |
| `explore` | subagent | dispatch-time chain | Read-only codebase search | No | No |
| `time-routed` | subagent | external pin (scheduled switcher, `agents.time-routed.model`) | Off-peak workhorse for heavy non-urgent work via the DeepSeek UTC gate | Yes | No |

Night shifts start with one command: `tools/night-supervisor.ps1` (`-Hours` default 8, `-UntilLocal`, `-DryRun`, idempotent) - see `docs/workflow/night-supervisor.md`. Deterministic monitoring uses `tools/factory-watchdog.ps1`.

## Worker model routing

Models are **selected at dispatch time** by `tools/worker-model-select.ps1 -Depth <1|2>`
(`docs/workflow/worker-model-allocation.md`) - never fixed per-agent pins. Shipped
`config/opencode.json.template` sets `experimental.subagent_depth: 2`.

- **Depth 1**: temporary data-driven `lead` (`basalt/qwen4-local#low`) then durable **free rotation** (`opencode-go` + `commandcode` `:free` models) then local then CHEAP remaining.
- **Depth 2** (child of level-1): `commandcode/deepseek/deepseek-v4.1-flash`.
- **Escalation** (`-Escalation`, hard engineering only): `opencode-go/deepseek-v4.1-flash` then `commandcode/deepseek/deepseek-v4.1-flash` then `basalt/qwen4-local`.
- **DeepSeek peak/off-peak guard:** `tools/model-schedule/deepseek-peak-gate.ps1` omits every DeepSeek model from emitted chains during peak UTC windows (`tools/deepseek-gate/gate-config.json` + CN holiday calendar), fail-closed on corrupt config; off-peak DeepSeek is allowed.
- **Paid routing guard + $5/day cap:** `docs/registries/worker-models/paid-routing-policy.json` restricts expensive paid routes and caps per-task/per-session/daily paid spend (T920/#837).
- **TEMPORARY vercel-1214 budget exemption (#1132 / PR #1135, owner directive 2026-12-31):** `vercel/deepseek/deepseek-v4.1-flash-1214` is lifted from `restricted_paid_models` into `budget_exempt_models`; `commandcode/deepseek/deepseek-v4.1-flash-fast` stays restricted. Restore helper: `modules/factory-tools/tools/paid-routing-guard-lift-restore.ps1` (#1138).
- **429 / provider-failure swap:** swap to the next `fallback_chain` entry inside the same child `sessionID` (D-224). Never silently drop a task.

## Deterministic shift-left checks (zero-inference)

Zero-token, fail-closed checks wired into CI (`.github/workflows/ci.yml`):

| Check | Purpose |
|---|---|
| `tools/check.ps1` | Auto-discovers/runs every `*-tests.ps1` suite; `-List` shows selection, `-ChangedFiles` maps paths to suites |
| `tools/root-module-drift-guard.ps1` | Manifest digests + root/module compat-copy drift (`tools/factory-modules.ps1 verify` also runs) |
| `tools/syntax-guard.ps1` | AST parse guard for `.ps1`/`.psm1`/`.psd1` (catches syntax errors without executing) |
| `tools/readme-drift-check.ps1` | Fails when this README asserts non-existent paths/dirs (e.g. `agents/`) or omits `modules/` as the active layout |
| `tools/context-budget-lint.ps1`, `tools/docs-linter.ps1` | Context-size budgets, duplicate decision-IDs, docs-size/historical-narration lint |
| decision-ID citation guard | Every `D-NNN` citation must resolve to a real definition in the canonical decision log (T1133/#1140) |
| cooldown path guard | `tools/worker-rate-limit-check.ps1` warns (or `-StrictCooldownStatePath` fails closed) on an explicit `-CooldownStatePath` off the canonical `orchestration/state` root (T1089/#1065) |

## Board authority (D-246) and merge gates (G1-G8)

**GitHub Issues in `Blueblade11/oc-factory-whip` are the source of truth** for claims and task status; `.harness/tasks.json` is the local mirror, reconciled via `harness.ps1 sync-from-github`. Failed or partial work is recorded, never silently dropped. Merges go through G1-G8 plus `merge-admission`/`merge-readiness` PASS and the PR merge API only. The only required status check is **`selftest`** (the aggregator job in `.github/workflows/ci.yml`; branch protection matches that exact name). G7 paths (`.github/**`, bootstrap/backup/restore/doctor, `config/opencode.json.template`, agents) and owner decisions require explicit human review via the `question` tool.

## Quick start

PowerShell 7+ (`pwsh`) is required; Windows PowerShell 5.1 is not supported.

| Goal | Command |
|---|---|
| Engine self-tests | `pwsh modules/factory-core/engine/harness-tests.ps1` |
| Command reference | `pwsh modules/factory-core/engine/harness.ps1 help` — all 36 verbs (`init`, `add`, `list`, `next`, `claim`, `start`, `impl-done`, `doc-fix`, `verify`, `verify-batch`, `complete`, `auto-dispatch`, `fail`, `reopen`, `reassign`, `block`, `unblock`, `pause`, `resume`, `retitle`, `link-issue`, `checkpoint`, `event`, `receipt`, `merge-admission`, `restore`, `stats`, `state-index`, `migrate`, `issue-comments`, `digest`, `issue-map`, `update`, `reap`, `report`, `sync`) |
| Initialise a board | `pwsh modules/factory-core/engine/harness.ps1 init -Project <path> [-MaxParallel N]` |
| Select a worker model | `pwsh tools/worker-model-select.ps1 -Depth <1\|2>` |
| Run all discovered suites | `pwsh tools/check.ps1` (`-List` to list them) |
| Verify module manifests | `pwsh tools/factory-modules.ps1 verify` |

## Hard safety rules (inherited)

Source: `config/AGENTS.md` hard invariants and `modules/factory-core/engine/README.md`.

1. **Never terminate inference-server processes.** Switch profiles only via the host API (`/v1/load`, `/v1/unload`); one model resident; config edits need owner-coordinated restart with backup. Stay on the requested model.
2. **Task state lives in files** (`.harness/`), not inference history. Failed work is recorded, never dropped.
3. **Stop-all** (`stop`/`halt`/`abort`, or `stop agents|subagents|everything`): interrupt every child `sessionID` via `tools.opencode.session.interrupt`, stop loops, dispatch nothing new.
4. **Shift-left:** adopt/adapt recommendations become an issue + board task in the same completion batch. Independent `verifier` records stages via `harness.ps1 verify` before `complete`/merge (D-228) - no self-verify, no bypass.
5. **New project:** register in `projects.json` and `tools.opencode.session.move` into it. Windows Defender: never stop/disable services; load `docs/workflow/windows-defender-guidance.md` first.
6. **Merges:** G1-G8 + `merge-admission`/`merge-readiness` PASS via the PR merge API only; G7 paths and owner decisions need explicit human review (`question` tool). Never log tokens or credentials.
7. Destructive git/shell operations stay behind the `ask` permission gate; retired artefacts (`orchestration/retired/`, `orchestration/state/`) are immutable history.

## Project documents

| Document | Content |
|---|---|
| [`docs/DECISIONS.md`](docs/DECISIONS.md) | Decision log; historical rationale for layout, routing, gates |
| [`modules/factory-core/engine/README.md`](modules/factory-core/engine/README.md) | Canonical harness protocol: lifecycle, verification stages, dispatch policy |
| [`docs/workflow/autonomous-merge-policy.md`](docs/workflow/autonomous-merge-policy.md) | Gates G1-G8, required check `selftest`, merge tooling |
| [`docs/ISSUE_POLICY.md`](docs/ISSUE_POLICY.md) | Issue classification and backlog policy |
| [`INSTALLATION.md`](INSTALLATION.md), [`MIGRATION.md`](MIGRATION.md), [`BACKUP_AND_RECOVERY.md`](BACKUP_AND_RECOVERY.md) | Install, migrate, back up, restore |
| [`orchestration/harness/HARNESS_AUDIT_REPORT.md`](orchestration/harness/HARNESS_AUDIT_REPORT.md) | Historical 2026-12-14 audit (not re-verified) |
| [`docs/workflow/hung-worker-scanner.md`](docs/workflow/hung-worker-scanner.md) | Report-only hung-worker scanner contract (T406): signals, confidence, exit codes/JSON schema, safe vs forbidden actions (no kill/interrupt) |
| [`docs/workflow/reasoning-effort-policy.md`](docs/workflow/reasoning-effort-policy.md) | Reasoning-effort policy, measured token impact, rollback (T391 / T379) |

## Factory Monitor Dashboard

`pwsh modules/factory-monitor/dashboard/launch.ps1` - default board `<repo>\.harness\tasks.json`; `/api/architecture` re-parses live sources on every request.
