# Agent Skills System — Harness Documentation

Canonical reference for the skills system in this environment.
Written 2026-12-14 from verified evidence (project `skills-to-pay-the-bills`,
tasks T001–T010; evidence in `D:\skills-to-pay-the-bills\.harness\evidence\`).
Companion files: `README.md` (harness protocol), `COMMUNITY_SKILLS.md`
(third-party inspection procedure, project copy at `.harness\COMMUNITY_SKILLS.md`).

## 1. Locations

| Scope | Path | Notes |
|---|---|---|
| Global | `%USERPROFILE%\.config\opencode\skills` | Auto-discovered by OpenCode v2.5.1. All 7 project skills live here. |
| Project-specific | `<project>\.opencode\skills` | Searched cwd → root at every level; a same-ID project skill overrides the global one. None exist yet in this environment. |
| Compat | `.claude/skills`, `.agents/skills` | Also discovered for compatibility; unused here. |

## 2. Discovery & invocation

- Each skill advertises **id + name + description only** at session start
  (progressive disclosure). The body is never auto-loaded.
- An agent loads a skill via the `skill` tool with the exact id, or the user
  references it with `@skill-id` in a prompt. The tool returns the body, the
  skill's base directory, and up to 10 supporting file paths; reference files
  under `references/` are read on demand.
- Precedence (lowest → highest): built-in < `.claude` < `.agents` < global
  config dir (`~/.config/opencode/skills`) < project `.opencode/skills` <
  explicit `skills` config entries.

## 3. The skill set (all global; kebab-case ids)

| ID | Purpose | Key references |
|---|---|---|
| `task-decomposition` | Break objectives into independent, verifiable harness tasks | — |
| `codebase-investigation` | Verified understanding of existing code before proposing changes | — |
| `implementation-workflow` | Brief-driven minimal implementation + standardized handoff | `references/handoff-format.md` (canonical handoff checklist) |
| `systematic-debugging` | Evidence-driven root-cause investigation (reproduce → hypothesis → fix → regress) | `references/root-cause-tracing.md` |
| `verify-work` | Stages 1–6 evidence-based completion judgment + independent review; merges code-review and test-and-verify | `references/review-checklist.md` |
| `git-workflow` | Safe version control; defers mechanics to the worktrees plugin | — |
| `documentation-maintenance` | Evidence-only documentation; reader-testing | — |
| `human-auth` | Reusable human authorization gate (single-use, target-bound, fail-closed) | `references/workflow.md`, `references/security.md`, `references/github-merge-example.md` |
| `xqc-swarm` | Translate xQc coding shorthand into Oscar-side actions on the existing factory (swarm, cook, Astra'd) | — |

Attribution: `ATTRIBUTION.md` beside the skills root records sources/licenses
(mattpocock MIT, obra/superpowers MIT, anthropics Apache-2.0 per README).

## 4. Agent map

Access is uniform — **all skills are advertised to all agents** with the
`skill` tool; the map below is guidance on *when to load*, not permission
gating. Full table: `D:\skills-to-pay-the-bills\.harness\DESIGN.md` §6.

- **Oscar / orchestrator:** all skills (decomposition, investigation,
  verify-work, git, docs; others as needed).
- **Perry / plan, implementer, verifier, documenter:** per DESIGN.md §6
  (e.g. verifier → `verify-work` canonical; documenter →
  `documentation-maintenance` canonical; implementer never self-verdicts).
- **Limitation (observed T009):** built-in `explore` subagent sessions have
  no `skill` tool — they can only use skills by reading SKILL.md from disk,
  if instructed to.

## 5. Creating / updating skills

1. Directory `<id>/SKILL.md` (+ `references/` for on-demand detail).
2. Frontmatter: `name` + `description`. The description **is the trigger** —
   a skill without a description is never advertised.
3. Body sections: objectives / when-to-use / workflow / constraints /
   completion criteria (bodies target 60–150 lines).
4. Adapted content gets a `> Adapted from …` footer **and** an
   `ATTRIBUTION.md` entry.
5. Keep ids stable — renaming a skill is effectively a new id (breaks
   references and any per-ID permission rules).
6. After any change, run the validator (§6) and re-check live discovery.

## 6. Validator

```powershell
pwsh "$env:USERPROFILE\.config\opencode\skills\tools\validate-skills.ps1" [-SkillsRoot <dir>]
```

Checks: frontmatter presence, name/description, kebab-case ids, duplicate ids,
body > 500 lines, broken `references/…` links.
Exit codes: **0** pass · **1** errors · **2** missing skills root.

Known residuals (accepted, T006):

- **R1:** space-tolerant reference regex can false-positive on prose —
  fails safe (reports an error rather than silently missing one).
- **R2:** `Resolve-Path` used without `-LiteralPath` — cosmetic only.
- Cannot see built-in/plugin skill ids (out of scope by design).
- `ATTRIBUTION.md` intentionally produces a "no frontmatter" warning —
  it is registered-but-unadvertised (not a skill).

## 7. Evaluating skills

Three-part methodology (evidence: `.harness\evidence\T008` + `T009` of
project `skills-to-pay-the-bills`):

1. **Validator run** — deterministic metadata checks green.
2. **Live discovery check** — skills appear in a session's skill list.
3. **Load test** — `skill` tool returns body + supporting paths.

T009 additionally ran workflow evaluations (runs A/B/C) on a real project
(`D:\Compound-Interest-Calculator`): with-skill vs no-skill comparison;
skill effect measured as harness-conformance.

## 8. Third-party skills — safe inspection procedure

From T002 (`COMMUNITY_SKILLS.md`). Before adopting any external skill:

1. Fetch and **read the actual SKILL.md + scripts** before adoption.
2. Check the license — repo-level may be null/unverifiable; confirm
   per-skill terms.
3. **Reject** remote-fetching bodies (mutable content = injection /
   supply-chain risk), telemetry, cloud-vendor dependencies, bash-only
   load-bearing content (this setup is Windows), and `disable-model-invocation`
   copies (re-express via OpenCode metadata instead).
4. Never trust install counts (clone-spam on skills.sh); use skills.sh
   `/audits` for vetting.
5. **Ordering rule (T005 residual):** before any external skill is used, add
   per-ID `ask`/`deny` rules under `permissions` in `opencode.json` —
   never a blanket `skill` allow.

## 9. Environment notes

- Per D-006 (2026-12-14, corrected by audit D10): `D:\oc-factory-whip`
  (GitHub `oc-factory-whip`) is the **canonical source** repo; the live
  `~\.config\opencode\orchestration\harness` is the **deployed copy** of it.
  Updates flow repo -> live via `tools/bootstrap.ps1`; the repo copy is never
  a parallel distribution.
- Config: no `skills` key needed (default discovery covers the global dir);
  the 39 permission ask-gates are unchanged.