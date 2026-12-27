# Agent session garbage collection (two-tier retention)

Retention for OpenCode V2 sessions, driven entirely through the OpenCode CLI
API (`opencode api ...`) — the SQLite store is never read. Policy approved by
the owner on 2026-12-18:

| Tier | Target | Action | Default threshold |
| ---- | ------ | ------ | ----------------- |
| 1 | finished child (subagent) sessions | **delete** | idle >= 24 h |
| 2 | top-level (root) sessions | **archive** (reversible) | idle >= 7 days |
| 3 | archived sessions | **delete** (purge) | disabled |

Top-level sessions are never auto-deleted by tiers 1–2: archiving is
reversible (`PATCH /api/session/{id}` with `{"archived": false}`), and the
optional purge is off by default.

Tier precedence: each session is handled by exactly one tier per run —
archived **child** sessions still fall under Tier 1 (delete), so Tier 3 purge
applies to archived top-level sessions (or archived sessions not already
handled by Tier 1).

## Selection (API-based)

The tool lists every session by paginating
`GET /api/session` (`--param limit=200 --param order=asc`, following
`cursor.next`), then classifies each session:

- **Active** (skipped in every tier): the session id is a key of
  `GET /api/session/active` (the server's authoritative running set), or
  `time.busy` is present and greater than `time.idle` (a run in progress).
- **Child** (`parentID` present): idle-since is `time.idle`, falling back to
  `time.updated`. If `now - idle_since >= --max-age-hours` it is a tier-1
  candidate.
- **Root, not archived** (`parentID` absent/null, no `time.archived`): if
  `--root-archive-days > 0` and `now - idle_since >= threshold` it is a tier-2
  candidate.
- **Archived** (`time.archived` present): tier-2 never touches these. Only when
  `--purge-archived-days > 0` and `now - time.archived >= threshold` is it a
  tier-3 purge candidate.
- **Project filter** (`--project DIR`): `GET /api/project` (a bare JSON array of
  `{id, canonical, ...}`) is normalized (case-insensitive, `\` == `/`, trailing
  slash stripped) and matched against `canonical`; sessions whose `projectID`
  is not one of the matching ids are skipped. If nothing matches, the run fails
  closed (error JSON, non-zero exit, no mutations).

Each candidate that passes the age/active checks is then tested for pending
user input via `GET /api/session/{id}/inbox`, `/form` and `/permission`. Any
non-empty `data` array means the session is waiting on the user → skipped.

## Safety rules

- Active sessions (server active set, or `busy > idle`) are never mutated; the
  active set is refreshed once more immediately before mutations.
- Sessions waiting on user input (inbox / form / permission) are never
  mutated.
- Children younger than 24 h and roots younger than 7 days are skipped.
- Already-archived roots are not re-archived and are not deleted unless purge
  is explicitly enabled.
- A session is mutated at most once per run.
- A failed pending-input check is an error for that session: it is not
  mutated, the error is recorded, and the rest of the run continues.

## Usage

Dry-run (default; computes and reports the plan, performs no mutations):

```
python tools/agent-session-gc.py
```

Apply (the production automation command):

```
python tools/agent-session-gc.py --apply
```

Options:

| Flag | Default | Meaning |
| ---- | ------- | ------- |
| `--opencode PATH` | resolved from PATH / `OPENCODE_BIN` / `~/.opencode/bin` | opencode executable; `.py` runs via `sys.executable`, `.bat`/`.cmd` via `cmd /c` |
| `--apply` | off | perform mutations (PATCH archive / DELETE) |
| `--now ISO-OR-EPOCH_MS` | now | evaluate ages at a fixed time |
| `--max-age-hours FLOAT` | `24.0` | tier 1 child delete threshold |
| `--root-archive-days FLOAT` | `7.0` | tier 2 root archive threshold; `0` disables |
| `--purge-archived-days FLOAT` | `0.0` | tier 3 archived purge threshold; `0` disables |
| `--project DIR` | none | restrict to one project |
| `--json` | off | accepted for compatibility; output is always JSON |

Examples:

```
python tools/agent-session-gc.py --project .
python tools/agent-session-gc.py --purge-archived-days 90 --apply
python tools/agent-session-gc.py --now 2026-12-18T00:00:00Z --max-age-hours 48
```

## Output

A single JSON object on stdout: `apply`, `max_age_hours`, `root_archive_days`,
`purge_archived_days`, `now_ms`, `considered`, `eligible_children`,
`eligible_roots`, `eligible_purge`, `deleted`, `archived`, `purged`,
`skipped_running`, `skipped_young`, `skipped_pending`, `skipped_project`,
`skipped_already_archived`, `errors`.

Exit codes: `0` success; `1` one or more per-session errors (pending check or
mutation failure) while other sessions were still processed; `2` fail-closed
(listing/active/project resolution failure, unknown project, or invalid
`--now`) with no mutations.

## Fail-closed behavior

If the session listing, the active set or project resolution cannot be read
(non-zero CLI exit, unparseable JSON, unexpected shape), the tool prints error
JSON and exits 2 without mutating anything. If the pre-mutation active-set
refresh fails, the run also aborts before mutating. Per-session pending-check
or mutation failures are recorded in `errors` and produce exit 1.

## Scheduling (deployment)

The weekly OpenCode automation (cron ``0 3 * * 0`` UTC - Sundays 03:00 UTC; automation name "Weekly stale-session GC (sessions idle >7d; 1/week)") invokes a deployment-local wrapper script
(`<deployment dir>/agent-session-gc/run-gc.ps1`; the exact location is defined
by the host deployment, not by this tool), which runs:

```
python tools/agent-session-gc.py --apply
```

The wrapper command is unchanged: with the new defaults it deletes idle
finished child sessions, archives idle top-level sessions, and does not purge
archived sessions.

## Tests

`tools/agent-session-gc-tests.py` is hermetic (stdlib only): it drives the tool
with a fake `opencode` shim over a JSON fixture (paginated sessions, active set,
pending input, projects) and asserts selection, skips, mutation calls, exit
codes and failure handling. It also covers the portable executable resolution
order (explicit `--opencode` > `OPENCODE_BIN` > PATH > `~/.opencode/bin`, fail
closed when nothing resolves) and checks that the tool carries no hardcoded
host path. No real service or database is touched.

```
python tools/agent-session-gc-tests.py
```

## Limitations

- Archiving is reversible but hides the session from the normal list; restore
  with `opencode api patch /api/session/{id} -d '{"archived":false}'`.
- One CLI process per mutation (and per pending-input check); can be slow for
  large backlogs.
- Depends on the OpenCode CLI/API being reachable and on the documented
  endpoint shapes; any failure fails closed.
- Deleting a session also deletes its child sessions (server behavior).
- Project matching is path-string based (normalized separators/case).
