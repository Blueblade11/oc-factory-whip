# Agent session garbage collection

Automatically cleans up **finished (child/subagent) agent sessions** older than a
configurable age (default 24 h). Top-level sessions, sessions backed by a running
job, and sessions younger than the threshold are never deleted.

## What is deleted

- Rows in `session_v2` where `parent_id IS NOT NULL` (child/subagent sessions only).
- `time_updated` older than `now - max_age_hours`.
- No job with `status='running'` references the session via `session_id` or
  `child_session_id`.
- When `--project` is given, only sessions whose project.worktree matches.

Deletion is performed through the OpenCode CLI (`opencode session delete <id>`),
which also removes child sessions. Raw DB deletes are never performed.

## What is never deleted

- Top-level sessions (`parent_id IS NULL`).
- Sessions with a running job (session_id or child_session_id match).
- Sessions younger than the threshold.
- Sessions in other projects when `--project` is used.

## "Finished" definition

A subagent session is considered finished when no job row with `status='running'`
references it. The job table is the reliable active indicator; there is no
separate "finished" flag on session_v2.

## Schema notes

- `session_v2(id, project_id, parent_id, time_updated, ...)` — timestamps are
  epoch milliseconds.
- `project(id, worktree, ...)` — worktree is a forward-slash path.
- `job(id, session_id, child_session_id, status, ...)` — `status='running'`
  means active.

## Usage

Dry-run (default, no deletions):

```
python D:\oc-factory-whip\tools\agent-session-gc.py --max-age-hours 24
```

Apply:

```
python D:\oc-factory-whip\tools\agent-session-gc.py --apply
```

Project-scoped:

```
python D:\oc-factory-whip\tools\agent-session-gc.py --apply --project D:/oc-factory-whip
```

Custom age / now (for testing):

```
python D:\oc-factory-whip\tools\agent-session-gc.py --max-age-hours 48 --now 2026-12-18T00:00:00Z
```

## Fail-closed behavior

Missing/unreadable/corrupt DB, missing expected tables/columns, or a locked DB
result in a JSON error and non-zero exit code with no deletions.

## Scheduling (deployment step after merge)

Periodic auto-run via OpenCode automation (cron), e.g. every 6 hours:

```
15 */6 * * *
```

Scheduled shell command:

```
C:\Users\Blu\AppData\Local\Programs\Python\Python312\python.exe D:\oc-factory-whip\tools\agent-session-gc.py --apply
```

## Limitations

- One CLI delete call per session; can be slow for large backlogs.
- Only considers the local OpenCode SQLite store; no retention across other clients.
- Project matching is path-string based (normalized separators/case).
- Does not delete top-level sessions or running sessions.