# CI job timeout policy

Contract for `timeout-minutes` values in `.github/workflows/ci.yml`.
Introduced as the G7 follow-up to #943 (CI hardening).

## Why

Under a parallel swarm, `windows-latest` runners queue and slow down. At
`timeout-minutes: 10` the heavy suites (`Self-tests (PowerShell 7)`) were
cancelled at ~10m6s because of runner queue latency, not code failure, so green
PRs showed `selftest=fail`. Heavy test jobs therefore get headroom; fast gate
jobs stay tight so a hung gate still fails quickly.

## Values

| Job | Check name | `timeout-minutes` |
| --- | --- | --- |
| `selftest_ps7` | Self-tests (PowerShell 7) | 45 (min) |
| `dispatch_ps7` | Dispatch suites (PowerShell 7) | 45 (min) |
| `targeted_tool_tests` | Targeted tool suites | 45 (min) |
| `changes` | Detect changed paths | 10 (exact) |
| `preflight` | Fast preflight (manifest drift + syntax) | 10 (exact) |
| `factory_modules_verify` | Factory modules verify | 10 (exact) |
| `selftest` | selftest (aggregator) | 10 (exact) |

Rules:

- Heavy test jobs must be `>= 45`.
- Fast gate jobs and the `selftest` aggregator must stay at `10`.
- Every job in `ci.yml` must be classified in one of the two groups above; a
  new job is a contract change, not an implicit default.

## Enforcement

- `tools/ci-timeout-tests.ps1` — hermetic contract test: line-scans `ci.yml`
  (no YAML module dependency), asserts the values above, and includes fixtures
  proving a regressed or missing timeout is caught. Discovered automatically by
  `tools/check.ps1` (`*-tests.ps1` glob) and run in the `targeted_tool_tests`
  CI job.
- The gate is deterministic and 0-token (fixture + string scan).
- `targeted_tool_tests` runs `tools/check.ps1` with `-FailFast -SuiteTimeoutSec 600`
  so the first failing or hung suite aborts the run instead of grinding through
  the remaining suites until the job timeout.

## Preflight step classification (D-255)

Every step of the `preflight` job must be classified in
`tools/zero-token-preflight-guard.ps1` (`$script:ZeroTokenKnownSteps`): a new
or renamed preflight step is an `unknown-step` violation (fail closed) until it
is added there with the deterministic script(s) its `run:` block invokes. The
same PR that adds/renames a preflight step must add its classification entry —
`tools/zero-token-preflight-guard.ps1` runs in `preflight` and its
self-tests (`tools/zero-token-preflight-guard-tests.ps1`) enforce the contract.

## Changing this policy

Edit `ci.yml` and the policy test together, update the table above, and record
the rationale in the PR description. Do not raise timeouts to mask a genuinely
slow or hung suite: a job that times out at 45 must be diagnosed, not bumped.
