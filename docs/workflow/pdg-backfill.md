# PDG backfill: per-project config prerequisite and factory baseline refresh

On-demand reference for backfilling the Package Dependency Graph (PDG) after the
read-only audit in T444 (issue #823). Canonical links: issue #1053 (T1077),
umbrella #537, T439 #819 (audit tool), T440 #820 (immutability +
`architecture-update`), T443 #1012 (`docs/workflow/package-dependency-graph.md`,
unmerged), T445 #583 (builder/baseline). Independent audit reproduction is
T1091 (`docs/reports/2026-12-30-pdg-backfill-audit.md`). Enforcement/refusal
posture is still an open owner decision (T434); everything here is report-only.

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
0 edges for all 11 existing projects under default discovery; T1091
re-confirmed that every existing registered project has no PDG artefacts and
that default discovery yields an empty graph for all of them - the config file
above is therefore the missing prerequisite for every project backfill.

## Factory baseline refresh (T1077, #1053)

The factory tree has 9 `modules/*/manifest.json` (`factory-monitor` v1.0.0 was
added after the Dec 23 baseline was built from 8 modules). The shipped
`orchestration/harness/pdg.factory.config.json` was updated first:

- `factory-monitor` added as an explicit module package at layer 4
  ("Interfaces & content", `layerOverride: true`), alongside `factory-commands`
  and `factory-skills`.
- Stale config versions synced to the module manifests (`factory-core`
  2.2.9, `factory-adapters` 0.1.0, `factory-skills` 1.1.0; `factory-monitor`
  1.0.0).

Then the baseline and lock were regenerated with the canonical builder:

```powershell
pwsh tools/pdg-build.ps1 baseline -RepoRoot . `
  -ConfigPath orchestration/harness/pdg.factory.config.json `
  -BaselineOut orchestration/harness/pdg.baseline.json `
  -LockOut orchestration/harness/pdg.baseline.lock.json `
  -Now 2026-12-31T00:00:00Z -Force
```

Result confirmed by the builder: 14 packages, 21 edges, 0 violations, 1
pre-existing `platform` cross-class cycle, `bodySha256`
`818D07334CE92070D9DDB0DA860D213E4F4B77A81A789B734561FFF0714AC9C2`,
`sourceRevision` `730b48f3`; the lock pins the same hash (`bodySha256` =
`baselineSha256`, `lockedAt` `2026-12-31T00:00:00Z`).

### Architecture-update annotation

The T440 `architecture-update` verb is not on `origin/main` (unmerged branch
`feat/T440-harness-immutability`), and it targets project-local
`.harness/pdg.json`; the factory baseline is refreshed directly with the
canonical builder above. This note is the recorded architecture-update
annotation until T440 lands and the formal record can be attached.

- New package: `factory-monitor` (`kind: module`, v1.0.0), pinned to layer 4 in
  `pdg.factory.config.json` (`layerOverride: true`).
- New declared runtime edges (from `modules/factory-monitor/manifest.json#requires`):
  `factory-monitor -> factory-core` (`layer 4 -> 1`, `layerLegal: true`) and
  `factory-monitor -> factory-tools` (`layer 4 -> 3`, `layerLegal: true`).
- Placing the read-only monitor dashboard with the other interface/content
  packages (commands/skills/shims/tests) resolves the `layer-inversion`
  (`factory-monitor(3) -> factory-tools(3)`) that an unpinned derivation
  produced: `factory-monitor` otherwise derives layer 3 through
  `factory-tools`, which itself is pinned to layer 3 by config.
- The pre-existing `platform` cross-class cycle over the baseline modules is
  unchanged (no runtime-class cycle).
- Do not hand-edit the baseline or lock; regenerate through the builder so the
  hash lock stays consistent. `tools/pdg-build-tests.ps1` guards the checked-in
  baseline against a factory-config rebuild (zero layer-inversion violations,
  manifest versions in sync).

## Registry cleanup

`%USERPROFILE%\.config\opencode\orchestration\state\projects.json` (machine
state; `orchestration/state/` is gitignored) carried 4 entries pointing at paths
missing on disk (`skills-to-pay-the-bills`, `harness-audit-sandbox`,
`harness-e2e-sandbox`, `harness-live-verify-sandbox`). They were removed after
saving a `.bak-<timestamp>Z` copy, leaving 12 live entries, all of which exist
on disk (`scrap-royale` and `knowledge-base` were registered afterwards); the
`scope-config-audit.ps1` SCA012 finding ("registry entry points at missing
directory") is cleared. Registry consumers (`harness.ps1` one-off/board guards,
`factory.ps1`, `project-issue-intake.ps1`) treat the list as a discovery set and
ignore nothing else; re-register a returning path with
`harness.ps1 init -Project <path> -Register`, or restore the backup to revert.
