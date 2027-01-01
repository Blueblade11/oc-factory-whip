# T1195 — CI preflight step latency measurement + path-filter recommendation

Deterministic, read-only measurement of the `preflight` job
(`Fast preflight (manifest drift + syntax)`) in `.github/workflows/ci.yml`
on `origin/main` @ `d6bbd2db`, from the last 10 `harness-ci` workflow runs
via `gh api` (no writes, no workflow edits).

## Method

- Source runs: `gh api repos/Blueblade11/oc-factory-whip/actions/workflows/ci.yml/runs?per_page=10`
  (raw: `raw/runs.json`), then per-run `actions/runs/<id>/jobs?per_page=100`
  (raw: `raw/jobs-<runId>.json`).
- Aggregation: `.harness/evidence/T1195/measure-preflight.ps1`
  (re-run with `pwsh -NoProfile -File .harness/evidence/T1195/measure-preflight.ps1`;
  machine-readable output in `measured.json`).
- Timestamps from the GitHub API have 1-second granularity and step durations
  are computed as `completed_at - started_at` (seconds, integer).
- **Main-comparable set (n=8):** `52968817681, 52968822865, 52968828378,
  52968837229, 52968865191, 52968875652, 52968885801, 52971646757` — these
  have exactly the 16 preflight steps defined by current `origin/main`
  `ci.yml` (12 guard steps + setup + checkout + post-checkout + complete).
- **Excluded (2 PR runs carried branch-local extra steps, 17 steps):**
  `52968842309` (extra `README drift check (T1137 / ...)`) and
  `52968871568` (extra `Swarm idle-capacity guard tests (PS 7, fail-closed)`,
  25 s — the single 73 s preflight outlier). They are not representative of
  current `origin/main` and are excluded from the table below.

## Measured table — preflight steps on current `origin/main` (n=8 runs)

`preflight` job wall clock: **mean 38.6 s, min 30 s, max 45 s**.
(Job-level totals across all 10 runs: changes 12.3 s, preflight 42.7 s,
selftest_ps7 74.2 s, factory_modules_verify 14.2 s, dispatch_ps7 126.7 s,
targeted_tool_tests 243.2 s; preflight is the gate every downstream job
`needs`, so its 38.6 s sits on the critical path before all suites start.)

| # | Step | n | Mean (s) | Min | Max | Share of preflight | Kind |
|---|------|---|----------|-----|-----|--------------------|------|
| 4 | Defender forbidden-op guard (T1111 / #1087) | 8 | **8.38** | 6 | 10 | 21.7% | guard |
| — | actions/checkout (run) | 8 | 5.75 | 5 | 6 | 14.9% | infra |
| 8 | PS1 BOM guard self-tests (T1142/#996) | 8 | 5.25 | 4 | 6 | 13.6% | self-test |
| 7 | Shell command preflight guard tests (T1141 / #1161) | 8 | 4.75 | 3 | 7 | 12.3% | self-test |
| 5 | Decision-ID citation guard (T1133 / #1140) | 8 | 2.00 | 1 | 3 | 5.2% | guard |
| 3 | Manifest + root-module drift guard | 8 | 1.88 | 1 | 3 | 4.9% | guard |
| — | actions/checkout (post run) | 8 | 1.88 | 1 | 3 | 4.9% | infra |
| 6 | PowerShell syntax / BOM / native-stderr guard (changed .ps1) | 8 | 1.62 | 0 | 4 | 4.2% | guard (already change-scoped) |
| 13 | README docs drift check (high/medium drift fails) | 8 | 1.25 | 1 | 2 | 3.2% | guard (advisory-record) |
| 10 | AGENTS invariant lint (T1014/#985, blocking) | 8 | 0.75 | 0 | 1 | 1.9% | guard |
| 11 | Context budget lint (always-loaded AGENTS.md / DECISIONS) | 8 | 0.75 | 0 | 1 | 1.9% | guard |
| — | Set up job | 8 | 0.75 | 0 | 1 | 1.9% | infra |
| 14 | Advisory ledger guard (check-only, side-effect-free) | 8 | 0.62 | 0 | 1 | 1.6% | guard |
| 12 | Rules token audit (dry-run, no report written) | 8 | 0.50 | 0 | 1 | 1.3% | guard |
| 9 | Policy registry validator (T1140/#1152) | 8 | 0.25 | 0 | 1 | 0.6% | guard |
| — | Complete job | 8 | 0.00 | 0 | 0 | 0.0% | infra |

Notes:
- Step numbers follow the job JSON; steps 1–2 are `Set up job` and checkout.
- GitHub infrastructure (setup + checkout + post-checkout + complete) is
  **8.38 s mean** — the same as the largest guard — and cannot be
  path-filtered.
- Guard-script time (all 12 guard steps) is **~28.2 s mean**; the top four
  variable items are Defender guard 8.38 s and the two hermetic self-test
  suites 10.0 s combined (~35% of guard-script time).

## Answer: which preflight guard adds the most wall-clock

**`Defender forbidden-op guard (T1111 / #1087)`** — mean **8.38 s**
(6–10 s, 21.7% of the preflight job). It runs a full repo AST walk of every
`.ps1/.psm1/.psd1` file on every preflight (no path scoping in the current
step; the script does accept `-Paths`, see
`tools/defender-forbidden-op-guard.ps1` lines 88–149, but CI calls it with
only `-RepoRoot`). Runner-up is the checkout action pair (7.6 s, infra).
The next two guards are the hermetic self-test suites at 5.25 s and 4.75 s.
Everything else is ≤ 2.0 s.

## Path-filter recommendation (fail-closed)

### Recommended: path-filter the two hermetic guard self-test suites

Both suites are hermetic unit tests of fixed single-file tools; neither
scans general repo content (fixtures are created in `%TEMP%`). They do not
depend on the rest of the repo, so skipping them when their inputs are
unchanged cannot hide a violation in the changed paths themselves.

| Step | Save (mean) | Trigger paths (run when any changed) |
|------|-------------|--------------------------------------|
| `PS1 BOM guard self-tests (T1142/#996)` | 5.25 s | `tools/ps1-bom-guard.ps1`, `tools/ps1-bom-guard-tests.ps1` |
| `Shell command preflight guard tests (T1141 / #1161)` | 4.75 s | `tools/shell-command-preflight.ps1`, `tools/shell-command-preflight-tests.ps1`, `opencode.json` |

Savings: **~10.0 s mean (26% of preflight)** on changes that touch none of
those paths (e.g. docs-only, harness-core, module-only PRs).

Fail-closed wiring (implement separately; **do not edit `ci.yml` in T1195**):
1. Add two booleans to `tools/select-ci-scope.ps1` (e.g.
   `bom_guard_tests`, `shell_preflight_tests`) with the exact path globs
   above; expose them as `changes` job outputs in `.github/workflows/ci.yml`.
2. Gate each step in `preflight` with
   `if: ${{ needs.changes.outputs.full_fallback == 'true' || needs.changes.outputs.<flag> == 'true' }}`.
   The existing `full_fallback` rule (any unmapped `.ps1` → run everything)
   plus a fail-closed default when the selector is absent preserves coverage:
   an unknown/new script cannot silently skip either suite.
3. Keep both suites running on `push` to `main` if the selector output is
   unavailable for push events (current `changes` job computes paths the
   same way for push, so gating works, but default-to-run is the safe
   fallback).
4. Add tests for the new scope flags in `tools/select-ci-scope-tests.ps1`
   (or the existing scope test file) covering: exact trigger, unrelated
   `.ps1` → `full_fallback` still set, docs-only → false.

### Not recommended to path-filter

- **`Defender forbidden-op guard` (8.38 s, largest)** — repo-wide invariant
  scan; skipping it on any path subset weakens the D-239 hard rule (a
  forbidden op could exist in an unchanged file and go unnoticed on PRs).
  The only safe optimisation would be `-Paths` scoping for PRs (scan only
  changed script paths) with a full walk on push/`full_fallback`; that
  changes PR coverage semantics and must come with guard self-test updates,
  so it is a separate design decision, not a mechanical path filter.
- **`Decision-ID citation guard` (2.0 s), `Manifest + root-module drift
  guard` (1.9 s)** — both validate repo-wide consistency (citations in
  docs/config vs. canonical logs; 18 root↔module pairs). Any changed file
  can introduce drift (e.g. a new D-NNN citation in a `.md` file), so a
  path filter would create gaps for ≤ 2 s saved.
- **Policy registry validator, AGENTS invariant lint, Context budget lint,
  Rules token audit, README docs drift, Advisory ledger guard (0.25–1.25 s
  each, ~4.9 s total)** — cheap; fail-closed guards over always-loaded
  docs/config that any change can affect. Filtering saves little and
  weakens coverage.
- **Do not skip the whole `preflight` job for `docs_only`:** the `selftest`
  aggregator explicitly fails when `needs.preflight.result != 'success'`
  (`ci.yml` lines 400–403); `preflight` has no `if:` and must stay a
  required success. Step-level `if:` is the correct lever.

## Caveats

- 1-second timestamp granularity means sub-2 s steps are quantised
  (0/1/2 s); relative ranking of the top items (Defender guard, self-test
  suites) is stable across all 8 main-matching runs (min/max spread ≤ 4 s).
- Sample is the last 10 workflow runs at measurement time
  (2026-12-31T13:17Z); 8/10 match current `origin/main` `ci.yml`.
- The 25 s `Swarm idle-capacity guard tests` outlier in run `52968871568`
  belongs to a PR branch workflow variant, not `origin/main`.

## Artifacts

- `REPORT.md` (this file)
- `measure-preflight.ps1` (reproducible aggregation)
- `measured.json` (aggregates + raw per-step rows)
- `raw/runs.json`, `raw/jobs-<runId>.json` (gh api snapshots, 10 runs)
