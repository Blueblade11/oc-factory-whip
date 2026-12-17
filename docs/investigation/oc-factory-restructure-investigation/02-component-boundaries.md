# 02 — Component boundaries, dependencies, interfaces

Designed module taxonomy. The goal is to make the **orchestration layer
provably inference-agnostic** and give every component its own install /
update / uninstall lifecycle.

---

## 1. Module taxonomy

Seven modules. Two are mandatory on every device (`factory-core`,
`factory-tools`), the rest are default-but-optional, and `factory-adapters` is
purely opt-in.

| Module | Responsibility | Contains | Depends on | Inference identity? |
|---|---|---|---|---|
| **`factory-core`** | Deterministic orchestration engine | `harness.ps1`, `harness-tests.ps1`, `templates/`, protocol docs | none (PowerShell 5.1 + git only) | **None** — the version anchor |
| **`factory-agents`** | Agent role definitions | `agents/{orchestrator,implementer,verifier,documenter}.md` (model pins removed) | `factory-core` (protocol references) | **None** — model resolved from profile |
| **`factory-tools`** | Lifecycle / control-plane tooling | `bootstrap`, `doctor`, `backup`, `restore`, module installer/updater, `merge-readiness`, `grant-new-repo-access`, `global-pause/play`, `perry-fallback` | `factory-core` (state), profile | **Neutralized** — reads profile, never hardcodes Basalt/model |
| **`factory-config`** | Config rendering + profile system | config templates, the profile schema + renderer | none | **Owns all provider/model identity** (via profiles) |
| **`factory-skills`** | Reusable skills | `skills/human-auth/`, worktree-isolation skill guidance | none; state dir relocatable | None |
| **`factory-commands`** | Slash commands | `commands/pause.md`, `play.md` | `factory-tools` | None |
| **`factory-adapters`** | Backend shims (OPTIONAL, per device) | `basalt`, `llama-swap`, `deepseek-gate`, `opencode-go`, generic `openai-compatible` | `factory-config` (profile) | **Yes — by definition**; never mandatory |

### Boundary rules

1. **`factory-core` and `factory-agents` must carry zero inference identity.**
   Neither file may mention a provider or model name. Enforced by a static check
   (see §4).
2. **All model/provider decisions live in `factory-config` (profiles)** and are
   realized by `factory-adapters`. Switching backend is a profile edit, never a
   source edit.
3. **`factory-adapters` is never a hard dependency** of any other module. A
   device with no local backend installs with a remote/none profile.
4. **Modules communicate through files + the engine CLI**, never through a
   shared mutable global. State stays in `.harness/` (project) or
   `orchestration/state/` (engine operational home).

---

## 2. Module manifest (interface)

Every module ships a `manifest.json` (or `.jsonc`) declaring its identity and
file set; the installer consumes it.

```jsonc
{
  "name": "factory-core",
  "version": "2.2.3",                 // module's own semver
  "schema": 1,                        // manifest schema version
  "kind": "core",                     // core | agents | tools | config | skills | commands | adapter
  "files": [
    { "path": "orchestration/harness/harness.ps1",  "sha256": "…" },
    { "path": "orchestration/harness/harness-tests.ps1", "sha256": "…" },
    { "path": "orchestration/harness/templates/…",    "sha256": "…" }
  ],
  "requires": [],                     // module name@range list
  "optionalDeps": [],
  "install": { "target": "global|project|either" }
}
```

- `files[]` + `sha256` give integrity, matching the existing engine `update`
  staging/verify/swap pattern.
- `requires` expresses the (small) dependency DAG:
  `core` ← `agents`, `tools` ← `commands`, `config` ← `adapters`.
- The existing engine registry (`orchestration/state/projects.json`) is
  **reused and extended** with an installed-modules registry (see file 05).

---

## 3. Dependency graph

```
factory-core                                    (no deps — pure PowerShell/git)
   ▲
   ├── factory-agents        (protocol references)
   ├── factory-tools         (state ops) ──► factory-config (profile)
   │       ▲
   │       └── factory-commands
   ├── factory-config        (profiles; owns provider/model identity)
   │       ▲
   │       └── factory-adapters   (OPTIONAL: basalt / llama-swap / deepseek / openai-compatible)
   └── factory-skills        (no code deps; state dir relocatable)
```

`factory-adapters` is a leaf and is optional. Removing it never breaks
orchestration; the profile simply names a remote/none provider.

---

## 4. Boundaries are mechanically enforced

To avoid regressing into coupling, add static checks (mirroring the repo's
existing `doctor.ps1` claim-consistency style):

- `factory-core` / `factory-agents` files must contain **no** provider/model
  identifiers (`basalt`, `qwen4-local`, `kimi-k3`, `127.0.0.1:8080`, model pins
  in frontmatter). Fail on drift.
- `factory-agents` frontmatter must not carry a `model:` key.
- `factory-config` profiles validate against a JSON schema (provider-agnostic).

---

## 5. Gravity of the existing components (what moves where)

| Existing path | Target module |
|---|---|
| `orchestration/harness/*` | `factory-core` |
| `agents/*.md` | `factory-agents` (strip `model:` + Basalt prose) |
| `skills/*` | `factory-skills` |
| `commands/*` | `factory-commands` |
| `config/opencode.json.template`, `config/AGENTS.md` (portable parts) | `factory-config` |
| `tools/*` (lifecycle/control-plane) | `factory-tools` (neutralize defaults) |
| `config/local/llama-swap/`, `tools/deepseek-gate/`, `tools/reasoning-language/` | `factory-adapters` (optional) |
| `docs/` (decision log, reports, workflow) | docs — stay with the source repo, not deployed as a module (except protocol docs inside `factory-core`) |
| `orchestration/retired/`, `orchestration/state/` | immutable history — untouched, not a module |
