# Stages 4/5 Live-Workload Verification — Readiness & Execution Record

**Date:** 2026-12-14 · **Closes:** HARNESS_AUDIT_REPORT.md §H.1 (stages 4/5 previously
simulated-only) · **Board task:** W005

## 1. What stages 4/5 require (established from the engine + README)

Per `orchestration/harness/README.md`, verification stages are:

| Stage | Meaning | Live requirement |
|---|---|---|
| 4 | Build verification | a **real build** of the target project, output captured |
| 5 | Runtime verification | **launch + exercise** the built artefact, logs captured |

The engine itself is stage-agnostic (`verify -Stage 4|5 -Result pass|fail -Note .. -Evidence ..`);
the gap was never engine mechanics but the **absence of a build-capable target**. This
document + sandbox close that gap.

## 2. Toolchain survey (2026-12-14, this machine)

- `dotnet`: runtime present, **no SDK** → C# build infeasible without installs.
- `node/npm/gcc/cl`: absent.
- `python` 3.12.10 + `pytest` 9.2.0: present → chosen target.
  - Stage 4 (build) = `python -m compileall src` (real byte-compilation, exit code + output captured).
  - Stage 5 (runtime) = executing the CLI (`python -m textstats src\sample.txt`) and checking real output.
  - Stage 3 (tests) = `python -m pytest tests -q`.

## 3. Isolated test project

`D:\harness-live-verify-sandbox\` (standalone; its own `.harness` board; nothing in this
repo or any production project is touched by the workload):

```
harness-live-verify-sandbox\
├── .harness\            board state (tasks.json, journal.jsonl, evidence\)
├── src\
│   ├── sample.txt       fixed input for the runtime exercise
│   └── textstats\       implemented by the delegated worker
│       ├── __init__.py
│       ├── stats.py     count_words / count_chars / count_lines / top_words
│       └── __main__.py  CLI: words=/chars=/lines= + top: ...
└── tests\
    └── test_stats.py    pytest suite (>= 8 asserts, edge cases)
```

## 4. Task + acceptance criteria (board T-LV001, declares stages 1,3,4,5,6)

- `src\textstats\stats.py`: `count_words`, `count_chars`, `count_lines`,
  `top_words(text, n)` — case-insensitive, punctuation-stripped, count-desc then
  word-asc ordering.
- CLI `python -m textstats <file>` prints exactly
  `words=<n> chars=<n> lines=<n>` then `top: <word> <count>, ...` (default top 5).
- pytest suite passes (≥ 8 asserts incl. empty text, punctuation, tie-break, CLI format).
- `python -m compileall src` exits 0 (stage 4 evidence).
- CLI run on `src\sample.txt` matches expected counts (stage 5 evidence).
- Stage 2 declared skipped: no linter installed in the sandbox; syntax coverage is
  subsumed by the stage-4 byte-compilation.

## 5. Independent verification + evidence requirements

- The implementing worker **never** runs `verify`/`complete` (role separation, as in all
  harness tasks).
- The orchestrator/verifier independently re-runs tests, build and runtime **after**
  `impl-done`, captures raw outputs into `.harness\evidence\T-LV001\`
  (`stage3-tests.txt`, `stage4-build.txt`, `stage5-runtime.txt`) and records each stage
  with `-Evidence` pointing at those files.
- `complete` is only legal once every declared stage is resolved (engine-enforced).

## 6. Completion criterion (honesty rule)

Stages 4/5 may be reported **verified** only if the entire workflow succeeds on this
machine: delegated worker → `impl-done` → independent re-run of tests/build/runtime with
captured evidence → all declared stages recorded → `complete`. A worker-side failure,
a red test, a non-zero build, or a runtime mismatch means the workflow is re-run or the
finding is documented as a defect — never papered over.

## 7. Execution record (2026-12-14) — **SUCCEEDED**

| Step | Result |
|---|---|
| Worker dispatch (implementer subagent, isolated worktree) | claimed → start → implemented → `impl-done`; **no self-verification** (role separation held) |
| Stage 3 — independent pytest re-run | **11 passed, exit 0** → `.harness\evidence\T-LV001\stage3-tests.txt` |
| Stage 4 — independent build (`compileall`, cache cleaned first) | **3 modules compiled, exit 0** → `stage4-build.txt` |
| Stage 5 — independent runtime (CLI on `sample.txt`) | **exit 0**, `words=12 chars=59 lines=3` + top line; counts re-derived independently (words 12 ✓, chars 59 ✓, lines 3 via splitlines — sample has trailing blank line) → `stage5-runtime.txt` |
| Stage 1 / 6 — implementation present + independent review | pass |
| `complete` | engine accepted only after all declared stages resolved; T-LV001 **Completed** |

**Conclusion:** the harness completes its intended lifecycle against a real
build-capable project with genuine build (stage 4) and runtime (stage 5) verification.
HARNESS_AUDIT_REPORT.md §H.1 (stages 4/5 simulated-only) is **closed**. The sandbox
(`D:\harness-live-verify-sandbox`) is retained as a live-regression asset alongside
`D:\harness-e2e-sandbox` and `D:\harness-audit-sandbox`.
