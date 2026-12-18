# 07 — Findings index (F-*) and decision points (Q-*)

Quick-reference index of the investigation's findings and the open decisions
raised for the owner. Each finding links to the file where it is elaborated.

---

## Findings (evidence-backed, read-only audit)

| ID | Finding | File |
|---|---|---|
| F-01 | Factory is a single monolith conflating orchestration, global config, and inference-backend tooling | 01 §1 |
| F-02 | `config/opencode.json.template` hardcodes `model: basalt/qwen4-local`, `providers.basalt`, and per-agent model pins | 01 §2.1 |
| F-03 | `config/AGENTS.md` carries Basalt-Ada hard rules, profile table, key-file path | 01 §2.2 |
| F-04 | `agents/*.md` frontmatter pins `model: basalt/qwen4-local` + Basalt prose | 01 §2.3 |
| F-05 | Lifecycle tooling hardcodes `127.0.0.1:8080`, Basalt key path, `basalt/qwen4-local`, `opencode-go/kimi-k3.1-pro` | 01 §2.4 |
| F-06 | `harness.ps1` engine is already inference-agnostic and versioned (2.2.3) — the portable anchor | 01 §3 |
| F-07 | Central-engine lifecycle (version, pin, registry, atomic rollback update, journal rebuild) already exists and can be generalized | 01 §3 |
| F-08 | No project-scoped Factory installation exists today (projects only get `.harness/`) | 01 §4 |
| F-09 | Modules have no independent install/update/uninstall; bootstrap deploys everything as one blob | 01 §1, 01 §4 |
| F-10 | `backup.ps1`/`restore.ps1` are already provider-agnostic | 01 §3 |
| F-11 | No mandatory third-party dependencies today beyond OpenCode + git + PowerShell | 01 §3 |
| F-12 | Minor doc inconsistency (engine assertion count 357 vs 371 in different docs) | 01 §5 |
| F-13 | **[RESOLVED - Q-6, 2026-12-18]** Live `~/.config/opencode/opencode.json` has drifted beyond the repo template: extra providers `llama-local` (model `qwen3.5-4b`) and `deepseek`, extra remote MCP `game-dictionary`. Resolution: keep template as portable minimum; capture redacted live superset as Phase 1 golden baseline; renderer must MERGE-preserve unknown keys (see `DECISIONS.md` Q-6). | A2, A4 §6, DECISIONS Q-6 |

## Decision points (for the owner) - **RESOLVED (Q-1..Q-5 2026-12-17; Q-6 2026-12-18)**

| ID | Decision | Resolved answer | File |
|---|---|---|---|
| Q-1 | Vendor engine by default vs linked-to-global | **linked default + opt-in vendored** | [`DECISIONS.md`](DECISIONS.md) |
| Q-2 | Profile source of truth form | **dedicated Factory profile JSON** | [`DECISIONS.md`](DECISIONS.md) |
| Q-3 | Module granularity | **7-module split** | [`DECISIONS.md`](DECISIONS.md) |
| Q-4 | Adapter scope (global vs project-overridable) | **global, project-overridable** | [`DECISIONS.md`](DECISIONS.md) |
| Q-5 | Absorb engine `update` into `factory update` vs keep alias | **keep `harness.ps1 update` as alias** | [`DECISIONS.md`](DECISIONS.md) |
| Q-6 | Reconcile template<->live drift (F-13) | **keep template as portable minimum; live superset = redacted golden baseline; renderer merge-preserves unknown keys** | [`DECISIONS.md`](DECISIONS.md) |

---

## TL;DR for the owner

The engine is already clean; the coupling is concentrated in three layers
(config template, agent definitions, tooling defaults). The refactor:

1. moves all model/provider identity into a **profile** (file 03),
2. splits the monolith into **7 independently installable modules** (file 02),
3. adds a **project-level self-contained install** with global → project
   inheritance (file 04),
4. generalizes the existing **engine-update** pattern to per-module lifecycle
   (file 05),
5. migrates in **5 non-breaking phases** with measurable acceptance criteria
   (file 06).

Nothing was implemented; `D:\oc-factory-whip` was not modified.
