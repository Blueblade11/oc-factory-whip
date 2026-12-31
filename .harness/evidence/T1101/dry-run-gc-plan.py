#!/usr/bin/env python3
"""T1101 zero-token dry-run GC plan for residual vercel child sessions.

Consumes the JSON produced by `child-session-inventory.py` and emits a
deterministic, human- and machine-readable plan. This script NEVER opens
opencode.db, never calls the OpenCode API/CLI, never launches a process and
never mutates anything; it has no `--apply` switch.

Proposed actions only:
  - keep_live       : active now or last activity younger than the stale window
  - gc_delete_plan  : stale finished child session eligible for deletion via
                      the existing API-based `tools/agent-session-gc.py`
                      (owner approval + `--apply` remain a separate decision)
  - review_nested   : stale child whose parent is itself a child session
                      (deleting the parent can cascade to it; listed separately)
"""
import argparse
import json
import os
import sys


def load_inventory(path):
    with open(path, "r", encoding="utf-8") as fh:
        return json.load(fh)


def main():
    ap = argparse.ArgumentParser(
        description="Zero-mutation dry-run GC plan over a T1101 inventory JSON.")
    ap.add_argument("--inventory", required=True,
                    help="path to child-session-inventory.py JSON output")
    ap.add_argument("--stale-hours", type=float, default=None,
                    help="override stale window (default: use inventory snapshot "
                         "stale_threshold_hours); only lowers/raises planning "
                         "threshold, does not change inventory classifications "
                         "unless sessions have age_hours")
    ap.add_argument("--out", default=None,
                    help="optional path to write the JSON plan (stdout otherwise)")
    a = ap.parse_args()

    try:
        inv = load_inventory(a.inventory)
    except Exception as e:
        print("failed to read inventory: %s" % e, file=sys.stderr)
        return 2
    if not isinstance(inv, dict) or "sessions" not in inv or "snapshot" not in inv:
        print("inventory JSON has unexpected shape", file=sys.stderr)
        return 2

    snap = inv["snapshot"]
    stale_hours = float(a.stale_hours if a.stale_hours is not None
                        else snap.get("stale_threshold_hours", 24.0))
    sessions = inv["sessions"]
    child_ids = {s["id"] for s in sessions}
    # Parent may be outside the residual set (e.g. a non-vercel child session);
    # only flag nested parents we can see in this inventory.
    plan = {
        "task": "T1101",
        "mode": "dry-run",
        "mutations_performed": 0,
        "apply_supported": False,
        "source_inventory": os.path.abspath(os.path.expanduser(a.inventory)),
        "snapshot": snap,
        "stale_hours": stale_hours,
        "counts": {
            "considered": len(sessions),
            "keep_live": 0,
            "gc_delete_candidates": 0,
            "review_nested": 0,
        },
        "keep_live": [],
        "gc_delete_candidates": [],
        "review_nested": [],
        "notes": [
            "Dry-run only: no database writes, no API/CLI calls, no session "
            "termination.",
            "Deletion, if ever approved, must go through the existing API-based "
            "tools/agent-session-gc.py with its own dry-run/apply safeguards, "
            "never direct SQLite writes.",
            "Historical model relabelling is not a GC action and is not proposed "
            "by this plan.",
        ],
    }

    def stale_by_plan(s):
        if s.get("active_now"):
            return False
        age = s.get("age_hours")
        if age is None:
            return False
        return float(age) >= stale_hours

    for s in sorted(sessions, key=lambda x: (-(x.get("age_hours") or 0.0), x["id"])):
        item = {
            "id": s["id"],
            "parent_id": s.get("parent_id"),
            "agent": s.get("agent"),
            "idle_outcome": s.get("idle_outcome"),
            "age_hours": s.get("age_hours"),
            "last_activity_utc": s.get("last_activity_utc"),
            "active_now": s.get("active_now"),
        }
        if not stale_by_plan(s):
            plan["keep_live"].append(item)
        elif s.get("parent_id") in child_ids:
            plan["review_nested"].append(item)
        else:
            plan["gc_delete_candidates"].append(item)

    plan["counts"]["keep_live"] = len(plan["keep_live"])
    plan["counts"]["gc_delete_candidates"] = len(plan["gc_delete_candidates"])
    plan["counts"]["review_nested"] = len(plan["review_nested"])

    text = json.dumps(plan, indent=2, sort_keys=False) + "\n"
    if a.out:
        out_path = os.path.abspath(os.path.expanduser(a.out))
        with open(out_path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text)
        print("wrote %s" % out_path)
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
