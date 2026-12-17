# Orchestration

> **ACTIVE (2026-12-13):** the project execution harness lives in `harness\`
> (engine `harness.ps1` + self-tests + templates; agent definitions in
> `..\agents\{orchestrator,implementer,verifier,documenter}.md`; protocol in
> `harness\README.md`). The optional bounded workers were removed 2026-12-16
> (owner directive, issue #105). Everything below records the RETIRED
> multi-model stack and its immutable state.

## RETIRED multi-model stack (2026-12-12)

The sequential multi-model delegation architecture (Qwen4 orchestrator +
Ollama specialists, one model resident at a time) was validated end-to-end on
2026-12-12 and then **retired**: Ollama was removed from the machine and
Basalt-Ada now hosts every model as a profile on a single server — model
switching is native router behaviour
(`%USERPROFILE%\Basalt-Ada\docs\configuration\models.md`), so no swap-
orchestration layer is needed or wanted.

> **Subsequent development (D-012, 2026-12-14/15 — supersedes nothing above;
> the retired stack stays retired and immutable):** a distinct later architecture
> existed — optional Qwen3.5 bounded workers served by llama.cpp via llama-swap
> with exclusive model residency; multi-model dispatch was **disabled by
> default** and delegation was owner-controlled. The worker agent definitions
> were removed 2026-12-16 (owner directive, issue #105). Links:
> `docs/workflow/bounded-delegation.md`, `docs/DECISIONS.md` D-012.

## Where things are

| Path | Status |
|---|---|
| `retired\` | the retired scripts, templates and registry — plus `retired\agents\` (the two specialist agent definitions, moved out of `..\agents\` on 2026-12-12 because OpenCode scans that tree recursively and was still registering them as `retired/specialist-*` subagents pointing at the removed Ollama provider; they de-register on the next agent-config reload) |
| `state\` | immutable task records from the validation campaign (dele-0001..0009, isolation-test-b/c, `_recovery.jsonl`, `_global.lock`) — never modified |
| `..\backups\migration-20261212\` | pre-migration config backups, incl. the Ollama model manifests/metadata and the Continue configuration |

## Validation campaign record (summary)

Nine delegations plus isolation tests across `orchestration-test-sandbox`,
`isolation-test-b` and `isolation-test-c`; ten functional tests (T1–T10) and six
failure-path tests (F1–F6), all with executed evidence in `state\`. Seven script
defects were found, fixed and verified (verdict coercion, watchdog stand-down,
child exit-code capture, zombie records on lock refusal, the PS 7 lock-age bug,
the guarantee-pass false alarm, and the ~180 s already-restored wait). The coder
route was repaired after `qwen2.5-coder:1.5b` proved deterministically unfit for
agent loops (Ollama 0.40.22 has no tool-call parser for legacy-template models);
specialists ran on `qwen3.5:9b` until the Ollama removal.

Full details were in `D:\delegation-architecture-summary.md`, deleted during the
post-migration cleanup of 2026-12-12; the campaign evidence itself remains in
`state\` and `retired\`. The migration that retired this stack is documented in
`docs\reports\migration-completion-report-20261212.md`.