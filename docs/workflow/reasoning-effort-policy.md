# Reasoning-effort policy and measured token impact (T379 / FQ-4, T391 / #481)

Final record of the reasoning-effort policy for worker dispatch chains and the
live `opencode-go/hy4-flash` setting, the measured post-change token impact, and
the rollback procedure. Normative source is the registry and the live config;
this note is the policy record and rationale. Decision: `docs/DECISIONS.md`
D-256. Issue: #481 (T391); lineage T379 (#466), T388 (#478), T389 (#479),
T390 (#480), T915 (#832), T1143 (#1190).

**Evidence (single source of the figures below):**
[`.harness/evidence/T390/report.md`](../../.harness/evidence/T390/report.md)
(T390 / #480, PR #1290, merge `858edc2`), with `sample-report.json`,
`sample-summary.txt` and the deterministic sampler `sample.py` / `test_sample.py`
in the same directory. What the sampler measures and how the verdict rules work
is defined there and is not repeated here.

## Policy

1. **Worker dispatch chains default to `low`/`none` (T915 / #832; owner
   directive 2026-12-26).** Registry rule:
   `docs/registries/worker-models/model-category-buckets.json` `thinking_policy`
   (lines 32-40) - every model class defaults to LOW or NONE where the provider
   exposes the variant; raise only when owner-directed. Emitted model strings
   carry `#low`/`#none` (e.g. `opencode-go/beam-contributor#low`,
   `vercel/deepseek/*#none`, `basalt/qwen4-local#low`); providers with no
   thinking variants stay as-is. `worker-model-select.ps1` coerces stale
   high/xhigh/max/medium defaults to none/low. Chain layout and selector
   behaviour: [`worker-model-allocation.md`](worker-model-allocation.md).
2. **Live model-level setting for `opencode-go/hy4-flash`:**
   `providers.opencode-go.models.hy4-flash.settings.reasoningEffort = "none"` in
   the host file `~/.config/opencode/opencode.json` (outside the repo).
   Owner-approved, applied 2026-12-30T15:48:07Z (T389 / #479 completion
   comment; implementation evidence in the host `.harness/evidence/T389/`, not
   tracked), backup `opencode.json.bak-20261231-hy4-reasoning-none`, effective
   at the server process start 2026-12-31T10:15:11Z (run `c47132ec`; T390
   report, "Change timeline"). Rationale (T379 investigation `#466`; T388 probe
   `#478`, host evidence `.harness/evidence/T379/` and `T388/` not tracked):
   `hy4-flash` thinking is ON by default, reasoning tokens are billed as output
   and consume the same `max_tokens` budget, and only `reasoning_effort: "none"`
   disables it.
3. **Dispatch quarantine (D-252, T1106 / #1082; owner directive 2026-12-30).**
   `opencode-go/hy4-flash` is listed in `worker_quarantine.models` in the same
   registry file (lines 243-246): excluded from `worker-model-select`
   rotation/fallback until the owner re-enables it. The model-level setting
   therefore has no worker-dispatch selection effect while the quarantine holds;
   catalog entry and free-bucket eligibility are unchanged.
4. **Orchestrator traffic is not on the affected model.** In both T390 windows
   the orchestrator ran `opencode/hy4-flash-free#none` and
   `vercel/deepseek/deepseek-v4.1-flash-1214#low`, so orchestrator-side metrics
   alone cannot exercise the setting (T390 report, advisory).

## Measured token impact (T390, verdict `PASS_NO_REGRESSION`)

Sampler run 2026-12-31T23:15:21Z. PRE window 2026-12-24T10:15:11Z ..
2026-12-31T10:15:11Z (7 days ending at the effective restart); POST window
2026-12-31T10:15:11Z .. 2026-12-31T23:15:21Z (13.0 h). All figures are from the
T390 report and `sample-summary.txt`; the sampler is deterministic and
zero-inference (read-only copy of `opencode.db`, `opencode.log`, config).

| Metric | PRE | POST |
| --- | ---: | ---: |
| `opencode-go/hy4-flash` **default**-variant (bare) requests | 15,554 | **135** (floor 10, T1143) |
| Reasoning tokens on that variant | 2,254,055 | **0** (0/135 requests) |
| Reasoning share of output budget, that variant | 38.7% | **0.0%** |
| Output tokens, that variant | 3,563,827 | 47,763 |
| `#none` explicit variant requests / reasoning tokens | 9,403 / 0 | 392 / 0 |
| Orchestrator requests (affected-model requests) | 5,774 (0) | 731 (0) |
| Orchestrator reasoning share of output budget | 41.1% | 0.0% |
| Compactions per 100 orchestrator requests | 1.351 | **0.821** (threshold 3.026) |
| Compaction events (all completed) | 78 | 6 |
| Briefs over the 1,500-char guideline | 66.6% (481/722) | **10.6%** (17/161; threshold 83.2%) |
| Orchestrator budget/request p50 / p90 / max | 561 / 1,997 / 15,025 | 390 / 1,044 / 4,042 |

Reading of the evidence (as recorded in the T390 report):

- The setting removed the reasoning share measured on bare calls in PRE (38.7%):
  135/135 POST default-variant requests spent zero reasoning tokens, 0 empty
  outputs on the affected model, and no quality gate tripped.
- **Verdict `PASS_NO_REGRESSION` (exit 0), rollback not recommended.** Both
  rate-normalized rollback thresholds stayed below their trip points
  (compaction 0.821 vs 3.026; brief over-guideline 10.6% vs 83.2%).
- The earlier run at 2026-12-31T10:26:58Z returned
  `INCONCLUSIVE_NO_POST_CHANGE_SAMPLE` (0 POST requests 11.8 min after the
  restart; artifacts at commit `2583923`, PR #1196 / #1190). It is superseded by
  the POST sample above. An independent verifier recheck of that earlier state
  is in the host `.harness/evidence/T390-verify/` (not tracked).
- PRE counts were recomputed against the current DB snapshot (session GC trimmed
  PRE orchestrator history, 11,358 -> 5,774 requests); the PRE anchor (effective
  restart) is unchanged and the thresholds are rate-normalized.

Limits and advisories carried from the T390 report (not attributable to the
setting; owner review only):

- Orchestrator observability: 0 affected-model orchestrator requests in both
  windows; the sample floor is met by all-agent traffic on the affected model
  (135 POST default-variant requests). The sampler reports the affected model by
  variant only (no dispatch-source attribution), and the D-252 quarantine keeps
  `worker-model-select` from selecting it for worker dispatch.
- POST orchestrator empty-output rate 2.1% (15/731) vs PRE 0.3% (19/5,774); all
  POST orchestrator traffic ran on unaffected models and affected-model POST
  empty outputs are 0. No approved threshold applies.
- Brief structural markers dipped (task-id/issue-ref) while scope/report markers
  rose; the approved gate (over-guideline rate) improved and did not trip; the
  marker dips are descriptive.
- PRE brief over-guideline rate (66.6%) is a pre-existing quality signal; its
  POST improvement is not caused by the reasoning setting.

## Rollback procedure (owner-coordinated; NOT triggered)

Model-level setting (live config):

1. Back up the current `~/.config/opencode/opencode.json` (e.g.
   `opencode.json.bak-YYYYMMDD-hy4-reasoning-rollback`).
2. Remove `settings.reasoningEffort` from `providers.opencode-go.models.hy4-flash`
   (or restore that block from `opencode.json.bak-20261231-hy4-reasoning-none`);
   change no other key.
3. Validate the JSON and confirm the only diff is that key.
4. Restart the OpenCode server (owner-coordinated, T390 report) so the setting
   unloads; re-run `python .harness/evidence/T390/sample.py` if a measurement is
   wanted (exit 0 `PASS_NO_REGRESSION`, 1 `FAIL_ROLLBACK_RECOMMENDED`, 3
   `INCONCLUSIVE_NO_POST_CHANGE_SAMPLE`).

Rollback triggers are the T390 verdict rules only (defined in `sample.py` and
the T390 report): a POST default-variant sample of at least 10 requests, then
either rate-normalized threshold trips -> `FAIL_ROLLBACK_RECOMMENDED`.

Policy-level rollback (worker dispatch chains): revert the `thinking_policy` /
`default_variant` values in
`docs/registries/worker-models/model-category-buckets.json` and
`docs/registries/role-model-pool.json`, or revert T915 / #832 (`eb3424a`); the
selector and its tests follow the registry.

## Scope

- This note changes no live host config and no registry value; the live setting
  is host-owned and was applied by the owner-coordinated T389 task.
- `.harness/DECISIONS.md` is the production-only operational log; the tracked
  record of this decision is `docs/DECISIONS.md` D-256.
