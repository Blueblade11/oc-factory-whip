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

**Context:** The live harness lives in `C:\Users\Blu\.config\opencode\` (config, agents,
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