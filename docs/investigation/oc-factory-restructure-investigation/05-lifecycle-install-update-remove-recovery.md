# 05 — Modular install / upgrade / remove / recovery

How each module is installed, updated, removed and recovered independently,
while preserving existing OpenCode configuration and project files.

---

## 1. Reuse the proven engine-update pattern

The repo already has a hardened atomic update (`harness.ps1 update`,
design C001–C005):

- safe-boundary scan (refuse while any registered board has unpaused active work),
- staging dir + SHA-256 verify,
- atomic swap with `*.prev` backups,
- automatic rollback on failure,
- journal-first, single-writer lock, idempotent.

The refactor **generalizes this per-module** rather than inventing a new
mechanism. The existing engine `update` remains the `factory-core` updater.

---

## 2. Installed-modules registry

Extend `orchestration/state/projects.json` (or add a sibling
`orchestration/state/modules.json`) to record, per install scope (global /
project):

```jsonc
{
  "scope": "global",
  "modules": {
    "factory-core":   { "version": "2.2.3", "source": "repo", "installedAt": "…", "manifestSha": "…" },
    "factory-agents": { "version": "1.0.0", "source": "repo", "manifestSha": "…" },
    "factory-config": { "version": "1.0.0", "manifestSha": "…" }
  }
}
```

- The manifest (`manifest.json`, file 02) is the per-module authority;
  the registry records what is actually installed where.
- Journal-first like everything else (the existing `register` event pattern).

---

## 3. Install

```
factory install  [-Scope global|project] [-Module <name>|all] [-Project <path>] [-DryRun]
```

1. Resolve module(s) + dependency closure from `requires` (file 02 DAG).
2. Validate preconditions (OpenCode present for global; project dir exists for
   project scope). Inference reachability is **warning-only**.
3. Stage files → verify each `sha256` against the manifest.
4. Write only the module's file set; never touch other modules' files.
5. Refuse to overwrite any differing existing file without `-Force`; with
   `-Force` keep a `.bak` of the first-seen original (matches current bootstrap).
6. Update the registry + append a journal event.

## 4. Upgrade (update)

```
factory update [-Scope …] [-Module <name>|all] [-From <repo/package>] [-Check]
```

- `-Check` reports version delta (read-only).
- Apply: same staging → verify → atomic swap → `*.prev` rollback as the engine
  updater, scoped to the module's file set.
- `factory-core` updates keep the existing safe-boundary scan over registered
  project boards; `factory-agents`/`factory-config`/etc. are non-state and can
  update at any boundary.
- **Never widened:** per-module update still only replaces that module's files
  (never project state, never other modules).

## 5. Remove (uninstall)

```
factory uninstall [-Scope …] [-Module <name>] [-Project <path>] [-DryRun]
```

- Remove only that module's file set + registry entry.
- Refuse if another installed module `requires` it (unless `-Force` with reason).
- Never delete user-authored files; only files recorded as installed by that
  module (manifest-tracked), preserving anything the user modified (hash
  mismatch → refuse, don't delete).
- Project-scope uninstall leaves project source and `.harness/` intact.

## 6. Recovery

| Failure | Recovery |
|---|---|
| Interrupted update | `*.prev` backups + re-run; staging dir reclaimed deterministically (existing T-23f behavior) |
| Module file corrupt | re-install from manifest (hash re-verified) |
| Registry corrupt | refuse and report (fail-closed, like the existing corrupted-registry refusal) |
| Task board state corrupt | existing journal-derived rebuild (`harness.ps1` IMP-005) — unchanged |
| Bad profile | schema validation fails closed with a clear message; revert to last good profile |
| Full rollback | `tools/restore.ps1` from a `backup.ps1` archive (category C); plus module-level `*.prev` |

---

## 7. Preservation guarantees (applied to every module op)

- **Existing OpenCode config preserved:** install merges a rendered profile into
  `opencode.json`; `-Force` is required to overwrite a differing file and keeps a
  backup.
- **Existing project files preserved:** every project-scope op is confined to
  `.factory/` (and optionally `.harness/` on explicit request); hash-verified
  before/after.
- **Journal-first + atomic writes** for all state/registry changes.
- **No destructive operation without explicit authorisation** (existing repo
  safety rule carried forward).
