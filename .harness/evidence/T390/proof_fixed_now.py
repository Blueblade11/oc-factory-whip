#!/usr/bin/env python3
"""T1143(#1190) fixed-now deterministic proof for T390 sample.py.

Runs sample.py end-to-end via subprocess against a synthetic snapshot shaped like
the recorded T390 evidence (7d PRE with heavy compaction/brief traffic, 11.8m POST
with 20 orchestrator requests on a non-affected model and 0 hy4-flash requests).
Fixed --now=2026-12-31T10:26:58Z. No live DB/log/config or network is touched;
all inputs and outputs are under a temp directory.
"""
from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import sample  # noqa: E402

NOW = "2026-12-31T10:26:58Z"
RESTART = "2026-12-31T10:15:11.118Z"

SCHEMA = """
CREATE TABLE project (id TEXT PRIMARY KEY, worktree TEXT);
CREATE TABLE session_v2 (id TEXT PRIMARY KEY, agent TEXT, project_id TEXT,
                         parent_id TEXT, time_created INTEGER);
CREATE TABLE session_message (session_id TEXT, type TEXT, data TEXT,
                              time_created INTEGER, time_updated INTEGER, seq INTEGER);
"""


def build(tmp):
    db = os.path.join(tmp, "opencode.db")
    log = os.path.join(tmp, "opencode.log")
    cfg = os.path.join(tmp, "opencode.json")
    out = os.path.join(tmp, "out")
    with open(log, "w", encoding="utf-8", newline="\n") as f:
        f.write('timestamp=2026-12-30T15:40:00.000Z level=info run=oldrun message="server start" role=server\n')
        f.write('timestamp=%s level=info run=newrun message="server start" role=server\n' % RESTART)
    with open(cfg, "w", encoding="utf-8") as f:
        json.dump({"providers": {"opencode-go": {"models": {"hy4-flash": {
            "settings": {"reasoningEffort": "none"}}}}}}, f)
    con = sqlite3.connect(db)
    con.executescript(SCHEMA)
    con.execute("insert into project (id, worktree) values ('p1', 'F:/proj')")

    def ms(s):
        return sample.ms(sample.parse_ts(s))

    con.execute("insert into session_v2 values ('orch1','orchestrator','p1',NULL,?)",
                (ms("2026-12-24T10:15:11Z"),))
    # PRE: 60 orchestrator requests, 6 compactions (10/100 req), 10 briefs, 7 over
    for i in range(60):
        when = "2026-12-27T%02d:%02d:00Z" % (i // 60, i % 60)
        data = {"time": {"created": ms(when)}, "tokens": {"output": 500, "reasoning": 0},
                "model": {"providerID": "opencode-go", "id": "hy4-flash", "variant": "default"}}
        con.execute("insert into session_message values ('orch1','assistant',?,?,?,?)",
                    (json.dumps(data), ms(when), ms(when), i))
    for i in range(6):
        when = "2026-12-27T01:00:%02dZ" % i
        data = {"model": {"providerID": "opencode-go", "id": "hy4-flash", "variant": "default"},
                "status": "completed", "reason": "auto"}
        con.execute("insert into session_message values ('orch1','compaction',?,?,?,0)",
                    (json.dumps(data), ms(when), ms(when)))
    for i in range(10):
        when = "2026-12-27T02:00:%02dZ" % i
        cid = "cpre%d" % i
        con.execute("insert into session_v2 values (?,?,?,?,?)", (cid, "implementer", "p1", "orch1", ms(when)))
        text = "Task T%d (#%d): " % (500 + i, 600 + i) + ("z" * 2000 if i < 7 else "s" * 100)
        con.execute("insert into session_message values (?,'user',?,?,?,1)",
                    (cid, json.dumps({"text": text}), ms(when), ms(when)))
    # POST: 20 orchestrator requests on the untouched free model, 0 hy4-flash
    for i in range(20):
        when = "2026-12-31T10:16:%02dZ" % i
        data = {"time": {"created": ms(when)}, "tokens": {"output": 300, "reasoning": 0},
                "model": {"providerID": "opencode", "id": "hy4-flash-free", "variant": "none"}}
        con.execute("insert into session_message values ('orch1','assistant',?,?,?,?)",
                    (json.dumps(data), ms(when), ms(when), 100 + i))
    con.commit()
    con.close()
    return db, log, cfg, out


def main():
    tmp = tempfile.mkdtemp(prefix="t390-proof-")
    db, log, cfg, out = build(tmp)
    proc = subprocess.run(
        [sys.executable, os.path.join(HERE, "sample.py"), "--db", db, "--log", log,
         "--config", cfg, "--project", "F:/proj", "--orchestrator-session", "orch1",
         "--now", NOW, "--out", out],
        capture_output=True, text=True)
    with open(os.path.join(out, "sample-report.json"), encoding="utf-8") as f:
        rep = json.load(f)
    print(proc.stdout, end="")
    print("PROOF exit_code=%d verdict=%s rollback_recommended=%s now=%s"
          % (proc.returncode, rep["verdict"], rep["rollback_recommended"], rep["now_utc"]))
    ok = (proc.returncode == 3
          and rep["verdict"] == "INCONCLUSIVE_NO_POST_CHANGE_SAMPLE"
          and rep["rollback_recommended"] is False
          and rep["now_utc"] == NOW
          and rep["pre_rates"]["compactions_per_100_requests"] == 10.0
          and rep["pre_rates"]["brief_over_guideline_rate_pct"] == 70.0)
    print("PROOF %s" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
