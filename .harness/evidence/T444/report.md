# T444 (#823) - PDG backfill audit of registered projects

Issue: https://github.com/Blueblade11/oc-factory-whip/issues/823
Umbrella: #537 (PDG). Design: `.harness/evidence/T437/DESIGN.md`
Superseded by T1091 (#1067): current reproducible figures live in
`docs/reports/2026-12-30-pdg-backfill-audit.md`, `.harness/evidence/T1091/audit.json`
and `tools/pdg-backfill-audit.ps1`. The registry and probe figures below are the live
state at probe time `2026-12-31T15:35:24Z`, base `origin/main` `d046c73b`.

Scope: read-only backfill audit over the registered-project list. No other project
repository checked out on disk was modified; only reports/evidence/tooling were written.
Report-only, no enforcement/refusal (deferred T434 posture: legacy boards warn until
backfilled).

## 1. PDG tool availability on the baseline

| Item | Status on `origin/main` @ `d046c73b` | Evidence |
|---|---|---|
| `tools/pdg-audit.ps1` (T439, #819) | **Absent** | `git cat-file -e origin/main:tools/pdg-audit.ps1` -> exit 128 |
| `tools/pdg-audit-tests.ps1` (T439, #819) | **Absent** | same |
| `docs/workflow/package-dependency-graph.md` (T443, #1012) | **Absent** | `git cat-file -e origin/main:docs/workflow/package-dependency-graph.md` -> exit 128 |
| `tools/pdg-build.ps1` + `pdg-build-tests.ps1` (T445/T438, #583) | Present | shipped builder/baseline tests |
| Harness immutability gate / `architecture-update` (T440, #820) | **Absent** | only on branch `feat/T440-harness-immutability` |
| T441 brief guard (G7 `agents/**`) | Absent | only on `worktree-implementer-*` branches |

T439 is present on unmerged branch `worktree-implementer-r3wapv` (commits `139cca2`,
`2223d23`), no PR, issue #819 open. T443 docs are on unmerged
`worktree-implementer-x1tnx5` (`5311f47`). Feasibility: T439 is usable once merged and
once a persisted `.harness/pdg.json` exists; no registered project has one yet. This
audit used shipped read-only `tools/pdg-build.ps1 baseline -BaselineOut <temp>` via
`tools/pdg-backfill-audit.ps1` plus static inventory.

## 2. Registered projects

Source: `%USERPROFILE%\.config\opencode\orchestration\state\projects.json` (live
registry at probe time `2026-12-31T15:35:24Z`; T1077 pruned the old 15-entry registry,
backup `projects.json.bak-20261230T020109Z`). Snapshot:
`.harness/evidence/T1091/projects.snapshot.json`.

Inventory: `.harness` and `.harness/pdg.json|pdg.lock.json|pdg.config.json` checked with
`Test-Path`; discovery probe = `pdg-backfill-audit.ps1` per-project
`pdg-build.ps1 baseline -RepoRoot <path> -BaselineOut <temp> -Now 2026-12-31T15:35:24Z -Json`.

| # | Registered path | On disk | `.harness` | `pdg.json`/lock/config | Builder probe (pkgs/edges/viol/cycles) |
|---|---|---|---|---|---|
| 1 | `F:\Opencode Projects\new-game-project` | yes | yes | no/no/no | 0/0/0/0 |
| 2 | `F:\Opencode Projects\oc-factory-whip` | yes | yes | no/no/no | 0/0/0/0 |
| 3 | `F:\Opencode Projects\google-sheets-refactor` | yes | yes | no/no/no | 0/0/0/0 |
| 4 | `F:\Opencode Projects\streamer-makes-weird-sounds-compiler` | yes | yes | no/no/no | 0/0/0/0 |
| 5 | `F:\Opencode Projects\laptop-handoff` | yes | yes | no/no/no | 0/0/0/0 |
| 6 | `C:\Users\Blu\Basalt-Ada` | yes | yes | no/no/no | 0/0/0/0 |
| 7 | `F:\Opencode Projects\repo-sidebar` | yes | yes | no/no/no | 0/0/0/0 |
| 8 | `F:\Opencode Projects\pixel-mascots` | yes | yes | no/no/no | 0/0/0/0 |
| 9 | `F:\Opencode Projects\discord-voice-triage` | yes | yes | no/no/no | 0/0/0/0 |
| 10 | `F:\Opencode Projects\canada-phone-plan` | yes | yes | no/no/no | 0/0/0/0 |
| 11 | `F:\Opencode Projects\knowledge-base` | yes | yes | no/no/no | 0/0/0/0 |
| 12 | `F:\Opencode Projects\scrap-royale` | yes | yes | no/no/no | 0/0/0/0 |

Findings:

- **12 registered projects, 12 exist on disk, 0 missing; 12 have `.harness/`, 0 without.**
- **0 of 12 registered projects have PDG artefacts.** Backfill is required for every
  project.
- **Default builder discovery yielded an empty graph (0 packages / 0 edges / 0
  violations / 0 cycles) for all 12 existing projects**: `pdg-build.ps1` discovers
  packages only from `modules/*/manifest.json` plus explicit config `packages`. The
  registered `F:\Opencode Projects\oc-factory-whip` checkout has no `modules/` directory
  at probe time. Each project needs its own `.harness/pdg.config.json` before
  `pdg-build.ps1 build`; otherwise it would persist an empty locked graph.
- Project #6 (`C:\Users\Blu\Basalt-Ada`) was read/probe-inspected only; server/config
  untouched.

## 3. Factory graph drift finding (this repo's tree at base `d046c73b`)

The factory tree at base `d046c73b` has **9 `modules/*/manifest.json`** (was 8 when the
shipped baseline was built on 2026-12-23): `factory-monitor` v1.0.0 was added, requiring
`factory-core@>=2.2` and `factory-tools@>=1.0`. `pwsh tools/factory-modules.ps1 verify`
-> `[factory-modules] PASS: 9 module(s) verified (factory-adapters, factory-agents,
factory-commands, factory-config, factory-core, factory-monitor, factory-skills,
factory-themes, factory-tools)`.

| Metric | Shipped baseline (`orchestration/harness/pdg.baseline.json`) | Current tree rebuild |
|---|---|---|
| packages | 13 (8 modules + 5 groups) | 14 (9 modules + 5 groups) |
| edges | 19 | 21 |
| bodySha256 | `AC0D0A682AF012C224DAFCDDDFC8CBCA3B0E58AD5C5FEE0E6E7A6A5285182574` | `25D3DF99DCC613241159BF1CE9910CEFD338390B2D5E41E940785D3582025D4D` |
| violations | 0 | 1 |
| cycles | 1 (platform, cross-class over 8 packages) | 1 (platform, same 8-package set) |

- New package: `factory-monitor` (`kind: module`, derived `layer: 3`, `layerOverride: false`).
- New edges: `factory-monitor -> factory-core` (runtime, declared, legal) and
  `factory-monitor -> factory-tools` (runtime, declared, `layerLegal: false`).
- Violation: `layer-inversion` - `runtime edge points upward or same-layer:
  factory-monitor(3) -> factory-tools(3)` (edge `factory-monitor->factory-tools`). The
  builder derived layer 3 from the longest runtime path because `factory-monitor` has no
  config entry; `factory-tools` is also layer 3.
- Structure-only probe (no `packages`/`edges` overrides, `id` pinned to `oc-factory-whip`
  via `{"schema":1,"id":"oc-factory-whip"}`): 9 packages / 7 edges / 0 violations /
  0 cycles, bodySha256
  `D519CE6CF18047C16EEE65DF59D42E23C52363C49C061521D7F7A4BCDB297CB3`. Without pinning,
  `id` falls back to the checkout directory name and the hash follows it; counts stay
  9/7/0/0.
- `pdg-build.ps1` does not refuse to write a graph with violations, so this must not be
  silently repaired by editing the baseline/lock. Resolution belongs to the PDG
  architecture-update flow (T440, unmerged) and is flagged as the concrete factory-side
  backfill gap.

## 4. Recommended backfill sequence (report-only; not executed here)

Per project (after T439 audit tool merges):

1. Author `<project>/.harness/pdg.config.json` (layers, package discovery overrides,
   explicit edges/evidence) - required for every non-factory project; otherwise the
   builder produces an empty graph.
2. Run `pwsh tools/pdg-build.ps1 build -RepoRoot <project>` once to persist
   `.harness/pdg.json`, `.harness/pdg.lock.json` and the `pdg-baseline-init` journal event.
3. Run `pwsh tools/pdg-audit.ps1 -RepoRoot <project> -Json` (T439) and record
   cycles/violations/fan-in baselines. T440 immutability gate then freezes the graph.
4. Legacy boards remain warn-only until backfilled (deferred T434 owner decision); this
   audit adds no enforcement.

Factory repo should go first because its shipped baseline is already stale.

## 5. Commands exercised

- `pwsh -NoProfile -File tools/pdg-backfill-audit.ps1 -Now 2026-12-31T15:35:24Z -OutFile .harness/evidence/T1091/audit.json`
  -> registry 12/12/0/12/0/0, factory 9 modules, baseline 13/19/0/1/`AC0D0A68...`,
  config rebuild 14/21/1/1/`25D3DF99...`, structure-only 9/7/0/0/`D519CE6C...`.
- `pwsh -NoProfile -File tools/pdg-backfill-audit.ps1 -RegistryPath .harness/evidence/T1091/projects.snapshot.json -Now 2026-12-31T15:35:24Z`
  -> same summary from the recorded 12-entry registry snapshot.
- `pwsh tools/factory-modules.ps1 verify` -> PASS, 9 modules.
- `git cat-file -e origin/main:tools/pdg-audit.ps1` -> exit 128 (absent); same for T439
  tests and `docs/workflow/package-dependency-graph.md`.

## 6. Limitations / unverified

- T439 `pdg-audit.ps1` was not executed (unmerged branch, not on task baseline).
- T443 onboarding doc and T440 immutability gate are also unmerged.
- No project graphs were generated/persisted (read-only scope); no runtime/enforcement
  verification claimed.
