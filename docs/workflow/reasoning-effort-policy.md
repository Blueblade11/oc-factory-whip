# Reasoning-Effort Policy and Measured Token Impact (T379 / FQ-4, T391 / #481)

Final record of the reasoning-effort policy for worker dispatch chains and live
model configs, the measured pre-change token impact on `opencode-go/hy4-flash`,
and the rollback procedure. Companion tasks: T379 investigation (#466),
T388 probe (#478), T389 live apply (#479), T390 verification (#480), T915
policy (#832).

Canonical records: `docs/DECISIONS.md` (D-256), `.harness/DECISIONS.md`
(production-only mirror), `.harness/evidence/T379/`,
`.harness/evidence/T389/`, `.harness/evidence/T390/` (T390 evidence is not yet
on `origin/main`; see issue #1190 and PR #1196), issues #466, #478, #479,
#480, #481, PR #1196.

## Final policy

1. **Worker dispatch chains (T915 / #832, owner directive 2026-12-26):** every
   model class (paid / cheap / free / local) defaults to `low` or `none`
   reasoning where the provider exposes the variant; `high`/`xhigh` only on
   explicit owner direction. Emitted model strings carry `#low`/`#none`
   (e.g. `opencode-go/beam-contributor#low`, `vercel/deepseek/*#none`,
   `basalt/qwen4-local#low`). Models with no thinking variants
   (`opencode-go/iceman-contributor-free`, Command Code `:free`) stay bare.
   Registry defaults live in
   `docs/registries/worker-models/model-category-buckets.json`
   (`thinking_policy` + per-entry `default_variant`);
   `modules/factory-tools/tools/worker-model-select.ps1` coerces stale
   high/xhigh/max/medium defaults to none/low and appends the policy suffix to
   bare bucket-mode escalation/host slots. Explicit inline `#variant` overrides
   and legacy `-NoCategoryBuckets` chains are preserved. `verifier` / `explorer`
   role pools (`docs/registries/role-model-pool.json`) follow the same policy.
2. **Live model-level setting for `opencode-go/hy4-flash` (T389 / #479,
   owner-approved, applied 2026-12-30T15:48:07Z):**
   `providers.opencode-go.models.hy4-flash.settings.reasoningEffort = "none"` in
   the live `~/.config/opencode/opencode.json` (host file, outside the repo;
   backup `opencode.json.bak-20261231-hy4-reasoning-none`). It loads only at
   OpenCode server start (effective restart 2026-12-31T10:15:11Z).
   Rationale (#466 investigation, #478 probe): `hy4-flash` thinking is ON by
   default (omitted, `medium`, `high`, `xhigh` and `max` all trigger the single
   `high` thinking mode), `enable_thinking=false` is ignored, and reasoning
   tokens are billed as output and consume the same `max_tokens` budget; only
   `reasoning_effort: "none"` disables thinking.
3. **Dispatch quarantine (D-252, T1106 / #1082):** `opencode-go/hy4-flash` is
   quarantined from subagent dispatch rotation (repeated 429s), so the model
   setting has no dispatch impact until it is reinstated.

## Measured token impact

Figures are from the deterministic T390 sampler over the 7-day PRE window
`2026-12-24T10:15:11Z .. 2026-12-31T10:15:11Z`, as recorded in issue #1190 and
PR #1196 (T1143; not merged to `origin/main` at the time of writing). No
post-change sample exists yet.

### Pre-change natural experiment - `opencode-go/hy4-flash` by variant (all agents)

| Variant | Requests | Output tokens | Reasoning tokens | Reasoning share of output |
| --- | ---: | ---: | ---: | ---: |
| `default` (bare, thinking on) | 15,676 | 3,597,617 | 2,277,061 | 38.8% |
| `none` (explicit `#none`) | 9,403 | 2,503,254 | 0 | 0.0% |
| Total | 25,079 | 6,100,871 | 2,277,061 | - |

Expected effect (pre-change sizing only, **not** a post-change measurement):
bare default calls should behave like `#none` (0 reasoning), removing roughly
38.8% of output-budget consumption on the 15,676 default-variant calls per 7
days (2,277,061 reasoning tokens per 7 days in PRE).

### Orchestrator baseline (PRE, 7 days)

| Metric | PRE (7 days) |
| --- | ---: |
| Assistant requests | 11,358 (6 on `opencode-go/hy4-flash#default`) |
| Output budget/request p50 / p90 / max | 463 / 1,799 / 16,384 |
| Empty-output requests | 38 |
| Compaction events | 117 (110 auto, 7 manual; 115 completed, 2 failed) |
| Orchestrator briefs (children) | 940 |
| Briefs over 1,500-char guideline | 661 (70.3%) |

### Post-change verification (T390 / #480)

Verdict `INCONCLUSIVE_NO_POST_CHANGE_SAMPLE` (exit 3,
`rollback_recommended=false`) at sample time `2026-12-31T10:26:58Z`, ~11.8 min
after the effective restart: 0 `opencode-go/hy4-flash` default-variant requests
(floor: 10) and 0 orchestrator requests on the affected model. No rollback
signal. Re-run `.harness/evidence/T390/sample.py` once at least 10
default-variant `opencode-go/hy4-flash` requests have accrued (rate-normalized
thresholds and default-variant floor from T1143 / #1190, PR #1196).

## Rollback procedure

**Model-level setting (live config, owner-coordinated):**

1. Back up the current `~/.config/opencode/opencode.json` (e.g.
   `opencode.json.bak-YYYYMMDD-hy4-reasoning-rollback`).
2. Remove `settings.reasoningEffort` from `providers.opencode-go.models.hy4-flash`
   (or restore the pre-change value from
   `opencode.json.bak-20261231-hy4-reasoning-none`); no other key should change.
3. Validate the JSON, read back the file, and confirm the only diff is that key.
4. Restart the OpenCode server (owner-coordinated) so the setting unloads;
   re-run the T390 sampler if a measurement is needed.

**Policy-level rollback (worker dispatch chains):** revert the registry
defaults in `docs/registries/worker-models/model-category-buckets.json`
(`thinking_policy`, per-entry `default_variant`) and/or
`docs/registries/role-model-pool.json`, or revert T915/#832 (`eb3424a`); the
selector and its tests follow the registry.

**Rollback triggers (T390 thresholds; requires >=10 POST default-variant
`opencode-go/hy4-flash` requests):**

- Compaction frequency: trip when POST compactions per 100 orchestrator
  requests exceed `PRE * 1.5 + 1.0` (PRE 1.03 -> 2.55) and POST compactions >= 3.
- Brief quality: trip when POST briefs over the 1,500-char guideline exceed
  `min(95, PRE + max(15, PRE * 0.25))`% (PRE 70.3% -> 87.9%) with >= 5 POST
  briefs.

## Scope and limits

- No repo-tracked config or live host config is modified by this document;
  the live setting lives in `~/.config/opencode/opencode.json` only.
- `.harness/DECISIONS.md` is production-only (gitignored); D-256 is recorded in
  `docs/DECISIONS.md` here and mirrored to the canonical log by the orchestrator.
- The T390 post-change verdict stays `INCONCLUSIVE_NO_POST_CHANGE_SAMPLE` until
  the affected-model sample floor is met; no rollback is recommended on current
  evidence.
