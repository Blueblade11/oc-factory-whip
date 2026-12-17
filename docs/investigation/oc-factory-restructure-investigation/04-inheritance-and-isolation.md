# 04 — Global → project inheritance and isolation

Defines the two deployment targets required by the brief:

1. **Global OpenCode installation** — shared Factory configs, agents, scripts,
   capabilities applied at `~/.config/opencode/`.
2. **Target project directory** — a self-contained, project-specific Factory
   installation spawned from the global installation.

---

## 1. The two layers

### 1.1 Global layer (`~/.config/opencode/`)

- Holds the shared modules (`factory-core`, `factory-agents`, `factory-skills`,
  `factory-commands`, `factory-tools`, `factory-config`) and the **global
  profile** (the default inference identity for this device).
- Holds the global `AGENTS.md` (portable orchestration guidance) and the rendered
  `opencode.json`.
- Is the *source of truth* for shared, versioned content.
- Global install is a normal OpenCode install: no inference backend required.

### 1.2 Project layer (`<project>/.factory/`)

A **self-contained** Factory installation living inside the target project:

```
<project>/
  .factory/
    factory.json          # project manifest: pinned engine version, installed modules
    profile.json          # project profile (optional overrides of global)
    AGENTS.md             # project-local instructions (portable part + overrides)
    engine/               # (optional vendored copy for self-contained mode)
    bin/                  # module entrypoints resolved for this project
  .harness/               # project task board state (unchanged from today)
  … project source …
```

Two self-containment modes (explicit, documented, testable):

| Mode | Engine source | Works without global install? |
|---|---|---|
| **linked** (default) | pinned reference to the global engine (`.factory/factory.json` records the required `factory-core` version) | No — requires global |
| **vendored** | a copy of the `factory-core` engine inside `.factory/engine/` | **Yes** — fully self-contained |

`factory install -Project <path> --mode vendored` produces a project that can be
moved to a machine that never installed Factory globally.

---

## 2. Precedence (inheritance rule)

```
project  >  global  >  built-in defaults
```

- A project **overrides only what it declares**. Undeclared keys inherit the
  global profile / global config.
- **Global updates never clobber project state or project-local config.** This
  matches the existing engine-update invariant (engine updates never touch
  `.harness/` state or `opencode.json`).

Concretely for the profile:

```jsonc
// global profile.json
{ "providers": {"primary": {"baseURL":"…","apiKey":"{file:…}", "models":{…}}},
  "model": "primary/qwen4-local" }

// project profile.json (override only)
{ "model": "primary/other-model" }        // inherits providers from global
```

For config/AGENTS.md: project-local overrides apply to that project's sessions;
global remains the default for projects without a project layer.

---

## 3. Separation of concerns (what belongs where)

| Concern | Global | Project |
|---|---|---|
| `factory-core` engine | canonical (or pinned reference) | linked ref or vendored copy |
| agent role definitions | shared | inherits (override only if needed) |
| skills / commands | shared | inherits |
| inference profile | default for device | optional override |
| `AGENTS.md` | portable base instructions | project-specific additions |
| `.harness/` task board | — | **project-owned, never global** |
| project source files | — | **never touched by Factory ops** |
| registry entry | `projects.json` | points at this project's `.factory` |

---

## 4. Isolation guarantees (must be mechanically enforced)

1. **No global write from a project run.** A project-scoped engine/tool invocation
   writes only under `<project>/.factory/` and `<project>/.harness/`.
2. **No project write from a global update.** Global module update touches only
   the global module file set (and the engine's existing `update` file set is
   explicitly narrow; the refactor keeps it narrow per module).
3. **Project files preserved.** Every write path is hash-verified before/after;
   a differing existing file is never overwritten without `-Force` + a `.bak`.
4. **Existing OpenCode configuration preserved.** Global install merges a profile
   into `opencode.json`; it never replaces an existing user config wholesale
   without `-Force` (existing bootstrap behavior retained).
5. **State never moves through git.** `.harness/` and `.factory/` operational
   state stay gitignored (category C), backed up with `backup.ps1` only.

---

## 5. Spawning a project install from global

Lifecycle of `factory install -Project <path>`:

1. Resolve the global install's installed modules + versions (registry).
2. Write `<project>/.factory/factory.json` (manifest: pinned versions, mode).
3. In **linked** mode: record a pin (like `.harness/engine-pin`) to the global
   engine; nothing else is copied.
4. In **vendored** mode: copy `factory-core` (engine + templates) into
   `.factory/engine/` and hash-record it.
5. Optionally scaffold `.factory/profile.json` from the global profile (as a
   starting override) and a project `AGENTS.md`.
6. Optionally `harness.ps1 init -Project <path>` to create `.harness/`.
7. Register the project in `projects.json` (existing `init -Register` path).

`factory uninstall -Project <path>` reverses only the project layer; it never
touches project source files or `.harness/` unless explicitly asked (and then
with backup).

---

## 6. Multi-device

- Each device has its own global profile + installed adapters.
- A project's `.factory/profile.json` may pin a model expected on that device, or
  defer to the device's global profile (`"model": "@inherit"`).
- A vendored project carries everything it needs, so it runs identically on a
  fresh device independent of that device's global install.
