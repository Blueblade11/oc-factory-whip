# PDG backfill audit of registered projects (T444, #823; corrected by T1091) - 2026-12-30

Read-only backfill audit for the PDG umbrella #537 (issue #823) at base
`origin/main` `d046c73b`. Every registry and probe figure below is reproduced by
`tools/pdg-backfill-audit.ps1` from live state at probe time `2026-12-31T15:35:24Z`
and recorded in `.harness/evidence/T1091/audit.json` (registry snapshot:
`.harness/evidence/T1091/projects.snapshot.json`; console summary:
`.harness/evidence/T1091/summary.txt`). No registered project repository was modified
and no enforcement/refusal was added (legacy boards stay warn-only pending T434).

## Outcome

- **Registry: 12 registered projects, 12 exist on disk, 0 missing on disk** (source:
  `%USERPROFILE%\.config\opencode\orchestration\state\projects.json`, machine state
  at probe time `2026-12-31T15:35:24Z`). All 12 live entries resolve to existing
  directories; 12 have `.harness/`, 0 without `.harness/`.
  The earlier "15 registered / 4 stale" snapshot predates the T1077 (#1053) prune
  (backup `projects.json.bak-20261230T020109Z`, 15 entries); that backup is not the
  live registry.
- **0 of 12 registered projects** have PDG artefacts (`.harness/pdg.json`,
  `.harness/pdg.lock.json`, `.harness/pdg.config.json`).
- **Per-project discovery probe yields 0 packages / 0 edges / 0 violations /
  0 cycles for all 12 registered projects**: `pdg-build.ps1` discovers packages only
  from `modules/*/manifest.json` plus config `packages`. The registered
  `F:\Opencode Projects\oc-factory-whip` checkout has no `modules/` directory at probe
  time, so its probe is also 0/0/0/0. Each project needs its own
  `.harness/pdg.config.json` before `pdg-build.ps1 build`; otherwise it would persist
  an empty locked graph.
- **Factory repository tree at base `d046c73b` has 9 `modules/*/manifest.json`** and
  `pwsh tools/factory-modules.ps1 verify` returns `PASS: 9 module(s) verified`. The
  structure-only probe (no `packages`/`edges` overrides, graph `id` pinned to
  `oc-factory-whip`) yields **9 packages / 7 edges / 0 violations / 0 cycles** with
  `bodySha256`
  `D519CE6CF18047C16EEE65DF59D42E23C52363C49C061521D7F7A4BCDB297CB3`.
  Without a config the builder uses the checkout directory name as graph `id`, and
  `id` is part of `bodySha256`, so the unpinned hash varies by checkout path while
  the counts stay 9/7/0/0.
- **PDG audit tool (T439, #819) is not on `origin/main`**: `tools/pdg-audit.ps1` and
  its tests exist only on unmerged branch `worktree-implementer-r3wapv` (commits
  `139cca2`, `2223d23`), no PR, issue #819 open. T443 docs are likewise unmerged
  (`worktree-implementer-x1tnx5`, `5311f47`), and T440 immutability is on
  `feat/T440-harness-immutability`. This audit therefore used shipped read-only
  `tools/pdg-build.ps1 baseline -BaselineOut <temp>` (via
  `tools/pdg-backfill-audit.ps1`) plus static inventory; T439 is feasible once merged
  and once graphs exist.
- **Factory baseline drift (concrete backfill gap):** the shipped baseline at base
  `d046c73b` records **13 packages / 19 edges / bodySha256
  `AC0D0A682AF012C224DAFCDDDFC8CBCA3B0E58AD5C5FEE0E6E7A6A5285182574` / 0 violations /
  1 platform cycle**. Rebuilding the 9-module tree with
  `orchestration/harness/pdg.factory.config.json` gives **14 packages / 21 edges /
  bodySha256
  `25D3DF99DCC613241159BF1CE9910CEFD338390B2D5E41E940785D3582025D4D` / 1 violation /
  1 platform cycle** (same 8-package platform cycle set). The single violation is
  `layer-inversion`: runtime edge points upward or same-layer:
  `factory-monitor(3) -> factory-tools(3)` (edge `factory-monitor->factory-tools`,
  declared in the manifest, derived same layer). Resolve through the
  architecture-update flow (T440), not by silent baseline edits.

## Reproducing the figures

All figures above were produced by the deterministic, read-only audit script
(`-Now` pins `metadata.generatedAt`; probes write only a temp baseline file):

```powershell
# Live registry + probes at the recorded probe time
pwsh -NoProfile -File tools/pdg-backfill-audit.ps1 -Now 2026-12-31T15:35:24Z -OutFile .harness/evidence/T1091/audit.json

# Registry snapshot replay (same 12-entry registry recorded in the evidence file)
pwsh -NoProfile -File tools/pdg-backfill-audit.ps1 -RegistryPath .harness/evidence/T1091/projects.snapshot.json -Now 2026-12-31T15:35:24Z

# Underlying checks (read-only)
pwsh tools/factory-modules.ps1 verify
pwsh tools/pdg-build.ps1 baseline -RepoRoot . -BaselineOut <temp-default.json> -Now 2026-12-31T15:35:24Z -Json
pwsh tools/pdg-build.ps1 baseline -RepoRoot . -ConfigPath orchestration/harness/pdg.factory.config.json -BaselineOut <temp-config.json> -Now 2026-12-31T15:35:24Z -Json

# Structure-only hash pin (equivalent to the script's pinned-id probe)
Set-Content -LiteralPath <temp-pin.json> -Encoding ASCII -Value '{"schema":1,"id":"oc-factory-whip"}'
pwsh tools/pdg-build.ps1 baseline -RepoRoot . -ConfigPath <temp-pin.json> -BaselineOut <temp-structure.json> -Now 2026-12-31T15:35:24Z -Json
```

The audit JSON records the registry summary, each registered project's inventory and
probe counts, the module manifest count, the `factory-modules` verify summary, the
shipped baseline metrics, the config rebuild metrics (including violation detail), and
the pinned-id structure-only metrics. Regression check:
`pwsh tools/pdg-backfill-audit-tests.ps1`.

## Next steps

After T439 merges: per project author `.harness/pdg.config.json`, run
`pdg-build.ps1 build` once, then `pdg-audit.ps1 -RepoRoot <project> -Json`; factory repo
first (stale baseline). Backfill sequence details in `.harness/evidence/T437/DESIGN.md`.

Canonical links: issue #823, umbrella #537, design `.harness/evidence/T437/DESIGN.md`,
T439 #819, T443 #1012, T1077 #1053, current evidence `.harness/evidence/T1091/audit.json`,
historical T444 detail `.harness/evidence/T444/report.md` (superseded by this report;
it carries no current figures).
