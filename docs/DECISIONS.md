# Decision Log — opencode-harness

Append-only. Context / decision / consequences. Supersede, never delete.

## D-001 · 2026-12-14 · GitHub backlog target

**Context:** The global work-classification policy (2026-12-14) requires GitHub Issues
+ Projects as the backlog source of truth; no repository existed for the harness itself.
gh CLI is authenticated (Blueblade11; scopes gist/read:org/repo/workflow).
**Decision:** Establish `opencode-harness` as a dedicated **private** GitHub repository —
the canonical source for harness development and its backlog. Application repositories
(e.g. Artist-Alley-Inventory) are not harness repositories.
**Consequences:** Issues track bugs/features/improvements/debt (policy in
`docs/ISSUE_POLICY.md`). GitHub Projects v2 requires the `read:project` scope —
pending `gh auth refresh -s read:project` (user action); until then Issues are the
backlog and Projects is deferred. GitHub availability is never a hard dependency for
local orchestration.

## D-002 · 2026-12-14 · Artist-Alley-Inventory model alignment

**Context:** The project pinned `basalt/qwen4-local` with a trimmed provider redefinition
(8 192 output cap), contradicting the global single-model convention.
**Decision:** Remove the project-level `model` override and the redundant `providers`
block; keep the project's agent step limits (intentional tuning). Global configuration
untouched. Backup: `D:\Artist-Alley-Inventory\opencode.json.pre-model-align.bak`;
project AGENTS.md updated to match.
**Consequences:** Artist-Alley sessions inherit global `basalt/swift-qwen4`; no router
model swaps when working in that project.

## D-003 · 2026-12-14 · Worktree branch naming accepted as-is

**Context:** `opencode-worktrees` v0.2.2 generates fixed branch names
`worktree-<agent>-<random6>`; task/issue identifiers cannot be embedded without
forking the plugin.
**Decision:** Accept the fixed naming. Do not fork or replace the working implementation.
Task identity travels in dispatch metadata (subagent `description`, task briefs, harness
task ids) and is recorded in the plugin status lines kept in orchestrator context.
**Consequences:** Branch→task traceability is indirect (via session/description records).
Reconsider only if upstream adds a naming option. Limitation documented in
`orchestration/harness/README.md` and `docs/reports/20261214-worktree-isolation-verification.md`.

## D-004 · 2026-12-14 · Isolation classification confirmed

**Context:** Audit question: which agents get worktree isolation?
**Decision (confirmed, retain):** isolated = `implementer`, `general`, `build`
(file-modifying coding agents). NOT isolated = `orchestrator` (primary), `plan`/`explore`
(read-only), `verifier` (analysis; writes confined to `.harness/evidence/`; must verify
live state), `documenter` (maintains `.harness/` records in place; fresh worktrees would
strand them).
**Consequences:** The verified worktree implementation (opencode-worktrees v0.2.2,
`isolatedAgents: ["implementer","general","build"]`) is preserved unchanged.

## D-005 · 2026-12-14 · Sandboxes: inventory only

**Context:** Audit flagged stale `D:\` sandboxes; no deletion authority granted.
**Decision:** Inventory and classify only (`docs/SANDBOX_INVENTORY.md`); propose archival
candidates; move nothing without explicit human approval.
**Consequences:** Four stale sandboxes + three root-level reports proposed for archival;
`new-game-project` left untouched pending confirmation.

## D-006 · 2026-12-14 · Repository boundaries

**Context:** The live harness lives in `C:\Users\<user>\.config\opencode\` (config, agents,
orchestration). The repository must become the version-controlled, portable source without
disturbing the live installation.
**Decision:**
- Repo = canonical **source**; the live directory remains the **deployed copy**. No
  symlinks/moves of live files; `tools/bootstrap.ps1` deploys repo → live on a new machine.
- Included: agent definitions, harness engine + templates + self-tests, orchestration docs,
  retired history (recoverability), audit/verification reports, config **templates** with
  machine-specific values replaced by `{{PLACEHOLDERS}}`.
- Excluded (`.gitignore`): `.harness/` state, `orchestration/state/`, `*.worktrees/`,
  `service.json`, secrets, `*.bak`, `backups/`, caches, model/runtime artefacts
  (category D), `vendor/`.
- `AGENTS.md` is committed under `config/` as documentation (contains example machine
  paths; noted in DEPENDENCIES).
**Consequences:** Drift between repo and live install is possible until a deploy step runs;
`tools/doctor.ps1` can compare live vs repo copies. Backups of operational state are the
job of `tools/backup.ps1`, never git.
---

## D-007 — Harness reliability upgrade: targeted, preserve-and-extend (2026-12-14)

**Context:** Upgrade the existing workload harness (PowerShell engine + agent roles +
six-stage verification) to be more resource-aware, fault-tolerant and self-recovering,
without rebuilding it. Baseline reproduced first: 51/51 engine self-tests and a 4/4-task
E2E sandbox, on the actual source.

**Decision:** Keep the deterministic single-file engine, the task-state authority, the
six-stage verification pipeline, cooperative file claims and bounded parallel dispatch.
Add only justified, tested improvements:
- **Atomic state writes** (temp file + rename) to close the partial-write window;
  corrupted state now raises a clear recovery error.
- **Worker pid tracking + `reap`** for conclusive stale-claim recovery (pid liveness is
  the authority; age threshold only when no pid is recorded). Idempotent, journalled,
  never completes a task, never touches Completed work.
- **Opt-in health-aware admission** (`init -HealthUrl`): `next` probes the inference
  service and pauses/queues dispatch when it is unreachable (failOpen controls whether
  work proceeds with a warning). No GPU metrics; any HTTP answer counts as up.
- **PowerShell 5.1 + 7 compatibility** (JSON hashtable fallback, edition-safe sorting,
  UTF-8 BOM). Self-tests grown 51 → 75, green on both editions.

**Explicitly not done (deferred / out of scope):** distributed or multi-machine execution,
a new orchestration framework, external memory services, dashboards, model/serving
changes, worktree isolation changes, and any dynamic concurrency tuning without reliable
evidence. File claims remain cooperative (mechanical isolation is the worktree plugin's
job, not the engine's). Stages 4/5 (build/runtime) remain exercised only against the
simulated E2E sandbox — live-model build/runtime verification is still unproven and is
recorded as a remaining limitation, not claimed.

**Consequences:** The engine stays a single deterministic script; new behaviour is opt-in
(health) or strictly additive (reap, atomic writes), so existing projects and callers are
unaffected. Recovery decisions are auditable in journal.jsonl.

## D-008 — 2026-12-14 — GitHub issue intake layer (tracking, not a competing system)

**Decision:** GitHub Issues become the canonical tracking layer for all work
(user-requested and independently identified tasks, features, improvements,
bugs, refactors, tech debt): an issue is created before implementation begins,
after checking for an existing covering issue (no duplicates). Issues carry
title/objective/expected-outcome/acceptance-criteria/labels; board ids and
issue numbers are cross-linked; commits reference #N; PRs use Closes/Refs #N;
progress is updated; issues close only after verification completes.

**Rationale:** the local board (.harness/tasks.json) is gitignored and invisible
to GitHub consumers; issues #1/#2 showed ad-hoc usage without a convention.
User policy (2026-12-14) makes issue tracking part of task intake.

**Preserved:** the board remains the execution engine and single source of
truth for task state (harness README "GitHub issue tracking" + orchestrator
agent intake rule). No engine change; convention + docs only. Retroactive
issues: #5 (Y001/IMP-005), #6 (Y002/EXP-001b calibration), #7 (Y003/EXP-001b
full run); this policy itself tracked as #4.

## D-009 — 2026-12-14 — Vice / lightweight-workers: DO NOT PROCEED accepted (user)

**Decision:** the multi-agent delegation proposals are REJECTED for the current
environment: (a) Vice Orchestrator two-tier delegation (issue #1, board V001) —
closed, decision accepted; (b) lightweight sub-4B coding workers (issue #8) —
closed, findings accepted. Both carry the recommendation DO NOT PROCEED / DO NOT
ADOPT, accepted by the user 2026-12-14.

**Rationale (evidence on the issues):** hardware wall — 12 GB VRAM with 10.9 GB
resident Qwen4 pack, router-enforced single residency, serialized inference; no
small worker can run concurrently, so Vice degenerates to slower swap-serialized
execution. Published evidence: arXiv 2611.33893 (parallel subagents +1.2-4.7pp at
2.6-3.8x cost; equal-cost single >= multi; weaker-model delegation below single)
and arXiv 2611.24324 (cascade cost savings require co-serving both models —
impossible here). Candidate research: no sub-4B model suitable for delegated
implementation; LFM3-1.7B fabricates completion; MiniCPM5-2B weak independent
agentic-coding signal + poor calibration. Local history: qwen2.5-coder:1.5b
deterministically unfit for agent loops.

**Preserved / consequences:** nothing was implemented, downloaded, or deployed;
the single-agent Basalt-Ada architecture, harness, worktree isolation and
verifier gates remain unchanged and are the standing execution model. Board V001
stays Blocked (rejected). Reopen only on hardware change (more VRAM) or explicit
user reversal with a new authorised benchmark. The escalation-protocol design
(issue #8 §4) remains available as future harness policy if ever authorised.

## D-010 — 2026-12-14 — Qwen3.5-4B delegated-worker workstream: HOLD (architectural conflict)

**Decision:** the authorised Qwen3.5-4B delegation workstream (issue #9, board Z002-Z007) is
ON HOLD by explicit user decision (option D). The DO-NOT-ADOPT records (#1, #8) are preserved.
No serving path is authorised; nothing implemented, served, downloaded, converted, or deployed.

**The specific architectural conflict (verified 2026-12-14):** serving Qwen3.5-4B requires one of
four mutually exclusive changes, each violating a standing constraint:
1. A second inference-backend process (llama.cpp; GGUF cached but never served) — violates the
   single-server / no-additional-backends rule (AGENTS.md hard rules).
2. A new Basalt-Ada profile (.basalt pack) — violates no-additional-models AND requires a
   basalt_config.json change + coordinated server restart (AGENTS.md rule 3).
3. GPU co-residency with the Qwen4 pack — physically impossible (10.9/12.3 GB VRAM consumed).
4. GPU swap lifecycle (/v1/unload -> worker -> /v1/load) — takes Oscar (the resident orchestrator)
   offline during every worker batch; incompatible with Oscar-residency and live escalation.
The authorisation and the constraints cannot both hold; the user chose to preserve the constraints.

**Prerequisites for reconsideration (each requires explicit user approval):**
- A serving-path decision (options 1/2/4 above) with the corresponding constraint waiver, or
- Hardware change (sufficient VRAM for concurrent residency), which dissolves the conflict, or
- Explicit reversal of the DO-NOT-ADOPT records (#1/#8) and of this hold.
- Any resumption keeps: feature disabled by default; independent verification per task; benchmark
  gate before production delegation; success rate never traded for token cost; Basalt-Ada processes
  never killed/restarted without coordination.

**Consequences:** issue #9 stays open as the parked record; Z002 Blocked (hold), Z003-Z007 parked
on it; Z001 (inspection) completed with independent verification. Cycle-3 (Y001-Y003) remains
separately paused and untouched. The Qwen4/Basalt-Ada setup is unchanged.

> **Outcome addendum (2026-12-18 — the decision text above is preserved exactly as written at
> decision time):** the hold on this workstream was reversed by an explicit owner decision
> 2026-12-17 (recorded as D-020 in the project's `.harness/DECISIONS.md`): the serving path is
> **Option B — GPU serving with swap lifecycle** (Basalt `POST /v1/unload` → llama.cpp
> `llama-server.exe` serving Qwen3.5-4B from the cached GGUF at `127.0.0.1:8081` → worker runs →
> `POST /v1/load` restores `qwen4-local`; Basalt-Ada processes never terminated/restarted; Oscar
> offline during the worker window). Issue #9 — closed 2026-12-14 as deferred — was reactivated
> by that decision and its work completed (the issue remains closed with the record). Z003
> (PR #140, `60c9e25`), Z004 (PR #144, `3abdf7e`, G7 owner-approved human-auth merge), Z005
> (PR #147, `712a373`) and Z006 (PR #160, `454470d`) are merged; Z007 performs the final
> independent verification + docs sync. Production delegation remains **disabled** pending
> explicit user go-ahead — the Z006 benchmark found the worker underperforming the Qwen4
> baseline (measurement only, NOT production enablement). V001 (Vice Orchestrator integration)
> remains deferred; the DO-NOT-ADOPT records (#1, #8) are unchanged; D-012's llama-swap records
> stand as written.

## D-011 — 2026-12-14 — Repository renamed and made public

**Decision:** the GitHub repository was renamed in place from
`Blueblade11/opencode-harness` to `Blueblade11/oc-harness-whip` and its
visibility changed from private to PUBLIC (both user-directed, 2026-12-14).
No replacement repository; all branches/tags/issues/PRs/history preserved.
A pre-publish security gate found zero secrets in HEAD and all history.

**Consequences:** D-001's "private repository" wording is superseded by this
entry (append-only log); local remotes and doc references updated; GitHub's
git/CLI/API-level redirect from the old URL works (web redirect delayed).
SECURITY.md updated: the repo is public and must remain so; contents are
architecture/agent-prompts only — no secrets, no machine credentials.

## D-012 - 2026-12-15 - Bounded delegation resumed via llama-swap (supersedes the D-010 serving-path hold; owner directive 2026-12-14, issue #53)

**Decision:** the Qwen3.5 delegation workstream resumes under the owner directive
2026-12-14 ("resume Qwen3.5 delegation using llama-swap", issue #53 epic) within a
BOUNDED scope: worker capability + orchestrator discipline only. Delegation remains
**disabled by default**; enabling is a human decision.

- **Architectural resolution:** D-010's conflict (serving workers without a second
  serving path / GPU contention) is resolved by the llama-swap v282 hold + direct
  proxy adapter: exclusive residency, race-safe hold + exit-sentinel protocol,
  direct :8080 recovery. Verified: P1-P7 ALL PASS (run 7) + independent READY;
  live repoint (PH3); Qwen3.5-9B registration (PH4: 7,623 MiB worker-exclusive
  VRAM, Qwen4 recovery intact); bounded delegation e2e (PH5: 4B + 9B batches,
  zero co-residency rows).
- **Supersession scope:** D-010's HOLD is superseded ONLY for the llama-swap
  serving path. D-009's DO-NOT-PROCEED (Vice #1, lightweight sub-4B workers #8)
  is preserved as history; the DO-NOT-ADOPT records (#1, #8) are unchanged.
  D-009/D-010/#9 history is never edited - this entry only supersedes forward.
- **Measured state (PH6):** at a small-workload scale, delegation was SLOWER in
  wall-clock (273 s / 269 s vs 75 s baseline); correctness parity is real (12/12
  all modes, verifier 3/3, zero rework). Value at larger scale is UNPROVEN -
  no autonomous enablement is justified by the current data.
- **Deliverables:** live worker agent defs + isolatedAgents (machine-local);
  repo-portable defs + delegation doc = PR #58 (G7 agents/** - owner review,
  intentionally unmerged); integration config + docs = PR #56/#57 (merged).

**Consequences:** worker models (qwen3.5-4b, qwen3.5-9b) are registered router
capabilities, not default serving paths; the exclusive-residency invariant and
the direct :8080 recovery path are permanent fixtures; any future enablement
decision references the PH6 measurement and requires the PR #58 owner review.

> **Post-merge status (addendum, 2026-12-15 — the decision text above is
> preserved exactly as written at decision time):** the "intentionally unmerged"
> state of PR #58 was resolved by owner action: PR #58 was reviewed and merged
> (merge commit `c9236a3`), with the worker defs + delegation doc rebased on
> this record in `71bf683`. The G7 human-review requirement was honoured;
> nothing under `agents/**` was merged autonomously. PH0–PH7 are complete and
> independently verified; issue #55 is closed; D-012 itself merged via PR #59
> (`e343bc0`). The PH6 measured state and the default-off policy are unchanged
> by the merge; larger-scale benchmarking is tracked in issue #60.

## D-013 - 2026-12-14 - Repository renamed to oc-factory-whip

**Decision:** the GitHub repository was renamed in place from
`Blueblade11/oc-harness-whip` to `Blueblade11/oc-factory-whip` (the old URL
resolves only via GitHub redirects — issue #87). **Dating source:** the rename
event itself is unrecorded in the activity log (gap tracked in issue #87);
dated 2026-12-14 per the audit-report title
(`docs/improvement/20261214-audit-and-feature-roadmap.md`) and the D-011
context; the earliest record of the new name in this repo is commit 48b70ae
(2026-12-15, README catch-up). A single continuous git history under the new
remote confirms the in-place rename.

**Consequences:** every live (non-historical) reference was swept to
`Blueblade11/oc-factory-whip` in issue #87 / task F005 — docs (README,
ARCHITECTURE, SECURITY, INSTALLATION, MIGRATION, DEPENDENCIES,
docs/ISSUE_POLICY.md, docs/workflow/autonomous-merge-policy.md,
docs/workflow/github-identity.md, docs/features/central-engine-design.md,
orchestration/harness/SKILLS.md) plus functional tooling defaults
(`tools/merge-readiness.ps1` `-Repo` default, `tools/repo-access-baseline.json`
`repos[0]`). Historical/dated records preserve the old name verbatim: D-011
(this log), the audit-report title, and the 2026-12-14 activity-log entries.
D-011's record of the EARLIER rename (`opencode-harness` -> `oc-harness-whip`)
is unchanged; this entry only records forward.

## D-208 - 2026-12-21 - Compaction cost routing (T220 / #305): model knob exists, no safe config change proven

**Context:** T219 raised `compaction.buffer` 30% -> 45%. The 2026-12-21 usage-reduction audit (`D:\usage-reduction-investigation\findings-2026-12-21.md`) identified paid auto-compaction (full-conversation summary request on `hy4-flash`) as the main cost spike driver. T220 asked whether auto-compaction can be routed to a free/large-context model and whether lowering `keep.tokens` below 15000 is safe.

**Evidence (OpenCode v2.6.6, schema/docs fetched 2026-12-21):** top-level `compaction` supports only `auto`, `background`, `keep.tokens`, `buffer`, `prune` (deprecated) - no `compaction.model`. The supported equivalent is `agents.compaction.model` (per docs "Compaction > Model" and `Config.AgentEncoded` schema). Provider/model `settings.compaction.type` (`summary`|`native`) selects local-vs-provider-native compaction, not a different model. Compaction summarizes the full current conversation; `keep.tokens` controls the recent tail retained after compaction, not the compaction-request size.

**Decision:** (1) Do **not** set `agents.compaction.model` now - mechanism is supported, but not proven safe from static evidence (free-model 429/failure behavior during background compaction undocumented; summary quality not live-verified; global behavior change across all sessions). Candidate for a future proven-safe trial: none currently (previously `opencode-go/subq-savant-1.4-free`, now deprecated/removed from opencode-go as of 2026-12-24); use a remaining free model only after compaction-safety verification, with one-key config change + backup + read-back + live compaction verification + rollback. (2) Keep `keep.tokens` at 15000 - lowering risks context loss and does not address the full-conversation compaction-request root cause; no conservative lower value proven safe.

**Consequences:** Live config unchanged (`auto=true, background=true, buffer="45%", keep.tokens=15000`). No model identifiers added to `agents/**` or `modules/factory-core/**`; no G7 paths touched; no server/process control. Detailed note: `docs/workflow/compaction-cost-routing.md`. Oscar records this as D-208 in the canonical `.harness/DECISIONS.md`.


## D-210 - 2026-12-21 - Cost practices for #305 (T221-T223)

**Context:** The 2026-12-21 usage-reduction audit (`D:\usage-reduction-investigation\findings-2026-12-21.md`, evidence outside the repo) showed cache reads dominating token accounting, zero cache-write tokens, 501/1000 calls ending in `tool_calls`, and paid-cost spikes driven by cold/compaction-related large-context rehydrations on `hy4-flash`. T219/T220 already addressed the compaction-buffer/model-routing slice (D-208). T221-T223 required doc-only practices for the remaining levers, with no live config/process changes and no sensitive audit IDs in the repo.

**Decision (three parts):**
1. **Cache warmth (T221):** Establish cache warmth deliberately before large paid-model work by sending a same-path warm-up that carries the stable context; treat free-tier-first-pass as an unproven experiment (cache scope/TTL/cross-tier sharing unknown, 0 cache writes observed). Expected saving is avoiding cold paid turns (observed cold calls were ~146k-254k uncached input with near-zero cache reads vs ~400-800 uncached input once cached). Verify with before/after request logs kept outside the repo.
2. **Session reuse (T222):** Prefer reusing an existing session for continued same-context work over fresh large-context rehydration; compact deliberately at natural boundaries; keep current conservative compaction settings (`buffer=45%`, `keep.tokens=15000`, per T219/D-208) unless a future change is proven safe. Expected saving is avoiding repeated cold-cache ramps and unnecessary rehydrations (dominant paid-cost pattern in the audit). Verify by comparing resumed vs fresh-session uncached input/cache-read/compaction behavior outside the repo.
3. **Tool-call batching (T223):** Batch independent reads/searches in one turn, locate targets with grep/glob before broad reads, avoid redundant re-reads, and keep outputs bounded by the current read-only caps (`tool_output.max_lines=400`, `tool_output.max_bytes=20480`, verified by Oscar 2026-12-21; not changed). Expected saving is fewer context-resending round trips (501/1000 audited calls ended in `tool_calls`); exact reduction is workload-dependent. Verify by comparing tool-call turn counts and request-log tool_call share outside the repo.

**Consequences:** Guidance recorded in `docs/workflow/cost-practices.md`. No live config keys changed; no process/server control; no model identifiers added under `agents/**` or `modules/factory-core/**`; no G7 paths touched; no CSV/request IDs/session IDs copied into the repo. Real savings remain workload-dependent and partly uncertain (cache behavior inferred, not contractually proven); follow-up measurement belongs in external logs, not this repo.

## D-244 - 2026-12-25 - Verifier/explorer role pool and Hy4.1-Flash migration (T532 / #683)

**Context:** owner directive 2026-12-25 (IMMEDIATE): "move all verifier and explorer models to free rotation plus qwen4 local only. remove any pins to [legacy paid Hy4-Flash] via opencode go. make sure this applies to all current active sessions too." Free-rotation membership follows #669 / D-243. Live `~/.config/opencode/opencode.json` and deployed mirrors were updated by the orchestrator (backup-first, 0 deprecated pins in active live files); in-flight subagent sessions dispatched with the old model cannot have their in-session model mutated by config alone, but new dispatches inherit the new config.

**Decision:**
1. Canonical active sources, module profile mirror, manifests, golden render fixture and coupled tests migrate to `opencode-go/hy4.1-flash` (orchestrator + time-routed + depth chains), preserving historical evidence/DECISIONS logs verbatim. `config/AGENTS.md` and its module mirror were already host-agnostic (0 model pins), so no redesign or G7 config-template change was made.
2. `verifier` and `explorer` are restricted to free rotation (`opencode-go/iceman-contributor-free`, `opencode-go/beam-contributor`, `opencode-go/hy4.1-flash`) plus `basalt/qwen4-local` ONLY; the legacy paid Hy4-Flash model is forbidden for these roles.
3. Role membership, fallback order and forbidden list are content in `docs/registries/role-model-pool.json`; `tools/role-model-pool.ps1` is a provider-agnostic, read-only resolver with no hardcoded host model defaults (T348/#429). Cooldown/exclusion fallback picks a free-rotation entry before local Qwen4 and escalates on exhaustion. Hermetic suite `tools/role-model-pool-tests.ps1` (65 assertions, PowerShell 5.1 + 7) asserts pool membership, zero deprecated pins in active config/rules/tools, cooldown fallback and fail-closed violation handling.
4. Coordination: `tools/worker-model-select.ps1`, `worker-rate-limit-check.ps1`, `infinite-quota-registry.json` and their coupled tests are left to parallel PR #664 (#429/#659/#669); `config/AGENTS.md` content redesign is left to parallel T522/PR #680.

**Consequences:** new dispatches inherit the updated config and role pool; running subagent sessions retain their dispatch-time model until they end or are resumed with an allowed fallback. No sessions or processes were interrupted or terminated; no PR merged by this task. G7 review still applies to any touched G7 paths (none touched here).
## D-247 - 2026-12-25 - Hy4-Flash provider-reported ID revert (T539 / #669)

**Context:** T532 (#683, D-244) migrated active sources from `opencode-go/hy4-flash` to the mistaken dotted ID (`hy4` + `.1-flash`) based on the owner-confirmed active session model. Subsequent owner correction (2026-12-25, T539): OpenCode still reports the owner's free Hy4.1-Flash model under the legacy provider ID `hy4-flash` (provider/catalog oversight). The canonical repo pins must match the provider-reported ID so dispatch/config resolution works.

**Decision:**
1. Assume `opencode-go/hy4-flash` as the provider-reported free-model ID for now across active repo sources (config profiles, golden baseline, role-model pool, worker-model registry, selectors/tools, tests, and active docs). Do not rewrite historical decisions before D-247.
2. `verifier` and `explorer` remain restricted to free rotation (`opencode-go/iceman-contributor-free`, `opencode-go/beam-contributor`, `opencode-go/hy4-flash`) plus `basalt/qwen4-local` only; no paid-model pin (#683). The `hy4-flash` forbidden entry is removed from the role pool because `hy4-flash` is the provider-reported ID of the free model (D-244's forbidden entry targeted the same ID as a legacy paid pin; D-247 clarifies the ID is now the free-model catalog ID).
3. Live config and deployed mirrors were already reverted by the orchestrator; this task updates repo-side canonical sources and module manifests only.

**Consequences:** New dispatches and config renders resolve the provider-reported `hy4-flash` ID. If/when the provider catalog renames the model, a follow-up decision will record the new ID and migrate active sources again.


## D-248 - 2026-12-30 - Board-lease conflict: hand work to the lease-holding session, never take over a live lease (owner directive)

**Context:** 2026-12-30 - the factory board lease was held by the Oscar orchestrator session (`ses_d52d99921ffeRTRyl9rpQ5SziN`) while the Basalt-Ada orchestrator session (`ses_d3e95d9a7ffe1U3W6kqOEYsThN`) was blocked by board isolation + owner conflict. The owner directed that queued work be handed to the active lease-holding session to queue and handle (example: issue #970 queued as T1003 by the lease holder for the Basalt-Ada orchestrator).

**Decision:**
1. On a board-lease conflict, never take over or force-write a live lease; hand the work to the active lease-holding session, which queues it (board task) and handles it.
2. The lease-holding session remains the single writer of board state until the owner explicitly releases the lease; other sessions queue through it rather than bypassing isolation.

**Consequences:** Cross-session task requests are delivered to the lease holder (handover message or board comment); the lease holder files/queues the board task and reports back. This record was added via branch `docs/d248-lease-handover-proc` (PR for owner review) because the canonical DECISIONS.md lives on origin/main.

## D-256 - 2026-12-31 - Reasoning-effort policy final record and measured token impact (T391 / #481, T379 FQ-4)

**Context:** T379 (#466) found `opencode-go/hy4-flash` thinking is ON by default, reasoning tokens are billed as output and consume the same `max_tokens` budget, and only `reasoning_effort: "none"` disables it (T388 probe, #478). T389 (#479) applied the owner-approved model-level `providers.opencode-go.models.hy4-flash.settings.reasoningEffort = "none"` to the host `~/.config/opencode/opencode.json` (applied 2026-12-30T15:48:07Z; backup `opencode.json.bak-20261231-hy4-reasoning-none`; effective at the 2026-12-31T10:15:11Z server restart). T915 (#832) already set low/none defaults for worker dispatch chains, and D-252 quarantined `opencode-go/hy4-flash` from subagent dispatch rotation. T390 (#480) verification is complete: verdict `PASS_NO_REGRESSION`, rollback not recommended (evidence `.harness/evidence/T390/report.md`, PR #1290 / merge `858edc2`).

**Decision:** Record the final policy, measured impact and rollback procedure in `docs/workflow/reasoning-effort-policy.md`: (1) worker dispatch chains default to `low`/`none` where the provider exposes the variant (`#low`/`#none`), high/xhigh only on explicit owner direction (registry `thinking_policy`, T915); (2) the `opencode-go/hy4-flash` live setting stays `settings.reasoningEffort = "none"` (host-owned, not in the repo); (3) rollback is removing that setting from the live config plus an owner-coordinated server restart, governed by the T390 rate-normalized verdict rules (>=10 POST default-variant requests; compaction rate per 100 orchestrator requests and brief over-guideline rate).

**Evidence (T390, sampler run 2026-12-31T23:15:21Z; PRE 7 days vs POST 13.0 h):** bare `default`-variant `opencode-go/hy4-flash` POST **135 requests, 0 reasoning tokens** vs PRE 15,554 requests at **38.7%** reasoning share (2,254,055 of 3,563,827 output tokens); orchestrator compaction rate **0.821**/100 requests POST vs threshold 3.026 (PRE 1.351); brief over-guideline rate **10.6%** POST vs threshold 83.2% (PRE 66.6%); 0 empty outputs on the affected model POST. No threshold tripped; the earlier `INCONCLUSIVE_NO_POST_CHANGE_SAMPLE` run (commit `2583923`) is superseded.

**Consequences:** The policy, evidence pointers and rollback are documented in `docs/workflow/reasoning-effort-policy.md` (linked from `README.md` and `docs/workflow/worker-model-allocation.md`); no live config or registry value changes with this record. Because of the D-252 quarantine the setting has no worker-dispatch selection effect until the owner re-enables the model; the orchestrator runs other models (`opencode/hy4-flash-free#none`, `vercel/deepseek/*#low`), so orchestrator-side metrics cannot exercise the setting (T390 advisory). `.harness/DECISIONS.md` is the production-only operational log; this tracked entry is the owner-facing record.

## D-257 - 2026-12-31 - D-224 automatic in-session swap via vendored OpenCode plugin (T1090 / #1066, owner choice)

**Context:** D-224 swaps a stuck child session onto the next selector-chain model by resuming the same `sessionID`, but that resume step was manual orchestrator work. Issue #1066 / T1090 asked for a decision: keep manual-with-directive or automate via an OpenCode plugin. The owner chose the local vendored plugin route (not a third-party package).

**Decision:**
1. Automatic in-session swap is implemented as a vendored OpenCode v2 server plugin at `orchestration/vendor/opencode-d224-autoswap/`, installed at `~/.config/opencode/orchestration/vendor/opencode-d224-autoswap/` and pinned in `config/opencode.json.template` via `file:///C:/Users/Blu/.config/opencode/orchestration/vendor/opencode-d224-autoswap` with `maxSwapsPerSession: 3`, `onlyChildSessions: true`.
2. The plugin owns only the mechanical swap: OpenCode `retry` hook (same-model retry refused) plus event fallback -> child-session filter -> selector (`tools/worker-model-select.ps1 -Depth 1 -SkipLocalProbe -ExcludeModel <failed>`) -> fail-closed paid guard (`tools/paid-routing-guard.ps1` must return `allowed: true`) -> `interrupt`/`switchModel`/`prompt` on the same session; every decision lands in the gitignored JSONL ledger `orchestration/state/d224-autoswap-ledger.jsonl`.
3. Fail-closed boundaries stay explicit: selector/guard errors or missing scripts refuse the swap (`no-candidate` / `refused`), the per-session cap prevents swap loops, and primary sessions are refused unless explicitly enabled.
4. Codification is deterministic (zero-token): `tools/opencode-d224-autoswap-apply.ps1 apply|verify`, `tools/opencode-d224-autoswap-plugin-drift-guard.ps1`, hermetic PowerShell tests and `node --test` unit tests.
5. The config template edit is a G7 path: owner human review is required before merge.

**Consequences:** Manual D-224 resume remains the fallback when the plugin is not loaded or refuses (the ledger records the reason); `worker-rate-limit-check.ps1` resume directives are unchanged. Live `~/.config/opencode/opencode.json` still needs the plugin entry plus `apply` after owner-approved merge and restart. Work landed on branch `t1090-d224-automation`.

## D-258 - 2027-01-02 - R6 anti-cheat guard: block real global OpenCode config writes (T1397 / #1410)

**Context:** On 2027-01-02 a peer wave (harness-wave-jan02, T010/#1103) test modules/factory-tools/tools/post-compaction-state-reload-tests.ps1 constructed the fallback path via `Join-Path $env:USERPROFILE '.config\\opencode'` and wrote `AGENTS.md` there twice (13:43:29Z, 13:46:15Z), clobbering the real global ~/.config/opencode/AGENTS.md (8230 bytes -> 57 bytes) mid-session. The file was restored from session context and set read-only as a stop-gap. Root cause class defect: no deterministic guard prevented scripts/tests from targeting the real user-profile global OpenCode config.

**Decision:**
1. Extend 	ools/anti-cheat-lint.ps1 with rule **R6 R6-real-global-config** (allowlist key 
eal-global-config). R6 fails closed when an added line in a script file (*.ps1/*.psm1/*.psd1/*.sh/*.bash/*.zsh/*.cmd/*.bat/*.py) references the real global OpenCode config path via $env:USERPROFILE/$HOME/~ joined to .config/opencode, or a hardcoded `C:\Users\<user>\.config\opencode` path.
2. The finding message states the remediation: override $env:USERPROFILE to a temp dir inside the fixture and restore the original in inally; build the config path from the temp-home variable (not from $env:USERPROFILE); never touch the real profile.
3. Hermetic self-tests added in `tools/anti-cheat-lint-tests.ps1` (section I): violating fixtures fail (Join-Path/$env:USERPROFILE, $HOME, tilde, and hardcoded `C:\\Users\\<user>\\.config\\opencode` path forms), a hermetic temp-home pattern passes, markdown mention is out of scope, and allowlist `contains` works. Lint/test fixture lines are allowlisted by `# fixture` marker in `tools/anti-cheat-allowlist.json`.
4. Workflow doc updated: docs/workflow/anti-cheat-lint.md (R6 row + allowlist rule name). This decision records the incident.

**Consequences:** Any future test/script that targets the real user-profile global config fails the anti-cheat lint deterministically (zero-token, no network). The peer T010/#1103 test must be fixed to the hermetic temp-home pattern (tracked separately by the peer wave). The read-only stop-gap on the real global config is not a substitute for this guard; the guard is the codified prevention. No global config files were edited by this task.

## D-259 - 2027-01-02 - Global config sandbox + tamper guard (T1397 / #1410, shift-left fallback)

**Context:** D-258 added R6 lint detection for real-profile global config path references, but detection alone is not sufficient: a buggy test could still clobber the real global config before lint runs, and there was no restore mechanism.

**Decision:**
1. 	ools/check.ps1 sandboxes USERPROFILE + HOME to a per-run temp dir for suite child processes and restores after the run (minimal env-wrap around suite invocation; separate area to limit merge conflict with PR #1412).
2. 	ools/global-config-tamper-guard.ps1 provides deterministic zero-token tamper detection: known-good snapshot/manifest (sha256+size) of global config files; check fails loudly on mismatch and restores from snapshot + journals; 
efresh is explicit-only. Default root resolves the real profile; tests override to temp dirs.
3. Hermetic tests: 	ools/check-env-sandbox-tests.ps1 proves sandbox active + restored; 	ools/global-config-tamper-guard-tests.ps1 proves tamper->fail+restore, missing/unexpected file handling, explicit refresh only, and real global config unchanged.
4. Process codified in docs/workflow/global-config-tamper-guard.md and R6 in docs/workflow/anti-cheat-lint.md. G7 paths (config/AGENTS.md, gents/**, .github/**) not edited.

**Consequences:** Defense-in-depth: R6 blocks the pattern, check.ps1 sandboxes suites, tamper guard detects/restores drift. The tamper guard is host-local (manifest/snapshot under gitignored orchestration/state/global-config-snapshot/); it should be wired into the deterministic gate set after an explicit refresh on the target host (follow-up). No real global config was written by this task.


## D-260 - 2027-01-02 - Tamper guard wired into check.ps1 preflight (T1397 / #1410 follow-up)

**Context:** D-259 delivered the tamper guard but left gate wiring as a follow-up.

**Decision:** 	ools/check.ps1 preflight now runs global-config-tamper-guard.ps1 -Mode check when a host snapshot manifest exists; if the manifest is absent (CI/fresh env) it prints a clear SKIP note and continues (guard CLI remains fail-closed on missing manifest). Hermetic wiring tests added (	ools/check-global-config-guard-wiring-tests.ps1: absent-skip, clean-pass, tamper-fail+restore).

**Consequences:** Local/host runs with a refreshed snapshot fail loudly on global-config tamper and restore. Host snapshot refreshed 2027-01-02 (13 files). CI runners without a manifest skip the wiring (no false fail) while the guard's own CLI stays fail-closed.
