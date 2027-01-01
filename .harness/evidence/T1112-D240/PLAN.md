# T1112 (#1088) — D-240: wire deployed-tools drift checker into `tools/check.ps1`

Deterministic, zero-inference implementation plan + ready-to-apply patch.
Nothing in `tools/` was modified in this branch: the target file is edit-denied.

## 1. Status / why this is a plan and not an edit

- `opencode.json` line 19 denies edits to `tools/check.ps1`:
  `{ "action": "edit", "resource": "tools/check.ps1", "effect": "deny" }`.
- That exact tuple is locked by the owner-protected acceptance test
  `tests/permissions/deny-rules-tests.ps1` line 78 (owner decision T101,
  tracked in #1055); that test file is itself edit-denied (line 20).
- `tools/check-tests.ps1` is **not** edit-denied, but the wiring and its
  regression tests must land together, so both are in one unified diff.
- Deliverable patch: `.harness/evidence/T1112-D240/check-drift-wiring.patch`
  (2 files, +111/-1 lines; applies cleanly to origin/main @ 9086dfc1).

## 2. Exact owner approval needed

Owner (G7 human review) must lift/authorize the edit to `tools/check.ps1`:

> Owner approves editing `tools/check.ps1` (G7 path) to add the T1112 / D-240
> deployed-tools drift preflight, and — if the deny rule itself is to be
> removed — approves removing/amending the `tools/check.ps1` edit-deny rule
> in `opencode.json` plus its exact-tuple assertion in
> `tests/permissions/deny-rules-tests.ps1` (T101, #1055).

Two routes:

- **A (narrow, no deny-rule change):** owner performs/authorizes the
  owner-reviewed edit to `tools/check.ps1` only (G7 human review); the deny
  rule stays in place, `opencode.json` and deny-rules-tests are untouched.
- **B (permanent lift):** owner approves removing/amending
  `opencode.json` line 19 **and** updating `tests/permissions/deny-rules-tests.ps1`
  line 78 in the same owner-reviewed change (both are edit-denied; otherwise
  deny-rules-tests fails closed). This patch does not contain those edits.

`tools/check-tests.ps1` needs no deny approval.

## 3. Behaviour wired (deterministic, read-only, zero inference)

Preflight runs after the existing defender-forbidden-op-guard preflight and
before any suite runs (in both full and `-ChangedFiles`/`-Suites` modes,
matching the existing guard placement).

| Condition | Behaviour |
|---|---|
| No deployed dir configured (`-DeployedToolsDir` empty, `DEPLOYED_TOOLS_DIR` and `OPENCODE_DEPLOYED_TOOLS_DIR` unset) | explicit skip line in non-quiet mode (`check: preflight deployed-tools-drift skipped (DEPLOYED_TOOLS_DIR unset)`); suites run normally; exit code unaffected |
| Deployed dir configured, checker clean (exit 0) | non-quiet prints `check: preflight deployed-tools-drift` + `OK  SUMMARY verdict=PASS ...`; suites run |
| Deployed dir configured, drift (exit 1: `missing-in-deployed` / `hash-drift`) | `check: FAIL preflight deployed-tools-drift (exit 1)`, last 20 checker lines echoed, check exits 1 before suites |
| Deployed dir configured, usage/IO error (exit 2: missing/invalid dir, missing AGENTS.md) | same fail-closed exit 1 |
| `-DeployedToolsDir`/env configured but `tools/deployed-tools-drift-check.ps1` missing | `check: FAIL preflight deployed-tools-drift checker missing: ...`, exit 1 |
| Checker invocation | `& $hostExe -NoProfile -ExecutionPolicy Bypass -File <tools/deployed-tools-drift-check.ps1> -RepoRoot $Root -DeployedToolsDir <dir> -VerifyHashes 2>&1` (same host edition as suites; hash comparison on because D-240 calls out hash-drift verification) |

No host path is assumed: the drift checker still exits 2 when unconfigured, and
check.ps1 only reaches it when a deployed dir is explicitly supplied.

## 4. Exact changes (anchors are origin/main 9086dfc1 line numbers)

### `tools/check.ps1`

1. **Header, before line 18 (`# Usage: ...`)** — insert the Preflight paragraph
   and add `[-DeployedToolsDir <dir>]` to the Usage line.
2. **Param block, after line 27 (`[string[]]$Suites = @(),`)** — insert
   `[string]$DeployedToolsDir = '',`.
3. **After line 225 (closing `}` of the defender guard preflight) and before
   line 227 (`$passed = 0`)** — insert the 37-line drift preflight block:
   resolve `$driftDir` (param -> `DEPLOYED_TOOLS_DIR` -> `OPENCODE_DEPLOYED_TOOLS_DIR`);
   skip explicitly when empty; else verify `$PSScriptRoot\deployed-tools-drift-check.ps1`
   exists (fail closed), run it with `-RepoRoot $Root -DeployedToolsDir $driftDir -VerifyHashes`,
   fail closed on any non-zero exit, print the checker `SUMMARY` line on success
   when not `-Quiet`.

### `tools/check-tests.ps1`

1. **After line 26 (host selection block)** — save `DEPLOYED_TOOLS_DIR` /
   `OPENCODE_DEPLOYED_TOOLS_DIR` and clear them for hermetic runs (restored in
   `finally`).
2. **Before the `} finally {` at line 123** — new fixture block `13. T1112`
   (`T1112-a`..`T1112-f`): fixture repo `config/AGENTS.md` -> `tools/alpha.ps1`;
   a) unset env -> skip line + exit 0; b) clean `-DeployedToolsDir` -> preflight
   runs, `verdict=PASS`, exit 0; c) referenced tool removed from deployed dir ->
   exit != 0 + `missing-in-deployed`; d) deployed bytes differ ->
   `hash-drift` fail closed; e) `DEPLOYED_TOOLS_DIR` env -> missing dir fails
   closed; f) env -> clean dir passes. Guarded by
   `Test-Path $PSScriptRoot\deployed-tools-drift-check.ps1`.
3. **In the `finally` block** — restore both env vars before removing `$tmp`.

Exact patch text: see `check-drift-wiring.patch`.

## 5. Apply / rollback

```powershell
# from repo root, after the owner approval in section 2
git apply --check .harness/evidence/T1112-D240/check-drift-wiring.patch
git apply .harness/evidence/T1112-D240/check-drift-wiring.patch
# rollback
git apply -R .harness/evidence/T1112-D240/check-drift-wiring.patch
```

Note: this repo runs with `core.autocrlf=true` and no `.gitattributes`, so a
fresh checkout may convert the patch file (and target scripts) to CRLF. If
`git apply` reports whitespace/context mismatch, use
`git apply --ignore-whitespace --check <patch>` / `git apply --ignore-whitespace <patch>`
(or apply from a checkout where both files and patch share line endings).

## 6. Verification commands (post-apply)

```powershell
# 1. patch applicability (pre-apply, read-only)
git apply --check .harness/evidence/T1112-D240/check-drift-wiring.patch

# 2. wiring tests, both editions: expect "check-tests: 19 passed, 0 failed"
pwsh -NoProfile -ExecutionPolicy Bypass -File tools/check-tests.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File tools/check-tests.ps1

# 3. existing preflight wiring guard: expect "Results: 44 passed, 0 failed"
pwsh -NoProfile -ExecutionPolicy Bypass -File tools/defender-forbidden-op-guard-tests.ps1

# 4. targeted repo check on the changed files
pwsh -NoProfile -ExecutionPolicy Bypass -File tools/check.ps1 -ChangedFiles tools/check.ps1,tools/check-tests.ps1 -Quiet

# 5. drift checker's own suite (unchanged, sanity)
pwsh -NoProfile -ExecutionPolicy Bypass -File tools/deployed-tools-drift-check-tests.ps1

# 6. deployed-host smoke (only where a deployed tools dir exists; expect
#    "check: preflight deployed-tools-drift" and "OK  SUMMARY verdict=PASS ...")
$env:DEPLOYED_TOOLS_DIR = '<path to deployed tools dir>'
pwsh -NoProfile -ExecutionPolicy Bypass -File tools/check.ps1 -Root . -Suites check-tests.ps1
```

Expected on a bare checkout/CI runner with no env var set: step 4 logs
`check: preflight deployed-tools-drift skipped (DEPLOYED_TOOLS_DIR unset)`
(non-quiet only) and behaves exactly as before.

## 7. Exercised during this task (scratch copy, patch not applied to `tools/`)

A scratch copy of the patched scripts under `.harness/evidence/T1112-D240/scratch/`
(removed before commit; real `tools/check.ps1` and `tools/check-tests.ps1`
untouched, verified via `git status`):

| Check | Result |
|---|---|
| `git apply --check .harness/evidence/T1112-D240/check-drift-wiring.patch` on real files | exit 0 |
| patched `check-tests.ps1` on PowerShell 7 | 19 passed, 0 failed (T1112-a..f PASS) |
| patched `check-tests.ps1` on Windows PowerShell 5.1 | 19 passed, 0 failed (T1112-a..f PASS) |
| patched `check-tests.ps1` with bogus host env vars set | 19 passed, 0 failed; host env restored |
| `defender-forbidden-op-guard-tests.ps1` against patched `check.ps1` | 44 passed, 0 failed (W1/W2 PASS) |

`tools/check.ps1` could not be run from the real tree (edit-denied, and it
would execute the full suite); behaviour was exercised through the scratch
copy and the hermetic fixtures.

## 8. Out of scope / follow-ups (not in this patch)

- `doctor.ps1` integration: D-240 states it needs G7 owner review.
- CI: `tools/check.ps1` is already invoked by CI jobs; on bare runners no
  deployed dir is configured, so the drift preflight records an explicit skip.
  A hosted-runner deployed-dir input would be a separate issue if wanted.
- After owner approval and merge, record the approval reference here and
  re-run section 6.
