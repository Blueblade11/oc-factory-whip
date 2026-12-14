#!/usr/bin/env python3
"""EXP-004 summarizer — reads results/<run-id>/calls.jsonl, writes summary.md.

Reports only what the data shows: per-mode and per-category medians/ranges
of completion tokens, TTFT, total time, success rate, mean CJK ratios;
paired chinese/english completion-token ratios per task+trial; compliance
flags. No claims beyond the data.
"""
from __future__ import annotations

import argparse
import json
import pathlib
import statistics
import sys


def median(vals):
    vals = [v for v in vals if v is not None]
    return statistics.median(vals) if vals else None


def rng(vals):
    vals = [v for v in vals if v is not None]
    if not vals:
        return None
    return (min(vals), max(vals)) if len(vals) > 1 else (vals[0], vals[0])


def fmt(v, nd=1):
    if v is None:
        return "—"
    if isinstance(v, float):
        return f"{v:.{nd}f}"
    return str(v)


def fmt_range(r, nd=1):
    if r is None:
        return "—"
    return f"{fmt(r[0], nd)}–{fmt(r[1], nd)}"


def mean(vals, nd=3):
    vals = [v for v in vals if v is not None]
    return round(statistics.fmean(vals), nd) if vals else None


def group_stats(records: list[dict]) -> dict:
    return {
        "n": len(records),
        "success_rate": round(
            sum(1 for r in records if r.get("success")) / len(records), 3
        ) if records else None,
        "completion_median": median([r.get("completion_tokens") for r in records]),
        "completion_range": rng([r.get("completion_tokens") for r in records]),
        "ttft_median": median([r.get("ttft_s") for r in records]),
        "ttft_range": rng([r.get("ttft_s") for r in records]),
        "total_median": median([r.get("total_s") for r in records]),
        "total_range": rng([r.get("total_s") for r in records]),
        "cjk_reasoning_mean": mean([r.get("cjk_reasoning") for r in records]),
        "cjk_content_mean": mean([r.get("cjk_content") for r in records]),
        "cap_hits": sum(1 for r in records if r.get("cap_hit")),
        "retries": sum(int(r.get("retries") or 0) for r in records),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="EXP-004 summarizer")
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--results-dir", default=None,
                        help="default: <runner dir>/results")
    args = parser.parse_args(argv)

    results_dir = (pathlib.Path(args.results_dir) if args.results_dir
                   else pathlib.Path(__file__).resolve().parent / "results")
    calls_path = results_dir / args.run_id / "calls.jsonl"
    if not calls_path.exists():
        print(f"ERROR: {calls_path} not found", file=sys.stderr)
        return 1

    records = [json.loads(line) for line in calls_path.read_text(
        encoding="utf-8").splitlines() if line.strip()]
    if not records:
        print("ERROR: no records", file=sys.stderr)
        return 1

    modes = sorted({r["mode"] for r in records})
    categories = sorted({r["category"] for r in records})
    lines: list[str] = []
    lines.append(f"# EXP-004 benchmark summary — run `{args.run_id}`")
    lines.append("")
    lines.append(f"{len(records)} calls; modes: {', '.join(modes)}; "
                 f"categories: {', '.join(categories)}. "
                 "Metrics come from server `usage` (tokens) and SSE timings; "
                 "CJK ratios are character-based language-detection only.")
    lines.append("")

    # ---- per mode overall ----
    lines.append("## Per-mode overall")
    lines.append("")
    lines.append("| mode | n | success | completion tokens (med [min–max]) | TTFT s (med [min–max]) "
                 "| total s (med [min–max]) | cjk reasoning (mean) | cjk content (mean) | cap hits | retries |")
    lines.append("|---|---|---|---|---|---|---|---|---|---|")
    for mode in modes:
        s = group_stats([r for r in records if r["mode"] == mode])
        lines.append(
            f"| {mode} | {s['n']} | {fmt(s['success_rate'], 2)} "
            f"| {fmt(s['completion_median'])} [{fmt_range(s['completion_range'], 0)}] "
            f"| {fmt(s['ttft_median'], 2)} [{fmt_range(s['ttft_range'], 2)}] "
            f"| {fmt(s['total_median'])} [{fmt_range(s['total_range'])}] "
            f"| {fmt(s['cjk_reasoning_mean'], 3)} | {fmt(s['cjk_content_mean'], 3)} "
            f"| {s['cap_hits']} | {s['retries']} |")
    lines.append("")

    # ---- per mode per category ----
    lines.append("## Per-mode per-category")
    lines.append("")
    lines.append("| mode | category | n | success | completion tokens (med [min–max]) "
                 "| TTFT s (med) | total s (med) | cjk reasoning (mean) | cjk content (mean) |")
    lines.append("|---|---|---|---|---|---|---|---|---|")
    for mode in modes:
        for cat in categories:
            recs = [r for r in records if r["mode"] == mode and r["category"] == cat]
            if not recs:
                continue
            s = group_stats(recs)
            lines.append(
                f"| {mode} | {cat} | {s['n']} | {fmt(s['success_rate'], 2)} "
                f"| {fmt(s['completion_median'])} [{fmt_range(s['completion_range'], 0)}] "
                f"| {fmt(s['ttft_median'], 2)} | {fmt(s['total_median'])} "
                f"| {fmt(s['cjk_reasoning_mean'], 3)} | {fmt(s['cjk_content_mean'], 3)} |")
    lines.append("")

    # ---- paired CN/EN completion-token ratios ----
    lines.append("## Paired chinese/english completion-token ratios")
    lines.append("")
    by_key = {(r["mode"], r["task_id"], r["trial"]): r for r in records}
    task_ids = sorted({r["task_id"] for r in records})
    ratios_by_task: dict[str, list[float]] = {}
    for task_id in task_ids:
        for trial in sorted({r["trial"] for r in records}):
            cn = by_key.get(("chinese", task_id, trial))
            en = by_key.get(("english", task_id, trial))
            if (cn and en and cn.get("completion_tokens")
                    and en.get("completion_tokens")):
                ratios_by_task.setdefault(task_id, []).append(
                    cn["completion_tokens"] / en["completion_tokens"])
    if ratios_by_task:
        lines.append("| task | n pairs | median CN/EN ratio | range |")
        lines.append("|---|---|---|---|")
        all_ratios: list[float] = []
        for task_id, ratios in sorted(ratios_by_task.items()):
            all_ratios.extend(ratios)
            lines.append(f"| {task_id} | {len(ratios)} | {fmt(statistics.median(ratios), 3)} "
                         f"| {fmt_range(rng(ratios), 3)} |")
        lines.append("")
        lines.append(f"Overall median CN/EN completion-token ratio: "
                     f"**{fmt(statistics.median(all_ratios), 3)}** "
                     f"(n={len(all_ratios)} pairs). Ratio < 1 means chinese used fewer "
                     "completion tokens than english on that pair.")
    else:
        lines.append("No paired chinese/english calls available.")
    lines.append("")

    # ---- compliance flags ----
    lines.append("## Language-compliance flags")
    lines.append("")
    flags: list[str] = []
    for mode in modes:
        recs = [r for r in records if r["mode"] == mode]
        cr = [r.get("cjk_reasoning") for r in recs if r.get("cjk_reasoning") is not None]
        if not cr:
            continue
        m = statistics.fmean(cr)
        if mode == "chinese":
            status = "OK" if m > 0.3 else "VIOLATION"
            flags.append(f"chinese: mean reasoning CJK ratio {m:.3f} "
                         f"(expected > 0.3) → {status}")
        elif mode == "english":
            status = "OK" if m < 0.05 else "VIOLATION"
            flags.append(f"english: mean reasoning CJK ratio {m:.3f} "
                         f"(expected < 0.05) → {status}")
        else:  # adaptive — report observed spread, no threshold
            lo, hi = min(cr), max(cr)
            flags.append(f"adaptive: reasoning CJK ratio observed spread "
                         f"{lo:.3f}–{hi:.3f} (mean {m:.3f}) — no threshold; "
                         "mixture is the intended behaviour")
    content_violations = [
        r for r in records
        if (r.get("cjk_content") or 0) > 0.02
    ]
    if content_violations:
        flags.append(f"content CJK violations (> 0.02): {len(content_violations)} call(s): "
                     + "; ".join(f"{r['mode']}/{r['task_id']}/t{r['trial']} "
                                 f"({r['cjk_content']:.3f})" for r in content_violations))
    else:
        flags.append("content CJK: all calls ≤ 0.02 (final responses English as required)")
    # Per-call compliance list (verifier observation: mode means can average
    # away isolated non-compliant traces — surface them individually).
    per_call_violations = [
        r for r in records
        if r["mode"] == "chinese" and (r.get("cjk_reasoning") is not None
                                       and r["cjk_reasoning"] < 0.3)
        or r["mode"] == "english" and (r.get("cjk_reasoning") is not None
                                       and r["cjk_reasoning"] >= 0.05)
    ]
    if per_call_violations:
        flags.append(f"per-call reasoning-language violations: {len(per_call_violations)}: "
                     + "; ".join(f"{r['mode']}/{r['task_id']}/t{r['trial']} "
                                 f"(cjk {r['cjk_reasoning']:.3f})"
                                 for r in per_call_violations))
    else:
        flags.append("per-call reasoning-language compliance: no individual violations")
    lines.extend(f"- {f}" for f in flags)
    lines.append("")

    # ---- failures ----
    failures = [r for r in records if not r.get("success")]
    lines.append("## Failed / errored calls")
    lines.append("")
    if failures:
        for r in failures:
            err = r.get("error") or r.get("check_detail") or ""
            lines.append(f"- {r['mode']}/{r['task_id']}/t{r['trial']}: {err[:200]}")
    else:
        lines.append("None.")
    lines.append("")
    lines.append("_Rubric-check successes are weaker evidence than executable "
                 "(pytest/exact) checks — see README.md limitations._")

    out_path = calls_path.parent / "summary.md"
    out_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
    print(f"wrote {out_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())