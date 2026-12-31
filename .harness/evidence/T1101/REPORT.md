# T1101 — Owner decision: pruning residual child (subagent) sessions that record `vercel`

**Read-only inventory complete. No mutations performed.** No sessions were
interrupted or terminated, no API/CLI writes were issued, no SQLite writes were
made, and no inference was called.

- **Task / issue:** T1101 (#1077)
- **Snapshot:** `2026-12-31T12:03:22Z` (`now_ms` 1798718602580)
- **Source:** `%USERPROFILE%/.local/share/opencode/opencode.db` (OpenCode v2
  schema, table `session_v2`), opened strictly with
  `file:...?mode=ro` + `PRAGMA query_only=ON` via Python stdlib `sqlite3`
- **Classification rule:** `active_now = time_idle IS NULL OR time_busy >
  COALESCE(time_idle, 0)`; last activity = `max(time_created, time_updated,
  time_busy, time_idle)`; **stale** = not active now and last activity
  >= 24 h ago; **live** = active now or activity < 24 h ago.
- **Evidence artifacts (this folder):**
  - `child-session-inventory.py` — deterministic read-only inventory script
  - `inventory.json` — full snapshot output (per-session residual rows included)
  - `dry-run-gc-plan.py` — zero-mutation, no-DB, no-API dry-run GC planner
  - `dry-run-gc-plan.json` — plan over the stale residual rows
  - `REPORT.md` — this decision document

## Fresh counts (owner requested: residual child `vercel` count)

**Counts drift** because `opencode.db` is live: new child sessions are being
dispatched continuously while this snapshot was taken. Re-running
`child-session-inventory.py` advances the snapshot; quote the snapshot time
alongside any count.

| Metric | Count |
| --- | ---: |
| Total sessions (`session_v2`) | 3,117 |
| All child sessions (`parent_id` non-empty) | 2,816 |
| **Non-archived child sessions** | **2,816** |
| Archived child sessions | 0 |
| Non-archived root sessions | 267 |
| Archived root sessions | 34 |
| **Residual child sessions recording `vercel`** | **359** |
| — live (active now or activity < 24 h) | **123** |
| — stale (finished, activity >= 24 h) | **236** |
| — active now (unfinished) | 9 |

**Residual count vs. handover:** the 2026-12-30 handover reported 236
non-archived child sessions recording `vercel` (72 touched in the previous
24 h). At this fresh snapshot the residual total is **359**, with **123** live /
touched within 24 h and **236** now stale (>24 h). The equal "236" is the stale
slice of the current 359, not the original total; the increase reflects new
`vercel` child dispatches in the intervening period.

### Residual child `vercel` breakdown (359)

- **By provider (all 2,816 non-archived children):** `opencode-go` 1,904,
  `commandcode` 494, **`vercel` 359**, `basalt` 31, `llama-local` 11,
  `opencode` 8, none 9.
- **By agent:** implementer 209, verifier 101, general 32, explore 14,
  documenter 3.
- **By idle outcome:** succeeded 330, failed 11, interrupted 9, none 9.
- **By last-activity bucket:** active now 9, <1 h 8, 1–6 h 56, 6–24 h 50,
  24–72 h 205, 3–7 d 31, >7 d 0. Touched within: 1 h 17, 6 h 73, 12 h 123,
  24 h 123, 48 h 195, 72 h 328, 7 d 359.
- **By project worktree:** `oc-factory-whip` 246, `new-game-project` 61,
  `pixel-mascots` 20, `knowledge-base` 18, `Basalt-Ada` 8, `personal-audit` 3,
  `E:/_audit` 2, `d2f-cutover` 1.

### All non-archived child sessions, stale vs live

| Classification | Count |
| --- | ---: |
| Live | 400 |
| Stale (>24 h) | 2,416 |
| Active now (unfinished) | 11 |

Stale-by-provider: `opencode-go` 1,827, `commandcode` 328, `vercel` 236,
`llama-local` 11, `opencode` 8, `basalt` 6.

## Dry-run GC plan (no mutations)

`dry-run-gc-plan.py` consumes `inventory.json` only: it does **not** open
`opencode.db`, call the OpenCode API/CLI, spawn a process, or offer an
`--apply` switch.

| Plan bucket | Count |
| --- | ---: |
| Considered residual child `vercel` sessions | 359 |
| `keep_live` (active or < 24 h) | 123 |
| `gc_delete_candidates` (stale finished) | 236 |
| `review_nested` (stale child whose parent is also in residual set) | 0 |

## Recommendation

**Recommended: do not rewrite historical `session_v2.model` rows; address
forward routing and optional retention separately.**

1. **Preserve history (recommended).** The stored `model` field records which
   provider actually executed the session. Rewriting it to
   `commandcode/deepseek/deepseek-v4.1-flash` would falsify spend/usage
   attribution in an audit trail and is not needed to change future dispatch.
   If the goal is to stop spending on `vercel` for child work, change the
   model-selector/routing policy for new child dispatches; that is a separate
   configuration change from this historical inventory.
2. **If owner wants cleanup of stale children (optional, needs approval).**
   The 236 stale residual children are all finished/terminal and older than
   24 h. The existing API-based `tools/agent-session-gc.py` already implements
   this tier (delete finished child sessions idle >= 24 h) with active/pending
   protections and dry-run default. Any real deletion must be a separate,
   explicitly owner-approved run of that tool (never direct SQLite writes).
   Note the server cascades deletion to child sessions, and the same run would
   also target non-vercel stale children unless scoped.
3. **If owner still wants historical relabelling.** That is not a GC action
   and is **not** recommended. If explicitly directed later, it requires a
   separate tool + tests + backup of `opencode.db` and a quiesced target set
   (exclude active sessions), preserving the original value in an audit
   manifest. This read-only task performed none of it.
4. **`model.json` favourites:** the stale `vercel` pin referenced in #1077 is
   outside this worktree inventory; no `model.json` was present in the repo or
   standard config paths searched, so favourites state is not reported here.
   Track/prune it as a separate config edit.

**Decision requested from owner:** approve Option 1 (leave history intact;
change future routing if desired) and, separately, approve or decline Option 2
(GC of stale child sessions via `agent-session-gc.py --apply`).

## Reproduce

```powershell
python .harness/evidence/T1101/child-session-inventory.py --out .harness/evidence/T1101/inventory.json
python .harness/evidence/T1101/dry-run-gc-plan.py --inventory .harness/evidence/T1101/inventory.json --out .harness/evidence/T1101/dry-run-gc-plan.json
```

Both scripts are deterministic for a fixed database snapshot and `--now`
(optional `--now` accepts ISO8601 UTC or epoch ms; `--stale-hours` defaults to
24). Neither script contains any mutation path.
