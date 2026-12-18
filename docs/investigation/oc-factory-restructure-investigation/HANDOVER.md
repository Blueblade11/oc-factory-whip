# HANDOVER — read this first

**Status:** investigation + design **complete**, nothing implemented.
**Directory:** `D:\oc-factory-restructure-investigation\` (outside `D:\oc-factory-whip`).
**Prepared for:** another OpenCode session/agent to pick up the work cleanly.

This file is the single entry point: provenance, read order, what's locked, what's
next, and the constraints a successor must respect.

---

## 1. Provenance (what was audited)

| Fact | Value |
|---|---|
| Repo investigated | `D:\oc-factory-whip` (GitHub `Blueblade11/oc-factory-whip`) |
| Branch / HEAD at audit | `main` @ `3abdf7e` (2026-12-17) |
| Engine version | 2.2.3 (`orchestration/harness/harness.ps1`) |
| Audit date | 2026-12-17 |
| Live OpenCode config inspected (read-only) | `%USERPROFILE%\.config\opencode\opencode.json` — 21,713 bytes, 389 lines, SHA-256 `5BCDFC5BC0D4602FA09D214F3D69C10B405FB1C406A0C607EE9195C219AFCF28` |
| Repo template inspected | `config/opencode.json.template` — 5,848 bytes, 195 lines, SHA-256 `DB2CA08236CB91B1CD6C4EE91E4BC11BEA47231DB27D4FA2BB84D55D1FC351F0` |
| Repo changes made | **None** (git status showed only pre-existing runtime log artifacts) |
| Plan-mode note | Initial analysis ran under Plan mode; user then authorized writing these files |

If the repo HEAD has moved since `3abdf7e`, re-verify the line numbers in
`A4-coupling-checklist.md` and hashes in `A2` before acting on them.

---

## 2. Read order for the successor

1. **`README.md`** — index + one-paragraph summary + design-at-a-glance.
2. **`DECISIONS.md`** — Q-1…Q-5 already resolved (locked decisions).
3. **`01-architecture-audit.md`** — what Factory is + coupling map + gap analysis.
4. **`02-component-boundaries.md`** — the 7-module design.
5. **`03-inference-abstraction.md`** — the profile abstraction.
6. **`04-inheritance-and-isolation.md`** — global→project inheritance/self-containment.
7. **`05-lifecycle-install-update-remove-recovery.md`** — per-module lifecycle.
8. **`06-migration-plan.md`** — phases, risks, acceptance criteria.
9. **`A1`–`A4`** — design deliverables produced after the Q-decisions:
   `A1-profile-schema.md` (+ `profile.schema.json`), `A2-golden-config-baseline.md`,
   `A3-repo-layout-map.md`, `A4-coupling-checklist.md`.
10. **`07-findings-index.md`** — F-01…F-13 + Q index.

---

## 3. Locked decisions (do not reopen without an owner prompt)

| ID | Decision |
|---|---|
| Q-1 | Project install defaults to **linked** (pinned ref to global engine); **vendored** is opt-in |
| Q-2 | Inference profile is a **dedicated Factory profile JSON** (schema v1; `profile.schema.json`) |
| Q-3 | **7-module split**: core, agents, tools, config, skills, commands, adapters |
| Q-4 | Adapters are **global, project-overridable** |
| Q-5 | Keep `harness.ps1 update` as an **alias** of `factory update` |
| Q-6 | F-13 drift: keep template as portable minimum; live superset = redacted golden baseline; renderer merge-preserves unknown keys (T072) |

---

## 4. What exists vs what does not

**Exists (all design/plan, in this directory):**
- Audit + coupling map (F-01…F-13), 7-module boundaries, profile abstraction,
  inheritance/isolation, lifecycle design, 5-phase migration plan, corrected
  decisions, and A1–A4 deliverables (schema, golden baseline plan, layout map,
  coupling checklist).

**Does NOT exist yet:**
- No GitHub issues and no harness board tasks have been created.
- No repo files moved/reorganized into `modules/`.
- No profile renderer, module installer, or project-install command implemented.
- No golden baseline fixture captured into the repo (plan only).
- Template/live drift (F-13) **resolved (Q-6, 2026-12-18, owner):** keep `config/opencode.json.template` as the portable minimum; capture the redacted live superset as the Phase 1 golden baseline; renderer must MERGE-preserve unknown keys. See `DECISIONS.md` Q-6 and `A2-golden-config-baseline.md` §4.
---

## 5. Immediate next steps (in order)

1. **[DONE 2026-12-18, Q-6] Owner reconciliation of F-13** (template vs live drift). Decision: keep
   the template as the portable minimum, capture the live superset as the
   redacted golden baseline, and require the renderer's merge-preservation rule.
   Recorded in `DECISIONS.md` Q-6; A2/07 updated. Phase-1 golden fixture can now be frozen per A2.
2. **Seed tracking**: per repo harness protocol, every new task needs a GitHub
   Issue **before** implementation (search for duplicates first; issue title
   carries the board task-ID prefix; cross-link issue ↔ board; commits reference
   `#N`; PRs `Closes #N`). Suggest one issue per phase 1–5 (and optionally for
   A1–A4 follow-ups), then create the matching harness board tasks.
3. **Phase 1 implementation** (only after issues exist): profile renderer behind
   `bootstrap.ps1`, keeping the legacy 4-placeholder path working, plus the
   golden render test per `A2-golden-config-baseline.md`.
4. Phases 2–5 per `06-migration-plan.md` and `A3-repo-layout-map.md`.

---

## 6. Constraints a successor must honour

- **Scope discipline:** the brief for this work was *investigate and design only*.
  Do not implement until the owner asks / switches agents and issues are created.
- **Preserve existing work:** never modify `D:\oc-factory-whip` casually; follow
  the repo's harness protocol (state in `.harness/`, issues for tracking).
- **Immutable history:** `orchestration/retired/` and `orchestration/state/` are
  never rewritten.
- **Do not re-decide Q-1…Q-5** without an owner prompt (use the native question
  tool for any genuine owner decision; record the answer).
- **Inference safety** (current machine, if any implementation touches it): never
  terminate/restart Basalt-Ada; model changes only via API; stay on the session
  model. These rules exist in the current repo's `config/AGENTS.md` and remain
  in force regardless of the refactor.
- **Portability rule for the refactor:** after phase 2, `factory-core` and
  `factory-agents` must contain zero provider/model identifiers; all identity
  lives in a profile (`A4 §9` definition of done).
- **This investigation directory is NOT version controlled** (it lives outside
  the repo). To hand off across machines, copy the directory; it is deliberately
  not linked into git.
- **Machine-specific values** (paths/key locations) are intentionally not copied
  into these docs; only placeholders/hashes appear.

---

## 7. Quick verification a successor can run

```powershell
# 1. confirm the investigation bundle is intact (15 files)
Get-ChildItem D:\oc-factory-restructure-investigation | Sort-Object Name

# 2. confirm the repo is as-audited (expect no source changes by this work)
git -C D:\oc-factory-whip rev-parse --short HEAD    # was 3abdf7e
git -C D:\oc-factory-whip status --short

# 3. re-read the locked decisions
Get-Content D:\oc-factory-restructure-investigation\DECISIONS.md -Raw
```

---

## 8. Handover checklist

- [x] Self-contained directory with index (`README.md`) and read order
- [x] Findings indexed (F-01…F-13) with file references
- [x] Decisions recorded (Q-1…Q-5) with context + consequences
- [x] Design deliverables A1–A4 present, internal links verified (all resolve)
- [x] Provenance (repo HEAD, hashes, date) recorded
- [x] Explicit next steps + constraints
- [ ] GitHub issues / harness board tasks created (deliberately not done yet)
- [x] Template/live drift reconciled (owner decision Q-6, 2026-12-18: template = portable minimum; live superset = redacted golden baseline; renderer merge-preserves unknown keys)
