"""One-shot generator for tools/deepseek-gate/holidays-cn.json.

Run from the repo root:  python tools/deepseek-gate/_gen_holidays.py
(kept as a dev helper so the date lists are machine-generated, not typed).
"""
import json
import os
from datetime import date, timedelta

HERE = os.path.dirname(os.path.abspath(__file__))


def rng(start, end):
    out = []
    d = start
    while d <= end:
        out.append(d.isoformat())
        d += timedelta(days=1)
    return out


coverage = {
    # State Council notice, Nov 2024 (historical)
    "2025": sorted(
        rng(date(2025, 1, 1), date(2025, 1, 1))
        + rng(date(2025, 1, 28), date(2025, 2, 4))
        + rng(date(2025, 4, 4), date(2025, 4, 6))
        + rng(date(2025, 5, 1), date(2025, 5, 5))
        + rng(date(2025, 5, 31), date(2025, 6, 2))
        + rng(date(2025, 10, 1), date(2025, 10, 8))
    ),
    # State Council notice, 2025-11-04
    "2026": sorted(
        rng(date(2026, 1, 1), date(2026, 1, 3))
        + rng(date(2026, 2, 15), date(2026, 2, 23))
        + rng(date(2026, 4, 4), date(2026, 4, 6))
        + rng(date(2026, 5, 1), date(2026, 5, 5))
        + rng(date(2026, 6, 19), date(2026, 6, 21))
        + rng(date(2026, 9, 25), date(2026, 9, 27))
        + rng(date(2026, 10, 1), date(2026, 10, 7))
    ),
    # Guo Ban Fa Ming Dian [2026] No. 10, 2026-11-05
    "2027": sorted(
        rng(date(2027, 1, 1), date(2027, 1, 3))
        + rng(date(2027, 2, 5), date(2027, 2, 13))
        + rng(date(2027, 4, 3), date(2027, 4, 5))
        + rng(date(2027, 5, 1), date(2027, 5, 5))
        + rng(date(2027, 6, 9), date(2027, 6, 9))
        + rng(date(2027, 9, 15), date(2027, 9, 15))
        + rng(date(2027, 10, 1), date(2027, 10, 7))
    ),
}

sources = {
    "2025": "State Council of the PRC public holiday notice, November 2024 (historical data)",
    "2026": "State Council of the PRC 2026 public holiday notice, issued 2025-11-04",
    "2027": "Guo Ban Fa Ming Dian [2026] No. 10 (State Council General Office notice), issued 2026-11-05",
    "note": (
        "Flat lists of YYYY-MM-DD holiday dates per coverage year. Dates outside "
        "coverage are treated as NON-holidays at runtime (strict direction). "
        "To add 2028+: replace this file once the official notice exists, then "
        "restart the proxy. Schedule source for peak hours: "
        "https://api-docs.deepseek.com/quick_start/pricing (fetched 2026-12-16)."
    ),
}

payload = {"coverage": coverage, "sources": sources}
out_path = os.path.join(HERE, "holidays-cn.json")
with open(out_path, "w", encoding="utf-8", newline="\n") as handle:
    json.dump(payload, handle, ensure_ascii=False, indent=2)
    handle.write("\n")
print("wrote", out_path)
for year in sorted(coverage):
    print(year, len(coverage[year]), "dates:", coverage[year][0], "..", coverage[year][-1])