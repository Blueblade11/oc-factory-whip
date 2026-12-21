# Project-to-board improvement intake (T304 / issue #350)

Automatic intake of improvements discovered while working in registered
projects. Every project's harness state is read **read-only**, rule-based
signals become deterministic proposals, proposals are deduplicated against
GitHub, and nothing is filed without explicit approval.

- Tool (authority, mechanical): `modules/factory-tools/tools/project-issue-intake.ps1`
- Tests: `modules/factory-tools/tools/project-issue-intake-tests.ps1`
- Skill (judgment, Oscar only): `project-intake-triage`

## Precedence

The **tool is the authority** for everything mechanical: which files may be
read, signal detection, redaction, dedupe keys, GitHub board-id allocation,
cross-linking, receipts. The **skill is only judgment**: classification,
priority, rejecting project-local noise, merging related proposals and
approving what gets filed. The skill never scans boards and never creates
issues - the tool does.

## Usage

Dry run (default - no GitHub writes, no board writes):

```powershell
pwsh modules/factory-tools/tools/project-issue-intake.ps1 `
    -OutDir .harness/evidence/intake
```

Run from this factory repo (or pass an absolute factory-side path): a relative
`-OutDir` is resolved against the current directory and is refused when it
lands inside a registered project.

Apply (only after orchestrator/owner approval):

```powershell
pwsh modules/factory-tools/tools/project-issue-intake.ps1 `
    -OutDir .harness/evidence/intake `
    -Apply -ApprovedBy orchestrator `
    -BoardProject D:\oc-factory-whip
```

| Parameter | Meaning |
|---|---|
| `-Registry` | Central registry (default `<home>/.config/opencode/orchestration/state/projects.json`); injectable for tests. |
| `-OutDir` | Required factory-side output directory. Refused when inside a registered project. |
| `-Candidates` | Optional JSON candidate files (`title`, `body`, `evidence`, `project`, `task`, `key`) for manually supplied improvements. |
| `-Gh` | gh executable/script (default `gh`); injectable for hermetic tests. |
| `-IssuesJson` | Canned issue list replacing gh reads (hermetic tests only). |
| `-Repo` | Target repository (default `Blueblade11/oc-factory-whip`). |
| `-Limit` | `gh issue list --limit` (default 200). |
| `-Apply` | File issues + board tasks. Requires `-ApprovedBy`. |
| `-ApprovedBy` | Explicit approval identity, recorded in the receipt. |
| `-BoardProject` | Board receiving tracking tasks (default this factory repo). |
| `-Harness` | `harness.ps1` used for `add` (default: resolved from this layout). |
| `-EngineVersion` | Factory engine version for drift detection (default: parsed from the engine). |
| `-MaxExcerpt` | Maximum redacted evidence-excerpt length (default 200). |

Exit codes: `0` ok, `1` fail-closed processing error, `2` usage/IO error.

## Inputs (read-only, per registered project)

Only `.harness/journal.jsonl`, `.harness/tasks.json`, `.harness/PROJECT.md`,
`.harness/engine-pin` and evidence-directory **metadata** (file count/bytes)
are read. Evidence content is never opened. Nothing else in the project is
touched.

## Signals (rule-based, no model)

| Signal | Source | Trigger |
|---|---|---|
| `verify-fail-repeat` | journal | 2+ `verify-fail` events for one task |
| `task-blocked` | tasks.json | task status `Blocked` with its escalation note |
| `task-failed` | tasks.json | task status `Failed` with its escalation note |
| `engine-drift` | engine-pin / tasks.json / PROJECT.md | declared version violates the repo engine (`>=` minimum or exact pin) |
| `manual` | `-Candidates` | operator-supplied candidate file |

Each proposal records: source project, source task/evidence path, signal,
redacted evidence excerpt, suggested issue title/body and a dedupe key
(`intake-<signal>-<project>-<path-hash>-<task>`).

## Dedupe

One exact search per proposal:
`gh issue list --repo Blueblade11/oc-factory-whip --state all --limit N --search <key>`
(or a canned `-IssuesJson` list). A match is only accepted when the key
appears verbatim in the issue title/body - never fuzzy. A failed query fails
the run closed; it is never treated as "no duplicate".

## Outputs

Factory-side `-OutDir` only:

- `proposals.json` - full deterministic proposal report (incl. errors).
- `proposals.md` - short human summary.
- `apply-receipt.json`, `ack.txt` - only with `-Apply`.

## Safety invariants

1. **State isolation** - source projects are strictly read-only: no tasks or
   issue entries in their board, no marker files, no config/session edits, no
   commits/PRs, no writes of any kind. The OutDir is refused when it lies
   inside a registered project, and `-Apply` refuses a board that *is* the
   source project. One project's state never leaks into another's scan.
2. **No G7 edits** - the intake never touches `.github/**`, bootstrap/backup/
   restore/doctor, `config/opencode.json.template` or `agents/**`.
3. **No unattended writes** - default is a dry run. Filing needs both
   `-Apply` and an explicit `-ApprovedBy`; the receipt records the approval.
4. **Fail closed** - malformed registry/board JSON, unreadable paths and
   failed dedupe queries abort the run (exit 1/2); nothing is skipped
   silently and nothing is applied after a failure. Partial apply results are
   recorded in the ack/receipt, never disguised as success.
5. **Redaction** - evidence excerpts are minimal and strip tokens, api keys,
   session/request/message/user ids and secret-bearing path segments before
   they can reach an output file or an issue.

## No project-context pollution

Intake must not pollute the working project's context:

- The source project is strictly read-only (see invariant 1).
- Proposals, JSON/Markdown output and receipts land **only** in the
  factory-side `-OutDir` (e.g. `.harness/evidence/intake/` of this repo),
  never under a project root.
- The hand-off back to the project agent is a **compact ack only**:
  `ACK <issue URL> board=<Tnnn> status=<...>`. Never the full proposal,
  journal excerpt or logs.
- Evidence excerpts in proposals are minimal and redacted.

## Scheduling

An OpenCode automation may run the tool on a schedule **dry-run only**:

```powershell
pwsh modules/factory-tools/tools/project-issue-intake.ps1 -OutDir .harness/evidence/intake
```

Automation must never pass `-Apply`: filing stays a reviewed, attended step
(orchestrator triages the proposals with the `project-intake-triage` skill,
then applies with approval). The dry run needs `gh` auth for dedupe; when gh is
unavailable the run fails closed and the proposals are not produced.

## Limitations

- Rule-based signals are heuristics: the tool proposes, the skill/owner
  decides. No model is involved in detection.
- A dedupe key embeds a short hash of the project path: moving a project
  changes its keys (existing issues are then re-proposed once).
- Apply is not transactional across GitHub and the board: if `harness.ps1 add`
  fails after the issue was created, the ack reports `failed-board-add` and
  the issue must be reconciled by hand (the receipt records both ids).
