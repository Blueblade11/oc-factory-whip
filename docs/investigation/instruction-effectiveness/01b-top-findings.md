# 01b - Top findings (split from 01-instruction-inventory.md)

Split from 01-instruction-inventory.md to keep that index within the context/docs budget. Evidence content is unchanged; see the index for navigation.

## 4. Top findings

### F1. [HIGH] Canonical self-diff ('inspect the final diff') rule exists only in repo implementer.md, not live — *lean-vs-live divergence*

- **Evidence:** modules/factory-agents/agents/implementer.md:39-43 <-> C:\Users\Blu\.config\opencode\agents\implementer.md:37 (live file ends at rule 6; rule 7 missing). No deterministic final-diff completion gate found in modules/factory-core/engine/harness.ps1 (Complete-Task at :5054 checks only Verified status).
- **Impact:** The exact instruction central to issue #747 is not active in the live implementer prompt; the live verifier still reads the diff at LV:17.

### F2. [HIGH] Headless-only Godot rule lifted 2026-12-24 but remains in live AGENTS.md, canonical AGENTS.md, and an entire skill — *stale + contradictory*

- **Evidence:** C:\Users\Blu\.config\opencode\AGENTS.md:11 (LIFTED but verbatim rule retained; 207 tokens in that instruction) <-> C:\Users\Blu\.config\opencode\skills\headless-godot-policy\SKILL.md:3-26 (still mandates headless-only, verbatim subagent briefs; 581 tokens total) <-> config/AGENTS.md:6,11,22 <-> C:\Users\Blu\.config\opencode\skills\headless-godot-policy\SKILL.md:36 (check-headless-godot.ps1 helper still exists).
- **Impact:** Direct contradiction between always-resident instructions and an on-demand skill; 207 + 581 = 788 tokens of contradicted instruction text plus risk of agents skipping permitted verification.

### F3. [HIGH] harness-rules SKILL.md drift: 86 canonical lines absent live, 36 live-only lines unversioned — *lean-vs-live divergence*

- **Evidence:** tools/agent-definition-sync.ps1:315 read-only drift check (executed): skill diff common=2 live-only=42 (host=6) shipped-only=86; R-MERGE-ADMISSION missing canonical, R-CREDENTIAL-SAFE missing live (silent rule loss); live skill C:\Users\Blu\.config\opencode\skills\harness-rules\SKILL.md:1-58 (6,548 bytes) vs skills/harness-rules/SKILL.md (18,240 bytes, 11,692-byte gap).
- **Impact:** Rule set differs by 11,692 bytes between shipped canonical and live deployed copy; a credential-safety marker is absent from the live rule set.

### F4. [HIGH] Live harness README contradicts its own dispatch-time model chain — *stale + contradictory*

- **Evidence:** C:\Users\Blu\.config\opencode\orchestration\harness\README.md:29 claims all agents basalt/qwen4-local (2026-12-16 restoration) while :6-13 specifies dispatch-time model chain; C:\Users\Blu\.config\opencode\skills\harness-rules\SKILL.md:27 notes maintenance live config denies basalt; repo shim orchestration/harness/README.md:3 points to modules/factory-core/engine/.
- **Impact:** 63,371-byte live operator README (15,501 tokens by chars/4 estimator) is a potential context sink with stale model identity.

### F5. [MEDIUM] Hard invariants #1-#5 duplicated across live AGENTS.md, canonical AGENTS.md and harness-rules SKILL.md — *duplication*

- **Evidence:** C:\Users\Blu\.config\opencode\AGENTS.md:6-10 <-> config/AGENTS.md:6-10 <-> C:\Users\Blu\.config\opencode\skills\harness-rules\SKILL.md:12-16,30,35,38,41 (plus modules/factory-config/config/AGENTS.md:6-10 byte-identical to config/AGENTS.md).
- **Impact:** Repeated per-session/per-trigger prompt overhead; divergence risk when one copy is updated (as happened with headless rule).

### F6. [MEDIUM] ARCHITECTURE.md and DEPENDENCIES.md still describe basalt/qwen4-local as global default — *stale*

- **Evidence:** ARCHITECTURE.md:12,18,25-27 and DEPENDENCIES.md:25-27 vs config/opencode.json.template:3 (no model pin) and C:\Users\Blu\.config\opencode\skills\harness-rules\SKILL.md:27 (pins hy4-flash orchestrator, deepseek-v4.1-flash plan, basalt denied).
- **Impact:** Misleads agents reading project-level architecture about current model routing and agent roster (time-routed.md missing from ARCHITECTURE.md:13).

### F7. [MEDIUM] Defender policy path diverges between live and canonical AGENTS.md — *misplaced*

- **Evidence:** C:\Users\Blu\.config\opencode\AGENTS.md:10 points to orchestration\docs\workflow\defender-operations.md (C:\Users\Blu\.config\opencode\orchestration\docs\workflow\defender-operations.md:1-43) whereas config/AGENTS.md:10 points to docs/workflow/windows-defender-guidance.md; live defender-operations.md is not version-controlled in repo docs/workflow/.
- **Impact:** On a fresh canonical install the live path does not exist; safety boundary text exists in both but operator detail is split.

### F8. [MEDIUM] Mechanical gates cover verification independence, syntax, dispatch HOLD and merge G3-G6, but not final-diff inspection — *deterministic-enforcement gap + partial coverage*

- **Evidence:** modules/factory-core/engine/harness.ps1:4370 Assert-ImplDoneSyntax, :4643 Assert-VerifierIndependence, :5054 Complete-Task refuses non-Verified; tools/dispatch-gate.ps1:884,893; tools/syntax-guard.ps1:109; modules/factory-tools/tools/merge-readiness.ps1:1-27 (G1/G2/G7/G8 remain process gates).
- **Impact:** Supports 'enforce-deterministically' dispositions for gated rules; identifies final-diff inspection as an observable completion-requirement gap.

### F9. [MEDIUM] Resident AGENTS.md:11 carries the full historical headless rule despite 'LIFTED' header — *overly-broad*

- **Evidence:** C:\Users\Blu\.config\opencode\AGENTS.md:11 vs C:\Users\Blu\.config\opencode\skills\headless-godot-policy\SKILL.md:11-26; canonical config/AGENTS.md:6,11 generalises to 'host safety overlays (headless-only GUI tooling...)'.
- **Impact:** 207 tokens of always-resident historical text (live AGENTS.md:11) plus auto-reinstatement clause that can be misread as active.

### F10. [LOW] Host/game-specific skills live alongside universal harness skills in global skills dir — *misplaced / host-specific in global skills*

- **Evidence:** C:\Users\Blu\.config\opencode\skills\{build-onto-steam-deck,basalt-release-update,livestream-setup,model-archive,working-copy-cleanup,game-dev-dictionary}\SKILL.md (loaded on demand; 5,341 tokens total by chars/4 for those six).
- **Impact:** Not per-turn overhead because skills are on-demand, but they inflate global skill inventory and blur portable vs host-specific boundaries.
