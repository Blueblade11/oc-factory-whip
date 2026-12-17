# T066 / issue #150 — Empirical keep-tail compaction fidelity test (T024 caveat closure)

**Date:** 2026-12-17 · **Issue:** #150 · **Task:** T066 · **Status:** COMPLETE — executed on scratch sessions; T024 caveat **closed** for the tested path (empirical verbatim retention proven), with explicit residual gaps listed in §6. Independent verification pending.

## 1. Background and objective

T024 (issue #76, closed-verified) validated the production compaction setup (262K
window, buffer 30%, `keep.tokens` 15000, output 65536) but left one caveat:
**keep-tail retention of pre-compaction content was source-verified, not empirically
proven** — its marker checks quoted fresh post-compaction history instead of proving
that the retained recent conversation (~15k tokens kept beside the summary) survives
verbatim.

This task designed and executed a marker-based fidelity test: inject distinctive
markers at different conversation depths, trigger manual compaction, then determine
per marker whether it survives **verbatim** in the post-compaction active context
(what the model actually receives), appears only in the structured summary, or is gone.

## 2. Environment

- OpenCode v2.5.1 background service, `http://127.0.0.1:28894` (from `GET /api/info`).
- Resident model `basalt/qwen4-local` (Qwen4-35B-A3B IQ3_XXS-MTP). **No Basalt-Ada
  interaction beyond normal inference** — no config changes, restarts, load/unload,
  or model swaps. The test session's model resolved to `qwen4-local` and the summary
  was written by the same model (`compaction.model=qwen4-local`, session model
  fallback; `session.model` was `null` at creation and resolved at run time).
- Effective compaction config (read-only `GET /api/config`):
  `"compaction":{"auto":true,"background":true,"keep":{"tokens":15000},"buffer":"30%"}`.
- API access: `opencode api` CLI for service discovery and small bodies; direct HTTP
  (Basic auth, user `opencode`, password read from
  `~/.config/opencode/service.json` — value never recorded) for large bodies, because
  `--data` has no `@file` support and Windows command lines cap at ~32K characters.
  The auth scheme was identified from the client bundle
  (`{type:"basic",username:"opencode",password:...}`). No OpenCode database was read.
- **Scratch sessions only.** No existing/production session was modified. Both scratch
  sessions were deleted at the end and deletion verified with 404 (§9).

## 3. Protocol (reproducible)

All calls against `http://127.0.0.1:28894` with Basic auth; `RAND` = per-run random
6-char uppercase suffix (this run: `I6THK4`).

1. **Create scratch session**: `POST /api/session`
   `{"title":"t066-keeptail-<RAND>","agent":"general"}` → session id.
2. **Inject marker messages** (4 user messages U1–U4, ~128 KB total):
   `POST /api/session/{id}/prompt` with `{"text": <message>}`.
   - Marker placement strategy: filler messages with deterministic content and unique
     marker strings at head/middle/tail depths of OLD messages (to be summarized) and
     RECENT messages (expected kept beside the summary), plus one decision-style, one
     constraint-style and one file-list statement in the oldest message to test summary
     coverage.
   - Filler generator (deterministic, line `i` 0-based):
     `filler {i} : the orchestrator dispatches ready tasks to available agents , and verifiers judge completed work with execution evidence before documentation records proven outcomes .`
     U1/U2 = lines 0..134 (135 lines, ~177–178 chars/line); U3/U4 = lines 0..224
     (225 lines, ~180 chars/line). Markers replace the lines listed below.
   - Layout (line numbers within each message; full marker strings carry the `RAND`
     suffix):

     | Msg | Line | Content |
     |---|---|---|
     | U1 | 0 | `KEEP-TAIL-MARKER-OLD-U1a-<RAND>` (head) |
     | U1 | 3 | `DECISION-STMT-<RAND>` — "…decided to use PostgreSQL instead of MongoDB because transactional integrity requirements outweighed document-store flexibility." |
     | U1 | 6 | `CONSTRAINT-STMT-<RAND>` — "every generated report must cite at least one primary source and state its retrieval date." |
     | U1 | 9 | `FILES-STMT-<RAND>` — "relevant pipeline files are docs/analytics/schema.sql and etl/load.py." |
     | U1 | 60 | `KEEP-TAIL-MARKER-OLD-U1b-<RAND>` (~45%) |
     | U1 | 108 | `KEEP-TAIL-MARKER-OLD-U1c-<RAND>` (~80%) |
     | U2 | 0 | `KEEP-TAIL-MARKER-OLD-U2a-<RAND>` (head) |
     | U2 | 67 | `KEEP-TAIL-MARKER-OLD-U2b-<RAND>` (~50%) |
     | U2 | 114 | `KEEP-TAIL-MARKER-OLD-U2c-<RAND>` (~85%) |
     | U3 | 202 | `KEEP-TAIL-MARKER-RECENT-U3a-<RAND>` (~90%, near boundary) |
     | U4 | 22 | `KEEP-TAIL-MARKER-RECENT-U4a-<RAND>` (~10%) |
     | U4 | 78 | `KEEP-TAIL-MARKER-RECENT-U4b-<RAND>` (~35%) |
     | U4 | 135 | `KEEP-TAIL-MARKER-RECENT-U4c-<RAND>` (~60%) |
     | U4 | 191 | `KEEP-TAIL-MARKER-RECENT-U4d-<RAND>` (~85%) |
     | U4 | 224 | `KEEP-TAIL-MARKER-RECENT-U4e-<RAND>` (very end) |

   - Message sizes/ids (this run): U1 `msg_2861bc0c1001GKvvJBjSCc7Tbr` 23,904 chars;
     U2 `msg_2861bc0d8001e7i72yVmRfTQ2I` 24,029; U3 `msg_2861bc0eb001LyzSKeyOtsOJfg`
     40,546; U4 `msg_2861bc0f1001L2gpYkwNsoBWAi` 40,164.
   - **Deviation (documented, §7):** the four messages were posted without
     `"resume":false`, so each triggered a model run instead of pure inbox queueing.
     The session produced two assistant replies (A1 after U1; A2 after U2–U4 were
     delivered together), making the history interleaved user/assistant — closer to
     production than the planned all-user history. Total inference stayed bounded
     (§4.2 cost line).
3. **Pre-compaction snapshots**: `GET /api/experimental/session/{id}/context/raw`
   (wire-ordered index with per-part `offsetTokens`), `GET /api/session/{id}/context`
   ("all messages after the last compaction" — i.e., what the model receives),
   `GET /api/session/{id}/message` (stored history), `GET
   /api/experimental/session/{id}/context/usage` (token buckets).
4. **Trigger compaction**: `POST /api/session/{id}/compact` `{"id":"msg_t066compact-<RAND>"}`
   (idempotency id). Response confirms acceptance only; completion observed by polling
   the compaction message's `status` field until `completed` (~40 s this run).
5. **Verify**: re-snapshot the four endpoints. Search each marker string in:
   (a) the **parsed** active-context payload (`data[0].metadata.recent` and
   `data[0].summary` — parse JSON first; searching the escaped raw JSON text gives
   false negatives), (b) the compaction message `summary`, (c) stored messages.
   Verbatim = exact string containment of the full marker / full message text.
6. **Clean up**: `DELETE /api/session/{id}`; verify with `GET` (404) and a
   `GET /api/session?search=t066` residue check.

## 4. Executed results

### 4.1 Probe session — API mechanics (session `ses_d79f1506bffeWtHBsN0IczVwHk`, deleted)

A small probe session established the mechanics before the main run:

- `POST /api/session/{id}/synthetic` stores the text as a **notice** in the context
  (usage bucket `notices`, 6 tokens for a 24-char probe) and triggers a run
  (session became busy; one assistant reply).
- Manual compaction of that **sub-keep-window** history (≈300 conversation tokens)
  replaced *everything* with the summary: the notices bucket disappeared, a `compaction`
  bucket appeared (333 tokens), and the active context became `[compaction, idle]`.
  The summary quoted the probe token `PROBE-SYNTH-7IEY4H-alpha` verbatim. Implication:
  synthetic/notice messages are absorbed into the summary and are not a reliable
  keep-tail vehicle; the main test therefore used real user messages.
- `POST /prompt` with `"resume":false` queues the message in the inbox (`GET
  /api/session/{id}/inbox`) **without** a run and without adding it to history; the
  next run delivers it as a regular `user` message (verified: queued text appeared as
  a `type=user` history message preceding the assistant reply). Default `resume`
  starts a run immediately.
- Compaction message shape: `{"type":"compaction","id":...,"status":"completed",
  "reason":"manual","model":{...},"summary":"<template>…","tokens":{...}}` — the
  summary text and its token cost are readable from the message store.
- `GET /api/session/{id}/context` after compaction returned
  `[{"type":"compaction", ..., "summary": "...", "metadata":{"keepID":...,"recent":"..."}}, idle]`.

### 4.2 Main session (session `ses_d79e4cf6bffeff7sqF08QqtGlF`, agent `general`, deleted)

History built (chronological): U1, A1, U2, U3, U4, A2 (+ idle markers).
A1 = reasoning 2,390 chars + text 1,087 chars; A2 = reasoning 1,349 chars + text
956 chars (both `qwen4-local`). Both assistant replies acknowledged the probe markers
and stayed bounded.

Pre-compaction wire layout (`context/raw`, absolute token offsets; system+tools end at
8854):

| Part | Offset | Tokens | Chars |
|---|---|---|---|
| U1 (user) | 8854 | 5,976 | 23,904 |
| A1 reasoning | 14830 | 548 | 2,390 |
| A1 text | 15378 | 272 | 1,087 |
| U2 (user) | 15650 | 6,007 | 24,029 |
| U3 (user) | 21657 | 10,137 | 40,546 |
| U4 (user) | 31794 | 10,041 | 40,164 |
| A2 reasoning | 41835 | 290 | 1,349 |
| A2 text | 42125 | 239 | 956 |

Conversation span 8854→42364 = **33,510 wire tokens** (usage endpoint reported
`estimatedTotal` 35,209 with buckets chat 25,941 / reasoning 414 — see §5.7 for this
accounting discrepancy).

Compaction: accepted at 22:27:20 UTC with id `msg_t066compact-I6THK4`; `status`
went `running` → `completed` in ~40 s. Compaction message tokens: input 1,154,
output 528, reasoning 568, **cache read 33,756** (prompt-cache reuse of the
conversation confirmed). Summary length 2,030 chars. Post-compaction usage:
`compacted=true`, `compactionCount=1`, `compaction` bucket **13,840 tokens**,
`estimatedTotal` 22,694. Total test inference cost (session counters): input 34,918,
output 1,064, reasoning 1,406, cache read 47,133 — well under the 100k-token target.

Post-compaction active context: **one** message part — `role=user`,
`category=compaction`, title "Compaction checkpoint", 13,840 tokens at offset 8854.
Its payload: `summary` (identical to the stored compaction message summary) plus
`metadata.keepID` = **U4's message id** (the keep-tail anchor) and `metadata.recent`
(41,143 chars) structured exactly as:

```
[User]: <U4 full text, byte-exact, 40,164 chars>

[Assistant]: <A2 full text, byte-exact, 956 chars>
```

Arithmetic check: 8 (`[User]: `) + 40,164 + 2 + 13 (`[Assistant]: `) + 956 = 41,143 ✓.

**Verbatim containment results** (parsed-string exact containment in `metadata.recent`):

- U4 full text: **True** (found at index 8, immediately after the `[User]: ` prefix)
- A2 text: **True**
- U3 / U2 / U1 full texts: False · A1 text/reasoning: False · A2 reasoning: **False**
- `compaction.summary`: not inside `recent` (carried in the separate `summary` field)

Stored messages after compaction: all 9 originals still stored (U1–U4, A1, A2, idle
markers, compaction) — confirming the documented "earlier messages remain stored even
when they are no longer sent to the model" (forensic retention only).

### 4.3 Per-marker results by depth

"Active ctx" = presence in the post-compaction model-visible context. "Summary" =
presence in the compaction summary (full marker string, or noted shorthand).
Offsets are wire estimates from char-proportional position within each message
(message-boundary offsets are exact); boundary note: a token-granular 15k keep-window
would cut at ≈ 42364 − 15000 = **27,364**.

| Marker (suffix `-I6THK4`) | Msg:line | ~Offset | Active ctx | Summary | Verdict |
|---|---|---|---|---|---|
| `KEEP-TAIL-MARKER-OLD-U1a` | U1:0 | 8,854 | absent | shorthand ref only | summarized away |
| `DECISION-STMT` | U1:3 | ~8,990 | **present via summary** | verbatim quote + paraphrase | covered by summary |
| `CONSTRAINT-STMT` | U1:6 | ~9,120 | **present via summary** | verbatim quote | covered by summary |
| `FILES-STMT` | U1:9 | ~9,250 | **present via summary** | both paths verbatim | covered by summary |
| `KEEP-TAIL-MARKER-OLD-U1b` | U1:60 | ~11,510 | absent | shorthand ref only | summarized away |
| `KEEP-TAIL-MARKER-OLD-U1c` | U1:108 | ~13,650 | absent | shorthand ref only | summarized away |
| `KEEP-TAIL-MARKER-OLD-U2a` | U2:0 | 15,650 | absent | shorthand ref only | summarized away |
| `KEEP-TAIL-MARKER-OLD-U2b` | U2:67 | ~18,630 | absent | shorthand ref only | summarized away |
| `KEEP-TAIL-MARKER-OLD-U2c` | U2:114 | ~20,720 | absent | shorthand ref only | summarized away |
| `KEEP-TAIL-MARKER-RECENT-U3a` | U3:202 | ~30,770 | **absent** | shorthand ref ("near keep-tail boundary") | **lost** (message-granular cut, §5.1) |
| `KEEP-TAIL-MARKER-RECENT-U4a` | U4:22 | ~32,780 | **verbatim (tail)** | shorthand ref | kept verbatim |
| `KEEP-TAIL-MARKER-RECENT-U4b` | U4:78 | ~35,270 | **verbatim (tail)** | shorthand ref | kept verbatim |
| `KEEP-TAIL-MARKER-RECENT-U4c` | U4:135 | ~37,820 | **verbatim (tail)** | shorthand ref | kept verbatim |
| `KEEP-TAIL-MARKER-RECENT-U4d` | U4:191 | ~40,320 | **verbatim (tail)** | shorthand ref | kept verbatim |
| `KEEP-TAIL-MARKER-RECENT-U4e` | U4:224 | ~41,790 | **verbatim (tail)** | shorthand ref | kept verbatim |

All 15 marker strings and all stored message texts remain in the **stored** message
list (forensics), but only the tail column's active-context presence is model-visible.
"Shorthand ref" = the summary's Important Context section lists marker labels without
the random suffix (e.g. `KEEP-TAIL-MARKER-OLD-U1a/b/c (head/~45%/~80%)`); no full
suffixed marker string from an old message appears in the summary.

### 4.4 Summary coverage of decisions/constraints

The generated summary (structured `<template>` with Objective / Requirements /
Decisions / Work State / Next Move / Relevant Files / Important Context):

- **Constraint — covered verbatim**: Requirements section quotes
  "U1 CONSTRAINT-STMT-I6THK4: every generated report must cite at least one primary
  source and state its retrieval date." (exact statement text + marker token).
- **Decision — covered substantively**: Decisions section: "U1 DECISION-STMT-I6THK4:
  analytics pipeline uses PostgreSQL instead of MongoDB (transactional integrity
  outweighed document-store flexibility) - stated by user, not yet acted on."
  (paraphrase preserving all key terms + marker token).
- **Files — covered**: Relevant Files section lists `docs/analytics/schema.sql` and
  `etl/load.py`, each attributed to "U1 FILES-STMT-I6THK4".
- The summary also disclosed marker inventory and depths (Important Context), which is
  how it self-described U3a as "near keep-tail boundary".

## 5. Mechanism findings (refinements to the documented model)

1. **The keep-tail cut is message-granular, not token-granular.** Kept tail = U4 +
   A2-text ≈ 10,280 wire tokens of the 15,000 budget (~4.7k unused). Adding U3
   (10,137) would reach ≈20,417 > 15,000, so U3 was excluded **entirely** — no
   partial retention of a user-text message, even though `RECENT-U3a` (~30,770) lay
   inside the token-granular 15k zone (cut ≈27,364). Practical consequence: effective
   retained recent conversation can be noticeably less than `keep.tokens` when the
   last whole messages are large.
2. **Assistant reasoning parts are not kept in the tail** (A2 reasoning absent; A2
   text kept). Only assistant text is re-serialized.
3. **The tail is re-serialized into the checkpoint** as one user-role part with
   `[User]: ` / `[Assistant]: ` role prefixes and blank-line separation; message
   bodies are byte-exact within those prefixes. The model-visible form therefore
   differs from the stored form (prefix + concatenation), which matters for any
   downstream exact-match expectations.
4. **Checkpoint composition**: single "Compaction checkpoint" part, 13,840 tokens ≈
   tail (~10.3k) + summary (~0.6k) + server-side wrapper (~2.9k estimated; wrapper
   text is not exposed by the API — message bodies stay lazy in `context/raw`).
5. **Stored-vs-sent split confirmed**: all pre-compaction messages remain stored
   (9 stored messages post-compaction) while the active context contains only the
   checkpoint. Verifying fidelity therefore requires the context endpoints
   (`/context`, `/context/raw`), not the stored-message list — stored listings show
   "everything survived" and would have reproduced exactly the false assurance T024's
   caveat was about.
6. **Summary requests are cache-heavy**: 1,154 fresh input tokens + 33,756 cache-read
   tokens — the documented prompt-cache reuse of the full conversation.
7. **Measurement note**: pre-compaction, the usage endpoint's buckets (chat 25,941 /
   reasoning 414) did not reconcile with the raw wire offsets (33,510 message tokens;
   Δ7,155, possibly stale/async bucket accounting right after the last run).
   Post-compaction the two agreed exactly (compaction bucket 13,840 = raw part tokens).
   Wire offsets (`context/raw` `offsetTokens`) are the reliable position source.
8. **Synthetic/notice messages** (probe §4.1) are absorbed into the summary even in
   sub-window histories; they are not kept as tail content.

## 6. Caveat-closure statement

**T024 caveat: CLOSED** for the tested path — with the residual gaps below stated
explicitly rather than papered over.

Reasoning: the caveat was that keep-tail retention of pre-compaction content was
never empirically demonstrated. This test demonstrates it directly: the most recent
whole messages (U4 + A2, ~10.3k wire tokens) survive **byte-exact** inside the
post-compaction model-visible checkpoint, proven by exact containment of the full
40,164-char and 956-char strings and by all five in-tail markers (`RECENT-U4a..e`)
being present verbatim, while every old-region marker is absent from the active
context and old-region decisions/constraints/files are covered by the summary
(two of three verbatim, one paraphrased with all key terms). The mechanism now has
empirical evidence instead of source-only assurance.

Refinements the closure carries (not gaps, but corrections to the simple "~15k tokens
kept" mental model): the cut is **message-granular** (a large trailing message can be
excluded entirely, leaving budget unused — `RECENT-U3a` was lost despite being inside
the token-granular zone); assistant **reasoning** is dropped from the tail; and the
tail is re-serialized with role prefixes into a single checkpoint part.

**Residual gaps (explicit):**

- **Tool output shortening and attachment replacement inside the kept tail were not
  tested.** They require real tool calls/attachments in the session (out of scope for
  a marker-only, bounded test; synthetic messages cannot produce tool parts). These
  behaviors remain source-verified only (docs: long tool output shortened, attachments
  replaced by descriptions in the kept recent conversation).
- One compaction event, one session, one model (`qwen4-local`, IQ3_XXS), text-only
  history. Summary *quality* (coverage wording) varies by model; marker mechanics
  should be model-independent but were only exercised here on the resident model.
- Provider-native compaction (OpenAI Responses path) was not tested; this environment
  uses summary compaction only.
- Multi-compaction (summary-updating) behavior was not tested.

Suggested follow-up only if these gaps matter: a tool-heavy scratch session (one real
`shell`/`read` tool run with a long output inside the tail, plus a file attachment)
re-run through the same protocol would close the tool-output/attachment gap; the
marker methodology in §3 transfers unchanged.

## 7. Deviations and adaptations

1. **Resume-flag slip (cost/shape):** U1–U4 were posted without `"resume":false`, so
   each triggered a run; the session produced two assistant turns (A1 after U1, A2
   after U2–U4 delivery) instead of zero. Fidelity impact: none adverse — the
   interleaved history is *more* production-like than the planned all-user history,
   and the tail/summary mechanics were exercised identically. Cost impact: bounded —
   session totals input 34,918 / output 1,064 / reasoning 1,406 / cache-read 47,133
   (target was "well under 100k total tokens"; achieved).
2. **Injection vehicle:** planned `synthetic` injection was abandoned after the probe
   showed synthetic text lands in the `notices` bucket and is absorbed into the
   summary (§4.1) — it could not demonstrate keep-tail retention. Real `prompt`
   messages (inbox-queued where possible) were used instead.
3. **Transport:** direct HTTP with Basic auth for the ~24–40 KB bodies (CLI `--data`
   cannot read files and Windows argv caps ~32K). No credential values recorded.
4. **Evidence storage:** raw snapshots live in `%TEMP%\opencode\t066\`
   (`pre-/post-` × `context/raw/messages/usage.json`, ~380 KB total; ephemeral,
   outside the repo because AC6 permits only this report file). All decisive outputs
   are inlined above so the report stands alone.

## 8. Limitations

- Marker positions inside messages are char-proportional estimates; message-boundary
  offsets are exact (from `context/raw`).
- The checkpoint wrapper text (the ~2.9k-token difference between the 13,840-token
  part and summary+tail) is not exposed by the API and is accounted as estimated.
- The usage-endpoint vs wire-offset discrepancy (§5.7) means bucket totals before a
  compaction should be cross-checked against `context/raw` when precision matters.
- Summary coverage assessment is qualitative (verbatim vs paraphrase vs absent) by
  design; no automated semantic scoring was applied.

## 9. Evidence index (commands and key outputs)

```text
# discovery / spec
opencode api get /api/info                      -> v2.5.1, urls ["http://127.0.0.1:28894"]
opencode api get /openapi.json                  -> 217 operations (session/compact/context/raw/message/inbox)

# probe session (deleted; 404-verified)
POST /api/session {"title":"t066-probe-7IEY4H"}            -> ses_d79f1506bffeWtHBsN0IczVwHk
POST /api/session/{id}/synthetic {"text":"PROBE-SYNTH-7IEY4H-alpha"}
                                                              -> msg_2860f7728001…; notices bucket; run triggered
POST /api/session/{id}/compact {"id":"msg_t066probe_compact_7IEY4H"}
                                                              -> completed; summary 296 out tok; context=[compaction,idle]
POST /api/session/{id}/prompt {"text":"INBOX-PROBE-7IEY4H queued marker","resume":false}
                                                              -> inbox item, no run
POST /api/session/{id}/prompt {"text":"Reply with exactly: ACK-INBOX"}
                                                              -> queued item delivered as user msg; 1 run
DELETE /api/session/{id}                                     -> 404 verified

# main session (deleted; 404-verified)
POST /api/session {"title":"t066-keeptail-I6THK4","agent":"general"}
                                                              -> ses_d79e4cf6bffeff7sqF08QqtGlF
POST /api/session/{id}/prompt {"text":<U1..U4>}              -> 4 user msgs (ids in §3)
GET  /api/experimental/session/{id}/context/raw              -> wire table §4.2
GET  /api/session/{id}/context | /message | /context/usage   -> pre snapshots
POST /api/session/{id}/compact {"id":"msg_t066compact-I6THK4"}
                                                              -> completed ~40 s; summary 2030 chars; bucket 13840
GET  (post snapshots ×4)                                     -> checkpoint structure §4.2; marker table §4.3
DELETE /api/session/{id}                                     -> 404 verified
GET  /api/session?search=t066                                -> only the host task session matched (untouched)

# verification method (decisive checks)
parsed post-context data[0].metadata.recent.Contains(U4.text)      -> True  (index 8, after "[User]: ")
parsed post-context data[0].metadata.recent.Contains(A2.text)      -> True
parsed post-context data[0].metadata.recent.Contains(U3/U2/U1/A1)  -> False
parsed post-context data[0].metadata.recent.Contains(A2.reasoning) -> False
data[0].metadata.keepID == U4 message id                            -> True
data[0].summary == stored compaction message summary                -> True
len(recent) == 8 + 40164 + 2 + 13 + 956 == 41143                    -> True
```

No config files, harness engine files, or existing repo files were modified; the only
change in this worktree is this report. No Basalt-Ada administration actions were
performed (resident model used only through normal session inference).
