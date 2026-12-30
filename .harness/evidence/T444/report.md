# T444 (#823) - PDG backfill audit of registered projects

Issue: https://github.com/Blueblade11/oc-factory-whip/issues/823
Umbrella: #537 (PDG). Design: `.harness/evidence/T437/DESIGN.md` (commit `85d4696`,
branch `worktree-general-jy70cr`). Task: T444, verify stages 1,2 (implementation/static).
Base revision: `origin/main` @ `d4b7750c919375e3a6a3293a9271f91e8e01fd3d`.
Branch: `worktree-implementer-i67njz`.

Scope: read-only backfill audit over the registered-project list. No other project
repository checked out on disk was modified; only this report (and its summary in
`docs/reports/`) was written. Report-only, no enforcement/refusal (deferred T434
posture: legacy boards warn until backfilled).

## 1. PDG tool availability on the baseline

| Item | Status on `origin/main` @ `d4b7750c` | Evidence |
|---|---|---|
| `tools/pdg-audit.ps1` (T439, #819) | **Absent** | `git cat-file -e origin/main:tools/pdg-audit.ps1` -> exit 128; `git grep` over `origin/main` finds only `pdg-build*.ps1` |
| `tools/pdg-audit-tests.ps1` (T439, #819) | **Absent** | same |
| `docs/workflow/package-dependency-graph.md` (T443, #1012) | **Absent** | `git cat-file -e origin/main:docs/workflow/package-dependency-graph.md` -> exit 128 |
| `tools/pdg-build.ps1` + `pdg-build-tests.ps1` (T445/T438, #583) | Present | shipped builder/baseline tests |
| Harness immutability gate / `architecture-update` (T440, #820) | **Absent** | only on branch `feat/T440-harness-immutability` (commits `6b311b2`, `891c957`), not merged in `origin/main` |
| T441 brief guard (G7 `agents/**`) | Absent | only on `worktree-implementer-*` branches (`e453196`, `87263e5`) |

T439 is **present on another (unmerged) branch**: `worktree-implementer-r3wapv` carries
two commits on top of `d4b7750c`:

- `139cca2` feat(pdg): add PDG audit tool and hermetic tests (#819) - adds `tools/pdg-audit.ps1` (336 lines) + `tools/pdg-audit-tests.ps1` (264 lines).
- `2223d23` fix(pdg): SCC cycle detection excludes downstream tails (#819) - updates both.

There is no PR for `worktree-implementer-r3wapv` (`gh pr list --head ...` returns empty),
and issue #819 is still OPEN. Its CLI contract is read-only:
`pdg-audit.ps1 [-GraphPath <path>] [-RepoRoot <path>] [-FanInThreshold <int>] [-Json]`,
reading a persisted `.harness/pdg.json` (or `-GraphPath`) and reporting layer inversions,
SCC cycles and fan-in anomalies; exit 0 clean / 1 findings / 2 usage or IO error. It does
not regenerate or write graphs.

Feasibility judgement: T439 is usable once merged; it cannot be assumed from the task
baseline and its graph input requires a persisted `.harness/pdg.json` that no registered
project has yet. `pdg-build.ps1` (shipped) already computes `metrics.cycles` and
`metrics.violations` and is read-only when invoked as `baseline -BaselineOut <temp>`
(writes only the explicit temp path; no journal/state write), so the backfill audit was
performed with the shipped builder plus static project inventory.

## 2. Registered projects (source: `C:\Users\Blu\.config\opencode\orchestration\state\projects.json`, 15 entries)

Inventory read on 2026-12-30; `.harness` columns checked with `Test-Path`; discovery probe
= `pwsh -NoProfile -File tools/pdg-build.ps1 baseline -RepoRoot <path> -BaselineOut <temp> -Now 2026-12-30T00:00:00Z -Json`.

| # | Registered path | On disk | `.harness` | `pdg.json`/lock/config | Discovery indicators | Builder probe (pkgs/edges/viol/cycles) |
|---|---|---|---|---|---|---|
| 1 | `F:\Opencode Projects\new-game-project` | yes | yes | no/no/no | `project.godot` | 0/0/0/0 |
| 2 | `F:\Opencode Projects\skills-to-pay-the-bills` | **no** | - | - | - | - (stale registry entry) |
| 3 | `F:\Opencode Projects\harness-audit-sandbox` | **no** | - | - | - | - (stale registry entry) |
| 4 | `F:\Opencode Projects\harness-e2e-sandbox` | **no** | - | - | - | - (stale registry entry) |
| 5 | `F:\Opencode Projects\harness-live-verify-sandbox` | **no** | - | - | - | - (stale registry entry) |
| 6 | `F:\Opencode Projects\oc-factory-whip` | yes | yes | no/no/no | (no `modules/` tree in that checkout at read time) | 0/0/0/0 |
| 7 | `F:\Opencode Projects\google-sheets-refactor` | yes | yes | no/no/no | none | 0/0/0/0 |
| 8 | `F:\Opencode Projects\streamer-makes-weird-sounds-compiler` | yes | yes | no/no/no | none | 0/0/0/0 |
| 9 | `F:\Opencode Projects\laptop-handoff` | yes | yes | no/no/no | none | 0/0/0/0 |
| 10 | `C:\Users\Blu\Basalt-Ada` | yes | yes | no/no/no | `pyproject.toml` | 0/0/0/0 |
| 11 | `F:\Opencode Projects\repo-sidebar` | yes | yes | no/no/no | `package.json` | 0/0/0/0 |
| 12 | `F:\Opencode Projects\pixel-mascots` | yes | yes | no/no/no | `package.json` | 0/0/0/0 |
| 13 | `F:\Opencode Projects\discord-voice-triage` | yes | yes | no/no/no | none | 0/0/0/0 |
| 14 | `F:\Opencode Projects\canada-phone-plan` | yes | yes | no/no/no | none | 0/0/0/0 |
| 15 | `F:\Opencode Projects\knowledge-base` | yes | **no** | no/no/no | none | 0/0/0/0 |

Findings:

- **0 of 15 registered projects have PDG artefacts** (no `.harness/pdg.json`,
  `pdg.lock.json`, or `pdg.config.json`). Backfill is required for every project.
- **4 of 15 registry entries are stale**: paths no longer exist on disk (#2-#5).
  Registry cleanup is an owner/state decision, not part of this read-only audit.
- **Default builder discovery yielded an empty graph (0 packages, 0 edges) for all 11
  existing projects**, including Godot (`project.godot`), Node (`package.json`) and
  Python (`pyproject.toml`) projects. `pdg-build.ps1` discovers packages only from
  `modules/*/manifest.json` plus explicit config `packages`; per T443 onboarding
  ("Supply `<project>/.harness/pdg.config.json` for project-specific layers and
  packages; otherwise the factory config is used"), each project needs its own
  `.harness/pdg.config.json` before `pdg-build.ps1 build`; otherwise it would persist an
  empty locked graph.
- Project #10 (`C:\Users\Blu\Basalt-Ada`) was only stat/inventory-inspected (read-only);
  server/config untouched.

## 3. Factory graph drift finding (registered project #6 / this repo's tree)

The factory repo at base `d4b7750c` has **9 `modules/*/manifest.json`** (was 8 when the
shipped baseline was built on 2026-12-23): `factory-monitor` v1.0.0 was added, requiring
`factory-core@>=2.2` and `factory-tools@>=1.0`. `pwsh tools/factory-modules.ps1 verify`
-> `PASS: 9 module(s) verified`.

Read-only rebuild using the shipped config
(`pwsh tools/pdg-build.ps1 baseline -RepoRoot . -ConfigPath orchestration/harness/pdg.factory.config.json -BaselineOut <temp> -Now 2026-12-30T00:00:00Z -Json`):

| Metric | Shipped baseline (`orchestration/harness/pdg.baseline.json`) | Current tree rebuild |
|---|---|---|
| packages | 13 (8 modules + 5 groups) | 14 (9 modules + 5 groups) |
| edges | 19 | 21 |
| bodySha256 | `AC0D0A682AF012C224DAFCDDDFC8CBCA3B0E58AD5C5FEE0E6E7A6A5285182574` | `25D3DF99DCC613241159BF1CE9910CEFD338390B2D5E41E940785D3582025D4D` |
| violations | 0 | 1 |
| cycles | 1 (platform, cross-class over 8 packages) | 1 (platform, same 8 packages) |

- New package: `factory-monitor` (`kind: module`, derived `layer: 3`, `layerOverride: false`).
- New edges: `factory-monitor -> factory-core` (runtime, declared, legal) and
  `factory-monitor -> factory-tools` (runtime, declared, **`layerLegal: false`**).
- Violation: `layer-inversion` - `runtime edge points upward or same-layer:
  factory-monitor(3) -> factory-tools(3)`. The builder derived layer 3 from the longest
  runtime path because `factory-monitor` has no config entry; `factory-tools` is also
  layer 3.
- `pdg-build.ps1` does not refuse to write a graph with violations (documented), so this
  must not be silently repaired by editing the baseline/lock. Resolution belongs to the
  PDG architecture-update flow (T440, unmerged) - e.g. explicit config layer assignment
  / edge exemption recorded via an architecture-update record - and is flagged here for
  the orchestrator/owner as the concrete factory-side backfill gap (T443 already noted
  the 9-vs-8 module drift).
- The structure-only rebuild without `-ConfigPath` yields 9 packages / 7 edges / 0
  violations / bodySha256 `E6C2D7FF93494E85DDDAAF2D360250C534F3CD1A7AA96865E4DFB0830BBC45CF`
  (expected: config edges absent).

## 4. Recommended backfill sequence (report-only; not executed here)

Per project (T443 rollout steps 1-2, after T439 audit tool merges):

1. Author `<project>/.harness/pdg.config.json` (layers, package discovery overrides,
   explicit edges/evidence) - required for every non-factory project; otherwise the
   builder produces an empty graph.
2. Run `pwsh tools/pdg-build.ps1 build -RepoRoot <project>` once to persist
   `.harness/pdg.json`, `.harness/pdg.lock.json` and the `pdg-baseline-init` journal event.
3. Run `pwsh tools/pdg-audit.ps1 -RepoRoot <project> -Json` (T439) and record
   cycles/violations/fan-in baselines. T440 immutability gate then freezes the graph.
4. Legacy boards remain warn-only until backfilled (deferred T434 owner decision); this
   audit adds no enforcement.

Factory repo (#6) should go first because its shipped baseline is already stale
(factory-monitor layer inversion above).

## 5. Commands exercised

- `git cat-file -e origin/main:tools/pdg-audit.ps1` -> exit 128 (absent); same for `docs/workflow/package-dependency-graph.md`.
- `git branch -a --contains 139cca2` -> `+ worktree-implementer-r3wapv`; `git log --oneline d4b7750c..worktree-implementer-r3wapv` -> `2223d23`, `139cca2`.
- `pwsh tools/factory-modules.ps1 verify` -> PASS, 9 modules.
- `pwsh tools/pdg-build.ps1 baseline -RepoRoot . -ConfigPath orchestration/harness/pdg.factory.config.json -BaselineOut <temp>` -> ok, 14 packages, 21 edges, 1 violation, bodySha256 `25D3DF99...`.
- Per-project `pdg-build.ps1 baseline -RepoRoot <registered path> -BaselineOut <temp>` for all 15 entries -> 11 ran ok with 0 packages/0 edges/0 violations/0 cycles; 4 skipped (path missing). Temp outputs under `%TEMP%\pdg-t444*`; no project repo modified.

## 6. Limitations / unverified

- T439 `pdg-audit.ps1` was not executed (unmerged branch, not on task baseline); its
  contract was read from the branch blob only.
- T443 onboarding doc and T440 immutability gate are also unmerged; steps in section 4
  reference the design/rollout contract, not shipped origin/main commands.
- No project graphs were generated/persisted (read-only scope); verify stage 2 is static
  only per task brief; no runtime/enforcement verification claimed.
