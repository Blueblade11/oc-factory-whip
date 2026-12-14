# Global Harness Audit Report

Date: 2026-12-14 · Auditor: Oscar (orchestrator) · OpenCode v2.5.1 · Basalt-Ada single-server
Scope: read-only audit of the global harness. No configuration was modified, installed, or removed for this audit.
Evidence basis: direct file inspection this session, service logs, executed self-test records, and live verification of the worktree-isolation feature (see `..\state\20261214-worktree-isolation-verification.md`). Items not exercised are explicitly marked *assumed*.

---

## 1. Executive summary

The harness is a single-model, single-orchestrator execution system built on OpenCode v2:
one orchestrator agent (Oscar) coordinates four specialised subagents over a deterministic
PowerShell task-board engine (`harness.ps1`, 51/51 self-tests passing), with every agent
pinned to `basalt/swift-qwen4` on one local inference server (Basalt-Ada).

As of 2026-12-14 the harness gained **automatic git worktree isolation** for coding
subagents via the global `opencode-worktrees` plugin (v0.2.2, pinned in `opencode.json`),
verified end-to-end this session: concurrent isolated agents, distinct branches/worktrees,
main-checkout preservation, empty-worktree cleanup, failure work-retention, and
review-merge-integration all confirmed working.

Key strengths: deterministic task state on disk (survives restarts/compaction), verification
gating that refuses completion without evidence, file-claim conflict control, a hardened
permission surface, and a clean retirement history for the previous multi-model stack.

Key weaknesses: (a) observed compaction failures in server logs ("Compaction summary reached
the output token limit", 2026-12-13) threaten long sessions; (b) no GitHub issue/project
integration despite gh CLI being authenticated — backlog policy is currently unenforceable;
(c) all parallel subagents serialize through one resident inference model, capping real
parallelism; (d) several plugin capabilities (worktree continuation, `.worktreeinclude`
copy, enforcement refusals) are configured/documented but were not exercised in verification.

---

## 2. Configuration inventory

### 2.1 Global OpenCode configuration

| File | Role | Status |
|---|---|---|
| `C:\Users\Blu\.config\opencode\opencode.json` | Single global config: schema, `default_agent: orchestrator`, `model: basalt/swift-qwen4`, provider `basalt` (2 models), agent steps overrides (build/plan/general/explore = 500), compaction settings, 40 permission rules, `experimental.subagent_depth: 1`, plugins, MCP godot-ai | Active; backup `opencode.json.pre-worktrees.bak` taken 2026-12-14 before worktree change |
| `C:\Users\Blu\.config\opencode\AGENTS.md` | Global agent instructions: personas, Basalt-Ada rules, agent roster, harness protocol, quick checks | Active; updated 2026-12-14 (worktree isolation note) |
| `C:\Users\Blu\.config\opencode\service.json` | Background-service password (local) | Active |
| `~/.config/opencode/cli.json` | CLI/TUI preferences | **Absent** (not created) |
| `~/.config/opencode/commands/`, `skills/` | Custom commands/skills | **Absent** — only built-ins + plugin-bundled skill |

`opencode.json` detail (verified):
- Providers: one `basalt` provider (OpenAI-compatible, `http://127.0.0.1:8080/v1`, API key via
  `{file:...api-key.txt}`, long timeouts 900 s/1800 s) with models `qwen4-local` and
  `swift-qwen4` (both 262 144 ctx / 32 768 out, text+image in).
- Agents: steps overrides only for built-ins; custom agents defined as files (below).
- Compaction: `auto: true`, `background: true`, `buffer: 20%`, `keep.tokens: 12000`.
- Permissions: 40 rules, all `effect: ask` — secret-file reads (`*api-key*`, `*.pem`, `*.key`,
  `*id_rsa*`, `*/.ssh/*`, `*credentials*`), destructive shell (`Remove-Item`, `rm`, `del`,
  `git push`, `git reset --hard`, `git clean`, `git branch -D`, `git checkout --`, `git restore`,
  process kills, service ops, `reg`, `setx`, `winget`, `Invoke-Expression`, `scp`, `ssh`, …).
- Plugins: `"-opencode.provider.ollama"` (built-in disabled),
  `{ package: "github:KelpHect/opencode-worktrees#v0.2.2", options: { isolatedAgents: ["implementer","general","build"] } }`.
- MCP: `godot-ai` (local, uvx-isolated Python 3.12, godot-ai 4.5.3, ports 8000/9500,
  `--exclude-newer 2026-12-07`); 47 tools connect (observed in service log).

### 2.2 Agent definitions

`C:\Users\Blu\.config\opencode\agents\`: `orchestrator.md`, `implementer.md`, `verifier.md`,
`documenter.md` — each with YAML frontmatter (description, mode, `model: basalt/swift-qwen4`,
steps, color) + role prompt. No per-agent permission or tool overrides anywhere.

### 2.3 Orchestration tree (`orchestration\`)

| Path | Role | Status |
|---|---|---|
| `README.md` | Retirement record of the 2026-12-12 multi-model (Ollama) stack; pointers to active harness | Active doc |
| `harness\harness.ps1` | Task-board engine (28.6 KB, 16 commands) | Active |
| `harness\harness-tests.ps1` | Engine self-tests | Active; last recorded run 2026-12-13: **51 passed / 0 failed** |
| `harness\templates\` | PROJECT/DECISIONS/TEST_RESULTS/CHANGELOG seeds + `task-brief.md` | Active; task-brief updated 2026-12-14 (isolation section) |
| `harness\selftest-results\` | Dated self-test outputs | Evidence |
| `harness\README.md` | Full harness protocol | Active; updated 2026-12-14 ("Worktree isolation" section) |
| `retired\` | Retired scripts/templates/registry + 2 specialist agent defs | **Immutable history** (by design; see §8) |
| `state\` | Validation-campaign records (dele-0001..9, isolation-test-b/c, `_recovery.jsonl`, `_global.lock`) + 2026-12-14 worktree verification record | Active records area |
| `vendor\opencode-worktrees\` | Reference clone of plugin source @ v0.2.2 (audit only; not loaded) | Added 2026-12-14 |

### 2.4 Project-specific configuration and state

- `D:\Artist-Alley-Inventory\opencode.json` — **the only project config found** (depth-2 scan of
  `D:\`): pins `model: basalt/qwen4-local` (session-level model override → router swap when
  used), redefines the basalt provider with a trimmed model entry (8 192 output cap), steps 100
  for built-in agents. *Inconsistent with the global single-model (swift-qwen4) convention — flagged, not changed.*
- `.harness\` projects: `D:\harness-e2e-sandbox\` and `D:\new-game-project\` — both contain full
  engine state (tasks.json, journal.jsonl, evidence\, rendered TASKS/PROJECT_STATE/DELIVERABLES).
- `D:\orchestration-test-sandbox\` — retired-stack sandbox (historical).

### 2.5 Inference infrastructure (external to OpenCode config)

Basalt-Ada (`C:\Users\Blu\Basalt-Ada`, config `basalt_config.json` v2: version/models/engine/server):
one server, one resident model enforced by its router; profiles `swift-qwen4` (Q4_K_XL + DFlash2
drafter, spec 8; global default) and `qwen4-local` (UD Q5_K_XL; selectable). Hard rules: never
kill server processes; swaps only via API; config changes need coordinated restart.

### 2.6 Toolchain

OpenCode v2.5.1 (standalone binary; service on `127.0.0.1:28894`), git 2.56.1.windows.1,
gh CLI 2.106.1 **authenticated** (Blueblade11, keyring), git identity configured
(Blu / noreply). No bun on PATH (plugin's own test suite cannot run locally).

### 2.7 Inheritance and precedence

OpenCode v2 discovery: filesystem root → location directory; direct `opencode.json(c)` files
first, then `.opencode/opencode.json(c)`; `.opencode` overrides direct; both override global.
Consequences observed: `Artist-Alley-Inventory`'s project config overrides the global model and
agent steps for that location only. Plugin isolation config is global-only (no project config
mentions plugins). Harness engine state is per-project (`<project>\.harness\`) and independent
of OpenCode config.

---

## 3. Complete feature inventory

### A. Orchestration & delegation

| Feature | Behaviour | Config/files | Trigger | Status |
|---|---|---|---|---|
| Orchestrator loop | Oscar plans → `harness next` → dispatch briefs → collect → verify gate → integrate → report | `agents\orchestrator.md`, `harness\README.md` | Session default agent (`default_agent`) | Active; **verified** in live use (this session) |
| Subagent dispatch | `subagent` tool; depth capped at 1 (`experimental.subagent_depth: 1`) — subagents cannot spawn children | `opencode.json` | Manual (Oscar) | Active; verified |
| Task-brief template | Self-contained brief format incl. isolation rules | `harness\templates\task-brief.md` | Dispatch time | Active |
| Parallelism budget | `maxParallel` default 3 per project (engine-enforced via `next`) | `harness.ps1` | `next` command | Active; engine self-tested |

### B. Task-board engine (`harness.ps1`)

16 commands: `init, add, list, next, claim, start, impl-done, verify, complete, fail, reopen,
block, unblock, report, sync, help`. Features: unique task ids, deps, priority, files-in-scope
claims (conflict refusal between Assigned/InProgress), 9-status lifecycle, verification stages
1–6 with `complete` gated on all declared stages resolved, attempt-limited retry escalation to
Blocked, append-only `journal.jsonl`, rendered TASKS/PROJECT_STATE/DELIVERABLES.
**Verified**: 51/51 self-tests (recorded 2026-12-13); two live sandbox projects with full state.

### C. Agent roster & model guarantee

8 agents: built-in `build`, `plan`, `general`, `explore` (steps 500, no model override) +
custom `orchestrator`, `implementer`, `verifier`, `documenter` (pinned `basalt/swift-qwen4`).
Global default model `basalt/swift-qwen4`. **Verified** by config inspection; no agent resolves
elsewhere except the Artist-Alley project override (see §7).

### D. Worktree isolation (added 2026-12-14)

Plugin `opencode-worktrees` v0.2.2 (pinned): per-dispatch worktree `<repo-parent>/<repo>.worktrees/<agent>-<id>`
on branch `worktree-<agent>-<id>` from origin's default branch (fallback local HEAD, 5 s-capped
fetch, 24 h TTL); session moved into worktree; isolation note prepended to prompt; enforcement
hooks deny edits/shell/git reaching the main checkout; worktree lock while running; clean
finish → worktree+branch removed, changes → kept for review; failure/interruption retains work;
startup sweep of stale locks/leftovers; `.worktreeinclude` copies gitignored files; registers a
worktree strategy for OpenCode's own `worktree.create`; bundled `worktree-isolation` skill.
Isolated agents: `implementer`, `general`, `build`. **Verified end-to-end** (8 checks, see
`..\state\20261214-worktree-isolation-verification.md`). *Assumed*: continuation
(sessionID reuse), `.worktreeinclude` copy, enforcement refusal paths, restart sweep, strategy
registration (not exercised).

### E. Context & compaction

Auto background compaction (buffer 20%, keep 12 k tokens); steps budgets (500 primary, 300
subagents); plugin re-injects isolation status into system context after compaction.
**Risk**: compaction failures observed in logs 2026-12-13 (see §6).

### F. Permissions & security

40 global `ask` rules (secrets, destructive git/shell, process/service ops); plugin adds
deny-layer for isolated sessions; Basalt API key behind `{file:}` reference + read-ask rule;
service password in local `service.json`. No allow-all rules found.

### G. MCP & external integrations

godot-ai MCP (47 tools; Godot editor bridge). gh CLI available+authenticated but **not wired
into the harness** (no issue/project automation). No other MCP servers.

### H. Plugins & skills

Plugins: opencode-worktrees (active), ollama built-in disabled. Config hot-reload works
(verified: plugin loaded without service restart). Skills: only the plugin-bundled
`worktree-isolation` (registered automatically, verified). No custom skills/commands.

### I. Automation & observability

No automations scheduled (`automation.list` → empty). Observability: server log
(`~/.local/share/opencode/log/opencode.log`), harness journal, rendered reports, self-test
results, `state\` records. No health-check automation, no log summarisation.

---

## 4. Agent architecture

### 4.1 Roster & responsibilities

| Agent | Mode | Model | Responsibility | Writes files? | Isolated? |
|---|---|---|---|---|---|
| `orchestrator` (Oscar) | all (primary) | swift-qwen4 | Plan, decompose, dispatch, gate verification, integrate, report | Via integration only (merges) | No (primary) |
| `implementer` | subagent | swift-qwen4 | Features, fixes, refactors, debugging | Yes (code) | **Yes** |
| `general` | subagent | swift-qwen4 | General coding fallback (harness role briefs) | Yes (code) | **Yes** |
| `build` | primary-capable | swift-qwen4 | Built-in coding agent | Yes (code) | **Yes** (if dispatched as subagent) |
| `verifier` | subagent | swift-qwen4 | Independent stages 1–6, evidence; never fixes code | `.harness/evidence/` only | No (analysis; needs live state) |
| `documenter` | subagent | swift-qwen4 | PROJECT/DECISIONS/TEST_RESULTS/CHANGELOG records | `.harness/*.md` in place | No (records must reflect live state) |
| `plan` | primary | swift-qwen4 | Read-only planning | No | No |
| `explore` | subagent | swift-qwen4 | Read-only codebase search | No | No |

### 4.2 Interaction diagram

```mermaid
flowchart TD
    H[Human: goals, feedback, priorities] --> O
    subgraph Session[OpenCode session - model basalt/swift-qwen4]
        O[orchestrator Oscar - primary]
        O -- "subagent tool (depth 1)" --> I[implementer / general / build - ISOLATED worktree+branch]
        O -- "subagent tool" --> V[verifier - live tree, .harness/evidence]
        O -- "subagent tool" --> D[documenter - live tree, .harness/*.md]
        O -- "subagent tool" --> E[explore - read-only]
        I -. "commit on branch worktree-<agent>-<id>" -.-> WT[(git worktrees/<repo>.worktrees/)]
        O -- "review diff, git merge --no-ff, worktree remove, branch -d" --> WT
    end
    O <--> HB[(harness.ps1 task board .harness/tasks.json + journal)]
    V --> HB
    I --> HB
    O <--> BA[Basalt-Ada 127.0.0.1:8080 - one resident model]
    I --> BA
    V --> BA
    D --> BA
    E --> BA
    O -. "gh CLI (authenticated, not wired)" .- G[GitHub Issues/Projects - GAP]
```

### 4.3 Communication, isolation, lifecycle

- Communication: briefs (prompt) in, structured reports out (CHANGED/WHY/EXERCISED/DEVIATIONS/BLOCKER);
  engine state via `harness.ps1` CLI; isolated-agent status appended to dispatch results +
  injected into Oscar's context by the plugin.
- Context isolation: each subagent = separate session; isolated agents additionally get a
  separate worktree/branch; main checkout protected by plugin enforcement.
- Failure handling: engine `fail`/`reopen`/`block` with attempt limits; interrupted/failed
  isolated agents keep their worktrees (verified); plugin startup sweep recovers stale state.

### 4.4 Duplicated responsibilities / bottlenecks

- `orchestrator` exists both as primary and as a dispatchable subagent type — at depth 1 a
  sub-orchestrator cannot delegate, so its subagent form is near-useless (redundant, harmless).
- Verifier-vs-worktree friction: verifier runs in the live tree while implementer work sits on
  unmerged branches; verification of a task must target the worktree path (workflow note, not a defect).
- **Inference serialization**: all agents share one resident model; "parallel" subagents
  interleave requests on a single ~43 GB pack — wall-clock parallelism is bounded by the router,
  not by OpenCode. This is the dominant throughput constraint.
- Single point of failure: orchestrator session loss mid-run (mitigated: all state on disk).

---

## 5. Workflow analysis

### 5.1 Development workflow

```mermaid
flowchart LR
    R[Request] --> C{Classify<br/>manual - GH gap}
    C --> P[harness add/update tasks]
    P --> N[harness next - ready, conflict-free]
    N --> Dispatch[brief per task]
    Dispatch --> Impl[implementer in isolated worktree]
    Impl --> ID[harness impl-done]
    ID --> Ver[verifier stages 1-6]
    Ver -- pass --> Integ[Oscar: review, merge, re-verify, cleanup]
    Ver -- fail --> Fix[fail/reopen corrective task]
    Integ --> Rep[harness report + documenter]
    Rep --> Next{more work?}
    Next -- yes --> N
```

Automated: status transitions, gating, conflict checks, worktree lifecycle, reports.
Human: request intake, priority, integration approval, permission `ask` replies.
Failure points: model errors/compaction (§6), verifier false confidence, git conflicts at merge,
plugin enforcement false positives (pattern-based).

### 5.2 Git workflow

```mermaid
flowchart LR
    A[isolated dispatch] --> B[worktree + branch from origin/HEAD or local HEAD]
    B --> C[agent edits + commits on branch]
    C --> D{changes?}
    D -- no --> E[worktree + branch removed automatically]
    D -- yes --> F[kept, locked during run]
    C -- failure/interrupt --> F
    F --> G[Oscar: review diff -> merge --no-ff -> tests -> worktree remove -> branch -d]
```

All steps verified live except discard path (`worktree remove --force` + `branch -D` — not exercised).

### 5.3 Issue management (GitHub)

Policy defined (classification Epic/Feature/Bug/Improvement/Task; Issues = source of truth;
Projects = backlog) and gh CLI is authenticated — **but no repository/org is designated and no
integration exists**. Current state: manual only; harness tasks do not map to issues.
This is the largest process gap (§7).

### 5.4 Research workflow

`explore`/`plan` agents + websearch/webfetch; no structured pipeline, no citation/evidence
convention. Adequate for ad-hoc investigation; not a repeatable workflow.

### 5.5 Maintenance workflow

Error detection: server logs, journal, task Failed/Blocked states. Diagnosis: orchestrator +
explore. Remediation: corrective tasks via engine; recovery records (`state\_recovery.jsonl`,
retired-stack artefact). Plugin self-healing: startup sweep of stale locks/worktrees.
No automated health checks or alerting.

---

## 6. Capability & reliability assessment

### Fully implemented & verified
- Worktree isolation end-to-end (this session, 8 checks incl. concurrency, preservation,
  failure retention, integration).
- Harness engine core rules (51/51 self-tests; two live sandbox projects).
- Config hot-reload of plugins; skill auto-registration.
- Permission ask-gates (rules present; enforcement is OpenCode core behaviour).

### Configured but NOT verified this session (assumed)
- Isolated-session continuation (re-dispatch with `sessionID` recreates worktree).
- `.worktreeinclude` gitignored-file copy.
- Enforcement refusal paths (edits/shell/git-redirect denials) — agents simply behaved; no
  refusal was triggered.
- Worktree strategy registration for OpenCode's own `worktree.create`.
- Restart sweep of stale locks/leftover directories.
- godot-ai MCP tool utility (connected, 47 tools; usage in real tasks unobserved).

### Observed problems
1. **Compaction failures (P0)**: server log 2026-12-13 shows repeated
   `Compaction summary reached the output token limit` / "Failed to drain Session" for at least
   two sessions. With 262 k context and 32 k output, long sessions can lose their compaction
   path; background compaction also failed. Reliability risk for long harness runs.
2. **Windows worktree dir leftovers**: empty directories can persist after worktree removal
   (server holds handles); git-level deregistration succeeds; plugin sweeps at next start.
   Documented plugin limitation; observed twice this session.
3. **Model-pin inconsistency**: `Artist-Alley-Inventory` pins `basalt/qwen4-local` (and a trimmed
   provider entry with 8 k output cap), contradicting the global swift-qwen4 convention; using
   that project triggers a router model swap.
4. **gh/GitHub unused**: authenticated CLI + backlog policy with no target repo and no wiring.

### Fragile dependencies
- Basalt-Ada server (single inference path; never to be killed; swaps only via API).
- Plugin enforcement is pattern-based (bypasses exist, e.g. non-git `cd` into main checkout).
- `harness.ps1` is single-file PowerShell; no dependency issues, but no unit-test coverage
  beyond its own self-tests.
- Plugin pinned to v0.2.2; upstream is a 1-star project — version drift risk is low (pinned)
  but security-review surface is small-community code running with full tool access.

### Race conditions / concurrency
- Engine file-claim control prevents overlapping writes at task level; git worktrees prevent
  filesystem collisions; plugin serialises per-session state changes (`serial()` lock).
- Residual: two isolated agents touching the SAME file both succeed and conflict only at merge
  time (Oscar must give disjoint files — documented in skill/briefs).

### Security posture
- Secrets behind file-references + read-ask rules; destructive ops ask-gated; isolated agents
  cannot reach the main checkout (deny layer). Service password stored plaintext locally
 (normal for local service). gh keyring auth. No tokens found in harness files.

---

## 7. Missing & partially implemented functionality

| Gap | Evidence | Impact |
|---|---|---|
| GitHub issue/project integration (backlog policy) | gh authenticated; no repo designated; no wiring | Policy unenforceable; work tracked only per-project in `.harness` |
| Task-id in branch names | Plugin naming fixed `worktree-<agent>-<rand>` | Branch→task traceability relies on descriptions/status lines |
| Verifier targeting of isolated work | Workflow note only (skill + briefs) | Risk of verifier checking stale main checkout instead of branch |
| `.worktreeinclude` convention for harness state | Not exercised; no project uses it | `.env`-type files absent in worktrees unless configured |
| Health-check automation | `automation.list` empty | Failures (e.g. compaction) surface only in logs |
| Research workflow formalisation | Ad-hoc only | Inconsistent evidence/citation practices |

---

## 8. Redundancy & technical debt

Nothing should be deleted without human sign-off; findings with confidence:

| Item | Assessment | Confidence |
|---|---|---|
| `orchestration\retired\**` (scripts, templates, registry, 2 specialist agents) | Obsolete by design; deliberately kept as immutable history; correctly relocated out of `agents\` so OpenCode no longer registers them | High (intentional) |
| `state\isolation-test-b`, `isolation-test-c`, `orchestration-test-sandbox`, `_recovery.jsonl`, `_global.lock` | Retired-campaign records; documented as immutable | High (intentional) |
| 6 × `opencode.json.*.bak` + `backups\` (7 dirs) | Intentional config-history backups; some now superseded (e.g. pre-ollama, pre-llama-cleanup) | High (intentional) |
| `D:\orchestration-test-sandbox`, `D:\harness-e2e-sandbox` | Test sandboxes with stale state; candidates for archival | Medium (human decision) |
| `D:\*.md` maintenance/migration reports at root | Historical reports; clutter | Medium (human decision) |
| `orchestrator` as dispatchable subagent | Near-useless at depth 1; harmless | Medium |
| ` Artist-Alley-Inventory` provider redefinition | Duplicates global provider with different caps; drift risk | High (inconsistent) |
| godot-ai MCP | Connected every session (startup cost); utility unproven outside Godot projects | Low (possibly needed by new-game-project) |
| `-opencode.provider.ollama` disable entry | Necessary while Ollama plugin ships built-in; keep | High |

---

## 9. Improvement recommendations

| # | Area | Current → Limitation → Proposal | Benefit | Complexity | Deps | Risks | Priority |
|---|---|---|---|---|---|---|---|
| 1 | Context mgmt | Compaction fails at output limit → long sessions degrade → raise Basalt output budget for compaction or reduce compaction buffer/keep; add log-watch check | Prevents context-loss mid-run | Low–Med | Basalt-Ada config (coordinated restart) | Swap cost; test needed | **P0** |
| 2 | GitHub PM | Policy without target → untrackable backlog → designate repo/org; wire `gh issue create` steps into harness loop + Oscar duties; mirror task ids in issue labels | Enforces backlog policy; audit trail | Med | Human decision (repo) | Issue spam if over-applied | **P1** |
| 3 | Branch naming | `worktree-<agent>-<rand>` → no task traceability → request upstream option / local fork patch adding description-slug + task id | Traceable branches | Med (fork drift) | Upstream cooperation | Fork maintenance | **P1** |
| 4 | Verify-vs-worktree | Verifier sees live tree only → risk verifying stale state → harness briefs must carry worktree path/branch; add to task-brief template + README (partially done via skill) | Correct verification | Low | — | None | **P1** |
| 5 | Observability | Failures surface in raw logs → add periodic health check (automation) summarising log errors + service/model state + kept worktrees | Early detection | Low | Automation tool | None | **P2** |
| 6 | Worktree hygiene | Windows leftovers need restart sweep → schedule/perform sweep; document | Tidier disk | Low | — | None | **P2** |
| 7 | Parallelism | Single resident model serialises agents → consider larger output budget or queued batch dispatch; accept serialization as architecture | Realistic throughput expectations | Low (doc) | — | None | **P2** |
| 8 | Config hygiene | Artist-Alley pins qwen4-local + trimmed provider → inconsistency → align to global or document exception | Predictable model behaviour | Low | Human decision | Project intent unknown | **P2** |
| 9 | Research workflow | Ad-hoc → formalise evidence/citation conventions in a skill | Consistent research output | Low | — | None | **P3** |
| 10 | Sandbox archival | Stale D:\ sandboxes/reports → archive to `backups\` | Cleaner workspace | Low | Human sign-off | None | **P3** |

Quick wins: #4, #5, #6, #8. Architectural: #1, #2, #3, #7.

---

## 10. Prioritised roadmap

- **P0 (this week):** #1 compaction reliability.
- **P1 (next):** #2 GitHub integration (needs repo decision), #3 branch naming (needs decision:
  upstream vs fork), #4 verifier-worktree brief convention.
- **P2:** #5 health-check automation, #6 worktree hygiene, #7 throughput documentation, #8
  Artist-Alley alignment.
- **P3:** #9 research conventions, #10 archival.
- Dependencies: #2 before any issue-driven automation; #3 independent; #1 before long-running
  parallel campaigns.

---

## 11. Open questions (human decisions)

1. **GitHub target**: which repository/org should host harness issues and the Projects backlog?
   (Policy adopted 2026-12-14; currently no target exists.)
2. **Artist-Alley-Inventory**: keep the `qwen4-local` pin (and 8 k output cap) or align to the
   global `swift-qwen4` convention?
3. **Branch naming**: accept plugin-fixed `worktree-<agent>-<id>`, or pursue task-id-bearing
   names (upstream feature request vs maintained local fork)?
4. **Verifier/documenter isolation**: confirm the classification (currently excluded because
   they write harness records in the live tree), or should they be isolated too?
5. **Archival**: may stale `D:\` sandboxes and root-level reports be moved to `backups\`?

---

*Report ends. No changes were made to any configuration for this audit; the only files written
are this report and the earlier worktree-isolation verification record.*