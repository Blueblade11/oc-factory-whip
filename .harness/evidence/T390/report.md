# T390 / #480 — post-change verification of reasoning-setting impact: evidence report

- **Task:** T390 (board), **Issue:** #480 (Blueblade11/oc-factory-whip)
- **Branch:** `worktree-implementer-x2i1ey` (from `origin/main` @ `8857ccda`)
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

**VERDICT: `INCONCLUSIVE_NO_POST_CHANGE_SAMPLE` — rollback NOT recommended.**

The setting was applied to config on 2026-12-30, but the OpenCode server only loads
it at process start: the server that first ran with it started at
**2026-12-31T10:15:11Z** (log run `c47132ec`; prior run `af4083e1` last line
10:14:50Z). At snapshot time (2026-12-31T10:26:58Z, ~11.8 min of post-change life)
there were **0 `opencode-go/hy4-flash` requests** and **0 orchestrator requests on
the affected model** after the restart, so the post-change comparison cannot yet be
evaluated. No regression signal exists (no affected-model traffic), hence no rollback.

Re-run trigger (advisory): re-run the sampler once the affected model has accumulated
a bounded post-change sample (floor: 10 `opencode-go/hy4-flash` requests), or after
the next orchestrator cycle that uses `opencode-go/hy4-flash` bare. No config, board
or journal edit is made here.

## Change timeline (deterministic evidence)

| Evidence | Value |
| --- | --- |
| Applied (T389 completion comment) | `2026-12-30T15:48:07Z` (config edit, owner-coordinated) |
| Live config now (`opencode.json`, read-only) | sha256 `ca84f40dbef3809eaf8d14f7a108984e2d0e016f7cd36f4d5a19ab6d1f020517`, mtime `2026-12-31T02:23:00Z` (later owner edits), `opencode-go.models.hy4-flash.settings = {"reasoningEffort": "none"}`, backup `opencode.json.bak-20261231-hy4-reasoning-none` present |
| Effective restart (server log runs, `role=server`) | `af4083e1` last `2026-12-31T10:14:50Z` → `c47132ec` first `2026-12-31T10:15:11Z` |

## Bounded sample

- **PRE window:** `2026-12-24T10:15:11Z .. 2026-12-31T10:15:11Z` (7 days ending at the
  effective restart).
- **POST window:** `2026-12-31T10:15:11Z .. 2026-12-31T10:26:58Z` (restart → snapshot).
- **Orchestrator scope:** sessions with `agent='orchestrator'` in the main project
  `F:/Opencode Projects/oc-factory-whip`, plus the designated Oscar session
  `ses_d52d99921ffeRTRyl9rpQ5SziN` (currently on `opencode/hy4-flash-free#none`).
- **Brief scope:** first user message of child (subagent) sessions of those
  orchestrator sessions, harness prologue stripped, task body measured.

### Orchestrator metrics (pre → post)

| Metric | PRE (7d) | POST (11.8 min) |
| --- | ---: | ---: |
| Requests (assistant) | 11,358 | 20 |
| … of which affected model (`opencode-go/hy4-flash#default`) | 6 | **0** |
| Output tokens | 5,368,415 | 7,262 |
| Reasoning tokens | 3,953,665 | 0 |
| Reasoning share of output budget | 42.4% | 0.0% |
| Budget/request p50 / p90 / max (output+reasoning) | 463 / 1,799 / 16,384 | — (all 20 on `opencode/hy4-flash-free#none`) |
| Empty-output requests | 38 | 0 |
| Compaction events (status) | 117 (115 completed, 2 failed; 110 auto, 7 manual) | 0 |
| Orchestrator briefs (children) | 940 | 4 |
| Brief task-body chars p50 / p90 / max | 2,000 / 3,833 / 8,728 | 811 / 892 / 918 |
| Briefs over 1,500-char guideline | 661 (70.3%) | 0 |
| Briefs with task id / issue ref / scope-or-acceptance / report-or-evidence | 888 / 868 / 518 / 927 | 4 / 4 / 4 / 4 |

Post-restart orchestrator traffic was entirely `opencode/hy4-flash-free#none`
(provider `opencode`, free model — **not** the model the setting targets; it was
already `#none`/0-reasoning). All 20 post-window orchestrator requests therefore say
nothing about the setting's impact.

### Affected model (`opencode-go/hy4-flash`) — all agents, by variant

| Variant | PRE requests | PRE output | PRE reasoning | PRE reasoning share | POST requests |
| --- | ---: | ---: | ---: | ---: | ---: |
| `default` (bare, thinking on before restart) | 15,676 | 3,597,617 | 2,277,061 | 38.8% | **0** |
| `none` (explicit `#none`) | 9,403 | 2,503,254 | 0 | 0.0% | **0** |
| **Total** | 25,079 | 6,100,871 | 2,277,061 | — | **0** |

Pre-change natural experiment (usable only as expected-effect sizing, **not** a
post-change measurement): bare `default` hy4-flash calls spent 38.8% of their
output budget on reasoning, explicit `#none` spent 0%. Post-change, bare calls are
expected to behave like `#none` (0 reasoning), i.e. the setting should remove
roughly that share of output-budget consumption on bare `opencode-go/hy4-flash`
calls. This is exactly what the next post-change sample must confirm.

## Verdict rules (in `sample.py`, deterministic)

T1143 (#1190) updated the rules from raw-count to rate-normalized thresholds and
tightened the floor to the default variant:

- POST `opencode-go/hy4-flash` **default-variant** requests < 10 (bounded-sample
  floor; explicit `#none` calls do not count because they already spent 0 reasoning
  before the change) → `INCONCLUSIVE_NO_POST_CHANGE_SAMPLE`, exit 3,
  `rollback_recommended=false`.
- Otherwise evaluate rate-normalized rollback thresholds:
  - compaction rate per 100 orchestrator requests: trip when
    `post_rate > pre_rate*1.5 + 1.0` **and** POST compactions ≥ 3;
  - brief over-guideline rate: trip when `post_pct > min(95, pre_pct + max(15, pre_pct*0.25))`
    with ≥ 5 POST briefs.
  → `PASS_NO_REGRESSION` (exit 0) or `FAIL_ROLLBACK_RECOMMENDED` (exit 1).
- Rollback procedure if ever triggered (owner-coordinated, not executed here):
  remove `settings.reasoningEffort` from `opencode-go.models.hy4-flash` in
  `~/.config/opencode/opencode.json`, restore from
  `opencode.json.bak-20261231-hy4-reasoning-none` if needed, restart the server.

## Checks run (exact commands and outcomes)

| Command | Outcome |
| --- | --- |
| `python .harness/evidence/T390/sample.py` | exit **3** — `INCONCLUSIVE_NO_POST_CHANGE_SAMPLE`, report + summary rewritten (see `sample-run.out`, `sample-report.json`, `sample-summary.txt`) |
| `python -m py_compile .harness/evidence/T390/sample.py .harness/evidence/T390/test_sample.py` | exit 0 (T1143) |
| `python .harness/evidence/T390/test_sample.py` | 23 tests OK — hermetic rate-normalization, default-variant floor, pure `window_metrics`, fixed-now e2e (T1143; `test-sample.out`) |
| `python .harness/evidence/T390/proof_fixed_now.py` | exit 0 `PROOF PASS` — fixed-now `--now=2026-12-31T10:26:58Z` synthetic snapshot shaped like this evidence: exit **3**, `INCONCLUSIVE_NO_POST_CHANGE_SAMPLE`, `rollback_recommended=False` (`sample-proof.out`) |

`T1143(#1190)` added `test_sample.py` (23 hermetic tests, including fixed-now
end-to-end runs that never touch the live DB/log/config) and `proof_fixed_now.py`.
`window_metrics(con, log_path, sess_ids, lo_dt, hi_dt, project=...)` and the new
`compute_rates` / `evaluate_verdict` are pure and importable (no module-global
`args`). Verdict semantics preserved: current evidence stays
`INCONCLUSIVE_NO_POST_CHANGE_SAMPLE`, rollback not recommended.

`sample.py` copies `opencode.db` + `-wal` + `-shm` to a temp dir and opens the copy
`mode=ro` (same read-only pattern as `tools/deepseek-usage-audit.py`); it never opens
the live DB for writing, never calls a model or network, and only writes its own
`--out` directory (default: this evidence dir).

## Re-run instructions

```powershell
python .harness/evidence/T390/sample.py
# exits 0 PASS_NO_REGRESSION | 1 FAIL_ROLLBACK_RECOMMENDED | 3 INCONCLUSIVE_NO_POST_CHANGE_SAMPLE
```

Outputs `sample-report.json` and `sample-summary.txt` in this directory. Fast-forward
the PRE window base is derived from the log restart, not hardcoded, so a verifier
re-run on the current live DB reproduces the same verdict (counts grow with live
traffic; the POST floor of 10 affected-model requests is the gate).

## Deviations / notes / advisories

- **No code or docs change** is required for T390; the deliverable is this evidence
  and the reproducible sampler kept under `.harness/evidence/T390/` (`.harness/` is
  gitignored, evidence force-added per precedent). No `tasks.json` / `journal.jsonl`
  edit, no publish action.
- **Advisory (config drift makes orchestrator impact unobservable):** the orchestrator
  now runs `opencode/hy4-flash-free#none` / `basalt/qwen4-local#low` /
  `vercel/deepseek...`, not bare `opencode-go/hy4-flash`; the orchestrator used the
  affected model only 6 times in the 7-day PRE window. Orchestrator-specific output/
  compaction/brief metrics may therefore never exercise the setting unless the
  orchestrator model is switched to bare `opencode-go/hy4-flash`. The measurable
  impact surface is worker/explore/verifier `opencode-go/hy4-flash` default-variant
  requests (15,676 in PRE) — the sampler covers both.
- **Advisory (re-run):** re-dispatch T390 (or run `sample.py`) after a bounded
  post-change sample accrues; until then the change is unverified but has no
  regression evidence, and the backup file is in place for rollback.
- **Advisory (PRE baseline quality observation, not caused by the change):** 70.3% of
  PRE orchestrator briefs exceed the 1,500-char guidance in AGENTS.md; that is
  pre-existing and outside T390's scope to fix.
- This implementer does not certify independent verifier stages 1/6.
