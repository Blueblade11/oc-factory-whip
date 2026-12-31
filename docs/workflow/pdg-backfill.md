# PDG backfill: per-project config prerequisite and factory baseline refresh

On-demand reference for backfilling the Package Dependency Graph (PDG) after the
read-only audit in T444 (issue #823). Canonical links: issue #1053 (T1077),
umbrella #537, T439 #819 (audit tool), T440 #820 (immutability +
`architecture-update`), T443 #1012 (`docs/workflow/package-dependency-graph.md`,
unmerged), T445 #583 (builder/baseline). Enforcement/refusal posture is still an
open owner decision (T434); everything here is report-only.

## Per-project `.harness/pdg.config.json` prerequisite

`pdg-build.ps1` (both `build` and `baseline`) discovers packages only from
`modules/*/manifest.json` plus explicit `packages` in its config; config
resolution order is `-ConfigPath`, then `<OutDir>/pdg.config.json` (with
`OutDir` defaulting to `<RepoRoot>/.harness`, i.e.
`<project>/.harness/pdg.config.json`), then
`<RepoRoot>/orchestration/harness/pdg.factory.config.json` (factory checkout
only).

For any non-factory project the factory config is absent, so a default run
produces an empty graph (0 packages, 0 edges). Because `build` writes an
immutable graph and lock once and refuses to overwrite them, an empty graph
must never be persisted. Before backfilling a registered project:

1. Author `<project>/.harness/pdg.config.json`: `schema: 1`, `id`, `layers`,
   `packages` (discovered packages/paths/layers) and `edges` (with evidence and
   `layerExempt`/`exemptReason` where applicable), matching the shape of
   `orchestration/harness/pdg.factory.config.json`.
2. Probe read-only and confirm the graph is non-empty before writing anything:
   `pwsh tools/pdg-build.ps1 baseline -RepoRoot <project> -BaselineOut <temp> -Now <iso8601> -Json`
   - check `packageCount` / `edgeCount` > 0 and review `violationCount`.
3. Only then persist with `pwsh tools/pdg-build.ps1 build -RepoRoot <project>`
   (writes `.harness/pdg.json`, `.harness/pdg.lock.json`, and the
   `pdg-baseline-init` journal event).
4. Run the PDG audit surface (`tools/pdg-audit.ps1`, T439, once merged) and
   record the findings; legacy boards stay warn-only until the owner decides
   T434.

T444 measured 0 PDG artefacts across all 15 registry entries and 0 packages /
0 edges for all 11 existing projects under default discovery - the config file
above is therefore the missing prerequisite for every project backfill.

## Factory baseline refresh (T1077, #1053)

The factory tree has 9 `modules/*/manifest.json` (`factory-monitor` v1.0.0 added
after the Dec 23 baseline was built from 8 modules). The shipped
`orchestration/harness/pdg.baseline.json` and `pdg.baseline.lock.json` were
regenerated with the shipped tool and the existing config:

```powershell
pwsh tools/pdg-build.ps1 baseline -RepoRoot . `
  -ConfigPath orchestration/harness/pdg.factory.config.json `
  -BaselineOut orchestration/harness/pdg.baseline.json `
  -LockOut orchestration/harness/pdg.baseline.lock.json `
  -Now 2026-12-30T00:00:00Z -Force
```

Result confirmed by the builder: 14 packages, 21 edges, `bodySha256`
`25D3DF99DCC613241159BF1CE9910CEFD338390B2D5E41E940785D3582025D4D`,
`sourceRevision` `d4b7750c`; the lock pins the same hash
(`bodySha256` = `baselineSha256`, `lockedAt` `2026-12-30T00:00:00Z`).

### Architecture-update annotation

The T440 `architecture-update` verb is not on `origin/main` (unmerged branch
`feat/T440-harness-immutability`), and it targets project-local
`.harness/pdg.json`; the factory baseline is refreshed directly with the
canonical builder above. This note is the recorded architecture-update
annotation until T440 lands and the formal record can be attached.

- New package: `factory-monitor` (`kind: module`, v1.0.0, no `packages` override
  in `pdg.factory.config.json`, so its layer is derived).
- New declared runtime edges (from `modules/factory-monitor/manifest.json#requires`):
  `factory-monitor -> factory-core` (`layerLegal: true`) and
  `factory-monitor -> factory-tools` (`layerLegal: false`).
- `factory-monitor` derives layer 3 (longest runtime path via `factory-tools`,
  which itself derives layer 2 through `factory-tools -> factory-adapters`);
  `factory-tools` is pinned to layer 3 by config `layerOverride`. The equal
  layers make `factory-monitor -> factory-tools` the single new
  `layer-inversion` violation recorded in `metrics.violations`
  (`factory-monitor(3) -> factory-tools(3)`).
- The pre-existing `platform` cross-class cycle over the 8 baseline modules is
  unchanged (no runtime-class cycle).
- The violation is recorded, not exempted or suppressed. Resolving it (a config
  `layerOverride` for `factory-monitor` or an explicit `layerExempt` +
  `exemptReason` on the edge) is an architecture change that needs an owner
  approval record; do not hand-edit the baseline/lock - regenerate through the
  builder so the hash lock stays consistent.

## Registry cleanup

`%USERPROFILE%\.config\opencode\orchestration\state\projects.json` (machine
state; `orchestration/state/` is gitignored) carried 4 entries pointing at paths
missing on disk (`skills-to-pay-the-bills`, `harness-audit-sandbox`,
`harness-e2e-sandbox`, `harness-live-verify-sandbox`). They were removed after
saving a `.bak-<timestamp>Z` copy, leaving 11 live entries; the
`scope-config-audit.ps1` SCA012 finding ("registry entry points at missing
directory") is cleared. Registry consumers (`harness.ps1` one-off/board guards,
`factory.ps1`, `project-issue-intake.ps1`) treat the list as a discovery set and
ignore nothing else; re-register a returning path with
`harness.ps1 init -Project <path> -Register`, or restore the backup to revert.
