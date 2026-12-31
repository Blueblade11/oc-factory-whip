# T1155 — deterministic audit of decision-citation guard + baseline

- **Base:** `origin/main` @ `f000fe31` (worktree `implementer-ack54k`, branch `worktree-implementer-ack54k`).
- **Date:** 2026-12-31.
- **Outcome:** guard / tests / drift guard all PASS with exact counts; baseline
  ordering invariants PASS. One concrete gap: the brief's premise "current main
  after #1211 (D-248 added)" does not hold — PR #1211 is still **OPEN** and not
  merged into `origin/main`, so `known_ids` on current main is 138 entries and
  lacks `"248"` even though tracked `docs/DECISIONS.md` (a declared baseline
  source) defines D-248. No code change made here (the fix already exists in
  open PR #1211, branch `worktree-implementer-wmi736`, commit `45516db`).

## 1. Executed checks (current main @ f000fe31)

| Check | Command | Result |
|---|---|---|
| Citation guard | `pwsh -NoProfile -File tools/decision-citation-guard.ps1` | **PASS** — `decision-citation-guard: OK (658 file(s) scanned, 0 unresolved citation(s))`, exit 0 |
| Guard self-tests | `pwsh -NoProfile -File tools/decision-citation-guard-tests.ps1` | **PASS** — `21 passed, 0 failed`, exit 0 |
| Root module drift | `pwsh -NoProfile -File tools/root-module-drift-guard.ps1` | **PASS** — `root-module-drift-guard: OK (0 errors)`, exit 0 |

## 2. Baseline invariants (`tools/decision-citation-baseline.json` @ f000fe31)

- `known_ids`: **138** entries; all 3-digit numeric.
- Sorted (ordinal): **true** — 0 order breaks.
- Unique: **true** — 0 duplicates.
- `absent_ids`: 1 entry (`D-453`, valid `D-NNN` format).
- Overlap `known_ids ∩ absent_ids`: **0** (empty).
- `"248"` present: **no**.

## 3. Concrete gap found

- Tracked `docs/DECISIONS.md` defines **18** IDs:
  `001`–`013`, `208`, `210`, `244`, `247`, `248`.
- Of these, **1** is absent from baseline `known_ids`: **`248`** (`D-248`,
  board-lease conflict, added to `docs/DECISIONS.md` in `b2d413e`).
- Effect on guard: none today — D-248 resolves from tracked `docs/DECISIONS.md`
  so the guard still reports 0 unresolved citations on a tracked checkout.
  The baseline is nevertheless not exhaustive over its declared sources.
- Status of the planned fix: `gh pr view 1211` → state `OPEN`, `mergedAt: null`,
  head `worktree-implementer-wmi736`, merge commit `45516db`; `git ls-remote
  origin refs/heads/main` → `f000fe31875012c7b8c02be9463fcb5866c27905`.
- Action: #1211 must merge before the baseline carries D-248; the T1155 premise
  should be re-confirmed against main after that merge. Not fixed in this
  worktree because `tools/decision-citation-baseline.json` already has the
  identical fix in open PR #1211 (duplicate change would conflict).
