# Architecture — oc-factory-whip

Evidence basis: `modules/factory-core/engine/README.md` (protocol), `orchestration/harness/HARNESS_AUDIT_REPORT.md`
(audit, 2026-12-14), `docs/DECISIONS.md` (D-001..D-013), `docs/reports/20261214-worktree-isolation-verification.md`,
`modules/factory-agents/agents/*.md`, `config/opencode.json.template`, `config/AGENTS.md`, `orchestration/README.md` (retired-stack history).
Items not exercised in verification are marked *assumed*.

## 1. Component overview

| Component | Path / location | Role |
|---|---|---|
| OpenCode configuration | `config/opencode.json.template` (deployed: `~/.config/opencode/opencode.json`) | Global config: `default_agent: orchestrator`, `model: basalt/qwen4-local`, `plan` exception `model: opencode-go/kimi-k3.1-pro` (fallback `basalt/qwen4-local`), `basalt` provider (OpenAI-compatible, `http://127.0.0.1:8080/v1`), compaction settings, 39 `ask` permission rules, `experimental.subagent_depth: 2`, plugins (audit §2.1) |
| Agent definitions | `modules/factory-agents/agents/{orchestrator,implementer,verifier,documenter}.md` | Custom agents with YAML frontmatter (description, mode, model, steps) + role prompt; no per-agent permission/tool overrides (audit §2.2) |
| Harness engine | `modules/factory-core/engine/harness.ps1` (+ `harness-tests.ps1`, `templates/`) | Deterministic task board: task graph, 9-status lifecycle, file-claim conflict control, verification gating, retry escalation, append-only journal, rendered reports (command set via `harness.ps1 help`; 396/396 self-tests) |
| Worktree plugin | `github:KelpHect/opencode-worktrees#v0.2.2` (pinned in `plugins`, `isolatedAgents: ["implementer","general","build"]`) | Per-dispatch git worktree + branch for coding subagents; enforcement hooks; lifecycle cleanup; bundled `worktree-isolation` skill (audit §3.D) |
| Basalt-Ada inference | External: `%USERPROFILE%\Basalt-Ada` (`http://127.0.0.1:8080`) | Single local server; router enforces one resident model; stable profile IDs `qwen4-local` (IQ3_XXS pack, global default; OpenCode display `Qwen4 35B-A3B IQ3_XXS`) and `qwen4-q5-legacy` (UD-Q5_K_XL pack, selectable legacy/fallback; display `Qwen4 35B-A3B UD-Q5_K_XL`) (audit §2.5, `config/AGENTS.md`) |
| llama-swap router | `config/local/llama-swap/` (runtime `%USERPROFILE%\llama-swap\`, v282) | Client-facing router on `127.0.0.1:8090` when live; manages controlled handoffs between Basalt-Ada (Qwen4, proxied via `basalt-hold.ps1`) and optional Qwen3.5 worker models served by llama.cpp (`qwen3.5-4b`, `qwen3.5-9b`); exclusive residency (one resident model, stop-siblings-first, FIFO); `:8080` direct is the recovery path; delegation **disabled by default** (D-012, `docs/workflow/bounded-delegation.md`) |
| Global instructions | `config/AGENTS.md` | Personas, Basalt-Ada hard rules, agent roster, harness protocol summary |

The repo is the canonical source; the live directory is the deployed copy (D-006).
Retired history: `orchestration/retired/` (2026-12-12 multi-model stack), `orchestration/README.md`.

## 2. Agent interaction

Adapted from audit§4.2. Every agent runs `basalt/qwen4-local` except `plan`
(Perry), which is pinned to the external `opencode-go/kimi-k3.1-pro` (owner-approved
exception; fallback `basalt/qwen4-local`); subagent depth is 2
(`experimental.subagent_depth: 2`) — subagents may spawn one further level (no
grandchildren), so briefs stay self-contained.

```mermaid
flowchart TD
    H[Human: goals, feedback, priorities] --> O
    subgraph Session[OpenCode session - model basalt/qwen4-local; plan: opencode-go/kimi-k3.1-pro]
        O[orchestrator Oscar - primary]
        O -- "subagent tool (depth 2)" --> I[implementer / general / build - ISOLATED worktree+branch]
        O -- "subagent tool" --> V[verifier - live tree, .harness/evidence]
        O -- "subagent tool" --> D[documenter - live tree, .harness/*.md]
        O -- "subagent tool" --> E[explore - read-only]
        I -. "commit on branch worktree-agent-id" -.-> WT[(git worktrees / repo.worktrees/)]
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
    SW[llama-swap v282 - router + llama.cpp worker backends] -. "direct proxy / :8080 recovery" .-> BA
    O -. "gh CLI (authenticated, not wired)" .- G[GitHub Issues/Projects - GAP, D-001 target]
```

Communication model (audit §4.3): briefs in (prompt), structured reports out
(CHANGED/WHY/EXERCISED/DEVIATIONS/BLOCKER); engine state via `harness.ps1` CLI;
isolated-agent status appended to dispatch results and re-injected into orchestrator
context by the plugin.

## 3. Workflows

### 3.1 Development workflow (audit §5.1)

```mermaid
flowchart LR
    R[Request] --> C{Classify}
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
Classification note: with D-001 this repo is the designated backlog target, but gh
integration is not yet wired (audit §5.3, §7 — manual only today).

### 3.2 Git workflow (audit §5.2)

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

All steps verified live except the discard path (`worktree remove --force` +
`branch -D` — not exercised; verification record "Not verified" list).

## 4. Task lifecycle and verification gating

Source: `modules/factory-core/engine/README.md` ("Task model", "Verification stages").

```
Pending ──deps satisfied──▶ Ready ──claim (conflict-checked)──▶ Assigned
   ──start──▶ InProgress ──impl-done──▶ AwaitingVerification
   ──all declared stages resolved──▶ Verified ──complete──▶ Completed
side states: Blocked (block/unblock), Failed (fail / verify-fail)
Failed ──reopen (attempts < maxAttempts)──▶ Ready; at limit → Blocked + escalation
```

Key invariants (engine-enforced, 396/396 self-tested):

- **Verification gate**: `complete` is refused unless the task is Verified — all
  declared stages 1–6 resolved with evidence. Stages: (1) implementation checks,
  (2) static validation, (3) automated tests, (4) build, (5) runtime, (6) independent
  review. Tasks declare applicable stages at `add` time (docs-only: `-Verify 1,6`).
- **Conflict control**: file-ownership claims; the engine refuses overlapping claims
  between Assigned/InProgress tasks (`-Force` overrides with journal record).
- **Retry escalation**: attempt-limited `fail`/`reopen`; at the limit the task goes
  Blocked — re-strategise or ask the user. `skip` verdicts require written
  justification; acceptance criteria are never downgraded to manufacture success.
- **Durability**: state lives on disk (`<project>/.harness/tasks.json` + append-only
  `journal.jsonl`), so work survives session restarts and context compaction —
  resume from `list`/`next`/`report`, never from memory.

Per-project state directory (`.harness/`): engine-managed `tasks.json`,
`journal.jsonl`, `evidence\<TASK>\`, rendered `TASKS.md`/`PROJECT_STATE.md`/
`DELIVERABLES.md`; agent-authored `PROJECT.md`, `DECISIONS.md`, `TEST_RESULTS.md`,
`CHANGELOG.md` (preserved across engine operations). Excluded from git (D-006,
category C below).

## 5. Worktree isolation design

Source: `modules/factory-core/engine/README.md` ("Worktree isolation"), D-003/D-004,
verification record.

- **Scope (D-004):** isolated = `implementer`, `general`, `build` (file-modifying
  coding agents). Not isolated: `orchestrator` (primary), `plan`/`explore`
  (read-only), `verifier` (writes confined to `.harness/evidence/`, must verify
  live state), `documenter` (maintains `.harness/` records in place).
- **Lifecycle:** each `subagent` launch of an isolated agent creates
  `<repo-parent>/<repo>.worktrees/<agent>-<id>` on branch `worktree-<agent>-<id>`
  from origin's default branch (local HEAD when no remote; 5 s-capped fetch, 24 h
  TTL), moves the child session into it, and prepends an isolation note to its
  prompt. Worktree is locked while running.
- **Enforcement:** plugin hooks deny edits/commands/git operations targeting the
  main checkout. Pattern-based — bypasses exist (e.g. non-git `cd`); refusal paths
  were not exercised in verification (*assumed*).
- **Cleanup:** clean finish with no changes → worktree + branch removed
  automatically; changes present → both kept (locked) for orchestrator review;
  failure/interruption never loses work (verified: kept with commit after
  mid-run interrupt). Orchestrator reviews (`git diff base..branch`), merges
  (`git merge --no-ff`), re-runs affected tests/stages, then removes worktree and
  branch. Never merges unreviewed work.
- **Known limitations:** branch names fixed `worktree-<agent>-<rand6>` — no task-id
  embedding (D-003: accepted; identity travels in subagent `description`, briefs,
  and plugin status lines). Worktrees start from the default branch, not from the
  orchestrator's uncommitted tree — briefs must use repo-root-relative paths.
  Windows: empty directories can persist after removal (handle hold; plugin sweeps
  at next start). Non-git directory → isolation fails with a clear error.
- **Concurrency residual:** two isolated agents editing the SAME file both succeed
  and conflict only at merge time — the orchestrator must give disjoint files
  (engine file-claims + briefs; audit §6).

## 6. Context & compaction management

Source: audit §2.1, §3.E, §6; `config/opencode.json.template`.

- Auto background compaction: `buffer: 30%`, `keep.tokens: 15000` (verified live values; H002 template sync).
- Steps budgets: 500 for primary agents (`orchestrator`, built-ins), 300 for
  harness subagents (`modules/factory-agents/agents/*.md` frontmatter).
- The plugin re-injects isolation status into system context after compaction.
- Harness state is deliberately **outside** inference context: everything needed to
  resume is on disk (`tasks.json`, journal, rendered reports), so compaction or
  session loss does not lose task state.
- **Historical observed risk (2026-12-13; mitigated by H002):** server logs
  previously showed `Compaction summary reached the output token limit` with a
  32 k output budget. H002 synchronised the canonical template to the deployed
  65,536-token output budget (30% buffer / 15,000 keep) and independently verified
  the deployment. A real long-session compaction at the target context size remains
  unverified; treat this as a residual validation risk, not an active known
  32 k-template regression.

## 7. Permissions model

Source: `config/opencode.json.template`, audit §2.1, §3.F, §6.

- 39 global permission rules, all `effect: ask` — no allow-all rules:
  - secret reads: `*api-key*`, `*.pem`, `*.key`, `*.pfx`, `*.p12`, `*id_rsa*`,
    `*id_ed25519*`, `*/.ssh/*`, `*credentials*`;
  - destructive shell: `Remove-Item`, `rm`, `del`, `git push`, `git reset --hard`,
    `git clean`, `git branch -D`, `git checkout --`, `git restore`, process/service
    kills, `reg`, `setx`, `winget`, `Invoke-Expression`, `scp`, `ssh`, …
- Basalt API key behind a `{file:}` reference plus read-ask rules; service password
  in local `service.json` (gitignored).
- The worktree plugin adds a deny layer for isolated sessions (main-checkout
  protection).
- Destructive git/shell stays behind `ask` at every layer; the orchestrator performs
  no destructive git ops without explicit user authorisation.

## 8. Single-resident-model constraint & throughput

- The Basalt-Ada router enforces **one model resident at a time**; the ~43 GB Qwen4
  pack swap costs tens of seconds, so agents never swap mid-task. Seven of the eight
  configured agents resolve to `basalt/qwen4-local` (global default + explicit pins);
  `plan` (Perry) uses the external `opencode-go/kimi-k3.1-pro` and therefore does not
  consume Basalt residency. No agent swaps Basalt profiles during ordinary use
  (`config/AGENTS.md`, audit §3.C).
- **Perry fallback:** OpenCode v2 agent `model` is single-valued (the config schema
  has no per-agent fallback field), so a `plan` fallback is an operational
  procedure: the host adapter supplies the primary and fallback models and the
  host config hot-reloads after the one-line edit. Automatic fallback is
  implemented by `tools/perry-fallback.ps1` (T058, D-019; scheduled-task
  registration is a deployment step). The tool names no provider, model,
  endpoint or key path itself - host identity comes from the adapter
  (`docs/workflow/model-fallback-adapter.md`).
- Exclusive residency is now **also enforced across backends by llama-swap**
  (v282, `config/local/llama-swap/`): when the router is live (client-facing
  `:8090`; Basalt `:8080` stays as the direct recovery path), its default
  instance-wide exclusive group — one resident model, stop-siblings-first, FIFO
  queue — mirrors the Basalt rule across Basalt-Ada and the llama.cpp worker
  engines (D-012; PH5 evidence: zero co-residency rows).
- **Throughput implication (audit §4.4, §6):** "parallel" subagents share one
  resident model — requests interleave on a single inference server. Wall-clock
  parallelism is bounded by the router, not by OpenCode; this is the dominant
  throughput constraint. `maxParallel` (default 5, engine-enforced; raised from 3 per D-065/T109) caps task-level
  concurrency; parallelism is treated as architectural interleave, not speedup.
- Hard rules (never kill the server; swaps only via API; config changes need a
  coordinated restart) are inherited from `config/AGENTS.md`.
- Perry (`plan`) external-model exception (D-018) with automatic host-adapter
  fallback (T058, D-019, T351): `tools/perry-fallback.ps1` probes the models
  endpoint configured by the host adapter (free GET) and rewrites only
  `agents.plan.model` between the adapter's primary and fallback models. The
  shipped tool carries no provider, model, endpoint or key-path default; config
  hot-reload applies (no restart, no inference-server interaction). The adapter
  contract is documented in `docs/workflow/model-fallback-adapter.md`.

### 8.1 Bounded delegation (D-012)

**RETIRED (2026-12-16, owner directive, issue #105):** the optional Qwen3.5
bounded worker agent definitions (Qwen3.5-4B/9B, one per llama-swap router
entry) were removed from the live OpenCode config and this repository. The
llama-swap router entries `qwen3.5-4b`/`qwen3.5-9b` and all historical records
are preserved. Bounded delegation was **disabled by default** (D-012), and the
PH6 measurement found **no wall-clock benefit at the tested small scale**
(correctness parity real); larger-scale benchmarking is tracked in issue #60
(parked). The protocol reference — yield/dispatch/drain/resume discipline,
completion barrier, exclusive-residency invariant — remains documented in
D-012 (`docs/DECISIONS.md`) and `docs/workflow/bounded-delegation.md` should
the capability ever be re-registered (requires an owner decision).

## 9. Repository boundaries (D-006)

Four categories govern what is committed vs kept on-machine (`.gitignore` comments
label C and D; A/B inferred from D-006's source-vs-deployed split):

| Category | Content | Handling |
|---|---|---|
| A — canonical source | agent definitions, harness engine + templates + self-tests, orchestration docs, retired history, audit/verification reports, config templates with `{{PLACEHOLDERS}}` | Committed in this repo; deployed to live dir via `tools/bootstrap.ps1` (shipped, D-006) |
| B — live installation | `%USERPROFILE%\.config\opencode\` (opencode.json, agents, orchestration state) | Deployed copy; no symlinks/moves; `tools/doctor.ps1` (shipped) can compare live vs repo |
| C — persistent operational state | `.harness/` task boards, `orchestration/state/`, `*.worktrees/` | Never committed (`.gitignore`); backed up with `tools/backup.ps1` (shipped), never git |
| D — runtime/heavy artefacts | caches, `vendor/`, model/runtime files (`*.basalt`, `*.gguf`, `*.safetensors`), DBs, logs | Excluded via `.gitignore` |

Plus secrets (`service.json`, `*.pem`, `api-key*`, …) and local backups (`*.bak`,
`backups/`) — excluded, never committed. Drift between repo and live install is
possible until a deploy step runs (D-006 consequences).

## 10. Known gaps (audit §7, for orientation)

GitHub issue/project integration (policy defined, target repo designated in D-001,
no wiring); task-id in branch names (D-003 accepted); verifier targeting of
isolated work (workflow convention via briefs/skill); `.worktreeinclude` for
harness state (not exercised); health-check automation (none); research-workflow
formalisation (ad-hoc only). Details and roadmap: audit §7–§10.

## Factory Monitor
Dashboard moved to modules/factory-monitor/ (launch.ps1, /api/architecture). See modules/factory-monitor/dashboard/README.md.
