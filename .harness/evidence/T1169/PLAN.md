# T1169 — application and verification plan

`tools/check.ps1` is edit-denied in `opencode.json`; this patch cannot be
applied by an implementer agent. The owner (or a session with an approved
edit path) applies it, then an independent verifier certifies it.

## Apply

```powershell
cd <repo>
git apply --check .harness/evidence/T1169/check.ps1.patch   # expect exit 0
git apply .harness/evidence/T1169/check.ps1.patch
git diff --stat   # expect tools/check.ps1 | ~120 +/-
```

No other source file changes are required; CI/workflow callers keep working
unchanged (`-Parallel` is optional, default bounded to 4).

## Re-verify after apply

1. `pwsh -NoProfile -File tools/check-tests.ps1` → 13 passed, 0 failed.
2. `powershell.exe -NoProfile -File tools/check-tests.ps1` → 13 passed, 0 failed (PS 5.1).
3. `pwsh -NoProfile -File tools/check.ps1 -List` → same suite list/count as before (87).
4. `git diff --exit-code` check: nothing else touched.
5. Full-suite timing: `pwsh -NoProfile -File tools/check.ps1 -Parallel 12` on a
   quiet runner; record wall-clock vs the ~110 min serial baseline (target
   <10 min).
6. Optional: run the patched default on a clean tree and confirm exit 0; run
   with one deliberately broken suite and confirm exit 1 + deterministic
   `FAILED suites:` ordering.

## Rollout

- Default (`-Parallel` omitted) = `min(4, logical CPUs)`; safe for local dev
  and small runners.
- CI: pass `-Parallel 12` (or 16 on larger runners) once timing evidence is
  recorded. No workflow edit is included in this task (out of scope).
- If any suite is found to be non-isolated under concurrency (shared temp
  path, global env), quarantine/repair it or run it via `-Suites` with
  `-Parallel 1`; fail-closed behaviour is unchanged.
