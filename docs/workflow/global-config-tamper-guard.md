# Global config tamper guard (T1397 / #1410)

Deterministic, zero-token, fail-closed guard for the real user-profile global OpenCode config.

## Scope

- `~/.config/opencode/**` is **off-limits** to scripts, tests, and subagent fixtures.
- Any test that exercises a "fallback to user profile" path must sandbox `USERPROFILE` and `HOME` to a per-run temp dir and restore in `finally` (or use a temp-home variable for path construction).
- The anti-cheat lint rule `R6-real-global-config` (`tools/anti-cheat-lint.ps1`) fails closed on added script lines that reference the real user-profile global config path.

## Tools

- `tools/anti-cheat-lint.ps1` — R6 blocks real-profile global config path references in script files.
- `tools/global-config-tamper-guard.ps1` — compares live global config files against a known-good snapshot manifest (sha256 + size).
  - `-Mode check` (default): on mismatch **FAILS LOUDLY**, restores from snapshot, writes journal. Exit 1 on tamper, 2 on restore error.
  - `-Mode refresh`: explicit-only refresh of snapshot + manifest from current live files.
  - Overridable `-ConfigRoot/-SnapshotRoot/-ManifestPath/-JournalPath` for hermetic tests; tests must never use the real profile.
- `tools/check.ps1` — sandboxes `USERPROFILE` + `HOME` to a per-run temp dir for suite child processes (restored after run, sandbox dir removed).

## Deterministic gate wiring (live)

- `tools/check.ps1` preflight runs `global-config-tamper-guard.ps1 -Mode check` (deterministic gate set).
- CI/fresh-env safe: when the host snapshot manifest is absent, check.ps1 prints a clear SKIP note and continues (the guard CLI itself remains fail-closed on a missing manifest; only the wiring skips when absent).
- When the manifest exists, tamper/mismatch fails the gate loudly and the guard restores from snapshot + journals (fail closed).
- The guard is host-local (manifest/snapshot live under `orchestration/state/global-config-snapshot/`, gitignored). Refresh is explicit: `pwsh tools/global-config-tamper-guard.ps1 -Mode refresh`.
- Host snapshot refreshed 2027-01-02 (13 files, incl. `AGENTS.md` 8624B sha256 `9dcbd5e5...`).

## Evidence / incident

- Incident: 2027-01-02, `post-compaction-state-reload-tests.ps1` (T010/#1103, peer worktree) wrote the real global `AGENTS.md` (8230B -> 57B) twice. See D-258/D-259 in `docs/DECISIONS.md`.
