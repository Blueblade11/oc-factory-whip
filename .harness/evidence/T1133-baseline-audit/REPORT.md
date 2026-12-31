# T1133 (#1140) — decision-citation baseline freshness audit

- **Task:** T1133 (#1140) — audit `tools/decision-citation-baseline.json` against
  production decision IDs and all tracked D-NNN citations.
- **Base:** `origin/main` @ `88ae7585` (isolated worktree `implementer-wmi736`).
- **Date:** 2026-12-31.
- **Outcome:** one minor freshness gap found and fixed (`D-248` missing from
  `known_ids`); no stale/phantom known IDs found; no over-broad exemptions.

## 1. Checks executed

| Check | Command | Result |
|---|---|---|
| Citation guard | `tools/decision-citation-guard.ps1` | **OK** — 656 file(s) scanned initially (657 incl. this note after fix), 0 unresolved citation(s), exit 0 |
| Guard self-tests | `tools/decision-citation-guard-tests.ps1` | **21 passed, 0 failed**, exit 0 |
| Root module drift | `tools/root-module-drift-guard.ps1` | **OK** — 0 errors, exit 0 |

Re-run after the baseline edit: guard OK (0 unresolved), 21/0 tests, drift guard OK.

## 2. Baseline inventory (after fix)

- `known_ids`: 139 entries, sorted, unique, all 3-digit (`001`–`255`); no overlap
  with `absent_ids`; no malformed entries.
- Coverage: `001`–`086` + `203`–`247` + `248`–`255`; gap `087`–`202` (no tracked
  citation, no tracked definition).
- `docs/DECISIONS.md` (tracked, canonical) defines 18 IDs:
  `001`–`013`, `208`, `210`, `244`, `247`, `248`.
- `121` of `139` baseline IDs are production-only (not defined in tracked
  `docs/DECISIONS.md`). `.harness/DECISIONS.md` is gitignored and absent in an
  isolated worktree, so those entries could not be re-verified directly here;
  cross-checked against tracked evidence: `docs/investigation/decision-policy-enforcement-map.md`
  (T1097) records the live log containing D-229..D-249 (rows for 229–247 and 249;
  D-248 absent there), consistent with the baseline range.

## 3. Tracked citations

- 57 distinct D-NNN IDs appear across tracked files (excluding test fixtures, `logs/`).
- Breakdown: 17 are defined citations resolved via `docs/DECISIONS.md`; 38 are
  defined only in the baseline (`known_ids`, production-only); 1 (`D-248`) appears
  only as its own definition heading in `docs/DECISIONS.md`; 1 (`D-453`) is the
  absent-id exemption (below).
- 0 unresolved citations anywhere tracked.
- `D-453` is the only absent ID: 2 citation lines in the historical investigation
  `docs/investigation/20261224-dispatch-gate-language-refactor.md` (`:61`, `:133`);
  the same document line 133 names issue `#453`, and no D-453 definition exists in
  any canonical log. The exemption is ID-scoped and resolution order checks known
  IDs before absence exemptions (guard T2/T7), so a future real D-453 would resolve
  as known, not remain masked. **Not over-broad.**

## 4. Finding and change

- **Finding:** `D-248` (board-lease conflict, added to `docs/DECISIONS.md` in
  `b2d413e`, a source named in the baseline note) was absent from `known_ids`
  (list jumped `247` → `249`). It still resolved via tracked `docs/DECISIONS.md`,
  so the guard passed, but the baseline was not exhaustive over its declared
  sources.
- **Change:** added `"248"` to `tools/decision-citation-baseline.json` `known_ids`.
  Additive only; cannot mask an unknown ID (D-248 is a real tracked decision
  definition).
- **Not changed:** `absent_ids` (D-453 exemption remains minimal and justified).

## 5. Residual / follow-up

- Production `known_ids` 121-entry block and the `087`–`202` gap cannot be
  re-verified from an isolated worktree (production `.harness/DECISIONS.md` is
  gitignored/absent). Verify/refresh the baseline from the live log when the
  orchestrator next updates it, especially if any decisions were recorded after
  `3c084ad` (2026-12-30 21:39).
