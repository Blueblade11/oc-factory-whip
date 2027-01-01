# T1193 - deterministic board <-> GitHub status reconciliation audit (D-246/T538)

- **Task:** T1193 - board <-> GitHub issue-state reconciliation audit on the current
  `.harness/tasks.json`, excluding the 3 intentional historical blocks
  `T125` / `T548` / `T930`.
- **Date:** 2026-12-31.
- **Board snapshot:** live `.harness/tasks.json` read-only snapshot,
  `updatedAt = 2026-12-31T12:40:53.7837539Z` (831 tasks). No board/journal edits
  were made.
- **GitHub state:** live `gh api --paginate` issue reads at ~2026-12-31T14:15Z:
  `Blueblade11/oc-factory-whip` = 829 non-PR issues; `Blueblade11/opencode-config`
  = 2 non-PR issues.
- **Prior proof tables cited:** `.harness/evidence/T1131/supersession-proof-table.md`
  and `.harness/evidence/T1132/proof-table.md` (read-only snapshots; verdicts
  reused below).
- **Outcome:** **0 non-excluded GH-closed / local-Blocked divergences.** The only
  3 GH-closed / local-Blocked tasks are the excluded intentional historical blocks
  `T125` (#248), `T548` (#513), `T930` (#857). Two adjacent GH-closed /
  local-Ready divergences (`T1110` #1086, `T1142` #996) are outside the
  Completed/Blocked wording but are flagged below because the engine
  `Sync-FromGitHub` condition (`closed` and local status `!= Completed`) would
  report them.

## 1. Method (deterministic, read-only)

1. Read a read-only snapshot of live `.harness/tasks.json` (never modified the
   live board or journal).
2. Resolve each task's issue using the same rules as engine
   `Resolve-TaskIssueNumber`: positive numeric `issue` field first, otherwise
   description regex `Issue: [owner/repo]#N`. Repo = task `issueRepo` else the
   tracker default `Blueblade11/oc-factory-whip`. This maps **403 of 831 tasks**
   (397 unique issue numbers; includes the 2 description-only tasks `T592`/`T595`
   and 1 `opencode-config` task `T984`).
3. Read live issue states with
   `gh api --paginate "repos/<repo>/issues?state=all&per_page=100"` and join on
   issue number.
4. Apply the engine `Sync-FromGitHub` closed-issue divergence rule: GH issue
   **CLOSED** while local status is **not Completed** (`modules/factory-core/engine/harness.ps1`,
   `Sync-FromGitHub`). Classify by local status (`Blocked` / `Completed` / other).

## 2. Exact counts

### 2.1 Issue-mapped tasks: local status x GH issue state

| Local status | GH CLOSED | GH OPEN | Total |
|---|---:|---:|---:|
| Assigned | 0 | 3 | 3 |
| Blocked | 3 | 14 | 17 |
| Completed | 117 | 193 | 310 |
| Failed | 0 | 36 | 36 |
| Pending | 0 | 4 | 4 |
| Ready | 2 | 30 | 32 |
| Verified | 0 | 1 | 1 |
| **Total** | **122** | **281** | **403** |

- Issue-mapped tasks with a GH-closed issue: **122**.
  - local **Completed**: **117** - aligned, no divergence
    (full per-task list: `closed-completed-aligned.tsv`, 117 rows).
  - local **Blocked**: **3** - all 3 are the excluded intentional historical
    blocks; **0 non-excluded**.
  - local **Ready**: **2** - adjacent divergences outside the Completed/Blocked
    wording (section 4).
  - other local statuses: **0**.
- **Requested scope (local Completed/Blocked vs GH-closed):** 120 tasks
  (117 Completed-aligned + 3 Blocked-excluded); **0 non-excluded divergences**.
- 397 unique issues: shared issue links are `#513` (T547/T548/T549), `#857`
  (T930/T939), `#996` (T1024/T1142), `#1134` (T1131/T1132), `#955`
  (T989/T1102).

## 3. Per-task verdicts - excluded intentional historical blocks (3)

All 3 are GH **CLOSED** (`state_reason = completed`) + local **Blocked**; excluded
from divergence findings per the task brief. No action.

| Task | Issue | GH issue state (closedAt) | Local | Verdict / proof citation |
|---|---|---|---|---|
| T125 | #248 | CLOSED completed 2026-12-19T09:07:55Z | Blocked | **EXCLUDED intentional historical block** (brief). T1132 `.harness/evidence/T1132/proof-table.md` row T125 records proof as *completed with proof (superseded)*: attempt 3/3 verify-fail stage 5, superseded by T130 (#254) Completed, evidence `.harness/evidence/T125/` + `T130/` retained. Current board `blockReason`: "Audit 2026-12-21: attempt limit 3/3 verify-fail; superseded by T130-T133; evidence .harness/evidence/T125/ retained". No action. |
| T548 | #513 | CLOSED completed 2026-12-26T12:19:00Z | Blocked | **EXCLUDED intentional historical block** (brief). T1131 `.harness/evidence/T1131/supersession-proof-table.md` row T548: work completed via split T578+T579, PR #737 merge `12f232c79ddc8cbc03dc10ff59268a236a362bc9` (ancestor of origin/main); T1132 row T548: **KEEP Blocked** at attempt limit 3/3 (round-3 stage-1 fail on head `7829730`), recorded blockReason points at the split. Current board `blockReason` cites PR #737 `12f232c` and T1131. No action. |
| T930 | #857 | CLOSED completed 2026-12-27T09:21:11Z | Blocked | **EXCLUDED intentional historical block** (brief). T1131 row T930 + T1132 row T930: **KEEP Blocked** (historical record; own output defective, verify-fail stages 5/6 at attempt 3/3); canonical owner of #857 is T939 Completed/Verified (PR #877 merge `6df82b93fafbf983c30922c267a193123af84554`, fix `2f750f8`). Current board `blockReason`: "Superseded by T939 (Completed, verified stages 1,2,3,5,6)...". No action. |

## 4. Adjacent GH-closed / local-not-Completed divergences (2, outside Completed/Blocked wording)

These two are local **Ready**, so not in the brief's "local Completed/Blocked vs
GH-closed" wording, but they satisfy the engine `Sync-FromGitHub` closed-issue
divergence rule (`GH closed` and `local != Completed`). Both have merged PR proof
and should be closed out by the orchestrator with proof (or a recorded reason).

| Task | Issue | GH issue state (closedAt) | Local | Proof citation / verdict |
|---|---|---|---|---|
| T1110 | #1086 | CLOSED completed 2026-12-31T10:53:38Z | Ready | **DIVERGENCE (adjacent)** - PR #1179 "T1110(#1086): model/config drift guard regressions (D-233/234/237/242/247)" MERGED 2026-12-31T10:53:37Z, merge commit `87127189d16765448594ad6b5a06fb8de257f50e` (ancestor of `HEAD` d6bbd2db, `git merge-base --is-ancestor` exit 0), `Closes #1086`. **Verdict: recommend complete T1110 with merge proof** (or record explicit reason). |
| T1142 | #996 | CLOSED completed 2026-12-31T11:55:26Z | Ready | **DIVERGENCE (adjacent)** - PR #1185 "T1142(#996): deterministic UTF-8 BOM preflight guard + BOM-safe writer contract" MERGED 2026-12-31T11:55:25Z, merge commit `28c3dc5ae733f2bc704168b63b5a3c7410b2630a` (ancestor of `HEAD` d6bbd2db, exit 0), `Closes #996 recurrence`. Note #996 is shared with T1024 (local Completed, aligned). **Verdict: recommend complete T1142 with merge proof** (or record explicit reason). |

## 5. Prior-round completions confirmed aligned

The following prior-round divergences are now local **Completed** + GH **CLOSED**
(verified in section 2, rows in `closed-completed-aligned.tsv`; no action):

- T1131 round 1 (non-excluded): `T434` #534, `T435` #535, `T496` #627,
  `T555` #730. (T548/T930 remain the excluded blocks above.)
- T1132 round 2 (non-excluded): `I66F` #66, `T218` #299, `D002` #313,
  `T404` #496, `T412` #519, `T415` #522, `T418` #525. (T125 remains the excluded
  block above.)
- Shared-issue Completed tasks: `T547`/`T549` #513, `T939` #857, `T1024` #996.

## 6. Context - not GH-closed divergences

- **GH OPEN / local Blocked: 14** - `T454`#564, `T455`#567, `T468`#594,
  `T470`#596, `T473`#599, `T475`#601, `T476`#602, `T477`#603, `T478`#604,
  `T479`#605, `T480`#606, `T481`#607, `T904`#814, `Y003`#7. Not divergences
  (GH open). T455/T904 were recorded no-action in T1132.
- **GH OPEN / local Completed: 193** - not GH-closed divergences; investigation
  issues are intentionally not auto-closed by the harness. Not individually
  audited here (out of scope for GH-closed reconciliation).

## 7. Reproduction note

The live `.harness/tasks.json` snapshot and the two prior proof tables were read
only; snapshots are not committed. The full aligned per-task list is
`closed-completed-aligned.tsv` in this directory (117 rows). Deterministic
inputs: board snapshot `updatedAt = 2026-12-31T12:40:53.7837539Z`; live issue
state fetch ~2026-12-31T14:15Z (repo `Blueblade11/oc-factory-whip`, 829 non-PR
issues; `Blueblade11/opencode-config`, 2 non-PR issues).
