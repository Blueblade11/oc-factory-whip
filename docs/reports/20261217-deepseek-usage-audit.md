# DeepSeek API usage audit and optimisation

**Date:** 2026-12-17 · **Issue:** #110 · **Task:** T054 · **Status:** COMPLETE - audit, reusable tool and cost guidance; no unsafe optimisation forced

## 1. Scope and method

Read-only audit of DeepSeek API usage recorded in the OpenCode v2 session
database, separating it from local Qwen usage. A snapshot of
`C:\Users\Blu\.local\share\opencode\opencode.db` (plus `-wal`/`-shm`) was copied
to a temp directory before reading; the source database was never opened for
writing, and the live config and server were untouched.

- Coverage: every request in the snapshot (15,045), of which **335 are metered
  DeepSeek requests** in two sessions on 16-17 Dec 2026.
- Query scripts and CSV/JSON outputs: `.harness/evidence/T054/`
  (`scripts/`, `out/`, `tool-out/`).
- Reusable tool: `tools/deepseek-usage-audit.py` (stdlib only, Python 3.12).

## 2. Cost model

DeepSeek list price for `deepseek-flash` (fetched 2026-12-17 from
<https://api-docs.deepseek.com/quick_start/pricing>), USD per 1M tokens:

| Token class | Off-peak | Peak |
|---|---|---|
| Input, cache hit | 0.003 | 0.006 |
| Input, cache miss | 0.15 | 0.30 |
| Output (reasoning billed at the output rate) | 0.60 | 1.20 |

Peak hours are 01:00-04:00 and 06:00-10:00 UTC, Monday-Friday, excluding Chinese
public holidays (the holiday calendar is not available locally, so a weekday CN
holiday would be over-counted as peak). All other hours are off-peak.

OpenCode's own `cost` field uses the flat **off-peak** rates only. This is
verified exactly: on 16 Dec the reported cost matches the recomputation to nine
decimals, and on 17 Dec the reported $0.376246 is exactly half the peak list
$0.752491. **Peak spend is therefore invisible in the OpenCode cost display.**

## 3. Baseline reconciliation (16 Dec 2026)

| Metric | Given baseline | Recomputed from DB | Delta |
|---|---|---|---|
| API requests | 181 | 179 | -2 |
| Total tokens | 30,935,408 | 30,934,157 | -1,251 |
| Cache-hit input | 28,184,832 | 28,184,576 | -256 |
| Cache-miss input | 2,489,189 | 2,488,207 | -982 |
| Output (+ reasoning) | 261,387 | 261,374 | -13 |
| Input cache-hit rate | 91.9% | 91.9% | 0 |
| Billed cost | $0.614765046 | $0.614609178 | -$0.000155868 |

The deltas are exactly one small request pair: 982 miss + 256 hit + 13 output
tokens prices to $0.000155868 at the rates above. The two requests are in the
baseline but not in this snapshot (assistant rows without `time.created` are
skipped, and the snapshot is a point-in-time copy); everything else matches
token-for-token. The baseline is reproduced.

## 4. Local Qwen vs billable DeepSeek

| Provider / model family | Requests | Reported cost | Notes |
|---|---|---|---|
| `basalt/*` local Qwen | 13,672 | $0 | no marginal API cost |
| `deepseek/deepseek-flash` (metered) | **335** | **$0.990855** | the subject of this audit |
| `opencode-go/deepseek-v4.1-flash*` | 550 | $0 | managed/subscription provider, no per-token charge in the DB |
| `opencode/deepseek-v4.1-flash-free*` | 366 | $0 | free tier |
| `google/gemini-4-hydrogen` | 7 | $0.118781 | out of scope, but 10.7% of all reported spend |
| others (kimi, beam, subq, ...) | 115 | $0 | |

All 335 metered requests were made by the **orchestrator** agent in two
sessions: "DeepSeek temporary orchestration handoff" (238 requests, $0.7986)
and "Basalt API key rotation" (97 requests, $0.1923). Subagent child sessions in
that window ran on local `basalt` models - no DeepSeek spend leaked into them.

## 5. Request-level findings

Totals for the 335 metered requests: 3,236,338 cache-miss input, 82,854,400
cache-hit input, 173,580 output, 254,488 reasoning tokens; overall input
cache-hit rate **96.2%**.

Cost at list price (mixed peak/off-peak): **$1.367100**, of which reported
(off-peak) is $0.990855.

| Component | List cost | Share |
|---|---|---|
| Cache-miss input | $0.597670 | 43.7% |
| Cache-hit input | $0.412573 | 30.2% |
| Reasoning (output rate) | $0.213473 | 15.6% |
| Output | $0.143384 | 10.5% |

Per day:

| Day (UTC) | Band | Requests | Miss in | Hit in | Output | Reasoning | Hit rate | List $ | Reported $ |
|---|---|---|---|---|---|---|---|---|---|
| 2026-12-16 | off-peak | 179 | 2,488,207 | 28,184,576 | 108,186 | 153,188 | 91.9% | 0.614609 | 0.614609 |
| 2026-12-17 | peak | 156 | 748,131 | 54,669,824 | 65,394 | 101,300 | 98.7% | 0.752491 | 0.376246 |

Distributions: prompt tokens p50 197,766 / p90 610,096 / max 727,915
(mean 256,987); cache-miss per request p50 1,327 / p90 7,286 / max 275,370;
output per request p50 352 / p90 838 / max 15,289. 274 requests carried a
>100k prompt, 164 carried >200k, 2 carried <10k.

**Concentration:** the top 10% of requests by miss tokens (33 requests) account
for 83.3% of all cache-miss tokens. High request volume is *not* the problem -
the median request had only ~1.3k cache-miss tokens.

## 6. Cache behaviour and breaks

A cache break is a request with a hit ratio below 30% and at least 10k miss
tokens. There were **12 such requests (3.6%) carrying 2,381,290 miss tokens =
73.6% of all DeepSeek miss tokens** (list cost $0.4235).

| UTC | Session | Miss | Hit | Ratio | Cause label | Gap | Prev ratio |
|---|---|---|---|---|---|---|---|
| 12-16 19:00:26 | handoff | 184,558 | 5,120 | 2.7% | unexplained full miss | 8.6 s | 100% |
| 12-16 19:00:31 | handoff | 185,290 | 5,376 | 2.8% | unexplained full miss | 5.0 s | 3% |
| 12-16 19:00:57 | handoff | 194,154 | 5,248 | 2.6% | unexplained full miss | 6.6 s | 98% |
| 12-16 19:01:01 | handoff | 195,706 | 5,120 | 2.5% | unexplained full miss | 4.1 s | 3% |
| 12-16 19:01:34 | handoff | 195,665 | 5,632 | 2.8% | unexplained full miss | 5.4 s | 100% |
| 12-16 19:01:44 | handoff | 200,366 | 5,504 | 2.7% | unexplained full miss | 10.0 s | 3% |
| 12-16 19:09:18 | handoff | 221,528 | 5,632 | 2.5% | unexplained full miss | 26.2 s | 99% |
| 12-16 19:37:12 | handoff | 230,993 | 5,632 | 2.4% | unexplained full miss | 4.5 s | 61% |
| 12-16 19:37:42 | handoff | 242,045 | 5,760 | 2.3% | unexplained full miss | 7.4 s | 100% |
| 12-16 19:46:46 | key rotation | 231,211 | 0 | 0.0% | model/variant switch | 61.9 s | 100% |
| 12-17 01:31:57 | handoff | 275,370 | 5,120 | 1.8% | variant switch + 5.7 h idle | 21,058 s | 100% |
| 12-17 01:52:37 | handoff | 24,404 | 2,944 | 10.8% | after compaction | 8.5 s | 99% |

Root-cause investigation - what the breaks are **not**:

- Not peak-related: 10 of 12 are off-peak.
- Not model switches: 10 of 12 had the same provider/model/variant as the
  previous request; the two exceptions are labelled above.
- Not subagent transcript bloat: subagent tool results in these sessions total
  13,730 chars, and the child sessions ran on local basalt models.
- Not a prefix rewrite visible in stored history: between a 100%-hit request
  and the next full miss there were 4-26 s gaps and no stored system/user
  message change (history is append-only; tool results attach at the end of the
  previous assistant message).

What is consistent with the data: **provider-side cache availability/eviction**
(or routing to an instance without the cached prefix). The hit ratio returns to
98-100% on the next request with the same prefix, so the prompt itself is
cacheable, and `hit` on a break sits at ~5,120 tokens - roughly the shared
system/tool preamble - while the conversation is re-billed in full. The harness
cannot force a cache hit; the only robust defence is a smaller context, which
shrinks what a miss re-bills. 9 of the 12 breaks happened while child sessions
were active, but breaks also occurred with no active children, so causation is
not claimed.

## 7. Context size and tool output

- Mean prompt 257k tokens, p90 610k, max 728k. Every additional token is
  re-billed on every later request.
- Tool results in DeepSeek sessions: 699 calls, 2,076,092 chars (~519k tokens
  at chars/4). Shell dominates (571 calls, 1.74M chars, max 51,319 chars).
- Estimated **carried tool tokens** (tool result tokens already in context,
  summed over each later request; chars/4 estimate): **61.4M token-requests**,
  i.e. ~74% of the 82.9M cache-hit token volume, worth $0.1841 of cache-hit
  cost at off-peak rates ($0.3682 at peak). This is an upper bound on
  attribution, not a claim that the content was waste.
- The 8 tool results of >=20k chars alone (249,518 chars) carried 24.9M
  token-requests: $0.0746 off-peak / $0.1492 peak.

## 8. Output and reasoning

173,580 output + 254,488 reasoning tokens. Reasoning is **59.5%** of
output-billed tokens and costs $0.2135 at list (15.6% of total). This is model
behaviour (thinking mode), not a harness defect; the `:low` variant exists for
lower effort.

## 9. Inefficiencies ranked

| # | Driver | Measured | Controllable? | Verdict |
|---|---|---|---|---|
| 1 | Cold-cache full misses on huge contexts | 12 req = 73.6% of miss tokens, $0.4235 list | Partly - only by shrinking context | Biggest cost driver; provider-side cause |
| 2 | Peak-hour usage | 156 req at 2x = $0.3762 premium (27.5% of list) | Yes - scheduling | Real, invisible in UI |
| 3 | Carried context (cache-hit input) | $0.4126 (30.2%) | Partly - context discipline | Inherent to long sessions |
| 4 | Verbose tool output | 8 results >=20k chars = $0.0746 off / $0.1492 peak | Yes - targeted commands | Concrete, small-to-moderate |
| 5 | Reasoning tokens | $0.2135 (15.6%) | Model setting | Not a harness issue |
| 6 | Retries / repeated scans | 1 aborted request ($0.0015); 2 duplicate tool calls | Yes | Negligible |

Explicitly **not** waste: the request count (median miss 1,327 tokens; 90% of
requests at >=92.5% hit ratio), subagent usage (local models, $0), compaction
(one compaction followed by a metered request, $0.0089).

## 10. Improvements implemented

1. **`tools/deepseek-usage-audit.py`** - reusable, read-only audit tool:
   provider/model/day/agent/session aggregates, cost decomposition at documented
   prices, cache-break detection with context, tool-output carrying estimate,
   CSV/JSON evidence export.
2. **`orchestration/harness/README.md`** - new "Billable-model cost discipline"
   section with the measured drivers and five concrete rules (lean context,
   capped tool output, no mid-session switches, off-peak scheduling, measure
   first).
3. **`agents/orchestrator.md`** - one rule (6) pointing the orchestrator at the
   same discipline and the audit tool.

No architecture, config, model or engine change was made: the evidence does not
support forcing one (the dominant driver is provider-side, and local-first is
already the policy).

## 11. Verification

- `python tools/deepseek-usage-audit.py` runs cleanly (exit 0) against a
  read-only snapshot; `py_compile` passes.
- The tool reproduces the 16 Dec baseline exactly (`$0.614609178` vs
  `$0.614765046`; the $0.000156 gap is the two requests absent from the
  snapshot - 982 miss + 256 hit + 13 output tokens).
- `summary.json` parses; all CSV outputs load; `cache_breaks.csv` has 12 rows.
- No harness engine file changed, so `harness-tests.ps1` is not required; the
  diff was reviewed by hand.

## 12. Limitations

- Two sessions / two days of DeepSeek data; conclusions about cache eviction are
  inferred from token counters, not from provider internals.
- List prices are DeepSeek's published rates, not the invoice; CN holidays are
  not modelled; `opencode-go` subscription usage is not priced in the DB.
- The carried-token metric uses a chars/4 token estimate.
- OpenCode reports off-peak rates, so any peak-spend analysis here is a
  recomputation, not the UI figure.

## 13. Recommendations not implemented

- Move non-urgent heavy DeepSeek work outside 01:00-04:00 / 06:00-10:00 UTC
  weekdays (worth up to $0.3762 on this dataset).
- Pin one model variant per billable session (a switch cost a 231k-token miss).
- Compact earlier when a billable session approaches the context limit; the
  p90 prompt is already 610k tokens.
- Investigate the `google/gemini-4-hydrogen` spend ($0.1188 for 7 requests)
  separately - out of scope for #110.

## 14. Reproduce

```powershell
python tools/deepseek-usage-audit.py --out .harness/evidence/T054/tool-out --day 2026-12-16
```

The command copies the live DB (db + WAL + SHM) to a temp directory, reads only
the copy, and prints/writes the tables above.
