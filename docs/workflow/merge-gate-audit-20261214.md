# Merge-gate audit — 2026-12-14 (documentation & verification audit; read-only)

Scope: the merged policy track (PRs #34, #35, #36 — identity separation,
autonomous merge policy, CI fix, doc corrections, integration into `main`).
Method: live API readback + on-disk evidence inspection + git ancestry
verification. No settings, branches, credentials, or merges were changed.

## Corrected G1–G8 matrix

| Gate | Classification | Evidence |
|---|---|---|
| G1 Board | **NOT APPLICABLE — HUMAN AUTHORIZATION REQUIRED** | Directive-track work (owner instructions 2026-12-14; no board tasks existed for identity/policy/CI-fix/integration). Directive + activity-log entries cited instead of board records. Policy updated: G1 must never be PASS merely because no board task existed. |
| G2 Tests | **PASS** | Suite 139/139 exit 0 on PS 5.1 + pwsh 7 at `b278c33` (fresh local runs); CI run 49386610218 `selftest` green on #36; push-workflow SUCCESS on `main` at `2144db0` (owner-verified). |
| G3 Scope | **PASS** | #36 diff: 19 files, +857/−15, merge-base `b4fc432`; zero C003/C004 duplication (git ancestry verified); zero out-of-scope files in audit. |
| G4 Review | **FAIL** | Review side verified clean: `reviewDecision` empty on #34/#35/#36, zero reviews, zero review threads (GraphQL). **But** no independent verifier report exists on disk for the policy track: `261a20d` (policy), `da50993` (CI fix), `06ad5c5` (doc fix), `080a5d2` (identity) have no `.harness/evidence/` verifier artifacts — only run/suite evidence. Verifier reports that do exist (H001–H005, IMP-001/002/006, T013–T017, X003–X004) cover engine + C-series work, not this track. Policy updated: G4 requires the positive verifier artifact. |
| G5 Order | **PASS** | Base-first merge order confirmed: #30→main, #31→c004, #32→identity, #34→c005, #35→c005, #36→main; `b278c33`, `261a20d`, `080a5d2` all verified ancestors of `main`. |
| G6 Protection | **FAIL** | Restored 2026-12-14 (owner-authorized; evidence `.harness/evidence/protection-restore-20261214/`), 8/9 settings verified by readback. **`required_conversation_resolution.enabled = False`** — explicit top-level field, never enabled by the restore PUT. Direct-push rejection verified by the read-only method (require-PR + enforce_admins + restrictions=null + Oscar admin=false); live-push observation forbidden and recorded as a limitation. G6 stays FAIL until conversation resolution is enabled and the full configuration re-verified. |
| G7 Scope | **PASS** | All policy/`.github` changes went through human review/merge (#34, #35, #36 owner-merged). This audit's own policy-doc changes follow the same path (PR, human merge). |
| G8 Audit | **PASS (with historical findings recorded)** | Activity-log entries + evidence archive present for the restore operation. Historical findings (below) are records, not G8 violations — no autonomous merge has occurred yet. |

## Historical audit findings (recorded, not G8 violations)

1. **First protection application (~20:06 UTC) has no evidence file** — only
   the restore (`.harness/evidence/protection-restore-20261214/`) is archived.
2. **Protection removal window 20:06→20:35 UTC is unattributable**: personal
   account has no audit log; protection changes are not public events; PR
   merges ruled out as the cause (#30–#32 merged 19:53, pre-protection; #34
   merged into a feature branch at 20:08:51).
3. **Conversation-resolution assumption error**: the restore readback claimed
   "enforced via require-PR rule object"; the explicit field exists and was
   `false`. Corrected in the evidence file and this audit.
4. **Stale-report incident**: PR #36 was reported OPEN from cached state
   ~2 minutes before the operator merged it (20:37:51, `2144db0`). Lesson
   recorded: mutable-state reports require a live re-query at report time.

## Missing records for autonomous-merge readiness (forward obligations)

- Independent verifier reports for any future policy-track changes (G4).
- Conversation-resolution enablement + full protection readback (G6).
- Board task or directive citation per future merge (G1).

## Autonomous-merge status

**DISABLED.** G6 fails; operator release additionally required. Nothing in
this audit changed protection, settings, credentials, or branches.

— Oscar (orchestrator), 2026-12-14