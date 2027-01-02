# Factory project install (`factory install` / `factory uninstall`)

Phase 4 of the Factory restructure (T069, issue #156): a target project can carry
its own Factory layer at `<project>/.factory/`, spawned from a global Factory
install. Design reference (read-only):
`docs/investigation/oc-factory-restructure-investigation/04-inheritance-and-isolation.md`,
`05-lifecycle-install-update-remove-recovery.md`, decisions Q-1 (linked default,
vendored opt-in) and Q-4 (adapters global, project-overridable).

Command: `factory.ps1` (`tools/factory.ps1` is the compatibility shim), source
`modules/factory-tools/tools/factory.ps1`.

## Prerequisites

Machine prerequisites follow `INSTALLATION.md` §1.1 (canonical list, same status
as `DEPENDENCIES.md`): OpenCode, git, PowerShell 7, Docker Desktop + WSL2
backend required; `gh`, Node.js, Python/uvx/godot-ai optional as needed. A global
Factory install must exist before `factory install` runs.

## Project layer layout

```
<project>/
  .factory/
    factory.json     project manifest (schema 1)
    profile.json     project profile override scaffold
    AGENTS.md        project-local portable instructions
    engine/          vendored engine copy (only with -Mode vendored)
  .harness/          project task board state (unchanged, project-owned)
  ... project source (never touched) ...
```

`factory.json` records:

- `schema` (1), `project` (`name`, `path`), `mode` (`linked`|`vendored`),
  `createdAt`;
- `engine`: `module` (`factory-core`), `source` (`module`|`live`), `version`,
  `manifestSha256` (module checkout only), `harnessSha256`, `vendored`; for
  linked installs also `globalRoot`, `installedGlobal` and
  `installedGlobalVersion` (the installed-global marker);
- `modules`: the module snapshot (name + version) the project was installed
  against;
- `files`: every project-layer file the install wrote, with its LF-normalized
  SHA-256 - uninstall verifies these before deleting anything.

`profile.json` is an override scaffold:

```json
{ "model": "@inherit", "providers": {}, "schema": 1 }
```

`@inherit` is the project-layer sentinel meaning "keep the global value"
(design 04 §6); `null` removes a key; objects merge recursively; everything else
replaces. `apiKey` values must stay `{file:...}` / `{env:...}` references -
never inline secrets.

## Modes

| Mode | Engine | Works without a global install? |
| --- | --- | --- |
| `linked` (default, Q-1) | pin: `factory-core` version + manifest sha recorded; nothing copied | No - the global engine provides the runtime |
| `vendored` | full `factory-core` file set copied to `.factory/engine/` at the manifest `dest` layout, each file hash-verified | **Yes** - fully self-contained |

A vendored engine runs standalone, e.g.
`pwsh <project>/.factory/engine/orchestration/harness/harness.ps1 init -Project <dir>`.
Use `-Mode vendored` only when the project must run on a machine that never
installed Factory globally: the project then carries the update burden and
drift detection relies on the recorded hashes.

## Commands

```powershell
# linked (default)
factory.ps1 install -Project D:\work\app

# self-contained
factory.ps1 install -Project D:\work\app -Mode vendored

# reinstall / repair (backs up differing files as <file>.bak first)
factory.ps1 install -Project D:\work\app -Force

# plan only
factory.ps1 install -Project D:\work\app -DryRun

# remove the project layer (hash-verified; -Force removes locally modified files)
factory.ps1 uninstall -Project D:\work\app
```

Parameters: `-Project <path>` (must exist), `-Mode linked|vendored`,
`-DryRun`, `-Force`, `-Registry <projects.json>`, `-GlobalRoot <dir>`,
`-SourceRoot <dir>`, `-NoRegister`. `update` is reserved for phase 5 (the engine
file set is still updated with `harness.ps1 update`).

Exit codes: `0` ok, `1` failure/refused, `2` usage/IO error.

## Registry

A successful install registers the project in the central registry
`<global root>/orchestration/state/projects.json` - the same file/format as
`harness.ps1 init -Register`:

```json
{ "version": 1, "projects": [ { "path": "D:\\work\\app", "registeredAt": "2026-12-18T12:00:00.0000000Z" } ] }
```

- Idempotent: an already-registered project is left untouched.
- Existing entries are always preserved (uninstall removes only this project's
  entry).
- A corrupt registry is refused fail-closed before anything is written.
- `-NoRegister` skips the registry entirely (useful for scratch layers).

## Precedence and isolation guarantees

- **Precedence** is `project > global > built-in defaults`: a project overrides
  only the keys it declares; everything else inherits from the global layer.
  `Merge-ProjectProfile` (in `factory.ps1`) is the reference implementation.
- **Global updates never rewrite a project layer**: an install only writes
  `<project>/.factory/` and the registry, and regenerates project files from the
  module source - never from the global profile.
- Existing project files, `opencode.json`, `.harness/` and the global config are
  never written. Every write target is validated to stay under `.factory/`.
- Uninstall verifies recorded hashes: a locally modified file is refused
  (exit 1) unless `-Force`; unrecorded files are left behind and reported.
- `.factory/` is operational state; keep it out of git (the project `.gitignore`
  is the project's own decision - Factory never edits it).

## Limitations

- `update` / per-module lifecycle is phase 5; `harness.ps1 update` remains the
  `factory-core` updater (DECISIONS Q-5).
- `profile.json` is a scaffold + precedence reference: the phase-1 renderer
  consumes the global profile; the `@inherit` sentinel is resolved by the
  project-layer composition, not by `profile-render.ps1` alone.
- Switching modes with `-Force` keeps the previous layer's files recorded (not
  deleted) so uninstall can still remove them; run `uninstall` first for a
  clean switch.
- `-Force` uninstall deletes modified files without a backup; review the
  refusal list first.
- Moving a project directory does not update the registry (the entry keeps the
  old path); uninstall uses the current path, so re-register after a move.
