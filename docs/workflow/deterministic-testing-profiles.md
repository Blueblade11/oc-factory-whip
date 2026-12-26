# Deterministic-testing profiles (qwen4-local / Basalt-Ada)

This document defines the host-owned effort/sampling profile taxonomy for
deterministic-testing workflows on the `basalt/qwen4-local` path (Basalt-Ada,
OpenAI-compatible local provider). It accompanies the partial config snippet
`config/local/basalt-effort-variants.json` (T450 / #560, design T438 / #538).

## Scope and invariants

- **Host-owned, opt-in.** This is a local config reference, not a harness default.
  The shipped `config/opencode.json.template` (G7) is **never** edited by this work.
- **No live config change in this task.** Applying the snippet is a separate,
  owner-coordinated host action (see "Apply / rollback" below).
- **No model IDs in `agents/**` or `modules/factory-core/**`.** The T067/Q-2
  boundary invariant holds: model/variant selection is a dispatch-time / host-config
  concern, not an agent-definition or engine-template pin.
- **Basalt-Ada path only.** The variants map to Basalt-Ada request fields
  (`reasoning_effort`, `temperature`, `seed`). Managed `opencode-go/*` models use
  their own catalog variants and do not share this seed/grammar contract; where a
  managed model lacks a matching variant, the profile degrades to effort-only or to
  a brief-level hint (never a silent wrong-field send).

## Profile taxonomy

| Profile | Intent | Effort | Temperature | Seed | When to use |
|---|---|---:|---:|---:|---|
| `default` | Normal dispatch behaviour (`low` per T915/#832 owner directive 2026-12-26; raise only when the owner explicitly directs). | `low` (snippet sets `agents.orchestrator.variant: "low"`; dispatched workers use the selector's `#low` suffix) | provider/model default | none | General work; no determinism requirement. |
| `deterministic` | Bitwise-stable, low-variance runs for deterministic testing. | `none` | `0` | fixed (`3407`, documented) | Reproducible benchmark/calibration runs, regression checks, schema/parse-sensitive machine-consumed calls. |
| `deep` | Maximum reasoning for hard engineering work (opt-in / owner-directed only). | `xhigh` (highest available) | provider/model default | none | Hard debugging/design where quality dominates token/latency cost. |

Notes:
- `none/low/high/xhigh` name the reasoning-effort tiers exposed by Basalt-Ada for
  Qwen4 (`/v1/models` reports `supported_efforts = [xhigh, high, low, none]`,
  `default_effort = high`). The OpenCode generic `medium` tier is **not** used here
  because Basalt-Ada maps `medium` to `high` (not a distinct tier).
- **Reasoning-effort policy (T915 / #832, owner directive 2026-12-26):** all models
  default to `low` or `none` where the provider exposes the variant; `high`/`xhigh`
  (the `deep` profile) only when the owner explicitly directs. Basalt-Ada's server
  default is still `high`, so the snippet sets `agents.orchestrator.variant: "low"`
  and the worker selector emits `basalt/qwen4-local#low` — never rely on the server
  default.
- The `deterministic` variant is the only variant that sets sampling fields; it is
  intentionally opt-in and never a global default.

## `spec > 0` seeded-sampling caveat (important)

The resident `qwen4-local` configuration runs with speculative decoding enabled
(`spec > 0`, e.g. `spec: 8` in the live model entry). This has a concrete
reproducibility consequence:

- **`temperature 0` (greedy) is bitwise reproducible** with drafting on or off.
  This is the `deterministic` profile's guarantee.
- **A seeded, non-greedy sample (`temperature > 0` with a `seed`) is best-effort,
  not bitwise-identical**, while `spec > 0`. Exact verification keeps the
  distribution but not the bitwise token sequence under speculative decoding.
- Therefore `seed` is recorded for traceability/replay attempts, but **only
  `temperature 0` is claimed as bitwise-stable** in this configuration.
- **Revisit condition (defer, owner decision required):** if a test requires exact
  seeded (non-greedy) reproduction, evaluate a `spec 0` window with the owner
  present for a server restart. Do not disable speculative decoding ad hoc.

## Variant snippet (reference)

`config/local/basalt-effort-variants.json` is a **partial** OpenCode config containing
the `provider.basalt.models.qwen4-local.capabilities.reasoning` flag, the `variants`
block, and the default-selection pin `agents.orchestrator.variant: "low"` (T915/#832
owner directive 2026-12-26; no secrets, no model pins, no other models). Variant names:

- `none` -> `reasoningEffort: "none"`
- `low` -> `reasoningEffort: "low"`
- `high` -> `reasoningEffort: "high"`
- `xhigh` -> `reasoningEffort: "xhigh"`
- `deterministic` -> `reasoningEffort: "none"`, `temperature: 0`, `seed: 3407` (fixed)

The snippet uses the OpenCode config key `provider` (singular, per the
`https://opencode.ai/config.json` schema). Confirm the key/shape matches your
installed OpenCode version before applying (OpenCode v2.6+ variants; the
variant-to-request-field mapping for the OpenAI-compatible provider should be
validated at runtime per T438 risk #1).

## Host-owned apply / read-back / rollback (no live change in this task)

This task **does not** apply the snippet, does not edit the live
`~/.config/opencode/opencode.json`, and does not restart Basalt-Ada or any server.
A human/owner applies it on the host when ready:

1. **Backup** the live config (timestamped copy, kept outside the repo):
   - `Copy-Item "$env:USERPROFILE\.config\opencode\opencode.json" "$env:USERPROFILE\.config\opencode\opencode.json.bak-$(Get-Date -Format yyyyMMdd-HHmmss)"`
2. **Diff (one-key/one-block review):** compare the snippet against the live
   `provider.basalt.models.qwen4-local` block; confirm it adds only
   `capabilities.reasoning` and `variants` and introduces no secrets, no agent
   entries, and no model-ID pins in `agents/**` or `modules/factory-core/**`.
3. **Apply (manual merge):** merge the snippet's `provider.basalt.models.qwen4-local`
   object into the live config's matching path (preserving existing `baseURL`,
   `apiKey`/`{file:...}` reference, and other model entries). Do **not** copy secrets
   into the repo; do **not** edit `config/opencode.json.template` (G7).
4. **Read-back / validate:** re-open the live config and confirm it parses as JSON
   and the `qwen4-local` block contains only the intended keys; optionally confirm the
   catalog surfaces the variants (`opencode api get /api/model`, filtered to
   `qwen4-local`) and that a deterministic dispatch resolves as expected.
5. **Rollback:** restore the timestamped backup:
   - `Copy-Item "$env:USERPROFILE\.config\opencode\opencode.json.bak-<timestamp>" "$env:USERPROFILE\.config\opencode\opencode.json"`

If any step is ambiguous, stop and escalate to the owner (per AGENTS.md hard
invariants: no live config change without owner coordination; never terminate/restart
Basalt-Ada as part of this work).

## References

- Design: `.harness/evidence/T438/DESIGN.md` (T438 / #538), sections 4.1-4.5, 5 (E0).
- Issue: Blueblade11/oc-factory-whip#560 (E1 config slice) / #538 (parent design).
- Basalt-Ada reasoning/grammar/sampling: `serve/frontend.py`, `serve/models/qwen4.py`,
  `serve/api/grammar.py`, `serve/config.py` (read-only, outside this repo).
- Related harness rules: T067/Q-2 (no model IDs in `agents/**` / `modules/factory-core/**`),
  G7 (template/bootstrap config is human-review-only).