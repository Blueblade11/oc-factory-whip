# Centralised Harness Engine — Architecture Assessment & Design

**Date:** 2026-12-14 · **Initiative:** centralised, automatically updating harness
**Status:** DESIGN — not implemented. Depends on H001 (lock, DONE/verified) and H002 (docsync).

## 1. Architecture assessment (verified 2026-12-14)

**Canonical engine:** `D:\opencode-harness` repo (GitHub `oc-harness-whip`), per D-006.
**Deployed copy:** `C:\Users\Blu\.config\opencode\orchestration\harness\` — synced via
`tools/bootstrap.ps1` (manual `-Force`). Doctor `-CompareLive` detects drift.

**Project inventory (all discovered on disk):**

| Project | State | Engine reference | Notes |
|---|---|---|---|
| `D:\new-game-project` | `.harness\` 33 tasks, v1 | global AGENTS.md → live install | legacy root-level rendered docs (TASKS.md etc.) — cosmetic; 2 worktree dirs |
| `D:\skills-to-pay-the-bills` | `.harness\` 11 tasks, v1 | same | **custom docs inside `.harness\`** (DESIGN/INVESTIGATION/HANDOFF_CHECK/COMMUNITY_SKILLS) — project-specific, must never be overwritten |
| `D:\harness-audit-sandbox` / `-e2e-sandbox` / `-live-verify-sandbox` | 5/4/1 tasks | same | historical verification sandboxes |
| `D:\opencode-harness` (the repo itself) | 45 tasks | repo (self) | |

**Key findings:**
1. **Engine sharing already exists** — no project carries an engine copy; all invoke the
   live install. "Central engine" = formalise + version what already is.
2. **Updates are manual** (`bootstrap.ps1 -Force`), with no version check, compatibility
   gate, pinning, or safe-boundary detection.
3. `tasks.json` carries an **unused** `version=1` (state-schema version, never validated —
   audit F4). No engine version exists anywhere.
4. Version coexistence: trivial today (shared engine + per-project state); the only real
   coupling is the state-schema/engine contract.
5. Risks to protect: project `.harness\` content (state + custom docs), live `opencode.json`
   (never touched by engine updates), the two locked paused worktrees.

## 2. Design

### 2.1 Separation of concerns
- **Central (this repo → live install):** harness.ps1, harness-tests.ps1, templates/,
  harness README, engine version metadata. ONE deployed engine; projects inherit by reference.
- **Project-specific (untouched by updates):** `.harness\` (tasks.json, journal, evidence,
  PROJECT.md, DECISIONS.md, TEST_RESULTS.md, CHANGELOG.md, CHECKPOINT.md, custom docs),
  project AGENTS.md/instructions, git config, pin files.

### 2.2 Versioning & compatibility
- **Engine version** (semantic): `$script:EngineVersion = '2.0.0'` in harness.ps1 +
  a `version` field rendered into engine output (`list --version`, help). H001-era engine
  = 2.0.0 baseline (lock + pause = first "major-compatible" feature set).
- **State schema version**: existing `tasks.json.version` (stays 1; bumped only by
  migration). `Read-State` validates: schema version <= engine-supported AND
  engine min-state >= state version else refuse with a migration message (fixes audit F4).
- **Compatibility rule:** engine minor/patch updates never change state schema; major
  bumps ship a `migrate` verb. A project with a pinned older engine keeps working
  (engine is stateless w.r.t. project internals; older engine + newer state = refuse).
- **Pin:** `.harness\engine-pin` (optional file, content = required engine version or
  `>=X.Y`). Doctor/`next` honour it: refuse dispatch if live engine < pin.

### 2.3 Update mechanism (local, zero network)
The engine is a local file set; "automatic" = automatic *application at safe boundaries*,
not a background service:
- **Check:** `doctor.ps1 -EngineUpdate` (or engine `update -Check`): compares repo engine
  hash/version vs live engine hash/version; reports available update + version delta.
- **Apply (safe boundary):** engine `update -Apply`:
  1. Scans ALL discovered project boards for unpaused Assigned/InProgress tasks;
     refuses if any are active (safe-boundary rule). Discovery: central registry file
     `orchestration\state\projects.json` beside the engine (written by `init -Register`,
     `-Registry` overridable; manual edit OK). Chosen over the earlier `.harness\` sketch
     because the registry is global (lists all projects) and must not live inside any one
     project's `.harness\`; `orchestration\state\` is the engine's operational home.
  2. Stages new engine files to `*.update-staging\`, verifies hashes.
  3. Atomic swap: Move-Item each file over the live copy (NTFS atomic); keeps
     `*.prev` backup of every replaced file.
  4. On any failure: restore from `*.prev` (automatic rollback), exit non-zero.
  5. Journals the update in the live `orchestration\state\` + per-project journals get
     an `engine-update` event on next command (state untouched otherwise).
- **Never touched:** project `.harness\` content, live `opencode.json`, agents/ (bootstrap's
  job — engine updates are narrower than bootstrap; they only replace engine files).
- **New projects:** `init -Register` points at the live engine → automatically current.
- **Interrupted update:** staging dir + `.prev` backups make resume/rollback deterministic
  (test 9).

### 2.4 Migration inventory (existing projects)
- All 6 projects: **no engine copies to replace** (finding 1) — migration = registration
  only (`init -Register` adds the project to `projects.json` so update safety checks see it).
- Preserve local modifications: new-game-project legacy root docs untouched;
  skills-to-pay-the-bills custom `.harness\` docs untouched (engine update never writes there).
- Conflicting configurations: none found (all v1 state, same engine).
- Manual intervention: none required today; the mechanism reports if a pin blocks.

## 3. Implementation plan (board tasks, after H003–H005)
- **C001** engine version + state-schema validation on read (fixes F4) + `list --version`.
- **C002** `init -Register` + `projects.json` registry + doctor `-EngineUpdate` check.
- **C003** `update -Apply` (safe-boundary scan, staging, atomic swap, rollback) + tests 1–5, 9, 10.
- **C004** pin support (`.harness\engine-pin` enforced by `next` + `claim`, reported by
  doctor `-EngineUpdate`) + tests 6, 8.
- **C005** multi-project demonstration (two independent sandbox projects on one engine,
  update applied once, both inherit; state+journals intact) + docs + README section.
Tests 7 (multiple projects same engine) and 10 (concurrent execution during update
availability) covered by C003/C005 (lock from H001 makes concurrent command safety verifiable).

### Mission test list (resolved 2026-12-14, C003 implementation)

The numbered tests referenced above, now defined (suite mapping in parentheses):

1. **Safe boundary:** `update -Apply` refuses while any registered (or anchor)
   project has unpaused Assigned/InProgress work; target untouched (T-23a).
2. **Paused exclusion:** paused tasks do not block the update (T-23b).
3. **Staging + swap:** files staged + hash-verified; atomic swap leaves target
   == source with `*.prev` backups of every replaced file (T-23c).
4. **Rollback:** injected mid-swap failure restores every already-swapped file
   from `.prev` and exits non-zero (T-23d).
5. **Untouched state:** project `.harness` state hashes unchanged (journal
   `engine-update` event appended); `opencode.json`/`agents/` outside the file set (T-23e).
6. **Pin honoured by `next`** — and by `claim` (dispatch gate): unmet minimum,
   exact-version mismatch, and malformed pins all refuse; satisfied/unpinned pass
   (T-24a/a2/b/c/d/e/f).
7. **Multiple projects, one engine** — demonstrated by
   `tools/demo-central-engine.ps1` (D0–D8, 9/9 both editions): two independent
   projects, update applied once, both inherit; state + journals hash-verified.
8. **Pin honoured by doctor** — `doctor -EngineUpdate` scans registered projects'
   pin files against the live engine version, warn-only (4-branch spot-check +
   real-path run; no suite assertion — doctor has no suite harness).
9. **Interrupted update:** stale staging from an aborted run is reclaimed
   deterministically on the next apply (T-23f).
10. **Concurrent-command safety:** `update` runs under the single-writer lock;
    a contended lock refuses the command (T-23g).

## Board / issue mapping (registered 2026-12-14)

| Design id | Board id | GitHub issue |
|---|---|---|
| C001 | T013 | #22 |
| C002 | T014 | #23 |
| C003 | T015 | #24 |
| C004 | T016 | #25 |
| C005 | T017 | #26 |

Chain: T013 → T014 → T015 → T016 → T017 (T017 also needs T015); all depend on H005 via T013.

## Validation against final engine state (2026-12-14, post-H001–H005)

Re-validated at milestone completion: design assumptions hold —
- Lock (H001) present: update's safe-boundary scan and C003's staging all run under the single-writer lock.
- `paused` flag (H001) present: safe-boundary "unpaused active tasks" rule is implementable as designed.
- Engine is 21 commands (H003 checkpoint, H005 event/stats); C003's `update` verb becomes #22 — no conflict; `stats` read-only pattern is the model for `update -Check`.
- State schema still v1 everywhere (6 projects); `version` field still unvalidated (audit F4) — exactly C001's target.
- One refinement recorded: C001 exposes the engine version via `help` + `stats` output (no new `version` verb — keeps the command surface minimal, consistent with the FR-09 minimalism decision).
Design stands as written; proceed to C001.

## C004 implementation record (2026-12-14, issue #25)

- **Pin file:** `.harness\engine-pin`, first line of content. Formats: `>=X.Y[.Z]`
  (minimum version) or exact `X.Y[.Z]` (comparison via `[version]` semantics).
  Exact pins refuse *newer* engines — the breaking-version protection the issue
  requires; adopt a new engine by adjusting the pin deliberately.
- **Enforcement:** `Get-EnginePinViolation` checked at the top of `next`
  (Get-NextTasks) and `claim` (Claim-Task) — the two dispatch gates. Unreadable,
  empty, or malformed pin = fail-safe refusal (delete the file to unpin).
- **Doctor:** `-EngineUpdate` extended with a warn-only pin scan over the central
  registry's projects vs the LIVE engine version (the engine that will dispatch).
  Missing registry = skip; unreadable registry = warn.
- **Out of scope (noted, not implemented):** `update` does not check pins of
  registered projects (a downgrade below a pin would only surface at next/claim);
  candidate for the #28 backlog.
- Suite: T-24 (7 assertions) → 138/138 both editions.

## C005 implementation record (2026-12-14, issue #26)

- **Demo:** `tools/demo-central-engine.ps1` — hermetic (temp dirs only; repo
  engine read-only), native engine invocations, dynamic file set (mirrors the
  engine's update file set). Checks D0–D8: update applied once; live engine at
  source version; target == source with `.prev` backups; both `tasks.json`
  byte-identical; one `engine-update` journal event per project with prior lines
  intact; source engine unchanged; central update journal written; updated
  engine serves both projects (`stats` exit 0 + reports source version).
- **Result:** 9/9 on PS 5.1 and pwsh 7 (evidence: `.harness/evidence/T017/`).
- Suite unchanged at 138/138 (demo is separate evidence, not a suite assertion —
  it exercises cross-process behaviour the hermetic suite deliberately avoids).
- README: new "Central engine" section + project-documents rows.

## 4. Constraints honoured
No parallel orchestration system (extends the existing single engine); no network
dependency (local file swap); no model/inference config change; bootstrap/lifecycle
reused (doctor stays the check surface; engine update deliberately narrower than
bootstrap -Force); cycle-3 untouched; no concurrent dispatch before H001 lock (done).

## 5. Definition of success (testable)
A change committed to the repo engine becomes available to every registered project
automatically at the next safe boundary, with: zero manual file copies, project
configuration/state untouched (hash-verified before/after), rollback demonstrated on
injected failure, and pin respected. Demonstrated across >= 2 independent projects (C005).