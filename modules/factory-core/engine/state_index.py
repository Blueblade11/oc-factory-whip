#!/usr/bin/env python3
# state_index.py - Phase 1 read-only SQLite state index for the harness board.
#
# Builds .harness/state.index.db from the authoritative legacy files
# (tasks.json + journal.jsonl + checkpoint/admission manifests). Python stdlib
# only (sqlite3). Invoked by harness.ps1 (state-index / migrate commands).
#
# Exit codes: 0 success, 1 validation failure, 2 unreadable/missing input.

import argparse
import datetime
import glob
import hashlib
import json
import os
import re
import sqlite3
import sys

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
  tokens       TEXT,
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
  manifest_path         TEXT NOT NULL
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
"""


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(65536), b''):
            h.update(chunk)
    return h.hexdigest()


def norm_file_path(p):
    return p.strip().replace('/', '\\').lower().strip()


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
             'unblock', 'pause', 'resume', 'retitle', 'checkpoint', 'event',
             'receipt', 'merge-admission', 'restore', 'stats', 'issue-map',
             'update', 'reap', 'report'}
    if cmd not in known:
        return (0, 'unknown cmd type')
    if cmd == 'claim':
        if 'pid=' not in (detail or ''):
            return (0, "legacy claim (no pid=)")
    if cmd in ('verify', 'verify-fail'):
        if 'by=' not in (detail or ''):
            return (0, "legacy verify (no by=)")
    if cmd == 'decision':
        return (0, 'unknown event type')
    return (1, None)


def _now():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def read_engine_version_from_harness(harness_ps1_path):
    try:
        with open(harness_ps1_path, 'r', encoding='utf-8-sig') as f:
            text = f.read()
        m = re.search(r"(?m)^\s*\$script:EngineVersion\s*=\s*'([^']+)'", text)
        return m.group(1) if m else None
    except Exception:
        return None


def read_state_schema_version_from_harness(harness_ps1_path):
    try:
        with open(harness_ps1_path, 'r', encoding='utf-8-sig') as f:
            text = f.read()
        m = re.search(r"(?m)^\s*\$script:HarnessVersion\s*=\s*(\d+)", text)
        return int(m.group(1)) if m else None
    except Exception:
        return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--project', required=True)
    ap.add_argument('--output', default=None)
    ap.add_argument('--mode', choices=['build', 'check'], default='build')
    ap.add_argument('--force', action='store_true')
    ap.add_argument('--keep', action='store_true')
    ap.add_argument('--json', action='store_true', dest='json_out')
    ap.add_argument('--engine-version', default=None)
    ap.add_argument('--state-schema-version', default=None, type=int)
    args = ap.parse_args()

    engine_version = args.engine_version
    state_schema_version = args.state_schema_version
    harness_ps1 = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'harness.ps1')
    if not engine_version:
        engine_version = read_engine_version_from_harness(harness_ps1)
    if not engine_version:
        engine_version = 'unknown'
    if state_schema_version is None:
        state_schema_version = read_state_schema_version_from_harness(harness_ps1)
    if state_schema_version is None:
        state_schema_version = 1

    project = os.path.abspath(args.project)
    harness = os.path.join(project, '.harness')
    if not os.path.isdir(harness):
        print('ERROR: harness dir not found: %s' % harness, file=sys.stderr)
        sys.exit(2)

    tasks_path = os.path.join(harness, 'tasks.json')
    journal_path = os.path.join(harness, 'journal.jsonl')

    if not os.path.isfile(tasks_path):
        print('ERROR: tasks.json missing: %s' % tasks_path, file=sys.stderr)
        sys.exit(2)
    if not os.path.isfile(journal_path):
        print('ERROR: journal.jsonl missing: %s' % journal_path, file=sys.stderr)
        sys.exit(2)

    try:
        with open(tasks_path, 'r', encoding='utf-8-sig') as f:
            tasks_raw_text = f.read()
        tasks_state = json.loads(tasks_raw_text)
    except Exception as e:
        print('ERROR: cannot parse tasks.json: %s' % e, file=sys.stderr)
        sys.exit(2)

    tasks_list = []
    if isinstance(tasks_state, dict):
        tasks_list = tasks_state.get('tasks', []) or []
    elif isinstance(tasks_state, list):
        tasks_list = tasks_state

    try:
        with open(journal_path, 'r', encoding='utf-8-sig') as f:
            journal_lines = f.read().splitlines()
    except Exception as e:
        print('ERROR: cannot read journal.jsonl: %s' % e, file=sys.stderr)
        sys.exit(2)

    parsed_events = []
    for idx, line in enumerate(journal_lines, start=1):
        if line == '':
            continue
        try:
            obj = json.loads(line)
        except Exception as e:
            print('ERROR: unparseable journal line %d: %s' % (idx, e), file=sys.stderr)
            sys.exit(2)
        if not isinstance(obj, dict):
            print('ERROR: journal line %d not an object' % idx, file=sys.stderr)
            sys.exit(2)
        for k in ('at', 'cmd', 'task', 'detail'):
            if k not in obj:
                print('ERROR: journal line %d missing field %s' % (idx, k), file=sys.stderr)
                sys.exit(2)
        parsed_events.append((idx, line, obj))

    final_output = args.output
    if not final_output:
        final_output = os.path.join(harness, 'state.index.db')
    final_output = os.path.abspath(final_output)

    if args.mode == 'build' and os.path.exists(final_output) and not args.force:
        print('ERROR: output DB already exists; use -Force to re-import: %s' % final_output, file=sys.stderr)
        sys.exit(1)

    pid = os.getpid()
    temp_db = os.path.join(harness, 'state.db.tmp-%d' % pid)
    for p in (temp_db, temp_db + '-wal', temp_db + '-shm'):
        try:
            if os.path.exists(p):
                os.remove(p)
        except Exception:
            pass

    errors = []
    report = {}
    try:
        conn = sqlite3.connect(temp_db)
        conn.execute('PRAGMA foreign_keys = ON')
        conn.executescript(DDL)
        cur = conn.cursor()

        meta = {
            'project': tasks_state.get('project') if isinstance(tasks_state, dict) else None,
            'max_parallel': tasks_state.get('maxParallel') if isinstance(tasks_state, dict) else None,
            'engine_version': engine_version,
            'state_schema_version': state_schema_version,
            'sqlite_version': sqlite3.sqlite_version,
            'created_at': tasks_state.get('createdAt') if isinstance(tasks_state, dict) else None,
            'updated_at': tasks_state.get('updatedAt') if isinstance(tasks_state, dict) else None,
            'authoritative_store': 'legacy-json',
            'legacy_import_sha256_tasks': sha256_file(tasks_path),
            'legacy_import_sha256_journal': sha256_file(journal_path),
        }
        for k, v in meta.items():
            cur.execute('INSERT INTO board_meta(key,value) VALUES (?,?)', (k, None if v is None else str(v)))

        cur.execute("INSERT INTO schema_migrations(version, applied_at, description) VALUES (?,?,?)",
                    (1, _now(), 'Phase 1 read-only state index'))

        task_ids = set()
        for t in tasks_list:
            if not isinstance(t, dict):
                continue
            tid = t.get('id')
            if not tid:
                continue
            task_ids.add(tid)
            cur.execute("""INSERT INTO tasks(
              id,title,description,outcome,accept,agent,priority,status,attempts,max_attempts,
              paused,block_reason,notes,corrective_of,task_kind,assigned_agent,agent_slot,claimed_at,
              worker_pid,worker_pid_start,impl_done_at,failed_at,last_failure_kind,failure_reason,
              root_cause,reaped_at,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                (
                    tid,
                    t.get('title') or '',
                    t.get('description') or '',
                    t.get('outcome') or '',
                    t.get('accept') or '',
                    t.get('agent') or 'implementer',
                    int(t.get('priority', 5) or 5),
                    t.get('status') or 'Pending',
                    int(t.get('attempts', 0) or 0),
                    int(t.get('maxAttempts', 3) or 3),
                    1 if t.get('paused') else 0,
                    t.get('blockReason'),
                    t.get('notes'),
                    t.get('correctiveOf'),
                    t.get('taskKind'),
                    t.get('assignedAgent'),
                    t.get('agentSlot'),
                    t.get('claimedAt'),
                    t.get('workerPid'),
                    t.get('workerPidStart'),
                    t.get('implDoneAt'),
                    t.get('failedAt'),
                    t.get('lastFailureKind'),
                    t.get('failureReason'),
                    t.get('rootCause'),
                    t.get('reapedAt'),
                    t.get('createdAt') or _now(),
                    t.get('updatedAt') or _now(),
                ))
            for dep in (t.get('deps') or []):
                cur.execute('INSERT OR IGNORE INTO task_deps(task_id,dep_id) VALUES (?,?)', (tid, dep))
            for fp in (t.get('files') or []):
                cur.execute('INSERT OR IGNORE INTO task_files(task_id,path,normalized) VALUES (?,?,?)',
                            (tid, fp, norm_file_path(fp)))
            for st in (t.get('verify') or []):
                try:
                    cur.execute('INSERT OR IGNORE INTO task_verify_stages(task_id,stage) VALUES (?,?)', (tid, int(st)))
                except Exception:
                    pass
            ro = t.get('receiptOps') or []
            spec = ','.join([str(x) for x in ro if x])
            ordinal = 0
            if spec:
                for entry in [e.strip() for e in spec.split(',') if e.strip()]:
                    parsed = parse_receipt_op_entry(entry)
                    if parsed is None:
                        continue
                    name, vr, arts = parsed
                    cur.execute("""INSERT OR IGNORE INTO task_receipt_ops(task_id,ordinal,name,verify_required,artifacts_json)
                                   VALUES (?,?,?,?,?)""",
                                (tid, ordinal, name, vr, json.dumps(arts)))
                    ordinal += 1
            h = t.get('handoff')
            if isinstance(h, dict):
                cur.execute("""INSERT INTO handoffs(task_id,files,commands,tests,failures,assumptions,verify_needs,branch,commit_hash,receipts,at)
                               VALUES (?,?,?,?,?,?,?,?,?,?,?)""",
                    (tid, h.get('files'), h.get('commands'), h.get('tests'), h.get('failures'),
                     h.get('assumptions'), h.get('verifyNeeds'), h.get('branch'), h.get('commit'),
                     h.get('receipts'), h.get('at')))
            u = t.get('usage')
            if isinstance(u, dict):
                cur.execute('INSERT INTO task_usage(task_id,tokens,raw,at) VALUES (?,?,?,?)',
                            (tid, u.get('tokens'), u.get('raw'), u.get('at')))
            for d in (t.get('deliverables') or []):
                cur.execute('INSERT OR IGNORE INTO deliverables(task_id,ref) VALUES (?,?)', (tid, d))
            ver_recs = []
            for rec in (t.get('verification') or []):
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
                ver_recs.append({
                    'stage': stage,
                    'result': result,
                    'note': rec.get('note') or '',
                    'evidence': rec.get('evidence') or '',
                    'by_agent': rec.get('by'),
                    'tokens': rec.get('usage') or rec.get('tokens'),
                    'at': rec.get('at') or _now(),
                })
            # Mark history: if multiple records exist for the same stage, keep the last as current
            # (superseded=0) and mark earlier ones superseded=1. This preserves imported history
            # gracefully and satisfies ux_verif_current (unique current row per task/stage).
            last_idx_by_stage = {}
            for i, vr in enumerate(ver_recs):
                last_idx_by_stage[vr['stage']] = i
            for i, vr in enumerate(ver_recs):
                superseded = 0 if last_idx_by_stage.get(vr['stage']) == i else 1
                cur.execute("""INSERT INTO verification_records(task_id,stage,result,note,evidence,by_agent,tokens,at,superseded)
                               VALUES (?,?,?,?,?,?,?,?,?)""",
                    (tid, vr['stage'], vr['result'], vr['note'], vr['evidence'],
                     vr['by_agent'], vr['tokens'], vr['at'], superseded))

        for (idx, line, obj) in parsed_events:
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
            cur.execute("""INSERT INTO journal_events(at,cmd,task_id,detail,raw_json,replayable,replay_error,engine_version)
                           VALUES (?,?,?,?,?,?,?,?)""",
                        (at, str(cmd), task_id_val, detail, line, rp, rerr, engine_version))
            je_seq = cur.lastrowid
            if str(cmd) == 'receipt':
                m = re.match(r"^op=(\S+) kind=(invoke|result|verify) status=(ok|error|ambiguous|-) by='(.*)' evidence='(.*)' expect='(.*)' detail='(.*)'$", detail)
                if m:
                    cur.execute("""INSERT INTO receipts(journal_seq,task_id,op,kind,status,by_agent,evidence,expect,detail,at)
                                   VALUES (?,?,?,?,?,?,?,?,?,?)""",
                                (je_seq, task_id_val or '', m.group(1), m.group(2), m.group(3),
                                 m.group(4), m.group(5), m.group(6), m.group(7), at))
            if str(cmd) == 'event':
                tmatch = re.match(r"type=(\S+)(?:\s+detail=(.*))?$", detail)
                if tmatch:
                    etype = tmatch.group(1)
                    edetail = tmatch.group(2)
                else:
                    etype = 'note'
                    edetail = detail
                cur.execute("""INSERT INTO audit_events(journal_seq,at,type,task_id,detail) VALUES (?,?,?,?,?)""",
                            (je_seq, at, etype, task_id_val, edetail))
            if str(cmd) == 'restore':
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
                cur.execute("""INSERT INTO restores(journal_seq,task_id,commit_hash,branch,files,applied,forced,reason,at)
                               VALUES (?,?,?,?,?,?,?,?,?)""",
                            (je_seq, task_id_val or '', commit, branch, files, applied, forced, reason, at))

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
                branch = man.get('branch')
                commit = man.get('commit')
                engine_version = man.get('engineVersion')
                created_at = man.get('createdAt')
                updated_at = man.get('updatedAt')
                merge = man.get('merge')
                merge_at = merge.get('at') if isinstance(merge, dict) else None
                merge_ref = merge.get('ref') if isinstance(merge, dict) else None
                merge_detail = merge.get('detail') if isinstance(merge, dict) else None
                merge_admission = merge.get('admissionRecord') if isinstance(merge, dict) else None
                last_restore = man.get('lastRestore')
                last_restore_json = json.dumps(last_restore) if last_restore is not None else None
                cur.execute("""INSERT OR REPLACE INTO checkpoint_manifests(
                  task_id,branch,commit_hash,engine_version,created_at,updated_at,merge_at,merge_ref,
                  merge_detail,merge_admission_record,last_restore_json,manifest_json,manifest_path)
                  VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                    (tid, branch, commit, engine_version, created_at, updated_at, merge_at, merge_ref,
                     merge_detail, merge_admission, last_restore_json, raw, mpath))
                for kind, key in (('declared', 'declaredFiles'), ('changed', 'changedFiles')):
                    for fp in (man.get(key) or []):
                        cur.execute('INSERT OR IGNORE INTO checkpoint_files(task_id,kind,path) VALUES (?,?,?)',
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
                base = rec.get('base')
                head = rec.get('head')
                diff_source = rec.get('diffSource')
                ev = rec.get('engineVersion')
                generated_at = rec.get('generatedAt') or _now()
                reasons = rec.get('reasons') or []
                overlaps = rec.get('overlaps') or []
                flags = rec.get('interfaceFlags') or rec.get('flags') or []
                coverage = rec.get('coverage')
                changed = rec.get('changedFiles') or []
                record_path = rec.get('recordPath') or rpath
                cur.execute("""INSERT OR REPLACE INTO admission_records(
                  task_id,ref,verdict,base,head,diff_source,engine_version,generated_at,
                  reasons_json,overlaps_json,flags_json,coverage_json,changed_files_json,record_path,record_json)
                  VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                    (tid, ref, verdict, base, head, diff_source, ev, generated_at,
                     json.dumps(reasons), json.dumps(overlaps), json.dumps(flags),
                     json.dumps(coverage) if coverage is not None else None,
                     json.dumps(changed), record_path, raw))

        conn.commit()

        # Validation
        report = validate(conn, tasks_list, parsed_events, harness, task_ids)
        ic = conn.execute('PRAGMA integrity_check').fetchone()
        fk = conn.execute('PRAGMA foreign_key_check').fetchall()
        report['integrity_check'] = ic[0] if ic else None
        report['foreign_key_check'] = fk
        if report['integrity_check'] != 'ok':
            errors.append('integrity_check != ok')
        if fk:
            errors.append('foreign_key_check non-empty')
        if report.get('hard_errors'):
            errors.extend(report['hard_errors'])

        conn.commit()
    except Exception as e:
        try:
            conn.close()
        except Exception:
            pass
        for p in (temp_db, temp_db + '-wal', temp_db + '-shm'):
            try:
                if os.path.exists(p):
                    os.remove(p)
            except Exception:
                pass
        print('ERROR: build failed: %s' % e, file=sys.stderr)
        sys.exit(2)

    def cnt(table):
        return conn.execute('SELECT COUNT(*) FROM %s' % table).fetchone()[0]
    tables = ['tasks', 'task_deps', 'task_files', 'task_verify_stages', 'task_receipt_ops',
              'handoffs', 'task_usage', 'deliverables', 'verification_records', 'journal_events',
              'receipts', 'checkpoint_manifests', 'checkpoint_files', 'admission_records',
              'restores', 'audit_events']
    counts = {t: cnt(t) for t in tables}

    conn.close()
    db_size = os.path.getsize(temp_db) if os.path.exists(temp_db) else 0

    success = (len(errors) == 0)

    summary = {
        'source_hashes': {
            'tasks_json': sha256_file(tasks_path),
            'journal_jsonl': sha256_file(journal_path),
        },
        'tasks_count': len(tasks_list),
        'journal_events': len(parsed_events),
        'counts': counts,
        'validation': report,
        'integrity_check': report.get('integrity_check'),
        'foreign_key_check_count': len(report.get('foreign_key_check') or []),
        'replayable': report.get('replayable_count'),
        'not_replayable': report.get('not_replayable_count'),
        'db_size': db_size,
        'errors': errors,
        'exit_code': 0 if success else 1,
    }

    if args.json_out:
        print(json.dumps(summary))
    else:
        print('state-index: source tasks=%d journal=%d' % (len(tasks_list), len(parsed_events)))
        print('tables: ' + ', '.join('%s=%d' % (k, v) for k, v in counts.items()))
        print('integrity_check=%s foreign_key_check=%d' % (summary['integrity_check'], len(report.get('foreign_key_check') or [])))
        print('replayable=%d not_replayable=%d' % (report.get('replayable_count', 0), report.get('not_replayable_count', 0)))
        if errors:
            for e in errors:
                print('ERROR: %s' % e, file=sys.stderr)
        print('db_size=%d' % db_size)

    if not success:
        for p in (temp_db, temp_db + '-wal', temp_db + '-shm'):
            try:
                if os.path.exists(p):
                    os.remove(p)
            except Exception:
                pass
        sys.exit(1)

    if args.mode == 'check':
        if not args.keep:
            for p in (temp_db, temp_db + '-wal', temp_db + '-shm'):
                try:
                    if os.path.exists(p):
                        os.remove(p)
                except Exception:
                    pass
        sys.exit(0)
    else:
        try:
            if os.path.exists(final_output):
                os.remove(final_output)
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
            sys.exit(2)
        sys.exit(0)


def _project_task_from_db(conn, tid):
    row = conn.execute("SELECT * FROM tasks WHERE id=?", (tid,)).fetchone()
    if not row:
        return None
    cols = [d[1] for d in conn.execute("PRAGMA table_info(tasks)").fetchall()]
    t = dict(zip(cols, row))
    out = {
        'id': t['id'],
        'title': t['title'],
        'description': t['description'],
        'outcome': t['outcome'],
        'accept': t['accept'],
        'agent': t['agent'],
        'deps': [r[0] for r in conn.execute('SELECT dep_id FROM task_deps WHERE task_id=? ORDER BY rowid', (tid,)).fetchall()],
        'priority': int(t['priority']),
        'status': t['status'],
        'attempts': int(t['attempts']),
        'maxAttempts': int(t['max_attempts']),
        'files': [r[0] for r in conn.execute('SELECT path FROM task_files WHERE task_id=? ORDER BY rowid', (tid,)).fetchall()],
        'verify': [int(r[0]) for r in conn.execute('SELECT stage FROM task_verify_stages WHERE task_id=? ORDER BY stage', (tid,)).fetchall()],
        'createdAt': t['created_at'],
        'updatedAt': t['updated_at'],
    }
    if t['paused'] is not None and int(t['paused']) != 0:
        out['paused'] = True
    opt_map = {
        'block_reason':'blockReason','notes':'notes','corrective_of':'correctiveOf','task_kind':'taskKind',
        'assigned_agent':'assignedAgent','agent_slot':'agentSlot','claimed_at':'claimedAt',
        'worker_pid':'workerPid','worker_pid_start':'workerPidStart','impl_done_at':'implDoneAt',
        'failed_at':'failedAt','last_failure_kind':'lastFailureKind','failure_reason':'failureReason',
        'root_cause':'rootCause','reaped_at':'reapedAt'
    }
    for col, key in opt_map.items():
        v = t[col]
        if v is not None:
            out[key] = int(v) if col == 'worker_pid' else v
    ro_rows = conn.execute('SELECT name,verify_required,artifacts_json FROM task_receipt_ops WHERE task_id=? ORDER BY ordinal', (tid,)).fetchall()
    if ro_rows:
        ops = []
        for name, vr, arts_json in ro_rows:
            entry = name
            if int(vr): entry += ':verify'
            try: arts = json.loads(arts_json) if arts_json else []
            except Exception: arts = []
            if arts: entry += '~' + '|'.join(str(a) for a in arts)
            ops.append(entry)
        out['receiptOps'] = ops
    h = conn.execute('SELECT files,commands,tests,failures,assumptions,verify_needs,branch,commit_hash,receipts,at FROM handoffs WHERE task_id=?', (tid,)).fetchone()
    if h:
        keys = ['files','commands','tests','failures','assumptions','verifyNeeds','branch','commit','receipts','at']
        hd = {k:v for k,v in zip(keys, list(h)) if v is not None}
        if hd: out['handoff'] = hd
    u = conn.execute('SELECT tokens,raw,at FROM task_usage WHERE task_id=?', (tid,)).fetchone()
    if u:
        ud = {}
        if u[0] is not None: ud['tokens'] = u[0]
        if u[1] is not None: ud['raw'] = u[1]
        if u[2] is not None: ud['at'] = u[2]
        if ud: out['usage'] = ud
    dels = [r[0] for r in conn.execute('SELECT ref FROM deliverables WHERE task_id=? ORDER BY rowid', (tid,)).fetchall()]
    if dels: out['deliverables'] = dels
    # Project ALL verification records (including superseded history) in insertion order so
    # canonical round-trip equality matches the source snapshot. Current-record parity is
    # validated separately via the superseded=0 view/check.
    vr_rows = conn.execute('SELECT stage,result,note,evidence,by_agent,tokens,at FROM verification_records WHERE task_id=? ORDER BY seq', (tid,)).fetchall()
    if vr_rows:
        vlist = []
        for stage, result, note, evidence, by_agent, tokens, at in vr_rows:
            vr = {'stage': int(stage), 'result': result, 'note': note or '', 'evidence': evidence or '', 'at': at}
            if by_agent is not None: vr['by'] = by_agent
            if tokens is not None: vr['usage'] = tokens
            vlist.append(vr)
        out['verification'] = vlist
    return out


def _normalize_task_for_compare(t):
    if not isinstance(t, dict): return t
    x = json.loads(json.dumps(t))
    # Normalize paused: absent and False equivalent
    if 'paused' in x and not x['paused']:
        x.pop('paused', None)
    # Normalize common optional fields: None/null and absent equivalent
    for k in list(x.keys()):
        if x[k] is None:
            x.pop(k, None)
    for k in ('deps','files','verify'):
        if k not in x: x[k] = []
    if 'receiptOps' in x and not x['receiptOps']:
        x.pop('receiptOps', None)
    if 'verification' in x and isinstance(x['verification'], list):
        nv = []
        for rec in x['verification']:
            if not isinstance(rec, dict):
                nv.append(rec); continue
            rr = dict(rec)
            if 'tokens' in rr and 'usage' not in rr:
                rr['usage'] = rr.pop('tokens')
            # drop None-valued optional keys in verification records
            for rk in list(rr.keys()):
                if rr[rk] is None:
                    rr.pop(rk, None)
            nv.append(rr)
        x['verification'] = nv
        if not x['verification']:
            x.pop('verification', None)
    if 'handoff' in x and isinstance(x['handoff'], dict):
        x['handoff'] = {k:v for k,v in x['handoff'].items() if v is not None}
        if not x['handoff']:
            x.pop('handoff', None)
    elif 'handoff' in x and (x['handoff'] is None or x['handoff'] == {}):
        x.pop('handoff', None)
    if 'usage' in x and isinstance(x['usage'], dict):
        x['usage'] = {k:v for k,v in x['usage'].items() if v is not None}
        if not x['usage']:
            x.pop('usage', None)
    elif 'usage' in x and (x['usage'] is None or x['usage'] == {}):
        x.pop('usage', None)
    if 'deliverables' in x and not x['deliverables']:
        x.pop('deliverables', None)
    return x


def _diff_paths(a, b, path=''):
    diffs = []
    if isinstance(a, dict) and isinstance(b, dict):
        for k in sorted(set(a.keys()) | set(b.keys())):
            p = (path + '.' + k) if path else k
            if k not in a: diffs.append(p + ' (missing in source)')
            elif k not in b: diffs.append(p + ' (missing in db)')
            else: diffs.extend(_diff_paths(a[k], b[k], p))
    elif isinstance(a, list) and isinstance(b, list):
        if len(a) != len(b):
            diffs.append((path or '<root>') + (' len %d!=%d' % (len(a), len(b))))
        for i in range(min(len(a), len(b))):
            diffs.extend(_diff_paths(a[i], b[i], (path or '') + '[%d]' % i))
    else:
        if a != b:
            diffs.append((path or '<root>'))
    return diffs


def validate(conn, tasks_list, parsed_events, harness, task_ids):
    report = {}
    hard_errors = []

    db_ids = set(r[0] for r in conn.execute('SELECT id FROM tasks').fetchall())
    src_ids = set(t.get('id') for t in tasks_list if isinstance(t, dict) and t.get('id'))
    report['task_set_match'] = (db_ids == src_ids)
    if db_ids != src_ids:
        hard_errors.append('task set mismatch (missing/extra)')
    report['task_count_src'] = len(src_ids)
    report['task_count_db'] = len(db_ids)

    rows = conn.execute('SELECT status, COUNT(*) FROM tasks GROUP BY status').fetchall()
    db_status = {r[0]: r[1] for r in rows}
    src_status = {}
    for t in tasks_list:
        if not isinstance(t, dict): continue
        s = t.get('status') or 'Pending'
        src_status[s] = src_status.get(s, 0) + 1
    report['status_counts'] = db_status
    report['status_counts_src'] = src_status
    report['status_counts_match'] = (db_status == src_status)
    if db_status != src_status:
        hard_errors.append('status counts mismatch')

    self_deps = conn.execute('SELECT COUNT(*) FROM task_deps WHERE task_id=dep_id').fetchone()[0]
    report['self_deps'] = self_deps
    if self_deps:
        hard_errors.append('self-dependency found')
    missing = conn.execute("""SELECT COUNT(*) FROM task_deps d LEFT JOIN tasks t ON d.dep_id=t.id WHERE t.id IS NULL""").fetchone()[0]
    report['missing_dep_targets'] = missing
    if missing:
        hard_errors.append('missing dependency targets')
    dep_count_db = conn.execute('SELECT COUNT(*) FROM task_deps').fetchone()[0]
    dep_count_src = sum(len(t.get('deps') or []) for t in tasks_list if isinstance(t, dict))
    report['dep_count_db'] = dep_count_db
    report['dep_count_src'] = dep_count_src
    if dep_count_db != dep_count_src:
        hard_errors.append('dependency count mismatch')
    adj = {}
    for tid, dep in conn.execute('SELECT task_id, dep_id FROM task_deps').fetchall():
        adj.setdefault(tid, []).append(dep)
    WHITE, GRAY, BLACK = 0, 1, 2
    color = {n: WHITE for n in src_ids}
    has_cycle = [False]
    sys.setrecursionlimit(10000)
    def dfs(u):
        color[u] = GRAY
        for v in adj.get(u, []):
            if v not in color:
                continue
            if color.get(v, WHITE) == GRAY:
                has_cycle[0] = True
                return
            if color.get(v, WHITE) == WHITE:
                dfs(v)
                if has_cycle[0]:
                    return
        color[u] = BLACK
    for n in list(src_ids):
        if color.get(n, WHITE) == WHITE:
            dfs(n)
            if has_cycle[0]:
                break
    report['has_cycle'] = has_cycle[0]
    if has_cycle[0]:
        hard_errors.append('dependency cycle found')

    vcount = conn.execute('SELECT COUNT(*) FROM verification_records').fetchone()[0]
    src_vcount = sum(len(t.get('verification') or []) for t in tasks_list if isinstance(t, dict))
    report['verification_records_db'] = vcount
    report['verification_records_src'] = src_vcount
    if vcount != src_vcount:
        hard_errors.append('verification record count mismatch')
    bad_stages = conn.execute('SELECT task_id, stage FROM task_verify_stages WHERE stage < 1 OR stage > 6').fetchall()
    report['bad_declared_stages'] = len(bad_stages)
    if bad_stages:
        hard_errors.append('declared verify stage out of range')
    ver_mismatches = []
    for t in tasks_list:
        if not isinstance(t, dict): continue
        tid = t.get('id')
        if not tid: continue
        src_recs = [r for r in (t.get('verification') or []) if isinstance(r, dict)]
        last_by_stage = {}
        for rec in src_recs:
            try: stg = int(rec.get('stage'))
            except Exception: continue
            last_by_stage[stg] = rec
        db_cur = conn.execute('SELECT stage,result,note,evidence,by_agent,tokens,at FROM verification_records WHERE task_id=? AND superseded=0 ORDER BY stage', (tid,)).fetchall()
        db_map = {int(r[0]): {'stage':int(r[0]),'result':r[1],'note':r[2] or '','evidence':r[3] or '','by':r[4],'usage':r[5],'at':r[6]} for r in db_cur}
        src_map = {}
        for stg, rec in last_by_stage.items():
            src_map[int(stg)] = {'stage':int(stg),'result':rec.get('result') or 'pass','note':rec.get('note') or '','evidence':rec.get('evidence') or '','by':rec.get('by'),'usage':rec.get('usage') or rec.get('tokens'),'at':rec.get('at')}
        def _nv(x):
            y = dict(x)
            if y.get('by') is None: y.pop('by', None)
            if y.get('usage') is None: y.pop('usage', None)
            if y.get('at') is None: y.pop('at', None)
            return y
        if set(src_map.keys()) != set(db_map.keys()) or any(_nv(src_map[k]) != _nv(db_map[k]) for k in src_map):
            ver_mismatches.append(tid)
        if len(ver_mismatches) >= 50: break
    report['verification_current_mismatches'] = ver_mismatches[:50]
    if ver_mismatches:
        hard_errors.append('verification current-record mismatch (%d)' % len(ver_mismatches))

    fcount = conn.execute('SELECT COUNT(*) FROM task_files').fetchone()[0]
    src_fcount = sum(len(t.get('files') or []) for t in tasks_list if isinstance(t, dict))
    report['file_rows_db'] = fcount
    report['file_rows_src'] = src_fcount
    if fcount != src_fcount:
        hard_errors.append('file row count mismatch')
    # In-flight claim/file presence (Assigned/InProgress files must be present)
    in_flight_missing = []
    for t in tasks_list:
        if not isinstance(t, dict): continue
        if t.get('status') not in ('Assigned', 'InProgress'): continue
        tid = t.get('id')
        src_files = list(t.get('files') or [])
        db_files = [r[0] for r in conn.execute('SELECT path FROM task_files WHERE task_id=? ORDER BY rowid', (tid,)).fetchall()]
        if db_files != src_files:
            in_flight_missing.append(tid)
        if len(in_flight_missing) >= 50: break
    report['in_flight_file_mismatches'] = in_flight_missing[:50]
    if in_flight_missing:
        hard_errors.append('in-flight task file rows mismatch (%d)' % len(in_flight_missing))

    hcount = conn.execute('SELECT COUNT(*) FROM handoffs').fetchone()[0]
    ucount = conn.execute('SELECT COUNT(*) FROM task_usage').fetchone()[0]
    dcount = conn.execute('SELECT COUNT(*) FROM deliverables').fetchone()[0]
    src_h = sum(1 for t in tasks_list if isinstance(t, dict) and t.get('handoff'))
    src_u = sum(1 for t in tasks_list if isinstance(t, dict) and t.get('usage'))
    src_d = sum(len(t.get('deliverables') or []) for t in tasks_list if isinstance(t, dict))
    report['handoffs'] = {'db': hcount, 'src': src_h}
    report['usage'] = {'db': ucount, 'src': src_u}
    report['deliverables'] = {'db': dcount, 'src': src_d}
    if hcount != src_h:
        hard_errors.append('handoff count mismatch')
    if ucount != src_u:
        hard_errors.append('usage count mismatch')
    if dcount != src_d:
        hard_errors.append('deliverable count mismatch')
    # Content equality for handoff/usage/deliverables
    handoff_mismatches = []
    for t in tasks_list:
        if not isinstance(t, dict): continue
        tid = t.get('id')
        src_handoff = t.get('handoff')
        if not src_handoff: continue
        row = conn.execute('SELECT files,commands,tests,failures,assumptions,verify_needs,branch,commit_hash,receipts,at FROM handoffs WHERE task_id=?', (tid,)).fetchone()
        if not row:
            handoff_mismatches.append(tid+':missing'); continue
        keys = ['files','commands','tests','failures','assumptions','verifyNeeds','branch','commit','receipts','at']
        dbh = {k:v for k,v in zip(keys,row) if v is not None}
        srcn = {k:v for k,v in src_handoff.items() if v is not None}
        if json.dumps(srcn, ensure_ascii=False, sort_keys=True, separators=(',',':')) != json.dumps(dbh, ensure_ascii=False, sort_keys=True, separators=(',',':')):
            handoff_mismatches.append(tid)
        if len(handoff_mismatches) >= 50: break
    report['handoff_content_mismatches'] = handoff_mismatches[:50]
    if handoff_mismatches:
        hard_errors.append('handoff content mismatch (%d)' % len(handoff_mismatches))
    usage_mismatches = []
    for t in tasks_list:
        if not isinstance(t, dict): continue
        tid = t.get('id')
        src_usage = t.get('usage')
        if not src_usage: continue
        row = conn.execute('SELECT tokens,raw,at FROM task_usage WHERE task_id=?', (tid,)).fetchone()
        if not row:
            usage_mismatches.append(tid+':missing'); continue
        dbu = {}
        if row[0] is not None: dbu['tokens'] = row[0]
        if row[1] is not None: dbu['raw'] = row[1]
        if row[2] is not None: dbu['at'] = row[2]
        srcn = {k:v for k,v in src_usage.items() if v is not None}
        if json.dumps(srcn, ensure_ascii=False, sort_keys=True, separators=(',',':')) != json.dumps(dbu, ensure_ascii=False, sort_keys=True, separators=(',',':')):
            usage_mismatches.append(tid)
        if len(usage_mismatches) >= 50: break
    report['usage_content_mismatches'] = usage_mismatches[:50]
    if usage_mismatches:
        hard_errors.append('usage content mismatch (%d)' % len(usage_mismatches))
    del_mismatches = []
    for t in tasks_list:
        if not isinstance(t, dict): continue
        tid = t.get('id')
        src_del = list(t.get('deliverables') or [])
        db_del = [r[0] for r in conn.execute('SELECT ref FROM deliverables WHERE task_id=? ORDER BY rowid', (tid,)).fetchall()]
        if src_del != db_del:
            del_mismatches.append(tid)
        if len(del_mismatches) >= 50: break
    report['deliverables_content_mismatches'] = del_mismatches[:50]
    if del_mismatches:
        hard_errors.append('deliverables content mismatch (%d)' % len(del_mismatches))

    ro_tasks = conn.execute('SELECT COUNT(DISTINCT task_id) FROM task_receipt_ops').fetchone()[0]
    src_ro = sum(1 for t in tasks_list if isinstance(t, dict) and t.get('receiptOps'))
    report['receipt_ops_tasks'] = {'db': ro_tasks, 'src': src_ro}
    if ro_tasks != src_ro:
        hard_errors.append('receipt ops task count mismatch')

    # (8) Receipt-verdict parity: verdict derived from DB equals verdict derived from legacy journal.
    def _verdicts_from_receipts(receipt_rows, declared_ops):
        # receipt_rows: list of dicts {op,kind,status}
        verdicts = {}
        for name, verify_required, _arts in declared_ops:
            inv = [r for r in receipt_rows if r['op'] == name and r['kind'] == 'invoke']
            res = [r for r in receipt_rows if r['op'] == name and r['kind'] == 'result']
            ver = [r for r in receipt_rows if r['op'] == name and r['kind'] == 'verify']
            ok = len(inv) >= 1 and any(r['status'] == 'ok' for r in res) and ((not verify_required) or any(v['status'] == 'ok' for v in ver))
            if ok:
                verdicts[name] = 'COMPLETED'
            elif len(inv) == 0 and len(res) == 0 and len(ver) == 0:
                verdicts[name] = 'UNVERIFIED'
            else:
                verdicts[name] = 'FAILED'
        return verdicts

    # Build journal-derived receipts per task
    journal_receipts_by_task = {}
    for (idx, line, obj) in parsed_events:
        if str(obj.get('cmd')) != 'receipt':
            continue
        tid = obj.get('task')
        if tid is None:
            continue
        tid = str(tid)
        detail = str(obj.get('detail') or '')
        m = re.match(r"^op=(\S+) kind=(invoke|result|verify) status=(ok|error|ambiguous|-) by='(.*)' evidence='(.*)' expect='(.*)' detail='(.*)'$", detail)
        if not m:
            continue
        journal_receipts_by_task.setdefault(tid, []).append({'op':m.group(1),'kind':m.group(2),'status':m.group(3)})

    receipt_verdict_mismatches = []
    for t in tasks_list:
        if not isinstance(t, dict): continue
        tid = t.get('id')
        if not tid: continue
        spec = t.get('receiptOps') or []
        if not spec:
            continue
        declared = []
        for entry in [str(e).strip() for e in spec if str(e).strip()]:
            parsed = parse_receipt_op_entry(entry)
            if parsed is None:
                continue
            declared.append(parsed)
        if not declared:
            continue
        db_rows = [{'op':r[0],'kind':r[1],'status':r[2]} for r in conn.execute('SELECT op,kind,status FROM receipts WHERE task_id=? ORDER BY seq', (tid,)).fetchall()]
        jr_rows = journal_receipts_by_task.get(tid, [])
        v_db = _verdicts_from_receipts(db_rows, declared)
        v_jr = _verdicts_from_receipts(jr_rows, declared)
        if v_db != v_jr:
            receipt_verdict_mismatches.append(tid)
        if len(receipt_verdict_mismatches) >= 50: break
    report['receipt_verdict_mismatches'] = receipt_verdict_mismatches[:50]
    if receipt_verdict_mismatches:
        hard_errors.append('receipt verdict parity mismatch (%d)' % len(receipt_verdict_mismatches))

    db_events = conn.execute('SELECT at,cmd,task_id,detail,raw_json FROM journal_events ORDER BY seq').fetchall()
    report['journal_events_db'] = len(db_events)
    report['journal_events_src'] = len(parsed_events)
    if len(db_events) != len(parsed_events):
        hard_errors.append('journal event count mismatch')
    from collections import Counter
    src_tuples = Counter((str(e[2].get('at')), str(e[2].get('cmd')), (None if e[2].get('task') is None else str(e[2].get('task'))), str(e[2].get('detail'))) for e in parsed_events)
    db_tuples = Counter((r[0], r[1], r[2], r[3]) for r in db_events)
    if src_tuples != db_tuples:
        hard_errors.append('journal (at,cmd,task,detail) multiset mismatch')
    src_lines_list = [e[1] for e in parsed_events]
    db_raw = [r[4] for r in db_events]
    report['raw_json_byte_equal'] = (db_raw == src_lines_list)
    if db_raw != src_lines_list:
        hard_errors.append('raw_json round-trip mismatch (byte/order)')

    rp = conn.execute('SELECT COUNT(*) FROM journal_events WHERE replayable=1').fetchone()[0]
    nrp = conn.execute('SELECT COUNT(*) FROM journal_events WHERE replayable=0').fetchone()[0]
    report['replayable_count'] = rp
    report['not_replayable_count'] = nrp

    ckpt_files_on_disk = 0
    ckpt_base = os.path.join(harness, 'evidence', 'checkpoints')
    if os.path.isdir(ckpt_base):
        for sub in os.listdir(ckpt_base):
            if os.path.isfile(os.path.join(ckpt_base, sub, 'manifest.json')):
                ckpt_files_on_disk += 1
    db_ckpt = conn.execute('SELECT COUNT(*) FROM checkpoint_manifests').fetchone()[0]
    report['checkpoint_manifests_disk'] = ckpt_files_on_disk
    report['checkpoint_manifests_db'] = db_ckpt
    if db_ckpt != ckpt_files_on_disk:
        hard_errors.append('checkpoint manifest count mismatch')
    bad = 0
    for (mj, mp) in conn.execute('SELECT manifest_json, manifest_path FROM checkpoint_manifests').fetchall():
        try:
            with open(mp, 'r', encoding='utf-8-sig') as f:
                if f.read() != mj:
                    bad += 1
        except Exception:
            bad += 1
    if bad:
        hard_errors.append('checkpoint manifest_json mismatch (%d)' % bad)

    adm_disk = 0
    adm_base = os.path.join(harness, 'evidence', 'admission')
    if os.path.isdir(adm_base):
        for sub in os.listdir(adm_base):
            if os.path.isfile(os.path.join(adm_base, sub, 'record.json')):
                adm_disk += 1
    db_adm = conn.execute('SELECT COUNT(*) FROM admission_records').fetchone()[0]
    report['admission_records_disk'] = adm_disk
    report['admission_records_db'] = db_adm
    if db_adm != adm_disk:
        hard_errors.append('admission record count mismatch')
    bad = 0
    for (rj, rp2) in conn.execute('SELECT record_json, record_path FROM admission_records').fetchall():
        try:
            with open(rp2, 'r', encoding='utf-8-sig') as f:
                if f.read() != rj:
                    bad += 1
        except Exception:
            bad += 1
    if bad:
        hard_errors.append('admission record_json mismatch (%d)' % bad)

    # (2) Per-task canonical equality (all fields) + (14) engine read parity via DB projection
    mismatches = 0
    mismatch_details = []
    for t in tasks_list:
        if not isinstance(t, dict):
            continue
        tid = t.get('id')
        if not tid:
            continue
        db_proj = _project_task_from_db(conn, tid)
        if db_proj is None:
            mismatches += 1
            mismatch_details.append({'id': tid, 'paths': ['<missing>']})
            continue
        src_n = _normalize_task_for_compare(t)
        db_n = _normalize_task_for_compare(db_proj)
        if src_n != db_n:
            mismatches += 1
            if len(mismatch_details) < 50:
                mismatch_details.append({'id': tid, 'paths': _diff_paths(src_n, db_n)[:20]})
    report['per_task_basic_mismatches'] = mismatches
    report['per_task_canonical_mismatches'] = mismatch_details
    report['per_task_canonical_equality'] = (mismatches == 0)
    if mismatches:
        hard_errors.append('per-task canonical mismatch (%d)' % mismatches)

    # (13) Round-trip export: export DB back to tasks.json/journal.jsonl in temp dir and compare canonical content.
    roundtrip = {'checked': False}
    try:
        import tempfile, shutil
        tmpdir = tempfile.mkdtemp(prefix='harness_state_index_rt_')
        try:
            # Reconstruct tasks.json from DB projection
            exported_tasks = []
            for t in tasks_list:
                if not isinstance(t, dict): continue
                tid = t.get('id')
                if not tid: continue
                proj = _project_task_from_db(conn, tid)
                if proj is not None:
                    exported_tasks.append(_normalize_task_for_compare(proj))
            src_tasks_norm = [_normalize_task_for_compare(t) for t in tasks_list if isinstance(t, dict) and t.get('id')]
            # canonical comparison (sorted keys)
            src_canon = json.dumps(src_tasks_norm, ensure_ascii=False, sort_keys=True, separators=(',',':'))
            db_canon = json.dumps(exported_tasks, ensure_ascii=False, sort_keys=True, separators=(',',':'))
            roundtrip['tasks_canonical_equal'] = (src_canon == db_canon)

            # journal round-trip: export raw_json lines and compare
            db_raw = [r[0] for r in conn.execute('SELECT raw_json FROM journal_events ORDER BY seq').fetchall()]
            src_lines = [e[1] for e in parsed_events]
            roundtrip['journal_raw_equal'] = (db_raw == src_lines)
            # also write files to temp dir to prove export works
            with open(os.path.join(tmpdir, 'tasks.json'), 'w', encoding='utf-8', newline='\n') as f:
                json.dump({'tasks': exported_tasks}, f, ensure_ascii=False, indent=2)
            with open(os.path.join(tmpdir, 'journal.jsonl'), 'w', encoding='utf-8', newline='\n') as f:
                for line in db_raw:
                    f.write(line + '\n')
            roundtrip['checked'] = True
            roundtrip['tasks_exported'] = len(exported_tasks)
            roundtrip['journal_exported'] = len(db_raw)
        finally:
            shutil.rmtree(tmpdir, ignore_errors=True)
    except Exception as e:
        roundtrip['error'] = str(e)
    report['round_trip'] = roundtrip
    if roundtrip.get('checked'):
        if not roundtrip.get('tasks_canonical_equal'):
            hard_errors.append('round-trip tasks canonical mismatch')
        if not roundtrip.get('journal_raw_equal'):
            hard_errors.append('round-trip journal raw mismatch')
    else:
        hard_errors.append('round-trip export check failed: %s' % roundtrip.get('error', 'unknown'))

    # (14) Engine read parity (DB projection parity): the DB-projected task objects are the
    # engine's read model for this index. We verify projection equality above (canonical) and
    # also verify key read surfaces (status/priority/claims/deps/verification current) are
    # queryable and consistent. Full scripted harness-command parity is exercised by the
    # harness-tests.ps1 T-328 series (migrate -Check / state-index against a temp board).
    report['engine_read_parity'] = {
        'projection_canonical_equal': (mismatches == 0),
        'status_counts_match': (db_status == src_status),
        'claims_match': (fcount == src_fcount and not in_flight_missing),
        'deps_match': (dep_count_db == dep_count_src and not self_deps and not missing and not has_cycle[0]),
        'verification_current_match': (len(ver_mismatches) == 0),
    }
    if not report['engine_read_parity']['projection_canonical_equal']:
        hard_errors.append('engine read parity: projection mismatch')
    if not report['engine_read_parity']['status_counts_match']:
        hard_errors.append('engine read parity: status counts mismatch')

    report['hard_errors'] = hard_errors
    return report


if __name__ == '__main__':
    main()
PY