# Basalt-Ada migration - completion report (2026-12-12)

> **Condensed 2026-12-22 (T302, issue #346).** Historical deployment record;
> this stack was superseded by later model-restoration decisions. Full hashes,
> deletion batches and restart logs remain in git history
> (`git log --follow -p -- docs/reports/migration-completion-report-20261212.md`).
> Canonical records were not modified.

## Outcome summary

- **Status at 2026-12-12:** COMPLETE — offline validation, one controlled
  restart, and post-restart runtime validation passed. Qwen3.5-4B was
  investigated, verified and skipped per owner decision.
- **Removed:** per-user legacy Ollama install/model cache and the legacy VS Code
  Continue extension (~7.3 GB + ~229.8 MB reclaimed); user PATH entry removed;
  VS Code left intact. Backups: `~/.config/opencode/backups/migration-20261212/`.
- **Built/verified:** multi-profile Basalt-Ada packs with tensor-level integrity
  verification (1022/1022 tensors, 0 differences) and `/v1/models` checks;
  swap tests confirmed single residency and inference on both profiles.
- **Operator approvals (recorded):** controlled restart, two-phase deletions,
  and deletion of the old backup pack; provenance preserved via HF cache
  metadata and LFS SHA-256 records.
- **Superseded:** profile names and live defaults from this date are no longer
  authoritative; see [`../../OSCAR_STATUS.md`](../../OSCAR_STATUS.md),
  [`../../INSTALLATION.md`](../../INSTALLATION.md) and canonical decisions for
  the current resident model and rollout rules.

## Canonical records

- Decisions: `.harness/DECISIONS.md`, [`../DECISIONS.md`](../DECISIONS.md)
- Installation/backup procedure: [`../../INSTALLATION.md`](../../INSTALLATION.md),
  [`../../BACKUP_AND_RECOVERY.md`](../../BACKUP_AND_RECOVERY.md)
- Issues/PRs: https://github.com/Blueblade11/oc-factory-whip/issues
