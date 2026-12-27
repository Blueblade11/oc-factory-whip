/*
 * Static structured architecture model for the dashboard.
 * Derived from ARCHITECTURE.md (repo root). Keep this data factual and in sync
 * with that document; the UI renders everything from this object.
 *
 * ES5-compatible, no dependencies. Global: ARCH_DATA.
 */
var ARCH_DATA = {

  title: 'oc-factory-whip — Architecture Dashboard',
  subtitle: 'Interactive map of the OpenCode execution harness (source: ARCHITECTURE.md)',

  /* ARCHITECTURE.md §1 — 7 table rows + GitHub/gh integration status (§3.1, §10). */
  components: [
    {
      id: 'opencode-config',
      name: 'OpenCode configuration',
      path: 'config/opencode.json.template (deployed: ~/.config/opencode/opencode.json)',
      role: 'Global config: default agent, models, permissions, experimental depth and plugins.',
      facts: [
        'default_agent: orchestrator; model: basalt/qwen4-local',
        'plan (Perry) is the single pinned exception (see Model Routing)',
        'basalt provider: OpenAI-compatible at http://127.0.0.1:8080/v1',
        'Compaction settings + 39 global permission rules (all effect: ask)',
        'experimental.subagent_depth (1 or 2, read at runtime), plugins (worktree plugin)',
        'Canonical source is the repo; the live dir is the deployed copy (D-006)'
      ]
    },
    {
      id: 'agent-defs',
      name: 'Agent definitions',
      path: 'modules/factory-agents/agents/*.md',
      role: 'Custom agents with YAML frontmatter (description, mode, model, steps) plus a role prompt.',
      facts: [
        'Module layout: documenter, implementer, orchestrator, qwen35-worker, verifier and vice definitions',
        'No per-agent permission or tool overrides (audit §2.2)',
        'Built-in agents also used: explore, general, build',
        'plan (Perry) is the one fixed model exception',
        'Primary agents: 500 steps; harness subagents: 300 steps'
      ]
    },
    {
      id: 'harness-engine',
      name: 'Harness engine',
      path: 'modules/factory-core/engine/harness.ps1 (+ harness-tests.ps1, templates/, README.md)',
      role: 'Deterministic task board: task graph, 9-status lifecycle, conflict control, verification gating, journal, reports.',
      facts: [
        'Harness protocol README: modules/factory-core/engine/README.md (task model, verification stages)',
        'State on disk: <project>/.harness/tasks.json + journal.jsonl (append-only)',
        'Command set via harness.ps1 help; 396/396 self-tests',
        'maxParallel default 5 (engine-enforced)',
        'complete refused unless the task is Verified (stages 1–6)'
      ]
    },
    {
      id: 'worktree-plugin',
      name: 'Worktree plugin',
      path: 'github:KelpHect/opencode-worktrees#v0.2.2 (pinned in plugins)',
      role: 'Per-dispatch git worktree + branch for coding subagents, with enforcement hooks and lifecycle cleanup.',
      facts: [
        'isolatedAgents: ["implementer", "general", "build"]',
        'Worktree per subagent launch: <repo-parent>/<repo>.worktrees/<agent>-<id>',
        'Branch: worktree-<agent>-<id>, from origin default branch (local HEAD when no remote)',
        'Locked while running; clean no-change finish removes it automatically',
        'Main checkout protected by deny hooks; bundled worktree-isolation skill',
        'Residual: two agents editing the same file conflict only at merge time'
      ]
    },
    {
      id: 'basalt-ada',
      name: 'Basalt-Ada inference',
      path: 'External: %USERPROFILE%/Basalt-Ada (http://127.0.0.1:8080)',
      role: 'Single local inference server; the router enforces exactly one resident model.',
      facts: [
        'Profile qwen4-local: IQ3_XXS pack, global default',
        'Profile qwen4-q5-legacy: UD-Q5_K_XL pack, selectable legacy/fallback',
        'A ~43 GB pack swap costs tens of seconds — agents never swap mid-task',
        'Hard rules: never kill the server; swaps only via API; config changes need a coordinated restart',
        'This dashboard NEVER contacts 127.0.0.1:8080'
      ]
    },
    {
      id: 'llama-swap',
      name: 'llama-swap router',
      path: 'config/local/llama-swap/ (runtime %USERPROFILE%/llama-swap, v282)',
      role: 'Client-facing router (127.0.0.1:8090 when live) managing controlled handoffs and exclusive residency.',
      facts: [
        'Manages Basalt-Ada (via basalt-hold.ps1) and optional llama.cpp worker models',
        'Default instance-wide exclusive group: one resident model, stop-siblings-first, FIFO',
        ':8080 direct stays as the recovery path',
        'Delegation disabled by default (D-012; optional worker definitions retired 2026-12-16)',
        'PH5 evidence: zero co-residency rows'
      ]
    },
    {
      id: 'global-instructions',
      name: 'Global instructions',
      path: 'config/AGENTS.md',
      role: 'Personas, Basalt-Ada hard rules, agent roster and harness protocol summary.',
      facts: [
        'Persona: orchestrator = Oscar (agent ID unchanged)',
        'Dispatch-time model chain and fallback policy',
        'Key-rotation / model-artifact rules live in the environment-reference skill',
        'Hard rules inherited by every agent session'
      ]
    },
    {
      id: 'github',
      name: 'GitHub / gh integration',
      path: 'Policy: docs/workflow/github-identity.md (target repo designated in D-001)',
      role: 'Issue/project tracking layer — policy defined, wiring NOT yet implemented.',
      facts: [
        'Human owner Blueblade11; AI developer OscarOcHarness',
        'Dev git ops run as OscarOcHarness; merges are policy-gated (G1–G8)',
        'Issues/PRs only in repos owned by OscarOcHarness or Blueblade11',
        'gh CLI is authenticated but not wired into the harness (manual today)',
        'D-001 designates this repo as the backlog target — this dashboard is its first artifact',
        'Status: GAP (audit §7, §10)'
      ]
    }
  ],

  /* Agents tab: embedded fallback roster. Merged with GET /api/agents at runtime. */
  agents: [
    {
      id: 'orchestrator',
      name: 'orchestrator (Oscar)',
      mode: 'all',
      model: 'basalt/qwen4-local (session default)',
      isolated: false,
      primary: true,
      steps: 500,
      role: 'Primary coordinator: plans, decomposes, dispatches, gates verification, integrates.',
      note: 'Persona only — agent ID stays orchestrator.'
    },
    {
      id: 'implementer',
      name: 'implementer',
      mode: 'subagent',
      model: 'dispatch-time chain (depth 1)',
      isolated: true,
      primary: false,
      steps: 300,
      role: 'Feature development, bug fixes, refactoring, integration and debugging.',
      note: 'Isolated worktree + branch; self-contained brief; reports CHANGED/WHY/EXERCISED/DEVIATIONS/BLOCKER.'
    },
    {
      id: 'verifier',
      name: 'verifier',
      mode: 'subagent',
      model: 'dispatch-time chain (depth 1)',
      isolated: false,
      primary: false,
      steps: 300,
      role: 'Independent verification stages 1–6; writes evidence under .harness/evidence/.',
      note: 'Verifies live state; never fixes code.'
    },
    {
      id: 'documenter',
      name: 'documenter',
      mode: 'subagent',
      model: 'dispatch-time chain (depth 1)',
      isolated: false,
      primary: false,
      steps: 300,
      role: 'Evidence-only project docs (.harness/PROJECT.md, DECISIONS, TEST_RESULTS, CHANGELOG).',
      note: 'Maintains records in place; no code changes.'
    },
    {
      id: 'explore',
      name: 'explore',
      mode: 'subagent',
      model: 'dispatch-time chain (depth 1)',
      isolated: false,
      primary: false,
      steps: 300,
      role: 'Read-only search agent for broad codebase questions.',
      note: 'Works from excerpts; returns conclusions, not full file dumps.'
    },
    {
      id: 'general',
      name: 'general',
      mode: 'subagent',
      model: 'dispatch-time chain (depth 1)',
      isolated: true,
      primary: false,
      steps: 300,
      role: 'General-purpose worker for research and multi-step tasks.',
      note: 'Isolated via the worktree plugin when it modifies files.'
    },
    {
      id: 'plan',
      name: 'plan (Perry)',
      mode: 'primary',
      model: 'opencode-go/deepseek-v4.1-flash',
      isolated: false,
      primary: true,
      steps: 500,
      role: 'The one fixed model exception — architecture/planning specialist.',
      note: 'Fallback to basalt/qwen4-local via tools/perry-fallback.ps1 (manual one-line edit or scheduled probe). Never consumes Basalt residency while on the external model.'
    },
    {
      id: 'build',
      name: 'build',
      mode: 'subagent',
      model: 'dispatch-time chain (depth 1)',
      isolated: true,
      primary: false,
      steps: 300,
      role: 'Build agent (built-in); candidate for isolated coding dispatch.',
      note: 'Listed in the plugin isolatedAgents set alongside implementer and general.'
    }
  ],

  /* Dispatch-time routing (depth 1) — from config/AGENTS.md and orchestrator.md. */
  dispatch: {
    depth: 1,
    chain: [
      { label: '1', title: 'Free opencode-go rotation', detail: 'opencode-go free-model rotation (first choice, no marginal cost).' },
      { label: '2', title: 'llama-local/qwen3.5-4b', detail: 'First paid fallback; local worker model served via llama.cpp.' },
      { label: '3', title: 'commandcode/deepseek/deepseek-v4.1-flash', detail: 'Fallback of last resort before escalation.' }
    ],
    rules: [
      'Run worker-model-select.ps1 -Depth <N> before each dispatch; pass selected_model to the subagent tool.',
      'On 429/quota, timeout or provider failure: swap to the next fallback_chain entry and retry the same brief.',
      'Never retry the same model; record the swap (model, reason, timestamp).',
      'If the chain is exhausted, escalate — escalation is never automatic and the task is never silently dropped.',
      'Config may set experimental.subagent_depth: 2 (D-024): a level-1 worker may spawn up to 2 narrow children, but no grandchildren.'
    ]
  },

  /* ARCHITECTURE.md §3.1 — development workflow. */
  developmentWorkflow: [
    { label: '1', title: 'Request', detail: 'Owner goal, feedback or priority enters the session.' },
    { label: '2', title: 'Classify', detail: 'Decide the work type and the designated backlog target (D-001). Issue intake is manual today — gh is not wired.' },
    { label: '3', title: 'harness add / update', detail: 'Create or update tasks with unique IDs, acceptance criteria, deps and verification stages.' },
    { label: '4', title: 'harness next', detail: 'List conflict-free, dependency-ready tasks within maxParallel (default 5).' },
    { label: '5', title: 'Brief per task', detail: 'Self-contained brief from templates/task-brief.md; include files in scope and the subagent model.' },
    { label: '6', title: 'Implementer worktree', detail: 'Isolated implementer/general/build agent edits and commits on its branch.' },
    { label: '7', title: 'harness impl-done', detail: 'Implementation agent hands off; ownership of the task moves to the orchestrator.' },
    { label: '8', title: 'Verifier stages 1–6', detail: 'Independent verification of declared stages with evidence; implementation agents never verify themselves.' },
    { label: '9', title: 'Pass → integrate', detail: 'Oscar reviews the diff, merges --no-ff, re-runs affected tests, removes worktree and branch.' },
    { label: '9b', title: 'Fail → correct', detail: 'fail / verify-fail increments attempts; a corrective task is reopened. At the attempt limit the task is Blocked + escalation.' },
    { label: '10', title: 'Report + document', detail: 'harness report plus documenter records; final report distinguishes verified from unverified.' },
    { label: '11', title: 'Loop', detail: 'If more work remains, return to harness next; otherwise finish.' }
  ],

  /* ARCHITECTURE.md §3.2 — git / worktree workflow. */
  gitWorkflow: [
    { label: '1', title: 'Isolated dispatch', detail: 'Orchestrator spawns an isolated coding agent with a self-contained brief.' },
    { label: '2', title: 'Worktree + branch', detail: '<repo-parent>/<repo>.worktrees/<agent>-<id> from origin/HEAD or local HEAD; locked while running.' },
    { label: '3', title: 'Edits + commits', detail: 'Agent edits and commits only on its branch; main checkout is off limits.' },
    { label: '4', title: 'Changes?', detail: 'Decision point after the agent finishes or is interrupted.' },
    { label: '5', title: 'No changes → discard', detail: 'Worktree and branch removed automatically. (Force-discard path is not exercised in verification — assumed.)' },
    { label: '6', title: 'Changes → keep locked', detail: 'Worktree + branch retained for Oscar review; interruption never loses work.' },
    { label: '7', title: 'Oscar integrates', detail: 'Review diff → merge --no-ff → tests → worktree remove → branch -d. Never merge unreviewed work.' }
  ],

  /* ARCHITECTURE.md §4 — state machine. */
  lifecycle: [
    { id: 'Pending', name: 'Pending', side: false, entry: 'Created by harness add.', rules: 'Deps not yet satisfied. Sync-Statuses promotes to Ready when all deps are Completed.' },
    { id: 'Ready', name: 'Ready', side: false, entry: 'All dependencies satisfied; reopened below the attempt limit; or unblocked.', rules: 'Eligible for harness next within maxParallel. File-claim conflicts are checked at claim time.' },
    { id: 'Assigned', name: 'Assigned', side: false, entry: 'Agent claims a Ready task (conflict-checked).', rules: 'Overlapping file claims between Assigned/InProgress tasks are refused; -Force overrides with a journal record.' },
    { id: 'InProgress', name: 'InProgress', side: false, entry: 'Agent starts the claimed task.', rules: 'Work happens here; implementation agent must not verify its own output.' },
    { id: 'AwaitingVerification', name: 'AwaitingVerification', side: false, entry: 'harness impl-done.', rules: 'Independent verifier resolves declared stages 1–6 with evidence: checks, static, tests, build, runtime, review.' },
    { id: 'Verified', name: 'Verified', side: false, entry: 'All declared verification stages resolved.', rules: 'Gate satisfied — complete is now permitted. Stage declares at add time (docs-only: -Verify 1,6).' },
    { id: 'Completed', name: 'Completed', side: false, entry: 'harness complete from Verified.', rules: 'complete is REFUSED from any other state; acceptance criteria are never downgraded to manufacture success.' },
    { id: 'Blocked', name: 'Blocked', side: true, entry: 'harness block, fail at the attempt limit, or verify-fail escalation.', rules: 'Requires re-strategy or an owner decision; unblock returns to Ready. skip verdicts need written justification.' },
    { id: 'Failed', name: 'Failed', side: true, entry: 'fail / verify-fail (increments attempts).', rules: 'reopen to Ready only while attempts < maxAttempts; at the limit the task is Blocked.' }
  ],

  /* ARCHITECTURE.md §8 — single-resident model & throughput. */
  modelRouting: {
    headline: 'One model resident at a time',
    points: [
      { title: 'Single residency', detail: 'The Basalt-Ada router enforces one resident model. A ~43 GB pack swap costs tens of seconds, so agents never swap mid-task.' },
      { title: 'Who uses Basalt', detail: 'Seven of eight configured agents resolve to basalt/qwen4-local. plan (Perry) runs on the external opencode-go/deepseek-v4.1-flash and does not consume Basalt residency.' },
      { title: 'Perry exception', detail: 'agent model is single-valued in the OpenCode schema — no per-agent fallback field. Fallback is an operational procedure: set agents.plan.model back to basalt/qwen4-local (one-line edit; config hot-reloads).' },
      { title: 'Automated fallback', detail: 'tools/perry-fallback.ps1 probes OpenCode Go and rewrites only agents.plan.model — unreachable → basalt/qwen4-local; reachable → opencode-go/deepseek-v4.1-flash. No restart, no Basalt interaction.' },
      { title: 'llama-swap exclusivity', detail: 'v282 (config/local/llama-swap/) enforces one resident model across backends: stop-siblings-first, FIFO queue. :8080 direct is the recovery path.' },
      { title: 'Throughput', detail: '"Parallel" subagents share one resident model and interleave on a single inference server. Wall-clock parallelism is bounded by the router, not OpenCode. maxParallel (default 5) caps task-level concurrency.' },
      { title: 'Bounded delegation retired', detail: 'D-012 optional Qwen3.5 workers were retired 2026-12-16; router entries are preserved but delegation is disabled by default. Re-registration requires an owner decision.' }
    ]
  },

  /* ARCHITECTURE.md §9 — repository boundaries (D-006). */
  repoBoundaries: [
    { cat: 'A', name: 'Canonical source', content: 'Agent definitions, harness engine + templates + self-tests, orchestration docs, retired history, audit/verification reports, config templates with {{PLACEHOLDERS}}.', handling: 'Committed here; deployed to live dir via tools/bootstrap.ps1.' },
    { cat: 'B', name: 'Live installation', content: '%USERPROFILE%/.config/opencode/ (opencode.json, agents, orchestration state).', handling: 'Deployed copy; no symlinks/moves; tools/doctor.ps1 can compare live vs repo.' },
    { cat: 'C', name: 'Persistent operational state', content: '.harness/ task boards, orchestration/state/, *.worktrees/.', handling: 'Never committed (.gitignore); backed up with tools/backup.ps1, never git.' },
    { cat: 'D', name: 'Runtime / heavy artefacts', content: 'Caches, vendor/, model/runtime files (*.basalt, *.gguf, *.safetensors), DBs, logs.', handling: 'Excluded via .gitignore.' }
  ],

  /* ARCHITECTURE.md §10 — known gaps. */
  knownGaps: [
    { title: 'GitHub issue/project integration', detail: 'Policy defined and target repo designated in D-001, but no wiring. gh CLI is authenticated yet manual-only. This dashboard is the first D-001 artifact.', source: 'audit §7, §10' },
    { title: 'Task-id in branch names', detail: 'Worktree branches use worktree-<agent>-<rand6>; no task-id embedding (D-003 accepted). Identity travels in briefs and plugin status lines.', source: 'D-003' },
    { title: 'Verifier targeting of isolated work', detail: 'Handled by workflow convention via briefs/skill rather than a plugin hook.', source: 'audit §7' },
    { title: '.worktreeinclude for harness state', detail: 'Not exercised in verification.', source: 'audit §7' },
    { title: 'Health-check automation', detail: 'None present.', source: 'audit §7' },
    { title: 'Research-workflow formalisation', detail: 'Ad-hoc only.', source: 'audit §7' }
  ],

  /* Verification stages from the engine README (§4). */
  verificationStages: [
    { n: 1, name: 'Implementation checks' },
    { n: 2, name: 'Static validation' },
    { n: 3, name: 'Automated tests' },
    { n: 4, name: 'Build' },
    { n: 5, name: 'Runtime' },
    { n: 6, name: 'Independent review' }
  ]
};
