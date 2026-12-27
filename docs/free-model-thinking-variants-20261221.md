# Free model thinking variants — 2026-12-21

Evidence-only record of a live-config change. No request logs, customer data, tokens or credentials are
reproduced here.

## Verified fact

`C:\Users\<user>\.config\opencode\opencode.json` (live global config, outside this repository) was changed
so that every free-model agent that supports a low reasoning variant uses it:

| Agent | Model before | Model after |
|---|---|---|
| verifier | `opencode-go/subq-savant-1.4-free` | `opencode-go/subq-savant-1.4-free#low` |
| build | `opencode-go/beam-contributor#low` | unchanged |
| implementer | `opencode-go/beam-contributor#low` | unchanged |
| general | `opencode-go/subq-savant-1.4-free#low` | unchanged |
| explore | `opencode-go/iceman-contributor-free` | unchanged (no variant available) |
| documenter | `opencode-go/iceman-contributor-free` | unchanged (no variant available) |

Orchestrator (`opencode-go/hy4-flash`) and plan/time-routed (`opencode-go/deepseek-v4.1-flash`) are not
free models and were not changed.

## Why

A 2026-12-21 request-log audit found free models generating substantial reasoning-token volume
(e.g. 222,424 reasoning tokens from `subq-savant-1.4-free` across 373 calls). Reasoning is free in
dollars but consumes output capacity and latency. Lowering it on free worker agents is a safe,
no-cost reduction lever. The verifier was kept at `low` rather than `none` to preserve reliability.

## Registered variants (verified with the models tool, not guessed)

- `opencode-go/beam-contributor` — `low`, `medium`, `high`, `xhigh`, `max`
- `opencode-go/subq-savant-1.4-free` — `low`, `high`, `max`
- `opencode-go/iceman-contributor-free` — no variants registered

No `none` variant exists for any of the three, so it was not used. Owner decision 2026-12-21: leave
`explore`/`documenter` on `iceman-contributor-free` at default reasoning rather than change their
model identity.

## Backup

`C:\Users\<user>\.config\opencode\opencode.json.bak-20261221-thinking`

## Verification performed

- JSON validity of the live config confirmed after edit.
- Model/variant registry queried independently and matched the change.
- Config read-back confirmed the exact agent pins in the table above.
- No git commit/merge/PR, harness board, GitHub issue, Basalt server or model-pack changes were made
  as part of the config edit.

## Note on scope

This file is a repo-side record only. The actual setting lives in the live global config, which is
not tracked by this repository; a fresh install will not inherit it from `config/opencode.json.template`.
No sensitive request data from the audit is included in this commit.
