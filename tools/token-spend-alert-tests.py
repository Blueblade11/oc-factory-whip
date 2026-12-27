#!/usr/bin/env python3
"""Hermetic tests for tools/token-spend-alert.py (T918 / #835).

Builds fixture SQLite DBs in TEMP with the columns the alert reads; never
touches the live OpenCode DB. Run: python tools/token-spend-alert-tests.py
Exit 0 = all pass, 1 = failure.
"""
from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "token-spend-alert.py")
NOW_MS = 1_800_000_000_000


def make_db(path: str, messages, tools=()):
    con = sqlite3.connect(path)
    con.execute("CREATE TABLE session_message (id TEXT, type TEXT, time_created INTEGER, data TEXT)")
    con.execute("CREATE TABLE session_part (type TEXT, time_created INTEGER, data TEXT)")
    for i, (ts, data) in enumerate(messages):
        con.execute("INSERT INTO session_message VALUES (?,?,?,?)", (f"m{i}", "assistant", ts, json.dumps(data)))
    for i, (name, ts, data) in enumerate(tools):
        data = dict(data)
        data["name"] = name
        con.execute("INSERT INTO session_part VALUES (?,?,?)", ("tool", ts, json.dumps(data)))
    con.commit()
    con.close()


def assistant(input_tok, cache_read=0, cost=0.0, output=10):
    return {
        "tokens": {"input": input_tok, "output": output, "reasoning": 0,
                   "cache": {"read": cache_read, "write": 0}},
        "cost": cost,
        "model": {"id": "test-model", "providerID": "test"},
    }


def run(db, *extra):
    cmd = [sys.executable, SCRIPT, "--db", db, "--now-ms", str(NOW_MS), "--json", *extra]
    p = subprocess.run(cmd, capture_output=True, text=True)
    try:
        out = json.loads(p.stdout)
    except Exception:
        out = None
    return p.returncode, out, p.stdout + p.stderr


def main() -> int:
    passed = failed = 0

    def check(name, cond, detail=""):
        nonlocal passed, failed
        if cond:
            passed += 1
            print(f"  PASS  {name}")
        else:
            failed += 1
            print(f"  FAIL  {name} {detail}")

    work = tempfile.mkdtemp(prefix="token-spend-alert-tests-")
    inwin = NOW_MS - 3600_000

    # A. healthy window: high cache hit, small prompts, low cost
    db = os.path.join(work, "ok.db")
    make_db(db, [(inwin, assistant(1000, 9000, 0.05)) for _ in range(10)])
    code, out, raw = run(db)
    check("A1 healthy exit 0", code == 0, raw)
    check("A2 healthy status OK, calls 10", out and out["status"] == "OK" and out["calls"] == 10, raw)
    check("A3 p90 prompt 10000", out and out["prompt_p90"] == 10000, raw)
    check("A4 cache hit 90%", out and out["cache_hit_pct"] == 90.0, raw)
    check("A5 cost sum 0.50", out and abs(out["cost_usd"] - 0.5) < 1e-6, raw)

    # B. p90 breach
    db = os.path.join(work, "p90.db")
    make_db(db, [(inwin, assistant(1000, 249000, 0.0)) for _ in range(10)])
    code, out, raw = run(db)
    check("B1 p90 breach exit 1", code == 1, raw)
    check("B2 p90 alert present", out and out["status"] == "ALERT" and any("p90 prompt" in a for a in out["alerts"]), raw)
    check("B3 >=200k count tracked", out and out["calls_over_200k_prompt"] == 10, raw)

    # C. cost breach
    db = os.path.join(work, "cost.db")
    make_db(db, [(inwin, assistant(1000, 9000, 6.5))])
    code, out, raw = run(db)
    check("C1 cost breach exit 1", code == 1 and any("cost" in a for a in (out or {}).get("alerts", [])), raw)

    # D. cache-hit breach + thresholds override
    db = os.path.join(work, "cache.db")
    make_db(db, [(inwin, assistant(1000, 0, 0.0))])
    code, out, raw = run(db)
    check("D1 cache-hit breach exit 1", code == 1 and any("cache hit" in a for a in out["alerts"]), raw)
    code, out, raw = run(db, "--cache-hit-threshold", "0")
    check("D2 threshold override clears alert", code == 0 and out["status"] == "OK", raw)

    # E. tool outputs above cap counted; under-cap ignored
    db = os.path.join(work, "tools.db")
    big = "x" * 9000
    small = "y" * 100
    tools = [
        ("read", inwin, {"state": {"status": "completed", "output": big}}),
        ("read", inwin, {"state": {"status": "completed", "output": big}}),
        ("shell", inwin, {"state": {"status": "completed", "output": small}}),
        ("read", inwin - 90 * 3600_000, {"state": {"status": "completed", "output": big}}),
    ]
    make_db(db, [(inwin, assistant(1000, 9000, 0.0))], tools)
    code, out, raw = run(db)
    check("E1 tool over-cap counted in window only", code == 0 and out["tool_outputs_over_cap"] == 2 and out["tool_outputs"] == 3, raw)
    check("E2 over-cap split by tool", out and out["tool_outputs_over_cap_by"] == {"read": 2}, raw)

    # E3. live schema: tool result is state.content = [{type,text}] (v2.6.x)
    db = os.path.join(work, "tools-content.db")
    live_tools = [
        ("read", inwin, {"state": {"status": "completed", "content": [{"type": "text", "text": big}]}}),
        ("shell", inwin, {"state": {"status": "completed", "content": [{"type": "text", "text": big}, {"type": "text", "text": big}]}}),
        ("shell", inwin, {"state": {"status": "completed", "content": [{"type": "text", "text": small}]}}),
        ("read", inwin, {"state": {"status": "completed", "content": []}}),
    ]
    make_db(db, [(inwin, assistant(1000, 9000, 0.0))], live_tools)
    code, out, raw = run(db)
    check("E3 live content-list schema counts over-cap outputs",
          code == 0 and out["tool_outputs"] == 4 and out["tool_outputs_over_cap"] == 2
          and out["tool_outputs_over_cap_by"] == {"read": 1, "shell": 1}, raw)

    # F. window filter excludes old calls
    db = os.path.join(work, "window.db")
    old = NOW_MS - 48 * 3600_000
    make_db(db, [(old, assistant(500000, 0, 9.0)), (inwin, assistant(1000, 9000, 0.01))])
    code, out, raw = run(db)
    check("F1 old calls excluded from window", code == 0 and out["calls"] == 1, raw)

    # G. missing DB is an error
    code, out, raw = run(os.path.join(work, "missing.db"))
    check("G1 missing db exit 2", code == 2 and out and out["status"] == "ERROR", raw)

    print(f"RESULT: {passed} passed, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
