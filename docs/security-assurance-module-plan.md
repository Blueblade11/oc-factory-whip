# Security Assurance Module — Roadmap Plan (T078 / #172)

> **PLANNING ONLY — implementation NOT authorized; no audits performed.**
>
> This document is a roadmap plan. It does **not** implement the Security Assurance module, does **not** create or modify any skill/agent prompt/config/gate/registry, and does **not** perform any security audit of any project or machine. All gates, workflows, checklists, and integrations described here are **proposed** and **not active**. Implementation may begin only after a separate owner authorization, recorded as a fresh task + issue + independent verifier cycle.

## Metadata

| Field | Value |
|---|---|
| Board task | T078 |
| Tracking issue | #172 (Blueblade11/oc-factory-whip, `enhancement`, `harness`) |
| Status | Roadmap planning only (no implementation authorized) |
| Owner dispatch | Owner decision 2026-12-21 / D-212 (planning-only dispatch) |
| Base | `origin/main@e122135d` (isolated worktree) |
| Deliverable | This document only (`docs/security-assurance-module-plan.md`) |
| Sources (authoritative) | `D:\features\vectors.txt` (50 lines, 915 bytes, verified 2026-12-21); GitHub issue #172 body (`gh issue view 172 --repo Blueblade11/oc-factory-whip`) |

## Scope boundaries (planning phase — enforced now)

- **No code, no skills, no agent prompts, no config, no registry, no gate changes.** This plan creates no executable artifact.
- **No changes to existing factory architecture** outside the approved future module scope; no existing priorities, dependencies, or scheduling of board tasks are altered.
- **No security audits** of existing projects or this machine until the owner authorises implementation.
- **No G7-path changes** (`.github/**`, `config/**`, `agents/**`, doctor/bootstrap/backup/restore) and no model identifiers added under `agents/**` or `modules/factory-core/**`.
- **No process/server control** of any kind.
- **No sensitive data copied.** `D:\features\vectors.txt` is a public vector-name list only; this plan references it by line and does not reproduce secrets, credentials, or project-private data.

## Source traceability (AC1 foundation)

The centralized security knowledge base (AC1, planned) SHALL be derived from the full vector list in `D:\features\vectors.txt`. Every knowledge-base entry MUST carry a stable ID and explicit source traceability back to the originating vector line(s) in that file and to issue #172.

Issue #172 enumerates a representative subset of the same vectors (HTTPS/TLS configuration, authentication, password hashing, session management, authorization, RBAC, input/form validation, SQL injection, XSS, CSRF, API/CORS/webhook security, rate limiting, secret management, environment variables, dependency scanning, DB permissions/encryption/backups, payment verification, error handling/logging) and defines the proposed module scope and AC1-AC8. The full vector list below is the complete derivation source; issue #172 is the tracking/acceptance source. Any future knowledge-base entry that cannot be traced to a source line or an explicitly recorded owner-approved addition SHALL be rejected (fail closed).

### Vector traceability table (stable IDs)

| Stable ID | Vector (source text) | Source: `D:\features\vectors.txt` line | Source: issue #172 |
|---|---|---:|---|
| SEC-V-001 | HTTPS configuration | 1 | #172 (HTTPS/TLS configuration) |
| SEC-V-002 | Authentication | 2 | #172 (authentication) |
| SEC-V-003 | Password hashing | 3 | #172 (password hashing) |
| SEC-V-004 | Session management | 4 | #172 (session management) |
| SEC-V-005 | Authorization | 5 | #172 (authorization) |
| SEC-V-006 | Role-based access control | 6 | #172 (RBAC) |
| SEC-V-007 | Input validation | 7 | #172 (input/form validation) |
| SEC-V-008 | Form validation | 8 | #172 (input/form validation) |
| SEC-V-009 | SQL injection protection | 9 | #172 (SQL injection) |
| SEC-V-010 | XSS protection | 10 | #172 (XSS) |
| SEC-V-011 | CSRF protection | 11 | #172 (CSRF) |
| SEC-V-012 | API security | 12 | #172 (API/CORS/webhook security) |
| SEC-V-013 | CORS configuration | 13 | #172 (API/CORS/webhook security) |
| SEC-V-014 | Rate limiting | 14 | #172 (rate limiting) |
| SEC-V-015 | Secret management | 15 | #172 (secret management) |
| SEC-V-016 | Environment variables | 16 | #172 (environment variables) |
| SEC-V-017 | Dependency scanning | 17 | #172 (dependency scanning) |
| SEC-V-018 | Database permissions | 18 | #172 (DB permissions/encryption/backups) |
| SEC-V-019 | Data encryption | 19 | #172 (DB permissions/encryption/backups) |
| SEC-V-020 | Database indexing | 20 | #172 (vector list; quality/perf vector — applicability classified per project) |
| SEC-V-021 | Database backups | 21 | #172 (DB permissions/encryption/backups) |
| SEC-V-022 | Webhook security | 22 | #172 (API/CORS/webhook security) |
| SEC-V-023 | Payment verification | 23 | #172 (payment verification) |
| SEC-V-024 | Error handling | 24 | #172 (error handling/logging) |
| SEC-V-025 | Error logging | 25 | #172 (error handling/logging) |
| SEC-V-026 | Uptime monitoring | 26 | #172 (vector list; ops/quality vector — applicability classified per project) |
| SEC-V-027 | Performance monitoring | 27 | #172 (vector list; ops/quality vector — applicability classified per project) |
| SEC-V-028 | Security testing | 28 | #172 (vector list; verification vector) |
| SEC-V-029 | Unit testing | 29 | #172 (vector list; verification vector) |
| SEC-V-030 | Integration testing | 30 | #172 (vector list; verification vector) |
| SEC-V-031 | End-to-end testing | 31 | #172 (vector list; verification vector) |
| SEC-V-032 | Load testing | 32 | #172 (vector list; verification vector) |
| SEC-V-033 | CI/CD pipeline | 33 | #172 (vector list; delivery vector) |
| SEC-V-034 | Staging environment | 34 | #172 (vector list; delivery vector) |
| SEC-V-035 | Rollback strategy | 35 | #172 (vector list; delivery/resilience vector) |
| SEC-V-036 | Disaster recovery | 36 | #172 (vector list; resilience vector) |
| SEC-V-037 | Privacy policy | 37 | #172 (vector list; compliance/governance vector) |
| SEC-V-038 | Terms of service | 38 | #172 (vector list; compliance/governance vector) |
| SEC-V-039 | Account deletion | 39 | #172 (vector list; privacy/data-lifecycle vector) |
| SEC-V-040 | Caching | 40 | #172 (vector list; quality/perf vector — applicability classified per project) |
| SEC-V-041 | Pagination | 41 | #172 (vector list; quality/perf vector — applicability classified per project) |
| SEC-V-042 | Lazy loading | 42 | #172 (vector list; quality/perf vector — applicability classified per project) |
| SEC-V-043 | Image optimization | 43 | #172 (vector list; quality/perf vector — applicability classified per project) |
| SEC-V-044 | Code optimization | 44 | #172 (vector list; quality/perf vector — applicability classified per project) |
| SEC-V-045 | Loading states | 45 | #172 (vector list; UX/quality vector — applicability classified per project) |
| SEC-V-046 | Empty states | 46 | #172 (vector list; UX/quality vector — applicability classified per project) |
| SEC-V-047 | Mobile responsiveness | 47 | #172 (vector list; UX/quality vector — applicability classified per project) |
| SEC-V-048 | Cross-browser compatibility | 48 | #172 (vector list; UX/quality vector — applicability classified per project) |
| SEC-V-049 | Accessibility | 49 | #172 (vector list; UX/quality vector — applicability classified per project) |
| SEC-V-050 | SEO optimizations | 50 | #172 (vector list; UX/quality vector — applicability classified per project) |

**Traceability rule (planned):** each future knowledge-base entry MUST reference one or more `SEC-V-*` IDs and the corresponding `D:\features\vectors.txt` line number(s). Issue #172 is the tracking source for the module scope and acceptance criteria. Derived sub-controls may be added only with an explicit "derived-from" link to a parent `SEC-V-*` ID and recorded owner approval; underived entries are invalid.

## Planned acceptance criteria (AC1-AC8)

The following define the **future implementation** acceptance criteria. They are planning targets only; none are satisfied by this document.

### AC1 — Centralized security knowledge base (planned)

- **Deliverable (future):** a centralized, versioned security knowledge base derived from the vector list (`D:\features\vectors.txt`, lines 1-50) with stable entries.
- **Stable ID scheme:** `SEC-V-NNN` for source-vector entries (as above); derived controls use `SEC-C-NNN` with a mandatory `derived_from` field pointing to one or more `SEC-V-*` IDs.
- **Minimum entry fields:** `id`, `title`, `source_file`, `source_line(s)`, `source_issue` (#172), `category`, `applicability_tags` (stack/scope), `default_severity`, `verification_method`, `owner`, `status`.
- **Source traceability:** every entry traces to `D:\features\vectors.txt` line(s) and #172. No orphan entries.
- **Change control:** additions/edits require review; deletions require owner authorization and a recorded rationale (no silent drops).

### AC2 — Agent security skill (planned)

- **Deliverable (future):** an agent security skill defining an identify / mitigate / verify workflow usable by factory agents.
- **Workflow (planned):**
  1. **Identify** — select applicable `SEC-V-*`/`SEC-C-*` entries for the project/task scope; record applicability decisions (AC3). Unknown applicability on a critical-class vector is escalated, not assumed safe.
  2. **Mitigate** — propose/implement the minimum control for each applicable finding; record mitigation, residual risk, and owner decisions where required.
  3. **Verify** — produce evidence (test, config proof, review note, or scan output) mapped to the entry; unresolved Critical findings block completion (AC6).
- **Usage constraint:** the skill guides analysis and evidence capture; it does not self-certify. Independent verification is required (AC8).

### AC3 — Project-specific security checklists (planned)

- **Deliverable (future):** per-project security checklists generated from the knowledge base, with explicit applicability classification per entry.
- **Classifications (fixed):** `applicable` | `not-applicable` | `unknown`.
- **Rules:**
  - Every checklist entry MUST carry one classification, a rationale, and an evidence/reference field.
  - `not-applicable` requires a concrete scope/stack reason (not convenience).
  - `unknown` is **fail closed when critical**: it is treated as an unresolved blocking item until classified by evidence or an owner-authorized exception with expiry is recorded. `unknown` on non-critical entries blocks promotion to "complete" pending classification or explicit risk acceptance.
  - Classification is reviewed when project scope/stack changes.

### AC4 — Risk severity taxonomy (planned)

- **Deliverable (future):** fixed severity taxonomy with classification guidance.
- **Taxonomy (fixed):** `Critical` | `High` | `Medium` | `Low`.

| Severity | Meaning (planned guidance) | Default gate effect |
|---|---|---|
| Critical | Directly enables unauthorized access, data loss/exposure, remote code execution, auth bypass, secret leakage, or irrecoverable integrity/safety failure; or an `unknown` on a critical-class control. | **Blocks completion/merge.** Bypass only with recorded owner authorization (AC6). |
| High | Material security weakness with realistic exploit path or significant blast radius; compensating control may exist but is unverified. | Blocks completion until mitigated or explicitly risk-accepted by owner with expiry and evidence. |
| Medium | Defense-in-depth gap or constrained exploitability; should be fixed in normal flow. | Tracked; must not be silently dropped; fix or schedule with owner-visible record. |
| Low | Hygiene/low-impact issue with minimal exploitability. | Tracked; fix opportunistically or accept with rationale. |

- **Classification guidance:** severity is assigned from impact x exploitability x exposure, considering data sensitivity and blast radius. When uncertain between two levels, classify higher (fail closed) until evidence supports downgrade; downgrades require evidence.

### AC5 — Integration points for Oscar, Perry, Bob, Victor, Dan (planned)

No agent prompts are changed now. Future integration points (to be implemented only after authorization):

| Agent | Role | Planned security-assurance integration point |
|---|---|---|
| Oscar | Orchestrator (`orchestrator`) | Ensures tasks with security-relevant scope include the security checklist/gate in the brief; refuses completion when Critical findings unresolved; escalates owner decisions; records bypass authorizations in project `.harness` state. |
| Perry | Plan (`plan`) | Identifies applicable SEC-V vectors during planning; classifies applicability (AC3); flags unknown-critical items; includes security acceptance criteria and evidence requirements in task briefs. |
| Bob | Build (`build` / `implementer`) | Applies identify/mitigate/verify during implementation; records mitigations and evidence; does not self-certify or bypass gates; surfaces unknowns/blockers. |
| Victor | Verifier (`verifier`) | Independently verifies security evidence and gate status; confirms Critical findings are resolved or have recorded owner-authorized bypass; never fixes code; fails closed on missing evidence. |
| Dan | Documenter (`documenter`) | Records assessments, findings, exceptions, and evidence references in project `.harness` state/docs from verified evidence only; no invented security claims. |

**Cross-cutting rule:** no single worker is the sole verifier of risky/security-relevant changes (consistent with existing factory rule).

### AC6 — Security verification gates (planned)

- **Deliverable (future):** verification/merge gates that block unresolved Critical findings.
- **Gate behavior (planned, fail closed):**
  - A task/PR/change with any unresolved Critical finding (including `unknown` on a critical-class control) SHALL NOT be marked complete and SHALL NOT be merged.
  - Gate checks run at verification and merge boundaries; missing evidence = not verified = blocked.
  - **Bypass:** only via recorded owner authorization. The bypass record MUST include: owner identity, scope (specific finding IDs), rationale, compensating control, expiry, evidence reference, and timestamp. No silent or implicit bypass.
  - Bypassed items remain visible in `.harness` state until resolved or expired; expired bypass re-blocks automatically.
- **Consistency:** aligns with existing harness verification gating (complete refused until required stages resolved) and autonomous-merge fail-closed policy.

### AC7 — Per-project security assessments (planned)

- **Deliverable (future):** per-project security assessments recorded in project `.harness` state.
- **Required records:** findings, severity, affected component/scope, applicability classification, mitigation, verification evidence, status, and exceptions.
- **Exception record (mandatory fields):** finding ID, justification, owner authorizer, compensating control, expiry date, evidence reference, creation timestamp, review status. Exceptions without expiry or owner authorization are invalid.
- **Evidence:** stored/referenced in project `.harness` state (and linked artifacts) so Victor/Dan can verify from evidence without re-running unsafe or unavailable audits.
- **No silent drops:** resolved, accepted, and deferred items remain traceable.

### AC8 — Independent verification and docs updates (planned)

- **Independent verification:** future implementation requires an independent verifier cycle (harness verification stages 1-6 as applicable) confirming AC1-AC8 evidence. The implementer is not the verifier; Victor/verifier role performs the check.
- **Documentation updates (future):** module README/usage, knowledge-base schema, checklist/gate procedure, and `.harness` record format documented with evidence.
- **Architecture constraint:** no existing factory architecture is changed outside the approved module scope. Any required architecture change becomes a separate owner-authorized task.
- **This plan's verification:** limited to markdown sanity, scope/diff check, and factory module/layout tests (see Validation). No security audit performed.

## Implementation prerequisites (owner authorization required)

Before any implementation work begins:

1. Record a separate owner authorization (decision record) naming scope and constraints.
2. Create a fresh implementation task/issue with AC1-AC8 as executable acceptance criteria and explicit G7/scope boundaries.
3. Confirm the knowledge-base source remains `D:\features\vectors.txt` + #172; re-verify traceability.
4. Route implementation through the normal harness flow (brief -> implementer -> independent verifier -> owner merge/review gates as applicable).
5. Do not treat this planning doc as authorization to modify code, skills, prompts, config, gates, or registries.

## Honest limitations

- **Unimplemented:** no security knowledge base, skill, checklist, gate, or `.harness` security record exists as a result of this plan. AC1-AC8 are NOT satisfied.
- **Gates proposed, not active:** no completion/merge blocking is added by this document. Existing harness gates are unchanged.
- **No audits run:** no project, repo, config, dependency, runtime, or machine security audit was performed. No finding is asserted or cleared.
- **Source freshness:** traceability is based on `D:\features\vectors.txt` (915 bytes, 50 lines) as read on 2026-12-21 and issue #172 as read on 2026-12-21. If the vector file or issue changes, this plan must be re-traced.
- **Vector scope note:** the vector list includes security controls and also delivery/quality/UX vectors (e.g., caching, SEO, responsiveness). The planned knowledge base must classify applicability per project; non-security vectors are not security findings by default but remain traceable source entries.
- **No runtime evidence:** this is a documentation-only planning artifact; no tests, scans, or runtime checks were executed beyond the doc sanity/module-layout validations recorded in the task report.

## Validation record (planning deliverable)

- Markdown sanity: headings present; AC1-AC8 sections present; source traceability table covers all 50 `D:\features\vectors.txt` lines.
- Scope check: diff limited to `docs/security-assurance-module-plan.md` (one new file).
- Factory module/layout validation: run `tools/factory-modules.ps1 verify` and `tools/module-layout-tests.ps1` in worktree; results reported in task handoff. 
