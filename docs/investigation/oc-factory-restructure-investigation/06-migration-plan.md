# 06 — Migration plan, risks, acceptance criteria

Five non-breaking phases. Each phase keeps the previous paths/behavior working
until the next phase is verified, so the live install never breaks mid-refactor.

---

## Phase overview

| # | Phase | Outcome | Breaking? |
|---|---|---|---|
| 1 | **Config variables extraction** | profile/variables layer behind `bootstrap`, rendering byte-compatible with today | No |
| 2 | **De-pin agents** | strip `model:` + Basalt prose from `agents/*.md`; model resolved from profile | No (profile supplies the same model) |
| 3 | **Split source into modules** | repo layout becomes modules + manifests; bootstrap becomes a thin shim | No (shim preserves old behavior) |
| 4 | **Project install command** | `factory install -Project` produces self-contained `.factory/` (linked or vendored) | No (additive) |
| 5 | **Per-module lifecycle** | independent install/update/uninstall + per-module rollback | No (additive over engine update) |

---

## Phase detail

### Phase 1 — Config variables extraction
- Introduce the profile document (file 03) and make `bootstrap.ps1` render from
  it. Keep the legacy 4-placeholder template path working (legacy profile shape).
- Add a golden test: rendering the legacy profile yields the **exact** current
  `opencode.json` (byte-equivalent). This proves no regression before anything
  else changes.

### Phase 2 — De-pin agents
- Remove `model: basalt/qwen4-local` from all `agents/*.md`.
- Replace Basalt-specific prose in agent prompts with neutral wording.
- Config still pins the model (from profile) so runtime behavior is unchanged.
- Add static boundary check (file 02 §4): agents must not mention a model/provider.

### Phase 3 — Split source into modules
- Reorganize the source repo into the module layout with `manifest.json` per
  module.
- `bootstrap.ps1` becomes a compatibility shim over the new installer.
- `doctor.ps1` gains module-aware drift checks (extends existing `-CompareLive`).

### Phase 4 — Project install command
- Add `factory install -Project <path> [-Mode linked|vendored]`.
- Linked mode pins the global engine; vendored mode copies `factory-core`.
- Add `factory uninstall -Project` (project-layer only).
- Scaffold `.factory/{factory.json, profile.json, AGENTS.md}` + optional `.harness/`.

### Phase 5 — Per-module lifecycle
- Generalize the engine update into `factory update -Module <name>` (same
  staging/verify/atomic/rollback pattern), plus per-module uninstall.
- Extend registry with installed modules + versions.
- Keep the existing engine `update` behavior for `factory-core` (safe-boundary
  scan over registered projects).

---

## Risks and mitigations

| Risk | Impact | Mitigation |
|---|---|---|
| Relocation of agent model pins changes agent behavior | Agent/model mismatch, wrong model selected | Golden render diff in phase 1; profile supplies the exact same model; verifier-stage + smoke tests before/after |
| Self-contained project edition drifts from global | Projects run stale engine | Engine pin + `doctor` drift check (already exists); vendored hash recorded |
| Profile schema churn | Re-render churn on devices | Versioned profile (`schema: 1`) + `migrate` verb mirroring the engine schema guard |
| Generalizing `update` breaks the safe-boundary invariant | Updating while a project has active work | Keep `factory-core` update behind the existing safe-boundary scan; non-state modules may update freely |
| Module uninstall deletes user-modified files | Data loss | Hash-tracked manifests; refuse on mismatch; never delete user-authored files |
| Coupling reappears over time | Regression toward monolith | Static boundary checks in `doctor` (agents/core must mention no provider/model) |
| Backward-compat shim left too long | Two systems coexist | Shims explicitly marked, with a defined retirement checkpoint after phase 3 verification |

---

## Acceptance criteria (measurable)

1. **Backend-agnostic:** on a device with only OpenCode + git + PowerShell 5.1,
   install succeeds, engine self-tests pass, agents register with no hardcoded
   model in their definitions.
2. **Switch backend by profile only:** changing the profile to a second
   OpenAI-compatible endpoint changes runtime model with zero source edits
   (two-endpoint round-trip verified).
3. **Self-contained project:** a **vendored** project install operates on a
   machine with no global Factory install.
4. **Clear global/project split:** project config overrides global only where it
   declares; global update leaves project state/config byte-identical.
5. **Modular lifecycle:** each module installs / updates / uninstalls
   independently without touching other modules; existing OpenCode config and
   project files are preserved (hash-verified before/after).
6. **No mandatory dependencies:** only OpenCode + git + PowerShell; all adapters
   opt-in; `none` profile (no inference) installs and passes self-tests.
7. **Preservation:** every destructive overwrite requires `-Force` + backup;
   hash-verified diff report produced for every op.

---

## Open questions for the owner (decision points) — **RESOLVED 2026-12-17**

All five decisions were taken by the owner on 2026-12-17 (full context +
consequences in [`DECISIONS.md`](DECISIONS.md)). Decisions follow the
recommended options.

| ID | Question | Decision | Status |
|---|---|---|---|
| Q-1 | Project install default: linked vs vendored engine | **Linked default + vendored opt-in** | RESOLVED |
| Q-2 | Profile source of truth form | **Dedicated Factory profile JSON** | RESOLVED |
| Q-3 | Module granularity | **7-module split** | RESOLVED |
| Q-4 | Adapter scope | **Global, project-overridable** | RESOLVED |
| Q-5 | Engine `update` naming | **Keep `harness.ps1 update` as alias of `factory update`** | RESOLVED |
