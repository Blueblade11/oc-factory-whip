# Decisions — oc-factory-restructure-investigation

Owner decisions taken during the investigation. Append-only; supersede, never
delete. Recorded 2026-12-17 (owner, via the native question prompt) after the
investigation and design were presented.

---

## Q-1 · 2026-12-17 · Project install default mode — **linked, vendored opt-in**

**Question:** When a project gets its own Factory install (`<project>/.factory`),
what should the default self-containment mode be?

**Decision:** **Linked default, vendored opt-in.**

- A project joins the global engine by pin (`.factory/factory.json` records the
  required `factory-core` version) — single source, minimal drift.
- A project can be created **vendored** (engine copied into `.factory/engine/`,
  hash-recorded) when it must run on a machine with no global Factory install.

**Consequences:** `factory install -Project <path>` defaults to `-Mode linked`;
`-Mode vendored` is explicit. Linked projects require a global install present.
Vendored projects carry the update burden and drift detection via the recorded
hash + `doctor` checks.

---

## Q-2 · 2026-12-17 · Profile source of truth — **dedicated Factory profile JSON**

**Question:** Where should provider/model identity live as the source of truth?

**Decision:** A **dedicated Factory profile JSON** document (e.g.
`factory.profile.json`), merged into `opencode.json` by the renderer.

**Consequences:** Factory identity is cleanly separated from OpenCode's own
config; profiles are portable per device/project and easy to diff/layer
(project overrides global). The four legacy `{{PLACEHOLDER}}` values remain only
as a backward-compatible legacy profile shape for phase 1.

---

## Q-3 · 2026-12-17 · Module granularity — **7-module split**

**Question:** How finely should Factory source be split into independently
installable modules?

**Decision:** The **7-module split** as proposed in `02-component-boundaries.md`:
`factory-core`, `factory-agents`, `factory-tools`, `factory-config`,
`factory-skills`, `factory-commands`, `factory-adapters`.

**Consequences:** Each module has its own `manifest.json` and lifecycle;
`factory-core`/`factory-agents` carry zero inference identity (mechanically
checked); `factory-adapters` is opt-in and never mandatory.

---

## Q-4 · 2026-12-17 · Adapter scope — **global, project-overridable**

**Question:** Where should inference backend adapters be installed/configured?

**Decision:** **Global by default, project-overridable.**

**Consequences:** Adapters are a device-level concern; a project may override
which adapter/profile it uses. Matches the multi-device intent while allowing
per-project exceptions.

---

## Q-5 · 2026-12-17 · Engine update naming — **keep `harness.ps1 update` as an alias**

**Question:** When per-module `factory update` is introduced, what happens to the
existing `harness.ps1 update` verb?

**Decision:** Keep `harness.ps1 update` working, documented as an **alias** of
the `factory-core` updater.

**Consequences:** No breaking change for existing tooling/callers. Both names
route to the same implementation; no divergence between the two update paths.
