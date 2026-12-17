# A3 — Target repo layout map & module manifests (design deliverable)

Concrete mapping of the current `D:\oc-factory-whip` tree into the **7-module
structure** (decision **Q-3**) and the per-module `manifest.json` stubs that the
installer consumes.

Design only — nothing in `D:\oc-factory-whip` was moved or edited.

---

## 1. Layout principles

1. **Source restructures into `modules/<name>/`; installed destinations stay
   where they are today** (`agents/`, `skills/`, `commands/`, `tools/`,
   `orchestration/harness/`). This keeps the live OpenCode layout and every
   existing tool/reference working — the module boundary is in the *source*, not
   in a disruptive live-path change.
2. **Manifest per module** (`modules/<name>/manifest.json`) declares identity,
   version, file set with `src` + `dest`, and dependencies.
3. **Non-module paths stay put**: project docs, `.github/`, immutable history
   (`orchestration/retired/`), gitignored state (`.harness/`, `orchestration/state/`),
   logs/backups.
4. **`factory-core` / `factory-agents` contain zero provider/model identity**
   (mechanically checked — file 02 §4).

---

## 2. Target source tree

```
oc-factory-whip/
├─ modules/
│  ├─ factory-core/
│  │  ├─ manifest.json
│  │  └─ engine/
│  │     ├─ harness.ps1
│  │     ├─ harness-tests.ps1
│  │     ├─ README.md                 # harness protocol (portable)
│  │     ├─ SKILLS.md
│  │     └─ templates/{PROJECT,DECISIONS,TEST_RESULTS,CHANGELOG,task-brief,
│  │                   context,decision-question}.md
│  ├─ factory-agents/
│  │  ├─ manifest.json
│  │  └─ agents/{orchestrator,implementer,verifier,documenter}.md   # de-pinned
│  ├─ factory-tools/
│  │  ├─ manifest.json
│  │  └─ tools/{bootstrap,doctor,backup,restore,merge-readiness,
│  │             grant-new-repo-access,global-pause,global-play,
│  │             perry-fallback,perry-fallback-tests,idle-work-measure,
│  │             idle-work-scheduler,demo-central-engine}.ps1
│  │     └─ repo-access-baseline.json
│  ├─ factory-config/
│  │  ├─ manifest.json
│  │  ├─ config/AGENTS.md             # portable parts split out
│  │  ├─ profiles/{legacy-basalt.json, none.json, examples/*.json}
│  │  ├─ schema/profile.schema.json
│  │  └─ template/opencode.json.base.json   # portable base (see A1 §3)
│  ├─ factory-skills/
│  │  ├─ manifest.json
│  │  └─ skills/human-auth/{SKILL.md, references/*}
│  ├─ factory-commands/
│  │  ├─ manifest.json
│  │  └─ commands/{pause.md, play.md}
│  └─ factory-adapters/               # OPTIONAL, opt-in per device
│     ├─ manifest.json
│     ├─ adapters/basalt/{...}        # basalt hold adapter + lifecycle glue
│     ├─ adapters/llama-swap/{...}    # config/local/llama-swap/*
│     ├─ adapters/deepseek-gate/{...}# tools/deepseek-gate/*
│     └─ adapters/reasoning-language/{...}
├─ docs/                              # project docs (DECISIONS, reports, workflow, …)
├─ orchestration/
│  ├─ README.md                       # history/retirement record (non-module)
│  ├─ retired/                        # immutable history (non-module)
│  └─ state/                          # gitignored operational state (non-module)
├─ .github/  .gitignore  *.md (root docs)
└─ install.ps1 (or bootstrap shim at root — see §6)
```

---

## 3. Old path → new module mapping

| Current path | Target module | Target (source) path | Installed dest (unchanged) |
|---|---|---|---|
| `orchestration/harness/harness.ps1` | `factory-core` | `modules/factory-core/engine/harness.ps1` | `orchestration/harness/harness.ps1` |
| `orchestration/harness/harness-tests.ps1` | `factory-core` | `…/engine/harness-tests.ps1` | `orchestration/harness/harness-tests.ps1` |
| `orchestration/harness/templates/*` | `factory-core` | `…/engine/templates/*` | `orchestration/harness/templates/*` |
| `orchestration/harness/README.md`, `SKILLS.md` | `factory-core` | `…/engine/README.md`, `SKILLS.md` | `orchestration/harness/README.md` (…) |
| `agents/*.md` | `factory-agents` | `modules/factory-agents/agents/*.md` | `agents/*.md` |
| `tools/*.ps1` (lifecycle/control) | `factory-tools` | `modules/factory-tools/tools/*` | `tools/*` |
| `tools/repo-access-baseline.json` | `factory-tools` | `…/tools/repo-access-baseline.json` | `tools/repo-access-baseline.json` |
| `config/opencode.json.template` + `config/AGENTS.md` | `factory-config` | `modules/factory-config/{config,template}` | rendered `opencode.json` + `AGENTS.md` |
| `skills/human-auth/*` | `factory-skills` | `modules/factory-skills/skills/human-auth/*` | `skills/human-auth/*` |
| `commands/*.md` | `factory-commands` | `modules/factory-commands/commands/*` | `commands/*` |
| `config/local/llama-swap/*` | `factory-adapters` | `modules/factory-adapters/adapters/llama-swap/*` | `factory/adapters/llama-swap/*` (opt-in) |
| `tools/deepseek-gate/*` | `factory-adapters` | `…/adapters/deepseek-gate/*` | `factory/adapters/deepseek-gate/*` |
| `tools/reasoning-language/*` | `factory-adapters` | `…/adapters/reasoning-language/*` | `factory/adapters/reasoning-language/*` |
| `tools/deepseek-usage-audit.py` | `factory-adapters` (deepseek) | `…/adapters/deepseek-gate/usage-audit.py` | `factory/adapters/deepseek-gate/*` |
| `docs/*`, `.github/*`, root `*.md` | (non-module) | unchanged | not deployed |
| `orchestration/retired/` | (non-module) | unchanged | not deployed |
| `orchestration/state/`, `.harness/`, `logs/`, `backups/` | (non-module) | unchanged, gitignored | n/a |

**Notes**
- `factory-tools` gets the tools whose hardcoded Basalt/model defaults are
  *neutralized* in phase 1–2 (they read the profile or call an adapter — see A4).
- The existing `config/opencode.json.template` is superseded by
  `factory-config/template/opencode.json.base.json` + profile rendering
  (A1). During the migration the old template path stays as a compatibility shim.
- `docs/` (decision log, reports, audit, workflow) is repository documentation,
  not a deployed module.

---

## 4. Module manifest stubs

Common shape (extends the file-02 manifest definition). `src` is relative to the
module root; `dest` is relative to the install scope root (global
`~/.config/opencode` or project `<project>/.factory`).

```jsonc
// modules/factory-core/manifest.json
{
  "name": "factory-core",
  "version": "2.2.3",                    // follows $script:EngineVersion
  "schema": 1,
  "kind": "core",
  "install": { "target": "either" },
  "requires": [],
  "files": [
    { "src": "engine/harness.ps1",       "dest": "orchestration/harness/harness.ps1",       "sha256": "<computed>" },
    { "src": "engine/harness-tests.ps1", "dest": "orchestration/harness/harness-tests.ps1", "sha256": "<computed>" },
    { "src": "engine/templates/…",        "dest": "orchestration/harness/templates/…",       "sha256": "<computed>" },
    { "src": "engine/README.md",          "dest": "orchestration/harness/README.md",         "sha256": "<computed>" }
  ]
}
```

```jsonc
// modules/factory-agents/manifest.json
{
  "name": "factory-agents",
  "version": "1.0.0",
  "schema": 1,
  "kind": "agents",
  "install": { "target": "either" },
  "requires": ["factory-core@>=2.0"],
  "files": [
    { "src": "agents/orchestrator.md", "dest": "agents/orchestrator.md", "sha256": "<computed>" },
    { "src": "agents/implementer.md",  "dest": "agents/implementer.md",  "sha256": "<computed>" },
    { "src": "agents/verifier.md",     "dest": "agents/verifier.md",     "sha256": "<computed>" },
    { "src": "agents/documenter.md",   "dest": "agents/documenter.md",   "sha256": "<computed>" }
  ]
}
```

```jsonc
// modules/factory-tools/manifest.json
{
  "name": "factory-tools",
  "version": "1.0.0",
  "schema": 1,
  "kind": "tools",
  "install": { "target": "either" },
  "requires": ["factory-core@>=2.2", "factory-config@>=1.0"],
  "files": [ /* tools/*.ps1, repo-access-baseline.json */ ]
}
```

```jsonc
// modules/factory-config/manifest.json
{
  "name": "factory-config",
  "version": "1.0.0",
  "schema": 1,
  "kind": "config",
  "install": { "target": "either" },
  "requires": [],
  "files": [
    { "src": "config/AGENTS.md",          "dest": "AGENTS.md",                             "sha256": "<computed>" },
    { "src": "schema/profile.schema.json","dest": "orchestration/factory/profile.schema.json","sha256": "<computed>" },
    { "src": "profiles/…",                "dest": "orchestration/factory/profiles/…",       "sha256": "<computed>" }
    // rendered opencode.json is produced by the renderer, not copied verbatim
  ]
}
```

```jsonc
// modules/factory-skills/manifest.json
{
  "name": "factory-skills", "version": "1.0.0", "schema": 1, "kind": "skills",
  "install": { "target": "either" }, "requires": [],
  "files": [ { "src": "skills/human-auth/…", "dest": "skills/human-auth/…", "sha256": "<computed>" } ]
}
```

```jsonc
// modules/factory-commands/manifest.json
{
  "name": "factory-commands", "version": "1.0.0", "schema": 1, "kind": "commands",
  "install": { "target": "either" }, "requires": ["factory-tools@>=1.0"],
  "files": [ { "src": "commands/pause.md", "dest": "commands/pause.md", "sha256": "<computed>" },
             { "src": "commands/play.md",  "dest": "commands/play.md",  "sha256": "<computed>" } ]
}
```

```jsonc
// modules/factory-adapters/manifest.json  — OPTIONAL, opt-in
{
  "name": "factory-adapters", "version": "0.1.0", "schema": 1, "kind": "adapter",
  "install": { "target": "global", "optional": true },
  "requires": ["factory-config@>=1.0"],
  "capabilities": ["basalt", "llama-swap", "deepseek-gate", "reasoning-language"],
  "files": [ /* adapters/<name>/* -> factory/adapters/<name>/* */ ]
}
```

Adapter granularity: one manifest per adapter capability (or one manifest with
per-capability `capabilities` groups) so a device can install only the adapters it
uses. Recommendation: **one manifest per adapter** (`factory-adapter-basalt`,
`factory-adapter-llama-swap`, …), aggregated in `modules/factory-adapters/` —
so uninstall is per capability. Keep the directory grouping for clarity.

---

## 5. Per-module dependency DAG (concrete)

```
factory-core
  ▲
  ├── factory-agents
  ├── factory-tools ──► factory-config
  │        ▲
  │        └── factory-commands
  ├── factory-config ──► factory-adapter-* (optional, one per capability)
  └── factory-skills
```

## 6. Bootstrapping / shim notes

- A fresh machine from a repo checkout needs an entry point before any module is
  installed. Keep a thin **root `install.ps1`** (or reuse `bootstrap.ps1` as the
  compatibility shim) that deploys `factory-core` + `factory-tools` first, then
  delegates to the module installer.
- During migration, old paths (`config/opencode.json.template`,
  `orchestration/harness/…`) remain functional via the shim until the phase-3
  switch is verified; a retirement checkpoint removes the shim in a later phase.
