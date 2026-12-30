# PDG backfill audit of registered projects (T444, #823) - 2026-12-30

Read-only backfill audit for the PDG umbrella #537 (issue #823) at base `origin/main`
`d4b7750c`. Canonical evidence, full per-project table and commands:
`.harness/evidence/T444/report.md`. No registered project repository was modified and
no enforcement/refusal was added (legacy boards stay warn-only pending T434).

## Outcome

- **0 of 15 registered projects** (source: `orchestration/state/projects.json` machine
  state) have PDG artefacts (`.harness/pdg.json`, lock, config). 4 registry entries are
  stale paths no longer on disk; the remaining 11 exist, one without `.harness/`.
- **PDG audit tool (T439, #819) is not on `origin/main`**: `tools/pdg-audit.ps1` and its
  tests exist only on unmerged branch `worktree-implementer-r3wapv` (commits `139cca2`,
  `2223d23`), no PR, issue #819 open. T443 docs are likewise unmerged
  (`worktree-implementer-x1tnx5`, `5311f47`), and T440 immutability is on
  `feat/T440-harness-immutability`. This audit therefore used shipped read-only
  `tools/pdg-build.ps1 baseline -BaselineOut <temp>` plus static inventory; T439 is
  feasible once merged and once graphs exist.
- **Default discovery yields empty graphs for all 11 existing projects** (0 packages,
  0 edges), including Godot/Node/Python projects: `pdg-build.ps1` only discovers
  `modules/*/manifest.json` plus config packages. Each project needs a project-specific
  `.harness/pdg.config.json` before `pdg-build.ps1 build`.
- **Factory baseline drift (concrete backfill gap):** the tree at `d4b7750c` has 9
  module manifests (`factory-monitor` v1.0.0 added) vs the 8-module shipped baseline.
  Rebuilding with `orchestration/harness/pdg.factory.config.json` gives 14 packages /
  21 edges / bodySha256 `25D3DF99...` vs baseline 13/19/`AC0D0A68...`, and one new
  `layer-inversion` violation: runtime `factory-monitor(3) -> factory-tools(3)`
  (declared in the manifest, derived same layer). Resolve through the
  architecture-update flow (T440), not by silent baseline edits.
- `pwsh tools/factory-modules.ps1 verify` -> PASS, 9 modules.

## Next steps

After T439 merges: per project author `.harness/pdg.config.json`, run
`pdg-build.ps1 build` once, then `pdg-audit.ps1 -RepoRoot <project> -Json`; factory repo
first (stale baseline). Backfill sequence details in the evidence report.

Canonical links: issue #823, umbrella #537, design `.harness/evidence/T437/DESIGN.md`,
T439 #819, T443 #1012, evidence `.harness/evidence/T444/report.md`.
