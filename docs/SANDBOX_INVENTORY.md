# D:\ Sandbox Inventory (2026-12-14)

Inventory only — **nothing moved, archived or deleted** (requires explicit approval).
Classification evidence: directory listing, git/harness markers, last-write times,
reference scan of global config and harness docs (no references found to any sandbox).

> **UPDATE 2026-12-14 (cleanup task, authorised):** the classifications below were
> executed — see "Actions taken" at the bottom of this file. This section is kept as
> the original inventory record.

| Directory | Git | `.harness` | Last write | Classification | Notes |
|---|---|---|---|---|---|
| `D:\orchestration-test-sandbox` | no | no | 2026-12-12 | **Stale sandbox** | Retired multi-model validation-campaign sandbox (see `orchestration\README.md`) |
| `D:\harness-e2e-sandbox` | no | yes | 2026-12-13 | **Stale sandbox** | Harness engine end-to-end test sandbox; full `.harness` state |
| `D:\orchestrate-harness-setup` | no | no | 2026-12-13 | **Stale workspace** | Harness installation workspace; superseded by the 2026-12-13 harness release |
| `D:\swift-qwen4-opt` | no | no | 2026-12-13 | **Stale workspace** | Q4 optimisation workspace; swap completed (see `D:\swift-qwen4-q4-swap-report-20261213.md`) |
| `D:\new-game-project` | yes | yes | 2026-12-13 | **Possibly active** | Git repo with live harness state — confirm with the human before any action |
| `D:\auto-tech-news` | no | no | 2026-12-12 | Not a sandbox | Standalone app project (no git — consider `git init` separately) |
| `D:\Compound-Interest-Calculator` | yes | no | 2026-12-13 | Not a sandbox | App project (git present) |
| `D:\Artist-Alley-Inventory` | yes | no | — | Not a sandbox | App project (git present); config aligned 2026-12-14 |

Related root-level historical reports (candidates for the same archival decision):
`migration-completion-report-20261212.md`, `maintenance-report-20261212.md`,
`swift-qwen4-q4-swap-report-20261213.md`.

## Proposed archival candidates (pending approval)

1. `orchestration-test-sandbox`, `harness-e2e-sandbox`, `orchestrate-harness-setup`,
   `swift-qwen4-opt` → move to `C:\Users\Blu\.config\opencode\backups\sandboxes-20261214\`
   (or delete if the human confirms they hold no value).
2. The three root-level reports → move into this repository's `docs/reports/`
   (they document infrastructure changes relevant to the harness).
3. `new-game-project` → leave untouched until the human confirms status.

No dependencies or references to any sandbox were found in the global OpenCode
configuration, harness docs, or agent definitions.

## Actions taken (2026-12-14 cleanup task)

**Archived into `docs/reports/`** (completion reports documenting infrastructure history):
`maintenance-report-20261212.md`, `migration-completion-report-20261212.md`,
`swift-qwen4-q4-swap-report-20261213.md`, `IMPLEMENTATION-REPORT.md` (original harness
build), `swift-qwen4-opt\REPORT.md` → `swift-qwen4-opt-report-20261213.md`.

**Deleted** (obsolete prompts / scratch / stale sandboxes; verified superseded or merged):
- `D:\orchestration-test-sandbox\` — retired multi-model campaign sandbox (history preserved in `orchestration\README.md` + `state\` records).
- `D:\swift-qwen4-opt\` (remainder) — completed Q4 benchmark scratch; report archived.
- `D:\orchestrate-harness-setup\` — `harness-update.md` (task completed, work in repo), `add-vice-layer.md` (byte-identical duplicate of `docs/features/vice-orchestrator.md`, commit a3906bc), `IMPLEMENTATION-REPORT.md` (archived).
- `D:\opencode-harness.worktrees\` — three stale implementer worktrees; all branches merged into main and deleted; `git worktree prune` run.

**Retained (deviation from "stale" classification, justified):**
- `D:\harness-e2e-sandbox\` — kept as the standing end-to-end regression asset for the
  engine (used by verifier runs; 4/4 baseline). Not a prompt artefact.
- `D:\new-game-project\` — active git project; untouched pending human confirmation.
- `D:\auto-tech-news\prompt.txt` — completion status unverifiable (no project artefacts
  found); kept as REVIEW, not deleted.
- App projects (`Artist-Alley-Inventory`, `Compound-Interest-Calculator`,
  `skills-to-pay-the-bills`), `tools\`, `Basalt-Ada.lnk` — active assets, untouched.