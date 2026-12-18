# oc-factory-restructure-investigation

Investigation + design for the next major **Factory** refactor.

**Goal:** Factory must work on **any device running OpenCode**, without requiring
any specific inference backend or model, and with **no mandatory dependencies**.

**Scope of this directory:** investigation and design only — **nothing was
implemented**. No files in `D:\oc-factory-whip` were modified.

**Evidence basis:** read-only audit of `D:\oc-factory-whip` at the state of the
investigation session (engine 2.2.3, docs dated through 2026-12-17). All paths,
versions, commands and coupling claims below are drawn from that source.

---

> **New here? Start with [`HANDOVER.md`](HANDOVER.md)** — provenance, read order,
> locked decisions, next steps and constraints for a successor session.

## Directory contents

| File | What it covers |
|---|---|
| [`HANDOVER.md`](HANDOVER.md) | **Entry point for a successor session**: provenance, read order, status, next steps, constraints |
|---|---|
| [`01-architecture-audit.md`](01-architecture-audit.md) | What Factory is today, component inventory, and the full coupling map (where inference identity is welded into orchestration) |
| [`02-component-boundaries.md`](02-component-boundaries.md) | Proposed module taxonomy: boundaries, dependencies, interfaces, manifests |
| [`03-inference-abstraction.md`](03-inference-abstraction.md) | Provider/model-agnostic profile system (the core abstraction) |
| [`04-inheritance-and-isolation.md`](04-inheritance-and-isolation.md) | Global OpenCode install → self-contained project install: inheritance, precedence, isolation |
| [`05-lifecycle-install-update-remove-recovery.md`](05-lifecycle-install-update-remove-recovery.md) | Modular install / upgrade / remove / recovery design |
| [`06-migration-plan.md`](06-migration-plan.md) | Phased migration, risks, acceptance criteria, open questions |
| [`07-findings-index.md`](07-findings-index.md) | Consolidated finding IDs (F-*) and decision points (Q-*) raised by the investigation |
| [`DECISIONS.md`](DECISIONS.md) | Owner decisions Q-1..Q-6 (Q-1..Q-5 2026-12-17; Q-6 2026-12-18, F-13) with context and consequences |
| [`A1-profile-schema.md`](A1-profile-schema.md) + [`profile.schema.json`](profile.schema.json) | Design deliverable: profile schema v1, render contract, example profiles, validation |
| [`A2-golden-config-baseline.md`](A2-golden-config-baseline.md) | Design deliverable: golden-config capture plan + live-vs-template drift (F-13) |
| [`A3-repo-layout-map.md`](A3-repo-layout-map.md) | Design deliverable: target 7-module source layout, old→new path map, manifest stubs |
| [`A4-coupling-checklist.md`](A4-coupling-checklist.md) | Design deliverable: file/line de-coupling work list and definition of done |

---

## One-paragraph summary

Factory today is a single monolith (`oc-factory-whip`) that conflates three
concerns that must be separated: (1) the **inference-agnostic orchestration
layer** (the `harness.ps1` task-board engine, agent roles, skills), (2) the
**machine-specific global OpenCode configuration** (currently Basalt-Ada-shaped:
`basalt/qwen4-local` pinned on every agent, `providers.basalt`,
`127.0.0.1:8080`, Basalt key-file paths), and (3) **inference-backend tooling**
(Basalt / llama-swap / deepseek). The engine is already portable and versioned;
the coupling lives in the config template, the agent frontmatter/prose, the
global instructions, and the lifecycle tooling defaults. The refactor decomposes
the monolith into independently installable modules, moves all model/provider
identity behind a provider-agnostic **profile**, and introduces a **project-level
self-contained install** with an explicit global → project inheritance model.
Migration proceeds in five non-breaking phases.

---

## Design at a glance

```
               ┌──────────────────────────── global install (~/.config/opencode) ───────────────────────────┐
               │  factory-core   factory-agents   factory-skills   factory-commands   factory-tools           │
               │        │                                                                            │            │
               │        └──────────────┬─────────────────────────────────────────────────────────────┘            │
               │                factory-config  (profile: providers + default model + agent overrides)            │
               │                factory-adapters (OPTIONAL, per-device): basalt / llama-swap / deepseek / openai   │
               └──────────────────────────────────────────────────────────────────────────────────────────────────┘
                                                          │
                                            inherited (project > global)
                                                          ▼
               ┌──────────────────── project install (<project>/.factory) ────────────────────┐
               │  pinned engine ref   project profile   project AGENTS.md   .harness/ state     │
               └──────────────────────────────────────────────────────────────────────────────┘
```

- **`factory-core` / `factory-agents` carry zero inference identity.**
- **All provider/model decisions live in `factory-config` (profiles) and `factory-adapters`.**
- **`factory-adapters` is never mandatory** — a device with no local backend installs
  with a remote/none profile and orchestration still works.
