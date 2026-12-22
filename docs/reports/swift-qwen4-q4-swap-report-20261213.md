# Q4_K_XL pack swap-in - completion report (2026-12-13)

> **Condensed 2026-12-22 (T302, issue #346).** Historical deployment record for
> a retired pack/profile; full download hashes, conversion commands and
> verification logs remain in git history
> (`git log --follow -p -- docs/reports/swift-qwen4-q4-swap-report-20261213.md`).

## Outcome summary

- **Status at 2026-12-13:** COMPLETE — Q4_K_XL pack built from an authenticated
  HF download, hash-verified against LFS records, DFlash2-grafted, served and
  inference-verified after an approved controlled restart; obsolete Q5 artifacts
  removed after validation; pre-change files backed up.
- **Superseded:** this profile and its "default everywhere" state were reversed
  by later model-restoration decisions. Current resident model and worker-model
  routing are authoritative in [`../../OSCAR_STATUS.md`](../../OSCAR_STATUS.md)
  and [`../workflow/worker-model-allocation.md`](../workflow/worker-model-allocation.md).

## Canonical records

- Decisions: `.harness/DECISIONS.md`, [`../DECISIONS.md`](../DECISIONS.md)
- Related history: [`migration-completion-report-20261212.md`](migration-completion-report-20261212.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues
