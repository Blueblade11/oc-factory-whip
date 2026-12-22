# Harness baseline metrics (T306 §5.2 step 2 / #376)

Read-only tool that derives the swarm/flow baseline metrics from an existing
`.harness/journal.jsonl` (and `tasks.json` when present). No new
instrumentation, no engine changes, no writes to harness state.

## Tool

- Canonical: `modules/factory-tools/tools/harness-metrics.ps1`
- Compat shim: `tools/harness-metrics.ps1`

## Usage

```powershell
# Text report (default)
pwsh -NoProfile -File tools/harness-metrics.ps1 -ProjectPath D:\oc-factory-whip

# Explicit harness dir + JSON
pwsh -NoProfile -File tools/harness-metrics.ps1 -HarnessDir D:\oc-factory-whip\.harness -Json

# Write to a file (also prints to stdout)
pwsh -NoProfile -File tools/harness-metrics.ps1 -ProjectPath . -OutputPath .harness/evidence/metrics.txt
```

## Metrics (T306 Appendix B / §5.6)

| Metric | Formula | Note |
|---|---|---|
| Lead time | `complete.at - claim.at` (fallback `start.at`) | per completed cycle |
| Implementation time | `impl-done.at - start.at` | |
| Verification time | last `verify.at - impl-done.at` | any verify result |
| Integration time | merge-admission/PR merge -> merged | **N/A** when journal lacks merge timestamps; board `complete` is not a merge endpoint |
| Queue wait | `claim.at - ready time` (deps' last complete, else `add.at`) | approximated; engine does not record ready timestamp |
| Rework | count of `fail` + `verify(result=fail)` + `reopen` per completed cycle | |
| Recovery incidents | `reap` where same task has a later `verify` record or an earlier merge event | heuristic; merge-event detection best-effort |
| Coordinator chatter | board/gh calls per completed task | **N/A** (journal has no invoker identity; session-log proxy only) |

Reports medians and p90 with sample counts (not single runs).

## Caveats / trust boundary

- This is step 2 of the T306 §5.2 minimal sequence. Step 1 (recovery guard:
  verification-preserving reap + merged-PR guard + engine-owned reconcile path)
  is a prerequisite for *fully trustworthy* measurement because silent rework can
  be under-counted. This tool reports the baseline with explicit caveats; it does
  **not** waive step 1.
- Timestamps are wall clock; multi-agent interleaving makes attribution
  approximate. Legacy/malformed journal lines are skipped and counted.
- Read-only: no engine changes, no merge authority, no G7 paths, no agent/role
  changes. Safe to run against any project `.harness/` directory.
