# T1187 evidence: deterministic `-FailFast` for `tools/check.ps1`

## Host deny (why this is a patch, not an in-tree edit)

`edit` on `tools/check.ps1` is rejected by the host permission gate
(`Permission denied: edit`) in this worktree; the live opencode config carries
no explicit rule for that path, so the deny is host-side. Per the task brief the
deny is NOT bypassed: the change is delivered as a validated unified patch and
the hermetic tests exercise a throwaway copy with that patch applied.

Files:

- `check-failfast.patch` - the change to `tools/check.ps1` (adds `-FailFast`
  switch; default OFF; stops after first failing suite; prints
  `check: FAILFAST - stopping after first failing suite; N suite(s) not run`
  and leaves the existing summary/exit-code format intact).
- `ci-targeted-failfast.patch` - one-line change to
  `.github/workflows/ci.yml` `targeted_tool_tests` step adding `-FailFast`.
  Apply ONLY after `check-failfast.patch` lands (older `check.ps1` rejects the
  unknown switch and CI would fail).
- `benchmark.ps1` / `benchmark-results.txt` - deterministic synthetic benchmark.
- `check-tests-run.log` - `tools/check-tests.ps1` output (26 passed, 0 failed).

## Apply order (owner / maintainer)

1. `git apply .harness/evidence/T1187/check-failfast.patch`
2. `git apply .harness/evidence/T1187/ci-targeted-failfast.patch`

After step 1, `tools/check-tests.ps1` automatically detects `$FailFast` in the
live `tools/check.ps1` and tests it directly (no fallback copy).

## Validation

- `git apply --check .harness/evidence/T1187/check-failfast.patch` -> exit 0.
- `git apply --check .harness/evidence/T1187/ci-targeted-failfast.patch` -> exit 0.
- Patch regenerated on rebase onto post-T1112 main (drift preflight shifted
  `check.ps1` line offsets); re-validated: `git apply --check` exit 0 and
  in-memory apply byte-identical to `git apply` output.
- Patch applied in-memory reproduces the intended `check.ps1` byte-for-byte
  (UTF-8 BOM preserved: EF BB BF).
- `tools/check-tests.ps1` (UTF-8 BOM preserved) -> 26 passed, 0 failed:
  - T1187-a default (no `-FailFast`) still runs suites after a failure.
  - T1187-b/c/d `-FailFast` exits non-zero, skips remaining suites, reports
    remainder as not run and names the failed suite.
  - T1187-e `-FailFast` on green subset exits 0 with no FAILFAST notice.
  - T1187-f `-List` unchanged with `-FailFast`.
  - T1187-g script under test has `-FailFast` and UTF-8 BOM.

## Benchmark (synthetic: 1 failing suite + 10 slow suites @0.7s)

```
default    exit=1 elapsed_ms=49466 summary=check: 10 passed, 1 failed, 0 skipped (11 suites)
-FailFast  exit=1 elapsed_ms=9814 summary=check: 0 passed, 1 failed, 0 skipped (11 suites)
elapsed_ms_saved=39652
```

Both modes exit 1; `-FailFast` skips all 10 remaining suites. Most of the
remaining 9.8s is per-suite host startup in this environment; the saved delta
scales with the number and cost of remaining suites (87-suite CI run).
