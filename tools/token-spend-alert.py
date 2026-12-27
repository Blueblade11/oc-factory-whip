#!/usr/bin/env python3
"""Zero-token daily token-spend alert for OpenCode (T918 / #835, T916 audit R1).

Reads the OpenCode SQLite DB read-only and reports, for the trailing window
(default 24h): paid/total cost, prompt-token p50/p90/max, calls >=200k prompt,
cache-hit rate, and tool outputs above the configured max_bytes cap.

ALERT exit 1 when p90 prompt > threshold, cost > threshold, or cache-hit <
threshold (when calls exist). Exit 0 OK, 2 error. No network, no model calls.

Defaults follow the T916 audit safeguards: p90 > 150000 tokens, daily > $5.00.
Designed to run as a 0-token OpenCode shell cron (see
config/cron-registry.json and docs/workflow/token-efficiency.md).
"""
from __future__ import annotations

import argparse
import json
import math
import os
import sqlite3
import sys
from datetime import datetime, timezone


def default_db_path() -> str:
    return os.path.join(os.path.expanduser("~"), ".local", "share", "opencode", "opencode.db")


def percentile(sorted_vals, pct: float):
    if not sorted_vals:
        return None
    n = len(sorted_vals)
    idx = max(0, min(n - 1, int(math.ceil(pct * n)) - 1))
    return sorted_vals[idx]


def payload_bytes(output) -> int:
    if output is None:
        return 0
    if isinstance(output, str):
        return len(output.encode("utf-8", errors="replace"))
    try:
        return len(json.dumps(output, ensure_ascii=False).encode("utf-8", errors="replace"))
    except Exception:
        return len(str(output).encode("utf-8", errors="replace"))


def tool_output_bytes(state) -> int:
    """Return the byte size of a tool result, or None when the row has no output.

    Live OpenCode (v2.6.x) stores tool results in ``content`` as a list of
    ``{type, text}`` blocks. Older rows (and fixture shapes) use ``output`` as a
    plain string or dict. Support both; never fall through for empty output.
    """
    content = state.get("content")
    if isinstance(content, list):
        parts = []
        for part in content:
            if isinstance(part, dict):
                text = part.get("text")
                if isinstance(text, str):
                    parts.append(text)
                else:
                    parts.append(json.dumps(part, ensure_ascii=False))
            elif isinstance(part, str):
                parts.append(part)
            else:
                parts.append(str(part))
        return len("".join(parts).encode("utf-8", errors="replace"))
    if content is not None:
        return payload_bytes(content)
    out = state.get("output")
    if out is not None:
        return payload_bytes(out)
    return None


def collect(db_path: str, hours: float, now_ms: int):
    cutoff_ms = now_ms - int(hours * 3600 * 1000)
    uri = "file:" + db_path.replace("\\", "/") + "?mode=ro"
    con = sqlite3.connect(uri, uri=True)
    try:
        prompts = []
        cost = 0.0
        calls = 0
        paid_calls = 0
        input_tokens = 0
        cache_read = 0
        cache_write = 0
        over_200k = 0
        cur = con.execute(
            "SELECT data FROM session_message WHERE type = 'assistant' AND time_created >= ?",
            (cutoff_ms,),
        )
        for (raw,) in cur:
            try:
                data = json.loads(raw)
            except Exception:
                continue
            tok = data.get("tokens")
            if not isinstance(tok, dict):
                continue
            cache = tok.get("cache") or {}
            tin = int(tok.get("input") or 0)
            cread = int(cache.get("read") or 0)
            cwrite = int(cache.get("write") or 0)
            prompt = tin + cread + cwrite
            calls += 1
            prompts.append(prompt)
            c = data.get("cost")
            if isinstance(c, (int, float)) and c > 0:
                cost += float(c)
                paid_calls += 1
            input_tokens += tin
            cache_read += cread
            cache_write += cwrite
            if prompt >= 200000:
                over_200k += 1

        tool_over = 0
        tool_over_by = {}
        tool_total = 0
        cur = con.execute(
            "SELECT data FROM session_part WHERE type = 'tool' AND time_created >= ?",
            (cutoff_ms,),
        )
        for (raw,) in cur:
            try:
                data = json.loads(raw)
            except Exception:
                continue
            name = data.get("name")
            state = data.get("state")
            if not isinstance(state, dict):
                continue
            nbytes = tool_output_bytes(state)
            if nbytes is None:
                continue
            tool_total += 1
            if nbytes > TOOL_CAP_BYTES:
                tool_over += 1
                tool_over_by[name or "unknown"] = tool_over_by.get(name or "unknown", 0) + 1
        return {
            "cutoff_ms": cutoff_ms,
            "calls": calls,
            "paid_calls": paid_calls,
            "cost_usd": round(cost, 4),
            "prompts": prompts,
            "over_200k": over_200k,
            "input_tokens": input_tokens,
            "cache_read": cache_read,
            "cache_write": cache_write,
            "tool_total": tool_total,
            "tool_over_cap": tool_over,
            "tool_over_cap_by": tool_over_by,
        }
    finally:
        con.close()


TOOL_CAP_BYTES = 8192


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Daily OpenCode token-spend alert (read-only, zero-token)")
    ap.add_argument("--db", default=default_db_path())
    ap.add_argument("--hours", type=float, default=24.0)
    ap.add_argument("--p90-threshold", type=int, default=150000)
    ap.add_argument("--cost-threshold", type=float, default=5.0)
    ap.add_argument("--cache-hit-threshold", type=float, default=85.0)
    ap.add_argument("--tool-bytes-threshold", type=int, default=8192)
    ap.add_argument("--now-ms", type=int, default=None, help="override current epoch ms (tests)")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args(argv)

    global TOOL_CAP_BYTES
    TOOL_CAP_BYTES = args.tool_bytes_threshold

    if not os.path.isfile(args.db):
        msg = f"opencode db not found: {args.db}"
        if args.json:
            print(json.dumps({"status": "ERROR", "error": msg}))
        else:
            print(msg, file=sys.stderr)
        return 2

    now_ms = args.now_ms if args.now_ms is not None else int(datetime.now(timezone.utc).timestamp() * 1000)
    try:
        res = collect(args.db, args.hours, now_ms)
    except Exception as exc:  # pragma: no cover - defensive
        if args.json:
            print(json.dumps({"status": "ERROR", "error": str(exc)}))
        else:
            print(f"token-spend-alert error: {exc}", file=sys.stderr)
        return 2

    prompts = sorted(res.pop("prompts"))
    total_prompt_tokens = res["input_tokens"] + res["cache_read"] + res["cache_write"]
    cache_hit = None
    if total_prompt_tokens > 0:
        cache_hit = round(100.0 * res["cache_read"] / total_prompt_tokens, 1)
    summary = {
        "status": "OK",
        "window_hours": args.hours,
        "calls": res["calls"],
        "paid_calls": res["paid_calls"],
        "cost_usd": res["cost_usd"],
        "prompt_p50": percentile(prompts, 0.50),
        "prompt_p90": percentile(prompts, 0.90),
        "prompt_max": prompts[-1] if prompts else None,
        "calls_over_200k_prompt": res["over_200k"],
        "cache_hit_pct": cache_hit,
        "tool_outputs": res["tool_total"],
        "tool_outputs_over_cap": res["tool_over_cap"],
        "tool_outputs_over_cap_by": res["tool_over_cap_by"],
        "thresholds": {
            "p90_prompt": args.p90_threshold,
            "cost_usd": args.cost_threshold,
            "cache_hit_pct": args.cache_hit_threshold,
            "tool_bytes": args.tool_bytes_threshold,
        },
        "alerts": [],
    }
    if res["calls"] > 0:
        if summary["prompt_p90"] is not None and summary["prompt_p90"] > args.p90_threshold:
            summary["alerts"].append(
                f"p90 prompt {summary['prompt_p90']} > {args.p90_threshold}"
            )
        if res["cost_usd"] > args.cost_threshold:
            summary["alerts"].append(
                f"window cost ${res['cost_usd']:.2f} > ${args.cost_threshold:.2f}"
            )
        if cache_hit is not None and cache_hit < args.cache_hit_threshold:
            summary["alerts"].append(
                f"cache hit {cache_hit}% < {args.cache_hit_threshold}%"
            )
    if summary["alerts"]:
        summary["status"] = "ALERT"

    if args.json:
        print(json.dumps(summary, indent=2))
    elif not args.quiet or summary["status"] != "OK":
        print(
            "token-spend-alert: {status} | calls={calls} paid={paid} cost=${cost:.2f} "
            "p50={p50} p90={p90} max={mx} >=200k={o200} cache_hit={ch}% "
            "tool_over_{cap}B={tover}/{ttot}".format(
                status=summary["status"],
                calls=summary["calls"],
                paid=summary["paid_calls"],
                cost=summary["cost_usd"],
                p50=summary["prompt_p50"],
                p90=summary["prompt_p90"],
                mx=summary["prompt_max"],
                o200=summary["calls_over_200k_prompt"],
                ch=summary["cache_hit_pct"],
                cap=args.tool_bytes_threshold,
                tover=summary["tool_outputs_over_cap"],
                ttot=summary["tool_outputs"],
            )
        )
        for a in summary["alerts"]:
            print("ALERT: " + a)
    return 1 if summary["status"] == "ALERT" else 0


if __name__ == "__main__":
    sys.exit(main())
