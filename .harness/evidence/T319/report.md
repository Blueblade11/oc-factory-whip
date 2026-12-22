# T319 / #375 - shadow integration queue: implementation evidence

- **Task:** T319 (board), **Issue:** #375 (Blueblade11/oc-factory-whip)
- **Branch:** `worktree-implementer-ot19dl`
- **Scope:** minimal Option Q3 only (`.harness/evidence/T306/SWARM-ARCHITECTURE-DESIGN.md`
  §3.3 Option Q3, §5.2 step 3), follow-through on T305/#349 and T306/#351.

## Deliverables

| File | What |
| --- | --- |
| `modules/factory-tools/tools/shadow-merge-queue.ps1` | Shadow integration queue helper (new). |
| `modules/factory-tools/tools/shadow-merge-queue-tests.ps1` | Hermetic test suite on throwaway TEMP git repos (new). |
| `modules/factory-tools/manifest.json` | Two new entries with canonical LF-normalised SHA-256. |
| `docs/workflow/shadow-merge-queue.md` | Workflow docs: behaviour, usage, report schema, orchestrator procedure, limits. |
| `.harness/evidence/T319/report.md`, `sample-report.json` | This evidence. |

No G7 paths, no merge-authority changes, no branch-protection changes, no model
identifiers, no new dependency. No `tools/` compatibility shim is added: since
T311 new factory tools live only in the module tree.

## Behaviour

`Invoke-ShadowMergeQueue` resolves the base and branch refs, adds a detached
temporary worktree at the base commit, pre-merges the K branches in input order
with `--no-ff`, ejects a conflicting branch while continuing with the rest,
records conflict paths, optionally runs `-CheckCommand` in the integrated tree,
and returns a deterministic report (merge order, conflicts, check result,
validation, recommendation). The temp worktree is removed in a `finally`.
It never pushes, never touches a real PR, branch protection or the source
working tree/refs, and never fetches.

Determinism: shadow merge commits use a fixed identity and fixed
author/committer dates, and hooks/rerere are disabled for the shadow merges, so
the same repo state and branch order produce identical report bytes (asserted in
the tests).

## Checks run

| Command | Result |
| --- | --- |
| `pwsh -NoProfile -File modules/factory-tools/tools/shadow-merge-queue-tests.ps1` | 141 passed, 0 failed |
| `powershell -NoProfile -ExecutionPolicy Bypass -File modules/factory-tools/tools/shadow-merge-queue-tests.ps1` | 141 passed, 0 failed |
| `pwsh -NoProfile -File tools/factory-modules.ps1 verify` | PASS: 7 module(s) verified |
| `pwsh -NoProfile -File tools/module-layout-tests.ps1` | 80 passed, 0 failed |
| `pwsh -NoProfile -File tools/boundary-check.ps1` | PASS: 19 file(s) scanned; no inference identity found |

The test suite covers: dot-source side-effect freedom; clean pair pre-merge and
merge recommendation; deterministic JSON (two runs byte-identical, function and
CLI); text report; conflict pair (conflict before any real merge, conflict
attributed to the second branch, both orders, source repo refs/worktrees/status
unchanged, CLI exit 1); check pass/fail/output capture/run in the integrated
tree/not run when nothing pre-merged; eject-and-continue; already-merged entry;
usage errors (no branches, unknown branch, unknown base, non-repo path, CLI exit
2); `-ReportPath`; `-KeepShadow`.

## Sample report

`sample-report.json` in this directory was produced from a throwaway demo repo
(base `main`; `b1` adds a file, `c1` and `c2` both edit `shared.txt`, `b3` adds a
disjoint file) with:

```powershell
pwsh -NoProfile -File modules/factory-tools/tools/shadow-merge-queue.ps1 `
    -RepoPath <demo-repo> -BaseRef main -Branches b1,c1,c2,b3 `
    -CheckCommand 'exit 1' -Json -ReportPath .harness/evidence/T319/sample-report.json
```

Result: exit 1, `recommendation: do-not-merge`,
`reason: 1 branch(es) did not pre-merge cleanly: c2; check command failed (exit 1)`,
`merge_order: b1, c1, b3`, conflict `c2 -> shared.txt`.

## Deviations / notes

- `.harness/` is gitignored; the evidence files are force-added to the branch
  (precedent T301/T305/T306) so they travel with the handoff to the verifier.
- This implementer does not verify its own work: no verifier stage was
  self-certified here. Independent stages 1, 2, 3, 6 are for the verifier.
- No push, no PR, no board write was made from this worktree.
