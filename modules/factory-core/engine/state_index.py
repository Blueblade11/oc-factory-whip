#!/usr/bin/env python3
# state_index.py - SQLite state index and hash-guarded dual-write mirror for the
# harness board.
#
# Phase 1 (T317/#373): read-only index build (.harness/state.index.db) exported
# from the authoritative legacy files (tasks.json + journal.jsonl).
# Phase 2 (T325/#389): .harness/state.db is maintained as a SECOND write target
# on every harness mutation. tasks.json + journal.jsonl stay AUTHORITATIVE for
# every reader: the mirror is synced after each legacy write and re-validated
# against the legacy files on every sync (fail closed on divergence).
#
# Modes (--mode):
#   build (default)  full import into a temp DB, validate, atomic rename
#                    (state-index / migrate)
#   check            full import + validation, temp DB removed (migrate -Check)
#   sync             incremental mirror reconcile with a hash guard (dual-write)
#   guard            verify the mirror still matches the legacy files; no writes
#
# Exit codes: 0 success, 1 validation/parity failure, 2 unreadable/missing input,
#             3 hash-guard divergence (legacy files changed behind the mirror).
#
# Python stdlib only (sqlite3, json, hashlib). Invoked by harness.ps1.

import argparse
import datetime
import hashlib
import json
import os
import re
import sqlite3
import sys

SCHEMA_VERSION = 3

DDL = r"""
PRAGMA journal_mode = WAL;
PRAGMA synchronous = FULL;
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 10000;
PRAGMA temp_store = MEMORY;
PRAGMA trusted_schema = OFF;

CREATE TABLE schema_migrations (
  version     INTEGER PRIMARY KEY,
  applied_at  TEXT NOT NULL,
  description TEXT NOT NULL
) STRICT;

CREATE TABLE board_meta (
  key   TEXT PRIMARY KEY,
  value TEXT
) STRICT;

CREATE TABLE tasks (
  id                TEXT PRIMARY KEY,
  title             TEXT NOT NULL,
  description       TEXT NOT NULL DEFAULT '',
  outcome           TEXT NOT NULL DEFAULT '',
  accept            TEXT NOT NULL DEFAULT '',
  agent             TEXT NOT NULL DEFAULT 'implementer',
  priority          INTEGER NOT NULL DEFAULT 5,
  status            TEXT NOT NULL CHECK (status IN
                      ('Pending','Ready','Assigned','InProgress','AwaitingVerification',
                       'Verified','Completed','Blocked','Failed')),
  attempts          INTEGER NOT NULL DEFAULT 0,
  max_attempts      INTEGER NOT NULL DEFAULT 3,
  paused            INTEGER NOT NULL DEFAULT 0 CHECK (paused IN (0,1)),
  block_reason      TEXT,
  notes             TEXT,
  corrective_of     TEXT REFERENCES tasks(id),
  task_kind         TEXT,
  assigned_agent    TEXT,
  agent_slot        TEXT,
  claimed_at        TEXT,
  session_id        TEXT,
  host              TEXT,
  worker_pid        INTEGER,
  worker_pid_start  TEXT,
  impl_done_at      TEXT,
  failed_at         TEXT,
  last_failure_kind TEXT,
  failure_reason    TEXT,
  root_cause        TEXT,
  reaped_at         TEXT,
  created_at        TEXT NOT NULL,
  updated_at        TEXT NOT NULL
) STRICT;

CREATE TABLE task_deps (
  task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
  dep_id  TEXT NOT NULL,
  PRIMARY KEY (task_id, dep_id)
) STRICT;

CREATE TABLE task_files (
  task_id    TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
  path       TEXT NOT NULL,
  normalized TEXT NOT NULL,
  PRIMARY KEY (task_id, path)
) STRICT;

CREATE TABLE task_verify_stages (
  task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
  stage   INTEGER NOT NULL CHECK (stage BETWEEN 1 AND 6),
  PRIMARY KEY (task_id, stage)
) STRICT;

CREATE TABLE task_receipt_ops (
  task_id         TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
  ordinal         INTEGER NOT NULL,
  name            TEXT NOT NULL,
  verify_required INTEGER NOT NULL DEFAULT 0 CHECK (verify_required IN (0,1)),
  artifacts_json  TEXT NOT NULL DEFAULT '[]',
  raw             TEXT NOT NULL DEFAULT '',
  PRIMARY KEY (task_id, ordinal),
  UNIQUE (task_id, name)
) STRICT;

CREATE TABLE handoffs (
  task_id      TEXT PRIMARY KEY REFERENCES tasks(id) ON DELETE CASCADE,
  files        TEXT,
  commands     TEXT,
  tests        TEXT,
  failures     TEXT,
  assumptions  TEXT,
  verify_needs TEXT,
  branch       TEXT,
  commit_hash  TEXT,
  receipts     TEXT,
  at           TEXT
) STRICT;

CREATE TABLE task_usage (
  task_id TEXT PRIMARY KEY REFERENCES tasks(id) ON DELETE CASCADE,
  tokens  TEXT,
  raw     TEXT,
  at      TEXT
) STRICT;

CREATE TABLE deliverables (
  task_id TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
  ref     TEXT NOT NULL,
  PRIMARY KEY (task_id, ref)
) STRICT;

CREATE TABLE verification_records (
  seq          INTEGER PRIMARY KEY AUTOINCREMENT,
  task_id      TEXT NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
  stage        INTEGER NOT NULL CHECK (stage BETWEEN 1 AND 6),
  result       TEXT NOT NULL CHECK (result IN ('pass','fail','skip')),
  note         TEXT NOT NULL DEFAULT '',
  evidence     TEXT NOT NULL DEFAULT '',
  by_agent     TEXT,
  usage        TEXT,
  tokens       TEXT,
  kind         TEXT,
  carried      INTEGER NOT NULL DEFAULT 0 CHECK (carried IN (0,1)),
  carried_at   TEXT,
  deliverable  TEXT,
  at           TEXT NOT NULL,
  journal_seq  INTEGER REFERENCES journal_events(seq),
  superseded   INTEGER NOT NULL DEFAULT 0 CHECK (superseded IN (0,1))
) STRICT;

CREATE TABLE journal_events (
  seq            INTEGER PRIMARY KEY AUTOINCREMENT,
  at             TEXT NOT NULL,
  cmd            TEXT NOT NULL,
  task_id        TEXT,
  detail         TEXT NOT NULL,
  raw_json       TEXT NOT NULL,
  payload_json   TEXT,
  replayable     INTEGER NOT NULL DEFAULT 1 CHECK (replayable IN (0,1)),
  replay_error   TEXT,
  engine_version TEXT,
  recorded_at    TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now'))
) STRICT;

CREATE TABLE receipts (
  seq         INTEGER PRIMARY KEY AUTOINCREMENT,
  journal_seq INTEGER NOT NULL UNIQUE REFERENCES journal_events(seq) ON DELETE CASCADE,
  task_id     TEXT NOT NULL,
  op          TEXT NOT NULL,
  kind        TEXT NOT NULL CHECK (kind IN ('invoke','result','verify')),
  status      TEXT NOT NULL CHECK (status IN ('ok','error','ambiguous','-')),
  by_agent    TEXT,
  evidence    TEXT,
  expect      TEXT,
  detail      TEXT,
  at          TEXT NOT NULL
) STRICT;

CREATE TABLE checkpoint_manifests (
  task_id               TEXT PRIMARY KEY REFERENCES tasks(id) ON DELETE CASCADE,
  branch                TEXT,
  commit_hash           TEXT,
  engine_version        TEXT,
  created_at            TEXT,
  updated_at            TEXT,
  merge_at              TEXT,
  merge_ref             TEXT,
  merge_detail          TEXT,
  merge_admission_record TEXT,
  last_restore_json     TEXT,
  manifest_json         TEXT NOT NULL,
  manifest_path        TEXT NOT NULL
) STRICT;

CREATE TABLE checkpoint_files (
  task_id TEXT NOT NULL REFERENCES checkpoint_manifests(task_id) ON DELETE CASCADE,
  kind    TEXT NOT NULL CHECK (kind IN ('declared','changed')),
  path    TEXT NOT NULL,
  PRIMARY KEY (task_id, kind, path)
) STRICT;

CREATE TABLE admission_records (
  task_id            TEXT NOT NULL,
  ref                TEXT NOT NULL,
  verdict            TEXT NOT NULL CHECK (verdict IN ('ACCEPT','REJECT')),
  base               TEXT,
  head               TEXT,
  diff_source        TEXT,
  engine_version     TEXT,
  generated_at       TEXT NOT NULL,
  reasons_json       TEXT NOT NULL DEFAULT '[]',
  overlaps_json      TEXT NOT NULL DEFAULT '[]',
  flags_json         TEXT NOT NULL DEFAULT '[]',
  coverage_json      TEXT,
  changed_files_json TEXT NOT NULL DEFAULT '[]',
  record_path        TEXT NOT NULL,
  record_json        TEXT NOT NULL,
  PRIMARY KEY (task_id, ref)
) STRICT;

CREATE TABLE restores (
  seq         INTEGER PRIMARY KEY AUTOINCREMENT,
  journal_seq INTEGER REFERENCES journal_events(seq),
  task_id     TEXT NOT NULL,
  commit_hash TEXT,
  branch      TEXT,
  files       INTEGER NOT NULL DEFAULT 0,
  applied     INTEGER NOT NULL DEFAULT 0,
  forced      INTEGER NOT NULL DEFAULT 0 CHECK (forced IN (0,1)),
  reason      TEXT,
  at          TEXT NOT NULL
) STRICT;

CREATE TABLE audit_events (
  seq         INTEGER PRIMARY KEY AUTOINCREMENT,
  journal_seq INTEGER UNIQUE REFERENCES journal_events(seq) ON DELETE CASCADE,
  at          TEXT NOT NULL,
  type        TEXT NOT NULL,
  task_id     TEXT,
  detail      TEXT
) STRICT;

CREATE INDEX idx_tasks_status_priority ON tasks(status, priority, id);
CREATE INDEX idx_tasks_updated          ON tasks(updated_at);
CREATE INDEX idx_task_deps_dep         ON task_deps(dep_id);
CREATE INDEX idx_task_files_norm       ON task_files(normalized);
CREATE INDEX idx_verif_task_stage      ON verification_records(task_id, stage, seq);
CREATE UNIQUE INDEX ux_verif_current    ON verification_records(task_id, stage) WHERE superseded = 0;
CREATE INDEX idx_journal_task_seq      ON journal_events(task_id, seq);
CREATE INDEX idx_journal_cmd_seq       ON journal_events(cmd, seq);
CREATE INDEX idx_journal_at            ON journal_events(at);
CREATE INDEX idx_receipts_task_op      ON receipts(task_id, op, kind, seq);
CREATE INDEX idx_ckpt_commit           ON checkpoint_manifests(commit_hash);
CREATE INDEX idx_admission_verdict     ON admission_records(verdict, generated_at);
CREATE INDEX idx_audit_type            ON audit_events(type, at);

CREATE VIEW v_in_flight_claims AS
  SELECT t.id AS task_id, f.path, f.normalized
  FROM tasks t JOIN task_files f ON f.task_id = t.id
  WHERE t.status IN ('Assigned','InProgress');

CREATE VIEW v_current_verification AS
  SELECT * FROM verification_records WHERE superseded = 0;

CREATE VIEW v_task_board AS
  SELECT id, title, status, priority, agent, attempts, max_attempts,
         paused, assigned_agent, claimed_at, updated_at
  FROM tasks;

PRAGMA user_version = 3;
"""

TASK_SCALARS = [
    ('id', 'id'), ('title', 'title'), ('description', 'description'),
    ('outcome', 'outcome'), ('accept', 'accept'), ('agent', 'agent'),
    ('priority', 'priority'), ('status', 'status'), ('attempts', 'attempts'),
    ('maxAttempts', 'max_attempts'), ('paused', 'paused'),
    ('blockReason', 'block_reason'), ('notes', 'notes'),
    ('correctiveOf', 'corrective_of'), ('taskKind', 'task_kind'),
    ('assignedAgent', 'assigned_agent'), ('agentSlot', 'agent_slot'),
    ('claimedAt', 'claimed_at'), ('sessionID', 'session_id'), ('host', 'host'),
    ('workerPid', 'worker_pid'),
    ('workerPidStart', 'worker_pid_start'), ('implDoneAt', 'impl_done_at'),
    ('failedAt', 'failed_at'), ('lastFailureKind', 'last_failure_kind'),
    ('failureReason', 'failure_reason'), ('rootCause', 'root_cause'),
    ('reapedAt', 'reaped_at'), ('createdAt', 'created_at'),
    ('updatedAt', 'updated_at'),
]

HANDOFF_KEYS = [
    ('files', 'files'), ('commands', 'commands'), ('tests', 'tests'),
    ('failures', 'failures'), ('assumptions', 'assumptions'),
    ('verifyNeeds', 'verify_needs'), ('branch', 'branch'),
    ('commit', 'commit_hash'), ('receipts', 'receipts'), ('at', 'at'),
]

USAGE_KEYS = [('tokens', 'tokens'), ('raw', 'raw'), ('at', 'at')]

# Fields whose order carries no meaning: canonical comparison sorts them.
SET_LIKE_TASK_FIELDS = ('deps', 'files', 'verify', 'deliverables')

TABLES_ALL = [
    'schema_migrations', 'board_meta', 'tasks', 'task_deps', 'task_files',
    'task_verify_stages', 'task_receipt_ops', 'handoffs', 'task_usage',
    'deliverables', 'verification_records', 'journal_events', 'receipts',
    'checkpoint_files', 'checkpoint_manifests', 'admission_records',
    'restores', 'audit_events',
]


class LegacyError(Exception):
    """Unreadable/missing legacy input (exit code 2)."""


def _now():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(65536), b''):
            h.update(chunk)
    return h.hexdigest()


def norm_file_path(p):
    return str(p).strip().replace('/', '\\').lower().strip()


def parse_receipt_op_entry(entry):
    entry = entry.strip()
    if not entry:
        return None
    arts = []
    name = entry
    tilde = entry.find('~')
    if tilde >= 0:
        name = entry[:tilde]
        arts = [a.strip() for a in entry[tilde + 1:].split('|') if a.strip()]
    verify_required = False
    if name.endswith(':verify'):
        name = name[:-len(':verify')]
        verify_required = True
    if not name or re.search(r'[\s:~|,]', name):
        return None
    return (name, 1 if verify_required else 0, arts)


def replayable_for(cmd, detail):
    known = {'init', 'add', 'sync', 'list', 'next', 'claim', 'start', 'impl-done',
             'verify', 'claims-check', 'complete', 'fail', 'reopen', 'block',
             'unblock', 'pause', 'resume', 'retitle', 'reassign', 'checkpoint', 'event',
             'receipt', 'merge-admission', 'restore', 'stats', 'issue-map',
             'update', 'reap', 'report', 'verify-batch', 'verify-fail',
             'carried-invalidated', 'health-config', 'health-probe', 'archive'}
    if cmd not in known:
        return (0, 'unknown cmd type')
    if cmd == 'claim':
        if 'pid=' not in (detail or ''):
            return (0, 'legacy claim (no pid=)')
    if cmd in ('verify', 'verify-fail'):
        if 'by=' not in (detail or ''):
            return (0, 'legacy verify (no by=)')
    if cmd == 'decision':
        return (0, 'unknown event type')
    return (1, None)


# ---------------------------------------------------------------- legacy input

def load_legacy(project):
    harness = os.path.join(os.path.abspath(project), '.harness')
    if not os.path.isdir(harness):
        raise LegacyError('harness dir not found: %s' % harness)
    tasks_path = os.path.join(harness, 'tasks.json')
    journal_path = os.path.join(harness, 'journal.jsonl')
    if not os.path.isfile(tasks_path):
        raise LegacyError('tasks.json missing: %s' % tasks_path)
    if not os.path.isfile(journal_path):
        raise LegacyError('journal.jsonl missing: %s' % journal_path)

    try:
        with open(tasks_path, 'rb') as f:
            tasks_bytes = f.read()
        tasks_text = tasks_bytes.decode('utf-8-sig')
        tasks_state = json.loads(tasks_text)
    except Exception as e:
        raise LegacyError('cannot parse tasks.json: %s' % e)

    tasks_list = []
    if isinstance(tasks_state, dict):
        tasks_list = tasks_state.get('tasks') or []
    elif isinstance(tasks_state, list):
        tasks_list = tasks_state
    else:
        raise LegacyError('tasks.json top level is neither an object nor an array')
    if not isinstance(tasks_list, list):
        raise LegacyError('tasks.json tasks is not an array')

    try:
        with open(journal_path, 'rb') as f:
            journal_bytes = f.read()
        journal_text = journal_bytes.decode('utf-8-sig')
    except Exception as e:
        raise LegacyError('cannot read journal.jsonl: %s' % e)

    events = []
    for idx, line in enumerate(journal_text.splitlines(), start=1):
        if line == '':
            continue
        try:
            obj = json.loads(line)
        except Exception as e:
            raise LegacyError('unparseable journal line %d: %s' % (idx, e))
        if not isinstance(obj, dict):
            raise LegacyError('journal line %d is not a JSON object' % idx)
        for k in ('at', 'cmd', 'task', 'detail'):
            if k not in obj:
                raise LegacyError('journal line %d missing field %s' % (idx, k))
        events.append((idx, line, obj))

    return {
        'harness': harness,
        'tasks_path': tasks_path,
        'journal_path': journal_path,
        'tasks_state': tasks_state,
        'tasks_list': tasks_list,
        'events': events,
        'tasks_sha256': _sha256_bytes(tasks_bytes),
        'journal_sha256': _sha256_bytes(journal_bytes),
    }


def _sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def legacy_task_ids(legacy):
    ids = set()
    for t in legacy['tasks_list']:
        if isinstance(t, dict) and t.get('id'):
            ids.add(str(t['id']))
    return ids


# ---------------------------------------------------------------- database

def open_db(path):
    conn = sqlite3.connect(path, timeout=10.0)
    conn.execute('PRAGMA busy_timeout = 10000')
    conn.execute('PRAGMA foreign_keys = ON')
    return conn


def open_db_ro(path):
    # Guard mode never writes: open read-only (still sees a consistent snapshot).
    from urllib.request import pathname2url
    conn = sqlite3.connect('file:%s?mode=ro' % pathname2url(path), uri=True, timeout=10.0)
    conn.execute('PRAGMA busy_timeout = 10000')
    return conn


def has_schema(conn):
    row = conn.execute("SELECT name FROM sqlite_master WHERE type='table' AND name='schema_migrations'").fetchone()
    return row is not None


def schema_version(conn):
    try:
        return int(conn.execute('PRAGMA user_version').fetchone()[0])
    except Exception:
        return 0


def get_meta(conn, key):
    row = conn.execute('SELECT value FROM board_meta WHERE key=?', (key,)).fetchone()
    return None if row is None else row[0]


def get_meta_all(conn):
    return {r[0]: r[1] for r in conn.execute('SELECT key, value FROM board_meta')}


def set_meta(conn, key, value):
    conn.execute('INSERT INTO board_meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',
                 (key, None if value is None else str(value)))


def clear_all(conn):
    conn.execute('DELETE FROM checkpoint_files')
    conn.execute('DELETE FROM checkpoint_manifests')
    conn.execute('DELETE FROM admission_records')
    conn.execute('DELETE FROM receipts')
    conn.execute('DELETE FROM audit_events')
    conn.execute('DELETE FROM restores')
    conn.execute('DELETE FROM journal_events')
    conn.execute('DELETE FROM verification_records')
    conn.execute('DELETE FROM deliverables')
    conn.execute('DELETE FROM task_usage')
    conn.execute('DELETE FROM handoffs')
    conn.execute('DELETE FROM task_receipt_ops')
    conn.execute('DELETE FROM task_verify_stages')
    conn.execute('DELETE FROM task_files')
    conn.execute('DELETE FROM task_deps')
    conn.execute('DELETE FROM tasks')
    conn.execute('DELETE FROM board_meta')
    conn.execute('DELETE FROM schema_migrations')
    try:
        conn.execute('DELETE FROM sqlite_sequence')
    except Exception:
        pass


# ---------------------------------------------------------------- canonical form

def canon(v):
    if isinstance(v, dict):
        out = {}
        for k, x in v.items():
            if x is None:
                continue
            out[str(k)] = canon(x)
        return out
    if isinstance(v, (list, tuple)):
        return [canon(x) for x in v]
    if isinstance(v, bool):
        return int(v)
    if isinstance(v, float) and v.is_integer():
        return int(v)
    return v


def canon_task(t):
    c = canon(t)
    if not isinstance(c, dict):
        return c
    for k in SET_LIKE_TASK_FIELDS:
        if k in c and isinstance(c[k], list):
            c[k] = sorted(c[k], key=lambda x: json.dumps(x, sort_keys=True))
    return c


def _short(v, maxlen=120):
    s = json.dumps(v, sort_keys=True, default=str)
    return s if len(s) <= maxlen else s[:maxlen] + '...'


def diff_paths(a, b, path='', out=None, limit=8):
    if out is None:
        out = []
    if len(out) >= limit:
        return out
    if isinstance(a, dict) and isinstance(b, dict):
        for k in sorted(set(a) | set(b)):
            if k not in a:
                out.append('%s.%s: missing in legacy (db=%s)' % (path, k, _short(b[k])))
            elif k not in b:
                out.append('%s.%s: missing in db (legacy=%s)' % (path, k, _short(a[k])))
            else:
                diff_paths(a[k], b[k], (path + '.' if path else '') + k, out, limit)
            if len(out) >= limit:
                return out
        return out
    if isinstance(a, list) and isinstance(b, list):
        if len(a) != len(b):
            out.append('%s: list length legacy=%d db=%d' % (path or '<root>', len(a), len(b)))
            return out
        for i, (x, y) in enumerate(zip(a, b)):
            diff_paths(x, y, '%s[%d]' % (path, i), out, limit)
            if len(out) >= limit:
                return out
        return out
    if a != b:
        out.append('%s: legacy=%s db=%s' % (path or '<root>', _short(a), _short(b)))
    return out


# ---------------------------------------------------------------- projection

def project_top(conn):
    m = get_meta_all(conn)

    def as_int(key):
        v = m.get(key)
        if v is None or v == '':
            return None
        try:
            return int(v)
        except (TypeError, ValueError):
            return v

    health = None
    if m.get('health_json'):
        try:
            health = json.loads(m['health_json'])
        except Exception:
            health = m['health_json']
    return {
        'version': as_int('state_version'),
        'project': m.get('project'),
        'maxParallel': as_int('max_parallel'),
        'createdAt': m.get('created_at'),
        'updatedAt': m.get('updated_at'),
        'health': health,
    }


def project_task(conn, tid):
    row = conn.execute('SELECT %s FROM tasks WHERE id=?' % ','.join(c for _, c in TASK_SCALARS),
                       (tid,)).fetchone()
    if row is None:
        return None
    t = {}
    for (key, _col), val in zip(TASK_SCALARS, row):
        t[key] = val
    t['deps'] = [r[0] for r in conn.execute('SELECT dep_id FROM task_deps WHERE task_id=? ORDER BY dep_id', (tid,))]
    t['files'] = [r[0] for r in conn.execute('SELECT path FROM task_files WHERE task_id=? ORDER BY path', (tid,))]
    t['verify'] = [r[0] for r in conn.execute('SELECT stage FROM task_verify_stages WHERE task_id=? ORDER BY stage', (tid,))]
    t['receiptOps'] = [r[0] for r in conn.execute('SELECT raw FROM task_receipt_ops WHERE task_id=? ORDER BY ordinal', (tid,))]
    h = conn.execute('SELECT %s FROM handoffs WHERE task_id=?' % ','.join(c for _, c in HANDOFF_KEYS),
                     (tid,)).fetchone()
    t['handoff'] = None if h is None else {k: v for (k, _c), v in zip(HANDOFF_KEYS, h)}
    u = conn.execute('SELECT %s FROM task_usage WHERE task_id=?' % ','.join(c for _, c in USAGE_KEYS),
                     (tid,)).fetchone()
    t['usage'] = None if u is None else {k: v for (k, _c), v in zip(USAGE_KEYS, u)}
    t['deliverables'] = [r[0] for r in conn.execute('SELECT ref FROM deliverables WHERE task_id=? ORDER BY ref', (tid,))]
    recs = []
    for r in conn.execute("""SELECT stage,result,note,evidence,by_agent,usage,tokens,kind,carried,carried_at,deliverable,at
                             FROM verification_records WHERE task_id=? AND superseded=0 ORDER BY seq""", (tid,)):
        rec = {
            'stage': r[0], 'result': r[1], 'note': r[2], 'evidence': r[3],
            'by': r[4], 'usage': r[5],
            'kind': r[7], 'carried': bool(r[8]) if r[8] else None,
            'carriedAt': r[9], 'deliverable': r[10], 'at': r[11],
        }
        if r[6] is not None:
            rec['tokens'] = r[6]
        recs.append(rec)
    t['verification'] = recs
    return t


# ---------------------------------------------------------------- insert / import

def _as_str(v):
    return '' if v is None else str(v)


def _as_opt_str(v):
    return None if v is None or v == '' else str(v)


def _as_int(v, default=0):
    try:
        return int(v)
    except (TypeError, ValueError):
        return default


def task_value(key, v):
    if key == 'paused':
        return 1 if v else 0
    if key == 'priority':
        return _as_int(v, 5)
    if key == 'attempts':
        return _as_int(v, 0)
    if key == 'maxAttempts':
        return _as_int(v, 3)
    if key == 'workerPid':
        return None if v is None or v == '' else _as_int(v)
    if key == 'title':
        return _as_str(v)
    if key in ('description', 'outcome', 'accept'):
        return _as_str(v)
    if key == 'agent':
        return v or 'implementer'
    if key == 'status':
        return v or 'Pending'
    if key in ('createdAt', 'updatedAt'):
        return v or _now()
    return v


def insert_task_rows(conn, t):
    tid = t.get('id')
    if not tid:
        return None
    tid = str(tid)
    cols = [c for _, c in TASK_SCALARS]
    vals = [task_value(k, t.get(k)) for k, _ in TASK_SCALARS]
    conn.execute('INSERT INTO tasks(%s) VALUES(%s)' % (','.join(cols), ','.join('?' * len(cols))), vals)

    for dep in _as_list(t.get('deps')):
        conn.execute('INSERT OR IGNORE INTO task_deps(task_id,dep_id) VALUES (?,?)', (tid, _as_str(dep)))
    for fp in _as_list(t.get('files')):
        conn.execute('INSERT OR IGNORE INTO task_files(task_id,path,normalized) VALUES (?,?,?)',
                     (tid, _as_str(fp), norm_file_path(fp)))
    for st in _as_list(t.get('verify')):
        try:
            conn.execute('INSERT OR IGNORE INTO task_verify_stages(task_id,stage) VALUES (?,?)', (tid, int(st)))
        except (TypeError, ValueError):
            pass
    ordinal = 0
    for entry in _as_list(t.get('receiptOps')):
        parsed = parse_receipt_op_entry(_as_str(entry))
        if parsed is None:
            continue
        name, vr, arts = parsed
        conn.execute("""INSERT OR IGNORE INTO task_receipt_ops(task_id,ordinal,name,verify_required,artifacts_json,raw)
                        VALUES (?,?,?,?,?,?)""",
                     (tid, ordinal, name, vr, json.dumps(arts), _as_str(entry)))
        ordinal += 1
    h = t.get('handoff')
    if isinstance(h, dict):
        conn.execute('INSERT INTO handoffs(task_id,%s) VALUES (?%s)' % (
            ','.join(c for _, c in HANDOFF_KEYS), ',?' * len(HANDOFF_KEYS)),
            [tid] + [h.get(k) for k, _ in HANDOFF_KEYS])
    u = t.get('usage')
    if isinstance(u, dict):
        conn.execute('INSERT INTO task_usage(task_id,%s) VALUES (?%s)' % (
            ','.join(c for _, c in USAGE_KEYS), ',?' * len(USAGE_KEYS)),
            [tid] + [u.get(k) for k, _ in USAGE_KEYS])
    for d in _as_list(t.get('deliverables')):
        conn.execute('INSERT OR IGNORE INTO deliverables(task_id,ref) VALUES (?,?)', (tid, _as_str(d)))
    for rec in _as_list(t.get('verification')):
        if not isinstance(rec, dict):
            continue
        stage = rec.get('stage')
        try:
            stage = int(stage)
        except (TypeError, ValueError):
            continue
        if stage < 1 or stage > 6:
            continue
        result = rec.get('result') or 'pass'
        if result not in ('pass', 'fail', 'skip'):
            result = 'pass'
        conn.execute('UPDATE verification_records SET superseded=1 WHERE task_id=? AND stage=? AND superseded=0',
                     (tid, stage))
        conn.execute("""INSERT INTO verification_records(
            task_id,stage,result,note,evidence,by_agent,usage,tokens,kind,carried,carried_at,deliverable,at,superseded)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,0)""",
                     (tid, stage, result, _as_str(rec.get('note')), _as_str(rec.get('evidence')),
                      rec.get('by'), rec.get('usage'), rec.get('tokens'), rec.get('kind'),
                      1 if rec.get('carried') else 0, rec.get('carriedAt'),
                      rec.get('deliverable'), rec.get('at') or _now()))
    return tid


def _as_list(v):
    if v is None:
        return []
    if isinstance(v, list):
        return v
    return [v]


def replace_task(conn, t):
    tid = str(t.get('id'))
    conn.execute('DELETE FROM tasks WHERE id=?', (tid,))
    # corrective_of is a relationship, not an edge: insert without it (FK order),
    # then stamp it once every task row exists.
    corrective = t.get('correctiveOf')
    if corrective is not None:
        t = dict(t)
        t['correctiveOf'] = None
    insert_task_rows(conn, t)
    if corrective is not None:
        conn.execute('UPDATE tasks SET corrective_of=? WHERE id=?', (str(corrective), tid))


def insert_journal_event(conn, line, obj):
    cmd = obj.get('cmd')
    tid = obj.get('task')
    detail = obj.get('detail')
    if detail is None:
        detail = ''
    detail = str(detail)
    at = obj.get('at')
    if at is None:
        at = ''
    at = str(at)
    task_id_val = None if tid is None else str(tid)
    rp, rerr = replayable_for(str(cmd), detail)
    conn.execute("""INSERT INTO journal_events(at,cmd,task_id,detail,raw_json,replayable,replay_error,engine_version)
                    VALUES (?,?,?,?,?,?,?,?)""",
                 (at, str(cmd), task_id_val, detail, line, rp, rerr, None))
    je_seq = conn.execute('SELECT last_insert_rowid()').fetchone()[0]
    cmd_s = str(cmd)
    if cmd_s == 'receipt':
        m = re.match(r"^op=(\S+) kind=(invoke|result|verify) status=(ok|error|ambiguous|-) by='(.*)' evidence='(.*)' expect='(.*)' detail='(.*)'$", detail)
        if m:
            conn.execute("""INSERT INTO receipts(journal_seq,task_id,op,kind,status,by_agent,evidence,expect,detail,at)
                            VALUES (?,?,?,?,?,?,?,?,?,?)""",
                         (je_seq, task_id_val or '', m.group(1), m.group(2), m.group(3),
                          m.group(4), m.group(5), m.group(6), m.group(7), at))
    if cmd_s == 'event':
        tmatch = re.match(r"type=(\S+)(?:\s+detail=(.*))?$", detail)
        if tmatch:
            etype = tmatch.group(1)
            edetail = tmatch.group(2)
        else:
            etype = 'note'
            edetail = detail
        conn.execute('INSERT INTO audit_events(journal_seq,at,type,task_id,detail) VALUES (?,?,?,?,?)',
                     (je_seq, at, etype, task_id_val, edetail))
    if cmd_s == 'restore':
        mm = re.search(r"commit='([^']*)'", detail)
        commit = mm.group(1) if mm else None
        mm = re.search(r"branch='([^']*)'", detail)
        branch = mm.group(1) if mm else None
        mm = re.search(r"files=(\d+)", detail)
        files = int(mm.group(1)) if mm else 0
        mm = re.search(r"applied=(\d+)", detail)
        applied = int(mm.group(1)) if mm else 0
        mm = re.search(r"force=(True|False|true|false|1|0)", detail)
        forced = 1 if (mm and mm.group(1).lower() in ('true', '1')) else 0
        mm = re.search(r"reason='([^']*)'", detail)
        reason = mm.group(1) if mm else None
        conn.execute("""INSERT INTO restores(journal_seq,task_id,commit_hash,branch,files,applied,forced,reason,at)
                        VALUES (?,?,?,?,?,?,?,?,?)""",
                     (je_seq, task_id_val or '', commit, branch, files, applied, forced, reason, at))


def import_evidence(conn, harness, task_ids):
    ckpt_dir = os.path.join(harness, 'evidence', 'checkpoints')
    if os.path.isdir(ckpt_dir):
        for task_dir in sorted(os.listdir(ckpt_dir)):
            mpath = os.path.join(ckpt_dir, task_dir, 'manifest.json')
            if not os.path.isfile(mpath):
                continue
            try:
                with open(mpath, 'r', encoding='utf-8-sig') as f:
                    raw = f.read()
                man = json.loads(raw)
            except Exception:
                continue
            if not isinstance(man, dict):
                continue
            tid = man.get('task') or task_dir
            if tid not in task_ids:
                continue
            merge = man.get('merge')
            merge_at = merge.get('at') if isinstance(merge, dict) else None
            merge_ref = merge.get('ref') if isinstance(merge, dict) else None
            merge_detail = merge.get('detail') if isinstance(merge, dict) else None
            merge_admission = merge.get('admissionRecord') if isinstance(merge, dict) else None
            last_restore = man.get('lastRestore')
            last_restore_json = json.dumps(last_restore) if last_restore is not None else None
            conn.execute("""INSERT OR REPLACE INTO checkpoint_manifests(
              task_id,branch,commit_hash,engine_version,created_at,updated_at,merge_at,merge_ref,
              merge_detail,merge_admission_record,last_restore_json,manifest_json,manifest_path)
              VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                         (tid, man.get('branch'), man.get('commit'), man.get('engineVersion'),
                          man.get('createdAt'), man.get('updatedAt'), merge_at, merge_ref,
                          merge_detail, merge_admission, last_restore_json, raw, mpath))
            for kind, key in (('declared', 'declaredFiles'), ('changed', 'changedFiles')):
                for fp in _as_list(man.get(key)):
                    conn.execute('INSERT OR IGNORE INTO checkpoint_files(task_id,kind,path) VALUES (?,?,?)',
                                 (tid, kind, fp))

    adm_dir = os.path.join(harness, 'evidence', 'admission')
    if os.path.isdir(adm_dir):
        for sub in sorted(os.listdir(adm_dir)):
            rpath = os.path.join(adm_dir, sub, 'record.json')
            if not os.path.isfile(rpath):
                continue
            try:
                with open(rpath, 'r', encoding='utf-8-sig') as f:
                    raw = f.read()
                rec = json.loads(raw)
            except Exception:
                continue
            if not isinstance(rec, dict):
                continue
            tid = rec.get('task')
            if not tid or tid not in task_ids:
                continue
            ref = rec.get('ref')
            if not ref:
                continue
            verdict = rec.get('verdict') or 'REJECT'
            if verdict not in ('ACCEPT', 'REJECT'):
                verdict = 'REJECT'
            coverage = rec.get('coverage')
            conn.execute("""INSERT OR REPLACE INTO admission_records(
              task_id,ref,verdict,base,head,diff_source,engine_version,generated_at,
              reasons_json,overlaps_json,flags_json,coverage_json,changed_files_json,record_path,record_json)
              VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                         (tid, ref, verdict, rec.get('base'), rec.get('head'), rec.get('diffSource'),
                          rec.get('engineVersion'), rec.get('generatedAt') or _now(),
                          json.dumps(rec.get('reasons') or []),
                          json.dumps(rec.get('overlaps') or []),
                          json.dumps(rec.get('interfaceFlags') or rec.get('flags') or []),
                          json.dumps(coverage) if coverage is not None else None,
                          json.dumps(rec.get('changedFiles') or []),
                          rec.get('recordPath') or rpath, raw))


def import_meta(conn, legacy):
    state = legacy['tasks_state'] if isinstance(legacy['tasks_state'], dict) else {}
    health = state.get('health')
    meta = {
        'project': state.get('project'),
        'max_parallel': state.get('maxParallel'),
        'state_version': state.get('version'),
        'created_at': state.get('createdAt'),
        'updated_at': state.get('updatedAt'),
        'health_json': json.dumps(health) if health is not None else None,
        'engine_version': legacy.get('engine_version'),
        'authoritative_store': 'legacy-json',
        'legacy_import_sha256_tasks': legacy['tasks_sha256'],
        'legacy_import_sha256_journal': legacy['journal_sha256'],
        'mirror_generation': '0',
        'mirror_state': 'in-sync',
        'mirror_updated_at': _now(),
    }
    for k, v in meta.items():
        set_meta(conn, k, v)


def import_all(conn, legacy):
    task_ids = legacy_task_ids(legacy)
    import_meta(conn, legacy)
    conn.execute('INSERT OR IGNORE INTO schema_migrations(version, applied_at, description) VALUES (?,?,?)',
                 (SCHEMA_VERSION, _now(), 'Phase 2 dual-write mirror (schema v3: owner lease session/host)'))
    for t in legacy['tasks_list']:
        if isinstance(t, dict):
            insert_task_rows(conn, t)
    for (_idx, line, obj) in legacy['events']:
        insert_journal_event(conn, line, obj)
    import_evidence(conn, legacy['harness'], task_ids)


# ---------------------------------------------------------------- validation

def validate_board(conn, legacy, include_evidence=True, mismatch_limit=20):
    report = {}
    hard = []

    tasks_list = legacy['tasks_list']
    src_ids = legacy_task_ids(legacy)
    db_ids = set(str(r[0]) for r in conn.execute('SELECT id FROM tasks').fetchall())
    report['task_set_match'] = (db_ids == src_ids)
    report['task_count_src'] = len(src_ids)
    report['task_count_db'] = len(db_ids)
    if db_ids != src_ids:
        hard.append('task set mismatch (missing=%s extra=%s)' % (
            sorted(src_ids - db_ids)[:10], sorted(db_ids - src_ids)[:10]))

    # top-level snapshot fields
    legacy_top = {}
    if isinstance(legacy['tasks_state'], dict):
        legacy_top = {k: v for k, v in legacy['tasks_state'].items() if k != 'tasks'}
    top = project_top(conn)
    if canon_task(legacy_top) != canon_task(top):
        hard.append('top-level state mismatch: ' + '; '.join(diff_paths(canon_task(legacy_top), canon_task(top))))

    # per-task canonical projection equality (the lossless check)
    mismatches = []
    for t in tasks_list:
        if not isinstance(t, dict) or not t.get('id'):
            continue
        tid = str(t['id'])
        proj = project_task(conn, tid)
        if proj is None:
            mismatches.append('%s: missing from db' % tid)
            continue
        # Superseded verification history: legacy may carry several records for
        # the same stage (the engine keeps only the last as current), while the
        # mirror retains every record as history. Compare the current view.
        tcmp = t
        vals = t.get('verification')
        if isinstance(vals, list):
            last_pos = {}
            for i, v in enumerate(vals):
                if isinstance(v, dict) and v.get('stage') is not None:
                    last_pos[str(v['stage'])] = i
            if len(last_pos) != len(vals):
                kept = []
                for i, v in enumerate(vals):
                    if isinstance(v, dict) and v.get('stage') is not None:
                        if last_pos[str(v['stage'])] == i:
                            kept.append(v)
                    else:
                        kept.append(v)
                tcmp = dict(t)
                tcmp['verification'] = kept
        if canon_task(tcmp) != canon_task(proj):
            mismatches.append('%s: %s' % (tid, '; '.join(diff_paths(canon_task(t), canon_task(proj), limit=4))))
    report['task_projection_mismatches'] = mismatches[:mismatch_limit]
    report['task_projection_mismatch_count'] = len(mismatches)
    report['per_task_canonical_equality'] = (len(mismatches) == 0)
    if mismatches:
        hard.append('per-task projection mismatch (%d)' % len(mismatches))

    rows = conn.execute('SELECT status, COUNT(*) FROM tasks GROUP BY status').fetchall()
    report['status_counts'] = {r[0]: r[1] for r in rows}

    self_deps = conn.execute('SELECT COUNT(*) FROM task_deps WHERE task_id=dep_id').fetchone()[0]
    report['self_deps'] = self_deps
    if self_deps:
        hard.append('self-dependency found')
    missing = conn.execute('SELECT COUNT(*) FROM task_deps d LEFT JOIN tasks t ON d.dep_id=t.id WHERE t.id IS NULL').fetchone()[0]
    report['missing_dep_targets'] = missing
    if missing:
        hard.append('missing dependency targets')

    adj = {}
    for tid, dep in conn.execute('SELECT task_id, dep_id FROM task_deps').fetchall():
        adj.setdefault(tid, []).append(dep)
    color = {n: 0 for n in src_ids}
    has_cycle = [False]
    sys.setrecursionlimit(10000)

    def dfs(u):
        color[u] = 1
        for v in adj.get(u, []):
            if v not in color:
                continue
            if color.get(v, 0) == 1:
                has_cycle[0] = True
                return
            if color.get(v, 0) == 0:
                dfs(v)
                if has_cycle[0]:
                    return
        color[u] = 2

    for n in list(src_ids):
        if color.get(n, 0) == 0:
            dfs(n)
            if has_cycle[0]:
                break
    report['has_cycle'] = has_cycle[0]
    if has_cycle[0]:
        hard.append('dependency cycle found')

    vcount = conn.execute('SELECT COUNT(*) FROM verification_records').fetchone()[0]
    src_vcount = sum(len(_as_list(t.get('verification'))) for t in tasks_list if isinstance(t, dict))
    report['verification_records_db'] = vcount
    report['verification_records_src'] = src_vcount
    report['receipt_verdict_mismatches'] = []
    if vcount != src_vcount:
        hard.append('verification record count mismatch (db=%d src=%d)' % (vcount, src_vcount))

    fcount = conn.execute('SELECT COUNT(*) FROM task_files').fetchone()[0]
    src_fcount = sum(len(_as_list(t.get('files'))) for t in tasks_list if isinstance(t, dict))
    report['file_rows_db'] = fcount
    report['file_rows_src'] = src_fcount
    if fcount != src_fcount:
        hard.append('file row count mismatch')

    hcount = conn.execute('SELECT COUNT(*) FROM handoffs').fetchone()[0]
    ucount = conn.execute('SELECT COUNT(*) FROM task_usage').fetchone()[0]
    dcount = conn.execute('SELECT COUNT(*) FROM deliverables').fetchone()[0]
    src_h = sum(1 for t in tasks_list if isinstance(t, dict) and t.get('handoff'))
    src_u = sum(1 for t in tasks_list if isinstance(t, dict) and t.get('usage'))
    src_d = sum(len(_as_list(t.get('deliverables'))) for t in tasks_list if isinstance(t, dict))
    report['handoffs'] = {'db': hcount, 'src': src_h}
    report['usage'] = {'db': ucount, 'src': src_u}
    report['deliverables'] = {'db': dcount, 'src': src_d}
    if hcount != src_h:
        hard.append('handoff count mismatch')
    if ucount != src_u:
        hard.append('usage count mismatch')
    if dcount != src_d:
        hard.append('deliverable count mismatch')

    ro_tasks = conn.execute('SELECT COUNT(DISTINCT task_id) FROM task_receipt_ops').fetchone()[0]
    src_ro = sum(1 for t in tasks_list if isinstance(t, dict) and t.get('receiptOps'))
    report['receipt_ops_tasks'] = {'db': ro_tasks, 'src': src_ro}
    if ro_tasks != src_ro:
        hard.append('receipt ops task count mismatch')

    db_raw = [r[0] for r in conn.execute('SELECT raw_json FROM journal_events ORDER BY seq')]
    src_raw = [e[1] for e in legacy['events']]
    report['journal_events_db'] = len(db_raw)
    report['journal_events_src'] = len(src_raw)
    if len(db_raw) != len(src_raw):
        hard.append('journal event count mismatch (db=%d src=%d)' % (len(db_raw), len(src_raw)))
    if db_raw != src_raw:
        if sorted(db_raw) != sorted(src_raw):
            hard.append('journal raw_json content mismatch')
        else:
            report['raw_json_order_differs'] = True
            hard.append('journal raw_json order mismatch')

    rp = conn.execute('SELECT COUNT(*) FROM journal_events WHERE replayable=1').fetchone()[0]
    nrp = conn.execute('SELECT COUNT(*) FROM journal_events WHERE replayable=0').fetchone()[0]
    report['replayable_count'] = rp
    report['not_replayable_count'] = nrp

    if include_evidence:
        ckpt_base = os.path.join(legacy['harness'], 'evidence', 'checkpoints')
        ckpt_files_on_disk = 0
        if os.path.isdir(ckpt_base):
            for sub in os.listdir(ckpt_base):
                if os.path.isfile(os.path.join(ckpt_base, sub, 'manifest.json')):
                    ckpt_files_on_disk += 1
        db_ckpt = conn.execute('SELECT COUNT(*) FROM checkpoint_manifests').fetchone()[0]
        report['checkpoint_manifests_disk'] = ckpt_files_on_disk
        report['checkpoint_manifests_db'] = db_ckpt
        if db_ckpt != ckpt_files_on_disk:
            hard.append('checkpoint manifest count mismatch')
        bad = 0
        for (mj, mp) in conn.execute('SELECT manifest_json, manifest_path FROM checkpoint_manifests').fetchall():
            try:
                with open(mp, 'r', encoding='utf-8-sig') as f:
                    if f.read() != mj:
                        bad += 1
            except Exception:
                bad += 1
        if bad:
            hard.append('checkpoint manifest_json mismatch (%d)' % bad)

        adm_base = os.path.join(legacy['harness'], 'evidence', 'admission')
        adm_disk = 0
        if os.path.isdir(adm_base):
            for sub in os.listdir(adm_base):
                if os.path.isfile(os.path.join(adm_base, sub, 'record.json')):
                    adm_disk += 1
        db_adm = conn.execute('SELECT COUNT(*) FROM admission_records').fetchone()[0]
        report['admission_records_disk'] = adm_disk
        report['admission_records_db'] = db_adm
        if db_adm != adm_disk:
            hard.append('admission record count mismatch')
        bad = 0
        for (rj, rp2) in conn.execute('SELECT record_json, record_path FROM admission_records').fetchall():
            try:
                with open(rp2, 'r', encoding='utf-8-sig') as f:
                    if f.read() != rj:
                        bad += 1
            except Exception:
                bad += 1
        if bad:
            hard.append('admission record_json mismatch (%d)' % bad)

    report['round_trip'] = {'checked': True, 'ok': (len(hard) == 0)}
    report['hard_errors'] = hard
    return report


def _print_report(report, summary=None):
    if summary:
        print(summary)
    for e in report.get('hard_errors') or []:
        print('ERROR: %s' % e, file=sys.stderr)
    mm = report.get('task_projection_mismatches') or []
    for m in mm:
        print('  mismatch %s' % m, file=sys.stderr)


# ---------------------------------------------------------------- evidence helpers

def evidence_counts(conn, harness):
    ckpt_base = os.path.join(harness, 'evidence', 'checkpoints')
    ckpt_disk = 0
    if os.path.isdir(ckpt_base):
        for sub in os.listdir(ckpt_base):
            if os.path.isfile(os.path.join(ckpt_base, sub, 'manifest.json')):
                ckpt_disk += 1
    adm_base = os.path.join(harness, 'evidence', 'admission')
    adm_disk = 0
    if os.path.isdir(adm_base):
        for sub in os.listdir(adm_base):
            if os.path.isfile(os.path.join(adm_base, sub, 'record.json')):
                adm_disk += 1
    ckpt_db = conn.execute('SELECT COUNT(*) FROM checkpoint_manifests').fetchone()[0]
    adm_db = conn.execute('SELECT COUNT(*) FROM admission_records').fetchone()[0]
    return {'checkpoints_disk': ckpt_disk, 'checkpoints_db': ckpt_db,
            'admission_disk': adm_disk, 'admission_db': adm_db}


def evidence_changed(conn, harness):
    c = evidence_counts(conn, harness)
    return (c['checkpoints_disk'] != c['checkpoints_db'] or c['admission_disk'] != c['admission_db'])


# ---------------------------------------------------------------- build (Phase 1)

def run_build(args, legacy):
    harness = legacy['harness']
    final_output = args.output or os.path.join(harness, 'state.index.db')
    final_output = os.path.abspath(final_output)

    if args.mode != 'check' and os.path.exists(final_output) and not args.force:
        print('ERROR: output DB already exists; use -Force to re-import: %s' % final_output, file=sys.stderr)
        return 1

    pid = os.getpid()
    base = os.path.basename(final_output)
    temp_db = os.path.join(os.path.dirname(final_output), '%s.tmp-%d' % (base, pid))
    _remove_db_files(temp_db)

    conn = None
    try:
        conn = sqlite3.connect(temp_db)
        conn.execute('PRAGMA foreign_keys = ON')
        conn.execute('PRAGMA busy_timeout = 10000')
        conn.executescript(DDL)
        import_all(conn, legacy)
        conn.commit()

        report = validate_board(conn, legacy, include_evidence=True)
        ic = conn.execute('PRAGMA integrity_check').fetchone()
        fk = conn.execute('PRAGMA foreign_key_check').fetchall()
        report['integrity_check'] = ic[0] if ic else None
        report['foreign_key_check'] = [list(r) for r in fk]
        errors = []
        if report['integrity_check'] != 'ok':
            errors.append('integrity_check != ok')
        if fk:
            errors.append('foreign_key_check non-empty')
        errors.extend(report.get('hard_errors') or [])
        counts = {t: conn.execute('SELECT COUNT(*) FROM %s' % t).fetchone()[0] for t in TABLES_ALL if t != 'schema_migrations'}
        conn.commit()
    except Exception as e:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass
        _remove_db_files(temp_db)
        print('ERROR: build failed: %s' % e, file=sys.stderr)
        return 2

    conn.close()
    db_size = os.path.getsize(temp_db) if os.path.exists(temp_db) else 0
    summary = {
        'mode': args.mode,
        'output': final_output,
        'source_hashes': {'tasks_json': legacy['tasks_sha256'], 'journal_jsonl': legacy['journal_sha256']},
        'tasks_count': len(legacy['tasks_list']),
        'journal_events': len(legacy['events']),
        'counts': counts,
        'validation': _compact_validation(report),
        'integrity_check': report.get('integrity_check'),
        'foreign_key_check_count': len(report.get('foreign_key_check') or []),
        'replayable': report.get('replayable_count'),
        'not_replayable': report.get('not_replayable_count'),
        'db_size': db_size,
        'errors': errors,
        'exit_code': 0 if not errors else 1,
    }
    if args.json_out:
        print(json.dumps(summary))
    else:
        print('state-index: source tasks=%d journal=%d' % (len(legacy['tasks_list']), len(legacy['events'])))
        print('tables: ' + ', '.join('%s=%d' % (k, v) for k, v in counts.items()))
        print('integrity_check=%s foreign_key_check=%d' % (summary['integrity_check'], summary['foreign_key_check_count']))
        print('replayable=%d not_replayable=%d' % (report.get('replayable_count', 0), report.get('not_replayable_count', 0)))
        _print_report(report)
        print('db_size=%d' % db_size)

    if errors:
        _remove_db_files(temp_db)
        return 1

    if args.mode == 'check':
        if not args.keep:
            _remove_db_files(temp_db)
        else:
            print('kept temp db: %s' % temp_db)
        return 0

    try:
        _remove_db_files(final_output)
        os.replace(temp_db, final_output)
        for suf in ('-wal', '-shm'):
            p = temp_db + suf
            if os.path.exists(p):
                try:
                    os.remove(p)
                except Exception:
                    pass
    except Exception as e:
        print('ERROR: rename failed: %s' % e, file=sys.stderr)
        return 2
    return 0


def _compact_validation(report):
    keys = ('task_set_match', 'task_count_src', 'task_count_db', 'status_counts',
            'task_projection_mismatch_count', 'task_projection_mismatches',
            'per_task_canonical_equality',
            'self_deps', 'missing_dep_targets', 'has_cycle', 'verification_records_db',
            'verification_records_src', 'receipt_verdict_mismatches', 'round_trip',
            'file_rows_db', 'file_rows_src', 'handoffs',
            'usage', 'deliverables', 'receipt_ops_tasks', 'journal_events_db',
            'journal_events_src', 'replayable_count', 'not_replayable_count',
            'checkpoint_manifests_disk', 'checkpoint_manifests_db',
            'admission_records_disk', 'admission_records_db', 'hard_errors')
    return {k: report.get(k) for k in keys if k in report}


def _remove_db_files(path):
    for p in (path, path + '-wal', path + '-shm', path + '-journal'):
        try:
            if os.path.exists(p):
                os.remove(p)
        except Exception:
            pass


# ---------------------------------------------------------------- sync (Phase 2)

def sync_journal(conn, legacy):
    db_raw = [r[0] for r in conn.execute('SELECT raw_json FROM journal_events ORDER BY seq')]
    src_raw = [e[1] for e in legacy['events']]
    if len(src_raw) < len(db_raw) or src_raw[:len(db_raw)] != db_raw:
        raise DivergenceError(
            'journal.jsonl is not an append-only extension of the mirror '
            '(mirror=%d lines, legacy=%d lines). The journal was rewritten or truncated '
            'behind the mirror.' % (len(db_raw), len(src_raw)))
    for (_idx, line, obj) in legacy['events'][len(db_raw):]:
        insert_journal_event(conn, line, obj)
    return len(src_raw) - len(db_raw)


def sync_tasks(conn, legacy):
    src = {}
    order = []
    for t in legacy['tasks_list']:
        if isinstance(t, dict) and t.get('id'):
            src[str(t['id'])] = t
            order.append(str(t['id']))
    db_ids = set(str(r[0]) for r in conn.execute('SELECT id FROM tasks').fetchall())
    removed = 0
    for tid in sorted(db_ids - set(src)):
        conn.execute('DELETE FROM tasks WHERE id=?', (tid,))
        removed += 1
    replaced = 0
    for tid in order:
        t = src[tid]
        proj = project_task(conn, tid)
        if proj is None or canon_task(t) != canon_task(proj):
            if proj is not None:
                conn.execute('DELETE FROM tasks WHERE id=?', (tid,))
            corrective = t.get('correctiveOf')
            t2 = t
            if corrective is not None:
                t2 = dict(t)
                t2['correctiveOf'] = None
            insert_task_rows(conn, t2)
            if corrective is not None:
                conn.execute('UPDATE tasks SET corrective_of=? WHERE id=?', (str(corrective), tid))
            replaced += 1
    return {'replaced': replaced, 'removed': removed}


def sync_top_meta(conn, legacy):
    state = legacy['tasks_state'] if isinstance(legacy['tasks_state'], dict) else {}
    health = state.get('health')
    set_meta(conn, 'project', state.get('project'))
    set_meta(conn, 'max_parallel', state.get('maxParallel'))
    set_meta(conn, 'state_version', state.get('version'))
    set_meta(conn, 'created_at', state.get('createdAt'))
    set_meta(conn, 'updated_at', state.get('updatedAt'))
    set_meta(conn, 'health_json', json.dumps(health) if health is not None else None)
    set_meta(conn, 'engine_version', legacy.get('engine_version'))


class DivergenceError(Exception):
    """Hash-guard divergence (exit code 3)."""


def run_sync(args, legacy):
    harness = legacy['harness']
    db_path = os.path.join(harness, 'state.db')
    if not os.path.isfile(db_path):
        print('ERROR: state.db missing; dual-write is dormant (run: harness.ps1 migrate)', file=sys.stderr)
        return 2
    try:
        conn = open_db(db_path)
    except sqlite3.Error as e:
        print('ERROR: cannot open state.db for writing: %s' % e, file=sys.stderr)
        return 2
    evidence_synced = False
    try:
        if not has_schema(conn):
            print('ERROR: state.db has no schema; run: harness.ps1 migrate -Force', file=sys.stderr)
            return 2
        uv = schema_version(conn)
        if uv != SCHEMA_VERSION:
            print('ERROR: state.db schema v%d != supported v%d; run: harness.ps1 migrate -Force'
                  % (uv, SCHEMA_VERSION), file=sys.stderr)
            return 2
        conn.execute('BEGIN IMMEDIATE')
        try:
            if args.rebase:
                clear_all(conn)
                import_all(conn, legacy)
                evidence_synced = True
            else:
                stored_t = get_meta(conn, 'legacy_import_sha256_tasks')
                stored_j = get_meta(conn, 'legacy_import_sha256_journal')
                if args.expect_tasks_sha256 and stored_t != args.expect_tasks_sha256:
                    conn.rollback()
                    print('ERROR: hash guard: tasks.json changed behind the mirror '
                          '(mirror=%s now=%s)' % (stored_t, args.expect_tasks_sha256), file=sys.stderr)
                    return 3
                if args.expect_journal_sha256 and stored_j != args.expect_journal_sha256:
                    conn.rollback()
                    print('ERROR: hash guard: journal.jsonl changed behind the mirror '
                          '(mirror=%s now=%s)' % (stored_j, args.expect_journal_sha256), file=sys.stderr)
                    return 3
                sync_journal(conn, legacy)
                sync_tasks(conn, legacy)
                sync_top_meta(conn, legacy)
                if args.evidence or evidence_changed(conn, harness):
                    conn.execute('DELETE FROM checkpoint_files')
                    conn.execute('DELETE FROM checkpoint_manifests')
                    conn.execute('DELETE FROM admission_records')
                    import_evidence(conn, harness, legacy_task_ids(legacy))
                    evidence_synced = True
            report = validate_board(conn, legacy, include_evidence=evidence_synced)
            if report.get('hard_errors'):
                conn.rollback()
                _print_report(report, 'ERROR: state mirror parity failed; nothing committed')
                return 1
            gen = int(get_meta(conn, 'mirror_generation') or 0) + 1
            set_meta(conn, 'legacy_import_sha256_tasks', legacy['tasks_sha256'])
            set_meta(conn, 'legacy_import_sha256_journal', legacy['journal_sha256'])
            set_meta(conn, 'mirror_generation', gen)
            set_meta(conn, 'mirror_state', 'in-sync')
            set_meta(conn, 'mirror_updated_at', _now())
            set_meta(conn, 'authoritative_store', 'legacy-json')
            conn.commit()
        except DivergenceError as e:
            conn.rollback()
            print('ERROR: hash guard: %s' % e, file=sys.stderr)
            return 3
        except sqlite3.Error as e:
            try:
                conn.rollback()
            except Exception:
                pass
            print('ERROR: state mirror write failed (rolled back): %s' % e, file=sys.stderr)
            return 1
        except Exception:
            conn.rollback()
            raise
    finally:
        conn.close()

    summary = {
        'mode': 'sync',
        'ok': True,
        'tasks_sha256': legacy['tasks_sha256'],
        'journal_sha256': legacy['journal_sha256'],
        'generation': gen,
        'tasks': len(legacy['tasks_list']),
        'journal_events': len(legacy['events']),
        'evidence_synced': evidence_synced,
    }
    if args.json_out:
        print(json.dumps(summary))
    else:
        print('state mirror in sync: tasks=%d journal=%d generation=%d'
              % (summary['tasks'], summary['journal_events'], summary['generation']))
    return 0


# ---------------------------------------------------------------- guard (Phase 2)

def run_guard(args, legacy):
    harness = legacy['harness']
    db_path = os.path.join(harness, 'state.db')
    if not os.path.isfile(db_path):
        print('ERROR: state.db missing (no mirror to guard): %s' % db_path, file=sys.stderr)
        return 2
    try:
        conn = open_db_ro(db_path)
    except sqlite3.Error as e:
        print('ERROR: cannot open state.db read-only: %s' % e, file=sys.stderr)
        return 2
    try:
        if not has_schema(conn):
            print('ERROR: state.db has no schema; run: harness.ps1 migrate -Force', file=sys.stderr)
            return 2
        uv = schema_version(conn)
        if uv != SCHEMA_VERSION:
            print('ERROR: state.db schema v%d != supported v%d; run: harness.ps1 migrate -Force'
                  % (uv, SCHEMA_VERSION), file=sys.stderr)
            return 2
        stored_t = get_meta(conn, 'legacy_import_sha256_tasks')
        stored_j = get_meta(conn, 'legacy_import_sha256_journal')
        if stored_t != legacy['tasks_sha256'] or stored_j != legacy['journal_sha256']:
            print('ERROR: hash guard tripped: legacy files changed behind the mirror '
                  '(tasks mirror=%s now=%s; journal mirror=%s now=%s)'
                  % (stored_t, legacy['tasks_sha256'], stored_j, legacy['journal_sha256']), file=sys.stderr)
            return 3
        qc = conn.execute('PRAGMA quick_check').fetchone()[0]
        if qc != 'ok':
            print('ERROR: state.db quick_check failed: %s' % qc, file=sys.stderr)
            return 1
        report = validate_board(conn, legacy, include_evidence=False)
        if report.get('hard_errors'):
            _print_report(report, 'ERROR: state mirror parity failed')
            return 1
        summary = {
            'mode': 'guard',
            'ok': True,
            'tasks': len(legacy['tasks_list']),
            'journal_events': len(legacy['events']),
            'tasks_sha256': legacy['tasks_sha256'],
            'journal_sha256': legacy['journal_sha256'],
            'status_counts': report.get('status_counts'),
            'replayable': report.get('replayable_count'),
            'not_replayable': report.get('not_replayable_count'),
            'hard_errors': [],
        }
        if args.json_out:
            print(json.dumps(summary))
        else:
            print('state mirror verified: tasks=%d journal=%d tasks_sha256=%s'
                  % (summary['tasks'], summary['journal_events'], summary['tasks_sha256']))
        return 0
    finally:
        conn.close()


# ---------------------------------------------------------------- main

def main(argv=None):
    ap = argparse.ArgumentParser(description='Harness SQLite state index / dual-write mirror')
    ap.add_argument('--project', required=True)
    ap.add_argument('--output', default=None)
    ap.add_argument('--mode', choices=['build', 'check', 'sync', 'guard'], default='build')
    ap.add_argument('--force', action='store_true')
    ap.add_argument('--keep', action='store_true')
    ap.add_argument('--json', action='store_true', dest='json_out')
    ap.add_argument('--expect-tasks-sha256', default=None)
    ap.add_argument('--expect-journal-sha256', default=None)
    ap.add_argument('--evidence', action='store_true')
    ap.add_argument('--rebase', action='store_true')
    ap.add_argument('--engine-version', default=None)
    args = ap.parse_args(argv)

    try:
        legacy = load_legacy(args.project)
    except LegacyError as e:
        print('ERROR: %s' % e, file=sys.stderr)
        return 2
    legacy['engine_version'] = args.engine_version
    if args.mode in ('build', 'check'):
        return run_build(args, legacy)
    if args.mode == 'sync':
        return run_sync(args, legacy)
    return run_guard(args, legacy)


if __name__ == '__main__':
    sys.exit(main())
