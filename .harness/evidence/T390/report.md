# T390 / #480 — post-change verification of reasoning-setting impact: evidence report

- **Task:** T390 (board), **Issue:** #480 (Blueblade11/oc-factory-whip)
- **Branch:** `worktree-implementer-fog2hb` (from `origin/main` @ `730b48f3`)
- **Change under test:** T389 / #479 — model-level
  `providers.opencode-go.models.hy4-flash.settings.reasoningEffort = "none"` in the live
  `~/.config/opencode/opencode.json` (owner-approved, applied per T389 comment
  `2026-12-30T15:48:07Z`; rollback = remove the setting).
- **Declared verification (issue #480):** compare orchestrator output-budget
  consumption, compaction frequency, and brief quality over a bounded sample;
  recommend rollback if quality regresses.
- **Method:** 100% deterministic, zero inference/LLM calls. Read-only snapshot copy of
  `opencode.db` (SQLite v2 schema), read-only scan of `opencode.log`, read-only JSON
  parse of the live config; only the setting value is emitted, never secrets.

## Outcome

**VERDICT: `PASS_NO_REGRESSION` — rollback NOT recommended. The setting is confirmed effective.**

Refresh run at **2026-12-31T23:15:21Z** (POST window 13.0 h after the effective restart):

- **135** bare (`default`-variant) `opencode-go/hy4-flash` post-change requests — above the
  10-request bounded-sample floor (T1143/#1190) — and **all 135 spent 0 reasoning tokens**
  (47,763 output tokens total; `zero_reasoning` 135/135; 0 empty outputs on the affected model).
- PRE baseline for the same variant: 15,554 requests spending **38.7%** of their output
  budget on reasoning. The setting removed exactly that share on bare calls — the expected
  effect sized by the superseded run's natural experiment — with no quality regression.
- No rollback threshold tripped: compaction rate **0.821**/100 orchestrator requests POST
  (threshold 3.026; PRE 1.351; POST compactions 6, all completed), brief over-guideline
  rate **10.6%** POST (threshold 83.2%; PRE 66.6%).

The first sampler run (2026-12-31T10:26:58Z snapshot, commit `2583923`) returned
`INCONCLUSIVE_NO_POST_CHANGE_SAMPLE` because the POST window then held 0 affected-model
requests (server restart 10:15:11Z, snapshot 11.8 min later). That verdict is superseded
by this refresh; superseded artifacts remain in git history at `2583923`.

## Change timeline (deterministic evidence)

| Evidence | Value |
| --- | --- |
| Applied (T389 completion comment) | `2026-12-30T15:48:07Z` (config edit, owner-coordinated) |
| Live config now (read-only) | sha256 `eb831371fdd32679f8f275e612922f2390e08a6b6df4b939690f744f303690f6`, mtime `2026-12-31T22:51:07Z` (owner re-edited config after T389; setting under test still present), `opencode-go.models.hy4-flash.settings = {"reasoningEffort": "none"}`, backup `opencode.json.bak-20261231-hy4-reasoning-none` present |
| Effective restart (server log runs, `role=server`) | `af4083e1` last `2026-12-31T10:14:50Z` → `c47132ec` first `2026-12-31T10:15:11Z` |

## Bounded sample (refresh run, now = 2026-12-31T23:15:21Z)

- **PRE window:** `2026-12-24T10:15:11Z .. 2026-12-31T10:15:11Z` (7 days ending at the
  effective restart).
- **POST window:** `2026-12-31T10:15:11Z .. 2026-12-31T23:15:21Z` (restart → snapshot, 13.0 h).
- **Orchestrator scope:** sessions with `agent='orchestrator'` in the main project
  `F:/Opencode Projects/oc-factory-whip`, plus the designated Oscar session
  `ses_d52d99921ffeRTRyl9rpQ5SziN`.
- **Brief scope:** first user message of child (subagent) sessions of those orchestrator
  sessions, harness prologue stripped, task body measured.
- **Snapshot note:** PRE counts are recomputed against the current DB snapshot; session GC
  between the two runs trimmed PRE history (orchestrator requests 11,358 → 5,774;
  compactions 117 → 78). The PRE anchor (effective restart) is unchanged, so the
  comparison stays valid; verdict thresholds are rate-normalized (T1143).

### Orchestrator metrics (PRE → POST)

| Metric | PRE (7 d) | POST (13.0 h) |
| --- | ---: | ---: |
| Requests (assistant) | 5,774 | 731 |
| … of which affected model (`opencode-go/hy4-flash#default`) | 0 | 0 |
| Output tokens | 3,149,945 | 397,474 |
| Reasoning tokens | 2,194,285 | 0 |
| Reasoning share of output budget | 41.1% | 0.0% |
| Budget/request p50 / p90 / max (output+reasoning) | 561 / 1,996.7 / 15,025 | 390 / 1,044 / 4,042 |
| Empty-output requests | 19 (0.3%) | 15 (2.1%) — see advisories |
| Compaction events | 78 (all completed) | 6 (all completed; 4 auto, 2 manual) |
| Orchestrator briefs (children) | 722 | 161 |
| Brief task-body chars p50 / p90 / max | 1,896 / 3,349 / 8,728 | 942 / 1,564 / 2,965 |
| Briefs over 1,500-char guideline | 481 (66.6%) | 17 (10.6%) |
| Briefs with task id / issue ref / scope-or-acceptance / report-or-evidence | 689 / 670 / 392 / 714 (95.4 / 92.8 / 54.3 / 98.9%) | 141 / 128 / 138 / 159 (87.6 / 79.5 / 85.7 / 98.8%) |

POST orchestrator traffic ran on `vercel/deepseek/deepseek-v4.1-flash-1214#low` (497) and
`opencode/hy4-flash-free#none` (234) — neither is the model the setting targets; the
orchestrator made 0 affected-model requests in POST, so orchestrator-side metrics alone
cannot exercise the setting (advisory below). The bounded-sample floor is met by
worker/explore/verifier traffic on the affected model (135 POST default-variant requests).

### Affected model (`opencode-go/hy4-flash`) — all agents, by variant

| Variant | PRE requests | PRE output | PRE reasoning | PRE reasoning share | POST requests | POST reasoning share |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `default` (bare — the setting now applies) | 15,554 | 3,563,827 | 2,254,055 | 38.7% | **135** | **0.0%** |
| `none` (explicit `#none`) | 9,403 | 2,503,254 | 0 | 0.0% | 392 | 0.0% |
| **Total** | 24,957 | 6,067,081 | 2,254,055 | — | **527** | — |

## Verdict rules (in `sample.py`, deterministic; T1143/#1190)

- POST `opencode-go/hy4-flash` **default-variant** requests < 10 (bounded-sample floor;
  explicit `#none` calls do not count because they already spent 0 reasoning before the
  change) → `INCONCLUSIVE_NO_POST_CHANGE_SAMPLE`, exit 3, `rollback_recommended=false`.
- Otherwise evaluate rate-normalized rollback thresholds:
  - compaction rate per 100 orchestrator requests: trip when
    `post_rate > pre_rate*1.5 + 1.0` **and** POST compactions ≥ 3;
  - brief over-guideline rate: trip when `post_pct > min(95, pre_pct + max(15, pre_pct*0.25))`
    with ≥ 5 POST briefs.
  → `PASS_NO_REGRESSION` (exit 0) or `FAIL_ROLLBACK_RECOMMENDED` (exit 1).
- Rollback procedure if ever triggered (owner-coordinated, NOT executed here — not
  triggered): remove `settings.reasoningEffort` from `opencode-go.models.hy4-flash` in
  `~/.config/opencode/opencode.json`, restore from
  `opencode.json.bak-20261231-hy4-reasoning-none` if needed, restart the server.

## Checks run (exact commands and outcomes)

| Command | Outcome |
| --- | --- |
| `python .harness/evidence/T390/sample.py` | exit **0** — `PASS_NO_REGRESSION`, `rollback_recommended=false`; report + summary rewritten (`sample-run.out`, `sample-report.json`, `sample-summary.txt`) |
| `python .harness/evidence/T390/test_sample.py` | 23 tests OK — hermetic rate-normalization, default-variant floor, pure `window_metrics`, fixed-now e2e (`test-sample.out`) |
| `python .harness/evidence/T390/proof_fixed_now.py` | exit 0 `PROOF PASS` — fixed-now synthetic snapshot shaped like the superseded evidence; never touches live DB/log/config (`sample-proof.out`) |
| `python -m py_compile sample.py test_sample.py proof_fixed_now.py` | exit 0 |
| `pwsh tools/check.ps1 -ChangedFiles <changed evidence files>` | exit 0 — no `.ps1` changed, 0 suites mapped (changed-mode, no fallback); full log in commit message |

## Re-run instructions

```powershell
python .harness/evidence/T390/sample.py
# exits 0 PASS_NO_REGRESSION | 1 FAIL_ROLLBACK_RECOMMENDED | 3 INCONCLUSIVE_NO_POST_CHANGE_SAMPLE
```

Outputs `sample-report.json` and `sample-summary.txt` in this directory. The PRE window
base is derived from the log restart, not hardcoded, so a verifier re-run on the current
live DB reproduces the verdict path (counts grow with live traffic; the POST floor of 10
affected-model requests and the rate thresholds are the gate).

## Deviations / notes / advisories

- **No sampler logic or docs change** was needed for this refresh: the deliverable is the
  evidence and the reproducible sampler under `.harness/evidence/T390/` (`.harness/` is
  gitignored, evidence force-added per precedent). This commit refreshes the evidence
  artifacts (`report.md`, `sample-report.json`, `sample-summary.txt`, `sample-run.out`,
  `test-sample.out`, `sample-proof.out`) from the conclusive run. No `tasks.json` /
  `journal.jsonl` edit, no publish action.
- **Advisory (orchestrator observability, carries over):** the orchestrator runs
  `opencode/hy4-flash-free#none` / `vercel/deepseek...#low`, not bare `opencode-go/hy4-flash`
  (0 affected-model orchestrator requests in both windows of this snapshot). Orchestrator-specific
  output/compaction/brief metrics may never exercise the setting unless the orchestrator model is
  switched to bare `opencode-go/hy4-flash`. The measurable impact surface is worker/explore/
  verifier `opencode-go/hy4-flash` default-variant requests — the sampler covers both and the
  floor is met at model level.
- **Observation (not attributable to the setting):** POST orchestrator empty-output rate is
  2.1% (15/731) vs PRE 0.3% (19/5,774). All POST orchestrator traffic ran on unaffected
  models (deepseek/free); affected-model POST empty outputs are 0. The approved verdict rules
  carry no empty-output threshold; recorded for owner review only.
- **Observation (brief structural markers):** POST task-id/issue-ref marker rates dipped
  (95.4% → 87.6% / 92.8% → 79.5%) while scope/report markers rose (54.3% → 85.7% /
  98.9% → 98.8%). The approved brief-quality gate (over-guideline rate) improved sharply
  (66.6% → 10.6%) and does not trip; marker dips are descriptive, flagged for owner review.
- **Advisory (PRE baseline quality, pre-existing):** 66.6% of PRE orchestrator briefs exceed
  the 1,500-char guidance in AGENTS.md; POST is 10.6%. The improvement is not caused by the
  reasoning setting; the pre-existing overage is outside T390's scope to fix.
- This implementer does not certify independent verifier stages 1/6 (D-228).