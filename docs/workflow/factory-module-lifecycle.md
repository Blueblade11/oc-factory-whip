# Factory module lifecycle (T070 / phase 5)

Per-module install/update/uninstall for the 7 Factory modules, with a single
canonical implementation shared by `factory.ps1` and the harness `update` alias.

## Commands

All commands are run from the repo checkout (or a live install) with PowerShell
7+ (`pwsh`). Windows PowerShell 5.1 is no longer supported.

```powershell
# Update one module (global scope, default)
pwsh tools/factory.ps1 update -Scope global -Module factory-tools -From <repo|path>

# Update all modules (dependency-closed, manifest-ordered)
pwsh tools/factory.ps1 update -Scope global -Module all -From <repo|path>

# Read-only delta report (no writes)
pwsh tools/factory.ps1 update -Scope global -Module factory-core -From <repo|path> -Check

# Dry run (plan only, no writes)
pwsh tools/factory.ps1 update -Scope global -Module factory-skills -From <repo|path> -DryRun

# Uninstall a module (global scope)
pwsh tools/factory.ps1 uninstall -Module factory-skills -Scope global -GlobalRoot <dir>

# Harness alias (Q-5): forwards to factory update for factory-core
pwsh orchestration/harness/harness.ps1 update -Project <p> -Source <repo|harness dir> [-TargetDir <engine dir>] [-Registry <projects.json>] [-Check]
```

Common flags:

- `-Scope global|project` (default `global`).
- `-Module <name>|all` (default `all` for update; required for module uninstall).
- `-From <repo|path>` source repo/checkout (alias: `-Source`). Accepts a repo root or a modules root.
- `-GlobalRoot <dir>` target install root (default `%USERPROFILE%\.config\opencode`).
- `-ModulesRegistry <path>` override installed-modules registry path (hermetic tests).
- `-ProjectRegistry <path>` / `-Registry <path>` project registry for safe-boundary scan / project registration.
- `-DryRun` prints planned actions, writes nothing.
- `-Force -Reason <why>` required to override dependency or user-modified-file refusals on uninstall.

## Installed-modules registry

Default: `<GlobalRoot>/orchestration/state/modules.json` (sibling to `projects.json`).
`projects.json` is never modified by module-lifecycle operations.

Shape (per scope):

```json
{
  "version": 1,
  "scopes": {
    "global": {
      "root": "C:/.../.config/opencode",
      "modules": {
        "factory-core": {
          "version": "2.2.5",
          "source": "D:/oc-factory-whip",
          "installedAt": "2026-...",
          "manifestSha256": "<sha256 of manifest.json>",
          "files": { "orchestration/harness/harness.ps1": "<sha256>", "...": "..." }
        }
      }
    }
  }
}
```

- **Journal-first**: `modules.journal.jsonl` (sibling) is appended before the registry state write.
- **Atomic writes**: registry is written via temp + move.
- **Fail closed**: a corrupt/unreadable registry is refused (never silently reset). Fix or remove it, then re-run.
- **Preservation**: unrelated scope/module entries are preserved byte-for-value (only the touched module record changes).

## Update algorithm (per module)

1. Resolve requested module(s) + transitive `requires` closure from source manifests; order by dependency.
2. Verify source manifests/hashes (fail closed on invalid manifest or hash mismatch).
3. For `factory-core`: run the safe-boundary scan (see below). Non-state modules skip it.
4. `-Check`: report version delta / new-differs-identical per file and exit (no writes).
5. Stage each module file into a temp staging dir and SHA-256 verify the staged copy.
6. Atomic swap into the target with `*.prev` backups. On any failure, roll back every already-swapped file from `*.prev` and exit non-zero.
7. Journal the update, then record the installed module (version, source, installedAt, manifestSha256, installed file hashes) in the modules registry.

A module update writes **only** that module's manifest-tracked file set. It never touches
project state (`.harness/`), project source files, other modules' files, or `opencode.json`.

## Safe-boundary rule (factory-core)

`factory-core` updates refuse while **any** registered project board (from the
project registry, plus the anchor `-Project` when provided) has unpaused
`Assigned` or `InProgress` work. Paused tasks do not block. An unreadable board
or corrupt project registry also refuses (fail-safe). Non-state modules
(`factory-tools`, `factory-agents`, `factory-config`, `factory-skills`,
`factory-commands`, `factory-adapters`, `factory-themes`) may update at any boundary.

## Uninstall (global module)

- Removes only files recorded in the installed-modules registry for that module (manifest-tracked).
- Refuses if another installed module `requires` the target, unless `-Force -Reason <why>` is given.
- Refuses to remove a file whose current hash differs from the installed record (user-modified), unless `-Force -Reason <why>`.
- Never deletes untracked/user-authored files; prunes only empty directories left behind by removed tracked files.
- Removes the module's registry entry (journal-first). Idempotent: missing entry is a clean no-op (exit 0).
- Project-layer uninstall remains `factory.ps1 uninstall -Project <path>` (T069 rules).

## Rollback

- Per-file `*.prev` backups are kept beside swapped targets during an update.
- On any swap/staging failure the update rolls back already-swapped files from `*.prev` and exits non-zero.
- Interrupted updates are safe to re-run (staging is reclaimed; registry/state writes are journal-first + atomic).

## Alias (Q-5)

`harness.ps1 update` is a forwarding alias of `factory.ps1 update -Module factory-core -Scope global`.
Both paths share the same safe-boundary + staging/hash/atomic/rollback implementation and the same
arguments/exit semantics. Existing harness update tests remain the contract.
