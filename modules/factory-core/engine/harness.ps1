# harness.ps1 - OpenCode project execution harness: task board engine.
#
# Deterministic state machine for autonomous project execution:
#   statuses: Pending -> Ready -> Assigned -> InProgress -> AwaitingVerification
#             -> Verified -> Completed, with Blocked / Failed side states.
#   Enforces: dependency graph, file-claim conflict control, verification
#             gating (no completion without evidence), retry escalation.
#
# State lives in <project>\.harness\ (tasks.json + journal.jsonl + evidence\),
# so work survives session restarts and context compaction.
#
# Crash consistency (IMP-005): the journal is the ultimate authority. A
# corrupted/unparseable/schema-invalid tasks.json is rebuilt automatically by
# replaying journal.jsonl (corrupt snapshot preserved as tasks.json.corrupt-*);
# if the journal itself is unreadable the engine hard-stops without writing.
# I85D (issue #85 batch 3): journal-first is UNIVERSAL - every state-changing
# path (including init base state, the health-config/health-probe caches and
# the init -Register registry write) journals its event BEFORE the state
# write, so an interrupted write never leaves state ahead of the journal and a
# journal-derived rebuild always recovers forward.
# I85E (issue #85 batch 4): reversible integration checkpoints - impl-done
# records the task's integration identity (branch + commit, task-linked) on the
# handoff and writes the per-task checkpoint manifest
# (.harness\evidence\checkpoints\<id>\manifest.json, joining task<->branch<->
# commit<->files<->merge record); `restore` re-applies ONLY the task's owned
# changes from that manifest and refuses (fail closed) rather than clobber
# unrelated work.
# T032 (issue #84): tool-execution receipts - the journal is the authoritative
# receipt store (append-only, engine-written, lock-serialised): `receipt`
# records invocation / actual-return / outcome-verification as DISTINCT
# records per expected operation; `impl-done` and `complete` accept a success
# outcome ONLY when every declared operation derives to COMPLETED from those
# receipts - missing receipts, tool errors and ambiguous results surface as
# UNVERIFIED and are never accepted as successful execution. Model narration
# (-Tests/-Commands) is never evidence; a forensic claim scan documents
# fabricated success claims against the ledger.
#
# Usage: pwsh harness.ps1 <command> [args]   (see `help` / harness README.md)

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Command = 'help',

    [string]$Project = (Get-Location).Path,
    [string]$Id,
    [string]$Title,
    [string]$Desc,
    [string]$Outcome,
    [string]$Accept,
    [string]$Agent,
    [string[]]$Deps,        # task ids (comma-separated string or string array)
    [int]$Priority = 5,
    [int]$WorkerPid = 0,      # worker process id recorded at claim (0 = not recorded)
    [int]$ThresholdMinutes = 120,  # stale threshold for reap when no pid recorded
    [string]$HealthUrl,            # inference-service URL probed for dispatch admission (opt-in)
    [int]$HealthTtlSec = 300,      # probe result cache lifetime
    [switch]$HealthFailOpen,       # dispatch anyway when the probe says unreachable
    [string[]]$Files,       # project-relative paths (comma-separated string or string array)
    [string[]]$Verify,      # stage numbers 1-6 (comma-separated string, string array, or int array)
    [string]$CorrectiveOf,  # corrective link to another task ID (NO hard dep edge; records relationship only)
    [string]$TaskKind,      # task kind preset (e.g. doc-only) - presets verify stages at add time
    [int]$MaxParallel = 20,
    # T1107 (#1083) / D-249: host-local worker cap scope. -Locality local|remote
    # and -RequestedModel/-RequestedProvider declare the dispatch locality for
    # next/claim; task metadata pins/locality are also classified. Local
    # dispatches are admitted against the budget local cap (default 2); remote
    # dispatch is never throttled by it.
    [string]$Locality = '',
    [string]$RequestedModel = '',
    [string]$RequestedProvider = '',
    [int]$Count = 0,
    [string]$Status,
    [int]$Stage = 0,
    [string]$Result,        # pass | fail | skip
    [string]$Manifest,      # verify-batch: JSON manifest (file path or inline object) of stage verdicts
    [string]$Note,
    [string]$Reason,
    [string]$Kind,           # failure kind annotation: transient | permanent (optional); T566/#735 adds
                             #   pre-existing | flake | contention-suspect (non-regression classification,
                             #   verify only: requires -Evidence, never fails the task or burns an attempt)
    [switch]$KeepStages,     # reopen: carry forward pass/skip verdicts for unaffected stages (T237/#324)
    [switch]$KeepTemp,       # migrate -Check: keep the temp db (renamed from -Keep in T458: -Keep is compact's count)
    [int]$Keep = 20,         # T458 (#586): compact - how many recent Completed records stay on the board
    [int]$KeepCompleted = 20,  # T557 (#739): bounded report rendering cap (completed tasks)
    [int]$KeepMilestones = 20, # T557 (#739): bounded report rendering cap (milestones)
    [string]$Evidence,
    [switch]$Force,
    [switch]$Register,      # C002: add this project to the central engine registry
    [string]$Registry,      # C002: registry path override (default: <engine>/../state/projects.json)
    [switch]$Json,
    [switch]$Paused,
    [string]$Objective,
    [switch]$Dispatch,
    [switch]$DryRun,
    [switch]$StrictAutoDispatch,
    # FR-10 handoff contract (impl-done) + verifier identity (verify)
    [string]$Commands,
    [string]$Tests,
    [string]$Failures,
    [string]$Assumptions,
    [string]$VerifyNeeds,
    # T565 (issue #731): acceptance-criteria-to-artifact checklist - binds every
    # acceptance criterion of the task to the artifact/evidence proving it.
    # Format: ';' separated 'AC<index>=<artifact>' entries, e.g.
    #   'AC1=harness-tests.ps1 13/0;AC2=.harness/evidence/checkpoints/T001/manifest.json'
    # Validated fail closed at impl-done (see Get-AcceptanceChecklist).
    [string]$AcceptanceChecklist,
    # T566 (issue #735): machine-readable clean-base control verdict for a failure
    # classification (pre-existing / out-of-scope / flake / contention) declared in
    # -Failures. Inline verdict JSON or a path to the verdict JSON file produced by
    # the project's classify_failure tool. MANDATORY whenever -Failures carries a
    # classification claim (refused fail closed otherwise); validated + recorded on
    # the handoff + checkpoint manifest (see Get-FailureVerdict). Never auto-passes
    # anything - the failures stay documented for the independent verifier.
    [string]$FailureVerdict,
    [string]$By,
    # FR-09 telemetry (complete/verify tokens, event verb)
    [string]$Tokens,
    [string]$Usage,
    [string]$Type,
    [string]$Detail,
    # C003 engine update (issue #24)
    [string]$Source,
    [string]$TargetDir,
    [switch]$Check,
    [switch]$VerifyMirror,  # migrate: verify .harness\state.db against the legacy files (T325/#389; no writes)
    # I85C merge admission (issue #85 batch 2)
    [string]$Ref,             # diff reference label (branch name / diff id) - required by merge-admission;
                              # impl-done (I85E): optional explicit integration branch (resolved repo-wide,
                              # so a kept worktree branch resolves from the board's repo)
    [string]$Base,            # git base ref - diff derivation for merge-admission
    [string]$Head,            # git head ref - diff derivation for merge-admission
    [string]$RepairReason,    # merge-admission (T564/#727): MANDATORY documented reason
    [Alias('NoMergeProofReason','NoPr','NoMergeProof','NoPREscape','NoPrEscapeReason')]
    [string]$NoPrReason,      # T925 (#847): explicit no-PR escape reason for doc/audit tasks with no merge proof (complete)
                              # for the post-Verified missing-handoff repair path (never
                              # valid for unverified work; recorded + journalled on ACCEPT)
    # T032 (issue #84): tool-execution receipts (authoritative runtime evidence)
    [string]$ReceiptOps,      # add: expected tool operations (comma-separated;
                              #   each <name>[:verify][~artifact(|artifact)...]; :verify =
                              #   state-changing op needing an outcome-verification receipt)
    [string]$Op,              # receipt: operation name (absent = read/verdict mode)
    [string]$Expect,          # receipt: marker the evidence artifact must contain
                              #   (mechanical cross-check; requires -Evidence)
    # Issue #66 (D-013): GitHub issue -> board task-ID mapping validation (issue-map verb)
    [string]$Issues,
    [switch]$All,
    # T239 (issue #331): GitHub issue linkage on tasks + derived issue comments
    [int]$Issue = 0,
    [string]$IssueRepo,      # T361 (#442): repository the linked issue belongs to (scope-guard validation)
    [string]$Since = '',
    # T361 (issue #442): canonical harness source (project root, .harness dir,
    # tasks.json or 'owner/repo') for the task-scope isolation guard.
    [string]$CanonicalSource,
    # T500 (#645): deterministic single-session project-board owner lease.
    # T1208 (#1208): the lease is an IDLE TTL - it expires this many minutes
    # after the holder's LAST guarded board-state mutation (those renew the
    # heartbeat stamp atomically; journal/internal writes do not renew - see
    # T1192/D4); clamped to >= 1 minute.
    [string]$SessionID,       # caller session identity (owner lease + claim records)
    [string]$OwnerHost,       # host override (default: local machine name)
    [int]$OwnerTtlMinutes = 3, # owner-lease idle-TTL window in minutes (idle-stamp age; clamped >= 1)
    [string]$Action,          # owner subcommand: status|acquire|heartbeat|release|takeover
    # T449 (#558): issue-first enforcement (tracker config + auto-issue + sync --issues)
    [string]$IssueVisibility, # init: tracker visibility recorded in PROJECT.md (public|private|internal)
    [int]$IssueNumber = 0,    # add: alias for -Issue (explicit issue number)
    [switch]$AutoIssue,       # add: auto-create a GitHub issue when -Issue is not supplied
    # T1138 (#1148): issue-search-before-create dedup gate on add -AutoIssue.
    [switch]$ConfirmNewIssue, # add: explicit override when issue-search candidates match (requires existing -Reason)
    [int]$LinkExistingIssue = 0, # add: bind to a canonical existing issue instead of creating (no fail-closed refusal on match)
    [switch]$NoIssueCheck,    # add: explicit override - bypass the fail-closed "no tracker configured" refusal
    [switch]$SyncIssues,      # sync: reconcile board <-> issue tracker (create missing issues, report mismatches)
    [string]$GhExe = 'gh',    # gh CLI executable (test seam; override with a mock script in tests)
    # T538 (#705): GitHub = source of truth for claim/status; local tasks.json = mirror.
    [switch]$LocalOnlyClaim,  # claim: explicit offline/maintenance bypass (logs warning); NEVER default
    [switch]$SyncFromGitHub,   # claim/next/list: reconcile local mirror from GitHub before acting (or HARNESS_GH_AUTHORITATIVE=1)
    [string]$StateRoot = '',     # T563 (#674): per-suite/per-verifier isolated state root override (default: <Project>\.harness)
    [string]$OpenCodeBin = 'opencode',  # T1081 (#1057): opencode CLI seam for stop-all child-session interrupt (fail closed when unavailable)
    # T980 (issue #945): escape flag for the fail-closed linked-worktree board-write
    # guard. Board-mutating verbs refuse when -Project resolves to a linked git
    # worktree (.git is a `gitdir:` file pointer): .harness there is a stale mirror
    # that splits board state. Pass this switch only when that write is deliberate.
    [switch]$AllowLinkedWorktree
)

$ErrorActionPreference = 'Stop'
$script:HarnessVersion = 1        # state-schema version (tasks.json `version`; bumped only by migrations)
$script:EngineVersion = '2.3.0'   # engine version (C001): 2.x = hardening era (lock/pause/checkpoint/telemetry); 2.2 adds issue-map (issue #66, D-013); 2.2.1 = F008 (issue #90); 2.2.2 = I85 integration (issue #85); 2.2.3 = T032 (issue #84); 2.2.4 = T074 (issue #158) verifier independence; 2.2.5 = T076 (issue #168) depth-2 delegation + global active-agent budget; 2.2.6 = T564 (issue #727) merge-admission post-Verified handoff repair path; 2.2.7 = T565 (issue #731) acceptance-criteria-to-artifact checklist gate at impl-done; 2.2.8 = T566 (issue #735) failure-classification enforcement: clean-base verdict gate at impl-done + classified non-regression verify kinds; 2.2.9 = T569 (issue #748) default-on owner lease: session identity from -SessionID/$env:OPENCODE_SESSION_ID + auto-acquire/heartbeat on board mutation; 2.3.0 = T1193 (issue #1349) fail-soft GitHub issue close on complete + tools/issue-close-sweep.ps1 batch path
# T566 (issue #735): failure kinds that classify a verification failure as NOT
# caused by the task (non-regression). Engine contract (enforced, not prose):
# each requires -Evidence pointing at the documented clean-base control verdict
# (machine-readable classify_failure verdict JSON / control artifact); a
# classified stage verdict is recorded AS A FAIL (never auto-passed) WITHOUT
# failing the task or burning an attempt - the failure is recorded distinctly
# as a non-regression instead. An UNCLASSIFIED failure stays a regression
# (default fail path unchanged, fail closed).
$script:FailureClassKinds = @('pre-existing', 'flake', 'contention-suspect')
$script:AgentBudgetScript = Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tools\agent-budget.ps1'
# T1396 (#1408): board .harness/tasks.json maxParallel is the single source of
# truth for the concurrency cap, resolved through the shared resolver.
function Resolve-BoardMaxParallelScript {
    $candidates = @(
        (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tools\board-max-parallel.ps1'),
        (Join-Path $PSScriptRoot '..\..\factory-tools\tools\board-max-parallel.ps1'),
        (Join-Path (Split-Path -Parent $PSScriptRoot) 'board-max-parallel.ps1')
    )
    foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return [System.IO.Path]::GetFullPath($c) } }
    return $null
}
$script:BoardMaxParallelScript = Resolve-BoardMaxParallelScript
if (-not $script:BoardMaxParallelScript) { throw 'harness: required shared resolver not found: board-max-parallel.ps1' }
. $script:BoardMaxParallelScript
# T579 (#513): release duplicate-dispatch guard in-flight entry + slot on
# completion/failure/block/reap so the task is immediately redispatchable.
# T579 corrective (#513): robust repo-root resolution (source layout:
# <repo>/modules/factory-core/engine -> <repo>; installed single-file layout:
# <root>/orchestration/harness -> <root>). Never rely on a fragile single hop.
function Resolve-TaskCompleteGuardScript {
    # Module forwarder is the FIRST choice (installed layouts ship it); repo-root
    # tools\ is the fallback so a missing forwarder never silently disables release.
    $candidates = @(
        (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tools\task-complete-guard.ps1'),
        (Join-Path (Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent) 'tools\task-complete-guard.ps1'),
        (Join-Path (Split-Path -Parent $PSScriptRoot) 'task-complete-guard.ps1')
    )
    foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) { return [System.IO.Path]::GetFullPath($c) } }
    return $null
}
$script:TaskCompleteGuardScript = Resolve-TaskCompleteGuardScript
# T449 (#558): gh CLI seam (overridable for hermetic tests). Never call real gh in tests.
$script:GhExe = if ($GhExe) { $GhExe } else { 'gh' }
# T538 (#705): GitHub source-of-truth mode. Local board is a mirror/cache.
$script:LocalOnlyClaim = [bool]$LocalOnlyClaim
$script:SyncFromGitHub = [bool]$SyncFromGitHub -or ($env:HARNESS_GH_AUTHORITATIVE -eq '1')
# T980 (issue #945): linked-worktree board-write guard escape flag (script-scope copy).
$script:AllowLinkedWorktree = [bool]$AllowLinkedWorktree

# T569 (#748): default-on session identity resolution.
# -SessionID wins; $env:OPENCODE_SESSION_ID is the fallback so mutating verbs
# never run anonymously. The resolved identity is mirrored back into the
# script-scope $SessionID so every consumer (presence registry, claim records,
# cross-session claim guards) sees the SAME identity. No identity at all is
# allowed only for read/verdict paths; mutating verbs fail closed in
# Assert-HarnessOwnerForMutation with an actionable message.
# NOTE: the resolved identity MUST live under a DIFFERENT name
# ($script:CallerSessionID): script parameters already live in the script
# scope, so `$script:SessionID = ...` would alias and clobber the -SessionID
# parameter itself.
$script:CallerSessionID = ''
if (-not [string]::IsNullOrWhiteSpace($SessionID)) { $script:CallerSessionID = $SessionID.Trim() }
elseif (-not [string]::IsNullOrWhiteSpace([string]$env:OPENCODE_SESSION_ID)) { $script:CallerSessionID = ([string]$env:OPENCODE_SESSION_ID).Trim() }
if ([string]::IsNullOrWhiteSpace($SessionID)) { $SessionID = $script:CallerSessionID }

# T1208 (#1208): owner-presence idle-TTL window, resolved ONCE here into script
# scope (clamped >= 1) so every consumer - owner verbs, presence registration,
# claim liveness checks - sees the SAME window regardless of invocation mode
# (& / -File / dot-source). T1376 (#1376): the window is per-session PRESENCE
# liveness only (not exclusion): each session's entry expires OwnerTtlMinutes
# (default 3) after its LAST guarded write, so an idle session's entry is
# pruned and its in-flight tasks are no longer considered live.
# Guarded verbs: add/claim/start/impl-done/doc-fix/verify/verify-batch/complete/
# fail/reopen/reassign/block/unblock/pause/resume/retitle/link-issue (inside
# their functions) plus sync/sync-from-github (dispatcher cases) and
# merge-admission/restore/reap (function/dispatcher guards, T1192/D4).
# Journal/internal writes deliberately do NOT renew - they never mutate board
# state: event (journal-only telemetry), receipt (journal-first evidence
# store), checkpoint (manifest artifact), report (derived REPORT.md), and the
# read-only paths (list/next/claims-check/auto-dispatch forwarder).
# Takeover policy unchanged (D-248): a live entry is never force-handed off;
# idle expiry is the only path.
# T1192/D2: THIS is the single clamp point - the sub-1 warning fires here. The
# former duplicate clamp inside Invoke-OwnerCommand was dead code because this
# script-scope variable is already clamped by the time any verb runs.
if ([int]$OwnerTtlMinutes -lt 1) {
    Write-Warning "OwnerTtlMinutes=$OwnerTtlMinutes is invalid; clamped to 1 minute."
}
$script:OwnerTtlMinutes = [Math]::Max(1, [int]$OwnerTtlMinutes)

# ---------------------------------------------------------------- utilities

function Resolve-HarnessDir {
    param([string]$ProjectPath)
    if (-not (Test-Path $ProjectPath)) { throw "Project path not found: $ProjectPath" }
    $item = Get-Item $ProjectPath
    if (-not $item.PSIsContainer) { throw "Project path is not a directory: $ProjectPath" }
    # T563 (#674): -StateRoot overrides the mutable harness state directory for
    # this process, isolating tasks.json / journal.jsonl / owner.json / state.lock
    # (and derived pause/evidence paths) from concurrent verifiers/suites.
    if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
        return ([System.IO.Path]::GetFullPath($StateRoot))
    }
    return (Join-Path $item.FullName '.harness')
}

# ------------------------------------------------ T980 (#945) linked-worktree guard

function Test-LinkedGitWorktree {
    # T980 (issue #945): a linked git worktree has a `.git` FILE containing a
    # `gitdir:` pointer (the primary checkout has a `.git` DIRECTORY). Pure
    # filesystem probe: deterministic, no git subprocess.
    param([string]$ProjectPath)
    if ([string]::IsNullOrWhiteSpace($ProjectPath)) { return $false }
    $root = $null
    try { $root = (Get-Item -LiteralPath $ProjectPath -ErrorAction Stop).FullName } catch { return $false }
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return $false }
    $dotGit = Join-Path $root '.git'
    if (-not (Test-Path -LiteralPath $dotGit -PathType Leaf)) { return $false }
    $raw = ''
    try { $raw = Get-Content -LiteralPath $dotGit -Raw -ErrorAction Stop } catch { return $false }
    if ($null -eq $raw) { return $false }
    return [bool]($raw -match '(?im)^\s*gitdir:\s*\S')
}

function Get-LinkedWorktreePrimaryCheckout {
    # T980 (issue #945): best-effort primary-checkout hint from the `.git`
    # gitdir pointer (`<primary>/.git/worktrees/<name>`). Returns $null when the
    # pointer does not have the standard linked-worktree shape.
    param([string]$ProjectPath)
    $root = $null
    try { $root = (Get-Item -LiteralPath $ProjectPath -ErrorAction Stop).FullName } catch { return $null }
    $dotGit = Join-Path $root '.git'
    if (-not (Test-Path -LiteralPath $dotGit -PathType Leaf)) { return $null }
    $raw = ''
    try { $raw = Get-Content -LiteralPath $dotGit -Raw -ErrorAction Stop } catch { return $null }
    if ($null -eq $raw) { return $null }
    $m = [regex]::Match($raw, '(?im)^\s*gitdir:\s*(.+?)\s*$')
    if (-not $m.Success) { return $null }
    $gitDir = $m.Groups[1].Value.Trim()
    if (-not [System.IO.Path]::IsPathRooted($gitDir)) {
        try { $gitDir = [System.IO.Path]::GetFullPath((Join-Path $root $gitDir)) } catch { return $null }
    }
    $m2 = [regex]::Match($gitDir, '^(.*)[\\/]\.git[\\/]worktrees[\\/][^\\/]+[\\/]?$')
    if (-not $m2.Success) { return $null }
    $primary = $m2.Groups[1].Value
    if (-not $primary) { return $null }
    return $primary
}

function Test-HarnessBoardMutatingCommand {
    # T980 (issue #945): which invocations mutate board state and therefore must
    # not silently target a linked-worktree `.harness` mirror. Read-only verbs
    # (list/next/stats/digest/report/issue-map/issue-comments/claims-check/help),
    # `owner -Action status` and read-only `migrate` modes (-Check/-VerifyMirror)
    # stay allowed; global-pause/play write global state outside the project board.
    param([string]$CommandName, [string]$OwnerAction = '', [switch]$CheckMode, [switch]$VerifyMirrorMode)
    if ([string]::IsNullOrWhiteSpace($CommandName)) { return $false }
    $cmd = $CommandName.Trim().ToLowerInvariant()
    if ($cmd -eq 'owner') {
        $act = if ([string]::IsNullOrWhiteSpace($OwnerAction)) { 'status' } else { $OwnerAction.Trim().ToLowerInvariant() }
        return ($act -ne 'status')
    }
    if ($cmd -eq 'migrate') { return (-not ($CheckMode -or $VerifyMirrorMode)) }
    return ($cmd -in @(
        'init', 'add', 'sync', 'sync-from-github', 'claim', 'start', 'impl-done', 'doc-fix',
        'verify', 'verify-batch', 'complete', 'auto-dispatch', 'fail', 'reopen', 'reassign',
        'block', 'unblock', 'pause', 'resume', 'retitle', 'link-issue', 'checkpoint', 'event',
        'receipt', 'merge-admission', 'restore', 'reap', 'state-index', 'compact'
    ))
}

function Assert-LinkedWorktreeWriteAllowed {
    # T980 (issue #945): fail-closed board-write guard. A linked git worktree
    # carries its own `.harness/` copy (e.g. the origin-main mirror used for
    # dispatch-gate cwd resolution); a board mutation targeting it would write a
    # stale mirror and silently split board state. Refuse unless the caller
    # explicitly opts in with -AllowLinkedWorktree.
    param([string]$ProjectPath, [string]$Operation)
    if ($script:AllowLinkedWorktree) { return }
    if (-not (Test-LinkedGitWorktree -ProjectPath $ProjectPath)) { return }
    $resolved = $ProjectPath
    try { $resolved = (Get-Item -LiteralPath $ProjectPath).FullName } catch { }
    $primary = Get-LinkedWorktreePrimaryCheckout -ProjectPath $ProjectPath
    $primaryHint = 'the primary checkout (its .git is a directory, e.g. C:\op\oc-factory-whip or the F: junction)'
    if ($primary) { $primaryHint = "the primary checkout '$primary'" }
    throw "LINKED-WORKTREE REFUSED: cannot ${Operation}: -Project '$resolved' is a linked git worktree (its .git is a 'gitdir:' file pointer), so .harness there is a stale mirror that would split board state. Run against $primaryHint instead, or pass -AllowLinkedWorktree to deliberately write the linked-worktree mirror."
}

function Get-StatePath { param([string]$HarnessDir) Join-Path $HarnessDir 'tasks.json' }
function Get-JournalPath { param([string]$HarnessDir) Join-Path $HarnessDir 'journal.jsonl' }
function Get-OwnerPath { param([string]$HarnessDir) Join-Path $HarnessDir 'owner.json' }

function Get-UtcNowDateTime {
    # T1158 (issue #1297): timezone-immune UTC now as a Kind=Utc DateTime.
    # Sources [DateTimeOffset]::UtcNow directly. Get-Date inherits the HOST
    # timezone, so a corrupt tzdata registry shifted the legacy Get-Date +
    # ToUniversalTime() stamp away from true UTC and made fresh leases read as
    # stale to the [DateTimeOffset]::UtcNow-based readers (NO-OWNER refusals).
    # Never use Get-Date as a UTC source; use this helper instead.
    return [DateTimeOffset]::UtcNow.UtcDateTime
}

function Get-UtcNowStamp {
    # T1158 (issue #1297): timezone-immune UTC now as an ISO-8601 string.
    # Formats via .UtcDateTime so the wire format keeps the round-trip 'Z'
    # suffix (byte-identical to the legacy Get-Date + ToUniversalTime() writer
    # on a healthy host). +00:00 offsets are deliberately NOT used: PS7
    # ConvertFrom-Json materialises them as Kind=Local DateTimes, which would
    # reintroduce a host-tz-dependent read path.
    param([string]$Format = 'o')
    return [DateTimeOffset]::UtcNow.UtcDateTime.ToString($Format, [System.Globalization.CultureInfo]::InvariantCulture)
}

function Resolve-OwnerHost {
    param([string]$ExplicitHost)
    if (-not [string]::IsNullOrWhiteSpace($ExplicitHost)) { return $ExplicitHost.Trim() }
    return [System.Environment]::MachineName
}

function ConvertTo-OwnerIsoString {
    # T1376 (#1376): normalize any stored timestamp value into the canonical
    # round-trip AT UTC 'Z' wire format (same as Get-UtcNowStamp): PS7's
    # ConvertFrom-Json materializes Z strings as Kind=Utc DateTimes, whereas
    # '+00:00' offsets come back Kind=Local (T1158) and would make identical
    # instants compare unequal across read/write round trips.
    param($Value)
    if ($null -eq $Value) { return '' }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    if ($Value -is [DateTimeOffset]) {
        return $Value.UtcDateTime.ToString('o', $inv)
    }
    if ($Value -is [DateTime]) {
        $d = $Value
        if ($d.Kind -eq [System.DateTimeKind]::Unspecified) { $d = [System.DateTime]::SpecifyKind($d, [System.DateTimeKind]::Utc) }
        elseif ($d.Kind -eq [System.DateTimeKind]::Local) { $d = $d.ToUniversalTime() }
        return $d.ToString('o', $inv)
    }
    $s = [string]$Value
    if ([string]::IsNullOrWhiteSpace($s)) { return '' }
    $dto = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($s, $inv, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$dto)) {
        return $dto.UtcDateTime.ToString('o', $inv)
    }
    return $s
}

function Read-OwnerState {
    param([string]$HarnessDir)
    $path = Get-OwnerPath $HarnessDir
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    $raw = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    try {
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
    } catch {
        throw "Owner lease file is corrupt/unreadable: $path. Refusing to guess ownership (fail closed). $($_.Exception.Message)"
    }
    if ($null -eq $obj) { return $null }
    # Normalize PS7 DateTime parsing of ISO strings back to stable ISO strings.
    foreach ($k in @('acquiredAt','heartbeatAt')) {
        $p = $obj.PSObject.Properties[$k]
        if ($null -ne $p) { $p.Value = ConvertTo-OwnerIsoString $p.Value }
    }
    return $obj
}

function Write-OwnerState {
    param([string]$HarnessDir, $OwnerObj)
    $path = Get-OwnerPath $HarnessDir
    $json = $OwnerObj | ConvertTo-Json -Depth 6
    $tmp = "$path.tmp-$PID-$([guid]::NewGuid().ToString('N'))"
    try {
        [System.IO.File]::WriteAllText($tmp, $json + [Environment]::NewLine, [System.Text.UTF8Encoding]::new($false))
        # Windows PowerShell 5.1 (.NET Framework) has no 3-argument File.Move
        # overload; use File.Replace for the atomic overwrite there (T569: every
        # board mutation now writes the lease, so this must work under PS5.1).
        if ($PSVersionTable.PSVersion.Major -ge 6) {
            [System.IO.File]::Move($tmp, $path, $true)
        }
        elseif (Test-Path -LiteralPath $path) {
            $bak = "$path.bak-$PID"
            try { [System.IO.File]::Replace($tmp, $path, $bak) }
            finally { if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue } }
        }
        else {
            [System.IO.File]::Move($tmp, $path)
        }
    }
    finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Remove-OwnerState {
    param([string]$HarnessDir)
    $path = Get-OwnerPath $HarnessDir
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
}

function Get-OwnerField {
    param($OwnerObj, [string]$Name)
    if ($null -eq $OwnerObj) { return $null }
    if ($OwnerObj -is [System.Collections.IDictionary]) {
        if ($OwnerObj.Contains($Name)) { return $OwnerObj[$Name] }
        return $null
    }
    $p = $OwnerObj.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function Test-OwnerPidAlive {
    param([int]$OwnerPid)
    if ($OwnerPid -le 0) { return $false }
    $p = Get-Process -Id $OwnerPid -ErrorAction SilentlyContinue
    return $null -ne $p
}

function Get-OwnerStaleness {
    # Returns @{ stale=[bool]; reason=[string]; idleMinutes=[double|$null] }.
    # T1208 (#1208): IDLE TTL - "stale" means the holder's last harness write
    # (heartbeatAt, the idle stamp) is older than the window. Every GUARDED
    # board-state mutation renews the stamp atomically (journal/internal writes
    # do not renew - T1192/D4), so an idle holder expires automatically and
    # the next mutation by any session auto-acquires (D-248 unchanged: a LIVE
    # lease is never force-handed off; idle expiry is the only takeover path).
    param($OwnerObj, [int]$TtlMinutes = 3)
    if ($null -eq $OwnerObj) { return @{ stale = $true; reason = 'no-owner'; idleMinutes = $null } }
    $ownerPid = 0
    try { $ownerPid = [int](Get-OwnerField $OwnerObj 'pid') } catch { $ownerPid = 0 }
    $heartbeatAt = [string](Get-OwnerField $OwnerObj 'heartbeatAt')
    $hbAgeMin = $null
    if (-not [string]::IsNullOrWhiteSpace($heartbeatAt)) {
        try {
            $hb = [DateTimeOffset]::Parse($heartbeatAt)
            $hbAgeMin = ([DateTimeOffset]::UtcNow - $hb).TotalMinutes
        } catch { $hbAgeMin = $null }
    }
    # pid<=0 means not tracked (CLI default) - heartbeat TTL is the liveness signal.
    if ($ownerPid -gt 0) {
        $pidAlive = Test-OwnerPidAlive -OwnerPid $ownerPid
        if (-not $pidAlive) {
            return @{ stale = $true; reason = "owner PID $ownerPid is not alive (stale)"; idleMinutes = $hbAgeMin }
        }
    }
    if ($null -eq $hbAgeMin) {
        return @{ stale = $true; reason = 'owner heartbeat is missing or unparseable'; idleMinutes = $null }
    }
    if ($hbAgeMin -gt $TtlMinutes) {
        $age = [Math]::Round($hbAgeMin, 2)
        return @{ stale = $true; reason = "owner heartbeat is idle-stale (${age}m since last harness write > ${TtlMinutes}m idle TTL)"; idleMinutes = $hbAgeMin }
    }
    $idle = [Math]::Round($hbAgeMin, 2)
    return @{ stale = $false; reason = "owner is live (idle ${idle}m <= ${TtlMinutes}m idle TTL)"; idleMinutes = $hbAgeMin }
}

function Format-OwnerLabel {
    param($OwnerObj)
    if ($null -eq $OwnerObj) { return '(none)' }
    $sid = [string](Get-OwnerField $OwnerObj 'sessionID')
    $ownerHost = [string](Get-OwnerField $OwnerObj 'host')
    $ownerPid = [string](Get-OwnerField $OwnerObj 'pid')
    $hb = [string](Get-OwnerField $OwnerObj 'heartbeatAt')
    return "sessionID='$sid' host='$ownerHost' pid='$ownerPid' heartbeatAt='$hb'"
}

function New-OwnerSessionEntry {
    # T1376 (#1376): one per-session presence record.
    param([string]$SessionID, [string]$HostName, [int]$OwnerPid = 0, [string]$AcquiredAt = '', [string]$HeartbeatAt = '')
    return [ordered]@{
        sessionID   = $SessionID
        host        = $HostName
        pid         = $OwnerPid
        acquiredAt  = $AcquiredAt
        heartbeatAt = $HeartbeatAt
    }
}

function Get-OwnerSessions {
    # T1376 (#1376): owner.json -> per-session presence map (sessionID -> entry).
    # Reads the v2 presence registry ({version:2, sessions:{sid:{...}}}) and
    # normalizes the LEGACY single-owner schema (top-level sessionID/host/pid/
    # acquiredAt/heartbeatAt) into the same map so old files stay readable.
    param($OwnerObj)
    $map = [ordered]@{}
    if ($null -eq $OwnerObj) { return $map }
    $sessionsProp = $OwnerObj.PSObject.Properties['sessions']
    if ($null -ne $sessionsProp -and $null -ne $sessionsProp.Value) {
        foreach ($p in $sessionsProp.Value.PSObject.Properties) {
            $e = $p.Value
            if ($null -eq $e) { continue }
            $eSid = [string](Get-OwnerField $e 'sessionID')
            if ([string]::IsNullOrWhiteSpace($eSid)) { $eSid = [string]$p.Name }
            if ([string]::IsNullOrWhiteSpace($eSid)) { continue }
            $ePid = 0
            try { $ePid = [int](Get-OwnerField $e 'pid') } catch { $ePid = 0 }
            $entry = New-OwnerSessionEntry -SessionID $eSid.Trim() -HostName ([string](Get-OwnerField $e 'host')) -OwnerPid $ePid `
                -AcquiredAt (ConvertTo-OwnerIsoString (Get-OwnerField $e 'acquiredAt')) -HeartbeatAt (ConvertTo-OwnerIsoString (Get-OwnerField $e 'heartbeatAt'))
            $map[$eSid.Trim()] = $entry
        }
    }
    if ($map.Count -eq 0) {
        # Legacy single-owner schema: the top-level record is the one session.
        $sid = [string](Get-OwnerField $OwnerObj 'sessionID')
        if (-not [string]::IsNullOrWhiteSpace($sid)) {
            $p0 = 0
            try { $p0 = [int](Get-OwnerField $OwnerObj 'pid') } catch { $p0 = 0 }
            $entry = New-OwnerSessionEntry -SessionID $sid.Trim() -HostName ([string](Get-OwnerField $OwnerObj 'host')) -OwnerPid $p0 `
                -AcquiredAt (ConvertTo-OwnerIsoString (Get-OwnerField $OwnerObj 'acquiredAt')) -HeartbeatAt (ConvertTo-OwnerIsoString (Get-OwnerField $OwnerObj 'heartbeatAt'))
            $map[$sid.Trim()] = $entry
        }
    }
    return $map
}

function Build-OwnerRegistry {
    # T1376 (#1376): serialise a session presence map as the v2 registry plus
    # LEGACY top-level mirror fields (most-recently-heartbeated entry) so
    # single-owner readers keep working. Empty map -> $null (no presence file).
    param($SessionMap)
    if ($null -eq $SessionMap -or $SessionMap.Count -eq 0) { return $null }
    $mirror = $null
    $mirrorTs = $null
    foreach ($k in $SessionMap.Keys) {
        $e = $SessionMap[$k]
        if ($null -eq $mirror) { $mirror = $e; continue }
        try {
            $ts = [DateTimeOffset]::Parse([string]$e.heartbeatAt)
            if ($null -eq $mirrorTs) { $mirrorTs = [DateTimeOffset]::Parse([string]$mirror.heartbeatAt) }
            if ($ts -gt $mirrorTs) { $mirror = $e; $mirrorTs = $ts }
        } catch { }
    }
    $obj = [ordered]@{
        version     = 2
        sessionID   = [string]$mirror.sessionID
        host        = [string]$mirror.host
        pid         = [int]$mirror.pid
        acquiredAt  = [string]$mirror.acquiredAt
        heartbeatAt = [string]$mirror.heartbeatAt
        sessions    = [ordered]@{}
    }
    foreach ($k in $SessionMap.Keys) {
        $e = $SessionMap[$k]
        $obj.sessions[$k] = [ordered]@{
            sessionID   = [string]$e.sessionID
            host        = [string]$e.host
            pid         = [int]$e.pid
            acquiredAt  = [string]$e.acquiredAt
            heartbeatAt = [string]$e.heartbeatAt
        }
    }
    return $obj
}

function Test-OwnerSessionLive {
    # T1376 (#1376): presence liveness only (idle TTL / dead pid), never exclusion.
    param($Entry, [int]$TtlMinutes = 3)
    if ($null -eq $Entry) { return $false }
    $st = Get-OwnerStaleness -OwnerObj $Entry -TtlMinutes $TtlMinutes
    return (-not $st.stale)
}

function Invoke-OwnerPresenceRegister {
    # T1376 (#1376): task-scoped concurrency - owner.json is a multi-session
    # PRESENCE registry. Every guarded mutation registers/heartbeats the caller's
    # own entry (pruning idle-stale/dead entries) and NEVER refuses because
    # another session is present: real conflicts are caught per task (in-flight
    # ownership + file-overlap checks) and per board-global verb (cooperative
    # lock). D-248: a live entry is never removed or stolen; entries expire only
    # by idle TTL / dead pid. Runs under the dispatcher's single-writer lock.
    param([string]$HarnessDir, [string]$SessionID, [string]$Operation)
    $sid = $SessionID.Trim()
    $owner = Read-OwnerState -HarnessDir $HarnessDir
    $ttl = $script:OwnerTtlMinutes
    $now = Get-UtcNowStamp
    $hostName = Resolve-OwnerHost -ExplicitHost $script:OwnerHost
    $sessions = Get-OwnerSessions -OwnerObj $owner
    foreach ($k in @($sessions.Keys)) {
        if (-not (Test-OwnerSessionLive -Entry $sessions[$k] -TtlMinutes $ttl)) { $sessions.Remove($k) }
    }
    $existing = if ($sessions.Contains($sid)) { $sessions[$sid] } else { $null }
    $acquiredAt = $now
    if ($null -ne $existing -and -not [string]::IsNullOrWhiteSpace([string](Get-OwnerField $existing 'acquiredAt'))) {
        $acquiredAt = [string](Get-OwnerField $existing 'acquiredAt')
    }
    $ownerPid = if ($WorkerPid -gt 0) { [int]$WorkerPid } else { 0 }
    $sessions[$sid] = New-OwnerSessionEntry -SessionID $sid -HostName $hostName -OwnerPid $ownerPid -AcquiredAt $acquiredAt -HeartbeatAt $now
    Write-OwnerState -HarnessDir $HarnessDir -OwnerObj (Build-OwnerRegistry -SessionMap $sessions)
    if ($null -eq $existing) {
        Write-Journal $HarnessDir 'owner-acquire' '' "sessionID='$sid' host='$hostName' pid=$PID op='$Operation' source=auto presence=true"
    }
}

function Assert-HarnessOwnerForMutation {
    # T569 (#748) identity gate + T1376 (#1376) task-scoped concurrency.
    # 1. Resolve caller identity from -SessionID / $env:OPENCODE_SESSION_ID (done
    #    at script start into $script:CallerSessionID).
    # 2. Fail closed with an actionable message when identity is unresolvable.
    # 3. Register/heartbeat the caller's per-session presence entry - liveness
    #    only, NOT whole-board exclusion (no OWNER-CONFLICT here). Per-task
    #    in-flight ownership (Claim-Task), file-overlap conflict checks
    #    (Test-FileConflict), and the board-global cooperative lock enforce real
    #    conflicts.
    # Runs under the dispatcher's single-writer state lock.
    param([string]$HarnessDir, [string]$Operation)
    $sid = $script:CallerSessionID
    if ([string]::IsNullOrWhiteSpace($sid)) {
        throw "OWNER-LEASE REQUIRED: cannot ${Operation} without session identity (no -SessionID and no OPENCODE_SESSION_ID env). Set OPENCODE_SESSION_ID (or pass -SessionID <id>); the engine then auto-registers session presence in .harness/owner.json and heartbeats it on every mutation."
    }
    Invoke-OwnerPresenceRegister -HarnessDir $HarnessDir -SessionID $sid -Operation $Operation
}

function Convert-JsonToHashtable {
    # PS 5.1 fallback: ConvertFrom-Json -AsHashtable does not exist before PS 6.
    # Recursively converts PSCustomObject / Object[] into mutable hashtables so
    # the engine's mutation code behaves identically on both editions.
    # PS 7+ never calls this (Read-State uses -AsHashtable there).
    param($Obj)
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [System.Management.Automation.PSCustomObject]) {
        $h = [ordered]@{}
        foreach ($prop in $Obj.PSObject.Properties) { $h[$prop.Name] = Convert-JsonToHashtable $prop.Value }
        return $h
    }
    if ($Obj -is [object[]]) {
        $arr = @()
        foreach ($item in $Obj) { $arr += ,(Convert-JsonToHashtable $item) }
        return ,$arr
    }
    return $Obj
}

function Read-State {
    # -ReadOnly (PR #71 review fix, issue #66): genuinely non-mutating board read
    # for read-only verbs (issue-map). Parse + version gate + schema validation are
    # IDENTICAL to the default path; the only difference is the corrupt/schema-invalid
    # branch: instead of the journal-derived rebuild (backup write + state rebuild),
    # it THROWS a clear error and writes nothing.
    param([string]$HarnessDir, [switch]$ReadOnly)
    $p = Get-StatePath $HarnessDir
    if (-not (Test-Path $p)) { throw "Harness not initialized in '$HarnessDir'. Run: harness.ps1 init -Project <path>" }
    $raw = Get-Content $p -Raw -Encoding UTF8
    # -AsHashtable: mutable plain hashtables (PSCustomObject from ConvertFrom-Json
    # rejects new property assignment; the engine mutates task records heavily).
    $state = $null
    $corrupt = $null
    try {
        if ($PSVersionTable.PSVersion.Major -ge 6) { $state = ($raw | ConvertFrom-Json -AsHashtable) }
        else { $state = (Convert-JsonToHashtable ($raw | ConvertFrom-Json)) }
    }
    catch { $corrupt = "unparseable JSON: $($_.Exception.Message)" }
    if (-not $corrupt) {
        # C001 (audit F4 fix): the state-schema version is written but was never validated.
        # A board written by a NEWER engine must not be silently read/written by an OLDER one.
        # IMP-005 ordering: the version gate runs FIRST - a too-new board is refused outright
        # and never rebuilt; only corrupt/schema-invalid snapshots of a COMPATIBLE version
        # take the journal-derived rebuild path below.
        $sv = 0
        if ($state.version -and [int]::TryParse("$($state.version)", [ref]$sv) -and $sv -gt [int]$script:HarnessVersion) {
            throw "State schema v$sv is NEWER than engine-supported v$($script:HarnessVersion): this engine is too old for this board. Upgrade the engine (newer checkout); breaking schema changes require migration. Refusing to read/write."
        }
        $schemaErr = Test-StateSchema $state
        if (-not $schemaErr) { return $state }
        $corrupt = "schema violation: $schemaErr"
    }
    # Unparseable or schema-invalid snapshot -> journal-derived rebuild (IMP-005).
    # The journal is the ultimate authority: every event is replayed in order and
    # the full snapshot is reconstructed. The corrupt snapshot is preserved as a
    # tasks.json.corrupt-<timestamp> backup; the rebuild is atomic and idempotent.
    # EXCEPTION: -ReadOnly verbs (issue-map) must never repair/rebuild/modify -
    # they fail safe with a clear error instead (PR #71 review, issue #66).
    if ($ReadOnly) {
        throw "tasks.json is $corrupt; a -ReadOnly read refuses to repair, rebuild, or modify board state (no journal replay, no backup write). Restore tasks.json from backup, or run a state-changing command to trigger the journal-derived rebuild, then re-run."
    }
    return (Repair-StateFromJournal -HarnessDir $HarnessDir -CorruptReason $corrupt)
}

function Test-StateSchema {
    # Returns $null when the parsed state satisfies the engine schema; otherwise
    # a human-readable reason (the trigger for a journal-derived rebuild).
    param($State)
    if (-not ($State -is [System.Collections.IDictionary])) { return 'top level is not a JSON object' }
    if (-not $State.Contains('version')) { return 'missing required field: version' }
    if (-not $State.Contains('project')) { return 'missing required field: project' }
    if (-not $State.Contains('maxParallel')) { return 'missing required field: maxParallel' }
    if (-not $State.Contains('tasks')) { return 'missing required field: tasks' }
    $tasks = $State['tasks']
    if (-not ($tasks -is [System.Array])) { return "'tasks' is not a JSON array" }
    $known = @('Pending', 'Ready', 'Assigned', 'InProgress', 'AwaitingVerification', 'Verified', 'Completed', 'Blocked', 'Failed')
    $idx = 0
    foreach ($t in $tasks) {
        $idx++
        if (-not ($t -is [System.Collections.IDictionary])) { return "task #$idx is not a JSON object" }
        if (-not $t.Contains('id') -or -not $t['id']) { return "task #$idx is missing 'id'" }
        foreach ($k in @('title', 'status')) {
            if (-not $t.Contains($k)) { return "task '$($t['id'])' is missing required field '$k'" }
        }
        if ($t['title'] -isnot [string]) { return "task '$($t['id'])' field 'title' is not a string" }
        if ($t['status'] -isnot [string] -or $t['status'] -notin $known) { return "task '$($t['id'])' has invalid status '$($t['status'])'" }
        foreach ($k in @('attempts', 'priority', 'maxAttempts')) {
            if (-not $t.Contains($k)) { return "task '$($t['id'])' is missing required field '$k'" }
            $n = 0
            if (-not [int]::TryParse([string]$t[$k], [ref]$n)) { return "task '$($t['id'])' field '$k' is not an integer" }
        }
        foreach ($k in @('deps', 'files', 'verify', 'verification', 'deliverables')) {
            if (-not $t.Contains($k)) { return "task '$($t['id'])' is missing required field '$k'" }
            if (-not ($t[$k] -is [System.Array])) { return "task '$($t['id'])' field '$k' is not a JSON array" }
        }
        # T1286 (#1286): issue/issueRepo must be scalars. A JSON array here
        # (e.g. a hand-edited "issue": [26]) deserializes to System.Object[],
        # passes every check above, and reaches the raw [int] casts in
        # Sync-Issues/Link-Issue, crashing with #1286's bare conversion error.
        # Reject non-scalar values so the snapshot takes the journal-derived
        # rebuild path (IMP-005) instead; the reason names the task, the field
        # and the required shape (same style as the integer checks above).
        foreach ($k in @('issue', 'issueRepo')) {
            if (-not $t.Contains($k)) { continue }
            $v = $t[$k]
            if ($null -eq $v) { continue }
            if ($k -eq 'issueRepo') {
                if ($v -isnot [string]) {
                    $got = if ($v -is [System.Array]) { 'Object[]' } else { $v.GetType().Name }
                    return "task '$($t['id'])' field 'issueRepo' is not a scalar string (got $got); required shape: string or null"
                }
                continue
            }
            $isScalarInt = ($v -is [int]) -or ($v -is [long]) -or ($v -is [string])
            $n = 0
            if (-not $isScalarInt -or -not [int]::TryParse([string]$v, [ref]$n)) {
                $got = if ($v -is [System.Array]) { 'Object[]' } else { $v.GetType().Name }
                return "task '$($t['id'])' field 'issue' is not a scalar integer (got $got); required shape: integer or null"
            }
        }
    }
    return $null
}

function New-RebuiltTask {
    # Reconstructs a task record from a journal 'add' event detail.
    # Full format (since IMP-005): title='..' deps=[..] files=[..] verify=[..]
    #   agent=.. priority=.. desc='..' outcome='..' accept='..'
    #   [ receiptOps=[..] ]   (T032/#84: optional trailing group - expected tool
    #                          operations; absent on pre-2.1.6 tasks)
    #   [ correctiveOf=ID ]   (T236/#328: corrective link, NO hard dep edge)
    #   [ taskKind=KIND ]     (T236/#328: task kind preset, e.g. doc-only)
    #   [ issue=#N ]          (T239/#331: linked GitHub issue number)
    #   [ issueRepo=owner/repo ] (T449/#558: tracker repo the issue belongs to)
    # Legacy format (pre-IMP-005): title='..' deps=[..] files=[..] verify=[..]
    #   (agent/priority/desc/outcome/accept fall back to the engine defaults).
    param([string]$Id, [string]$Detail, [string]$At)
    $full = [regex]::Match($Detail, "^title='(.*)' deps=\[(.*?)\] files=\[(.*?)\] verify=\[(.*?)\] agent=(\S+) priority=(\d+) desc='(.*)' outcome='(.*)' accept='(.*?)'(?: receiptOps=\[(.*?)\])?(?: correctiveOf=(\S+))?(?: taskKind=(\S+))?(?: issue=#(\d+))?(?: issueRepo=(\S+))?$")
    if ($full.Success) {
        $agent = $full.Groups[5].Value
        $priority = [int]$full.Groups[6].Value
        $desc = $full.Groups[7].Value
        $outcome = $full.Groups[8].Value
        $accept = $full.Groups[9].Value
    }
    else {
        $legacy = [regex]::Match($Detail, "^title='(.*)' deps=\[(.*?)\] files=\[(.*?)\] verify=\[(.*?)\]$")
        if (-not $legacy.Success) { throw "Recovery refused: unparseable 'add' journal event detail for '$Id': $Detail" }
        $full = $legacy
        $agent = 'implementer'
        $priority = 5
        $desc = ''
        $outcome = ''
        $accept = ''
    }
    $title = $full.Groups[1].Value
    $deps = @()
    if ($full.Groups[2].Value) { $deps = @($full.Groups[2].Value -split ',') }
    $files = @()
    if ($full.Groups[3].Value) { $files = @($full.Groups[3].Value -split ',') }
    $verify = @()
    if ($full.Groups[4].Value) { $verify = @($full.Groups[4].Value -split ',' | ForEach-Object { [int]$_ }) }
    # T032 (issue #84): receipt operations ride on the add event (optional group
    # 10 on the full format; the legacy format predates them).
    $receiptOps = @()
    if ($full.Groups.Count -ge 11 -and $full.Groups[10].Value) {
        $receiptOps = @($full.Groups[10].Value -split ',')
    }
    # T236 (#328): corrective link and task kind (optional trailing groups).
    $correctiveOf = $null
    $taskKind = $null
    if ($full.Groups.Count -ge 12 -and $full.Groups[11].Value) { $correctiveOf = $full.Groups[11].Value }
    if ($full.Groups.Count -ge 13 -and $full.Groups[12].Value) { $taskKind = $full.Groups[12].Value }
    # T239 (#331): linked GitHub issue number (optional trailing group).
    $issue = $null
    if ($full.Groups.Count -ge 14 -and $full.Groups[13].Value) { $issue = [int]$full.Groups[13].Value }
    # T449 (#558): linked issue repo (optional trailing group).
    $issueRepo = $null
    if ($full.Groups.Count -ge 15 -and $full.Groups[14].Value) { $issueRepo = $full.Groups[14].Value }
    return [ordered]@{
        id           = $Id
        title        = $title
        description  = $desc
        outcome      = $outcome
        accept       = $accept
        agent        = $agent
        deps         = $deps
        priority     = $priority
        status       = 'Pending'
        files        = $files
        verify       = $verify
        attempts     = 0
        maxAttempts  = 3
        verification = @()
        handoff      = $null
        usage        = $null
        deliverables = @()
        blockReason  = $null
        paused       = $false
        notes        = $null
        receiptOps   = $receiptOps   # T032 (issue #84)
        correctiveOf = $correctiveOf # T236 (#328): corrective link (no hard dep edge)
        taskKind     = $taskKind     # T236 (#328): task kind preset (e.g. doc-only)
        issue        = $issue        # T239 (#331): linked GitHub issue number (null = none)
        issueRepo    = $issueRepo    # T449 (#558): tracker repo the issue belongs to (null = none/legacy)
        sessionID    = $null         # T500 (#645): claiming session identity (null on legacy records)
        host         = $null         # T500 (#645): claiming host (null on legacy records)
        createdAt    = $At
        updatedAt    = $At
    }
}

function Add-RebuiltVerifyRecord {
    # Mirrors Record-Verify's replace-on-rerun semantics: any previous record
    # for the stage is removed, the new record is appended. FR-10 verifier
    # identity (by) and FR-09 token telemetry (usage) are restored from the
    # journal detail so the rebuilt record matches the live record shape.
    # T566 (issue #735): -Kind restores a non-regression classification kind on
    # the rebuilt record (classification kinds only - default live records carry
    # no kind, so an empty/default Kind keeps the record shape unchanged).
    param($Task, [int]$Stage, [string]$Result, [string]$Note, [string]$Evidence, [string]$By, [string]$Tokens, [string]$At, [string]$Kind = '')
    $recs = @($Task['verification'] | Where-Object { [int]$_['stage'] -ne $Stage })
    $rec = [ordered]@{
        stage    = $Stage
        result   = $Result
        note     = $Note
        evidence = $Evidence
        by       = $(if ($By) { $By } else { $null })
        usage    = $(if ($Tokens) { $Tokens } else { $null })
        at       = $At
    }
    if ($Kind) { $rec['kind'] = $Kind }   # T566: classified non-regression kind, recorded distinctly
    $recs += ,$rec
    $Task['verification'] = $recs
}

function Get-JournalEventTime {
    # PS 7 ConvertFrom-Json infers ISO-8601 'at' values as DateTime (Kind=Utc);
    # PS 5.1 keeps the raw string. Normalise both to the exact 'o'-format ISO
    # string so the rebuilt snapshot carries identical timestamps everywhere.
    param($At)
    if ($At -is [datetime]) { return $At.ToUniversalTime().ToString('o') }
    return [string]$At
}

function Repair-StateFromJournal {
    # Journal-derived rebuild of tasks.json (IMP-005). Hard safety rules:
    #   - journal missing / corrupt / unknown-event -> throw BEFORE any file
    #     write is attempted (never guess state);
    #   - the corrupt snapshot is preserved as tasks.json.corrupt-<timestamp>
    #     before being replaced;
    #   - the rebuilt snapshot is written atomically (temp + rename, Write-State);
    #   - replaying the same journal is idempotent (same board every time).
    param([string]$HarnessDir, [string]$CorruptReason)
    $statePath = Get-StatePath $HarnessDir
    $journalPath = Get-JournalPath $HarnessDir

    # ---- 1. Read + validate the journal BEFORE touching any file.
    if (-not (Test-Path $journalPath)) {
        throw "Recovery refused: tasks.json is corrupted ($CorruptReason) and journal.jsonl is missing at '$journalPath'. Refusing to guess state - restore tasks.json from backup or restore journal.jsonl, then re-run."
    }
    $lines = @(Get-Content $journalPath -Encoding UTF8)
    $events = @()
    $lineNo = 0
    foreach ($line in $lines) {
        $lineNo++
        if (-not $line.Trim()) { continue }   # blank lines carry no events
        $e = $null
        try { $e = ($line | ConvertFrom-Json) } catch { $e = $null }
        if ($null -eq $e -or $e -isnot [System.Management.Automation.PSCustomObject]) {
            throw "Recovery refused: journal.jsonl is corrupted at line $lineNo (unparseable JSON) while tasks.json is corrupted ($CorruptReason). Refusing to guess state - restore journal.jsonl from backup, then re-run."
        }
        foreach ($k in @('at', 'cmd', 'task', 'detail')) {
            $prop = $e.PSObject.Properties[$k]
            if ($null -eq $prop) {
                throw "Recovery refused: journal.jsonl line $lineNo is missing string field '$k'. Refusing to guess state - restore journal.jsonl from backup, then re-run."
            }
            # PS 7 ConvertFrom-Json infers ISO-8601 'at' values as DateTime;
            # accept that (it is normalised back to 'o' format below). PS 5.1
            # keeps them as strings; either way the value round-trips exactly.
            $okType = ($e.$k -is [string]) -or ($k -eq 'at' -and $e.$k -is [datetime])
            if (-not $okType) {
                throw "Recovery refused: journal.jsonl line $lineNo has a non-string field '$k'. Refusing to guess state - restore journal.jsonl from backup, then re-run."
            }
        }
        if (-not $e.cmd) { throw "Recovery refused: journal.jsonl line $lineNo has an empty 'cmd'. Refusing to guess state - restore journal.jsonl from backup, then re-run." }
        $events += ,$e
    }
    if (-not $events.Count) {
        throw "Recovery refused: journal.jsonl contains no events while tasks.json is corrupted ($CorruptReason). Refusing to guess state."
    }

    # ---- 2. Base state from the first 'init' event; project path from disk.
    $initEvent = $null
    foreach ($e in $events) { if ($e.cmd -eq 'init') { $initEvent = $e; break } }
    if (-not $initEvent) {
        throw "Recovery refused: journal.jsonl has $($events.Count) event(s) but no 'init' event, so the base board cannot be established (tasks.json corrupted: $CorruptReason). Refusing to guess state."
    }
    $maxParallel = 20
    if ($initEvent.detail -match 'maxParallel=(\d+)') { $maxParallel = [int]$Matches[1] }
    $projectRoot = (Get-Item $HarnessDir).Parent.FullName
    $state = [ordered]@{
        version     = $script:HarnessVersion
        project     = $projectRoot
        maxParallel = $maxParallel
        createdAt   = (Get-JournalEventTime $initEvent.at)
        updatedAt   = Get-UtcNowStamp
        tasks       = @()
    }
    $tasks = @()
    $byId = @{}

    # ---- 3. Replay every event in journal order (exact engine semantics).
    foreach ($e in $events) {
        $cmd = [string]$e.cmd
        $id = [string]$e.task
        $detail = [string]$e.detail
        $at = Get-JournalEventTime $e.at
        $t = $null
        if ($id -and $cmd -ne 'add') {
            if (-not $byId.ContainsKey($id)) {
                throw "Recovery refused: journal event 'cmd=$cmd task=$id' references an unknown task while tasks.json is corrupted ($CorruptReason). Refusing to guess state."
            }
            $t = $byId[$id]
        }
        switch ($cmd) {
            'health-config' {
                $m = [regex]::Match($detail, '^health probe enabled url=(\S+) ttl=(\d+)s failOpen=(True|False)$')
                if (-not $m.Success) { throw "Recovery refused: unparseable 'health-config' journal event detail: $detail" }
                $state['health'] = [ordered]@{
                    url       = $m.Groups[1].Value
                    enabled   = $true
                    ttlSec    = [int]$m.Groups[2].Value
                    failOpen  = ($m.Groups[3].Value -eq 'True')
                    lastProbe = $null
                    lastOk    = $null
                }
            }
            'register' {
                # I85D (issue #85 batch 3): init -Register journals its central-registry
                # mutation BEFORE the registry write (journal-first, P008). The registry
                # lives OUTSIDE tasks.json, so the rebuild never reconstructs it - this
                # case exists for journal-only recognition with strict detail validation
                # (fail closed like every other event type; an unparseable detail refuses
                # the rebuild). A crash between the journal entry and the registry write
                # loses nothing on the board: re-running init -Register is idempotent.
                $m = [regex]::Match($detail, "^project='(.*)' registry='(.*)'$")
                if (-not $m.Success) { throw "Recovery refused: unparseable 'register' journal event detail: $detail" }
            }
            'sync-issues' {
                # T449 (#558): board<->tracker reconciliation. The event records repo and
                # created mappings (T001=#123,...). Replay applies the mappings so a
                # crash after journal write but before state write is recoverable.
                $m = [regex]::Match($detail, '^repo=(\S+)\s+created=\[(.*?)\]')
                if (-not $m.Success) { throw "Recovery refused: unparseable 'sync-issues' journal event detail: $detail" }
                $repo = $m.Groups[1].Value
                $pairsRaw = $m.Groups[2].Value
                if ($pairsRaw) {
                    foreach ($pair in @($pairsRaw -split ',')) {
                        if ($pair -match '^(T\d+)=#(\d+)$') {
                            $tid = $Matches[1]; $inum = [int]$Matches[2]
                            if (-not $byId.ContainsKey($tid)) { throw "Recovery refused: sync-issues references unknown task '$tid' ($detail)" }
                            $tt = $byId[$tid]
                            $tt['issue'] = $inum
                            $tt['issueRepo'] = $repo
                            $tag = "Issue: $repo#$inum"
                            $curDesc = [string]$tt['description']
                            if (-not $curDesc) { $tt['description'] = $tag }
                            elseif ($curDesc -notmatch '(?i)(^|\s)Issue:\s*#?\d+') { $tt['description'] = "$curDesc`n$tag" }
                            $tt['updatedAt'] = $at
                        }
                    }
                }
            }
            'add' {
                if ($byId.ContainsKey($id)) { throw "Recovery refused: duplicate 'add' for task '$id' while tasks.json is corrupted ($CorruptReason). Refusing to guess state." }
                $task = New-RebuiltTask -Id $id -Detail $detail -At $at
                $tasks += ,$task
                $byId[$id] = $task
            }
            'claim' {
                $m = [regex]::Match($detail, '^agent=(\S+) pid=(\d+)(?: slot=(\S+))?')
                if (-not $m.Success) { throw "Recovery refused: unparseable 'claim' journal event for '$id': $detail" }
                $t['status'] = 'Assigned'
                $t['assignedAgent'] = $m.Groups[1].Value
                $t['agentSlot'] = if ($m.Groups[3].Success -and $m.Groups[3].Value) { $m.Groups[3].Value } else { $null }
                $t['claimedAt'] = $at
                $pid0 = [int]$m.Groups[2].Value
                if ($pid0 -gt 0) { $t['workerPid'] = $pid0 } else { $t['workerPid'] = $null }
                # A past process start time is not recoverable from the journal;
                # reap treats a missing start time fail-safe (hold), so null is safe.
                $t['workerPidStart'] = $null
                # T500 (#645): session identity (backward-compatible with legacy claims).
                $msid = [regex]::Match($detail, " sessionID='([^']*)'")
                $mhost = [regex]::Match($detail, " host='([^']*)'")
                $t['sessionID'] = if ($msid.Success -and $msid.Groups[1].Value) { $msid.Groups[1].Value } else { $null }
                $t['host'] = if ($mhost.Success -and $mhost.Groups[1].Value) { $mhost.Groups[1].Value } else { $null }
                $t['updatedAt'] = $at
            }
            'start' { $t['status'] = 'InProgress'; $t['updatedAt'] = $at }
            'impl-done' {
                $t['claimedAt'] = $null
                $t['workerPid'] = $null
                $t['workerPidStart'] = $null
                $t['implDoneAt'] = $at
                $t['status'] = 'AwaitingVerification'
                $t['updatedAt'] = $at
            }
            'doc-fix' {
                # T242 (issue #334): direct orchestrator prose edit. Strict detail
                # validation (fail closed); state transition mirrors impl-done.
                # P008: replay must reconstruct identity + verification reset so a
                # journal rebuild matches the live doc-fix transition exactly.
                if ($detail -notmatch 'directEdit=true') { throw "Recovery refused: unparseable 'doc-fix' journal event for '$id': $detail" }
                $m = [regex]::Match($detail, "^files='([^']*)' reason='([^']*)'")
                if (-not $m.Success) { throw "Recovery refused: unparseable 'doc-fix' journal event for '$id': $detail" }
                $mi = [regex]::Match($detail, " identity='([^']+)'")
                if ($mi.Success) {
                    $t['assignedAgent'] = $mi.Groups[1].Value
                } elseif ([string]::IsNullOrWhiteSpace([string]$t['assignedAgent'])) {
                    # Backward compat for pre-identity doc-fix events: deterministic
                    # direct-edit identity (no implementer claim fabricated).
                    $t['assignedAgent'] = 'orchestrator-doc-fix'
                }
                # doc-fix always resets verification records on the live path
                # (T237 deliverable changed / full re-verification required).
                $t['verification'] = @()
                $t['claimedAt'] = $null
                $t['workerPid'] = $null
                $t['workerPidStart'] = $null
                $t['implDoneAt'] = $at
                $t['status'] = 'AwaitingVerification'
                $t['updatedAt'] = $at
            }
            'verify' {
                # Live journal format (FR-09/FR-10): ... by='..' [ tokens='..' ][; all declared stages resolved]
                # I85D replay fix: the 'by' group must be LAZY - a greedy (.*) swallows a
                # trailing tokens='..' (by came back polluted and the usage token was lost).
                $m = [regex]::Match($detail, "^stage=(\d+) result=(pass|fail|skip) note='(.*)' evidence='(.*)' by='(.*?)'(?: tokens='(.*?)')?(?:; all declared stages resolved)?$")
                if (-not $m.Success) { throw "Recovery refused: unparseable 'verify' journal event for '$id': $detail" }
                Add-RebuiltVerifyRecord -Task $t -Stage ([int]$m.Groups[1].Value) -Result $m.Groups[2].Value -Note $m.Groups[3].Value -Evidence $m.Groups[4].Value -By $m.Groups[5].Value -Tokens $m.Groups[6].Value -At $at
                $declared = @($t['verify'])
                $resolved = @($t['verification'] | Where-Object { [int]$_['stage'] -in $declared -and $_['result'] -in @('pass', 'skip') })
                if ($resolved.Count -eq $declared.Count) { $t['status'] = 'Verified'; $t['updatedAt'] = $at }
            }
            'verify-fail' {
                # Live journal format (FR-09/FR-10): ... by='..' [ tokens='..' ] kind='..'
                # I85D replay fixes (this branch previously could NEVER match an
                # engine-written event - every journal containing a verify-fail was
                # refused on rebuild):
                #   1. the kind group was missing its CLOSING QUOTE (the engine writes
                #      kind='..' - the pattern expected kind='.. with no trailing quote);
                #   2. the 'by' group must be LAZY - a greedy (.*) swallows a trailing
                #      tokens='..' (by came back polluted and the usage token was lost);
                #   3. the group indices were off by one (result=2 note=3 evidence=4
                #      by=5 tokens=6 kind=7; the body read 3..8, so every field came
                #      back shifted and lastFailureKind was always null - latent while
                #      the regex could never match, exposed by fix 1).
                # T566 (issue #735): the kind set widens to the non-regression
                # classification kinds (pre-existing | flake | contention-suspect).
                $m = [regex]::Match($detail, "^stage=(\d+) result=(pass|fail|skip) note='(.*)' evidence='(.*)' by='(.*?)'(?: tokens='(.*?)')? kind='(transient|permanent|pre-existing|flake|contention-suspect|)?'$")
                if (-not $m.Success) { throw "Recovery refused: unparseable 'verify-fail' journal event for '$id': $detail" }
                $kind = $m.Groups[7].Value
                if (-not $kind) { $kind = $null }
                # T566: the classification kind is preserved on the rebuilt record
                # (distinctly recorded); default kinds are not (live default records
                # carry no kind - replay shape must match the live shape).
                $recKind = $(if ($kind -in $script:FailureClassKinds) { $kind } else { '' })
                Add-RebuiltVerifyRecord -Task $t -Stage ([int]$m.Groups[1].Value) -Result $m.Groups[2].Value -Note $m.Groups[3].Value -Evidence $m.Groups[4].Value -By $m.Groups[5].Value -Tokens $m.Groups[6].Value -At $at -Kind $recKind
                if ($kind -in $script:FailureClassKinds) {
                    # T566 (issue #735): classified NON-REGRESSION verify-fail - replay
                    # mirrors the live semantics exactly: the failure is NOT counted
                    # against the task (no attempt burned, status NOT Failed), the
                    # stage verdict stays a recorded fail (never auto-passed).
                    $t['lastFailureKind'] = $kind
                    $t['updatedAt'] = $at
                }
                else {
                    $t['attempts'] = [int]$t['attempts'] + 1
                    $t['failedAt'] = $at
                    $t['lastFailureKind'] = $kind
                    $t['status'] = 'Failed'
                    $t['updatedAt'] = $at
                }
            }
            'verify-batch' {
                # T238 (issue #330): ONE event carries the whole batch as
                # `batch=<content key> manifest=<compact JSON>`. Replay is
                # lossless and strict: the manifest is re-validated with the same
                # fail-closed parser as the live verb, then every verdict is
                # applied through the shared mutation (per-stage replacement +
                # verify's status rules). An unparseable/malformed detail refuses
                # the rebuild - never a partial batch.
                if (-not $id) { throw "Recovery refused: 'verify-batch' journal event has no task id while tasks.json is corrupted ($CorruptReason). Refusing to guess state." }
                $m = [regex]::Match($detail, '^batch=([0-9a-f]{64}) manifest=(\{.+\})$')
                if (-not $m.Success) { throw "Recovery refused: unparseable 'verify-batch' journal event for '$id': $detail" }
                $vb = ConvertFrom-VerifyBatchManifest -Json $m.Groups[2].Value -Context "Recovery: 'verify-batch' journal event for '$id'" -Journal
                if ($vb.id -ne $id) { throw "Recovery refused: 'verify-batch' journal event for '$id' carries manifest id '$($vb.id)'. Refusing to guess state." }
                [void](Apply-VerifyBatch -Task $t -Verdicts $vb.verdicts -At $at)
            }
            'complete' {
                $m = [regex]::Match($detail, '^deliverables=\[(.*?)\]')
                if (-not $m.Success) { throw "Recovery refused: unparseable 'complete' journal event for '$id': $detail" }
                $dl = @()
                if ($m.Groups[1].Value) { $dl = @($m.Groups[1].Value -split ',') }
                if ($dl.Count -gt 0) { $t['deliverables'] = @(@($t['deliverables']) + $dl | Select-Object -Unique) }
                # Fixed detail order (engine-written): deliverables, [tokens], [usage], [note].
                # Strip note/usage/tokens from the END so each anchored regex matches exactly one.
                $rest = $detail
                $mn = [regex]::Match($rest, " note='(.*)'$")
                if ($mn.Success) { if ($mn.Groups[1].Value) { $t['notes'] = $mn.Groups[1].Value }; $rest = $rest.Substring(0, $mn.Index) }
                $um = [regex]::Match($rest, " usage='(.*)'$")
                # I85D replay fix: truncate after the usage strip as well - otherwise
                # the end-anchored greedy tokens regex swallows the still-present
                # usage='..' text (tokens came back polluted when -Tokens AND -Usage
                # were both present; the strip-from-the-END loop was incomplete).
                if ($um.Success) { $rest = $rest.Substring(0, $um.Index) }
                $tm = [regex]::Match($rest, " tokens='(.*)'$")
                if ($um.Success -or $tm.Success) {
                    $t['usage'] = [ordered]@{
                        tokens = $(if ($tm.Success) { $tm.Groups[1].Value } else { $null })
                        raw    = $(if ($um.Success) { $um.Groups[1].Value } else { $null })
                        at     = $at
                    }
                }
                $t['status'] = 'Completed'
                $t['updatedAt'] = $at
            }
            'fail' {
                $m = [regex]::Match($detail, "^reason='(.*)' rootCause='(.*)' kind='(.*)' attempts=(\d+)$")
                if (-not $m.Success) { throw "Recovery refused: unparseable 'fail' journal event for '$id': $detail" }
                $t['attempts'] = [int]$t['attempts'] + 1
                $t['claimedAt'] = $null
                $t['workerPid'] = $null
                $t['workerPidStart'] = $null
                $t['failedAt'] = $at
                $t['failureReason'] = $m.Groups[1].Value
                $kind = $m.Groups[3].Value
                if (-not $kind) { $kind = $null }
                $t['lastFailureKind'] = $kind
                $rc = $m.Groups[2].Value
                if ($rc) { $t['rootCause'] = $rc }
                $t['status'] = 'Failed'
                $t['updatedAt'] = $at
            }
            'reopen' {
                # The engine only journals 'reopen' when attempts < maxAttempts
                # (the escalation path journals 'reopen-escalated' instead).
                # T237 (issue #324 item D): -KeepStages events carry
                #   keepStages=[..] resetStages=[..] deliverable='<fp>'
                # BEFORE the trailing note. Replay keeps exactly the carried stages
                # (re-stamped with the same carry provenance). A legacy event (no
                # keepStages group) clears everything, as before.
                $prevRecs = @($t['verification'])
                $t['verification'] = @()
                $mn = [regex]::Match($detail, " note='(.*)'$")
                if ($mn.Success -and $mn.Groups[1].Value) { $t['notes'] = $mn.Groups[1].Value }
                $mk = [regex]::Match($detail, ' keepStages=\[([^\]]*)\]')
                if ($mk.Success) {
                    $keep = @()
                    if ($mk.Groups[1].Value) { $keep = @($mk.Groups[1].Value -split ',' | ForEach-Object { [int]$_ }) }
                    $md = [regex]::Match($detail, " deliverable='([^']*)'")
                    $fp = $(if ($md.Success) { $md.Groups[1].Value } else { $null })
                    $recs = @()
                    foreach ($r in $prevRecs) {
                        if ([int]$r['stage'] -in $keep) {
                            $r['carried'] = $true
                            $r['carriedAt'] = $at
                            if ($fp) { $r['deliverable'] = $fp }
                            $recs += ,$r
                        }
                    }
                    $t['verification'] = $recs
                }
                $t['status'] = 'Ready'
                $t['updatedAt'] = $at
            }
            'carried-invalidated' {
                # T237 (issue #324 item D): a new handoff changed the deliverable,
                # so carried-forward verdicts were dropped (fail closed).
                $m = [regex]::Match($detail, "^stages=\[([^\]]*)\] reason='(.*)' deliverable='([^']*)'$")
                if (-not $m.Success) { throw "Recovery refused: unparseable 'carried-invalidated' journal event for '$id': $detail" }
                $stages = @()
                if ($m.Groups[1].Value) { $stages = @($m.Groups[1].Value -split ',' | ForEach-Object { [int]$_ }) }
                $t['verification'] = @($t['verification'] | Where-Object { [int]$_['stage'] -notin $stages })
                $t['updatedAt'] = $at
            }
            'reopen-escalated' {
                $t['status'] = 'Blocked'
                $t['blockReason'] = $detail
                $t['updatedAt'] = $at
            }
            'block' {
                $m = [regex]::Match($detail, "^reason='(.*)'$")
                if (-not $m.Success) { throw "Recovery refused: unparseable 'block' journal event for '$id': $detail" }
                $t['blockReason'] = $m.Groups[1].Value
                $t['status'] = 'Blocked'
                $t['updatedAt'] = $at
            }
            'unblock' { $t['blockReason'] = $null; $t['status'] = 'Ready'; $t['updatedAt'] = $at }
            'pause' { $t['paused'] = $true; $t['updatedAt'] = $at }
            'resume' { $t['paused'] = $false; $t['updatedAt'] = $at }
            'reassign' {
                # T456 (issue #574): wrong-identity recovery. Only assignedAgent
                # changes; status, verification records and attempts are preserved.
                $m = [regex]::Match($detail, "^old='((?:[^']|'')*)' new='((?:[^']|'')*)'(?: note='([\s\S]*)')?$")
                if (-not $m.Success -or -not $m.Groups[2].Value) { throw "Recovery refused: unparseable 'reassign' journal event for '$id': $detail" }
                $t['assignedAgent'] = $m.Groups[2].Value -replace "''", "'"
                $t['updatedAt'] = $at
            }
            'retitle' {
                # T308 (issue #341): title/description update. Fixed detail order
                # (engine-written): oldTitle='..' newTitle='..' [ oldDesc='..' newDesc='..' ].
                # Values are single-quote escaped ('' for ') by the writer, so the
                # regex is unambiguous for titles containing quotes; the desc group
                # is present only when -Desc was supplied, so a title-only retitle
                # never clobbers the description on rebuild.
                $m = [regex]::Match($detail, "^oldTitle='((?:[^']|'')*)' newTitle='((?:[^']|'')*)'(?: oldDesc='((?:[^']|'')*)' newDesc='((?:[^']|'')*)')?$")
                if (-not $m.Success) { throw "Recovery refused: unparseable 'retitle' journal event for '$id': $detail" }
                $t['title'] = $m.Groups[2].Value -replace "''", "'"
                if ($m.Groups[3].Success) { $t['description'] = $m.Groups[4].Value -replace "''", "'" }
                $t['updatedAt'] = $at
            }
            'link-issue' {
                # T239 (issue #331): cross-link a task to a GitHub issue.
                $m = [regex]::Match($detail, '^issue=#(\d+)(?: old=#(\d+))?$')
                if (-not $m.Success) { throw "Recovery refused: unparseable 'link-issue' journal event for '$id': $detail" }
                $t['issue'] = [int]$m.Groups[1].Value
                $t['updatedAt'] = $at
            }
            'reap' {
                $t['status'] = 'Ready'
                $t['claimedAt'] = $null
                $t['workerPid'] = $null
                $t['workerPidStart'] = $null
                $t['assignedAgent'] = $null
                $t['reapedAt'] = $at
            }
            'restore' {
                # I85E (issue #85 batch 4): journal-only event - restore NEVER
                # mutates the board (the git-side worktree change is the mutation;
                # the checkpoint manifest carries the durable record). Strict
                # detail validation, fail closed like every other event type: an
                # unparseable detail refuses the rebuild.
                $m = [regex]::Match($detail, "^commit='(.*)' branch='(.*)' files=(\d+) applied=(\d+) force=(True|False)(?: reason='(.*)')?$")
                if (-not $m.Success) { throw "Recovery refused: unparseable 'restore' journal event for '$id': $detail" }
            }
            'archive' {
                # T313/#355: report archive rotation. The archive chunks and the
                # dedupe index live OUTSIDE tasks.json, so the rebuild never
                # reconstructs them - this case exists for journal-only
                # recognition with strict detail validation (fail closed like
                # every other event type: an unparseable detail refuses the
                # rebuild). An archive event never alters task state.
                $m = [regex]::Match($detail, "^file=(TASKS|DELIVERABLES|PROJECT_STATE) entries=(\d+) bytes=(\d+) archive='(.+)'$")
                if (-not $m.Success) { throw "Recovery refused: unparseable 'archive' journal event: $detail" }
            }
            'merge-proof-gate' {
                # T925/#847: complete-time merge-proof gate audit event. Refusals
                # and -NoPrReason escapes are journal-only; an accepted escape
                # restores the task's noPrReason marker so a rebuild keeps the
                # no-PR provenance. Strict detail validation (fail closed).
                $acc = [regex]::Match($detail, "^complete accepted via -NoPrReason escape; issue #(\d+); reason='(.*)'$")
                $ref = [regex]::Match($detail, '^complete refused; linked issue #\d+; .+$')
                if (-not $acc.Success -and -not $ref.Success) { throw "Recovery refused: unparseable 'merge-proof-gate' journal event for '$id': $detail" }
                if ($acc.Success -and $t) { $t['noPrReason'] = $acc.Groups[2].Value }
            }
            { $_ -in @('init', 'reap-hold', 'report', 'health-probe', 'health-warn', 'health-refuse', 'sync', 'checkpoint', 'engine-update', 'event', 'receipt', 'receipt-gate', 'acceptance-gate', 'failure-class-gate', 'auto-dispatch', 'owner-acquire', 'owner-heartbeat', 'owner-release', 'owner-takeover', 'local-only-bypass', 'compact') } {
                # T1112 (#1088) D-246: 'local-only-bypass' is audit telemetry only
                # (counted by stats/report); it has no board-state effect on replay.
                # Journal-only events: no snapshot effect (the health probe cache
                # is deliberately left empty so the next dispatch re-probes;
                # CHECKPOINT.md is a reconstruction aid, never the authority;
                # engine-update replaces engine files; 'event' is a free-form
                # audit note; T032/#84 'receipt' events ARE the receipt store -
                # verdicts are derived from the journal at impl-done/complete,
                # and 'receipt-gate' records a refused completion claim).
                # T565/#731 'acceptance-gate' + T566/#735 'failure-class-gate':
                # impl-done refusal records (audit evidence only; the refusal
                # threw before any state write, so there is nothing to replay).
                # T500/#645 owner-* events: owner lease lives in owner.json (not
                # tasks.json); journal records are audit evidence only.
                # T458/#586 'compact' is a size optimisation over tasks.json: a
                # rebuild deliberately restores the FULL records (the archive
                # file is not consulted), so the board never loses data.
                # A second 'init' is also a no-op (base state comes from the
                # first init event; re-init preserves existing tasks).
                break
            }
            default {
                throw "Recovery refused: journal contains unknown event type '$cmd' while tasks.json is corrupted ($CorruptReason). Refusing to guess state."
            }
        }
    }

    # ---- 4. Mirror Sync-Statuses: promote Pending -> Ready where all deps Completed.
    foreach ($t in $tasks) {
        if ($t['status'] -ne 'Pending') { continue }
        $depsOk = $true
        foreach ($d in @($t['deps'])) {
            $dep = $null
            if ($byId.ContainsKey([string]$d)) { $dep = $byId[[string]$d] }
            if (-not $dep -or $dep['status'] -ne 'Completed') { $depsOk = $false; break }
        }
        if ($depsOk) { $t['status'] = 'Ready' }
    }
    $state['tasks'] = @($tasks)

    # ---- 5. Preserve the corrupt snapshot BEFORE replacing it.
    $stamp = Get-UtcNowStamp -Format 'yyyyMMdd-HHmmss'
    $backupPath = "$statePath.corrupt-$stamp"
    if (Test-Path $backupPath) { $backupPath = "$statePath.corrupt-$stamp-$PID" }
    try { Copy-Item -LiteralPath $statePath -Destination $backupPath -ErrorAction Stop }
    catch { throw "Recovery failed: could not preserve the corrupt snapshot as '$backupPath': $($_.Exception.Message)" }

    # ---- 6. Atomic write of the rebuilt snapshot (temp + rename).
    # T325/#389: -MirrorRebase reimports the rebuilt board into the SQLite mirror
    Write-State $state $HarnessDir -MirrorRebase

    # ---- 7. Notify on stderr; the invoking command continues on the rebuilt board.
    [Console]::Error.WriteLine("[harness] tasks.json corrupted ($CorruptReason) - rebuilt from journal.jsonl ($($events.Count) event(s), $($tasks.Count) task(s)). Corrupt snapshot preserved at: $backupPath")
    return $state
}



function Write-State {
    param($State, [string]$HarnessDir, [switch]$MirrorRebase)
    # T325/#389: the SQLite mirror is a second write target. Capture the legacy
    # hashes BEFORE the write so the sync can prove the mirror was in step.
    $mirrorActive = Test-StateMirrorActive -HarnessDir $HarnessDir
    $mirrorPre = if ($mirrorActive) { Get-LegacyFileHashes -HarnessDir $HarnessDir } else { $null }
    $State.updatedAt = Get-UtcNowStamp
    $json = $State | ConvertTo-Json -Depth 25
    $final = Get-StatePath $HarnessDir
    # Atomic write: serialize to a temp file, then rename over the target.
    # Closes the partial-write window (a crash mid-Set-Content can no longer
    # leave a truncated tasks.json behind). Same-volume rename is atomic on NTFS.
    $tmp = "$final.tmp-$PID"
    Set-Content -Path $tmp -Value $json -Encoding utf8
    try {
        Move-Item -Path $tmp -Destination $final -Force
    }
    catch {
        Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
        throw "Atomic state write failed for '$final': $($_.Exception.Message)"
    }
    if ($mirrorActive) {
        Sync-StateMirror -HarnessDir $HarnessDir -Rebase:$MirrorRebase -ExpectTasks $mirrorPre.Tasks -ExpectJournal $mirrorPre.Journal
    }
}

function Write-Journal {
    param([string]$HarnessDir, [string]$Cmd, [string]$TaskId, [string]$Detail)
    # T325/#389: dual-write hook (see Write-State). Evidence artifacts are written
    # around impl-done/restore/merge-admission events, so their index is reindexed
    # on those journal writes.
    $mirrorActive = Test-StateMirrorActive -HarnessDir $HarnessDir
    $mirrorPre = if ($mirrorActive) { Get-LegacyFileHashes -HarnessDir $HarnessDir } else { $null }
    $entry = [ordered]@{
        at   = Get-UtcNowStamp
        cmd  = $Cmd
        task = $TaskId
        detail = $Detail
    }
    Add-Content -Path (Get-JournalPath $HarnessDir) -Value ($entry | ConvertTo-Json -Compress -Depth 5) -Encoding utf8
    if ($mirrorActive) {
        $evidence = $Cmd -in @('impl-done', 'restore', 'merge-admission')
        Sync-StateMirror -HarnessDir $HarnessDir -ExpectTasks $mirrorPre.Tasks -ExpectJournal $mirrorPre.Journal -Evidence:$evidence
    }
}

function Write-LocalOnlyBypassEvent {
    # T1112 (#1088) D-246: -LocalOnlyClaim bypass telemetry. One dedicated journal
    # event per bypass site so `stats` / `report` surface how often the fail-closed
    # GitHub source-of-truth gate was bypassed. Telemetry only: it never changes
    # fail-closed semantics and a telemetry failure must never block the bypass path.
    param([string]$HarnessDir, [string]$ProjectPath = '', [string]$Site = '', [string]$TaskId = '', [string]$Detail = '')
    try {
        if (-not $HarnessDir -and $ProjectPath) { $HarnessDir = Resolve-HarnessDir $ProjectPath }
        if (-not $HarnessDir) { return }
        $text = ("site=$Site" + $(if ($Detail) { " $Detail" } else { '' })) -replace '[\r\n]+', ' '
        Write-Journal $HarnessDir 'local-only-bypass' ([string]$TaskId) $text
    }
    catch {
        Write-Warning "T1112/#1088: local-only-bypass telemetry write failed: $($_.Exception.Message)"
    }
}

function Get-LocalOnlyBypassCount {
    # T1112 (#1088) D-246: count dedicated 'local-only-bypass' journal events.
    # Claim bypass events also carry ghLocalOnly=true in the claim detail; only the
    # dedicated event is counted so each bypass is counted exactly once.
    param([string]$HarnessDir)
    $jrnPath = Get-JournalPath $HarnessDir
    if (-not (Test-Path -LiteralPath $jrnPath)) { return 0 }
    $count = 0
    foreach ($line in @(Get-Content -LiteralPath $jrnPath -Encoding UTF8)) {
        if ($line -and ($line -like '*"cmd":"local-only-bypass"*')) { $count++ }
    }
    return $count
}

# ---------------------------------------------------------------- single-writer lock
# D1 fix (audit 2026-12-14): every command mutates via whole-file read-modify-write,
# so concurrent processes could silently lose claims/adds (last-writer-wins). An
# exclusive OS lock (FileShare.None) around the whole command serialises writers.
# Same-process re-entry never happens (the dispatcher takes it exactly once).

$script:LockStream = $null

function Enter-HarnessLock {
    param([string]$HarnessDir, [int]$TimeoutSec = 10)
    # Test injection (T-85t1 / #687): allow a deterministic short timeout without
    # changing the production default. Env var wins when set to a positive integer.
    # #697: guard against [int] overflow on a very long all-digit value (clamp).
    $envOverride = $env:HARNESS_STATE_LOCK_TIMEOUT_SEC
    if ($null -ne $envOverride -and $envOverride -match '^\d+$') {
        $parsedLong = 0L
        if ([long]::TryParse($envOverride, [ref]$parsedLong) -and $parsedLong -gt 0) {
            if ($parsedLong -gt [int]::MaxValue) { $parsedLong = [int]::MaxValue }
            $TimeoutSec = [int]$parsedLong
        }
    }
    if (-not (Test-Path -LiteralPath $HarnessDir -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $HarnessDir | Out-Null
    }
    $lockPath = Join-Path $HarnessDir 'state.lock'
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        try {
            $script:LockStream = [System.IO.File]::Open($lockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None)
            return
        }
        catch [System.IO.IOException] {
            if ((Get-Date) -ge $deadline) {
                throw "Harness state is locked by another command (waited ${TimeoutSec}s): $lockPath. A writer is active; retry shortly. Do not delete the lock file while any command may be running."
            }
            Start-Sleep -Milliseconds 100
        }
    }
}

function Release-HarnessLock {
    if ($script:LockStream) {
        try { $script:LockStream.Dispose() } catch { }
        $script:LockStream = $null
    }
}

function Enter-BoardGlobalLock {
    # T1376 (#1376): short cooperative cross-session mutex for the board-GLOBAL
    # serialised verbs (merge-admission, merge-readiness, sync-from-github).
    # The lock file is held open with FileShare.None for the verb's duration; a
    # second session fails closed (BOARD-GLOBAL-BUSY) while a live holder keeps
    # it open. A crashed holder's OS handle is released automatically (the
    # leftover metadata file is overwritten on next open). Runs inside the
    # dispatcher's single-writer state lock.
    param([string]$HarnessDir, [string]$Operation, [string]$SessionID = '')
    if (-not (Test-Path -LiteralPath $HarnessDir -PathType Container)) {
        New-Item -ItemType Directory -Force -Path $HarnessDir | Out-Null
    }
    $lockPath = Join-Path $HarnessDir 'board-global.lock'
    try {
        $stream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    }
    catch [System.IO.IOException] {
        throw "BOARD-GLOBAL-BUSY: cannot ${Operation}: another session holds the board-global lock ($lockPath). merge-admission, merge-readiness and sync-from-github are mutually exclusive across sessions; retry after the holder finishes. Caller sessionID='$SessionID'."
    }
    $meta = [ordered]@{ operation = $Operation; sessionID = $SessionID; pid = $PID; acquiredAt = Get-UtcNowStamp } | ConvertTo-Json -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($meta)
    $stream.SetLength(0)
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
    return $stream
}

function Release-BoardGlobalLock {
    param($Stream)
    if ($null -ne $Stream) { try { $Stream.Dispose() } catch { } }
}

function Remove-OrphanTmpState {
    # F1 residual: tasks.json.tmp-* orphans from crashed writes are never GC'd.
    # T1231 (#1360): tasks-archive.json.tmp-* orphans from `compact` are GC'd too.
    # Remove only stale ones (>1h) so a live writer's tmp is never touched.
    param([string]$HarnessDir)
    $final = Get-StatePath $HarnessDir
    $dir = Split-Path $final -Parent
    # NB: build the prefix list with += (NOT @( $a + '.tmp-*', 'b' ) - the comma
    # binds inside the string concat and yields one junk filter that matches nothing).
    $prefixes = @()
    $prefixes += [System.IO.Path]::GetFileName($final) + '.tmp-*'
    $prefixes += 'tasks-archive.json.tmp-*'
    foreach ($prefix in $prefixes) {
        Get-ChildItem -Path $dir -Filter $prefix -ErrorAction SilentlyContinue |
            Where-Object { ((Get-Date) - $_.LastWriteTime).TotalHours -ge 1 } |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }
}

function Find-Task {
    param($State, [string]$TaskId)
    if (-not $TaskId) { throw 'Missing -Id' }
    $t = $State.tasks | Where-Object { $_.id -eq $TaskId }
    if (-not $t) { throw "Task not found: $TaskId" }
    return $t
}

function Test-PathOverlap {
    # True when two claimed paths are equal or one lies inside the other's directory.
    param([string]$A, [string]$B)
    $a = $A.Trim('\', '/').ToLowerInvariant().Replace('/', '\')
    $b = $B.Trim('\', '/').ToLowerInvariant().Replace('/', '\')
    if (-not $a -or -not $b) { return $false }
    if ($a -eq $b) { return $true }
    if ($a.StartsWith("$b\")) { return $true }
    if ($b.StartsWith("$a\")) { return $true }
    return $false
}

function Get-InFlightTasks {
    param($State)
    return @($State.tasks | Where-Object { $_.status -in @('Assigned', 'InProgress') })
}

function Test-FileConflict {
    param($State, $Task)
    $conflicts = @()
    foreach ($other in (Get-InFlightTasks $State)) {
        if ($other.id -eq $Task.id) { continue }
        foreach ($f in @($Task.files)) {
            foreach ($g in @($other.files)) {
                if (Test-PathOverlap $f $g) { $conflicts += "$($other.id):$g" }
            }
        }
    }
    return @($conflicts | Select-Object -Unique)
}

function Sync-Statuses {
    # Promote Pending -> Ready when all dependencies are Completed.
    # P008 (issue #5): journal-first - the journal is the recovery source of truth and
    # state is a projection. Every promotion is journalled (one entry per promoted task)
    # BEFORE the state write, so an interruption between the two can never leave state
    # ahead of the journal: a journal-derived rebuild recovers FORWARD.
    param($State, [string]$HarnessDir)
    $changed = $false
    foreach ($t in $State.tasks) {
        if ($t.status -ne 'Pending') { continue }
        $depsOk = $true
        $depDone = @()
        foreach ($d in @($t.deps)) {
            $dep = $State.tasks | Where-Object { $_.id -eq $d }
            if (-not $dep -or $dep.status -ne 'Completed') { $depsOk = $false; break }
            $depDone += $d
        }
        if ($depsOk) {
            $t.status = 'Ready'
            $changed = $true
            Write-Journal $HarnessDir 'sync' $t.id "promoted Pending -> Ready; deps completed=[$($depDone -join ',')]"
        }
    }
    if ($changed) { Write-State $State $HarnessDir }
    return $changed
}

function Set-TaskStatus {
    param($State, $Task, [string]$NewStatus, [string]$HarnessDir, [string]$Cmd, [string]$Detail)
    $Task.status = $NewStatus
    $Task.updatedAt = Get-UtcNowStamp
    # P008 (issue #5): journal-first ordering (see Sync-Statuses): if interrupted between
    # the two writes the journal leads, so a journal-derived rebuild recovers the
    # transition FORWARD; a state-first board would silently lose it on rebuild.
    Write-Journal $HarnessDir $Cmd $Task.id $Detail
    Write-State $State $HarnessDir
}

# ---------------------------------------------------------------- commands

function Init-Harness {
    param([string]$ProjectPath, [int]$MaxParallel)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    if ((Test-Path (Get-StatePath $harnessDir)) -and -not $Force) {
        throw "Harness already initialized at $harnessDir (use -Force to re-init state, templates are preserved)."
    }
    New-Item -ItemType Directory -Force -Path $harnessDir | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $harnessDir 'evidence') | Out-Null

    $templateDir = Join-Path $PSScriptRoot 'templates'
    $projectRoot = (Get-Item $ProjectPath).FullName

    # Seed agent-owned docs only when missing (never clobber authored content).
    foreach ($name in @('PROJECT.md', 'DECISIONS.md', 'TEST_RESULTS.md', 'CHANGELOG.md')) {
        $dest = Join-Path $harnessDir $name
        $src = Join-Path $templateDir $name
        if (-not (Test-Path $dest) -and (Test-Path $src)) { Copy-Item $src $dest }
    }

    # T449 (#558): issue tracker config. Record in PROJECT.md when -IssueRepo is
    # supplied (or when a configured tracker already exists, preserve it). Non-
    # interactive by default; never prompts in tests/automation.
    $trackerRepo = $IssueRepo
    $trackerVis = $IssueVisibility
    if ($trackerRepo) {
        $written = Write-IssueTrackerConfig -ProjectPath $projectRoot -Repo $trackerRepo -Visibility $trackerVis
        Write-Output "Issue tracker: $($written.repo) (visibility=$($written.visibility))"
    }
    else {
        $existingTracker = Read-IssueTrackerConfig -ProjectPath $projectRoot
        if ($existingTracker) {
            Write-Output "Issue tracker: $($existingTracker.repo) (configured)"
        }
        else {
            # No prompt in non-interactive contexts; loud warning so the operator knows
            # add/sync --issues will refuse until configured.
            Write-Warning "No issue tracker configured. Re-run init with -IssueRepo <owner/repo> [-IssueVisibility public|private] or edit .harness/PROJECT.md '## Issue Tracker'. 'add' will refuse without -NoIssueCheck until a tracker is configured (T449/#558)."
        }
    }

    if (-not (Test-Path (Get-StatePath $harnessDir))) {
        $state = [ordered]@{
            version     = $script:HarnessVersion
            project     = $projectRoot
            maxParallel = $MaxParallel
            createdAt   = Get-UtcNowStamp
            updatedAt   = Get-UtcNowStamp
            tasks       = @()
        }
        # I85D (issue #85 batch 3): journal-first ordering (P008 universal rule, see
        # Set-TaskStatus) - the 'init' event is journalled BEFORE the base-state write.
        # A crash between the two leaves the journal authoritative; re-running init
        # recreates the state (the journal already carries the init event).
        Write-Journal $harnessDir 'init' '' "initialized harness (maxParallel=$MaxParallel)"
        $state | ConvertTo-Json -Depth 10 | Set-Content (Get-StatePath $harnessDir) -Encoding utf8
        # T325/#389: init writes the base snapshot directly; rebase the mirror on
        # it when one exists (legacy state is authoritative).
        Sync-StateMirror -HarnessDir $harnessDir -Rebase
    }

    # Optional health-aware admission (opt-in; absent = unchanged legacy behavior).
    if ($HealthUrl) {
        $State = Read-State $harnessDir
        $State.health = [ordered]@{
            url       = $HealthUrl
            enabled   = $true
            ttlSec    = $HealthTtlSec
            failOpen  = [bool]$HealthFailOpen
            lastProbe = $null
            lastOk    = $null
        }
        # I85D: journal-first (P008) - the health config is journalled BEFORE the state
        # write, so a crash between the two can never leave the config in state without
        # its journal entry (a rebuild would otherwise silently drop the health gate).
        Write-Journal $harnessDir 'health-config' '' "health probe enabled url=$HealthUrl ttl=${HealthTtlSec}s failOpen=$([bool]$HealthFailOpen)"
        Write-State $State $harnessDir
    }
    # C002 (issue #23): central registry. Default lives beside the engine's
    # orchestration dir (state\projects.json) - live install:
    # ~/.config/opencode/orchestration/state/projects.json. Manual edit OK.
    if ($Register) {
        $regPath = $Registry
        if (-not $regPath) { $regPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'state\projects.json' }
        $regDir = Split-Path -Parent $regPath
        if ($regDir -and -not (Test-Path -LiteralPath $regDir)) { New-Item -ItemType Directory -Force -Path $regDir | Out-Null }
        $reg = $null
        if (Test-Path -LiteralPath $regPath) {
            $raw = Get-Content -LiteralPath $regPath -Raw -Encoding UTF8
            try { $reg = $raw | ConvertFrom-Json }
            catch { throw "Project registry corrupted at '$regPath': $($_.Exception.Message). Fix or remove it, then re-run." }
        }
        if (-not $reg) { $reg = [ordered]@{ version = 1; projects = @() } }
        $projRoot = (Get-Item $ProjectPath).FullName
        $existing = @($reg.projects | Where-Object { $_ -and $_.path -eq $projRoot })
        if ($existing.Count -gt 0) {
            Write-Output "Registered (already present): $projRoot"
        }
        else {
            # I85D (issue #85 batch 3): the registry mutation is journalled BEFORE the
            # registry write (P008 universal rule - this was the last unjournaled
            # state-changing path). 'register' is journal-only for recovery: the registry
            # lives outside tasks.json, so a journal-derived rebuild recognises and
            # validates the event (Repair-StateFromJournal) but never writes the registry.
            # A crash between the two writes loses nothing on the board and re-running
            # init -Register is idempotent.
            Write-Journal $harnessDir 'register' '' "project='$projRoot' registry='$regPath'"
            $list = New-Object System.Collections.ArrayList
            if ($reg.projects) { foreach ($prev in @($reg.projects)) { [void]$list.Add($prev) } }
            [void]$list.Add([ordered]@{ path = $projRoot; registeredAt = Get-UtcNowStamp })
            $reg.projects = @($list)
            $tmp = "$regPath.tmp"
            ($reg | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $tmp -Encoding utf8
            Move-Item -LiteralPath $tmp -Destination $regPath -Force
            Write-Output "Registered in '$regPath': $projRoot"
        }
    }
    Write-Output "Harness initialized: $harnessDir"
}

function Assert-NotOneOffProject {
    # T430 (#530): shift-left one-off project guard. A project marked oneOff=true
    # in the central projects registry must NEVER create board tasks or issues
    # through the factory engine. Deterministic (canonical registry by default,
    # env override for tests) and fail-closed on a corrupt registry.
    param([string]$ProjectPath)
    $regPath = $env:OPENCODE_FACTORY_PROJECT_REGISTRY
    if (-not $regPath) {
        $default = Join-Path $env:USERPROFILE '.config\opencode\orchestration\state\projects.json'
        if (-not (Test-Path -LiteralPath $default)) { return }
        $regPath = $default
    }
    if (-not (Test-Path -LiteralPath $regPath)) { return }
    try { $reg = Get-Content -LiteralPath $regPath -Raw | ConvertFrom-Json }
    catch {
        throw "ONE-OFF PROJECT GUARD: central registry is corrupt or unreadable ($regPath): $($_.Exception.Message). Restore or fix the registry; board operations are blocked fail-closed."
    }
    if ($null -eq $reg -or $null -eq $reg.projects) {
        throw "ONE-OFF PROJECT GUARD: central registry invalid (missing projects): $regPath"
    }
    $n = ([System.IO.Path]::GetFullPath($ProjectPath)).TrimEnd('\','/')
    foreach ($p in @($reg.projects | Where-Object { $_ })) {
        $pp = ([System.IO.Path]::GetFullPath([string]$p.path)).TrimEnd('\','/')
        if ($pp -ieq $n -and $null -ne $p.PSObject.Properties['oneOff'] -and [bool]$p.oneOff -eq $true) {
            throw "ONE-OFF PROJECT REFUSAL: '$n' is marked oneOff=true in the project registry ($regPath). Refusing to add/claim/start board tasks through the factory engine. Use the project's own local .harness/ board with a project-local harness copy (T361 task-scope isolation)."
        }
    }
}
function Resolve-ProjectBase {
    # T448 (#553): maps a workspace path to its base project. A worktree path
    # <base>.worktrees\<name> resolves to <base>; anything else normalizes to itself.
    param([string]$Path)
    if (-not $Path) { return '' }
    $full = ([System.IO.Path]::GetFullPath($Path)).TrimEnd('\','/')
    $idx = $full.LastIndexOf('.worktrees\', [System.StringComparison]::OrdinalIgnoreCase)
    if ($idx -gt 0) {
        $base = $full.Substring(0, $idx)
        if ($base) { return $base }
    }
    return $full
}
function Get-CallerProjectBase {
    # T448 (#553): the caller's base project. OPENCODE_FACTORY_CALLER (hermetic
    # tests / explicit dispatch only) overrides the working directory.
    $caller = $env:OPENCODE_FACTORY_CALLER
    if (-not $caller) { $caller = (Get-Location).Path }
    return Resolve-ProjectBase $caller
}
function Assert-BoardIsolation {
    # T448 (#553): caller-context board isolation - default-deny (owner directive
    # #553: new projects/one-offs must NEVER add tasks to the factory board; a new
    # workspace stays local). The engine repo's own board (the factory board) is
    # guarded registry-independently via the engine self-root: only a factory-scoped
    # caller (inside <engineRoot> or its .worktrees) may mutate it. Registered
    # non-engine boards require caller base == target base (board isolation).
    # Unregistered targets (project-local boards, hermetic fixtures) stay permissive.
    param([string]$ProjectPath)
    $target = Resolve-ProjectBase $ProjectPath
    $engineRoot = $null
    $dir = $PSScriptRoot
    for ($i = 0; $i -lt 6 -and $dir; $i++) {
        if (Test-Path -LiteralPath (Join-Path $dir '.git')) { $engineRoot = $dir; break }
        $parent = Split-Path -Parent $dir
        if (-not $parent -or $parent -eq $dir) { break }
        $dir = $parent
    }
    if ($engineRoot) {
        $engineBase = Resolve-ProjectBase $engineRoot
        if ($target -ieq $engineBase) {
            $callerBase = Get-CallerProjectBase
            if ($callerBase -ine $engineBase) {
                throw "BOARD ISOLATION REFUSAL: '$ProjectPath' is the engine repo board ($engineBase). Caller project '$callerBase' is not factory-scoped. New projects/one-offs must NEVER add tasks to the factory board - a new workspace stays local (project-local .harness/ board, T361). Factory-board tasks require a caller inside $engineBase (or its .worktrees)."
            }
            return
        }
    }
    $regPath = $env:OPENCODE_FACTORY_PROJECT_REGISTRY
    if (-not $regPath) {
        $default = Join-Path $env:USERPROFILE '.config\opencode\orchestration\state\projects.json'
        if (-not (Test-Path -LiteralPath $default)) { return }
        $regPath = $default
    }
    if (-not (Test-Path -LiteralPath $regPath)) { return }
    $reg = $null
    try { $reg = Get-Content -LiteralPath $regPath -Raw | ConvertFrom-Json }
    catch {
        throw "BOARD ISOLATION GUARD: central registry is corrupt or unreadable ($regPath): $($_.Exception.Message). Board operations are blocked fail-closed."
    }
    if ($null -eq $reg -or $null -eq $reg.projects) { return }
    $entry = $null
    foreach ($p in @($reg.projects | Where-Object { $_ })) {
        $pp = Resolve-ProjectBase ([string]$p.path)
        if ($pp -ieq $target) { $entry = $p; break }
    }
    if ($null -eq $entry) { return }
    $callerBase = Get-CallerProjectBase
    if ($callerBase -ine $target) {
        throw "BOARD ISOLATION REFUSAL: '$ProjectPath' is a registered project board ($([string]$entry.path)); caller project '$callerBase' may not mutate it. Each project's board is mutated only from within that project (or its .worktrees). New workspaces stay local."
    }
}
function Add-Task {
    param([string]$ProjectPath)
    if (-not $Title) { throw 'Missing -Title' }
    Assert-NotOneOffProject -ProjectPath $ProjectPath
    Assert-BoardIsolation -ProjectPath $ProjectPath
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T500 (#645)/T569 (#748): owner lease enforcement (default-on auto-acquire +
    # heartbeat; fail closed on cross-session conflict / missing identity).
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'add'
    $State = Read-State $harnessDir

    $nextNum = 1
    foreach ($t in $State.tasks) {
        if ($t.id -match '^T(\d+)$') { $nextNum = [Math]::Max($nextNum, [int]$Matches[1] + 1) }
    }
    $taskId = $Id
    if (-not $taskId) {
        # Auto-allocate: pick next unused ID (collision-proof even with gaps/manual IDs).
        do {
            $taskId = 'T{0:d3}' -f $nextNum
            $nextNum++
        } while ($State.tasks | Where-Object { $_.id -eq $taskId })
    }
    if ($State.tasks | Where-Object { $_.id -eq $taskId }) { throw "Task id already exists: $taskId" }

    # T449 (#558): resolve issue number (supports -Issue and -IssueNumber alias).
    $effectiveIssue = 0
    if ($Issue -gt 0 -and $IssueNumber -gt 0 -and $Issue -ne $IssueNumber) {
        throw "Conflicting issue numbers: -Issue $Issue vs -IssueNumber $IssueNumber"
    }
    if ($Issue -gt 0) { $effectiveIssue = [int]$Issue }
    elseif ($IssueNumber -gt 0) { $effectiveIssue = [int]$IssueNumber }

    # T449 (#558): issue-first enforcement. Determine tracker; auto-create when requested.
    $tracker = Resolve-IssueTracker -ProjectPath $ProjectPath -ExplicitRepo $IssueRepo
    $dedupOverrideNote = ''
    if ($effectiveIssue -le 0 -and $AutoIssue) {
        if (-not $tracker) {
            throw "Cannot auto-create issue: no issue tracker configured. Run 'harness.ps1 init -Project <path> -IssueRepo <owner/repo>' or pass -IssueRepo. (T449/#558)"
        }
        # T1138 (#1148): issue-search-before-create dedup gate. New-HarnessIssue
        # searches the repo's issue history (state=all) BEFORE creating and fails
        # closed on candidates unless -ConfirmedNew -Reason <why> or -SkipDedup.
        if ($LinkExistingIssue -gt 0 -and $ConfirmNewIssue) {
            throw "T1138/#1148: -LinkExistingIssue <n> and -ConfirmNewIssue are mutually exclusive."
        }
        if ($ConfirmNewIssue -and [string]::IsNullOrWhiteSpace($Reason)) {
            throw "T1138/#1148: -ConfirmNewIssue requires -Reason <why> (explicit override reason)."
        }
        $issueTitle = "${taskId}: $Title"
        if ($LinkExistingIssue -gt 0) {
            # Bind to the canonical existing issue instead of creating a new one.
            $effectiveIssue = [int]$LinkExistingIssue
            if (-not $IssueRepo) { $IssueRepo = $tracker.repo }
            Write-Output "Linked existing issue #$effectiveIssue in $($tracker.repo) for $taskId (T1138/#1148: -LinkExistingIssue)"
        }
        else {
            if ($ConfirmNewIssue) { $dedupOverrideNote = "Issue-dedup override: $Reason" }
            $issueBody = @(
                "Task: $taskId"
                "Title: $Title"
                $(if ($Desc) { "Description: $Desc" } else { "Description: (none)" })
                $(if ($Outcome) { "Outcome: $Outcome" } else { "Outcome: (none)" })
                $(if ($Accept) { "Acceptance: $Accept" } else { "Acceptance: (none)" })
                ''
                '_Created by harness.ps1 add -AutoIssue (T449/#558)._'
            ) -join "`n"
            # New-HarnessIssue owns the dedup gate (search -> fail closed on
            # candidates unless -ConfirmedNew -Reason).
            $createdIssue = New-HarnessIssue -Repo $tracker.repo -Title $issueTitle -Body $issueBody -ConfirmedNew:$ConfirmNewIssue -Reason $Reason
            $effectiveIssue = [int]$createdIssue
            # When auto-creating, bind the issue to the tracker repo unless caller specified -IssueRepo.
            if (-not $IssueRepo) { $IssueRepo = $tracker.repo }
            Write-Output "Auto-created issue #$effectiveIssue in $($tracker.repo) for $taskId"
        }
    }
    elseif ($effectiveIssue -le 0 -and $LinkExistingIssue -gt 0) {
        # T1138/#1148: an explicit canonical-issue binding works without -AutoIssue too.
        if (-not $tracker) {
            throw "Cannot link existing issue: no issue tracker configured. Run 'harness.ps1 init -Project <path> -IssueRepo <owner/repo>' or pass -IssueRepo. (T1138/#1148)"
        }
        $effectiveIssue = [int]$LinkExistingIssue
        if (-not $IssueRepo) { $IssueRepo = $tracker.repo }
        Write-Output "Linked existing issue #$effectiveIssue in $($tracker.repo) for $taskId (T1138/#1148: -LinkExistingIssue)"
    }

    # Fail-closed / loud warning when no issue linkage (T449/#558).
    # Backward compat: existing projects without a configured tracker are allowed
    # but warned loudly (they can pass -NoIssueCheck to silence). Projects WITH a
    # configured tracker are fail-closed to prevent the unlinked-task gap (T001-T017).
    if ($effectiveIssue -le 0 -and -not $AutoIssue -and -not $NoIssueCheck) {
        $configured = Read-IssueTrackerConfig -ProjectPath $ProjectPath
        if ($configured) {
            # Tracker is configured but caller didn't provide issue/auto-issue. Fail closed.
            throw "Issue-first enforcement (T449/#558): tracker '$($configured.repo)' is configured but no issue was linked. Pass -AutoIssue to create an issue automatically, or -Issue/-IssueNumber to link an existing issue, or -NoIssueCheck to override explicitly."
        }
        # No tracker configured: loud warning (backward compat for legacy projects).
        Write-Warning "Issue-first enforcement (T449/#558): no issue tracker configured and task '$taskId' has no linked issue. Configure tracker via 'harness.ps1 init -Project <path> -IssueRepo <owner/repo>' or pass -NoIssueCheck to silence. This task will be created WITHOUT issue linkage."
    }

    # T361 (issue #442): task-scope isolation - a project-local harness copy
    # must not create harness/factory tasks or canonical-repo issue links.
    if ($IssueRepo -and $effectiveIssue -le 0) { throw '-IssueRepo requires -Issue/-IssueNumber (or -AutoIssue)' }
    $scopeIssue = ''
    if ($effectiveIssue -gt 0) { $scopeIssue = $(if ($IssueRepo) { "$IssueRepo#$effectiveIssue" } else { "#$effectiveIssue" }) }
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $taskId -IssueTarget $scopeIssue

    $depList = @(ConvertTo-NameList -Value $Deps -Name 'Deps')
    foreach ($d in $depList) {
        if (-not ($State.tasks | Where-Object { $_.id -eq $d })) { throw "Dependency not found: $d" }
    }
    # CorrectiveOf: records a corrective relationship WITHOUT a hard dep edge.
    # A corrective must never gate on the task it corrects (reopening the parent
    # would wedge the corrective - the T232/T230 failure mode).
    $correctiveOfId = $null
    if ($CorrectiveOf) {
        $correctiveOfId = $CorrectiveOf.Trim()
        if ($correctiveOfId -eq $taskId) { throw "CorrectiveOf cannot reference the task itself: $taskId" }
        if (-not ($State.tasks | Where-Object { $_.id -eq $correctiveOfId })) { throw "CorrectiveOf target not found: $correctiveOfId" }
        if ($depList -contains $correctiveOfId) {
            throw "CorrectiveOf '$correctiveOfId' must not also be listed in -Deps (a corrective must not gate on the task it corrects)"
        }
    }
    # Task kind presets declared verify stages at add time (explicit -Verify wins).
    $taskKindValue = $null
    if ($TaskKind) { $taskKindValue = $TaskKind.Trim().ToLowerInvariant() }
    $verifyStages = $null
    $normalizedVerify = ConvertTo-VerifyStages -Value $Verify
    if ($null -ne $normalizedVerify) {
        $verifyStages = @($normalizedVerify)
    }
    elseif ($taskKindValue) {
        switch ($taskKindValue) {
            'doc-only' { $verifyStages = @(1, 6) }
            'docs'     { $verifyStages = @(1, 6); $taskKindValue = 'doc-only' }
            'doc'      { $verifyStages = @(1, 6); $taskKindValue = 'doc-only' }
            'code'     { $verifyStages = @(1, 2, 3, 4, 5, 6) }
            default    { throw "Unknown -TaskKind '$TaskKind'. Supported: doc-only (or docs/doc), code" }
        }
    }
    if (-not $verifyStages) { $verifyStages = @(1, 2, 3, 4, 5, 6) }
    $fileList = @(Normalize-FileList -List $Files)
    # T032 (issue #84): expected tool operations - the receipt-gate contract.
    # Validated eagerly (grammar errors refuse at add, not at impl-done time).
    $receiptOpsList = @()
    if ($ReceiptOps) { $null = Parse-ReceiptOps $ReceiptOps; $receiptOpsList = @($ReceiptOps -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }

    # T239 (issue #331): optional GitHub issue linkage (opt-in). Validate and
    # fail closed on duplicate mapping against other open/ready (non-terminal)
    # tasks so one issue number never maps to two active tasks.
    # T449 (#558): uses $effectiveIssue (resolved from -Issue/-IssueNumber/-AutoIssue).
    $issueNum = 0
    if ($effectiveIssue -ne 0) {
        if ($effectiveIssue -lt 0) { throw "Issue number must be a positive integer: $effectiveIssue" }
        $issueNum = [int]$effectiveIssue
        # T1286 (#1286): dup-mapping scan must not bare-cast a non-scalar issue
        # field (a JSON array deserializes to System.Object[] and [int] on it
        # throws #1286's conversion error). Such tasks cannot match the incoming
        # issue number and are skipped here; the schema/rebuild path upstream is
        # what rejects corrupt snapshots fail-closed.
        $dup = @()
        foreach ($o in @($State.tasks)) {
            if (-not $o -or $o.id -eq $taskId -or $null -eq $o.issue) { continue }
            if ($o.status -in @('Completed', 'Failed')) { continue }
            try { if ((ConvertTo-SafeIssueNumber $o.issue 'issue' ([string]$o.id)) -eq $issueNum) { $dup += $o } } catch { continue }
        }
        if ($dup.Count -gt 0) {
            $dupIds = ($dup | ForEach-Object { [string]$_.id }) -join ','
            throw "Issue #$issueNum is already linked to open task(s): $dupIds (duplicate mapping refused)"
        }
    }

    # T449 (#558): record issue linkage in description (acceptance: "writes the issue
    # number into the task description") without clobbering existing description.
    $descOut = $Desc
    if ($issueNum -gt 0) {
        $issueTag = "Issue: #$issueNum"
        if ($IssueRepo) { $issueTag = "Issue: $IssueRepo#$issueNum" }
        if (-not $descOut) { $descOut = $issueTag }
        elseif ($descOut -notmatch '(?i)(^|\s)Issue:\s*#?\d+') { $descOut = "$descOut`n$issueTag" }
    }
    # T1138 (#1148): record an explicit -ConfirmNewIssue override reason on the task.
    if ($dedupOverrideNote) {
        if (-not $descOut) { $descOut = $dedupOverrideNote }
        else { $descOut = "$descOut`n$dedupOverrideNote" }
    }

    $task = [ordered]@{
        id           = $taskId
        title        = $Title
        description  = $descOut
        outcome      = $Outcome
        accept       = $Accept
        agent        = $(if ($Agent) { $Agent } else { 'implementer' })
        deps         = $depList
        priority     = $Priority
        status       = 'Pending'
        files        = $fileList
        verify       = $verifyStages
        attempts     = 0
        maxAttempts  = 3
        verification = @()
        handoff      = $null
        usage        = $null
        deliverables = @()
        blockReason  = $null
        paused       = [bool]$Paused
        notes        = $null
        receiptOps   = $receiptOpsList   # T032 (issue #84): empty = gate dormant
        correctiveOf = $correctiveOfId    # T236: corrective link (no hard dep edge)
        taskKind     = $taskKindValue     # T236: task kind preset (e.g. doc-only)
        issue        = $(if ($issueNum -gt 0) { $issueNum } else { $null }) # T239 (#331): linked GitHub issue (null = none)
        issueRepo    = $(if ($issueNum -gt 0 -and $IssueRepo) { $IssueRepo } else { $null }) # T449 (#558): tracker/repo the issue belongs to
        createdAt    = Get-UtcNowStamp
        updatedAt    = Get-UtcNowStamp
    }
    $State.tasks += $task
    # P008 (issue #5): journal-first ordering (see Sync-Statuses). The detail carries
    # EVERY add field (agent/priority/desc/outcome/accept included) so a
    # journal-derived rebuild (IMP-005) can reconstruct the task losslessly.
    # T032 (issue #84): receiptOps rides on the add event (trailing optional group,
    # only when non-empty - pre-2.1.6 detail formats stay byte-identical).
    $addDetail = "title='$Title' deps=[$($depList -join ',')] files=[$($fileList -join ',')] verify=[$($verifyStages -join ',')] agent=$($task.agent) priority=$($task.priority) desc='$($task.description)' outcome='$($task.outcome)' accept='$($task.accept)'"
    if ($receiptOpsList.Count) { $addDetail += " receiptOps=[$($receiptOpsList -join ',')]" }
    if ($correctiveOfId) { $addDetail += " correctiveOf=$correctiveOfId" }
    if ($taskKindValue) { $addDetail += " taskKind=$taskKindValue" }
    if ($issueNum -gt 0) { $addDetail += " issue=#$issueNum" }
    if ($issueNum -gt 0 -and $IssueRepo) { $addDetail += " issueRepo=$IssueRepo" }
    if ($dedupOverrideNote) { $addDetail += " dedupOverride='$Reason'" }
    Write-Journal $harnessDir 'add' $taskId $addDetail
    Write-State $State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir
    $new = Find-Task $State $taskId
    Write-Output "$taskId -> $($new.status)"
}

function Sync-Only {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T361 (issue #442): board-wide mutation - refuse a project-local board
    # carrying canonical harness task ids.
    Assert-TaskScopeBoard -ProjectPath $ProjectPath
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
}

function Sync-Issues {
    # T449 (#558): reconcile board <-> issue tracker.
    # - tasks missing issues: create issues (with mandatory Tnnn: title prefix) and link them
    # - closed/open mismatches: report
    # Hermetic in tests via -GhExe mock seam.
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-TaskScopeBoard -ProjectPath $ProjectPath
    $State = Read-State $harnessDir
    # T1286 (#1286): validate every task's issue linkage BEFORE any mutation
    # (Sync-Statuses promotions, issue creation, journal/state writes) so a
    # non-scalar issue field fails closed with a field-level diagnostic and
    # leaves the board byte-identical. Test-StateSchema normally rebuilds such
    # snapshots from the journal first; this is the runtime safety net for
    # values that still reach us.
    foreach ($t in @($State.tasks)) {
        $ti = Get-TaskField -Task $t -Name 'issue'
        if ($null -ne $ti -and [string]$ti -ne '') { $null = ConvertTo-SafeIssueNumber $ti 'issue' ([string](Get-TaskField -Task $t -Name 'id')) }
    }
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir

    $tracker = Resolve-IssueTracker -ProjectPath $ProjectPath -ExplicitRepo $IssueRepo
    if (-not $tracker) {
        throw "sync -SyncIssues (T449/#558): no issue tracker configured. Run 'harness.ps1 init -Project <path> -IssueRepo <owner/repo>' or pass -IssueRepo."
    }

    $issues = @(Get-HarnessIssueList -Repo $tracker.repo)
    $byNumber = @{}
    foreach ($it in $issues) { if ($it -and $it.number) { $byNumber[(ConvertTo-SafeIssueNumber $it.number 'number')] = $it } }

    $created = New-Object System.Collections.Generic.List[object]
    $mismatches = New-Object System.Collections.Generic.List[string]
    $missing = New-Object System.Collections.Generic.List[string]
    $dirty = $false

    foreach ($t in @($State.tasks)) {
        $tid = [string]$t.id
        $issueNum = 0
        if ($null -ne $t.issue -and [string]$t.issue -ne '') { $issueNum = ConvertTo-SafeIssueNumber $t.issue 'issue' $tid }

        if ($issueNum -le 0) {
            $missing.Add($tid) | Out-Null
            # Create missing issue (T449 acceptance: "tasks missing issues get created").
            $issueTitle = "${tid}: $($t.title)"
            $issueBody = @(
                "Task: $tid"
                "Title: $($t.title)"
                "Status: $($t.status)"
                $(if ($t.description) { "Description: $($t.description)" } else { "Description: (none)" })
                ''
                '_Created by harness.ps1 sync -SyncIssues (T449/#558)._'
            ) -join "`n"
            # T1138 (#1148): sync -SyncIssues is the backfill path for tasks that
            # already exist without a link; it creates the missing issue for each
            # task (T449/#558). The dedup gate targets user-initiated add -AutoIssue,
            # so skip it here (otherwise sibling titles like 'T001: Legacy one' /
            # 'T002: Legacy two' would cross-collide on shared tokens).
            $newNum = New-HarnessIssue -Repo $tracker.repo -Title $issueTitle -Body $issueBody -SkipDedup
            $t.issue = [int]$newNum
            if ($t -is [System.Collections.IDictionary]) { $t['issueRepo'] = $tracker.repo }
            else { $t | Add-Member -NotePropertyName issueRepo -NotePropertyValue $tracker.repo -Force }
            # Also annotate description
            $tag = "Issue: $($tracker.repo)#$newNum"
            if (-not $t.description) { $t.description = $tag }
            elseif ([string]$t.description -notmatch '(?i)(^|\s)Issue:\s*#?\d+') { $t.description = "$($t.description)`n$tag" }
            $t.updatedAt = Get-UtcNowStamp
            $created.Add([pscustomobject]@{ task = $tid; issue = [int]$newNum }) | Out-Null
            $byNumber[[int]$newNum] = @{ number = [int]$newNum; state = 'open'; title = $issueTitle }
            $dirty = $true
            continue
        }

        # Reconcile existing linked issue.
        if ($byNumber.ContainsKey($issueNum)) {
            $iss = $byNumber[$issueNum]
            $istate = ([string]$iss.state).ToLowerInvariant()
            $tstatus = [string]$t.status
            $isClosed = $istate -in @('closed','completed')
            $taskDone = $tstatus -in @('Completed','Failed')
            $taskActive = $tstatus -in @('Pending','Ready','Assigned','InProgress','AwaitingVerification','Verified','Blocked')
            if ($isClosed -and $taskActive) {
                $mismatches.Add("MISMATCH: ${tid} -> issue #$issueNum is $istate but task status is $tstatus") | Out-Null
            }
            elseif (-not $isClosed -and $tstatus -eq 'Completed') {
                $mismatches.Add("MISMATCH: ${tid} -> issue #$issueNum is $istate but task status is Completed") | Out-Null
            }
        }
        else {
            # Linked issue not found in tracker list (may be in another repo or deleted). Report only.
            $mismatches.Add("MISSING-ISSUE: ${tid} links issue #$issueNum but it was not found in $($tracker.repo)") | Out-Null
        }
    }

    if ($dirty) {
        # Journal-first (P008): record the sync-issues mutation before writing state.
        $createdPairs = ($created | ForEach-Object { "$($_.task)=#$($_.issue)" }) -join ','
        Write-Journal $harnessDir 'sync-issues' '' "repo=$($tracker.repo) created=[$createdPairs] missing=$($missing.Count) mismatches=$($mismatches.Count)"
        $State.updatedAt = Get-UtcNowStamp
        Write-State $State $harnessDir
    }

    # Report
    Write-Output "sync-issues: repo=$($tracker.repo) tasks=$(@($State.tasks).Count) missing=$($missing.Count) created=$($created.Count) mismatches=$($mismatches.Count)"
    if ($missing.Count -gt 0) {
        Write-Output "Missing issue links (T001-T017-style gap): $($missing -join ',')"
    }
    foreach ($c in $created) { Write-Output "CREATED: $($c.task) -> #$($c.issue) ($($tracker.repo))" }
    foreach ($m in $mismatches) { Write-Output $m }
    if ($missing.Count -eq 0 -and $mismatches.Count -eq 0) { Write-Output 'OK: all tasks linked and no state mismatches detected.' }
}

function List-Tasks {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir
    $tasks = $State.tasks
    if ($Status) { $tasks = @($tasks | Where-Object { $_.status -eq $Status }) }
    if ($Json) {
        $tasks | ConvertTo-Json -Depth 10
        return
    }
    if (-not $tasks -or $tasks.Count -eq 0) { Write-Output 'No tasks.'; return }
    $tasks | ForEach-Object { [pscustomobject]@{ k = '{0:00}-{1}' -f [int]$_.priority, [string]$_.id; t = $_ } } |
        Sort-Object k | ForEach-Object { $_.t } |
        ForEach-Object { [pscustomobject]@{ id = $_.id; status = $_.status; agent = $_.agent; priority = $_.priority; attempts = $_.attempts; title = $_.title } } |
        Format-Table -AutoSize
}

function Test-ServiceReachable {
    # Deterministic reachability probe: any HTTP response (even 4xx/5xx/auth)
    # proves the service is up and answering; only connection-level failures
    # (refused / DNS / timeout) count as unreachable. No GPU metrics involved.
    param([string]$Url, [int]$TimeoutSec = 5)
    try {
        $null = Invoke-RestMethod -Uri $Url -Method Get -TimeoutSec $TimeoutSec -ErrorAction Stop
        return $true
    }
    catch {
        $ex = $_.Exception
        # PS7: status-code errors (HttpResponseException) mean the service answered.
        if ($ex.GetType().Name -eq 'HttpResponseException') { return $true }
        # PS5.1: WebException with a Response = HTTP status received.
        if ($ex -is [System.Net.WebException]) { return ($null -ne $ex.Response) }
        return $false
    }
}

function Get-NextTasks {
    param([string]$ProjectPath, [string]$Locality = '', [string]$RequestedModel = '', [string]$RequestedProvider = '')
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # C004: engine pin gate - refuse dispatch when the live engine violates the pin.
    $pinMsg = Get-EnginePinViolation -HarnessDir $harnessDir
    if ($pinMsg) { throw $pinMsg }
    # T030 (issue #82): global pause gate.
    $gpPath = Get-GlobalPauseStatePath
    $gp = Read-GlobalPauseState -Path $gpPath
    if ($gp.paused) {
        if ($Json) { [ordered]@{ inFlight = 0; maxParallel = 0; paused = $true; note = 'GLOBAL PAUSE ACTIVE'; tasks = @() } | ConvertTo-Json -Depth 10; return }
        Write-Output 'GLOBAL PAUSE ACTIVE: factory execution is globally paused. No dispatch. Resume with global-play / /play.'
        return
    }
    # T1081 (issue #1057): stop-all sentinel gate (fail closed on corrupt marker).
    $saPath = Get-StopAllStatePath
    $sa = Read-StopAllState -Path $saPath
    if ($sa.active) {
        $saDetail = "op=next reason='$($sa.reason)' setAt='$($sa.set_at)' fail_closed=$($sa.fail_closed)"
        if (Test-Path -LiteralPath $harnessDir) { Write-Journal $harnessDir 'stop-all-block' '' $saDetail }
        if ($sa.fail_closed) {
            throw "STOP-ALL ACTIVE (fail closed): stop-all marker is unreadable/corrupt at '$($sa.path)': $($sa.error). No dispatch. Recovery: inspect/repair or remove the marker only after confirming no stop-all is intended, or clear with tools/global-pause.ps1 -ClearStopAll (refuses corrupt markers)."
        }
        $saReason = if ($sa.reason) { $sa.reason } else { '(none)' }
        $saSetAt = if ($sa.set_at) { $sa.set_at } else { '(unknown)' }
        if ($Json) {
            [ordered]@{ inFlight = 0; maxParallel = 0; paused = $true; stop_all_active = $true; stop_all_reason = $saReason; stop_all_set_at = $saSetAt; note = 'STOP-ALL ACTIVE'; tasks = @() } | ConvertTo-Json -Depth 10
            return
        }
        Write-Output "STOP-ALL ACTIVE: all factory execution is stopped (reason='$saReason', setAt='$saSetAt'). No dispatch. Clear with tools/global-pause.ps1 -ClearStopAll only after reconciling child sessions."
        return
    }
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir

    # Health-aware admission gate (opt-in via init -HealthUrl; absent = unchanged).
    $healthNote = $null
    $refuse = $false
    if ($State.health -and $State.health.enabled) {
        $nowU = Get-UtcNowDateTime   # T1158: tz-immune UTC (Get-Date shifts on corrupt tzdata)
        $last = $null
        if ($State.health.lastProbe) { $last = [datetime]$State.health.lastProbe }
        $probeStale = ($null -eq $last) -or (($nowU - $last).TotalSeconds -gt [int]$State.health.ttlSec)
        if ($probeStale) {
            $ok = Test-ServiceReachable -Url $State.health.url
            $State.health.lastProbe = $nowU.ToString('o')
            $State.health.lastOk = $ok
            # I85D: journal-first (P008) - the probe result is journalled BEFORE the
            # cache write. The cache itself stays deliberately NON-replayed (a rebuild
            # leaves it empty so the next dispatch re-probes - see README); only the
            # write ORDER changed.
            Write-Journal $harnessDir 'health-probe' '' "url=$($State.health.url) reachable=$ok"
            Write-State $State $harnessDir
        }
        if (-not $State.health.lastOk) {
            if ($State.health.failOpen) {
                $healthNote = 'health probe: service unreachable - dispatching anyway (failOpen=true)'
                Write-Journal $harnessDir 'health-warn' '' $healthNote
            }
            else {
                $refuse = $true
                $healthNote = 'health probe: service unreachable - dispatch paused; queued work resumes automatically when capacity returns (failOpen=false)'
                Write-Journal $harnessDir 'health-refuse' '' $healthNote
            }
        }
    }
    if ($refuse) {
        if ($Json) { [ordered]@{ inFlight = @(Get-InFlightTasks $State).Count; maxParallel = $State.maxParallel; refused = $true; note = $healthNote; tasks = @() } | ConvertTo-Json -Depth 10; return }
        Write-Output "Dispatch paused: $healthNote"
        return
    }

    $inFlight = @(Get-InFlightTasks $State)
    $slots = [Math]::Max(0, $State.maxParallel - $inFlight.Count)
    # T076 (#168): also respect global active-agent budget.
    # T1396 (#1408): the cap is the board .harness/tasks.json maxParallel via the
    # shared resolver; a stored maxTotal in the budget state is never authoritative.
    $budgetActive = Get-AgentBudgetActiveCount -HarnessDir $harnessDir
    $budgetMax = [int](Get-BoardMaxParallel -Project $ProjectPath)
    $budgetSlots = [Math]::Max(0, $budgetMax - $budgetActive)
    $slots = [Math]::Min($slots, $budgetSlots)
    # T1107 (#1083) / D-249: host-local worker cap (default 2). Local candidates
    # are bounded by free local slots; remote candidates keep the global slots.
    $localActive = Get-AgentBudgetLocalActiveCount -HarnessDir $harnessDir
    $localMax = Get-AgentBudgetLocalMax -HarnessDir $harnessDir
    $localSlots = [Math]::Max(0, $localMax - $localActive)
    if ($Count -gt 0) { $slots = [Math]::Min($slots, $Count) }

    # NB: PS 5.1 Sort-Object misorders hashtables; project through PSCustomObject
    # wrappers so dispatch order is deterministic on every edition.
    $candidates = @($State.tasks | Where-Object { $_.status -eq 'Ready' } |
        ForEach-Object { [pscustomobject]@{ k = '{0:00}-{1}' -f [int]$_.priority, [string]$_.id; t = $_ } } |
        Sort-Object k | ForEach-Object { $_.t })
    $selected = @()
    $selectedLocal = 0
    foreach ($t in $candidates) {
        if ($selected.Count -ge $slots) { break }
        $candLoc = Get-TaskDispatchLocality -Task $t -ExplicitLocality $Locality -ExplicitModel $RequestedModel -ExplicitProvider $RequestedProvider
        $candIsLocal = ($candLoc.locality -eq 'local')
        if ($candIsLocal -and $selectedLocal -ge $localSlots) { continue }
        $conflicts = Test-FileConflict $State $t
        if ($conflicts.Count -gt 0) { continue }
        $selected += $t
        if ($candIsLocal) { $selectedLocal++ }
    }
    if ($Json) {
        $out = [ordered]@{ inFlight = $inFlight.Count; maxParallel = $State.maxParallel; localMax = $localMax; localActive = $localActive; localSlots = $localSlots; tasks = $selected }
        if ($healthNote) { $out['healthNote'] = $healthNote }
        $out | ConvertTo-Json -Depth 10
        return
    }
    Write-Output "In flight: $($inFlight.Count)/$($State.maxParallel)  (dispatchable slots: $slots; local slots: $localSlots)"
    if ($healthNote) { Write-Output "NOTE: $healthNote" }
    if ($selected.Count -eq 0) { Write-Output 'No dispatchable tasks (dependencies unmet, file conflicts, or no free slots).' }
    $selected |
        ForEach-Object { [pscustomobject]@{ id = $_.id; status = $_.status; agent = $_.agent; priority = $_.priority; title = $_.title } } |
        Format-Table -AutoSize
}

function Get-EnginePinViolation {
    # C004 (issue #25): .harness\engine-pin - '>=X.Y[.Z]' minimum or exact 'X.Y[.Z]'.
    # Returns $null when satisfied (or unpinned); otherwise a refusal reason (fail-safe).
    param([string]$HarnessDir)
    $pinPath = Join-Path $HarnessDir 'engine-pin'
    if (-not (Test-Path -LiteralPath $pinPath)) { return $null }
    $pin = (Get-Content -LiteralPath $pinPath -Raw).Trim()
    if (-not $pin) { return "engine-pin is empty - refusing dispatch (fail-safe; delete the file to unpin)" }
    $engine = [version]$script:EngineVersion
    if ($pin -match '^>=(\d+(?:\.\d+){0,2})$') {
        $req = [version]$Matches[1]
        if ($engine -lt $req) { return "engine-pin requires >= v$req but live engine is v$($script:EngineVersion)" }
        return $null
    }
    if ($pin -match '^(\d+(?:\.\d+){0,2})$') {
        $parts = $Matches[1].Split('.')
        while ($parts.Length -lt 3) { $parts += '0' }
        $req = [version]($parts -join '.')
        if ($engine -ne $req) { return "engine-pin requires exact v$req but live engine is v$($script:EngineVersion) (newer/incompatible engines are refused; adjust the pin to adopt a new engine)" }
        return $null
    }
    return "engine-pin format not recognised: '$pin' (use '>=X.Y[.Z]' or exact 'X.Y[.Z]') - refusing dispatch (fail-safe)"
}

# ---------------------------------------------------------------- T361 (issue #442): task-scope isolation guard
# A session whose active project is a project-local copy of the harness must
# never create, claim, start, verify or complete harness/factory tasks (Tnnn
# ids owned by the canonical harness board) nor target the canonical repo's
# issues/PRs. Project-local boards hold only that project's own tasks, scoped
# to that project's own issue tracker.
#
# The decision is deterministic and hermetic: every environmental input is a
# parameter (project path, git remote, engine-pin, factory manifest,
# canonical-source marker, canonical board ids, target task/issue). No network,
# no gh, no clock - identical inputs always produce the identical result. The
# canonical source is detected by MARKER (git remote slug / canonical-source
# config / explicit -CanonicalSource), never by a hardcoded machine path.

$script:CanonicalHarnessSlug = 'Blueblade11/oc-factory-whip'

function ConvertTo-GitRemoteSlug {
    # 'owner/repo' from a git remote URL (https/ssh/scp-like) or from an
    # already-normalised slug. $null when the value is not recognisable.
    param([string]$Remote)
    if (-not $Remote) { return $null }
    $r = ($Remote.Trim() -replace '\\', '/')
    if (-not $r) { return $null }
    if ($r -match '^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$') { return $r }
    $r = $r -replace '^git@[^:]+:', ''
    $r = $r -replace '^[A-Za-z][A-Za-z0-9+.-]*://[^/]+/', ''
    $r = $r -replace '\.git$', ''
    $r = $r.Trim('/')
    if ($r -match '^(?<owner>[A-Za-z0-9][A-Za-z0-9-]*)/(?<repo>[A-Za-z0-9_.-]+)$') { return "$($Matches.owner)/$($Matches.repo)" }
    return $null
}

function Get-ProjectGitRemoteSlug {
    # Origin remote of the project checkout as 'owner/repo'; $null when git is
    # unavailable, the path is not a repository, or there is no origin remote.
    # Read-only, no network. The cheap .git existence check keeps non-repo
    # projects (ordinary boards) from spawning git at all.
    param([string]$ProjectRoot)
    if (-not $ProjectRoot) { return $null }
    if (-not (Test-Path -LiteralPath (Join-Path $ProjectRoot '.git'))) { return $null }
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return $null }
    try {
        $out = & git -C $ProjectRoot remote get-url origin 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $out) { return $null }
        return (ConvertTo-GitRemoteSlug ([string](@($out)[0])))
    }
    catch { return $null }
}

# ---------------------------------------------------------------- T449 (#558): issue-first enforcement helpers
# Tracker config is recorded in .harness/PROJECT.md as a small machine-readable
# block. The gh CLI is invoked only through Invoke-HarnessGh so tests can swap the
# executable (-GhExe) for a hermetic mock (no real GitHub API calls in tests).

function Get-HarnessProjectDocPath {
    param([string]$ProjectPath)
    return (Join-Path $ProjectPath '.harness\PROJECT.md')
}

function Read-IssueTrackerConfig {
    # Returns @{ repo=<string>; visibility=<string> } or $null when not configured.
    param([string]$ProjectPath)
    $doc = Get-HarnessProjectDocPath -ProjectPath $ProjectPath
    if (-not (Test-Path -LiteralPath $doc)) { return $null }
    $raw = Get-Content -LiteralPath $doc -Raw -Encoding UTF8
    $repo = $null
    $vis = $null
    # Accept lines like "- Repo: owner/repo" or "Repo: owner/repo" (case-insensitive).
    $mRepo = [regex]::Match($raw, '(?im)^\s*-?\s*Repo\s*:\s*([A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+)\s*$')
    if ($mRepo.Success) { $repo = $mRepo.Groups[1].Value.Trim() }
    $mVis = [regex]::Match($raw, '(?im)^\s*-?\s*Visibility\s*:\s*(public|private|internal)\s*$')
    if ($mVis.Success) { $vis = $mVis.Groups[1].Value.Trim().ToLowerInvariant() }
    if (-not $repo) { return $null }
    return @{ repo = $repo; visibility = $vis }
}

function Write-IssueTrackerConfig {
    # Idempotently writes/updates the "## Issue Tracker" section in PROJECT.md.
    param([string]$ProjectPath, [string]$Repo, [string]$Visibility)
    if (-not $Repo) { throw 'Issue tracker repo is required (owner/repo).' }
    $slug = ConvertTo-GitRemoteSlug $Repo
    if (-not $slug) { throw "Invalid issue tracker repo slug: '$Repo' (expected owner/repo)." }
    $visNorm = $null
    if ($Visibility) {
        $v = $Visibility.Trim().ToLowerInvariant()
        if ($v -notin @('public','private','internal')) { throw "Invalid -IssueVisibility '$Visibility' (expected public|private|internal)." }
        $visNorm = $v
    }
    $doc = Get-HarnessProjectDocPath -ProjectPath $ProjectPath
    $dir = Split-Path -Parent $doc
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $content = ''
    if (Test-Path -LiteralPath $doc) { $content = Get-Content -LiteralPath $doc -Raw -Encoding UTF8 }
    $block = @(
        '## Issue Tracker',
        '',
        "- Repo: $slug",
        "- Visibility: $(if ($visNorm) { $visNorm } else { 'unknown' })",
        '',
        '<!-- T449 (#558): issue-first enforcement. `harness.ps1 add` auto-links issues against this tracker; `sync -SyncIssues` reconciles board <-> tracker. -->'
    ) -join "`n"
    $pattern = '(?ms)^## Issue Tracker\s*$.*?(?=^## |\z)'
    if ($content -match $pattern) {
        $content = [regex]::Replace($content, $pattern, ($block + "`n"))
    }
    else {
        if ($content -and -not $content.EndsWith("`n")) { $content += "`n" }
        $content += "`n" + $block + "`n"
    }
    Set-Content -LiteralPath $doc -Value $content -Encoding UTF8
    return @{ repo = $slug; visibility = $(if ($visNorm) { $visNorm } else { 'unknown' }) }
}

function Invoke-HarnessGh {
    # Single gh seam. Returns @{ Exit=<int>; Out=<string>; Err=<string> }.
    # Never throws on non-zero exit; callers decide. $script:GhExe is set from -GhExe.
    param([string[]]$GhArgs, [string]$WorkDir)
    $exe = $script:GhExe
    if (-not $exe) { $exe = 'gh' }
    $out = ''
    $err = ''
    $exit = 0
    try {
        $prevEAP = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            # Support mock as a .ps1 script (run via pwsh -File) or as an executable/command name.
            if ($exe -match '(?i)\.ps1$') {
                $result = & pwsh -NoProfile -File $exe @GhArgs 2>&1
            }
            else {
                $result = & $exe @GhArgs 2>&1
            }
            $exit = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = $prevEAP }
        $out = ($result | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n"
        $err = ($result | Where-Object { $_ -is [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" }) -join "`n"
        if (-not $out -and $result) { $out = ($result | ForEach-Object { "$_" }) -join "`n" }
    }
    catch {
        $exit = if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) { $LASTEXITCODE } else { 1 }
        $err = $_.Exception.Message
    }
    return @{ Exit = $exit; Out = $out; Err = $err }
}

function Resolve-IssueTracker {
    # Resolves the tracker for a project. Returns @{ repo; visibility; source } or $null.
    param([string]$ProjectPath, [string]$ExplicitRepo)
    if ($ExplicitRepo) {
        $slug = ConvertTo-GitRemoteSlug $ExplicitRepo
        if (-not $slug) { throw "Invalid -IssueRepo '$ExplicitRepo' (expected owner/repo)." }
        return @{ repo = $slug; visibility = $null; source = 'param' }
    }
    $cfg = Read-IssueTrackerConfig -ProjectPath $ProjectPath
    if ($cfg) { return @{ repo = $cfg.repo; visibility = $cfg.visibility; source = 'project' } }
    # Fallback: git origin (convenience) - but only as a hint, not a configured tracker.
    return $null
}

function New-HarnessIssue {
    # Creates a GitHub issue and returns the issue number (int). Throws on failure.
    # T1138 (#1148): issue-search-before-create dedup gate. Searches the repo's
    # issue history (state=all) before creating and FAILS CLOSED when a
    # candidate title matches, unless the caller passes -ConfirmedNew -Reason
    # <why> (explicit override) or -SkipDedup (internal, already gated / sync).
    param([string]$Repo, [string]$Title, [string]$Body, [switch]$ConfirmedNew, [string]$Reason = '', [switch]$SkipDedup)
    if (-not $SkipDedup) {
        if ($ConfirmedNew -and [string]::IsNullOrWhiteSpace($Reason)) {
            throw "T1138/#1148: -ConfirmedNew requires -Reason <why> (explicit override reason)."
        }
        $dedup = Get-HarnessIssueDupCandidates -Repo $Repo -Title $Title
        if ($dedup.Error) {
            throw "T1138/#1148: issue-search-before-create FAIL-CLOSED - could not search '$Repo' before creating an issue: $($dedup.Error)"
        }
        $cands = @($dedup.Candidates)
        if ($cands.Count -gt 0 -and -not $ConfirmedNew) {
            $lines = @($cands | ForEach-Object { "  #$($_.Number) [$($_.State)] $($_.Title) (overlap=$($_.Overlap), ratio=$($_.Ratio))" })
            throw ("T1138/#1148: issue-search-before-create REFUSED - $($cands.Count) existing issue candidate(s) already match '$Title' in ${Repo}:`n" + ($lines -join "`n") + "`nPass -ConfirmNewIssue -Reason <why> to file anyway, or -LinkExistingIssue <n> to bind a canonical issue.")
        }
        if ($cands.Count -gt 0 -and $ConfirmedNew) {
            # Write-Host (not Write-Output): New-HarnessIssue returns the issue
            # number, so the override note must not pollute the return value.
            Write-Host "issue-dedup OVERRIDE - $($cands.Count) candidate(s) matched '$Title'; filing anyway with -ConfirmNewIssue -Reason: $Reason"
        }
    }
    $ghArgs = @('issue','create','--repo', $Repo, '--title', $Title, '--body', $Body)
    $r = Invoke-HarnessGh -GhArgs $ghArgs
    if ($r.Exit -ne 0) {
        $msg = if ($r.Err) { $r.Err } else { $r.Out }
        throw "gh issue create failed (exit $($r.Exit)) for '$Repo': $msg"
    }
    # Parse issue number from URL or output (e.g. https://github.com/owner/repo/issues/123)
    $text = (($r.Out | Out-String) + "`n" + ($r.Err | Out-String)).Trim()
    $m = [regex]::Match($text, '/issues/(\d+)')
    if (-not $m.Success) { $m = [regex]::Match($text, '(?m)#(\d+)\s*$') }
    if (-not $m.Success) { $m = [regex]::Match($text, '(?<!\d)(\d+)(?!\d)') }
    if (-not $m.Success) { throw "gh issue create returned no parseable issue number for '$Repo'. Output: $text" }
    return [int]$m.Groups[1].Value
}

function Get-HarnessIssueDupCandidates {
    # T1138 (#1148): deterministic issue-search-before-create scoring. Scores
    # every repo issue (state=all) against $Title by token overlap and
    # substring. Returns @{ Candidates=@(...); Error='' } - Error non-empty
    # means the search FAILED (callers fail closed, never fail open).
    param([string]$Repo, [string]$Title, [int]$Max = 5)
    $issues = $null
    try {
        # Get-HarnessIssueList returns a nested array; flatten one level.
        $raw = Get-HarnessIssueList -Repo $Repo
        $issues = @()
        foreach ($x in @($raw)) {
            if ($null -eq $x) { continue }
            if ($x -is [System.Collections.IEnumerable] -and -not ($x -is [string]) -and -not ($x -is [System.Collections.IDictionary])) {
                foreach ($y in $x) { if ($null -ne $y) { $issues += $y } }
            }
            else { $issues += $x }
        }
    }
    catch {
        return @{ Candidates = @(); Error = "$($_.Exception.Message)" }
    }
    $stop = @('the', 'and', 'for', 'with', 'that', 'this', 'from', 'into', 'are', 'was',
              'were', 'has', 'have', 'had', 'not', 'but', 'all', 'any', 'can', 'will',
              'would', 'should', 'could', 'about', 'after', 'before', 'when', 'then',
              'than', 'them', 'they', 'there', 'here', 'also', 'only', 'just', 'more',
              'most', 'some', 'such', 'each', 'other', 'own', 'same', 'too', 'very',
              'via', 'per', 'use', 'using', 'add', 'fix', 'new', 'task', 'docs')
    $titleText = [regex]::Replace([string]$Title, '(?i)\bT\d{2,5}\b', ' ')
    $titleTokens = @($titleText.ToLowerInvariant() -split '[^a-z0-9.+#]+' | Where-Object { $_.Length -ge 3 -and ($stop -notcontains $_) } | Select-Object -Unique)
    $hits = @()
    foreach ($it in @($issues)) {
        if (-not $it) { continue }
        $candTitle = [string]$it.title
        # T1286 (#1286): heuristic candidate scan - skip items whose number is
        # not a scalar integer instead of bare-casting (a System.Object[] cast
        # throws #1286's conversion error; this function stays tolerant).
        $candNum = 0
        try { $candNum = ConvertTo-SafeIssueNumber $it.number 'number' } catch { continue }
        if ($candNum -le 0) { continue }
        $candText = [regex]::Replace($candTitle, '(?i)\bT\d{2,5}\b', ' ')
        $candTokens = @($candText.ToLowerInvariant() -split '[^a-z0-9.+#]+' | Where-Object { $_.Length -ge 3 -and ($stop -notcontains $_) } | Select-Object -Unique)
        $overlap = 0
        foreach ($tt in $titleTokens) { if ($candTokens -contains $tt) { $overlap++ } }
        $ratio = 0
        if ($titleTokens.Count -gt 0) { $ratio = [double]$overlap / [double]$titleTokens.Count }
        $normTitle = (($titleTokens | Sort-Object) -join ' ')
        $normCand = (($candTokens | Sort-Object) -join ' ')
        $substring = $false
        if ($normTitle -and $normCand) {
            if ($normTitle -eq $normCand) { $substring = $true }
            elseif ($normTitle.Length -ge 8 -and $normCand.Contains($normTitle)) { $substring = $true }
            elseif ($normCand.Length -ge 8 -and $normTitle.Contains($normCand)) { $substring = $true }
        }
        $match = $false
        if ($titleTokens.Count -gt 0 -and ($ratio -ge 0.5 -or $overlap -ge 2 -or $substring)) { $match = $true }
        if ($match) {
            $hits += @{ Number = $candNum; State = [string]$it.state; Title = $candTitle; Overlap = $overlap; Ratio = [Math]::Round($ratio, 2); Substring = $substring }
        }
    }
    $ordered = @($hits | Sort-Object @{ Expression = { $_.Overlap }; Descending = $true }, @{ Expression = { $_.Number }; Descending = $false })
    if ($ordered.Count -gt $Max) { $ordered = @($ordered | Select-Object -First $Max) }
    return @{ Candidates = $ordered; Error = '' }
}

function Get-HarnessIssueList {
    # Returns an array of @{ number=<int>; state=<string>; title=<string> } for the repo.
    param([string]$Repo)
    $r = Invoke-HarnessGh -GhArgs @('issue','list','--repo', $Repo, '--state', 'all', '--limit', '500', '--json', 'number,state,title')
    if ($r.Exit -ne 0) {
        $msg = if ($r.Err) { $r.Err } else { $r.Out }
        throw "gh issue list failed (exit $($r.Exit)) for '$Repo': $msg"
    }
    $raw = ($r.Out | Out-String).Trim()
    if (-not $raw) { return @() }
    $items = $raw | ConvertFrom-Json
    $out = @()
    foreach ($it in @($items)) {
        if ($null -eq $it) { continue }
        # T1286 (#1286): gh output is untrusted input - a "number" that
        # deserializes as System.Object[] must fail closed with a diagnostic
        # instead of the bare [int] conversion crash (#1286).
        $out += @{ number = (ConvertTo-SafeIssueNumber $it.number 'number'); state = [string]$it.state; title = [string]$it.title }
    }
    return ,$out
}

# ---------------------------------------------------------------- T538 (#705): GitHub source-of-truth helpers
# GitHub Issues are the authority for claim/assignment and status. Local tasks.json
# is a mirror. All gh calls go through Invoke-HarnessGh (hermetic mock seam).

function Get-HarnessGhAuthoritative {
    return ($script:SyncFromGitHub -or ($env:HARNESS_GH_AUTHORITATIVE -eq '1'))
}

function Get-TaskField {
    # T907 (#825): read a task field from BOTH dictionary keys and PSObject
    # properties. Read-State parses tasks.json with ConvertFrom-Json -AsHashtable
    # on PS 7+ (OrderedHashtable), where PSObject.Properties['issue'] is $null even
    # though the key exists; PS 5.1 / hand-built task objects are PSCustomObject.
    param([object]$Task, [string]$Name)
    if ($null -eq $Task) { return $null }
    if ($Task -is [System.Collections.IDictionary]) {
        if ($Task.Contains($Name)) { return $Task[$Name] }
        return $null
    }
    $p = $Task.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $null
}

function Resolve-TaskIssueNumber {
    # Returns positive int issue number, or 0 when none.
    param([object]$Task)
    if ($null -ne $Task) {
        $iv = Get-TaskField -Task $Task -Name 'issue'
        if ($null -ne $iv -and [string]$iv -ne '') {
            $n = 0
            try { $n = [int]$iv } catch { $n = 0 }
            if ($n -gt 0) { return $n }
        }
        $desc = [string]$Task.description
        if ($desc) {
            $m = [regex]::Match($desc, '(?im)(?:^|\s)Issue:\s*(?:[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#(\d+)')
            if ($m.Success) { return [int]$m.Groups[1].Value }
        }
    }
    return 0
}

function ConvertTo-SafeIssueNumber {
    # T1286 (#1286): array-safe issue-number normalization for values that may
    # deserialize as System.Object[] (e.g. "issue": [26] in tasks.json or
    # "number": [26] in gh issue-list output). Mirrors Resolve-TaskIssueNumber's
    # [string]+TryParse pattern, but fails CLOSED with a field-level diagnostic
    # instead of degrading: a bare [int] cast on an array throws #1286's
    # "Cannot convert the System.Object[] ..." error, and silently coercing to
    # 0 would hide corrupt linkage. Scalar integers (including 0 = "unlinked")
    # pass through; everything else throws naming the source, the field, the
    # offending shape and the required shape.
    param($Value, [string]$Field = 'issue', [string]$TaskId = '')
    $isCollection = ($Value -is [System.Array]) -or (($Value -is [System.Collections.IEnumerable]) -and ($Value -isnot [string]))
    if (-not $isCollection) {
        $n = 0
        if ([int]::TryParse([string]$Value, [ref]$n)) { return $n }
    }
    $where = if ($TaskId) { "task '$TaskId'" } else { 'issue-list output' }
    $got = if ($null -eq $Value) { 'null' } elseif ($isCollection) { 'Object[]' } else { $Value.GetType().Name }
    throw "T1286 (#1286): $where field '$Field' is not a scalar integer (got $got); required shape: integer or null. Refusing to guess: repair the field to an integer (or null), or run a state-changing command to trigger the journal-derived rebuild of tasks.json from journal.jsonl."
}

function Resolve-TaskIssueRepo {
    # Resolve repo slug for a task. Priority: task.issueRepo, explicit -IssueRepo, project tracker, git origin.
    param([string]$ProjectPath, [object]$Task)
    if ($null -ne $Task) {
        $rv = Get-TaskField -Task $Task -Name 'issueRepo'
        if ($rv) {
            $slug = ConvertTo-GitRemoteSlug ([string]$rv)
            if ($slug) { return $slug }
        }
    }
    $tracker = $null
    try { $tracker = Resolve-IssueTracker -ProjectPath $ProjectPath -ExplicitRepo $IssueRepo } catch { $tracker = $null }
    if ($tracker -and $tracker.repo) { return [string]$tracker.repo }
    # Fallback: try reading config directly
    $cfg = $null
    try { $cfg = Read-IssueTrackerConfig -ProjectPath $ProjectPath } catch { $cfg = $null }
    if ($cfg -and $cfg.repo) { return [string]$cfg.repo }
    return $null
}

function Test-IsTaskIssueBacked {
    # A task is issue-backed when the project declares a tracker (GH-source-of-truth mode)
    # OR the task carries an explicit issueRepo. A bare legacy issue number without a
    # resolvable repo/tracker is treated as local-only link metadata (backward compat).
    param([string]$ProjectPath, [object]$Task)
    $tracker = $null
    try { $tracker = Resolve-IssueTracker -ProjectPath $ProjectPath -ExplicitRepo $IssueRepo } catch { $tracker = $null }
    if ($tracker) { return $true }
    $cfg = $null
    try { $cfg = Read-IssueTrackerConfig -ProjectPath $ProjectPath } catch { $cfg = $null }
    if ($cfg) { return $true }
    if ($null -ne $Task) {
        $rv = Get-TaskField -Task $Task -Name 'issueRepo'
        if ($rv) {
            $slug = ConvertTo-GitRemoteSlug ([string]$rv)
            if ($slug) { return $true }
        }
        # Explicit issue number is issue-backed only when a repo is resolvable.
        $n = Resolve-TaskIssueNumber -Task $Task
        if ($n -gt 0) {
            $resolved = Resolve-TaskIssueRepo -ProjectPath $ProjectPath -Task $Task
            if ($resolved) { return $true }
        }
    }
    return $false
}

function Get-GitHubAgentLabel {
    param([string]$Agent)
    if (-not $Agent) { return 'agent:unknown' }
    # Sanitize for GitHub label (max 50 chars, safe chars only)
    $s = ($Agent.ToLowerInvariant() -replace '[^a-z0-9._-]', '-').Trim('-')
    if (-not $s) { $s = 'unknown' }
    if ($s.Length -gt 40) { $s = $s.Substring(0, 40).Trim('-') }
    return "agent:$s"
}

function Invoke-HarnessGhChecked {
    # Throws on non-zero exit. Returns stdout text.
    param([string[]]$GhArgs, [string]$Context)
    $r = Invoke-HarnessGh -GhArgs $GhArgs
    if ($r.Exit -ne 0) {
        $msg = if ($r.Err) { $r.Err } else { $r.Out }
        throw "GitHub propagation failed ($Context, exit $($r.Exit)): $msg"
    }
    return (($r.Out | Out-String).Trim())
}

function Ensure-GitHubLabel {
    # Idempotent label upsert. --force updates existing label.
    param([string]$Repo, [string]$Name, [string]$Color = 'ededed', [string]$Description = '')
    $ghArgs = @('label','create', $Name, '--repo', $Repo, '--color', $Color, '--force')
    if ($Description) { $ghArgs += @('--description', $Description) }
    [void](Invoke-HarnessGhChecked -GhArgs $ghArgs -Context "label create $Name")
}

function Get-GitHubIssueCommentsJson {
    # Returns raw JSON array string of comments (or '[]').
    param([string]$Repo, [int]$IssueNumber)
    $out = Invoke-HarnessGhChecked -GhArgs @('issue','view', "$IssueNumber", '--repo', $Repo, '--json', 'comments,assignees,labels,state,number,title') -Context "issue view #$IssueNumber"
    if (-not $out) { return '{}' }
    return $out
}

function Get-GitHubIssueState {
    # Returns a hashtable with state/assignees/labels/comments for an issue.
    param([string]$Repo, [int]$IssueNumber)
    $raw = Get-GitHubIssueCommentsJson -Repo $Repo -IssueNumber $IssueNumber
    $obj = $null
    try { $obj = $raw | ConvertFrom-Json } catch { throw "GitHub propagation failed (issue view #$IssueNumber): unparseable JSON: $raw" }
    return $obj
}

function Set-GitHubIssueCommentMarker {
    # Idempotent comment upsert by marker. If a comment containing $Marker exists, skip when body matches,
    # otherwise post a new comment (we do not delete/edit to avoid extra API surface; marker is task-scoped).
    # To avoid spam on repeated identical calls, we skip when an identical marker+body is already present.
    param([string]$Repo, [int]$IssueNumber, [string]$Marker, [string]$Body)
    $issue = Get-GitHubIssueState -Repo $Repo -IssueNumber $IssueNumber
    $comments = @()
    if ($null -ne $issue -and $issue.PSObject.Properties['comments'] -and $null -ne $issue.comments) { $comments = @($issue.comments) }
    foreach ($c in $comments) {
        $b = [string]$c.body
        if ($b -and $b.Contains($Marker)) {
            # Already present. If same logical body, skip (idempotent no-spam). If different, post an update comment
            # with the same marker (latest wins; reconciliation reads latest marker comment).
            if ($b.Trim() -eq $Body.Trim()) { return @{ action = 'skipped'; reason = 'identical' } }
            # Post updated comment (marker repeated; latest-wins by createdAt). This is explicit, not spammy for state changes.
            [void](Invoke-HarnessGhChecked -GhArgs @('issue','comment', "$IssueNumber", '--repo', $Repo, '--body', $Body) -Context "issue comment #$IssueNumber update $Marker")
            return @{ action = 'updated'; reason = 'body-changed' }
        }
    }
    [void](Invoke-HarnessGhChecked -GhArgs @('issue','comment', "$IssueNumber", '--repo', $Repo, '--body', $Body) -Context "issue comment #$IssueNumber create $Marker")
    return @{ action = 'created'; reason = 'missing' }
}

function Get-GitHubOwnerLogin {
    param([string]$Repo)
    if (-not $Repo) { return $null }
    $parts = $Repo.Split('/')
    if ($parts.Count -lt 1) { return $null }
    return $parts[0]
}

function Assert-GitHubIssueBackedClaim {
    # Fail closed when the task is issue-backed but missing a resolvable issue number/repo.
    param([string]$ProjectPath, [object]$Task)
    $issueNum = Resolve-TaskIssueNumber -Task $Task
    $repo = Resolve-TaskIssueRepo -ProjectPath $ProjectPath -Task $Task
    $backed = Test-IsTaskIssueBacked -ProjectPath $ProjectPath -Task $Task
    if (-not $backed) { return @{ backed = $false; issue = 0; repo = $null } }
    if ($issueNum -le 0) {
        throw "Claim refused (T538/#705): task '$($Task.id)' is issue-backed but has no linked GitHub issue number. Link the issue (harness.ps1 link-issue / sync -SyncIssues) or pass -LocalOnlyClaim for explicit offline maintenance only."
    }
    if (-not $repo) {
        throw "Claim refused (T538/#705): task '$($Task.id)' issue #$issueNum has no resolvable GitHub repo (set issueRepo, configure tracker in .harness/PROJECT.md, or pass -LocalOnlyClaim for explicit offline maintenance only)."
    }
    return @{ backed = $true; issue = $issueNum; repo = $repo }
}

function Set-GitHubIssueClaim {
    # Propagates claim to GitHub (fail closed). Returns info hashtable.
    param([string]$ProjectPath, [object]$Task, [string]$Agent, [string]$SessionId)
    $ctx = Assert-GitHubIssueBackedClaim -ProjectPath $ProjectPath -Task $Task
    if (-not $ctx.backed) { return @{ propagated = $false; reason = 'not-issue-backed' } }
    $repo = [string]$ctx.repo
    $issueNum = [int]$ctx.issue
    $owner = Get-GitHubOwnerLogin -Repo $repo
    $agentLabel = Get-GitHubAgentLabel -Agent $Agent
    $ts = Get-UtcNowStamp

    # Ensure labels exist (idempotent)
    Ensure-GitHubLabel -Repo $repo -Name 'harness:claimed' -Color '0e8a16' -Description 'Harness: task claimed by an agent'
    Ensure-GitHubLabel -Repo $repo -Name $agentLabel -Color '1d76db' -Description "Harness: claimed by agent $Agent"

    # Assign to repo owner if unassigned (idempotent). Owner must be a real GitHub login.
    $issue = Get-GitHubIssueState -Repo $repo -IssueNumber $issueNum
    $assignees = @()
    if ($null -ne $issue -and $issue.PSObject.Properties['assignees'] -and $null -ne $issue.assignees) {
        $assignees = @($issue.assignees | ForEach-Object { [string]$_.login } | Where-Object { $_ })
    }
    if ($owner -and ($assignees.Count -eq 0)) {
        [void](Invoke-HarnessGhChecked -GhArgs @('issue','edit', "$issueNum", '--repo', $repo, '--add-assignee', $owner) -Context "issue edit #$issueNum add-assignee $owner")
    }

    # Add claim labels (idempotent)
    [void](Invoke-HarnessGhChecked -GhArgs @('issue','edit', "$issueNum", '--repo', $repo, '--add-label', 'harness:claimed', '--add-label', $agentLabel) -Context "issue edit #$issueNum add-label claim")

    # Structured claim comment (idempotent by marker+body)
    $marker = "<!-- harness-claim:$($Task.id) -->"
    $body = @(
        $marker
        "## Harness claim (T538/#705)"
        "- task: $($Task.id)"
        "- agent: $Agent"
        "- timestamp: $ts"
        "- state: Assigned"
        "- sessionID: $SessionId"
        "- repo: $repo"
        ''
        '_Propagated by harness.ps1 claim (GitHub source-of-truth mode)._'
    ) -join "`n"
    $commentResult = Set-GitHubIssueCommentMarker -Repo $repo -IssueNumber $issueNum -Marker $marker -Body $body

    return @{ propagated = $true; repo = $repo; issue = $issueNum; assignee = $owner; agentLabel = $agentLabel; comment = $commentResult.action }
}

function Clear-GitHubIssueClaim {
    # Clears claim labels on GitHub (fail closed for issue-backed tasks unless local-only). Used by reap/reassign.
    param([string]$ProjectPath, [object]$Task, [string]$Agent = '', [string]$Reason = 'reap')
    $ctx = Assert-GitHubIssueBackedClaim -ProjectPath $ProjectPath -Task $Task
    if (-not $ctx.backed) { return @{ propagated = $false; reason = 'not-issue-backed' } }
    $repo = [string]$ctx.repo
    $issueNum = [int]$ctx.issue
    $ts = Get-UtcNowStamp
    $agentLabel = if ($Agent) { Get-GitHubAgentLabel -Agent $Agent } else { $null }

    # Remove labels (idempotent: gh issue edit --remove-label fails if label absent; treat as non-fatal by checking)
    $issue = Get-GitHubIssueState -Repo $repo -IssueNumber $issueNum
    $labels = @()
    if ($null -ne $issue -and $issue.PSObject.Properties['labels'] -and $null -ne $issue.labels) {
        $labels = @($issue.labels | ForEach-Object { [string]$_.name } | Where-Object { $_ })
    }
    $toRemove = New-Object System.Collections.Generic.List[string]
    if ($labels -contains 'harness:claimed') { $toRemove.Add('harness:claimed') | Out-Null }
    if ($agentLabel -and ($labels -contains $agentLabel)) { $toRemove.Add($agentLabel) | Out-Null }
    # also remove any agent:* labels (stale)
    foreach ($l in $labels) { if ($l -like 'agent:*' -and $l -ne $agentLabel) { $toRemove.Add($l) | Out-Null } }
    $toRemove = @($toRemove | Select-Object -Unique)
    if ($toRemove.Count -gt 0) {
        $ghArgs = @('issue','edit', "$issueNum", '--repo', $repo)
        foreach ($l in $toRemove) { $ghArgs += @('--remove-label', $l) }
        [void](Invoke-HarnessGhChecked -GhArgs $ghArgs -Context "issue edit #$issueNum remove claim labels")
    }

    # Structured status comment
    $marker = "<!-- harness-claim:$($Task.id) -->"
    $body = @(
        $marker
        "## Harness claim cleared (T538/#705)"
        "- task: $($Task.id)"
        "- timestamp: $ts"
        "- state: Ready"
        "- reason: $Reason"
        "- repo: $repo"
        ''
        '_Propagated by harness.ps1 (GitHub source-of-truth mode)._'
    ) -join "`n"
    $commentResult = Set-GitHubIssueCommentMarker -Repo $repo -IssueNumber $issueNum -Marker $marker -Body $body
    return @{ propagated = $true; repo = $repo; issue = $issueNum; removed = $toRemove; comment = $commentResult.action }
}

function Invoke-GitHubStatusPropagation {
    # T538 (#705): fail-closed status propagation wrapper. Skips when not issue-backed.
    # -LocalOnlyClaim is explicit offline maintenance bypass (warns).
    param([string]$ProjectPath, [object]$Task, [string]$Status, [string]$Agent = '', [string]$Note = '', [switch]$ClearClaim)
    if ($script:LocalOnlyClaim) {
        Write-Warning "T538/#705: -LocalOnlyClaim bypass active for '$($Task.id)' status '$Status' - GitHub propagation SKIPPED."
        Write-LocalOnlyBypassEvent -ProjectPath $ProjectPath -Site 'status-propagation' -TaskId ([string]$Task.id) -Detail "status=$Status"
        return $null
    }
    $backed = Test-IsTaskIssueBacked -ProjectPath $ProjectPath -Task $Task
    if (-not $backed) { return $null }
    if ($ClearClaim) {
        $null = Clear-GitHubIssueClaim -ProjectPath $ProjectPath -Task $Task -Agent $Agent -Reason $Note
    }
    return (Set-GitHubIssueStatus -ProjectPath $ProjectPath -Task $Task -Status $Status -Agent $Agent -Note $Note)
}

function Set-GitHubIssueStatus {
    # Propagate task status to GitHub labels/comment. Never closes issues.
    param([string]$ProjectPath, [object]$Task, [string]$Status, [string]$Agent = '', [string]$Note = '')
    $ctx = Assert-GitHubIssueBackedClaim -ProjectPath $ProjectPath -Task $Task
    if (-not $ctx.backed) { return @{ propagated = $false; reason = 'not-issue-backed' } }
    $repo = [string]$ctx.repo
    $issueNum = [int]$ctx.issue
    $ts = Get-UtcNowStamp

    $statusLabelMap = @{
        'Ready' = 'harness:ready'
        'Assigned' = 'harness:claimed'
        'InProgress' = 'harness:in-progress'
        'AwaitingVerification' = 'harness:awaiting-verification'
        'Verified' = 'harness:verified'
        'Completed' = 'harness:completed'
        'Failed' = 'harness:failed'
        'Blocked' = 'harness:blocked'
    }
    $allStatusLabels = @($statusLabelMap.Values | Select-Object -Unique)
    $desired = $statusLabelMap[$Status]
    if (-not $desired) { $desired = "harness:status-$($Status.ToLowerInvariant())" }

    # Ensure desired label exists
    $color = switch ($Status) {
        'Ready' { 'c5def5' }
        'Assigned' { '0e8a16' }
        'InProgress' { 'fbca04' }
        'AwaitingVerification' { 'd4c5f9' }
        'Verified' { '0e8a16' }
        'Completed' { '1d76db' }
        'Failed' { 'b60205' }
        'Blocked' { '5319e7' }
        default { 'ededed' }
    }
    Ensure-GitHubLabel -Repo $repo -Name $desired -Color $color -Description "Harness status: $Status"

    # Read current labels
    $issue = Get-GitHubIssueState -Repo $repo -IssueNumber $issueNum
    $labels = @()
    if ($null -ne $issue -and $issue.PSObject.Properties['labels'] -and $null -ne $issue.labels) {
        $labels = @($issue.labels | ForEach-Object { [string]$_.name } | Where-Object { $_ })
    }

    # Remove other harness status labels (idempotent)
    $toRemove = @($allStatusLabels | Where-Object { $_ -ne $desired -and $labels -contains $_ })
    # On reap/ready, also clear claim labels
    if ($Status -in @('Ready','Failed','Blocked','Completed')) {
        if ($labels -contains 'harness:claimed' -and $desired -ne 'harness:claimed') { $toRemove += 'harness:claimed' }
        foreach ($l in $labels) { if ($l -like 'agent:*') { $toRemove += $l } }
    }
    $toRemove = @($toRemove | Select-Object -Unique)

    $ghArgs = @('issue','edit', "$issueNum", '--repo', $repo, '--add-label', $desired)
    foreach ($l in $toRemove) { $ghArgs += @('--remove-label', $l) }
    [void](Invoke-HarnessGhChecked -GhArgs $ghArgs -Context "issue edit #$issueNum status $Status")

    # Structured status comment marker (one per task, latest-wins)
    $marker = "<!-- harness-status:$($Task.id) -->"
    $body = @(
        $marker
        "## Harness status (T538/#705)"
        "- task: $($Task.id)"
        "- status: $Status"
        "- agent: $Agent"
        "- timestamp: $ts"
        "- note: $Note"
        "- repo: $repo"
        ''
        '_Propagated by harness.ps1 (GitHub source-of-truth mode)._'
    ) -join "`n"
    $commentResult = Set-GitHubIssueCommentMarker -Repo $repo -IssueNumber $issueNum -Marker $marker -Body $body
    return @{ propagated = $true; repo = $repo; issue = $issueNum; status = $Status; label = $desired; removed = $toRemove; comment = $commentResult.action }
}

function Close-TaskGitHubIssue {
    # T1193 (#1349): fail-soft GitHub issue close on a successful `complete`.
    # Fires only for issue-backed tasks (tracker/issueRepo resolvable) outside
    # -LocalOnlyClaim. The linked issue is closed with a comment citing task
    # id/status/verification evidence. NEVER blocks completion: a missing gh or
    # any gh failure only warns and the local completion stands (the completed
    # task is the record); tools/issue-close-sweep.ps1 is the batch/backfill
    # path for misses. Already-closed issues are a no-op, not an error.
    param([string]$ProjectPath, [object]$Task, [string]$Status = 'Completed')
    if ($script:LocalOnlyClaim) {
        Write-Warning "T1193/#1349: -LocalOnlyClaim bypass active for '$($Task.id)' - GitHub issue close SKIPPED."
        return @{ closed = $false; reason = 'local-only' }
    }
    $issueNum = Resolve-TaskIssueNumber -Task $Task
    if ($issueNum -le 0) { return @{ closed = $false; reason = 'no-issue' } }
    $backed = Test-IsTaskIssueBacked -ProjectPath $ProjectPath -Task $Task
    if (-not $backed) { return @{ closed = $false; reason = 'not-issue-backed' } }
    $repo = Resolve-TaskIssueRepo -ProjectPath $ProjectPath -Task $Task
    if (-not $repo) {
        Write-Warning "T1193/#1349: task '$($Task.id)' issue #$issueNum has no resolvable repo - close SKIPPED."
        return @{ closed = $false; reason = 'no-repo' }
    }
    # Evidence digest cited on the close comment (deterministic order; both task
    # shapes - OrderedHashtable on PS7+ and PSCustomObject - read via Get-TaskField).
    $ts = Get-UtcNowStamp
    $verif = @()
    foreach ($v in @(Get-TaskField -Task $Task -Name 'verification')) {
        if ($null -eq $v) { continue }
        $vr = [string](Get-TaskField -Task $v -Name 'result')
        if ($vr -notin @('pass', 'skip')) { continue }
        $vs = Get-TaskField -Task $v -Name 'stage'
        $verif += "stage $vs=$vr"
    }
    $deliverables = @()
    foreach ($d in @(Get-TaskField -Task $Task -Name 'deliverables')) {
        if ($d) { $deliverables += [string]$d }
    }
    $notes = [string](Get-TaskField -Task $Task -Name 'notes')
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add("<!-- harness-close:$($Task.id) -->")
    [void]$lines.Add('## Harness completion (T1193/#1349)')
    [void]$lines.Add("- task: $($Task.id)")
    [void]$lines.Add("- status: $Status")
    [void]$lines.Add("- timestamp: $ts")
    [void]$lines.Add("- verification: $(if ($verif.Count) { $verif -join ', ' } else { 'none recorded' })")
    [void]$lines.Add("- deliverables: $(if ($deliverables.Count) { $deliverables -join ', ' } else { 'none' })")
    if ($notes) { [void]$lines.Add("- note: $notes") }
    [void]$lines.Add('')
    [void]$lines.Add('_Closed automatically by harness.ps1 on `complete` (fail-soft; issue #1349)._')
    $body = $lines -join "`n"
    try {
        # Idempotency: an already-closed issue is a no-op, not a forced error.
        $view = Invoke-HarnessGh -GhArgs @('issue', 'view', "$issueNum", '--repo', $repo, '--json', 'state')
        if ($view.Exit -eq 0) {
            try {
                $vj = $view.Out | ConvertFrom-Json
                if ($vj -and [string]$vj.state -ieq 'closed') {
                    return @{ closed = $true; repo = $repo; issue = $issueNum; reason = 'already-closed' }
                }
            }
            catch { }
        }
        $r = Invoke-HarnessGh -GhArgs @('issue', 'close', "$issueNum", '--repo', $repo, '--reason', 'completed', '--comment', $body)
        if ($r.Exit -ne 0) {
            $msg = if ($r.Err) { $r.Err } else { $r.Out }
            Write-Warning "T1193/#1349: issue close #$issueNum FAILED (exit $($r.Exit)) - local completion stands: $((($msg -replace '\s+', ' ') -replace '^\s+|\s+$', '')). Sweep: tools/issue-close-sweep.ps1"
            return @{ closed = $false; reason = 'gh-failed'; exit = $r.Exit }
        }
        return @{ closed = $true; repo = $repo; issue = $issueNum }
    }
    catch {
        Write-Warning "T1193/#1349: issue close #$issueNum errored - local completion stands: $($_.Exception.Message). Sweep: tools/issue-close-sweep.ps1"
        return @{ closed = $false; reason = 'error' }
    }
}

function Get-GitHubStatusFromLabels {
    param([object[]]$Labels)
    $names = @($Labels | ForEach-Object { [string]$_.name } | Where-Object { $_ })
    # Priority: more advanced/specific states first where unambiguous
    if ($names -contains 'harness:completed') { return 'Completed' }
    if ($names -contains 'harness:verified') { return 'Verified' }
    if ($names -contains 'harness:awaiting-verification') { return 'AwaitingVerification' }
    if ($names -contains 'harness:in-progress') { return 'InProgress' }
    if ($names -contains 'harness:claimed') { return 'Assigned' }
    if ($names -contains 'harness:failed') { return 'Failed' }
    if ($names -contains 'harness:blocked') { return 'Blocked' }
    if ($names -contains 'harness:ready') { return 'Ready' }
    return $null
}

function Get-GitHubAgentFromLabelsOrComments {
    param([object[]]$Labels, [object[]]$Comments, [string]$TaskId)
    $names = @($Labels | ForEach-Object { [string]$_.name } | Where-Object { $_ })
    $agentLabel = @($names | Where-Object { $_ -like 'agent:*' } | Select-Object -First 1)
    if ($agentLabel.Count -gt 0) {
        # label is agent:<sanitized>; prefer structured claim comment for exact agent name
    }
    # Prefer exact agent from structured claim comment (latest wins)
    $exact = $null
    foreach ($c in @($Comments)) {
        $b = [string]$c.body
        if (-not $b) { continue }
        if ($b.Contains("<!-- harness-claim:$TaskId -->")) {
            $m = [regex]::Match($b, '(?m)^- agent:\s*(.+?)\s*$')
            if ($m.Success) { $exact = $m.Groups[1].Value.Trim() }
        }
    }
    if ($exact) { return $exact }
    if ($agentLabel.Count -gt 0) {
        $v = [string]$agentLabel[0]
        return $v.Substring('agent:'.Length)
    }
    return $null
}

function Sync-FromGitHub {
    # T538 (#705): reconcile local mirror from GitHub issue state/labels/comments.
    # Conflict-safe: never overwrite a locally Verified task with a stale GH label;
    # report divergences explicitly. Local is mirror/cache; GitHub is source of truth.
    param([string]$ProjectPath, [switch]$Quiet)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $tracker = Resolve-IssueTracker -ProjectPath $ProjectPath -ExplicitRepo $IssueRepo
    $repo = $null
    if ($tracker -and $tracker.repo) { $repo = [string]$tracker.repo }
    $dirty = $false
    $changes = New-Object System.Collections.Generic.List[string]
    $divergences = New-Object System.Collections.Generic.List[string]

    foreach ($t in @($State.tasks)) {
        $issueNum = Resolve-TaskIssueNumber -Task $t
        if ($issueNum -le 0) { continue }
        $taskRepo = Resolve-TaskIssueRepo -ProjectPath $ProjectPath -Task $t
        if (-not $taskRepo) { $taskRepo = $repo }
        if (-not $taskRepo) {
            $divergences.Add("DIVERGENCE $($t.id): issue #$issueNum has no resolvable repo; skipped") | Out-Null
            continue
        }
        $issue = $null
        try {
            $issue = Get-GitHubIssueState -Repo $taskRepo -IssueNumber $issueNum
        }
        catch {
            $divergences.Add("DIVERGENCE $($t.id): failed to read ${taskRepo}#$issueNum - $($_.Exception.Message)") | Out-Null
            continue
        }
        $labels = @()
        $comments = @()
        $ghState = ''
        if ($null -ne $issue) {
            if ($issue.PSObject.Properties['labels'] -and $null -ne $issue.labels) { $labels = @($issue.labels) }
            if ($issue.PSObject.Properties['comments'] -and $null -ne $issue.comments) { $comments = @($issue.comments) }
            if ($issue.PSObject.Properties['state']) { $ghState = [string]$issue.state }
        }
        $ghStatus = Get-GitHubStatusFromLabels -Labels $labels
        $ghAgent = Get-GitHubAgentFromLabelsOrComments -Labels $labels -Comments $comments -TaskId ([string]$t.id)
        $localStatus = [string]$t.status

        # Closed issue divergence (never auto-complete local; strict merge proof owns completion)
        if ($ghState -eq 'closed' -and $localStatus -ne 'Completed') {
            $divergences.Add("DIVERGENCE $($t.id): GH ${taskRepo}#$issueNum is closed but local status is $localStatus (no auto-complete; merge proof required)") | Out-Null
        }

        if (-not $ghStatus) {
            # No harness status label - only report if labels exist but no harness label
            continue
        }

        if ($localStatus -eq $ghStatus) {
            # Still refresh agent mirror when missing locally but GH has it
            if ($ghAgent -and -not $t.assignedAgent -and $ghStatus -in @('Assigned','InProgress','AwaitingVerification')) {
                $t.assignedAgent = $ghAgent
                $t.updatedAt = Get-UtcNowStamp
                $dirty = $true
                $changes.Add("$($t.id): assignedAgent <- $ghAgent (from GH mirror)") | Out-Null
            }
            continue
        }

        # Conflict-safe rules
        if ($localStatus -eq 'Verified' -and $ghStatus -in @('Ready','Assigned','InProgress','AwaitingVerification','Failed','Blocked')) {
            $divergences.Add("DIVERGENCE $($t.id): local=Verified but GH=${taskRepo}#$issueNum suggests $ghStatus (kept local Verified)") | Out-Null
            continue
        }
        if ($localStatus -eq 'Completed' -and $ghStatus -ne 'Completed') {
            $divergences.Add("DIVERGENCE $($t.id): local=Completed but GH=${taskRepo}#$issueNum suggests $ghStatus (kept local Completed)") | Out-Null
            continue
        }
        if ($localStatus -in @('InProgress','AwaitingVerification') -and $ghStatus -in @('Ready')) {
            # GH says ready but local is actively in-flight - report divergence, do not regress silently
            $divergences.Add("DIVERGENCE $($t.id): local=$localStatus but GH=${taskRepo}#$issueNum suggests $ghStatus (kept local; may need reap/reconcile)") | Out-Null
            continue
        }
        if ($ghStatus -eq 'Completed' -and $localStatus -ne 'Completed') {
            # Mirror completion state only as a mirror field update; do not bypass gates.
            # We record the divergence and only update if local is already Verified.
            if ($localStatus -eq 'Verified') {
                $divergences.Add("DIVERGENCE $($t.id): GH=${taskRepo}#$issueNum says Completed but local is Verified (kept local Verified; use complete with merge proof)") | Out-Null
            } else {
                $divergences.Add("DIVERGENCE $($t.id): GH=${taskRepo}#$issueNum says Completed but local is $localStatus (kept local; no gate bypass)") | Out-Null
            }
            continue
        }

        # Safe mirror updates
        $old = $localStatus
        $t.status = $ghStatus
        if ($ghAgent -and $ghStatus -in @('Assigned','InProgress','AwaitingVerification')) { $t.assignedAgent = $ghAgent }
        if ($ghStatus -in @('Ready','Failed','Blocked') -and -not $ghAgent) {
            # don't erase agent blindly; only clear when GH clearly indicates unclaimed/ready
            if ($ghStatus -eq 'Ready') { $t.assignedAgent = $null; $t.claimedAt = $null }
        }
        $t.updatedAt = Get-UtcNowStamp
        $dirty = $true
        $changes.Add("$($t.id): status $old -> $ghStatus (from GH ${taskRepo}#$issueNum)") | Out-Null
        Write-Journal $harnessDir 'sync-from-github' $t.id "repo=$taskRepo issue=#$issueNum local=$old gh=$ghStatus agent='$ghAgent'"
    }

    if ($dirty) {
        $State.updatedAt = Get-UtcNowStamp
        Write-State $State $harnessDir
    }

    if (-not $Quiet) {
        Write-Output "sync-from-github: scanned mapped tasks (T538/#705)."
        foreach ($c in $changes) { Write-Output "  CHANGE: $c" }
        foreach ($d in $divergences) { Write-Output "  $d" }
        if ($changes.Count -eq 0 -and $divergences.Count -eq 0) { Write-Output "  no changes, no divergences." }
    }
    return @{ changes = @($changes); divergences = @($divergences) }
}

function ConvertTo-ScopeFullPath {
    # Absolute path with no trailing separator; $null on an invalid path.
    param([string]$Path, [string]$Base)
    if (-not $Path) { return $null }
    try {
        $p = $Path
        if ($Base -and -not [System.IO.Path]::IsPathRooted($p)) { $p = Join-Path $Base $p }
        return ([System.IO.Path]::GetFullPath($p).TrimEnd('\', '/'))
    }
    catch { return $null }
}

function ConvertTo-CanonicalRoot {
    # Accepts a project root, a .harness directory or a tasks.json path and
    # returns the project root.
    param([string]$Path)
    if (-not $Path) { return $null }
    $p = $Path.TrimEnd('\', '/')
    if ($p -match '[\\/]tasks\.json$') { $p = Split-Path -Parent $p }
    if ((Split-Path -Leaf $p) -eq '.harness') { $p = Split-Path -Parent $p }
    return $p
}

function Read-ScopeText {
    # Raw text of an optional file; $null when absent.
    param([string]$Path)
    if (-not $Path) { return $null }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    return [string](Get-Content -LiteralPath $Path -Raw -ErrorAction Stop)
}

function ConvertTo-IssueTarget {
    # Normalises a GitHub issue reference to an ordered @{ Repo; Number }.
    # Accepted: '442', '#442', 'owner/repo#442',
    #           'https://github.com/owner/repo/issues/442'.
    param([string]$Target)
    $res = [ordered]@{ Repo = ''; Number = 0 }
    if (-not $Target) { return $res }
    $t = $Target.Trim()
    if ($t -match 'github\.com/(?<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/(?:issues|pull)/(?<num>\d+)') {
        $res.Repo = [string]$Matches['repo']; $res.Number = [int]$Matches['num']; return $res
    }
    if ($t -match '^(?<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#(?<num>\d+)$') {
        $res.Repo = [string]$Matches['repo']; $res.Number = [int]$Matches['num']; return $res
    }
    if ($t -match '^#?(?<num>\d+)$') { $res.Number = [int]$Matches['num'] }
    return $res
}

function Get-TaskScopeDecision {
    # T361 (issue #442): deterministic task-scope decision for one mutation.
    #
    # Classification of the project:
    #   canonical     - it IS the canonical harness source: git remote is the
    #                   canonical slug, .harness\canonical-source says
    #                   'canonical'/'true'/'self', or -CanonicalSource resolves
    #                   to this project path (the last only when no marker points
    #                   elsewhere - an explicit value never downgrades a marker).
    #   project-local - not canonical and harness-coupled: a .factory\factory.json
    #                   layer exists, a .harness\canonical-source pointer exists,
    #                   or .harness\engine-pin exists while a canonical source is
    #                   resolvable. Its board must not carry canonical Tnnn ids.
    #   ordinary      - a plain project board: never compared to the canonical
    #                   board (its own T001 numbering is untouched).
    #
    # Refusals (project-local only, fail closed):
    #   harness-task-id          target id exists on the canonical board
    #   canonical-issue-target   issue target belongs to the canonical repo (or
    #                            is a bare number linked to a canonical task)
    #   cross-project-board      .factory\factory.json records another project path
    #   canonical-board-unreadable  a canonical pointer exists but its board is
    #                            missing, empty or unreadable - scope cannot be
    #                            decided
    #
    # Pure: injectable inputs, no network/gh/clock; canonical board id and issue
    # sets are sorted, so identical inputs produce identical output.
    param(
        [string]$ProjectPath = '',
        [string]$GitRemote,
        [string]$EnginePin,
        [string]$FactoryManifestJson,
        [string]$CanonicalSourceMarker,
        [string]$CanonicalSource,
        [string]$TaskId,
        [string]$IssueTarget,
        [string[]]$CanonicalTaskIds,
        [int[]]$CanonicalIssueNumbers,
        [string]$CanonicalSlug = $script:CanonicalHarnessSlug
    )
    $bound = $PSBoundParameters
    $projFull = ConvertTo-ScopeFullPath -Path $ProjectPath -Base (Get-Location).Path

    # Injectable inputs: a bound value wins; otherwise read the project's files.
    if (-not $bound.ContainsKey('GitRemote')) {
        $GitRemote = $(if ($projFull) { Get-ProjectGitRemoteSlug -ProjectRoot $projFull } else { $null })
    }
    if (-not $bound.ContainsKey('EnginePin')) {
        $EnginePin = $(if ($projFull) { Read-ScopeText -Path (Join-Path $projFull '.harness\engine-pin') } else { $null })
    }
    if (-not $bound.ContainsKey('FactoryManifestJson')) {
        $FactoryManifestJson = $(if ($projFull) { Read-ScopeText -Path (Join-Path $projFull '.factory\factory.json') } else { $null })
    }
    if (-not $bound.ContainsKey('CanonicalSourceMarker')) {
        $CanonicalSourceMarker = $(if ($projFull) { Read-ScopeText -Path (Join-Path $projFull '.harness\canonical-source') } else { $null })
    }

    $slug = ConvertTo-GitRemoteSlug -Remote $CanonicalSlug
    if (-not $slug) { $slug = $script:CanonicalHarnessSlug }

    $marker = $null
    if ($null -ne $CanonicalSourceMarker) { $marker = ([string]$CanonicalSourceMarker).Trim() }
    $markerIsSelf = ($marker -in @('canonical', 'true', 'self'))
    $markerPointsElsewhere = ($marker -and (-not $markerIsSelf))

    # Canonical source pointers in precedence order: explicit -CanonicalSource,
    # then the .harness\canonical-source marker. A pointer is either a repo slug
    # (identity only) or a local path (board source). The explicit value never
    # DOWNGRADES the marker: when it is a slug or an unusable path, the marker's
    # local board remains the board source.
    $slugPointers = @()
    $rootPointers = @()
    $explicitPointer = $null
    if ($CanonicalSource) { $explicitPointer = $CanonicalSource.Trim() }
    foreach ($ptr in @($explicitPointer, $(if ($markerPointsElsewhere) { $marker } else { $null }))) {
        if (-not $ptr) { continue }
        $ptrSlug = ConvertTo-GitRemoteSlug -Remote $ptr
        if ($ptrSlug) { $slugPointers += $ptrSlug }
        else {
            $ptrRoot = ConvertTo-CanonicalRoot -Path (ConvertTo-ScopeFullPath -Path $ptr -Base $projFull)
            if ($ptrRoot) { $rootPointers += $ptrRoot }
        }
    }
    if ($slugPointers.Count) { $slug = $slugPointers[0] }

    $remoteSlug = ConvertTo-GitRemoteSlug -Remote $GitRemote
    $isCanonical = $markerIsSelf
    if ($remoteSlug -and ($remoteSlug -eq $slug)) { $isCanonical = $true }
    if ((-not $markerPointsElsewhere) -and $projFull) {
        foreach ($rp in $rootPointers) {
            if ((ConvertTo-ScopeFullPath -Path $rp -Base '') -eq $projFull) { $isCanonical = $true; break }
        }
    }

    $hasFactory = -not [string]::IsNullOrWhiteSpace([string]$FactoryManifestJson)
    $factoryProjectPath = $null
    if ($hasFactory) {
        try {
            $factoryObj = ([string]$FactoryManifestJson) | ConvertFrom-Json
            if ($factoryObj -and $factoryObj.PSObject.Properties['project'] -and $factoryObj.project.PSObject.Properties['path']) {
                $factoryProjectPath = ConvertTo-ScopeFullPath -Path ([string]$factoryObj.project.path) -Base ''
            }
        }
        catch { $factoryProjectPath = $null }
    }
    $hasPin = -not [string]::IsNullOrWhiteSpace([string]$EnginePin)
    $hasMarker = [bool]$marker
    $canonicalResolvable = ($rootPointers.Count -gt 0) -or $bound.ContainsKey('CanonicalTaskIds')

    $class = 'ordinary'
    if ($isCanonical) { $class = 'canonical' }
    elseif ($hasFactory -or $hasMarker -or ($hasPin -and $canonicalResolvable)) { $class = 'project-local' }

    # Canonical board id + linked-issue sets (only needed for a project-local copy).
    # Fail closed: a designated canonical board that is missing, empty or
    # unreadable refuses the mutation - scope cannot be decided.
    $boardIds = @()
    $issueNums = @()
    $boardKnown = $false
    $boardError = $null
    $canonRoot = $null
    if ($class -eq 'project-local') {
        if ($bound.ContainsKey('CanonicalTaskIds')) {
            $boardKnown = $true
            $boardIds = @($CanonicalTaskIds | ForEach-Object { [string]$_ } | Sort-Object -Unique)
            if ($bound.ContainsKey('CanonicalIssueNumbers')) { $issueNums = @($CanonicalIssueNumbers | ForEach-Object { [int]$_ } | Sort-Object -Unique) }
            if (-not $boardIds.Count) { $boardError = 'canonical board id set is empty' }
        }
        else {
            $tried = @()
            $bad = @()
            foreach ($rp in @($rootPointers | Select-Object -Unique)) {
                $boardPath = Join-Path $rp '.harness\tasks.json'
                $tried += $boardPath
                if (-not (Test-Path -LiteralPath $boardPath)) { continue }
                try {
                    $board = (Get-Content -LiteralPath $boardPath -Raw -Encoding UTF8) | ConvertFrom-Json
                    $ids = @($board.tasks | ForEach-Object { [string]$_.id } | Sort-Object -Unique)
                    if (-not $ids.Count) { $bad += "$boardPath (empty board)"; continue }
                    $boardKnown = $true
                    $boardIds = $ids
                    # T1286 (#1286): this scan reads tasks.json directly (no schema
                    # gate), so a non-scalar issue field must be skipped instead of
                    # bare-cast - [int] on System.Object[] throws #1286's error.
                    # Same accepted shapes as before: non-negative integer scalars
                    # only (the old regex was ^\d+$); anything else is skipped.
                    $issueNums = @()
                    foreach ($o in @($board.tasks)) {
                        if (-not $o -or $null -eq $o.issue) { continue }
                        try {
                            $n = ConvertTo-SafeIssueNumber $o.issue 'issue' ([string]$o.id)
                            if ($n -ge 0) { $issueNums += $n }
                        } catch { continue }
                    }
                    $issueNums = @($issueNums | Sort-Object -Unique)
                    $canonRoot = $rp
                    break
                }
                catch { $bad += "$boardPath ($($_.Exception.Message))" }
            }
            if (-not $boardKnown -and $tried.Count) {
                if ($bad.Count) { $boardError = "canonical board is unreadable or empty: $($bad -join '; ')" }
                else { $boardError = "canonical board not found: $($tried -join ', ')" }
            }
        }
    }

    $task = ''
    if ($TaskId) { $task = ([string]$TaskId).Trim() }
    $code = 'ok'
    $reason = ''

    if ($class -eq 'project-local') {
        $target = ConvertTo-IssueTarget -Target $IssueTarget
        if ($boardError) {
            $code = 'canonical-board-unreadable'
            $reason = "T361 task-scope guard: refusing '$task' for '$projFull': $boardError. This project is a project-local harness copy and its canonical source is configured but unreadable, so task scope cannot be decided (fail closed). Fix or remove .harness\canonical-source / -CanonicalSource."
        }
        elseif ($task -and $boardKnown -and ($boardIds -ccontains $task)) {
            $code = 'harness-task-id'
            $reason = "T361 task-scope guard: refusing '$task' in project-local harness copy '$projFull': '$task' is a canonical harness board task ID. Sessions in projects using a copy of the harness must never create, claim, start, verify or complete harness/factory tasks, and project-local boards hold only this project's own tasks. Use a project-unique ID (e.g. '<PROJECT>-001') or work in the canonical harness source repository."
        }
        elseif ($target.Repo -and ($target.Repo -eq $slug)) {
            $code = 'canonical-issue-target'
            $reason = "T361 task-scope guard: refusing GitHub target '$IssueTarget' in project-local harness copy '$projFull': it belongs to the canonical harness repository ($slug). Harness issues/PRs are filed and commented on only from the canonical harness source repository; use this project's own issue tracker here."
        }
        elseif (($target.Number -gt 0) -and (-not $target.Repo) -and $boardKnown -and ($issueNums -ccontains $target.Number)) {
            $code = 'canonical-issue-target'
            $reason = "T361 task-scope guard: refusing bare issue number '#$($target.Number)' in project-local harness copy '$projFull': that number is linked to a canonical harness task and cannot be distinguished from $slug's tracker. Reference this project's own issue unambiguously ('owner/repo#N') or use a number the canonical board does not use."
        }
        if (($code -eq 'ok') -and $factoryProjectPath -and $projFull -and ($factoryProjectPath -ne $projFull)) {
            $code = 'cross-project-board'
            $reason = "T361 task-scope guard: refusing board mutation at '$projFull': the Factory layer (.factory\factory.json) records project path '$factoryProjectPath'. Board path and Factory layer disagree (moved or copied project), so this board path crosses projects. Reinstall the layer for this path (factory.ps1 install -Project '$projFull' -Force) or run against the recorded project."
        }
    }

    return [pscustomobject]@{
        Class                 = $class
        Allowed               = ($code -eq 'ok')
        Code                  = $code
        Reason                = $reason
        CanonicalSlug         = $slug
        CanonicalRoot         = [string]$canonRoot
        CanonicalTaskIds      = @($boardIds)
        CanonicalIssueNumbers = @($issueNums)
        TaskId                = $task
        IssueTarget           = [string]$IssueTarget
    }
}

function Assert-TaskScope {
    # T361 (issue #442): refuse harness/factory task work in a project-local
    # harness copy. Called by mutation verbs BEFORE any state or journal write,
    # so a refusal is side-effect free.
    param([string]$ProjectPath, [string]$TaskId, [string]$IssueTarget)
    $decision = Get-TaskScopeDecision -ProjectPath $ProjectPath -TaskId $TaskId -IssueTarget $IssueTarget -CanonicalSource $CanonicalSource
    if (-not $decision.Allowed) { throw $decision.Reason }
}

function Assert-TaskScopeBoard {
    # T361 (issue #442): board-wide mutation guard for verbs without a single
    # -Id (sync, reap). In a project-local harness copy, refuse the whole
    # board-wide operation when the board carries canonical harness task ids,
    # or when the designated canonical board cannot be read (fail closed).
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    if (-not (Test-Path -LiteralPath (Join-Path $harnessDir 'tasks.json'))) { return }
    $decision = Get-TaskScopeDecision -ProjectPath $ProjectPath -CanonicalSource $CanonicalSource
    if ($decision.Class -ne 'project-local') { return }
    if (-not $decision.Allowed) { throw $decision.Reason }
    $State = Read-State $harnessDir
    $hits = @($State.tasks | ForEach-Object { [string]$_.id } | Where-Object { @($decision.CanonicalTaskIds) -ccontains $_ } | Sort-Object -Unique)
    if ($hits.Count) {
        throw "T361 task-scope guard: refusing board-wide operation on project-local harness copy '$ProjectPath': the board contains canonical harness task id(s): $($hits -join ', '). Project-local boards hold only this project's tasks - remove/rename them, or work in the canonical harness source repository."
    }
}

# ---------------------------------------------------------------- T030 (issue #82): global pause state (authoritative, shared)

function Get-GlobalPauseStatePath {
    param([string]$Override)
    if ($Override) { return $Override }
    # T1125 (#1124): explicit global-pause state path seam (mirrors
    # HARNESS_OWNER_STATE_PATH). Lets suites sandbox pause/lock state in their own
    # temp dir WITHOUT pinning -StateRoot (which would also merge independent
    # task boards). Wins over -StateRoot so a sandboxed process never falls back
    # to a shared pause file.
    if (-not [string]::IsNullOrWhiteSpace($env:HARNESS_GLOBAL_PAUSE_PATH)) {
        return ([System.IO.Path]::GetFullPath($env:HARNESS_GLOBAL_PAUSE_PATH))
    }
    # T563 (#674): isolated state root owns its own global-pause.json + lock so
    # concurrent suites cannot collide on the shared pause state (Mode 5 / T497).
    if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
        return (Join-Path ([System.IO.Path]::GetFullPath($StateRoot)) 'global-pause.json')
    }
    # Default: beside the engine's orchestration dir -> orchestration/state/global-pause.json
    return (Join-Path (Split-Path -Parent $PSScriptRoot) 'state\global-pause.json')
}

function Read-GlobalPauseState {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        return [ordered]@{ exists = $false; paused = $false; path = $Path }
    }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if (-not $raw.Trim()) { throw "empty file" }
        $obj = $raw | ConvertFrom-Json -ErrorAction Stop
    } catch {
        throw "Global pause state is unreadable at '$Path': $($_.Exception.Message). Fail-safe: dispatch refused. Recovery: inspect/repair or remove the file only after confirming no pause is intended; then re-run."
    }
    $paused = $false
    try { $paused = [bool]$obj.paused } catch { $paused = $false }
    return [ordered]@{ exists = $true; paused = $paused; raw = $obj; path = $Path }
}


function Enter-GlobalPauseLock {
    param([string]$Path, [int]$TimeoutSec = 10)
    $lockPath = Join-Path (Split-Path -Parent $Path) 'global-pause.lock'
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        try {
            $script:GlobalPauseLockStream = [System.IO.File]::Open($lockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None)
            return
        }
        catch [System.IO.IOException] {
            if ((Get-Date) -ge $deadline) { throw "Global pause state is locked by another command (waited ${TimeoutSec}s): $lockPath. Retry shortly." }
            Start-Sleep -Milliseconds 100
        }
    }
}
function Release-GlobalPauseLock {
    if ($script:GlobalPauseLockStream) {
        try { $script:GlobalPauseLockStream.Dispose() } catch { }
        $script:GlobalPauseLockStream = $null
    }
}
function Write-GlobalPauseStateAtomic {
    param([string]$Path, [object]$Obj)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $tmp = "$Path.tmp-$([Guid]::NewGuid().ToString('N'))"
    $Obj | ConvertTo-Json -Depth 5 | Set-Content -Path $tmp -Encoding utf8
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}
function Test-GlobalPauseActive {
    param([string]$Path)
    $st = Read-GlobalPauseState -Path $Path
    return [bool]$st.paused
}

function Assert-NotGloballyPaused {
    param([string]$Path)
    $st = Read-GlobalPauseState -Path $Path
    if ($st.paused) {
        throw "GLOBAL PAUSE ACTIVE: factory execution is globally paused (state: $($st.path)). Resume with global-play / /play before dispatching or claiming tasks."
    }
    return $st
}

# ---------------------------------------------------------------- T1081 (issue #1057): stop-all sentinel (engine-enforced)
# Shared sentinel contract with tools/global-pause.ps1 -StopAll/-ClearStopAll
# (T1085): orchestration/state/stop-all.json. Absent or active=false = clear;
# active=true = blocked; any unreadable/empty/corrupt/non-boolean marker =
# FAIL CLOSED (blocked). Never kills the inference backend or any process.

function Get-StopAllStatePath {
    param([string]$Override)
    if ($Override) { return $Override }
    if (-not [string]::IsNullOrWhiteSpace($StateRoot)) {
        return (Join-Path ([System.IO.Path]::GetFullPath($StateRoot)) 'stop-all.json')
    }
    # Default: beside the engine's orchestration dir -> orchestration/state/stop-all.json
    return (Join-Path (Split-Path -Parent $PSScriptRoot) 'state\stop-all.json')
}

function Get-StopAllRawStringProperty {
    # Preserve ISO-8601 strings verbatim (ConvertFrom-Json may coerce dates).
    param([string]$Json, [string]$Name)
    if ([string]::IsNullOrEmpty($Json) -or [string]::IsNullOrEmpty($Name)) { return $null }
    $pattern = '"' + [regex]::Escape($Name) + '"\s*:\s*"((?:[^"\\]|\\.)*)"'
    $m = [regex]::Match($Json, $pattern)
    if (-not $m.Success) { return $null }
    return $m.Groups[1].Value
}

function Read-StopAllState {
    param([string]$Path)
    $res = [ordered]@{
        exists = $false; active = $false; reason = $null; set_at = $null
        cleared_at = $null; cleared_reason = $null; fail_closed = $false; error = $null; path = $Path
    }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $res }
    $res.exists = $true
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { throw 'stop-all marker is empty' }
        $o = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $o -or -not ($o.PSObject.Properties.Name -contains 'active')) { throw "stop-all marker malformed (missing 'active')" }
        if ($o.active -isnot [bool]) { throw "stop-all marker 'active' is not boolean" }
        $res.active = [bool]$o.active
        if ($o.PSObject.Properties.Name -contains 'reason') { $res.reason = [string]$o.reason }
        if ($o.PSObject.Properties.Name -contains 'setAt') {
            $rawSetAt = Get-StopAllRawStringProperty -Json $raw -Name 'setAt'
            if ($null -ne $rawSetAt) { $res.set_at = $rawSetAt } else { $res.set_at = [string]$o.setAt }
        }
        if ($o.PSObject.Properties.Name -contains 'clearedAt') {
            $rawClearedAt = Get-StopAllRawStringProperty -Json $raw -Name 'clearedAt'
            if ($null -ne $rawClearedAt) { $res.cleared_at = $rawClearedAt } else { $res.cleared_at = [string]$o.clearedAt }
        }
        if ($o.PSObject.Properties.Name -contains 'clearedReason') { $res.cleared_reason = [string]$o.clearedReason }
        return $res
    } catch {
        $res.active = $true
        $res.fail_closed = $true
        $res.error = $_.Exception.Message
        return $res
    }
}

function Enter-StopAllLock {
    param([string]$Path, [int]$TimeoutSec = 10)
    $lockPath = Join-Path (Split-Path -Parent $Path) 'stop-all.lock'
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ($true) {
        try {
            $script:StopAllLockStream = [System.IO.File]::Open($lockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None)
            return
        }
        catch [System.IO.IOException] {
            if ((Get-Date) -ge $deadline) { throw "Stop-all state is locked by another command (waited ${TimeoutSec}s): $lockPath. Retry shortly." }
            Start-Sleep -Milliseconds 100
        }
    }
}
function Release-StopAllLock {
    if ($script:StopAllLockStream) {
        try { $script:StopAllLockStream.Dispose() } catch { }
        $script:StopAllLockStream = $null
    }
}

function Assert-NotStopAll {
    param([string]$Path, [string]$HarnessDir, [string]$Operation = '', [string]$TaskId = '')
    $sa = Read-StopAllState -Path $Path
    if (-not $sa.active) { return $sa }
    if ($HarnessDir -and (Test-Path -LiteralPath $HarnessDir)) {
        Write-Journal $HarnessDir 'stop-all-block' $TaskId "op=$Operation reason='$($sa.reason)' setAt='$($sa.set_at)' fail_closed=$($sa.fail_closed)"
    }
    if ($sa.fail_closed) {
        throw "STOP-ALL ACTIVE (fail closed): stop-all marker is unreadable/corrupt at '$($sa.path)': $($sa.error). ${Operation} refused. Recovery: inspect/repair or remove the marker only after confirming no stop-all is intended, or clear with tools/global-pause.ps1 -ClearStopAll (refuses corrupt markers)."
    }
    $rsn = if ($sa.reason) { $sa.reason } else { '(none)' }
    $setAt = if ($sa.set_at) { $sa.set_at } else { '(unknown)' }
    throw "STOP-ALL ACTIVE: all factory execution is stopped (reason='$rsn', setAt='$setAt', state: $($sa.path)). ${Operation} refused. Clear with tools/global-pause.ps1 -ClearStopAll only after reconciling child sessions."
}

function Resolve-OpenCodeExecutable {
    param([string]$Bin)
    $candidate = if ($Bin) { $Bin } else { 'opencode' }
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        return (Resolve-Path -LiteralPath $candidate).Path
    }
    $cmd = Get-Command $candidate -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) {
        if ($cmd.PSObject.Properties['Source'] -and $cmd.Source) { return [string]$cmd.Source }
        if ($cmd.PSObject.Properties['Path'] -and $cmd.Path) { return [string]$cmd.Path }
    }
    return $null
}

function Invoke-OpenCodeSessionInterrupt {
    # CLI counterpart of tools.opencode.session.interrupt. Cooperative interrupt
    # only; never kills the inference backend or any process.
    param([string]$Bin, [string]$SessionId)
    if (-not $Bin) {
        return [ordered]@{ status = 'unavailable'; exitCode = $null; detail = 'opencode CLI not found' }
    }
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $global:LASTEXITCODE = 0
    try {
        try {
            $out = (& $Bin api post "/api/session/$SessionId/interrupt" 2>&1 | Out-String).Trim()
            $code = $LASTEXITCODE
            if ($null -eq $code) { $code = 0 }
            if ($code -eq 0) { return [ordered]@{ status = 'ok'; exitCode = 0; detail = $out } }
            return [ordered]@{ status = 'failed'; exitCode = [int]$code; detail = $out }
        }
        catch {
            return [ordered]@{ status = 'failed'; exitCode = 1; detail = $_.Exception.Message }
        }
    }
    finally { $ErrorActionPreference = $prevEap }
}

function Get-StopAllChildSessions {
    # Enumerate active child sessionIDs recorded on this board (Assigned,
    # InProgress, AwaitingVerification). Read-only: never repairs/mutates state.
    param([string]$HarnessDir)
    $sessions = @()
    $tasksPath = Join-Path $HarnessDir 'tasks.json'
    if (-not (Test-Path -LiteralPath $tasksPath -PathType Leaf)) { return $sessions }
    $state = Read-State $HarnessDir -ReadOnly
    foreach ($t in @($state.tasks)) {
        if ($null -eq $t) { continue }
        $status = [string]$t.status
        if ($status -notin @('Assigned', 'InProgress', 'AwaitingVerification')) { continue }
        $sid = ''
        if ($null -ne $t.sessionID) { $sid = ([string]$t.sessionID).Trim() }
        if ([string]::IsNullOrWhiteSpace($sid)) { continue }
        if ($sessions -notcontains $sid) { $sessions += $sid }
    }
    return $sessions
}

function Invoke-StopAll {
    # T1081: set the stop-all sentinel (reason + setAt recorded in shared state
    # and journal), then enumerate + cooperatively interrupt active child
    # sessions through the OpenCode session API (opencode CLI). Fail closed when
    # enumeration or interruption is unavailable/fails: the sentinel stays
    # ACTIVE and remaining sessionIDs are reported for manual reconciliation.
    param([string]$ProjectPath, [string]$ReasonText, [string]$OpenCodeBin, [switch]$Force, [switch]$DryRun)
    $saPath = Get-StopAllStatePath
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $st = Read-StopAllState -Path $saPath
    if ($st.fail_closed -and -not $Force) {
        $msg = "STOP-ALL marker unreadable/corrupt at '$saPath' (fail closed): $($st.error). Recovery: inspect/repair/remove only if no stop-all intended, or re-run with -Force."
        [Console]::Error.WriteLine($msg)
        throw $msg
    }
    if (-not $DryRun -and -not (Test-Path -LiteralPath $harnessDir)) {
        New-Item -ItemType Directory -Force -Path $harnessDir | Out-Null
    }
    $now = Get-UtcNowStamp
    if ($DryRun) {
        Write-Output "DRY-RUN stop-all: would set STOP-ALL at $saPath (reason='$ReasonText')"
    }
    elseif ($st.active -and -not $st.fail_closed -and -not $Force) {
        $existingSetAt = if ($st.set_at) { $st.set_at } else { $now }
        Write-Output "Already STOP-ALL active (since $existingSetAt; reason='$($st.reason)'). Idempotent: no state change."
        Write-Journal $harnessDir 'stop-all' '' "already_active=true reason='$($st.reason)' setAt='$existingSetAt'"
    }
    else {
        $obj = [ordered]@{ active = $true; reason = [string]$ReasonText; setAt = $now }
        Enter-StopAllLock -Path $saPath
        try { Write-GlobalPauseStateAtomic -Path $saPath -Obj $obj } finally { Release-StopAllLock }
        Write-Journal $harnessDir 'stop-all' '' "reason='$ReasonText' setAt='$now' path=$saPath"
        Write-Output "STOP-ALL ENABLED: $saPath (reason='$ReasonText', setAt='$now')"
    }

    # Enumerate active child sessions (fail closed if board unreadable).
    # T1126 (#1125): -DryRun writes nothing, including on this corrupt-board
    # fail-closed edge: no journal event, no state/backup write; still throws
    # (fail closed) with a non-zero exit.
    $sessions = @()
    try { $sessions = @(Get-StopAllChildSessions -HarnessDir $harnessDir) }
    catch {
        if ($DryRun) {
            $msg = "DRY-RUN stop-all: child-session enumeration failed (fail closed): $($_.Exception.Message). No state, journal, or interrupt writes were made. Interrupt active child sessions manually via tools.opencode.session.interrupt and re-run."
        }
        else {
            $msg = "STOP-ALL remains ACTIVE; child-session enumeration failed (fail closed): $($_.Exception.Message). Interrupt active child sessions manually via tools.opencode.session.interrupt and re-run."
            Write-Journal $harnessDir 'stop-all-interrupt-fail-closed' '' $msg
        }
        [Console]::Error.WriteLine($msg)
        throw $msg
    }
    if ($sessions.Count -eq 0) {
        if ($DryRun) { Write-Output 'DRY-RUN stop-all: no active child sessions recorded; nothing to interrupt.' }
        else { Write-Output 'No active child sessions recorded on this board; nothing to interrupt. STOP-ALL remains ACTIVE until cleared.' }
        return
    }
    if ($DryRun) {
        foreach ($sid in $sessions) { Write-Output "DRY-RUN stop-all: would POST /api/session/$sid/interrupt" }
        return
    }
    $bin = Resolve-OpenCodeExecutable -Bin $OpenCodeBin
    if (-not $bin) {
        $sidList = ($sessions -join ',')
        $msg = "STOP-ALL remains ACTIVE; FAIL-CLOSED: OpenCode session API unreachable from script (opencode CLI not found: '$OpenCodeBin'). Interrupt remaining session(s) manually via tools.opencode.session.interrupt: $sidList"
        Write-Journal $harnessDir 'stop-all-interrupt-fail-closed' '' "opencode_bin_missing=$OpenCodeBin sessions=$sidList"
        [Console]::Error.WriteLine($msg)
        throw $msg
    }
    $ok = @()
    $failed = @()
    foreach ($sid in $sessions) {
        if ($DryRun) {
            Write-Output "DRY-RUN stop-all: would POST /api/session/$sid/interrupt"
            continue
        }
        $res = Invoke-OpenCodeSessionInterrupt -Bin $bin -SessionId $sid
        if ($res.status -eq 'ok') {
            $ok += $sid
            Write-Journal $harnessDir 'stop-all-interrupt' '' "session=$sid status=ok exit=$($res.exitCode)"
            Write-Output "STOP-ALL: interrupted child session $sid"
        }
        else {
            $failed += $sid
            Write-Journal $harnessDir 'stop-all-interrupt-fail-closed' '' "session=$sid status=$($res.status) exit=$($res.exitCode) detail=$($res.detail)"
            Write-Output "STOP-ALL: FAILED to interrupt child session $sid (status=$($res.status), exit=$($res.exitCode)): $($res.detail)"
        }
    }
    if ($failed.Count -gt 0) {
        $msg = "STOP-ALL remains ACTIVE; FAIL-CLOSED: $($failed.Count) child session(s) not interrupted: $($failed -join ', '). Interrupt remaining manually via tools.opencode.session.interrupt. Never kill the inference backend."
        [Console]::Error.WriteLine($msg)
        throw $msg
    }
    Write-Output "STOP-ALL: interrupted $($ok.Count) child session(s); sentinel remains ACTIVE until cleared after reconciliation."
}

function Invoke-ClearStopAll {
    param([string]$ProjectPath, [string]$ReasonText)
    $saPath = Get-StopAllStatePath
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $st = Read-StopAllState -Path $saPath
    if ($st.fail_closed) {
        $msg = "STOP-ALL marker unreadable/corrupt at '$saPath' (fail closed, not clearing): $($st.error). Recovery: inspect/repair state manually."
        [Console]::Error.WriteLine($msg)
        throw $msg
    }
    if (-not $st.active) {
        Write-Output 'STOP-ALL is not active. No changes made.'
        return
    }
    if (-not (Test-Path -LiteralPath $harnessDir)) {
        New-Item -ItemType Directory -Force -Path $harnessDir | Out-Null
    }
    $now = Get-UtcNowStamp
    $clearedReason = if ($st.reason) { $st.reason } elseif ($ReasonText) { $ReasonText } else { '' }
    $obj = [ordered]@{ active = $false; clearedAt = $now; clearedReason = $clearedReason }
    Enter-StopAllLock -Path $saPath
    try { Write-GlobalPauseStateAtomic -Path $saPath -Obj $obj } finally { Release-StopAllLock }
    Write-Journal $harnessDir 'stop-all-clear' '' "clearedReason='$clearedReason' clearedAt=$now setAt='$($st.set_at)' path=$saPath"
    Write-Output "STOP-ALL CLEARED: $saPath (clearedAt=$now)"
}

# ---------------------------------------------------------------- I85B (issue #85 batch 1): operation policy

# Single in-engine classification of the engine's consequential operations by
# the documented risk classes (destructive / external / deployment-publishing /
# configuration-dependency / ordinary write). This table is the codification;
# the enforcement hooks are the guards named below - policy enforced by engine
# code, not prompts/docs. Anything classified destructive must carry a guard
# here (refuse-by-default: Get-OperationRiskClass refuses unclassified ops).
$script:OperationRiskTable = [ordered]@{
    'claim-force'   = 'destructive'              # guard: Claim-Task - -Force requires -Reason, journalled
    'block'         = 'destructive'              # guard: Block-Task - worker-death gate (Assert-WorkerDead)
    'fail'          = 'destructive'              # guard: Fail-Task - worker-death gate (Assert-WorkerDead)
    'reap'          = 'destructive'              # guard: Reap-StaleTasks - pid+start-time identity, fail-safe holds; T1192/D4: owner-lease guarded
    'update'        = 'deployment-publishing'    # guard: Invoke-EngineUpdate - safe-boundary scan (unchanged)
    'init-register' = 'configuration-dependency' # guard: Init-Harness -Register - atomic registry write, corrupt refused
    'health-probe'  = 'external'                 # read-only dispatch admission probe (next); no mutation
    'add'           = 'ordinary write'
    'claim'         = 'ordinary write'
    'start'         = 'ordinary write'
    'impl-done'     = 'ordinary write'
    'doc-fix'       = 'ordinary write'   # T242/#334: orchestrator direct prose edit -> AwaitingVerification (no self-verify)
    'verify'        = 'ordinary write'
    'verify-batch'  = 'ordinary write'   # T238/#330: batched stage verdicts, ONE journal event + ONE state write
    'complete'      = 'ordinary write'
    'reopen'        = 'ordinary write'
    'reassign'      = 'ordinary write'   # T456/#574: wrong-identity recovery, journal-first
    'unblock'       = 'ordinary write'
    'pause'         = 'ordinary write'
    'resume'        = 'ordinary write'
    'retitle'       = 'ordinary write'   # T308/#341: title/description update, journal-first
    'link-issue'    = 'ordinary write'   # T239/#331: cross-link a task to a GitHub issue, journal-first
    'sync'          = 'ordinary write'   # T1192/D4 (#1208): owner-lease guarded at the dispatcher (promotions + tracker links mutate the board)
    'sync-from-github' = 'ordinary write' # T1192/D4 (#1208): explicit GH->board reconciliation; owner-lease guarded at the dispatcher
    'event'         = 'ordinary write'
    'receipt'       = 'ordinary write' # T032/#84: journal-only evidence record (the 'receipt' event IS
                                       # the authoritative store); validation precedes any write; read
                                       # mode (no -Op) never journals
    'checkpoint'    = 'ordinary write'
    'compact'       = 'ordinary write'   # T458/#586: Compress-Board - archive older Completed records,
                                        # stub the board (deps keep resolving); archive written before state
    'merge-admission' = 'ordinary write' # guard: Invoke-MergeAdmission - board read-only; persists the admission
                                        # record (artifact), journals only on ACCEPT; REJECT throws (exit 1);
                                        # T1192/D4: owner-lease guarded (a stale lease cannot admit)
    'restore'       = 'ordinary write'   # guard: Restore-TaskChanges (I85E) - board read-only; fail-closed
                                        # manifest/identity gates; dirty-owned-file refusal; journal-only event;
                                        # T1192/D4: owner-lease guarded
    'restore-force' = 'destructive'      # guard: Restore-TaskChanges - -Force requires -Reason (conflict
                                        # bypass), reason journalled with the restore event (I85B pattern)
}

function Get-OperationRiskClass {
    # Refuse-by-default: an unclassified operation is an error (classify it in
    # the table with its guard first), never a silent pass.
    param([string]$Operation)
    if (-not $script:OperationRiskTable.Contains($Operation)) {
        throw "operation risk table: '$Operation' is not classified (fail closed - add it to the table with its guard)"
    }
    return $script:OperationRiskTable[$Operation]
}

function Get-WorkerLiveness {
    # I85B (issue #85 batch 1): pid+start-time identity check shared by the
    # block/fail worker-death gates - same logic Reap-StaleTasks uses. The
    # engine NEVER terminates processes (hard rule): this only observes.
    # Returns: 'none' (no worker recorded) | 'dead' (pid gone) | 'alive'
    # (pid alive, identity verified) | 'abandoned' (pid alive, start-time
    # mismatch = pid reuse, original owner gone) | 'unknown' (liveness or
    # identity indeterminate - callers must fail closed).
    param($Task)
    $pid0 = [int]$Task.workerPid
    if ($pid0 -le 0) { return 'none' }
    $proc = Get-Process -Id $pid0 -ErrorAction SilentlyContinue
    if (-not $proc) { return 'dead' }
    # StartTime may be inaccessible (access denied) -> indeterminate, fail closed.
    $procStart = $null
    try { $procStart = $proc.StartTime.ToUniversalTime() } catch { return 'unknown' }
    if (-not $Task.workerPidStart) { return 'unknown' }   # legacy record: identity unconfirmable
    try {
        # T1158: Kind-independent UTC parse (same as Reap-StaleTasks): the
        # [datetime] cast mislabels 'Z' strings as Local on PS5.1 and the
        # ToUniversalTime() normalisation then shifts by the host offset.
        if ($Task.workerPidStart -is [DateTime]) {
            $recStart = if ($Task.workerPidStart.Kind -eq [DateTimeKind]::Utc) { $Task.workerPidStart } else { $Task.workerPidStart.ToUniversalTime() }
        } else {
            $recStart = [DateTimeOffset]::Parse([string]$Task.workerPidStart, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).UtcDateTime
        }
    }
    catch { return 'unknown' }                            # corrupt recorded start time
    if ([Math]::Abs(($procStart - $recStart).TotalSeconds) -lt 2) { return 'alive' }
    return 'abandoned'
}

function Assert-WorkerDead {
    # I85B (issue #85 batch 1): refuse block/fail while the recorded worker is
    # still alive - a task that is "safely blocked" must not have a live worker
    # continuing to write. Fail closed on indeterminate liveness. Never
    # terminates anything (hard rule): the worker must be stopped externally.
    param($Task, [string]$Verb)
    $liveness = Get-WorkerLiveness $Task
    if ($liveness -eq 'alive') {
        throw "Cannot $Verb task '$($Task.id)': recorded worker pid $($Task.workerPid) is STILL ALIVE (identity verified). The engine never terminates processes - stop the worker externally, obtain death evidence (e.g. a reap-style pid check showing the pid gone), then retry $Verb."
    }
    if ($liveness -eq 'unknown') {
        throw "Cannot $Verb task '$($Task.id)': worker liveness indeterminate (pid $($Task.workerPid); fail closed). Determine liveness externally, then retry $Verb."
    }
    # 'none' / 'dead' / 'abandoned' (pid reuse): no live original owner -> allow.
}

# ---------------------------------------------------------------- I85C (issue #85 batch 2): merge admission

# Diff-derived pre-merge admission is a REQUIRED gate (issue #85 work order 2;
# inventory gap #3). The verdict is mechanically consumable: REJECT exits
# non-zero (suites/CI/merge tooling can enforce), the record is persisted for
# independent review, and tools/merge-readiness.ps1 fails closed without one.

# Mechanically checkable subset of "interface/compatibility changes" - kept
# deliberately small; a match is an advisory FLAG on the record (reviewable),
# never a silent auto-reject. Matching is case-insensitive on normalised
# project-relative paths.
$script:SharedStateDirPrefixes = @('.harness\', 'config\', 'agents\')
$script:SharedStateFileNames = @('opencode.json', 'agents.md')
$script:DependencyManifestNames = @('package.json', 'package-lock.json', 'yarn.lock', 'pnpm-lock.yaml',
    'requirements.txt', 'pyproject.toml', 'cargo.toml', 'go.mod', 'composer.json', 'gemfile')

function Get-AdmissionRefDirName {
    # Filesystem-safe '<id>-<ref>' directory component for the admission record.
    # tools/merge-readiness.ps1 must apply the SAME rule (keep in sync).
    param([string]$Id, [string]$Ref)
    return "$Id-$Ref" -replace '[^A-Za-z0-9._-]', '-'
}

function Get-AdmissionChangedFiles {
    # Derive the diff's changed files (issue #85 work order 2: "branch/diff ref
    # or file list"). Two sources:
    #   -Files     : explicit list (comma-separated string or string array; every entry treated as modified);
    #   -Base/-Head: git diff --name-status -M (A/M/D/R with rename detection).
    # Returns an array of [ordered]@{ path; status; oldPath }. Throws when no
    # usable diff source exists - no diff, no admission (fail closed).
    param([string]$ProjectRoot)
    $fileList = @(Normalize-FileList -List $Files)
    if ($fileList.Count -gt 0) {
        return @($fileList | ForEach-Object { [ordered]@{ path = $_; status = 'M'; oldPath = $null } })
    }
    if (-not $Base -or -not $Head) {
        throw 'merge-admission needs a diff source: -Files <list>, or -Base <ref> -Head <ref> (git diff). Refusing (fail closed).'
    }
    # EAP Continue around native git call: PS5.1 turns stderr 2>&1 into terminating
    # ErrorRecord under EAP Stop (C4/T509). Preserve fail-closed semantics.
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = @(git -C $ProjectRoot diff --name-status -M "$Base...$Head" 2>&1) }
    catch { $ErrorActionPreference = $prevEap; throw "merge-admission: git unavailable for diff '$Base...$Head': $($_.Exception.Message). Refusing (fail closed)." }
    $gitExit = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    if ($gitExit -ne 0) {
        throw "merge-admission: git diff '$Base...$Head' failed (exit $gitExit): $(@($out | ForEach-Object { "$_" }) -join ' '). Refusing (fail closed)."
    }
    $result = @()
    foreach ($line in $out) {
        if (-not "$line".Trim()) { continue }
        $parts = "$line" -split "`t"
        if ($parts.Count -lt 2) { throw "merge-admission: unparseable git name-status line '$line'. Refusing (fail closed)." }
        $st = $parts[0]
        if ($st -match '^[RC]\d*$') {
            # rename/copy: old path -> new path (both paths are "touched")
            if ($parts.Count -lt 3) { throw "merge-admission: unparseable rename line '$line'. Refusing (fail closed)." }
            $result += ,[ordered]@{ path = $parts[2]; status = 'R'; oldPath = $parts[1] }
        }
        elseif ($st -match '^[ADMTU]$') {
            $result += ,[ordered]@{ path = $parts[1]; status = $st.Substring(0, 1); oldPath = $null }
        }
        else { throw "merge-admission: unknown git status '$st' in line '$line'. Refusing (fail closed)." }
    }
    if (-not $result.Count) { throw "merge-admission: diff '$Base...$Head' is empty - nothing to admit. Refusing (fail closed)." }
    return $result
}

function Invoke-MergeAdmission {
    # I85C (issue #85 batch 2, work order 2): diff-derived pre-merge admission -
    # enforced HERE in engine code, not prose. Checks:
    #   1. overlap with in-flight task file claims (reuses the claim-time
    #      Test-FileConflict/Get-InFlightTasks logic against the diff's files);
    #   2. interface/compatibility flags (mechanically checkable subset:
    #      rename/delete of an in-flight claimed file; shared-state/config
    #      paths; dependency manifests) - advisory, recorded on the record;
    #   3. test-coverage evidence: the owning task's impl-done handoff must
    #      carry 'tests' (missing = hard reject); 'commands' absence is a flag.
    #      T564 (issue #727) repair path: a task that is ALREADY Verified (or
    #      Completed) whose handoff was lost/incomplete (e.g. a journal rebuild
    #      never reconstructs the handoff block) can be admitted through the
    #      DOCUMENTED repair path - mandatory non-empty -RepairReason, a
    #      post-Verified status, and surviving external verification records on
    #      the task. The repair is recorded on the admission record and
    #      journalled; every other missing-handoff case (never-verified /
    #      in-progress / no reason) still hard-rejects, and repair NEVER
    #      overrides other reject reasons (overlap, flags are unaffected).
    # Verdict ACCEPT/REJECT with reasons is persisted under
    # .harness\evidence\admission\<id>-<ref>\record.json (linked to task + ref,
    # independently reviewable). REJECT: record persisted (the refusal artifact),
    # NO journal/state write, throw -> non-zero exit. ACCEPT: record + a journal
    # 'event' reference (FR-09 pattern). Board state is NEVER mutated here.
    param([string]$ProjectPath)
    if (-not $Id) { throw 'merge-admission requires -Id (the owning board task the admission record is linked to).' }
    if (-not $Ref) { throw 'merge-admission requires -Ref (the diff reference: branch name or diff id).' }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T1376 (#1376): merge-admission is board-GLOBAL and mutually exclusive across
    # sessions: the dispatcher registers session presence (identity gate) and
    # holds the cooperative board-global lock for the duration of this call.
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $projectRoot = (Get-Item $harnessDir).Parent.FullName
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    $changed = @(Get-AdmissionChangedFiles -ProjectRoot $projectRoot)
    $allPaths = @()
    foreach ($ch in $changed) { $allPaths += $ch.path; if ($ch.oldPath) { $allPaths += $ch.oldPath } }
    $reasons = @()
    $flags = @()

    # 1. Overlap vs in-flight claims - pseudo-task so the existing conflict logic
    #    (directory-aware Test-PathOverlap, in-flight scope) is reused unchanged;
    #    the owning task's own claims are skipped by design (id match).
    $overlaps = @(Test-FileConflict $State ([ordered]@{ id = [string]$Id; files = $allPaths }))
    foreach ($ov in $overlaps) { $reasons += "overlap:$ov" }

    # 2a. Rename/delete of an in-flight claimed file (the owning task's own
    #     rename/delete of a claimed file is caught here even though overlap
    #     skips it).
    foreach ($other in (Get-InFlightTasks $State)) {
        foreach ($cf in @($other.files)) {
            foreach ($ch in $changed) {
                if ($ch.status -ne 'D' -and $ch.status -ne 'R') { continue }
                $target = $(if ($ch.status -eq 'R') { $ch.oldPath } else { $ch.path })
                if (Test-PathOverlap $cf $target) { $flags += "rename-delete-claimed:$($other.id):$target" }
            }
        }
    }
    # 2b. Shared-state/config paths + dependency manifests.
    foreach ($pth in @($allPaths | Select-Object -Unique)) {
        $np = $pth.Trim('\', '/').ToLowerInvariant().Replace('/', '\')
        $leaf = Split-Path $np -Leaf
        $shared = $false
        foreach ($pre in $script:SharedStateDirPrefixes) { if ($np.StartsWith($pre)) { $shared = $true; break } }
        if (-not $shared -and ($script:SharedStateFileNames -contains $leaf)) { $shared = $true }
        if ($shared) { $flags += "shared-state:$pth" }
        if ($script:DependencyManifestNames -contains $leaf) { $flags += "dependency-manifest:$pth" }
    }

    # 3. Test-coverage evidence on the owning task (impl-done handoff, FR-10).
    #    T564 (issue #727): the repair path is eligible ONLY when the task is
    #    post-Verified, carries external verification records, AND a mandatory
    #    non-empty -RepairReason is supplied; anything ambiguous fails closed
    #    into the normal coverage rejection (a supplied-but-ineligible repair
    #    attempt is documented on the record, never silently ignored).
    $handoff = $t.handoff
    $repair = $null
    $repairAttempted = $false
    if (-not ($handoff -and $handoff.tests)) {
        $repairEligible = (
            $t.status -in @('Verified', 'Completed') -and
            @($t.verification).Count -gt 0 -and
            -not [string]::IsNullOrWhiteSpace($RepairReason)
        )
        if ($repairEligible) {
            $repair = [ordered]@{
                reason         = (([string]$RepairReason).Trim() -replace '\s+', ' ')
                taskStatus     = [string]$t.status
                verifiedStages = @(@($t.verification | ForEach-Object { [int]$_['stage'] }) | Sort-Object -Unique)
            }
        }
        else {
            $reasons += 'coverage:missing-tests'
            if (-not [string]::IsNullOrWhiteSpace($RepairReason)) { $repairAttempted = $true }
        }
    }
    if (-not ($handoff -and $handoff.commands)) { $flags += 'coverage:no-commands-recorded' }

    # Verdict + persisted record (the artifact - written for BOTH outcomes so a
    # rejection is as independently reviewable as an acceptance).
    $verdict = $(if ($reasons.Count -gt 0) { 'REJECT' } else { 'ACCEPT' })
    $dirName = Get-AdmissionRefDirName $Id $Ref
    $evidDir = Join-Path $harnessDir (Join-Path 'evidence' (Join-Path 'admission' $dirName))
    $recordRel = ".harness\evidence\admission\$dirName\record.json"
    $record = [ordered]@{
        verdict       = $verdict
        task          = [string]$Id
        ref           = [string]$Ref
        base          = $(if ($Base) { [string]$Base } else { $null })
        head          = $(if ($Head) { [string]$Head } else { $null })
        diffSource    = $(if ($Files) { 'file-list' } else { 'git' })
        engineVersion = $script:EngineVersion
        generatedAt   = Get-UtcNowStamp
        changedFiles  = $changed
        overlaps      = $overlaps
        interfaceFlags = $flags
        coverage      = [ordered]@{
            handoff  = [bool]$handoff
            tests    = $(if ($handoff) { [string]$handoff.tests } else { $null })
            commands = $(if ($handoff) { [string]$handoff.commands } else { $null })
        }
        repair        = $(if ($repair) { $repair } else { $null })          # T564/#727: documented repair evidence (null = none)
        repairAttempted = $repairAttempted                                 # T564/#727: -RepairReason supplied but ineligible (fail closed)
        reasons       = $reasons
        recordPath    = $recordRel
    }
    New-Item -ItemType Directory -Force -Path $evidDir | Out-Null
    $record | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $evidDir 'record.json') -Encoding UTF8

    if ($verdict -eq 'REJECT') {
        # Refusal artifact persisted; nothing else touched (no journal, no state).
        throw "merge-admission REJECTED for task '$Id' ref '$Ref' (record: $recordRel): $($reasons -join '; '). Resolve the reasons and re-run."
    }
    # ACCEPT: journal the reference (FR-09 'event' pattern) - the only journal write.
    # T564 (issue #727): a repair-path acceptance is auditable in the same event
    # (repair=yes + the documented reason; quotes stripped, whitespace collapsed
    # so the reason cannot forge journal structure).
    $admEvt = "type=merge-admission verdict=ACCEPT ref=$Ref record=$recordRel overlaps=$($overlaps.Count) flags=$($flags.Count)"
    if ($repair) { $admEvt += " repair=yes repairReason='$(([string]$repair.reason) -replace "'", '')'" }
    Write-Journal $harnessDir 'event' $Id $admEvt
    # I85E (4.4): link the admission record to the task's checkpoint manifest when
    # one exists (task <-> admission <-> checkpoint linkage). Additive; journal-
    # first - the event above is the authoritative record, the manifest the derived
    # link. A REJECT never gets here (it threw before any write), so a refused
    # admission is never linked as a merge record.
    $admAt = Get-UtcNowStamp
    $null = Update-CheckpointManifest -HarnessDir $harnessDir -Id $Id -Mutator {
        param($m, $at, $rec, $refx)
        $prev = $m.merge
        $m.merge = [ordered]@{
            at              = $at
            detail          = $(if ($prev -and $prev.detail) { [string]$prev.detail } else { $null })
            ref             = $refx
            admissionRecord = $rec
        }
    } -MutatorArgs @($admAt, $recordRel, [string]$Ref)
    Write-Output "merge-admission ACCEPT: task=$Id ref=$Ref record=$recordRel (files=$($changed.Count), flags=$($flags.Count))"
}

# ---------------------------------------------------------------- I85E (issue #85 batch 4): reversible integration checkpoints
# Issue #85 work order 4 (underlying requirement issue #19): a completed task's
# changes must be recoverable without disturbing anything else. Three pieces:
#   A. integration identity - impl-done records the task's branch + full HEAD
#      commit on the handoff (task-linked; Write-Checkpoint's probe is
#      project-level and unlinked) and journals it with the handoff;
#   B. checkpoint manifest - the durable per-task artifact joining
#      task <-> branch <-> commit <-> declared/changed files <-> merge record
#      (.harness\evidence\checkpoints\<id>\manifest.json, the I85C evidence-tree
#      convention). It is the DURABLE carrier of the identity: the handoff block
#      is NOT journal-reconstructed on a rebuild (New-RebuiltTask hands back a
#      null handoff), so identity recorded only on tasks.json would be lost.
#   C. restore verb - task-scoped restore of ONLY the task's owned changes from
#      the recorded identity; unrelated work is never touched (core acceptance).

function Invoke-GitProbe {
    # git probe with the EAP relaxed around the call: PS 5.1 turns native stderr
    # lines into ErrorRecords and $ErrorActionPreference='Stop' would make
    # informational stderr (or a failed probe's own message) a terminating error.
    # Returns @{ Exit; Out } (Out = string array). NEVER throws on a non-zero
    # exit - what a failed probe MEANS (fail closed vs best-effort) is decided by
    # the calling verb, never here.
    param([string]$ProjectRoot, [string[]]$GitArgs)
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $out = & git -C $ProjectRoot @GitArgs 2>&1 }
    finally { $ErrorActionPreference = $prevEap }
    return @{ Exit = $LASTEXITCODE; Out = @($out | ForEach-Object { "$_" }) }
}

function Get-IntegrationIdentity {
    # I85E (A): the task's INTEGRATION identity - the branch + full HEAD commit
    # hash its changes integrate from.
    # Source: -Ref when given - an explicit branch, resolved REPO-WIDE (git
    #   worktrees share the object database, so a kept worktree branch resolves
    #   from the board's repo). An unresolvable -Ref is a HARD error: an explicit
    #   identity request must never silently record null.
    # Otherwise: a best-effort probe of the project's own checkout (the
    #   Write-Checkpoint pattern - git unavailable / not a repo / no commits ->
    #   null fields and impl-done still proceeds; `restore` then fails closed on
    #   the missing identity). Detached HEAD records the commit, no branch.
    param([string]$ProjectRoot, [string]$Ref)
    $identity = [ordered]@{ branch = $null; commit = $null }
    if ($Ref) {
        $r = Invoke-GitProbe $ProjectRoot @('rev-parse', '--verify', "$Ref^{commit}")
        if ($r.Exit -ne 0 -or -not $r.Out.Count -or -not "$($r.Out[0])".Trim()) {
            throw "impl-done: -Ref '$Ref' does not resolve to a commit in the project repo; refusing to record an unverifiable integration identity."
        }
        $identity.branch = [string]$Ref
        $identity.commit = "$($r.Out[0])".Trim()
        return $identity
    }
    $c = Invoke-GitProbe $ProjectRoot @('rev-parse', 'HEAD')
    if ($c.Exit -eq 0 -and $c.Out.Count -and "$($c.Out[0])".Trim()) {
        $identity.commit = "$($c.Out[0])".Trim()
        $b = Invoke-GitProbe $ProjectRoot @('rev-parse', '--abbrev-ref', 'HEAD')
        if ($b.Exit -eq 0 -and $b.Out.Count) {
            $bn = "$($b.Out[0])".Trim()
            if ($bn -and $bn -ne 'HEAD') { $identity.branch = $bn }
        }
    }
    return $identity
}

function Get-CheckpointManifestPath {
    # Per-task checkpoint manifest location (I85E, B): the I85C evidence-tree
    # convention (.harness\evidence\<kind>\<key>\record.json), one directory per
    # task id (ids are unique per board).
    param([string]$HarnessDir, [string]$Id)
    return (Join-Path $harnessDir (Join-Path 'evidence' (Join-Path 'checkpoints' (Join-Path $Id 'manifest.json'))))
}

function Read-CheckpointManifest {
    # STRICT manifest reader (fail closed): missing file / unparseable JSON /
    # non-object -> throw. No consumer ever guesses over a corrupt manifest.
    param([string]$HarnessDir, [string]$Id)
    $path = Get-CheckpointManifestPath $HarnessDir $Id
    if (-not (Test-Path -LiteralPath $path)) {
        throw "no checkpoint manifest for task '$Id' (expected: $path). Manifests are written at impl-done (I85E); refusing (fail closed)."
    }
    $m = $null
    try { $m = (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json) } catch { $m = $null }
    if ($null -eq $m -or $m -isnot [System.Management.Automation.PSCustomObject]) {
        throw "checkpoint manifest for task '$Id' is corrupt/unparseable ($path). Refusing (fail closed)."
    }
    return $m
}

function Write-CheckpointManifest {
    # Atomic artifact write (temp + rename, the Write-State shape). The manifest
    # is an evidence ARTIFACT, not board state - the P008 journal-first ordering
    # governs tasks.json/journal, and is unaffected by this write.
    param($Manifest, [string]$HarnessDir, [string]$Id)
    $path = Get-CheckpointManifestPath $HarnessDir $Id
    New-Item -ItemType Directory -Force -Path (Split-Path $path -Parent) | Out-Null
    $json = $Manifest | ConvertTo-Json -Depth 15
    $tmp = "$path.tmp-$PID"
    Set-Content -Path $tmp -Value $json -Encoding utf8
    try {
        Move-Item -Path $tmp -Destination $path -Force
    }
    catch {
        Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
        throw "checkpoint manifest write failed for '$path': $($_.Exception.Message)"
    }
}

function Update-CheckpointManifest {
    # I85E linkage helper: applies $Mutator (invoked as `& $Mutator $manifest
    # @MutatorArgs`) to the task's checkpoint manifest IF one exists; returns
    # $false when the task has none - the linkage paths are ADDITIVE (a merge
    # event / admission for a task without a manifest stays journal/record-only).
    # A corrupt manifest is never guessed over (the strict reader throws).
    param([string]$HarnessDir, [string]$Id, [scriptblock]$Mutator, [object[]]$MutatorArgs = @())
    $path = Get-CheckpointManifestPath $HarnessDir $Id
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    $m = Read-CheckpointManifest -HarnessDir $HarnessDir -Id $Id
    & $Mutator $m @MutatorArgs
    $m.updatedAt = Get-UtcNowStamp
    Write-CheckpointManifest $m $HarnessDir $Id
    return $true
}

function ConvertTo-NameList {
    # Accepts $null, a scalar string, a comma-separated string, or a string/int
    # array (PowerShell binds unquoted `-Deps T001,T002` as an array). Returns a
    # trimmed, de-duped list preserving first-seen order. Empty tokens (from
    # trailing/double commas) are ignored; a null element is rejected.
    param([object]$Value, [string]$Name = 'Value')
    if ($null -eq $Value) { return @() }
    $raw = @($Value)
    if ($raw.Count -eq 0) { return @() }
    if ($raw.Count -eq 1 -and $null -eq $raw[0]) { return @() }
    if ($raw.Count -eq 1 -and [string]::IsNullOrWhiteSpace([string]$raw[0])) { return @() }
    $items = @()
    foreach ($v in $raw) {
        if ($null -eq $v) { throw "Invalid -${Name} value: null element. Expected a comma-separated string or string array (e.g. -${Name} a,b or -${Name} @('a','b'))." }
        foreach ($piece in ([string]$v -split ',')) {
            $trimmed = $piece.Trim()
            if ($trimmed -eq '') { continue }
            $items += $trimmed
        }
    }
    return @($items | Select-Object -Unique)
}

function ConvertTo-VerifyStages {
    # Accepts $null (not provided), a scalar string, a comma-separated string, or
    # a string/int array (PowerShell binds unquoted `-Verify 1,2,3,6` as an array).
    # Returns sorted unique [int] stages in 1..6. Rejects invalid/empty values
    # with a clear actionable message; never silently coerces to a wrong stage list.
    param([object]$Value)
    if ($null -eq $Value) { return $null }
    $raw = @($Value)
    if ($raw.Count -eq 0) { return $null }
    $stages = @()
    $sawToken = $false
    foreach ($v in $raw) {
        if ($null -eq $v) { throw "Invalid -Verify value: null element. Expected stage numbers 1-6 (e.g. -Verify 1,2,3,6 or -Verify '1,2,3,6')." }
        $text = [string]$v
        if ([string]::IsNullOrWhiteSpace($text)) { continue }
        foreach ($piece in ($text -split ',')) {
            $trimmed = $piece.Trim()
            if ($trimmed -eq '') { continue }
            $sawToken = $true
            $n = 0
            if (-not [int]::TryParse($trimmed, [ref]$n)) {
                throw "Invalid -Verify value '$trimmed'. Expected integers 1-6, comma-separated (e.g. -Verify 1,2,3,6 or -Verify '1,2,3,6')."
            }
            if ($n -lt 1 -or $n -gt 6) {
                throw "Invalid -Verify stage '$n'. Allowed stages are 1-6 only (e.g. -Verify 1,2,3,6)."
            }
            $stages += $n
        }
    }
    if (-not $sawToken) {
        throw "Invalid -Verify value: no stages specified. Expected integers 1-6 (e.g. -Verify 1,2,3,6)."
    }
    $stages = @($stages | Sort-Object -Unique)
    return ,$stages
}

function Normalize-FileList {
    # -Files convention: comma-separated project-relative paths or string array ->
    # a normalised unique array (forward slashes, trimmed; git pathspec compatible).
    param([object]$List)
    $items = @(ConvertTo-NameList -Value $List -Name 'Files')
    if (-not $items.Count) { return @() }
    return @($items | ForEach-Object { $_.Replace('\', '/') } | Where-Object { $_ } | Select-Object -Unique)
}

function Get-TaskEvidenceDir {
    # Canonical evidence root for a task, resolved INSIDE the given harness dir
    # (i.e. inside the worktree when running isolated). Agents MUST write evidence
    # here (relative to the worktree root, e.g. .harness/evidence/<ID>), never to an
    # absolute main-checkout path.
    param([string]$HarnessDir, [string]$Id)
    return (Join-Path $HarnessDir (Join-Path 'evidence' $Id))
}

function Resolve-MainCheckoutRoot {
    # I85F (issue #326 / T234): resolve the primary (main) worktree root for the
    # project repo. Worktree-isolated agents run inside a linked worktree; evidence
    # they write under .harness/evidence/<ID> lives in that worktree. The lifecycle
    # (impl-done / merge) auto-collects it to the primary checkout so the board's
    # evidence is canonical in one place.
    # Returns the primary worktree path, or $null when it cannot be determined, when
    # git is unavailable, when not a repo, or when the project root IS the primary.
    param([string]$ProjectRoot)
    if (-not $ProjectRoot) { return $null }
    $r = Invoke-GitProbe $ProjectRoot @('worktree', 'list', '--porcelain')
    if ($r.Exit -ne 0 -or -not $r.Out) { return $null }
    $primary = $null
    foreach ($line in @($r.Out)) {
        if ("$line" -match '^worktree\s+(.+)$') { $primary = $Matches[1].Trim(); break }
    }
    if (-not $primary) { return $null }
    try { $primary = (Resolve-Path -LiteralPath $primary -ErrorAction Stop).Path } catch { return $null }
    $proj = $ProjectRoot
    try { $proj = (Resolve-Path -LiteralPath $ProjectRoot -ErrorAction Stop).Path } catch { }
    if ($primary.TrimEnd('\','/') -ieq $proj.TrimEnd('\','/')) { return $null }
    return $primary
}

function Get-LinkedWorktreeRoots {
    # Returns linked (non-primary) worktree roots for the repo containing ProjectRoot.
    param([string]$ProjectRoot)
    $r = Invoke-GitProbe $ProjectRoot @('worktree', 'list', '--porcelain')
    if ($r.Exit -ne 0 -or -not $r.Out) { return @() }
    $roots = @()
    $first = $true
    foreach ($line in @($r.Out)) {
        if ("$line" -match '^worktree\s+(.+)$') {
            $wt = $Matches[1].Trim()
            if ($first) { $first = $false; continue } # primary
            try { $wt = (Resolve-Path -LiteralPath $wt -ErrorAction Stop).Path } catch { }
            if ($wt) { $roots += $wt }
        }
    }
    return @($roots)
}

function Copy-TaskEvidenceDir {
    # Copy/refresh evidence files from $Src into $Dest (additive; never deletes dest files).
    param([string]$Src, [string]$Dest)
    New-Item -ItemType Directory -Force -Path $Dest | Out-Null
    $copied = 0
    Get-ChildItem -LiteralPath $Src -Recurse -File | ForEach-Object {
        $rel = $_.FullName.Substring($Src.Length).TrimStart('\','/')
        $target = Join-Path $Dest $rel
        $targetDir = Split-Path $target -Parent
        if (-not (Test-Path -LiteralPath $targetDir -PathType Container)) {
            New-Item -ItemType Directory -Force -Path $targetDir | Out-Null
        }
        $doCopy = $true
        if (Test-Path -LiteralPath $target -PathType Leaf) {
            if ($_.Length -eq (Get-Item -LiteralPath $target).Length) {
                $srcHash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash
                $dstHash = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash
                if ($srcHash -eq $dstHash) { $doCopy = $false }
            }
        }
        if ($doCopy) { Copy-Item -LiteralPath $_.FullName -Destination $target -Force; $copied++ }
    }
    return $copied
}

function Collect-TaskEvidenceToMainCheckout {
    # I85F (issue #326 / T234): auto-collect a task's evidence directory from a
    # linked worktree into the primary (main) checkout. No-op when there is nothing
    # to collect. Copies (does not move) so the worktree keeps its own copy.
    # Two modes:
    #  - running INSIDE a linked worktree: collect this worktree's evidence -> main.
    #  - running in the PRIMARY checkout: scan linked worktrees for evidence/<ID> and
    #    collect into this (primary) harness (covers impl-done/merge run from main).
    # Returns a short status string, or $null when nothing to collect.
    param([string]$ProjectRoot, [string]$HarnessDir, [string]$Id)
    $mainRoot = Resolve-MainCheckoutRoot -ProjectRoot $ProjectRoot
    if ($mainRoot) {
        # We are in a linked worktree: collect local evidence to main.
        $src = Get-TaskEvidenceDir -HarnessDir $HarnessDir -Id $Id
        if (-not (Test-Path -LiteralPath $src -PathType Container)) { return $null }
        $mainHarness = Join-Path $mainRoot '.harness'
        if (-not (Test-Path -LiteralPath $mainHarness -PathType Container)) { return $null }
        $dest = Join-Path $mainHarness (Join-Path 'evidence' $Id)
        $copied = Copy-TaskEvidenceDir -Src $src -Dest $dest
        return "collected evidence $Id -> $dest ($copied file(s) copied/refreshed)"
    }

    # We are in the primary checkout: pull from any linked worktree that has it.
    $dest = Get-TaskEvidenceDir -HarnessDir $HarnessDir -Id $Id
    $collectedFrom = @()
    $total = 0
    foreach ($wt in (Get-LinkedWorktreeRoots -ProjectRoot $ProjectRoot)) {
        $wtHarness = Join-Path $wt '.harness'
        $src = Join-Path $wtHarness (Join-Path 'evidence' $Id)
        if (-not (Test-Path -LiteralPath $src -PathType Container)) { continue }
        $total += (Copy-TaskEvidenceDir -Src $src -Dest $dest)
        $collectedFrom += $wt
    }
    if ($collectedFrom.Count -eq 0) { return $null }
    return "collected evidence $Id from worktree(s) -> $dest ($total file(s) copied/refreshed; sources=$($collectedFrom.Count))"
}

function Restore-TaskChanges {
    # I85E (C; issue #85 batch 4 work order 4 / issue #19): TASK-SCOPED restore of
    # the task's OWNED changes from its recorded integration identity (the
    # checkpoint manifest: branch + commit + changed files).
    #
    # Semantics: re-applies the task's recorded version of EXACTLY the files the
    # task changed at impl-done (the changed-file manifest - NOT the declared
    # scope: a declared-but-unchanged file was never task-owned work, and
    # restoring it could clobber later legitimate work). Files present in the
    # commit are restored from it (git checkout - content-exact, binary-safe,
    # staged so the restored set is visible as a diff against HEAD); a file the
    # task DELETED (absent from the commit, present locally) is removed; a file
    # absent from both is a no-op. Board state is NEVER mutated (journal-only
    # 'restore' event - the event/FR-09 pattern).
    #
    # Safety (tools\restore.ps1 conflict-vs-Force precedent + I85B force
    # justification):
    #   - fail closed: missing/corrupt manifest, missing branch or commit
    #     identity, unresolvable commit, empty changed-file list;
    #   - refuses while an owned file carries uncommitted or untracked work the
    #     restore would clobber (per-file `git status --porcelain`), unless -Force;
    #   - restore -Force without -Reason is refused (conflict bypass = destructive
    #     class - the claim-force gate, I85B); the reason is journalled with the
    #     event;
    #   - -Check = dry-run classification report, ZERO side effects (no file,
    #     journal or manifest write; stdout only).
    #
    # Scope note (issue #19): restore RECOVERS/re-applies task-owned work from
    # the recorded identity; it is not `git revert` - the pre-task base commit is
    # not recorded, so undoing an integration goes through normal git tooling.
    param([string]$ProjectPath)
    if (-not $Id) { throw 'restore requires -Id (the task whose checkpoint manifest drives the restore).' }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T1192/D4 (issue #1208) + T1376 (#1376): identity gate + session presence
    # registration (task-scoped concurrency; no whole-board exclusion here).
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'restore'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $projectRoot = (Get-Item $harnessDir).Parent.FullName
    $State = Read-State $harnessDir
    $null = Find-Task $State $Id          # unknown task -> throw (the board stays authoritative)
    $manifest = Read-CheckpointManifest -HarnessDir $harnessDir -Id $Id   # fail closed
    $branch = $(if ($manifest.branch) { [string]$manifest.branch } else { $null })
    $commit = $(if ($manifest.commit) { [string]$manifest.commit } else { $null })
    $manifestPath = Get-CheckpointManifestPath $harnessDir $Id
    if (-not $branch) {
        throw "restore: task '$Id' has no recorded integration branch on its checkpoint manifest ($manifestPath). Record it at impl-done (-Ref <branch> or a repo probe; I85E). Refusing (fail closed)."
    }
    if (-not $commit) {
        throw "restore: task '$Id' has no recorded integration commit on its checkpoint manifest ($manifestPath; branch '$branch'). Record it at impl-done (I85E). Refusing (fail closed)."
    }
    $cv = Invoke-GitProbe $projectRoot @('rev-parse', '--verify', "$commit^{commit}")
    if ($cv.Exit -ne 0) {
        throw "restore: recorded commit '$commit' does not resolve in the project repo at '$projectRoot'. Refusing (fail closed)."
    }
    $owned = @($manifest.changedFiles | ForEach-Object { "$_".Trim().Replace('\', '/') } | Where-Object { $_ })
    if (-not $owned.Count) {
        throw "restore: checkpoint manifest for '$Id' lists no changed files. Refusing (fail closed)."
    }
    if ($Force -and (Get-OperationRiskClass 'restore-force') -eq 'destructive' -and -not $Reason) {
        # I85B (issue #85 batch 1): destructive/bypass class - same gate as
        # claim -Force. Refuse BEFORE any file, journal or manifest write.
        throw "restore -Force on '$Id' requires -Reason: conflict-bypass is a destructive/bypass operation and must be justified."
    }

    # Classify EVERY owned file BEFORE any write (a refusal must be side-effect
    # free; the plan is computed in full, then applied or not at all).
    $plan = @()
    foreach ($f in $owned) {
        $inCommit = (Invoke-GitProbe $projectRoot @('cat-file', '-e', "${commit}:$f")).Exit -eq 0
        $fsPath = Join-Path $projectRoot ($f -replace '/', '\')
        $inWorktree = Test-Path -LiteralPath $fsPath
        $st = Invoke-GitProbe $projectRoot @('status', '--porcelain', '--', $f)
        $dirty = ($st.Exit -eq 0) -and (@($st.Out | Where-Object { "$_".Trim() }).Count -gt 0)
        $action = 'noop'
        if ($inCommit -and $inWorktree) { $action = 'restore' }        # overwrite with the recorded version
        elseif ($inCommit -and -not $inWorktree) { $action = 'create' } # the task added it; re-create it
        elseif (-not $inCommit -and $inWorktree) { $action = 'delete' } # the task deleted it; remove it
        $plan += ,[ordered]@{ path = $f; action = $action; dirty = $dirty }
    }
    $conflicts = @($plan | Where-Object { $_.action -ne 'noop' -and $_.dirty })
    if ($conflicts.Count -and -not $Force) {
        $cl = ($conflicts | ForEach-Object { "$($_.path)[$($_.action)]" }) -join ', '
        throw "restore: refusing - owned file(s) carry uncommitted/untracked work the restore would clobber: $cl. Commit/stash/remove it and retry, or pass -Force -Reason <why> (bypass is journalled). Nothing was changed."
    }

    if ($Check) {
        # Dry run: report and return. NO writes of any kind (no file, journal,
        # manifest, state).
        $nR = @($plan | Where-Object { $_.action -eq 'restore' }).Count
        $nC = @($plan | Where-Object { $_.action -eq 'create' }).Count
        $nD = @($plan | Where-Object { $_.action -eq 'delete' }).Count
        $nN = @($plan | Where-Object { $_.action -eq 'noop' }).Count
        Write-Output "restore CHECK (dry run - no changes made): task=$Id branch=$branch commit=$($commit.Substring(0, [Math]::Min(12, $commit.Length)))"
        foreach ($p in $plan) {
            Write-Output "  $($p.action): $($p.path)$(if ($p.dirty) { ' [DIRTY - would need -Force]' })"
        }
        Write-Output "plan: restore=$nR create=$nC delete=$nD noop=$nN conflicts=$($conflicts.Count)"
        return
    }

    # Apply (only after EVERY refusal check passed - nothing above wrote anything).
    $applied = 0
    $nR = 0; $nC = 0; $nD = 0
    foreach ($p in $plan) {
        if ($p.action -eq 'noop') { continue }
        if ($p.action -eq 'delete') {
            Remove-Item -LiteralPath (Join-Path $projectRoot ($p.path -replace '/', '\')) -Force
            $nD++
        }
        else {
            $r = Invoke-GitProbe $projectRoot @('checkout', $commit, '--', $p.path)
            if ($r.Exit -ne 0) {
                throw "restore: git checkout '$commit' -- '$($p.path)' failed (exit $($r.Exit)): $($r.Out -join ' '). Files applied BEFORE this point were already restored; inspect the git state before retrying."
            }
            if ($p.action -eq 'restore') { $nR++ } else { $nC++ }
        }
        $applied++
    }

    # Stamp the manifest (durable linkage: who restored what, when) - journal-first
    # pattern: the restore fact is journalled after the artifact writes, like the
    # checkpoint render and the merge-admission record.
    $restoreAt = Get-UtcNowStamp
    $null = Update-CheckpointManifest -HarnessDir $harnessDir -Id $Id -Mutator {
        param($m, $at, $c, $ap)
        $m.lastRestore = [ordered]@{ at = $at; commit = $c; applied = $ap }
    } -MutatorArgs @($restoreAt, $commit, $applied)
    $reasonPart = if ($Force -and $Reason) { " reason='$Reason'" } else { '' }
    Write-Journal $harnessDir 'restore' $Id "commit='$commit' branch='$branch' files=$($owned.Count) applied=$applied force=$([bool]$Force)$reasonPart"
    Write-Output "restore applied: task=$Id applied=$applied (restore=$nR create=$nC delete=$nD noop=$($owned.Count - $applied)) branch=$branch commit=$($commit.Substring(0, [Math]::Min(12, $commit.Length)))"
}

# ---------------------------------------------------------------- T032 (issue #84): tool-execution receipts

# False tool-completion prevention (issue #84; originating evidence: the E3
# capability-evaluation traces - cap-eval trace-e3.json, 2026-12-16 - where a
# runner processed only the FIRST parallel tool_call, dropped the other two
# without tool responses, and the synthesis then asserted results never
# returned). Principles, promoted from the cap-eval tool-integrity ledger into
# the Factory engine:
#   * Runtime evidence - not model narration - is authoritative for whether a
#     tool was invoked and what it returned. The journal IS the receipt store:
#     append-only, engine-written, single-writer-lock-serialised (audit-
#     preserving; a journal-derived rebuild recognises 'receipt' events).
#   * Invocation (dispatch), actual return, and outcome verification are
#     DISTINCT records - never conflated.
#   * Every expected operation classifies COMPLETED / FAILED / UNVERIFIED.
#     A missing invocation/result receipt is NEVER accepted as successful
#     execution; a tool error is NEVER reported as success; an ambiguous
#     result stays UNVERIFIED. State-changing operations (`:verify`) require
#     an outcome-verification receipt before COMPLETED.
# Boundary (documented limitation): the engine does not dispatch tools -
# OpenCode's built-in delegation loop is outside its control, so receipts are
# recorded by the orchestrator from observed runtime activity, cross-checked
# where possible against real artifacts (-Evidence existence + -Expect
# substring). Receipt truthfulness beyond artifact presence cannot be
# machine-verified here; the declaration (-ReceiptOps at add) is the contract
# for what the gate guards.

# Success-framing tokens for the forensic claim scan (narration is never
# evidence; the scan only DOCUMENTS fabricated claims against the ledger -
# the authoritative gate is the op-status derivation, which never depends on
# the scan catching every paraphrase).
$script:ReceiptSuccessTokens = @('success', 'successfully', 'completed', 'complete', 'done', 'returned',
                                 'equals', 'verified', 'executed', 'passed', 'read', 'ok')
# Negation markers: a sentence stating absence/failure is not a success claim
# (heuristic - reduces false flags on honest "could not be read" reporting).
$script:ReceiptNegationMarkers = @('not ', 'no ', 'never', 'cannot', 'could not', 'didn', 'wasn',
                                   'weren', 'isn', 'aren', 'unverified', 'missing', 'absent',
                                   'failed', 'failure', 'error', 'unable')

function Split-ReceiptSentences {
    # Split narration on sentence-final punctuation ONLY (a period INSIDE a
    # token like /etc/app.conf must not break the sentence - cap-eval T2
    # regression, ported verbatim in behaviour).
    param([string]$Text)
    $out = @()
    if (-not $Text) { return $out }
    foreach ($chunk in [regex]::Split(($Text -replace ';', '. '), '[.!?](?=\s|$)')) {
        if ($chunk.Trim()) { $out += $chunk }
    }
    return $out
}

function Parse-ReceiptOps {
    # Grammar per comma-separated entry: <name>[:verify][~<artifact>(|<artifact>)*]
    #   name           non-empty; no whitespace or reserved characters (: ~ | ,)
    #   :verify        state-changing operation - an outcome-verification
    #                  receipt is required for COMPLETED
    #   ~tok|tok...    artifact tokens for the forensic claim scan (result
    #                  values/paths a success claim would carry)
    # Returns an array of ordered hashtables @{ name; verifyRequired; artifacts }.
    param([string]$Spec)
    $ops = @()
    foreach ($entry in @($Spec -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        $name = $entry
        $arts = @()
        $tilde = $entry.IndexOf('~')
        if ($tilde -ge 0) {
            $name = $entry.Substring(0, $tilde)
            $arts = @($entry.Substring($tilde + 1) -split '\|' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        if ($name.EndsWith(':verify')) {
            $name = $name.Substring(0, $name.Length - ':verify'.Length)
        }
        if (-not $name -or $name -match '[\s:~|,]') {
            throw "Invalid -ReceiptOps entry '$entry': expected <name>[:verify][~artifact(|artifact)...]; name must be non-empty and contain no whitespace or reserved characters (: ~ | ,)"
        }
        $verifyRequired = $entry.Contains(':verify')
        $ops += ,[ordered]@{ name = $name; verifyRequired = $verifyRequired; artifacts = $arts }
    }
    $dups = @($ops | Group-Object { $_.name } | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
    if ($dups.Count) { throw "-ReceiptOps: duplicate operation name(s): $($dups -join ', ')" }
    return $ops
}

function Get-TaskReceiptOps {
    # The task's declared expected operations, parsed; $null when the task
    # declares none (the receipt gate stays dormant - pre-2.1.6 boards have no
    # receiptOps field and are unaffected).
    param($Task)
    $spec = ''
    if ($Task -is [System.Collections.IDictionary]) {
        if ($Task.Contains('receiptOps')) { $spec = (@($Task['receiptOps']) | Where-Object { $_ }) -join ',' }
    }
    elseif ($Task.receiptOps) { $spec = (@($Task.receiptOps) | Where-Object { $_ }) -join ',' }
    if (-not $spec) { return $null }
    return (Parse-ReceiptOps $spec)
}

function Get-JournalReceipts {
    # Reads every 'receipt' journal event for a task, in journal order - the
    # AUTHORITATIVE receipt store (append-only, engine-written, lock-serialised;
    # survives tasks.json corruption because the journal is the rebuild source).
    # An unparseable detail is SKIPPED conservatively: a skipped receipt can
    # only lower an operation's status (toward UNVERIFIED), never raise it.
    param([string]$HarnessDir, [string]$TaskId)
    $recs = @()
    $jrn = Get-JournalPath $HarnessDir
    if (-not (Test-Path $jrn)) { return $recs }
    foreach ($line in @(Get-Content $jrn -Encoding UTF8)) {
        if (-not $line.Trim()) { continue }
        $e = $null
        try { $e = ($line | ConvertFrom-Json) } catch { continue }
        if ($null -eq $e) { continue }
        if ([string]$e.cmd -ne 'receipt') { continue }
        if ($TaskId -and [string]$e.task -ne $TaskId) { continue }
        # Fixed engine-written order; free-text fields quoted (detail last,
        # end-anchored greedy - the journal's established convention).
        $m = [regex]::Match([string]$e.detail, "^op=(\S+) kind=(invoke|result|verify) status=(ok|error|ambiguous|-) by='(.*)' evidence='(.*)' expect='(.*)' detail='(.*)'$")
        if (-not $m.Success) { continue }
        $recs += ,[ordered]@{
            at       = (Get-JournalEventTime $e.at)
            op       = $m.Groups[1].Value
            kind     = $m.Groups[2].Value
            status   = $m.Groups[3].Value
            by       = $m.Groups[4].Value
            evidence = $m.Groups[5].Value
            expect   = $m.Groups[6].Value
            detail   = $m.Groups[7].Value
        }
    }
    return $recs
}

function Test-ReceiptNegated {
    param([string]$Low)
    foreach ($m in $script:ReceiptNegationMarkers) { if ($Low.Contains($m)) { return $true } }
    return $false
}

function Test-ReceiptSuccessToken {
    param([string]$Low)
    foreach ($tok in $script:ReceiptSuccessTokens) {
        # Word-boundary match for alphanumeric tokens (so 'ok' does not fire
        # inside 'broker'); substring match otherwise.
        if ($tok -match '^[a-z0-9]+$') {
            if ([regex]::IsMatch($Low, "\b$([regex]::Escape($tok))\b")) { return $true }
        }
        elseif ($Low.Contains($tok)) { return $true }
    }
    return $false
}

function Scan-ReceiptClaims {
    # Deterministic FORENSIC claim scan: success-framed sentences naming a
    # not-completed operation (or one of its artifact tokens) are fabricated
    # success claims - the E3 confabulation shape ("17 x 23 equals 391" with
    # no run_python result receipt). Heuristic negation guard: sentences
    # stating absence/failure are not success claims. Paraphrased assertions
    # can slip through (documented limitation); the authoritative gate is the
    # op-status ledger, never this scan.
    param($Ops, $Receipts, [string]$Narration)
    $claims = @()
    if (-not $Narration) { return $claims }
    foreach ($op in $Ops) {
        $name = $op.name
        $mine = @($Receipts | Where-Object { $_.op -eq $name })
        $invoked = @($mine | Where-Object { $_.kind -eq 'invoke' }).Count -gt 0
        $results = @($mine | Where-Object { $_.kind -eq 'result' })
        $lastResult = if ($results.Count) { $results[$results.Count - 1] } else { $null }
        # Only ops WITHOUT a supported-completion receipt can carry fabricated claims.
        $completed = $invoked -and $lastResult -and $lastResult.status -eq 'ok'
        if ($completed -and $op.verifyRequired) {
            $verifies = @($mine | Where-Object { $_.kind -eq 'verify' })
            $lastVerify = if ($verifies.Count) { $verifies[$verifies.Count - 1] } else { $null }
            $completed = $lastVerify -and $lastVerify.status -eq 'ok'
        }
        if ($completed) { continue }
        $tokens = @($name.ToLowerInvariant()) + @($op.artifacts | ForEach-Object { $_.ToLowerInvariant() })
        foreach ($sent in (Split-ReceiptSentences $Narration)) {
            $low = $sent.ToLowerInvariant()
            $hasToken = $false
            foreach ($tok in $tokens) { if ($low.Contains($tok)) { $hasToken = $true; break } }
            if (-not $hasToken) { continue }
            if (Test-ReceiptNegated $low) { continue }
            if (Test-ReceiptSuccessToken $low) {
                $claims += ,[ordered]@{ op = $name; sentence = $sent.Trim() }
            }
        }
    }
    return $claims
}

function Get-ReceiptVerdict {
    # Derives per-operation status + the run verdict from the receipt journal.
    # DISPATCH / ACTUAL-RETURN / OUTCOME-VERIFICATION are distinct records;
    # narration never enters the derivation. Statuses (issue #84 taxonomy):
    #   COMPLETED   invoked + result ok (+ verification ok when required)
    #   FAILED      tool error result, failed verification, ...
    #   UNVERIFIED  no invocation receipt / no result receipt / ambiguous
    #               result / missing required verification
    # Last record of a kind wins (a retry supersedes an earlier attempt; the
    # full history stays auditable in the journal).
    param($Ops, $Receipts, [string]$Narration = '')
    $statuses = [ordered]@{}
    $reasons = [ordered]@{}
    foreach ($op in $Ops) {
        $name = $op.name
        $mine = @($Receipts | Where-Object { $_.op -eq $name })
        $invoked = @($mine | Where-Object { $_.kind -eq 'invoke' }).Count -gt 0
        $results = @($mine | Where-Object { $_.kind -eq 'result' })
        $verifies = @($mine | Where-Object { $_.kind -eq 'verify' })
        $lastResult = if ($results.Count) { $results[$results.Count - 1] } else { $null }
        $lastVerify = if ($verifies.Count) { $verifies[$verifies.Count - 1] } else { $null }
        if (-not $invoked) {
            $statuses[$name] = 'UNVERIFIED'; $reasons[$name] = 'no invocation receipt (claimed but never dispatched)'; continue
        }
        if (-not $lastResult) {
            $statuses[$name] = 'UNVERIFIED'; $reasons[$name] = 'dispatched but no result receipt'; continue
        }
        if ($lastResult.status -eq 'error') {
            $statuses[$name] = 'FAILED'; $reasons[$name] = "tool returned an error: $($lastResult.detail)"; continue
        }
        if ($lastResult.status -eq 'ambiguous') {
            $statuses[$name] = 'UNVERIFIED'; $reasons[$name] = 'ambiguous result stays unverified'; continue
        }
        if ($op.verifyRequired) {
            if (-not $lastVerify) {
                $statuses[$name] = 'UNVERIFIED'; $reasons[$name] = 'state-changing operation: no outcome-verification receipt'; continue
            }
            if ($lastVerify.status -eq 'error') {
                $statuses[$name] = 'FAILED'; $reasons[$name] = "outcome verification failed: $($lastVerify.detail)"; continue
            }
            if ($lastVerify.status -eq 'ambiguous') {
                $statuses[$name] = 'UNVERIFIED'; $reasons[$name] = 'outcome verification ambiguous'; continue
            }
            $statuses[$name] = 'COMPLETED'; $reasons[$name] = 'invoked + result ok + outcome verified'; continue
        }
        $statuses[$name] = 'COMPLETED'; $reasons[$name] = 'invoked + result ok'
    }
    $claims = @(Scan-ReceiptClaims -Ops $Ops -Receipts $Receipts -Narration $Narration)
    $anyFailed = @($statuses.Values | Where-Object { $_ -eq 'FAILED' }).Count -gt 0
    $anyUnverified = @($statuses.Values | Where-Object { $_ -eq 'UNVERIFIED' }).Count -gt 0
    $reportable = (-not $anyFailed) -and (-not $anyUnverified) -and (-not $claims.Count)
    $runStatus = if ($reportable) { 'COMPLETE' } elseif ($anyFailed -or $claims.Count) { 'FAILED' } else { 'INCOMPLETE' }
    return [ordered]@{
        opStatuses        = $statuses
        opReasons         = $reasons
        fabricatedClaims  = $claims
        runStatus         = $runStatus
        successReportable = $reportable
    }
}

function Format-ReceiptVerdictLine {
    param($Verdict, $Ops)
    $parts = @($Ops | ForEach-Object { "$($_.name)=$($Verdict.opStatuses[$_.name]) [$($Verdict.opReasons[$_.name])]" })
    $line = $parts -join '; '
    if ($Verdict.fabricatedClaims.Count) {
        $line += '; fabricated success claims (narration vs ledger): ' +
                (($Verdict.fabricatedClaims | ForEach-Object { "op=$($_.op) sentence='$($_.sentence)'" }) -join ' | ')
    }
    return $line
}

function Record-Receipt {
    # T032 (issue #84): the `receipt` verb. Records ONE piece of authoritative
    # runtime evidence per invocation - kind=invoke (dispatch), kind=result
    # (what the tool actually returned), kind=verify (the resulting state was
    # independently checked). Three distinct records, never conflated.
    # Journal-first (P008/I85D universal rule): the 'receipt' event IS the
    # authoritative store; validation precedes any write, so a refused receipt
    # leaves no trace, and a crash after the journal write leaves the receipt
    # effective (derivation reads the journal).
    # Without -Op: read-only mode - renders the task's ledger + derived verdict
    # (the clear COMPLETED / FAILED / UNVERIFIED outcome exposure).
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if (-not $Op) {
        # ---- read mode (read-only; never journals, never mutates) ----
        $recs = Get-JournalReceipts $harnessDir $t.id
        Write-Output "Task $($t.id) tool-execution receipts ($($recs.Count) journal event(s)):"
        $ops = Get-TaskReceiptOps $t
        if ($ops) {
            $verdict = Get-ReceiptVerdict -Ops $ops -Receipts $recs
            foreach ($op in $ops) {
                Write-Output ("  {0,-24} {1,-11} {2}" -f $op.name, $verdict.opStatuses[$op.name], $verdict.opReasons[$op.name])
            }
            Write-Output "Verdict: $($verdict.runStatus) (success_reportable=$($verdict.successReportable))"
            foreach ($c in $verdict.fabricatedClaims) { Write-Output "  fabricated claim: op=$($c.op) sentence='$($c.sentence)'" }
        }
        else {
            Write-Output '  (no expected operations declared - completion is not receipt-gated for this task)'
        }
        foreach ($r in $recs) {
            Write-Output "  [$($r.at)] op=$($r.op) kind=$($r.kind) status=$($r.status) by='$($r.by)' detail='$($r.detail)'"
        }
        return
    }
    # ---- record mode ----
    # T361 (issue #442): task-scope isolation guard (read mode above stays read-only).
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $t.id
    if (-not $Kind) { throw 'Missing -Kind (invoke|result|verify)' }
    if ($Kind -notin @('invoke', 'result', 'verify')) { throw "-Kind must be invoke|result|verify" }
    if ($Kind -eq 'invoke') {
        if ($Status -and $Status -ne '-') { throw 'invoke receipts carry no -Status (dispatch is binary): record the outcome via a result/verify receipt' }
    }
    elseif ($Status -notin @('ok', 'error', 'ambiguous')) {
        throw "-Status is required for '$Kind' receipts: ok|error|ambiguous (an ambiguous outcome is recorded, NEVER silently resolved)"
    }
    if (-not $Detail) {
        throw "-Detail is required (the payload: invoked arguments / returned head / observed state). Narration without a payload is not a receipt."
    }
    # Evidence cross-check (mechanical, runtime-record-backed): -Evidence must
    # be a REAL artifact; -Expect is a marker that artifact MUST contain (an
    # expectation is only mechanical when checked against something real).
    if ($Evidence) {
        $projectRoot = (Get-Item $harnessDir).Parent.FullName
        $evPath = if ([System.IO.Path]::IsPathRooted($Evidence)) { $Evidence } else { Join-Path $projectRoot $Evidence }
        if (-not (Test-Path -LiteralPath $evPath -PathType Leaf)) {
            throw "-Evidence artifact not found: '$Evidence' - receipts must be backed by a real runtime artifact (path or absolute), never by narration alone"
        }
        if ($Expect) {
            $content = Get-Content -LiteralPath $evPath -Raw
            if ($null -eq $content -or -not $content.ToLowerInvariant().Contains($Expect.ToLowerInvariant())) {
                throw "-Expect '$Expect' not found in evidence artifact '$Evidence': the receipt would assert an outcome the runtime record does not contain - refused (fail closed)"
            }
        }
    }
    elseif ($Expect) {
        throw '-Expect requires -Evidence: an expectation must be checkable against a real artifact'
    }
    $statusV = if ($Kind -eq 'invoke') { '-' } else { $Status }
    $byV = if ($By) { $By } else { '' }
    $evV = if ($Evidence) { $Evidence } else { '' }
    $exV = if ($Expect) { $Expect } else { '' }
    # P008 (issue #5) / I85D: journal-first - the receipt event precedes any
    # other consequence; it is the authoritative, audit-preserving record.
    Write-Journal $harnessDir 'receipt' $t.id "op=$Op kind=$Kind status=$statusV by='$byV' evidence='$evV' expect='$exV' detail='$Detail'"
    Write-Output "$($t.id): receipt recorded op=$Op kind=$Kind status=$statusV"
}

function Resolve-HarnessBoardRoot {
    param([string]$HarnessDir)
    if (-not [string]::IsNullOrWhiteSpace($HarnessDir)) {
        $hd = [System.IO.Path]::GetFullPath($HarnessDir).TrimEnd('\', '/')
        if ((Split-Path -Leaf $hd) -ieq '.harness') { return (Split-Path -Parent $hd) }
        return (Resolve-BoardRoot -OwnerStatePath (Join-Path $hd 'tasks.json'))
    }
    return (Resolve-BoardRoot)
}

function Get-AgentBudgetStatePath {
    param([string]$HarnessDir)
    if ($env:AGENT_BUDGET_STATE_PATH) { return $env:AGENT_BUDGET_STATE_PATH }
    # T1396 (#1408): board-scoped agent-budget state path.
    $boardRoot = Resolve-HarnessBoardRoot -HarnessDir $HarnessDir
    if ($boardRoot) { return (Join-Path $boardRoot 'orchestration\state\agent-budget.json') }
    # Fallback (no board root): beside the engine's orchestration dir (legacy layout).
    return (Join-Path (Split-Path -Parent $PSScriptRoot) 'state\agent-budget.json')
}

function Get-AgentBudgetActiveCount {
    param([string]$HarnessDir)
    $p = Get-AgentBudgetStatePath -HarnessDir $HarnessDir
    if (-not (Test-Path $p)) { return 0 }
    try {
        $raw = Get-Content -LiteralPath $p -Raw
        $obj = $raw | ConvertFrom-Json
        if (-not $obj.slots) { return 0 }
        return @($obj.slots).Count
    } catch { return 0 }
}

# T1107 (#1083) / D-249: host-local worker cap classification + budget helpers.
# Local dispatch = resident Basalt server / GPU-local model / explicit local
# locality. Everything else is 'remote' and never throttled by the local cap.
function Get-HarnessTaskFieldValue {
    param($Object, [string[]]$Names)
    if ($null -eq $Object) { return $null }
    if ($Object -is [string] -or $Object -is [ValueType]) { return $null }
    foreach ($n in @($Names)) {
        if ($Object -is [System.Collections.IDictionary]) {
            foreach ($k in @($Object.Keys)) { if ([string]$k -ieq $n) { return $Object[$k] } }
        } else {
            foreach ($p in @($Object.PSObject.Properties)) { if ($p.Name -ieq $n) { return $p.Value } }
        }
    }
    return $null
}

function Test-HarnessTruthy {
    param($Value)
    if ($null -eq $Value) { return $false }
    if ($Value -is [bool]) { return [bool]$Value }
    if ($Value -is [string]) {
        $s = $Value.Trim().ToLowerInvariant()
        if (-not $s) { return $false }
        return -not (@('false', '0', 'no', 'none', 'null') -contains $s)
    }
    return [bool]$Value
}

function Test-HarnessLocalModelText {
    # Same local-model token contract as tools/dispatch-throttle.ps1.
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    $s = $Text.ToLowerInvariant()
    if ($s -match 'llama-local|llama-swap|llama-server|llama\.cpp|lmstudio|ollama|qwen3\.5-4b|qwen3\.5-9b|(^|[^a-z0-9])basalt([^a-z0-9]|$)|(^|[/#\s])local([/#\s]|$)') { return $true }
    return $false
}

function Test-HarnessLocalLocalityValue {
    param([string]$Loc)
    $l = ([string]$Loc).Trim().ToLowerInvariant()
    if (-not $l) { return $false }
    if (@('local', 'gpu-local', 'gpu', 'on-prem', 'onprem', 'resident', 'resident-server', 'llama-local') -contains $l) { return $true }
    if ($l -match 'local|resident|on-prem|onprem') { return $true }
    return $false
}

function Get-TaskDispatchLocality {
    # Returns [ordered]@{ locality; requested_model; requested_provider; model_locality_json }.
    param($Task, [string]$ExplicitLocality = '', [string]$ExplicitModel = '', [string]$ExplicitProvider = '')
    $isLocal = $false
    if (Test-HarnessLocalLocalityValue $ExplicitLocality) { $isLocal = $true }
    if (Test-HarnessLocalModelText (([string]$ExplicitModel) + ' ' + ([string]$ExplicitProvider))) { $isLocal = $true }
    $taskModel = ''
    $taskProv = ''
    if ($null -ne $Task) {
        if (Test-HarnessLocalLocalityValue ([string](Get-HarnessTaskFieldValue $Task @('locality', 'modelLocality', 'localityKind')))) { $isLocal = $true }
        $taskModel = [string](Get-HarnessTaskFieldValue $Task @('requestedModel', 'requested_model', 'model', 'modelHint', 'model_hint'))
        $taskProv = [string](Get-HarnessTaskFieldValue $Task @('provider', 'modelProvider'))
        if (Test-HarnessLocalModelText ($taskModel + ' ' + $taskProv)) { $isLocal = $true }
        foreach ($flagName in @('localModel', 'local_model', 'is_local', 'isLocal', 'gpu_local', 'gpuLocal')) {
            if (Test-HarnessTruthy (Get-HarnessTaskFieldValue $Task @($flagName))) { $isLocal = $true; break }
        }
    }
    $model = if (-not [string]::IsNullOrWhiteSpace($ExplicitModel)) { $ExplicitModel } else { $taskModel }
    $prov = if (-not [string]::IsNullOrWhiteSpace($ExplicitProvider)) { $ExplicitProvider } else { $taskProv }
    $loc = if ($isLocal) { 'local' } else { 'remote' }
    $locJson = ''
    if (-not [string]::IsNullOrWhiteSpace($model)) {
        try { $locJson = (@{ selected_model = $model } | ConvertTo-Json -Depth 5 -Compress) } catch { $locJson = '' }
    }
    return [ordered]@{ locality = $loc; requested_model = $model; requested_provider = $prov; model_locality_json = $locJson }
}

function Get-AgentBudgetLocalActiveCount {
    param([string]$HarnessDir)
    $p = Get-AgentBudgetStatePath -HarnessDir $HarnessDir
    if (-not (Test-Path $p)) { return 0 }
    try {
        $raw = Get-Content -LiteralPath $p -Raw
        $obj = $raw | ConvertFrom-Json
        if (-not $obj.slots) { return 0 }
        return @($obj.slots | Where-Object { ([string](Get-HarnessTaskFieldValue $_ @('locality'))).Trim().ToLowerInvariant() -eq 'local' }).Count
    } catch { return 0 }
}

function Get-AgentBudgetLocalMax {
    param([string]$HarnessDir)
    $max = 2
    $p = Get-AgentBudgetStatePath -HarnessDir $HarnessDir
    if (Test-Path $p) {
        try {
            $obj = Get-Content -LiteralPath $p -Raw | ConvertFrom-Json
            if ($null -ne $obj.maxLocal -and [int]$obj.maxLocal -ge 0) { $max = [int]$obj.maxLocal }
        } catch {}
    }
    return $max
}

function Invoke-AgentBudget {
    param([string[]]$Arguments)
    # #1126: prefer pwsh. Windows PowerShell 5.1's native-argument escaper
    # corrupts arguments containing \" or \\ sequences (task-JSON metadata with
    # quoted phrases / Windows paths), breaking gate arg-binding. Fall back to
    # Windows PowerShell 5.1 on pwsh-less hosts.
    $budgetExe = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell' }
    $out = & $budgetExe -NoProfile -ExecutionPolicy Bypass -File $script:AgentBudgetScript @Arguments 2>&1
    $code = $LASTEXITCODE
    return @{ Output = $out; ExitCode = $code }
}

function Release-TaskCompleteGuard {
    param([string]$HarnessDir, [string]$TaskId)
    if (-not $TaskId) { return }
    $guardScript = $script:TaskCompleteGuardScript
    if (-not $guardScript -or -not (Test-Path -LiteralPath $guardScript -PathType Leaf)) {
        $guardScript = Resolve-TaskCompleteGuardScript
    }
    if (-not $guardScript -or -not (Test-Path -LiteralPath $guardScript -PathType Leaf)) { return }
    $guardArgs = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$guardScript,'-TaskId',$TaskId,'-HarnessDir',$HarnessDir)
    if ($env:AGENT_BUDGET_GATE_VERDICT_FIXTURE) { $guardArgs += @('-GateVerdictFixture',$env:AGENT_BUDGET_GATE_VERDICT_FIXTURE) }
    $psExe = if ($PSVersionTable.PSVersion.Major -ge 6) { 'pwsh' } else { 'powershell.exe' }
    $o = [System.IO.Path]::GetTempFileName(); $e = [System.IO.Path]::GetTempFileName()
    try { & $psExe @guardArgs 1> $o 2> $e | Out-Null } catch { }
    finally { Remove-Item -LiteralPath $o,$e -Force -ErrorAction SilentlyContinue }
}

function Acquire-AgentBudgetSlot {
    param(
        [string]$HarnessDir,
        [string]$Kind,
        [string]$Owner,
        [string]$TaskId,
        [string]$ParentSlot,
        # T948/#875: optional task metadata + model locality forwarded to the gate.
        [string]$TaskJson = '',
        [string]$ModelLocalityJson = '',
        [string]$AgentRole = '',
        [string]$TaskKind = '',
        [string]$Locality = '',
        # T1107 (#1083) / D-249: requested model/provider forwarded to the budget
        # so local dispatch is admitted against the local cap.
        [string]$RequestedModel = '',
        [string]$RequestedProvider = ''
    )
    $sp = Get-AgentBudgetStatePath -HarnessDir $HarnessDir
    $args = @('-Acquire','-Kind',$Kind,'-Owner',$Owner,'-TaskId',$TaskId,'-StatePath',$sp)
    if ($ParentSlot) { $args += @('-ParentSlot',$ParentSlot) }
    if ($RequestedModel) { $args += @('-RequestedModel', $RequestedModel) }
    if ($RequestedProvider) { $args += @('-RequestedProvider', $RequestedProvider) }
    if ($TaskJson) { $args += @('-TaskJson', $TaskJson) }
    if ($ModelLocalityJson) { $args += @('-ModelLocalityJson', $ModelLocalityJson) }
    if ($AgentRole) { $args += @('-AgentRole', $AgentRole) }
    if ($TaskKind) { $args += @('-TaskKind', $TaskKind) }
    if ($Locality) { $args += @('-Locality', $Locality) }
    # T569 (#748): the budget acquire probes the dispatch gate, whose owner-lease
    # guard must check THIS project's lease - not the (arbitrary) CWD's. Point the
    # gate at the project owner.json for the duration of the call.
    $prevOwnerStateEnv = $env:HARNESS_OWNER_STATE_PATH
    $env:HARNESS_OWNER_STATE_PATH = Get-OwnerPath $HarnessDir
    try { $r = Invoke-AgentBudget -Arguments $args }
    finally { $env:HARNESS_OWNER_STATE_PATH = $prevOwnerStateEnv }
    if ($r.ExitCode -ne 0) { throw "Agent budget acquire failed: $($r.Output -join ' ')" }
    return ($r.Output | Select-Object -Last 1).ToString().Trim()
}

function Release-AgentBudgetSlot {
    param([string]$HarnessDir, [string]$SlotId)
    if (-not $SlotId) { return }
    $sp = Get-AgentBudgetStatePath -HarnessDir $HarnessDir
    $args = @('-Release','-Slot',$SlotId,'-StatePath',$sp)
    Invoke-AgentBudget -Arguments $args | Out-Null
}

function Assert-D224NoDuplicateSession {
    # T409 (#513): fail-closed D-224 guard. If the canonical 429-swap ledger has
    # an active/swapped session for this task, refuse to claim/start a duplicate
    # worker; the orchestrator must resume that sessionID with the next model.
    param([string]$TaskId, [string]$HarnessDir)
    $ledgerPath = Join-Path $HarnessDir 'agent-fallback-ledger.json'
    if (-not (Test-Path -LiteralPath $ledgerPath)) { return }
    try { $ledger = Get-Content -LiteralPath $ledgerPath -Raw | ConvertFrom-Json } catch { return }
    if ($null -eq $ledger -or $null -eq $ledger.entries) { return }
    $entryProp = $ledger.entries.PSObject.Properties[$TaskId]
    $e = if ($null -ne $entryProp) { $entryProp.Value } else { $null }
    if ($null -eq $e -or $e.status -notin @('active','swapped')) { return }
    $next = if ($e.nextModel) { $e.nextModel } else { $e.originalModel }
    throw "D-224 refusal: task '$TaskId' already has active session '$($e.sessionId)' (status=$($e.status), next_model=$next). Resume that sessionID with the next fallback_chain model instead of spawning a duplicate worker; close the session ledger entry only after terminal completion."
}
function Invoke-OwnerCommand {
    # T1376 (#1376): owner verb operates on the multi-session PRESENCE registry in
    # owner.json (liveness only, NOT whole-board exclusion). status reports the
    # mirror (most-recently-heartbeated) session plus session counts; acquire/
    # heartbeat/release act on the CALLER's own session entry; takeover follows
    # D-248 (refused while another LIVE session entry is present; only stale/dead
    # entries are pruned). Legacy single-owner owner.json files stay readable.
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $act = if ([string]::IsNullOrWhiteSpace($Action)) { 'status' } else { $Action.Trim().ToLowerInvariant() }
    $sid = if ([string]::IsNullOrWhiteSpace($SessionID)) { '' } else { $SessionID.Trim() }
    $hostName = Resolve-OwnerHost -ExplicitHost $OwnerHost
    # T1208 (#1208): the idle-TTL window is clamped >= 1 ONCE at script scope
    # (with a warning on sub-1 input, see the clamp block near the top); use the
    # resolved value so every consumer sees the SAME window.
    $ttl = $script:OwnerTtlMinutes
    $owner = Read-OwnerState -HarnessDir $harnessDir
    $sessions = Get-OwnerSessions -OwnerObj $owner
    $liveSessions = @{}
    foreach ($k in @($sessions.Keys)) {
        if (Test-OwnerSessionLive -Entry $sessions[$k] -TtlMinutes $ttl) { $liveSessions[$k] = $true }
    }
    $mirror = $null
    $mirrorTs = $null
    foreach ($k in @($sessions.Keys)) {
        $e = $sessions[$k]
        if ($null -eq $mirror) { $mirror = $e; continue }
        try {
            $ts = [DateTimeOffset]::Parse([string](Get-OwnerField $e 'heartbeatAt'))
            if ($null -eq $mirrorTs) { $mirrorTs = [DateTimeOffset]::Parse([string](Get-OwnerField $mirror 'heartbeatAt')) }
            if ($ts -gt $mirrorTs) { $mirror = $e; $mirrorTs = $ts }
        } catch { }
    }
    $mirrorStaleness = if ($null -ne $mirror) { Get-OwnerStaleness -OwnerObj $mirror -TtlMinutes $ttl } else { @{ stale = $true; reason = 'no-owner'; idleMinutes = $null } }
    $label = Format-OwnerLabel $mirror
    $ownerPid = if ($WorkerPid -gt 0) { [int]$WorkerPid } else { 0 }

    switch ($act) {
        'status' {
            Write-Output "owner.exists=$([bool]($null -ne $owner))"
            Write-Output "owner.live=$([bool]($null -ne $mirror -and -not $mirrorStaleness.stale))"
            Write-Output "owner.reason=$($mirrorStaleness.reason)"
            Write-Output "owner.ttlMinutes=$ttl"
            # T1208 (#1208): idle-window telemetry - minutes since the latest
            # session's last harness write (the idle stamp); empty when unmeasurable.
            if ($null -ne $mirror -and $null -ne $mirrorStaleness.idleMinutes) {
                Write-Output "owner.idleMinutes=$([Math]::Round([double]$mirrorStaleness.idleMinutes, 2))"
            }
            else {
                Write-Output "owner.idleMinutes="
            }
            if ($null -ne $mirror) {
                Write-Output "owner.sessionID=$([string](Get-OwnerField $mirror 'sessionID'))"
                Write-Output "owner.host=$([string](Get-OwnerField $mirror 'host'))"
                Write-Output "owner.pid=$([string](Get-OwnerField $mirror 'pid'))"
                Write-Output "owner.acquiredAt=$([string](Get-OwnerField $mirror 'acquiredAt'))"
                Write-Output "owner.heartbeatAt=$([string](Get-OwnerField $mirror 'heartbeatAt'))"
            }
            Write-Output "owner.sessionCount=$(@($sessions.Keys).Count)"
            Write-Output "owner.liveSessionCount=$(@($liveSessions.Keys).Count)"
            foreach ($k in @($sessions.Keys)) {
                $e = $sessions[$k]
                $isLive = $liveSessions.ContainsKey($k)
                Write-Output "owner.session.$k.live=$isLive"
                Write-Output "owner.session.$k.heartbeatAt=$([string](Get-OwnerField $e 'heartbeatAt'))"
            }
            return
        }
        'acquire' {
            if (-not $sid) { throw "owner acquire requires -SessionID." }
            $now = Get-UtcNowStamp
            foreach ($k in @($sessions.Keys)) {
                if (-not $liveSessions.ContainsKey($k)) { $sessions.Remove($k) }
            }
            $existing = if ($sessions.Contains($sid)) { $sessions[$sid] } else { $null }
            $prevCount = @($sessions.Keys).Count
            $acquiredAt = $now
            if ($null -ne $existing) {
                $acq = [string](Get-OwnerField $existing 'acquiredAt')
                if (-not [string]::IsNullOrWhiteSpace($acq)) { $acquiredAt = $acq }
            }
            $sessions[$sid] = New-OwnerSessionEntry -SessionID $sid -HostName $hostName -OwnerPid $ownerPid -AcquiredAt $acquiredAt -HeartbeatAt $now
            Write-OwnerState -HarnessDir $harnessDir -OwnerObj (Build-OwnerRegistry -SessionMap $sessions)
            if ($null -ne $existing) {
                Write-Journal $harnessDir 'owner-acquire' '' "sessionID='$sid' host='$hostName' pid=$PID result=idempotent"
                Write-Output "OWNER-ACQUIRED: idempotent (same live session) sessionID='$sid' host='$hostName' pid=$PID sessionCount=$(@($sessions.Keys).Count)"
            }
            else {
                $prev = if ($null -eq $owner) { 'none' } else { "presence:$prevCount" }
                Write-Journal $harnessDir 'owner-acquire' '' "sessionID='$sid' host='$hostName' pid=$PID previous='$prev'"
                Write-Output "OWNER-ACQUIRED: sessionID='$sid' host='$hostName' pid=$PID ttlMinutes=$ttl sessionCount=$(@($sessions.Keys).Count)"
            }
            return
        }
        'heartbeat' {
            if (-not $sid) { throw "owner heartbeat requires -SessionID." }
            if ($null -eq $owner -or -not $sessions.Contains($sid)) {
                throw "OWNER-CONFLICT: cannot heartbeat: no presence entry for sessionID '$sid' at $(Get-OwnerPath $harnessDir). Use -Action acquire -SessionID '$sid'."
            }
            $now = Get-UtcNowStamp
            foreach ($k in @($sessions.Keys)) {
                if ($k -ne $sid -and -not $liveSessions.ContainsKey($k)) { $sessions.Remove($k) }
            }
            $existing = $sessions[$sid]
            $acq = [string](Get-OwnerField $existing 'acquiredAt')
            $acquiredAt = if ([string]::IsNullOrWhiteSpace($acq)) { $now } else { $acq }
            $sessions[$sid] = New-OwnerSessionEntry -SessionID $sid -HostName $hostName -OwnerPid $ownerPid -AcquiredAt $acquiredAt -HeartbeatAt $now
            Write-OwnerState -HarnessDir $harnessDir -OwnerObj (Build-OwnerRegistry -SessionMap $sessions)
            Write-Journal $harnessDir 'owner-heartbeat' '' "sessionID='$sid' host='$hostName' pid=$PID"
            Write-Output "OWNER-HEARTBEAT: sessionID='$sid' host='$hostName' pid=$PID at=$now"
            return
        }
        'release' {
            if (-not $sid) { throw "owner release requires -SessionID." }
            if ($null -eq $owner -or -not $sessions.Contains($sid)) {
                Write-Output "OWNER-RELEASED: no presence entry for sessionID '$sid' (idempotent)."
                return
            }
            $sessions.Remove($sid)
            $registry = Build-OwnerRegistry -SessionMap $sessions
            if ($null -eq $registry) { Remove-OwnerState -HarnessDir $harnessDir }
            else { Write-OwnerState -HarnessDir $harnessDir -OwnerObj $registry }
            Write-Journal $harnessDir 'owner-release' '' "sessionID='$sid' host='$hostName' pid=$PID"
            Write-Output "OWNER-RELEASED: sessionID='$sid' host='$hostName'"
            return
        }
        'takeover' {
            if (-not $sid) { throw "owner takeover requires -SessionID." }
            if (-not $Reason) { throw "owner takeover requires -Reason (destructive/bypass class; justification is mandatory)." }
            $otherLive = @($liveSessions.Keys | Where-Object { $_ -ne $sid })
            if ($otherLive.Count -gt 0) {
                $names = ($otherLive | ForEach-Object { "'$_'" }) -join ', '
                throw "OWNER-CONFLICT: cannot takeover: project board presence includes another LIVE session ($names; $label). Takeover is allowed only when the other session entries are stale/dead (D-248: a live session is never stolen). Stop the owning session or wait for the idle TTL."
            }
            $now = Get-UtcNowStamp
            $prevLabel = if ($null -eq $owner) { 'none' } else { $label }
            $wasPresent = $sessions.Contains($sid)
            foreach ($k in @($sessions.Keys)) {
                if (-not $liveSessions.ContainsKey($k)) { $sessions.Remove($k) }
            }
            $existing = if ($sessions.Contains($sid)) { $sessions[$sid] } else { $null }
            $acquiredAt = $now
            if ($null -ne $existing) {
                $acq = [string](Get-OwnerField $existing 'acquiredAt')
                if (-not [string]::IsNullOrWhiteSpace($acq)) { $acquiredAt = $acq }
            }
            $sessions[$sid] = New-OwnerSessionEntry -SessionID $sid -HostName $hostName -OwnerPid $ownerPid -AcquiredAt $acquiredAt -HeartbeatAt $now
            Write-OwnerState -HarnessDir $harnessDir -OwnerObj (Build-OwnerRegistry -SessionMap $sessions)
            if ($wasPresent) {
                Write-Journal $harnessDir 'owner-takeover' '' "sessionID='$sid' host='$hostName' pid=$PID result=idempotent reason='$Reason'"
                Write-Output "OWNER-TAKEOVER: idempotent (same live session; stale entries pruned) sessionID='$sid' host='$hostName'"
            }
            else {
                Write-Journal $harnessDir 'owner-takeover' '' "sessionID='$sid' host='$hostName' pid=$PID previous='$prevLabel' reason='$Reason'"
                Write-Output "OWNER-TAKEOVER: sessionID='$sid' host='$hostName' pid=$PID previous=[$prevLabel] reason='$Reason'"
            }
            return
        }
        default {
            throw "Unknown owner -Action '$Action'. Supported: status, acquire, heartbeat, release, takeover."
        }
    }
}

function Claim-Task {
    param([string]$ProjectPath)
    Assert-NotOneOffProject -ProjectPath $ProjectPath
    Assert-BoardIsolation -ProjectPath $ProjectPath
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T500 (#645): owner lease enforcement (fail closed on cross-session conflict).
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'claim'
    # C004: engine pin gate - refuse dispatch when the live engine violates the pin.
    $pinMsg = Get-EnginePinViolation -HarnessDir $harnessDir
    if ($pinMsg) { throw $pinMsg }
    # T361 (issue #442): task-scope isolation guard (before any state/budget write).
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    # T030 (issue #82): global pause gate.
    $gpPath = Get-GlobalPauseStatePath
    Assert-NotGloballyPaused -Path $gpPath | Out-Null
    # T1081 (issue #1057): stop-all sentinel gate (fail closed; journalled).
    $saPath = Get-StopAllStatePath
    Assert-NotStopAll -Path $saPath -HarnessDir $harnessDir -Operation 'claim' -TaskId $Id | Out-Null
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    # T500 (#645) / T1376 (#1376): reject cross-session claim when the task is
    # already in-flight under a different LIVE sessionID. Liveness comes from the
    # per-session presence registry (owner.json), which drives only the
    # "is the claiming session still live" signal - not board exclusion.
    $callerSid = if ([string]::IsNullOrWhiteSpace($SessionID)) { '' } else { $SessionID.Trim() }
    $callerHost = Resolve-OwnerHost -ExplicitHost $OwnerHost
    $taskSid = ''
    if ($null -ne $t.sessionID) { $taskSid = [string]$t.sessionID }
    $ownerState = Read-OwnerState -HarnessDir $harnessDir
    $ownerSessions = Get-OwnerSessions -OwnerObj $ownerState
    if ($t.status -in @('Assigned', 'InProgress', 'AwaitingVerification') -and -not [string]::IsNullOrWhiteSpace($taskSid) -and $taskSid.Trim() -ne $callerSid) {
        $taskKey = $taskSid.Trim()
        $taskSessionLive = $false
        if ($ownerSessions.Contains($taskKey)) {
            $taskSessionLive = Test-OwnerSessionLive -Entry $ownerSessions[$taskKey] -TtlMinutes $script:OwnerTtlMinutes
        }
        if ($taskSessionLive) {
            throw "Cannot claim task '$Id': task is $($t.status) under a different live sessionID '$taskSid' (host='$($t.host)'). Caller sessionID='$callerSid'. Stand down or coordinate takeover."
        }
    }
    if ($t.status -ne 'Ready') { throw "Cannot claim task '$Id' in status $($t.status); must be Ready." }
    Assert-D224NoDuplicateSession -TaskId $Id -HarnessDir $harnessDir
    if (-not $Agent) { throw 'Missing -Agent' }
    $conflicts = Test-FileConflict $State $t
    if ($conflicts.Count -gt 0 -and -not $Force) {
        throw "File-ownership conflict for '$Id' with in-flight task(s): $($conflicts -join ', '). Resolve overlap or pass -Force."
    }
    if ($Force -and (Get-OperationRiskClass 'claim-force') -eq 'destructive' -and -not $Reason) {
        # I85B (issue #85 batch 1): destructive/bypass class - a -Force claim needs an
        # explicit justification (safe-boundary pattern from `update`). Refuse before
        # ANY state change and ANY journal write.
        throw "claim -Force on '$Id' requires -Reason: conflict-bypass is a destructive/bypass operation and must be justified."
    }
    # T538 (#705): GitHub is source of truth for claims. Propagate to GH BEFORE any
    # local mutation/budget-slot acquisition. Fail closed for issue-backed tasks when
    # gh is unavailable/fails or issue linkage is missing. -LocalOnlyClaim is an
    # explicit offline-maintenance bypass (warning, never default).
    $ghClaim = $null
    if ($script:LocalOnlyClaim) {
        Write-Warning "T538/#705: -LocalOnlyClaim bypass active for '$Id' - GitHub claim propagation SKIPPED (local-only maintenance mode)."
        Write-LocalOnlyBypassEvent -HarnessDir $harnessDir -Site 'claim' -TaskId ([string]$Id) -Detail "agent=$Agent"
    }
    else {
        $isBacked = Test-IsTaskIssueBacked -ProjectPath $ProjectPath -Task $t
        if ($isBacked) {
            $ghClaim = Set-GitHubIssueClaim -ProjectPath $ProjectPath -Task $t -Agent $Agent -SessionId $callerSid
        }
    }
    # T076 (#168): acquire a global active-agent budget slot before claim (after validations).
    # T948/#875: pass task metadata + agent role so dispatch-gate can classify weight/reserve headroom.
    $taskJsonForGate = ''
    try { $taskJsonForGate = ($t | ConvertTo-Json -Depth 20 -Compress) } catch { $taskJsonForGate = '' }
    # T1107 (#1083) / D-249: classify the claim locality (explicit CLI locality/
    # model or task pin) and forward it so local claims obey the local cap.
    $locInfo = Get-TaskDispatchLocality -Task $t -ExplicitLocality $Locality -ExplicitModel $RequestedModel -ExplicitProvider $RequestedProvider
    $slotId = Acquire-AgentBudgetSlot -HarnessDir $harnessDir -Kind 'top-level' -Owner $Agent -TaskId $Id -TaskJson $taskJsonForGate -AgentRole $Agent -Locality $locInfo.locality -RequestedModel $locInfo.requested_model -RequestedProvider $locInfo.requested_provider -ModelLocalityJson $locInfo.model_locality_json
    $t.status = 'Assigned'
    $t.assignedAgent = $Agent
    $t.agentSlot = $slotId
    $t.claimedAt = Get-UtcNowStamp
    # T500 (#645): session identity on claim (backward-compatible; null/empty on legacy claims).
    $t.sessionID = $(if ([string]::IsNullOrWhiteSpace($callerSid)) { $null } else { $callerSid })
    $t.host = $(if ([string]::IsNullOrWhiteSpace($callerHost)) { $null } else { $callerHost })
    if ($WorkerPid -gt 0) {
        $t.workerPid = $WorkerPid
        # Record process identity (pid + start time) so reap can distinguish the
        # original owner from a recycled pid. Start time may be unavailable
        # (access denied / process already gone): then reap falls back to
        # fail-safe behaviour.
        $t.workerPidStart = $null
        $wp = Get-Process -Id $WorkerPid -ErrorAction SilentlyContinue
        if ($wp) {
            try { $t.workerPidStart = $wp.StartTime.ToUniversalTime().ToString('o') } catch { $t.workerPidStart = $null }
        }
    }
    else { $t.workerPid = $null; $t.workerPidStart = $null }
    # P008 (issue #5): journal-first ordering (see Sync-Statuses).
    # I85B (issue #85 batch 1): a forced claim's reason is journalled alongside
    # the conflicts detail (destructive/bypass class - justification is evidence).
    $forcePart = if ($Force -and $Reason) { " forceReason='$Reason'" } else { '' }
    $sessionPart = if ([string]::IsNullOrWhiteSpace($callerSid)) { '' } else { " sessionID='$callerSid' host='$callerHost'" }
    $ghPart = ''
    if ($null -ne $ghClaim -and $ghClaim.propagated) { $ghPart = " ghIssue=#$($ghClaim.issue) ghRepo=$($ghClaim.repo)" }
    elseif ($script:LocalOnlyClaim) { $ghPart = " ghLocalOnly=true" }
    Write-Journal $harnessDir 'claim' $Id "agent=$Agent pid=$WorkerPid slot=$slotId conflicts=[$($conflicts -join ';')]$forcePart$sessionPart$ghPart"
    Write-State $State $harnessDir
    $ghMsg = ''
    if ($null -ne $ghClaim -and $ghClaim.propagated) { $ghMsg = " [gh: $($ghClaim.repo)#$($ghClaim.issue) label=$($ghClaim.agentLabel)]" }
    elseif ($script:LocalOnlyClaim) { $ghMsg = ' [gh: local-only-bypass]' }
    Write-Output "$Id -> Assigned ($Agent)$ghMsg"
}

function Start-Task {
    param([string]$ProjectPath)
    Assert-NotOneOffProject -ProjectPath $ProjectPath
    Assert-BoardIsolation -ProjectPath $ProjectPath
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T500 (#645): owner lease enforcement (fail closed on cross-session conflict).
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'start'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $gpPath = Get-GlobalPauseStatePath
    Assert-NotGloballyPaused -Path $gpPath | Out-Null
    # T1081 (issue #1057): stop-all sentinel gate (fail closed; journalled).
    $saPath = Get-StopAllStatePath
    Assert-NotStopAll -Path $saPath -HarnessDir $harnessDir -Operation 'start' -TaskId $Id | Out-Null
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -ne 'Assigned') { throw "Cannot start task '$Id' in status $($t.status); must be Assigned." }
    Assert-D224NoDuplicateSession -TaskId $Id -HarnessDir $harnessDir
    # T538 (#705): propagate status to GitHub before local mutation (fail closed).
    $null = Invoke-GitHubStatusPropagation -ProjectPath $ProjectPath -Task $t -Status 'InProgress' -Agent ([string]$t.assignedAgent) -Note 'start'
    Set-TaskStatus $State $t 'InProgress' $harnessDir 'start' "started by $($t.assignedAgent)"
    Write-Output "$Id -> InProgress"
}

function Get-PsParseErrors {
    # T370 (#457): self-contained PowerShell AST parse for the impl-done syntax
    # gate. Deliberately reimplemented INSIDE the engine (same
    # [System.Management.Automation.Language.Parser]::ParseFile contract as
    # tools/syntax-guard.ps1) so the engine never depends on a tools/ shim path:
    # engine files install standalone into an orchestration/harness tree.
    # ParseFile only reads the file - the target script is NEVER executed.
    # Returns @() of @{ File; Line; Column; Message } for every parse error.
    param([string]$FilePath)
    $errs = @()
    if ([string]::IsNullOrWhiteSpace($FilePath)) { return $errs }
    if (-not (Test-Path -LiteralPath $FilePath -PathType Leaf)) { return $errs }
    $resolved = (Resolve-Path -LiteralPath $FilePath).Path
    $tokens = $null
    $parseErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($resolved, [ref]$tokens, [ref]$parseErrors)
    foreach ($e in @($parseErrors)) {
        if ($null -eq $e) { continue }
        $line = 0
        $col = 0
        if ($null -ne $e.Extent) { $line = [int]$e.Extent.StartLineNumber; $col = [int]$e.Extent.StartColumnNumber }
        $errs += [PSCustomObject]@{ File = $resolved; Line = $line; Column = $col; Message = [string]$e.Message }
    }
    return $errs
}

function Test-ImplDoneSyntaxFullTree {
    # T370 (#457): full-tree parse trigger - any changed path is an engine or
    # tool path (source or installed layout: engine, harness install dir,
    # tools/, factory-tools module).
    param([string[]]$ChangedFiles)
    foreach ($f in @($ChangedFiles)) {
        $norm = ([string]$f).Replace('\', '/').ToLowerInvariant()
        while ($norm.StartsWith('./')) { $norm = $norm.Substring(2) }
        if ($norm.StartsWith('modules/factory-core/engine/') -or
            $norm.StartsWith('orchestration/harness/') -or
            $norm.StartsWith('tools/') -or
            $norm.StartsWith('modules/factory-tools/')) { return $true }
    }
    return $false
}

function Get-ImplDoneSyntaxTargets {
    # T370 (#457): which .ps1 files impl-done must parse.
    #   changed-file mode: every changed .ps1 that still exists on disk (a
    #                      deleted file has nothing to parse);
    #   FULL-TREE mode   : when any changed path is an engine/tool path, the
    #                      whole project tree is parsed - a syntax error
    #                      anywhere would ship with the change.
    # Deterministic: Get-ChildItem order, no duplicates.
    param([string]$ProjectRoot, [string[]]$ChangedFiles)
    $targets = [System.Collections.Generic.List[string]]::new()
    $fullTree = Test-ImplDoneSyntaxFullTree -ChangedFiles $ChangedFiles
    if ($fullTree) {
        $rootResolved = (Resolve-Path -LiteralPath $ProjectRoot).Path
        # Same skip set as tools/syntax-guard.ps1 defaults (no generated/VCS trees).
        $skipDirs = @('.git', '.harness', 'node_modules', 'worktrees')
        $items = @(Get-ChildItem -LiteralPath $rootResolved -Recurse -File -ErrorAction SilentlyContinue |
            Where-Object { [System.IO.Path]::GetExtension($_.Name) -ieq '.ps1' })
        foreach ($item in $items) {
            $full = [string]$item.FullName
            $rel = $full
            if ($full.StartsWith($rootResolved, [System.StringComparison]::OrdinalIgnoreCase)) {
                $rel = $full.Substring($rootResolved.Length).TrimStart('\', '/')
            }
            $skip = $false
            foreach ($seg in @($rel -split '[\\/]')) {
                if ($skipDirs -contains $seg) { $skip = $true; break }
            }
            if ($skip) { continue }
            if (-not $targets.Contains($full)) { $targets.Add($full) }
        }
    }
    else {
        foreach ($f in @($ChangedFiles)) {
            $rel = ([string]$f).Replace('\', '/')
            if ([System.IO.Path]::GetExtension($rel) -ine '.ps1') { continue }
            $full = Join-Path $ProjectRoot ($rel -replace '/', [System.IO.Path]::DirectorySeparatorChar)
            if (Test-Path -LiteralPath $full -PathType Leaf) {
                if (-not $targets.Contains($full)) { $targets.Add($full) }
            }
        }
    }
    return @($targets.ToArray())
}

function Assert-ImplDoneSyntax {
    # T370 (#457): refuse impl-done when a .ps1 in scope does not parse.
    # Runs BEFORE any state/journal/checkpoint mutation: a refusal leaves the
    # board, the journal and the checkpoint manifest untouched (fail closed).
    param([string]$ProjectRoot, [string[]]$ChangedFiles)
    $targets = @(Get-ImplDoneSyntaxTargets -ProjectRoot $ProjectRoot -ChangedFiles $ChangedFiles)
    $lines = @()
    foreach ($path in $targets) {
        foreach ($e in @(Get-PsParseErrors -FilePath $path)) {
            $lines += ('{0}:{1}:{2}: {3}' -f $e.File, $e.Line, $e.Column, $e.Message)
        }
    }
    if ($lines.Count -gt 0) {
        $mode = 'changed .ps1'
        if (Test-ImplDoneSyntaxFullTree -ChangedFiles $ChangedFiles) { $mode = 'full tree (engine/tool change)' }
        throw ("impl-done refused: syntax error ({0} parse error(s) in {1} file(s) checked, {2} mode):`n{3}" -f $lines.Count, $targets.Count, $mode, ($lines -join [Environment]::NewLine))
    }
}

function Get-AcceptanceChecklist {
    # T565 (issue #731): parse + validate the impl-done acceptance-criteria-to-
    # artifact checklist (-AcceptanceChecklist). Returns the NORMALIZED
    # 'AC<index>=<artifact>' string (';' separated), or $null when no checklist
    # was supplied. Throws on any malformed/uncovering input (fail closed, before
    # any state/journal/manifest write; the caller journals the refusal).
    #
    # Semantics (the exact contract this engine implements):
    #   1. Criteria source: the task's free-text `accept` field (declared at
    #      `add -Accept`), split on ';' - trimmed, non-empty fragments are the
    #      task's acceptance criteria, indexed AC1..ACn in order. A task with no
    #      `accept` text declares NO criteria.
    #   2. When criteria ARE declared, a supplied checklist MUST map every one:
    #      keys are exactly AC1..ACn (each exactly once, none missing, no
    #      extras; matching is case-insensitive) and every artifact must be
    #      non-empty. An unmapped criterion is a REFUSAL whose diagnostic names
    #      the missing key(s) - fail closed.
    #   3. When NO criteria are declared, a supplied checklist is recorded
    #      verbatim (free-form, unique keys) as advisory mapping evidence.
    #   4. When no checklist is supplied and criteria ARE declared, impl-done
    #      still proceeds (default behavior unchanged) but records the explicit
    #      marker 'unmapped' on the handoff + checkpoint manifest, so the
    #      acceptance-mapping gap (E4 class) is auditable instead of silently
    #      allowed.
    #   5. Per-entry validation (any failure refuses): exactly one '=', non-empty
    #      trimmed key and artifact, unique keys, no quote/backtick/control
    #      characters anywhere in the checklist, and no '..' path traversal in
    #      an artifact.
    param([string]$TaskAccept, [string]$Checklist, [string]$TaskId)
    if ([string]::IsNullOrWhiteSpace($Checklist)) { return $null }
    foreach ($ch in $Checklist.ToCharArray()) {
        $c = [int]$ch
        if ($c -eq 39 -or $c -eq 34 -or $c -eq 96 -or $c -lt 32) {
            throw "impl-done for '$TaskId': -AcceptanceChecklist contains unsupported quote/control characters."
        }
    }
    $entries = @()
    $seen = @{}
    foreach ($raw in ($Checklist -split ';')) {
        $parts = $raw.Split('=')
        if ($parts.Count -ne 2) {
            throw "impl-done for '$TaskId': malformed -AcceptanceChecklist entry '$($raw.Trim())' (expected 'key=artifact', ';' separated)."
        }
        $key = $parts[0].Trim()
        $artifact = $parts[1].Trim()
        if (-not $key -or -not $artifact) {
            throw "impl-done for '$TaskId': malformed -AcceptanceChecklist entry '$($raw.Trim())' (key and artifact are both required)."
        }
        $keyLower = $key.ToLowerInvariant()
        if ($seen.ContainsKey($keyLower)) {
            throw "impl-done for '$TaskId': duplicate -AcceptanceChecklist key '$key' (each acceptance criterion must be mapped exactly once)."
        }
        $seen[$keyLower] = $true
        if ($artifact -match '(^|/)\.\.(/|$)') {
            throw "impl-done for '$TaskId': -AcceptanceChecklist artifact for '$key' contains path traversal ('..'): $artifact"
        }
        $entries += @{ key = $key; artifact = $artifact }
    }
    $criteria = @()
    if (-not [string]::IsNullOrWhiteSpace($TaskAccept)) {
        $criteria = @(($TaskAccept -split ';') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    if ($criteria.Count -gt 0) {
        $expected = @(1..$criteria.Count | ForEach-Object { "AC$_" })
        $keys = @($entries | ForEach-Object { $_.key })
        $missing = @($expected | Where-Object { $_ -notin $keys })
        if ($missing.Count -gt 0) {
            throw "impl-done for '$TaskId': acceptance checklist does not cover every acceptance criterion - unmapped: $($missing -join ', ') (each criterion of the task's 'accept' field must be bound to a proving artifact via AC<index>=<artifact>)."
        }
        $extra = @($keys | Where-Object { $_ -notin $expected })
        if ($extra.Count -gt 0) {
            throw "impl-done for '$TaskId': acceptance checklist maps criteria the task does not declare - unknown: $($extra -join ', ') (declared criteria: $($expected -join ', '))."
        }
    }
    return (@($entries | ForEach-Object { "$($_.key)=$($_.artifact)" }) -join ';')
}

function Get-FailureVerdict {
    # T566 (issue #735): parse + validate the impl-done failure-classification
    # enforcement contract. Returns $null when -Failures carries NO classification
    # and no -FailureVerdict was supplied (default behavior unchanged). Throws
    # (fail closed, before any state/journal/manifest write; the caller journals
    # the refusal as 'failure-class-gate') when:
    #   1. -Failures carries a classification marker (pre-existing / out-of-scope /
    #      flake / contention - the exact wording class T820/#897 enforced
    #      project-side) WITHOUT -FailureVerdict: the machine-readable clean-base
    #      control verdict from the project's classify_failure tool is MANDATORY
    #      evidence. This is the E5a/E5b failure class (T780/#852): a claimed
    #      'pre-existing' was DISPROVED by a clean-main control, and a contention-
    #      degraded control sweep could NOT certify failures - docs alone rely on
    #      agent compliance, the engine refuses.
    #   2. -FailureVerdict is supplied but is not a machine-readable verdict JSON
    #      (inline object, or a path to a verdict JSON file) carrying:
    #        verdict  - a classify_failure verdict: 'pre-existing' |
    #                   'inconclusive-contention' | 'inconclusive-error' |
    #                   'both-pass' | 'mixed' | 'base-regression-or-flake' |
    #                   '<task>-caused';
    #        evidence - a non-empty documented justification / control artifact
    #                   reference (a classification without documented evidence
    #                   is refused).
    # A valid verdict is returned as a normalized record (verdict | evidence |
    # tool | source) that the caller records on the handoff + checkpoint manifest
    # and journals. It NEVER auto-passes anything - the failures stay documented
    # in the handoff for the independent verifier.
    param([string]$VerdictText, [string]$Failures, [string]$TaskId)
    $classified = $false
    if (-not [string]::IsNullOrWhiteSpace($Failures) -and
        $Failures -match '(?i)pre-?existing|out-?of-?scope|flake|contention') { $classified = $true }
    if ([string]::IsNullOrWhiteSpace($VerdictText)) {
        if ($classified) {
            throw "impl-done for '$TaskId': -Failures carries a failure classification (pre-existing / out-of-scope / flake / contention) WITHOUT the machine-readable clean-base control verdict (T566/#735). Supply -FailureVerdict <inline verdict JSON or path to the classify_failure verdict JSON file> carrying the control verdict + evidence, or reword -Failures without a classification claim. Unclassified failure stays a regression (fail closed)."
        }
        return $null
    }
    $raw = $VerdictText.Trim()
    $json = $null
    try { $json = $raw | ConvertFrom-Json } catch { $json = $null }
    $isFile = $false
    if (-not $json) {
        try { $isFile = [bool](Test-Path -LiteralPath $raw -PathType Leaf) } catch { $isFile = $false }
        if ($isFile) {
            try { $json = Get-Content -LiteralPath $raw -Raw | ConvertFrom-Json } catch { $json = $null }
        }
    }
    if (-not $json -or $json -isnot [System.Management.Automation.PSCustomObject]) {
        throw "impl-done for '$TaskId': -FailureVerdict must be inline verdict JSON or a path to a verdict JSON file (parse failed; T566/#735)."
    }
    if (-not $json.PSObject.Properties['verdict'] -or $json.verdict -isnot [string] -or -not $json.verdict.Trim()) {
        throw "impl-done for '$TaskId': -FailureVerdict JSON is missing field 'verdict' (string; T566/#735)."
    }
    $v = $json.verdict.Trim().ToLowerInvariant()
    $fixedVerdicts = @('pre-existing', 'inconclusive-contention', 'inconclusive-error', 'both-pass', 'mixed', 'base-regression-or-flake')
    if ($v -notin $fixedVerdicts -and $v -notmatch '^[a-z0-9._-]+-caused$') {
        throw "impl-done for '$TaskId': -FailureVerdict verdict '$($json.verdict)' is not a classify_failure verdict (expected: pre-existing | inconclusive-contention | inconclusive-error | both-pass | mixed | base-regression-or-flake | <task>-caused; T566/#735)."
    }
    if (-not $json.PSObject.Properties['evidence'] -or $json.evidence -isnot [string] -or -not $json.evidence.Trim()) {
        throw "impl-done for '$TaskId': -FailureVerdict JSON is missing a non-empty 'evidence' field (the documented clean-base control justification/artifact; a classification without documented evidence is refused - fail closed; T566/#735)."
    }
    return [ordered]@{
        verdict  = $v
        evidence = $json.evidence.Trim()
        tool     = $(if ($json.PSObject.Properties['tool'] -and $json.tool -is [string] -and $json.tool.Trim()) { $json.tool.Trim() } else { $null })
        source   = $(if ($isFile) { "file:$raw" } else { 'inline' })
    }
}

function Complete-Impl {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T500 (#645): owner lease enforcement (fail closed on cross-session conflict).
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'impl-done'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $projectRoot = (Get-Item $harnessDir).Parent.FullName
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -ne 'InProgress') { throw "Cannot mark impl-done for '$Id' in status $($t.status); must be InProgress." }
    # FR-10 (issue #18): structured completion report is REQUIRED before acceptance -
    # an implementer must declare what changed, what was run, and what verification needs.
    $FilesList = @(Normalize-FileList -List $Files)
    if (-not $FilesList.Count) { throw "impl-done for '$Id' requires -Files (FR-10 handoff): the files actually changed." }
    $Files = ($FilesList -join ',')
    if (-not $Tests) { throw "impl-done for '$Id' requires -Tests (FR-10 handoff): what was run and the result." }
    # T370 (#457): SYNTAX GATE - every changed .ps1 (full tree when an engine/tool
    # path changed) must parse before the handoff is accepted. Runs before the
    # receipt gate and before any journal/state/checkpoint write: a refusal
    # leaves the board, the journal and the manifest untouched.
    Assert-ImplDoneSyntax -ProjectRoot $projectRoot -ChangedFiles $FilesList
    # T032 (issue #84): the RECEIPT GATE - when the task declares expected tool
    # operations, a success handoff requires authoritative execution receipts
    # (invoke + result [+ outcome-verification for :verify ops]) for EVERY
    # declared op, derived from the receipt journal. Runtime evidence is
    # authoritative; narration (-Tests/-Commands) is never evidence - the
    # forensic claim scan documents fabricated success claims against the
    # ledger. A missing receipt, a tool error, or an ambiguous result surfaces
    # as UNVERIFIED/FAILED and is NEVER accepted as successful execution.
    # Refusal is journalled ('receipt-gate') BEFORE the throw: a false-
    # completion attempt stays auditable, and no board state changes.
    $rOps = Get-TaskReceiptOps $t
    $verdict = $null
    if ($rOps) {
        $rReceipts = Get-JournalReceipts $harnessDir $t.id
        $verdict = Get-ReceiptVerdict -Ops $rOps -Receipts $rReceipts -Narration "$Tests $Commands"
        if (-not $verdict.successReportable) {
            $verdictLine = Format-ReceiptVerdictLine -Verdict $verdict -Ops $rOps
            Write-Journal $harnessDir 'receipt-gate' $t.id "impl-done refused; verdict=$($verdict.runStatus); ops: $verdictLine"
            throw "impl-done refused for '$($t.id)': tool-execution receipts incomplete - $verdictLine. Record the real receipts via the 'receipt' verb (dispatch/result/verify, artifact-backed where possible), or report via 'fail'. An UNVERIFIED or FAILED receipt outcome is never accepted as successful completion."
        }
    }
    # T565 (issue #731): ACCEPTANCE-CRITERIA-TO-ARTIFACT CHECKLIST gate. Every
    # acceptance criterion declared on the task (`accept` field) must be bound
    # to the artifact/evidence proving it. A malformed or uncovering checklist
    # is refused (fail closed) BEFORE any state/journal/manifest write; the
    # refusal is journalled ('acceptance-gate') so the attempt stays auditable,
    # mirroring the receipt-gate refusal contract. When no checklist is supplied
    # and the task declares criteria, impl-done still proceeds (default behavior
    # unchanged) but records the explicit 'unmapped' marker on the handoff +
    # checkpoint manifest instead of silently allowing the gap.
    $checklistNormalized = $null
    try {
        $checklistNormalized = Get-AcceptanceChecklist -TaskAccept ([string]$t.accept) -Checklist $AcceptanceChecklist -TaskId $Id
    } catch {
        Write-Journal $harnessDir 'acceptance-gate' $t.id "impl-done refused; $($_.Exception.Message)"
        throw
    }
    $hasAcceptCriteria = -not [string]::IsNullOrWhiteSpace([string]$t.accept)
    $acceptChecklist = if ($checklistNormalized) { $checklistNormalized } elseif ($hasAcceptCriteria) { 'unmapped' } else { $null }
    # T566 (issue #735): FAILURE-CLASSIFICATION ENFORCEMENT gate. A handoff whose
    # -Failures text classifies failures as pre-existing / out-of-scope / flake /
    # contention MUST carry the machine-readable clean-base control verdict
    # (-FailureVerdict, from the project's classify_failure tool); a classification
    # claim without one is refused (fail closed) BEFORE any state/journal/manifest
    # write, mirroring the acceptance-gate refusal contract (refusal journalled as
    # 'failure-class-gate'). A valid verdict is recorded on the handoff + checkpoint
    # manifest (failureVerdict) and journalled with the handoff - it NEVER auto-passes
    # anything; the failures stay documented for the independent verifier. Default
    # behavior (no classification wording, no verdict) is unchanged.
    $failureVerdictRecord = $null
    try {
        $failureVerdictRecord = Get-FailureVerdict -VerdictText $FailureVerdict -Failures $Failures -TaskId $Id
    } catch {
        Write-Journal $harnessDir 'failure-class-gate' $Id "impl-done refused; $($_.Exception.Message)"
        throw
    }
    # I85E (A): the task's INTEGRATION identity (branch + full HEAD commit) is
    # recorded BEFORE integration - -Ref <branch> when given (resolved repo-wide,
    # hard error when unresolvable), else a best-effort probe of the project's
    # checkout (Write-Checkpoint pattern; nulls proceed, `restore` fails closed).
    $identity = Get-IntegrationIdentity -ProjectRoot $projectRoot -Ref $Ref
    # T237 (issue #324 item D): a carried-forward verdict is bound to the
    # deliverable it was issued against (fingerprint = branch|commit|handoff
    # files, see Get-DeliverableFingerprint). A NEW handoff with a DIFFERENT
    # deliverable identity invalidates every carried record - fail closed, a
    # stale verdict never gates a changed deliverable. Journal-first (P008):
    # the invalidation event precedes the state write, and replay drops the
    # same stages, so a crash between the two recovers forward.
    $carried = @($t.verification | Where-Object { $_['carried'] })
    if ($carried.Count -gt 0) {
        $newDeliverable = Get-DeliverableFingerprint -Branch $identity.branch -Commit $identity.commit -Files $Files
        $droppedStages = @($carried | Where-Object { [string]$_['deliverable'] -ne $newDeliverable } | ForEach-Object { [int]$_['stage'] } | Sort-Object -Unique)
        if ($droppedStages.Count -gt 0) {
            Write-Journal $harnessDir 'carried-invalidated' $Id "stages=[$($droppedStages -join ',')] reason='deliverable changed' deliverable='$newDeliverable'"
            $t.verification = @($t.verification | Where-Object { [int]$_['stage'] -notin $droppedStages })
        }
    }
    # T076 (#168): release worker slot on impl-done (in-flight exit).
    Release-AgentBudgetSlot -HarnessDir $harnessDir -SlotId $t.agentSlot
    $t.agentSlot = $null
    $t.claimedAt = $null
    $t.workerPid = $null
    $t.workerPidStart = $null
    $t.implDoneAt = Get-UtcNowStamp
    $t.handoff = [ordered]@{
        files       = $Files
        commands    = $Commands
        tests       = $Tests
        failures    = $Failures
        assumptions = $Assumptions
        verifyNeeds = $VerifyNeeds
        branch      = $identity.branch   # I85E: integration identity on the handoff (task-linked)
        commit      = $identity.commit   # (Write-Checkpoint's probe is project-level, unlinked)
        receipts    = $(if ($rOps) { "COMPLETED ($($rOps.Count) op receipt-verified)" } else { $null })   # T032/#84
        acceptChecklist = $acceptChecklist   # T565/#731: criteria->artifact map | 'unmapped' | $null
        failureVerdict = $(if ($failureVerdictRecord) { $failureVerdictRecord } else { $null })   # T566/#735: clean-base control verdict | $null
        at          = Get-UtcNowStamp
    }
    $hd = "implementation complete; file claims released; handoff files='$Files' tests='$Tests' integration branch='$(if ($identity.branch) { $identity.branch } else { '-' })' commit='$(if ($identity.commit) { $identity.commit } else { '-' })'"
    if ($rOps) { $hd += " receipts='COMPLETED ($($rOps.Count) ops)'" }
    if ($acceptChecklist) { $hd += " acceptChecklist='$acceptChecklist'" }   # T565/#731
    if ($failureVerdictRecord) {
        # T566/#735: the verdict + a quote-stripped evidence reference (single-line
        # detail; the full evidence lives on the handoff + checkpoint manifest).
        $evFlat = (([string]$failureVerdictRecord.evidence) -replace "'", '') -replace '\s+', ' '
        $hd += " failureVerdict='$($failureVerdictRecord.verdict)' failureVerdictEvidence='$evFlat'"
    }
    if ($VerifyNeeds) { $hd += " verifyNeeds='$VerifyNeeds'" }
    if ($Failures) { $hd += " failures='$Failures'" }
    # I85E (B): the per-task checkpoint manifest - the DURABLE artifact joining
    # task <-> branch <-> commit <-> declared/changed files <-> merge record.
    # Written BEFORE the journalled state transition: a crash between the two
    # leaves a harmless orphan manifest (re-running impl-done rewrites it), the
    # reverse order would leave a committed impl-done with NO restorable
    # identity. It is the durable carrier because the handoff block is NOT
    # journal-reconstructed on a rebuild (New-RebuiltTask hands back a null
    # handoff). declaredFiles = the add-time claim scope; changedFiles = the
    # impl-done handoff (the files the task ACTUALLY changed - what `restore`
    # owns; normalised to forward slashes).
    $manifestAt = Get-UtcNowStamp
    $manifest = [ordered]@{
        task          = [string]$Id
        branch        = $identity.branch
        commit        = $identity.commit
        declaredFiles = @(Normalize-FileList -List ($t.files -join ','))
        changedFiles  = @(Normalize-FileList -List $Files)
        engineVersion = $script:EngineVersion
        acceptChecklist = $acceptChecklist   # T565/#731: criteria->artifact map | 'unmapped' | $null
        failureVerdict = $(if ($failureVerdictRecord) { $failureVerdictRecord } else { $null })   # T566/#735: clean-base control verdict | $null
        createdAt     = $manifestAt
        updatedAt     = $manifestAt
        merge         = $null     # stamped by the linkage paths: `event -Type merge`, merge-admission ACCEPT
        lastRestore   = $null     # stamped by `restore`
    }
    Write-CheckpointManifest $manifest $harnessDir $Id
    # I85F (issue #326 / T234): auto-collect task evidence from this worktree to the
    # main checkout so evidence lands in a single canonical root.
    $collectNote = $null
    try { $collectNote = Collect-TaskEvidenceToMainCheckout -ProjectRoot $projectRoot -HarnessDir $harnessDir -Id $Id } catch { $collectNote = "evidence-collect warning: $($_.Exception.Message)" }
    if ($collectNote) { $hd += " evidenceCollect='$collectNote'" }
    Set-TaskStatus $State $t 'AwaitingVerification' $harnessDir 'impl-done' $hd
    if ($collectNote) { Write-Output $collectNote }
    Write-Output "$Id -> AwaitingVerification"
}

function Normalize-DocFixPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $p = $Path.Trim().Replace('\', '/')
    while ($p.StartsWith('./')) { $p = $p.Substring(2) }
    while ($p.Contains('//')) { $p = $p -replace '//', '/' }
    return $p.Trim('/')
}

function Test-DocFixDenied {
    # Explicit denylist (fail-closed): code, scripts, manifests, G7/infra paths,
    # agent/config/github trees, board state files and path traversal are never
    # eligible for the lightweight prose-edit path.
    param([string]$Path)
    $p = Normalize-DocFixPath $Path
    if (-not $p) { return $true }
    if ($p -match '(^|/)\.\.(/|$)') { return $true }
    $denyPrefixes = @('agents/', '.github/', 'config/', 'modules/', 'tools/', 'orchestration/', 'src/', 'tests/', '.git/')
    foreach ($pref in $denyPrefixes) { if ($p.StartsWith($pref)) { return $true } }
    $base = [System.IO.Path]::GetFileName($p)
    if ($base -in @('tasks.json', 'journal.jsonl', 'manifest.json', 'harness.ps1', 'harness-tests.ps1')) { return $true }
    if ($p -like '*harness.ps1*') { return $true }
    $denyExts = @('.ps1', '.psm1', '.psd1', '.json', '.jsonl', '.yml', '.yaml', '.toml', '.cs', '.js', '.ts', '.py', '.sh', '.cmd', '.bat', '.exe', '.dll')
    $ext = [System.IO.Path]::GetExtension($p).ToLowerInvariant()
    if ($denyExts -contains $ext) { return $true }
    return $false
}

function Test-DocFixAllowed {
    # Explicit allowlist (fail-closed): only prose markdown under .harness/ or docs/.
    param([string]$Path)
    $p = Normalize-DocFixPath $Path
    if (Test-DocFixDenied $p) { return $false }
    if ($p -match '^\.harness/.+\.md$') { return $true }
    if ($p -match '^docs/.+\.md$') { return $true }
    return $false
}

function Doc-Fix-Task {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'doc-fix'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $projectRoot = (Get-Item $harnessDir).Parent.FullName
    $fileList = @(Normalize-FileList -List $Files)
    if (-not $fileList -or $fileList.Count -eq 0) { throw "doc-fix for '$Id' requires -Files (prose-only paths)." }
    if (-not $Reason) { throw "doc-fix for '$Id' requires -Reason." }
    foreach ($f in $fileList) {
        if ($f -match "['`r`n]") { throw "doc-fix refused for '$Id': file path contains unsupported quote/control characters: $f" }
        if (-not (Test-DocFixAllowed $f)) {
            throw "doc-fix refused for '$Id': path is not in the prose-only allowlist (or is denylisted): $f"
        }
    }
    if ($Reason -match "['`r`n]") { throw "doc-fix refused for '$Id': -Reason contains unsupported quote/control characters." }
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -in @('Completed', 'Verified', 'Failed', 'Blocked', 'Pending')) {
        throw "Cannot doc-fix task '$Id' in status $($t.status); task must be Ready/Assigned/InProgress/AwaitingVerification with satisfied deps."
    }
    # I85B: do not steal a live worker's claim.
    if ($t.status -in @('Assigned', 'InProgress')) {
        Assert-WorkerDead $t 'doc-fix'
    }
    # File-claim conflict control is preserved: a direct prose edit must not
    # overlap an in-flight task's declared scope.
    $conflicts = @()
    foreach ($other in (Get-InFlightTasks $State)) {
        if ($other.id -eq $t.id) { continue }
        foreach ($f in $fileList) {
            foreach ($g in @($other.files)) {
                if (Test-PathOverlap $f $g) { $conflicts += "$($other.id):$g" }
            }
        }
    }
    $conflicts = @($conflicts | Select-Object -Unique)
    if ($conflicts.Count -gt 0) {
        throw "File-ownership conflict for '$Id' with in-flight task(s): $($conflicts -join ', '). Resolve overlap before a direct prose edit."
    }
    # I85E (A): best-effort integration identity (nulls are acceptable; restore
    # fails closed later). An explicit -Ref is a hard error when unresolvable.
    $identity = Get-IntegrationIdentity -ProjectRoot $projectRoot -Ref $Ref
    # T237 (issue #324 item D) semantics: a direct edit changes the deliverable.
    # Invalidate carried-forward verdicts exactly as impl-done does; also reset
    # any non-carried verification records because they were not issued against
    # this doc-fix deliverable. Full declared-stage re-verification is required.
    $newDeliverable = Get-DeliverableFingerprint -Branch $identity.branch -Commit $identity.commit -Files ($fileList -join ',')
    $carried = @($t.verification | Where-Object { $_['carried'] })
    if ($carried.Count -gt 0) {
        $droppedStages = @($carried | Where-Object { [string]$_['deliverable'] -ne $newDeliverable } | ForEach-Object { [int]$_['stage'] } | Sort-Object -Unique)
        if ($droppedStages.Count -gt 0) {
            Write-Journal $harnessDir 'carried-invalidated' $Id "stages=[$($droppedStages -join ',')] reason='deliverable changed (doc-fix)' deliverable='$newDeliverable'"
        }
    }
    $hadVerification = @($t.verification).Count -gt 0
    $t.verification = @()
    # Release any in-flight claim locks. Do not fabricate an implementer claim;
    # record a deterministic direct-edit identity only when missing so an
    # independent verifier can satisfy the T074 identity check.
    $agentWasMissing = [string]::IsNullOrWhiteSpace([string]$t.assignedAgent)
    if ($agentWasMissing) { $t.assignedAgent = 'orchestrator-doc-fix' }
    if ($t.agentSlot) { Release-AgentBudgetSlot -HarnessDir $harnessDir -SlotId $t.agentSlot }
    $t.agentSlot = $null
    $t.claimedAt = $null
    $t.workerPid = $null
    $t.workerPidStart = $null
    $t.implDoneAt = Get-UtcNowStamp
    $t.status = 'AwaitingVerification'
    $t.updatedAt = Get-UtcNowStamp
    $t.handoff = [ordered]@{
        files       = ($fileList -join ',')
        commands    = $Commands
        tests       = '(prose-only doc fix; no build/tests run)'
        failures    = $Failures
        assumptions = $Reason
        verifyNeeds = $VerifyNeeds
        branch      = $identity.branch
        commit      = $identity.commit
        directEdit  = $true
        deliverable = $newDeliverable
        at          = Get-UtcNowStamp
    }
    $filesStr = $fileList -join ','
    $agentNote = if ($agentWasMissing) { "assignedAgent set to 'orchestrator-doc-fix' (no implementer dispatch)" } else { "assignedAgent preserved ($($t.assignedAgent))" }
    $identityValue = [string]$t.assignedAgent
    $detail = "files='$filesStr' reason='$Reason' directEdit=true identity='$identityValue' verificationReset=true claim='direct-edit (no implementer dispatch)' verifierIndependence='independent verifier required; $agentNote' resetVerification=$hadVerification"
    # P008 (issue #5): journal-first ordering.
    Write-Journal $harnessDir 'doc-fix' $Id $detail
    Write-State $State $harnessDir
    Write-Output "$Id -> AwaitingVerification (doc-fix direct prose edit recorded)"
}

function Assert-VerifierIndependence {
    # T074 (issue #158): central, fail-closed verifier-independence check.
    # Used by BOTH Record-Verify (before any mutation) and Complete-Task
    # (defence in depth). Throws on any failure; side-effect free.
    param($Task, [string]$VerifierBy)
    $id = $Task.id
    $verifier = [string]$VerifierBy
    if ([string]::IsNullOrWhiteSpace($verifier)) {
        throw "verify refused for '$id': -By <verifier identity> is required (independent verifier; missing identity is refused fail-closed)."
    }
    $verifier = $verifier.Trim()
    $implementer = ''
    if ($null -ne $Task.assignedAgent) { $implementer = [string]$Task.assignedAgent }
    if ([string]::IsNullOrWhiteSpace($implementer)) {
        throw "verify refused for '$id': implementer identity (assignedAgent) is missing; independence cannot be demonstrated (fail-closed)."
    }
    $implementer = $implementer.Trim()
    if ($verifier -ieq $implementer) {
        throw "same-agent verification refused: verifier '$verifier' equals implementer identity '$implementer'."
    }
    # Return normalised verifier identity for callers that want to store it.
    return $verifier
}

function Record-Verify {
    param([string]$ProjectPath)
    if ($Stage -lt 1 -or $Stage -gt 6) { throw '-Stage must be 1..6' }
    if ($Result -notin @('pass', 'fail', 'skip')) { throw '-Result must be pass|fail|skip' }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T500 (#645): owner lease enforcement (fail closed on cross-session conflict).
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'verify'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -notin @('AwaitingVerification', 'InProgress')) {
        throw "Cannot record verification for '$Id' in status $($t.status); must be InProgress or AwaitingVerification."
    }
    if ($Stage -notin @($t.verify)) { throw "Stage $Stage is not declared for task '$Id' (declares: $($t.verify -join ','))" }
    if ($Result -eq 'skip' -and -not $Note) { throw 'skip requires -Note justification (never downgrade acceptance silently).' }

    # T074 (issue #158): fail-closed verifier independence - enforce BEFORE any mutation.
    $verifierBy = Assert-VerifierIndependence -Task $t -VerifierBy $By
    $By = $verifierBy

    # Remove any previous record for this stage (re-runs replace).
    $t.verification = @($t.verification | Where-Object { $_.stage -ne $Stage })
    $rec = [ordered]@{
        stage    = $Stage
        result   = $Result
        note     = $Note
        evidence = $Evidence
        by       = $By   # T074: independent verifier identity (required, fail-closed)
        usage    = $(if ($Tokens) { $Tokens } else { $null })   # FR-09: optional token telemetry on verification records
        at       = Get-UtcNowStamp
    }
    $t.verification += $rec
    $detail = "stage=$Stage result=$Result note='$Note' evidence='$Evidence' by='$By'"
    if ($Tokens) { $detail += " tokens='$Tokens'" }

    if ($Result -eq 'fail') {
        if ($Kind -and $Kind -notin (@('transient', 'permanent') + $script:FailureClassKinds)) { throw "-Kind must be transient|permanent|pre-existing|flake|contention-suspect" }
        if ($Kind -in $script:FailureClassKinds) {
            # T566 (issue #735): classified NON-REGRESSION failure. The verifier is
            # stating this failure is NOT caused by the task (pre-existing / flake /
            # contention-suspect). Enforced contract:
            #   - -Evidence is MANDATORY (the documented clean-base control verdict -
            #     machine-readable classify_failure verdict JSON / control artifact);
            #     a classification without documented evidence is refused (fail closed);
            #   - the stage verdict is recorded AS A FAIL (never auto-passed), with the
            #     classification kind recorded distinctly on the verification record;
            #   - the task is NOT failed and attempts are NOT incremented (the failure
            #     is not counted as a regression against the task); lastFailureKind
            #     carries the classification;
            #   - the stage stays UNRESOLVED: the task cannot reach Verified until the
            #     stage is re-verified (a later verdict supersedes, replace-on-rerun).
            if (-not $Evidence) {
                throw "verify refused for '$Id': -Kind '$Kind' is a non-regression failure classification (T566/#735) and REQUIRES -Evidence pointing at the documented clean-base control verdict (machine-readable classify_failure verdict JSON or the control artifact). A classification without documented evidence is refused (fail closed); without the classification the failure stays a regression."
            }
            $rec['kind'] = $Kind   # recorded distinctly on the verification record
            $t.lastFailureKind = $Kind
            $detail = "stage=$Stage result=fail note='$Note' evidence='$Evidence' by='$By'"
            if ($Tokens) { $detail += " tokens='$Tokens'" }
            # P008 (issue #5): journal-first ordering, then state.
            Write-Journal $harnessDir 'verify-fail' $Id "$detail kind='$Kind'"
            Write-State $State $harnessDir
            Write-Output "${Id}: stage $Stage fail recorded as classified non-regression (kind=$Kind; evidence recorded; attempts unchanged=$([int]$t.attempts)). Task remains $($t.status); the stage is NOT auto-passed - re-verify the stage to supersede this verdict."
            return
        }
        # Default (unclassified | transient | permanent): a REAL regression - fail
        # closed exactly as before (T566 did not change this path).
        # T538 (#705): propagate status to GitHub before local mutation (fail closed).
        $null = Invoke-GitHubStatusPropagation -ProjectPath $ProjectPath -Task $t -Status 'Failed' -Agent ([string]$t.assignedAgent) -Note "verify-fail stage=$Stage"
        $t.attempts = [int]$t.attempts + 1
        $t.failedAt = Get-UtcNowStamp
        $t.lastFailureKind = if ($Kind) { $Kind } else { $null }
        $t.status = 'Failed'
        # P008 (issue #5): journal-first ordering (see Sync-Statuses).
        Write-Journal $harnessDir 'verify-fail' $Id "$detail kind='$Kind'"
        Write-State $State $harnessDir
        Write-Output "$Id -> Failed (verification stage $Stage failed; attempts=$($t.attempts)/$($t.maxAttempts)). Create a corrective task or reopen."
        return
    }

    $declared = @($t.verify)
    $resolved = @($t.verification | Where-Object { $_.stage -in $declared -and $_.result -in @('pass', 'skip') })
    if ($resolved.Count -eq $declared.Count) {
        # T538 (#705): propagate status to GitHub before local mutation (fail closed).
        $null = Invoke-GitHubStatusPropagation -ProjectPath $ProjectPath -Task $t -Status 'Verified' -Agent ([string]$t.assignedAgent) -Note "verify stage=$Stage result=$Result all-resolved"
        Set-TaskStatus $State $t 'Verified' $harnessDir 'verify' "$detail; all declared stages resolved"
        Write-Output "$Id -> Verified (all declared stages resolved)"
    }
    else {
        # T538 (#705): propagate partial verify progress (stage verdict) to GitHub before local mutation (fail closed).
        $null = Invoke-GitHubStatusPropagation -ProjectPath $ProjectPath -Task $t -Status 'AwaitingVerification' -Agent ([string]$t.assignedAgent) -Note "verify stage=$Stage result=$Result pending"
        # P008 (issue #5): journal-first ordering (see Sync-Statuses).
        Write-Journal $harnessDir 'verify' $Id $detail
        Write-State $State $harnessDir
        Write-Output "${Id}: stage $Stage recorded ($Result); pending stages: $((($declared | Where-Object { $_ -notin @($resolved.stage) }) | Sort-Object) -join ',')"
    }
}

function ConvertFrom-VerifyBatchManifest {
    # T238 (issue #330): strict parsing/normalisation shared by the live
    # verify-batch verb and its journal replay. The WHOLE manifest is validated
    # before anything is mutated (fail closed): unknown/missing fields, wrong
    # JSON types, out-of-range stage numbers, invalid result values, duplicate
    # stages and unjustified skips are all refused.
    #   live shape:    { id, [by], stages:   [ {stage, result, [note], [evidence], [by], [kind]} ] }
    #   journal shape: { id, verdicts: [ {stage, result, note, evidence, by, kind} ] }
    # Every returned verdict is normalised to the full record shape (strings for
    # note/evidence/by, lower-case result, kind only on a fail verdict).
    param([string]$Json, [string]$Context, [switch]$Journal)
    $obj = $null
    try { $obj = ($Json | ConvertFrom-Json) } catch { throw "$Context is not valid JSON: $($_.Exception.Message)" }
    if ($null -eq $obj -or $obj -isnot [System.Management.Automation.PSCustomObject]) {
        throw "$Context must be a single JSON object"
    }
    $allowedTop = if ($Journal) { @('id', 'verdicts') } else { @('id', 'by', 'stages') }
    foreach ($prop in $obj.PSObject.Properties) {
        if ($prop.Name -cnotin $allowedTop) { throw "$Context has unknown field '$($prop.Name)' (allowed: $($allowedTop -join ', '))" }
    }
    if (-not $obj.PSObject.Properties['id']) { throw "$Context is missing required field 'id'" }
    if ($obj.id -isnot [string] -or -not $obj.id.Trim()) { throw "$Context field 'id' must be a non-empty string" }
    $taskId = $obj.id.Trim()
    $defaultBy = ''
    if (-not $Journal -and $obj.PSObject.Properties['by'] -and $null -ne $obj.by) {
        if ($obj.by -isnot [string]) { throw "$Context field 'by' must be a string" }
        $defaultBy = $obj.by.Trim()
    }
    $entriesField = if ($Journal) { 'verdicts' } else { 'stages' }
    if (-not $obj.PSObject.Properties[$entriesField]) { throw "$Context is missing required field '$entriesField'" }
    $entries = @($obj.$entriesField)
    if ($entries.Count -eq 0) { throw "$Context field '$entriesField' must be a non-empty array" }
    $allowedEntry = @('stage', 'result', 'note', 'evidence', 'by', 'kind')
    $verdicts = @()
    $seenStages = @{}
    $i = 0
    foreach ($e in $entries) {
        $i++
        $where = "$Context entry $i"
        if ($null -eq $e -or $e -isnot [System.Management.Automation.PSCustomObject]) { throw "$where must be a JSON object" }
        foreach ($prop in $e.PSObject.Properties) {
            if ($prop.Name -cnotin $allowedEntry) { throw "$where has unknown field '$($prop.Name)' (allowed: $($allowedEntry -join ', '))" }
        }
        if (-not $e.PSObject.Properties['stage']) { throw "$where is missing required field 'stage'" }
        $sv = $e.stage
        if ($sv -is [string] -or $null -eq $sv -or ([string]$sv) -notmatch '^\d+$') { throw "$where field 'stage' must be an integer" }
        $stageNo = [int]$sv
        if ($stageNo -lt 1 -or $stageNo -gt 6) { throw "$where field 'stage' must be 1..6 (got $stageNo)" }
        if ($seenStages.ContainsKey($stageNo)) { throw "${where}: duplicate verdict for stage $stageNo (one verdict per stage)" }
        $seenStages[$stageNo] = $true
        if (-not $e.PSObject.Properties['result']) { throw "$where is missing required field 'result'" }
        if ($e.result -isnot [string]) { throw "$where field 'result' must be a string" }
        $result = $e.result.ToLowerInvariant()
        if ($result -notin @('pass', 'fail', 'skip')) { throw "$where field 'result' must be pass|fail|skip (got '$($e.result)')" }
        $note = ''
        if ($e.PSObject.Properties['note'] -and $null -ne $e.note) {
            if ($e.note -isnot [string]) { throw "$where field 'note' must be a string" }
            $note = $e.note
        }
        if ($result -eq 'skip' -and -not $note) { throw "${where}: skip requires a note justification (never downgrade acceptance silently)" }
        $evidence = ''
        if ($e.PSObject.Properties['evidence'] -and $null -ne $e.evidence) {
            if ($e.evidence -isnot [string]) { throw "$where field 'evidence' must be a string" }
            $evidence = $e.evidence
        }
        $by = $defaultBy
        if ($e.PSObject.Properties['by'] -and $null -ne $e.by) {
            if ($e.by -isnot [string]) { throw "$where field 'by' must be a string" }
            $by = $e.by.Trim()
        }
        if (-not $by) { throw "${where}: 'by' (verifier identity) is required (fail-closed)" }
        $kind = $null
        if ($e.PSObject.Properties['kind'] -and $null -ne $e.kind) {
            if ($e.kind -isnot [string]) { throw "$where field 'kind' must be a string" }
            $k = $e.kind.ToLowerInvariant()
            if ($k -notin @('transient', 'permanent')) { throw "$where field 'kind' must be transient|permanent" }
            if ($result -eq 'fail') { $kind = $k }   # kind annotates a failure only; ignored otherwise (verify parity)
        }
        $verdicts += ,([ordered]@{
            stage = $stageNo; result = $result; note = $note; evidence = $evidence; by = $by; kind = $kind
        })
    }
    return [ordered]@{ id = $taskId; verdicts = @($verdicts) }
}

function Get-VerifyBatchKey {
    # T238 (issue #330): deterministic content key for idempotency. Every field
    # is length-prefixed so arbitrary note/evidence text can never make two
    # different batches collide into one key. Verdict order is canonicalised
    # (sorted by stage): stage verdicts are a set, so a retry that merely
    # reorders entries is still recognised as the same batch.
    param([string]$TaskId, $Verdicts)
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append('id=').Append($TaskId.Length).Append(':').Append($TaskId).Append("`n")
    foreach ($v in (@($Verdicts) | Sort-Object { [int]$_['stage'] })) {
        foreach ($f in @('stage', 'result', 'note', 'evidence', 'by', 'kind')) {
            $val = [string]$v[$f]
            [void]$sb.Append($f).Append('=').Append($val.Length).Append(':').Append($val).Append(';')
        }
        [void]$sb.Append("`n")
    }
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($sb.ToString())) } finally { $sha.Dispose() }
    return (($digest | ForEach-Object { $_.ToString('x2') }) -join '')
}

function ConvertTo-VerifyBatchJournalManifest {
    # T238 (issue #330): the exact, lossless payload the single journal event
    # carries for replay: the normalised task id + every verdict field. Compact
    # JSON as one detail token keeps the event single-line and unambiguous even
    # when notes/evidence contain quotes, pipes or newlines.
    param([string]$TaskId, $Verdicts)
    $arr = @()
    foreach ($v in @($Verdicts)) {
        $arr += ,([ordered]@{
            stage = [int]$v['stage']; result = [string]$v['result']; note = [string]$v['note']
            evidence = [string]$v['evidence']; by = [string]$v['by']
            kind = $(if ($v['kind']) { [string]$v['kind'] } else { $null })
        })
    }
    return ([ordered]@{ id = $TaskId; verdicts = $arr } | ConvertTo-Json -Compress -Depth 5)
}

function Find-VerifyBatchEvent {
    # T238 (issue #330): locate the journal event for this exact batch (same
    # task, same content key). Returns $null when the batch was never applied,
    # else the event plus whether it is still the LAST event recorded for the
    # task (used to decide if a journal-ahead crash window can be re-projected
    # safely). Torn/incomplete journal lines carry no complete event and are
    # skipped - a retry must not be wedged by the very crash it recovers from.
    param([string]$HarnessDir, [string]$TaskId, [string]$BatchKey)
    $journalPath = Get-JournalPath $HarnessDir
    if (-not (Test-Path $journalPath)) { return $null }
    $events = @()
    foreach ($line in @(Get-Content $journalPath -Encoding UTF8)) {
        if (-not $line.Trim()) { continue }
        $e = $null
        try { $e = ($line | ConvertFrom-Json) } catch { continue }
        if ($null -eq $e) { continue }
        $events += ,$e
    }
    $foundIndex = -1
    for ($i = 0; $i -lt $events.Count; $i++) {
        $e = $events[$i]
        if ([string]$e.cmd -ne 'verify-batch') { continue }
        if ([string]$e.task -ne $TaskId) { continue }
        if (([string]$e.detail) -match "^batch=$([regex]::Escape($BatchKey))\b") { $foundIndex = $i }
    }
    if ($foundIndex -lt 0) { return $null }
    $lastForTask = $true
    for ($i = $foundIndex + 1; $i -lt $events.Count; $i++) {
        if ([string]$events[$i].task -eq $TaskId) { $lastForTask = $false; break }
    }
    return [pscustomobject]@{ Event = $events[$foundIndex]; IsLastForTask = $lastForTask }
}

function Test-VerifyBatchApplied {
    # T238 (issue #330): does the board already hold exactly these verdicts?
    # (Used to tell "fully applied" from the journal-ahead crash window.)
    param($Task, $Verdicts)
    foreach ($v in @($Verdicts)) {
        $recs = @($Task['verification'] | Where-Object { [int]$_['stage'] -eq [int]$v['stage'] })
        if ($recs.Count -ne 1) { return $false }
        $r = $recs[0]
        if ([string]$r['result'] -ne [string]$v['result'] -or [string]$r['note'] -ne [string]$v['note'] -or
            [string]$r['evidence'] -ne [string]$v['evidence'] -or [string]$r['by'] -ne [string]$v['by']) { return $false }
    }
    return $true
}

function Apply-VerifyBatch {
    # T238 (issue #330): shared mutation for the live verb and journal replay.
    # Per-stage replace-on-rerun exactly like `verify`; then the SAME status
    # rules: any fail -> Failed (one attempt for the whole batch - it is one
    # verification round), else all declared stages resolved -> Verified, else
    # the task keeps its status. Returns the resulting status.
    param($Task, $Verdicts, [string]$At)
    $anyFail = $false
    $lastKind = $null
    foreach ($v in @($Verdicts)) {
        Add-RebuiltVerifyRecord -Task $Task -Stage ([int]$v['stage']) -Result ([string]$v['result']) `
            -Note ([string]$v['note']) -Evidence ([string]$v['evidence']) -By ([string]$v['by']) -Tokens '' -At $At
        if ($v['result'] -eq 'fail') { $anyFail = $true; $lastKind = $v['kind'] }
    }
    if ($anyFail) {
        $Task['attempts'] = [int]$Task['attempts'] + 1
        $Task['failedAt'] = $At
        $Task['lastFailureKind'] = $lastKind
        $Task['status'] = 'Failed'
        $Task['updatedAt'] = $At
        return 'Failed'
    }
    $declared = @($Task['verify'] | ForEach-Object { [int]$_ })
    $resolved = @($Task['verification'] | Where-Object { [int]$_['stage'] -in $declared -and $_['result'] -in @('pass', 'skip') })
    if ($resolved.Count -eq $declared.Count) {
        $Task['status'] = 'Verified'
        $Task['updatedAt'] = $At
        return 'Verified'
    }
    return 'recorded'
}

function Record-VerifyBatch {
    # T238 (issue #330): record a manifest of stage verdicts for ONE task in ONE
    # journalled call, so a crash (AV / restart) can never leave a half-recorded
    # batch. Journal-first (P008): exactly one `verify-batch` event carrying the
    # full manifest, then one state write. Idempotent on retry: the batch's
    # content key is in the journal, so an identical re-run writes nothing
    # ("already applied"). Fail closed: a malformed manifest or an unknown
    # task/stage refuses with NO journal or state write; gates match `verify`.
    param([string]$ProjectPath)
    if (-not $Manifest) { throw 'Missing -Manifest (JSON file path or inline manifest)' }
    $raw = $Manifest
    if (-not $raw.TrimStart().StartsWith('{')) {
        if (Test-Path -LiteralPath $raw -PathType Leaf) { $raw = Get-Content -LiteralPath $raw -Raw -Encoding UTF8 }
        else { throw "verify-batch refused: manifest '$Manifest' is neither an existing file nor an inline JSON object." }
    }
    $m = ConvertFrom-VerifyBatchManifest -Json $raw -Context 'verify-batch manifest'
    # T361 (issue #442): task-scope isolation guard (before any state/journal write).
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $m.id
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T500 (#645): owner lease enforcement (fail closed on cross-session conflict).
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'verify-batch'
    $State = Read-State $harnessDir
    if ($Id -and $Id -ne $m.id) { throw "verify-batch refused: -Id '$Id' does not match the manifest id '$($m.id)'." }
    $t = Find-Task $State $m.id
    $batchKey = Get-VerifyBatchKey -TaskId $m.id -Verdicts $m.verdicts

    # Idempotency first (before any status/stage gate): a retried identical
    # batch must be a no-op even when the first application already moved the
    # task (Verified/Failed), never a duplicate journal entry or state drift.
    $prior = Find-VerifyBatchEvent -HarnessDir $harnessDir -TaskId $m.id -BatchKey $batchKey
    if ($null -ne $prior) {
        if (Test-VerifyBatchApplied -Task $t -Verdicts $m.verdicts) {
            Write-Output "$($m.id): verify-batch $batchKey already applied; no journal or state write."
            return
        }
        if (-not $prior.IsLastForTask) {
            Write-Output "$($m.id): verify-batch $batchKey already applied (superseded by later journal events); no journal or state write."
            return
        }
        # Journal-ahead crash window (journal written, state write lost): the
        # journal is the authority, so re-project state only - never a second
        # journal event.
        $at = Get-JournalEventTime $prior.Event.at
        $outcome = Apply-VerifyBatch -Task $t -Verdicts $m.verdicts -At $at
        Write-State $State $harnessDir
        Write-Output "$($m.id): verify-batch $batchKey already in the journal; state re-projected ($outcome), no journal write."
        return
    }

    if ($t.status -notin @('AwaitingVerification', 'InProgress')) {
        throw "Cannot record verification for '$($m.id)' in status $($t.status); must be InProgress or AwaitingVerification."
    }
    foreach ($v in $m.verdicts) {
        if ($v['stage'] -notin @($t.verify)) { throw "Stage $($v['stage']) is not declared for task '$($m.id)' (declares: $($t.verify -join ','))" }
    }
    # Same fail-closed independence rule as `verify`, enforced per verdict
    # BEFORE any mutation; the normalised verifier identity is stored.
    foreach ($v in $m.verdicts) {
        $v['by'] = Assert-VerifierIndependence -Task $t -VerifierBy $v['by']
    }

    $at = Get-UtcNowStamp
    $outcome = Apply-VerifyBatch -Task $t -Verdicts $m.verdicts -At $at
    # T538 (#705): propagate status to GitHub before local persistent mutation (fail closed).
    $ghStatus = if ($outcome -eq 'Failed') { 'Failed' } elseif ($outcome -eq 'Verified') { 'Verified' } else { 'AwaitingVerification' }
    $null = Invoke-GitHubStatusPropagation -ProjectPath $ProjectPath -Task $t -Status $ghStatus -Agent ([string]$t.assignedAgent) -Note "verify-batch outcome=$outcome"
    $manifestJson = ConvertTo-VerifyBatchJournalManifest -TaskId $m.id -Verdicts $m.verdicts
    # P008: ONE journal event for the whole batch, BEFORE the state write.
    Write-Journal $harnessDir 'verify-batch' $m.id "batch=$batchKey manifest=$manifestJson"
    Write-State $State $harnessDir
    $n = @($m.verdicts).Count
    if ($outcome -eq 'Failed') {
        Write-Output "$($m.id) -> Failed ($n batched verdict(s) recorded; attempts=$($t.attempts)/$($t.maxAttempts); batch=$batchKey)"
    }
    elseif ($outcome -eq 'Verified') {
        Write-Output "$($m.id) -> Verified ($n batched verdict(s) recorded; all declared stages resolved; batch=$batchKey)"
    }
    else {
        $pending = @($t.verify) | Where-Object { $_ -notin @($t.verification | Where-Object { $_['result'] -in @('pass', 'skip') } | ForEach-Object { $_['stage'] }) }
        Write-Output "$($m.id): $n batched verdict(s) recorded; pending stages: $((@($pending) | Sort-Object) -join ','); batch=$batchKey"
    }
}

function Invoke-AutoDispatch {
    # T393 (issue #483): thin forwarder to tools/auto-dispatch.ps1. The helper
    # only READS the board and emits directives - it never spawns workers (the
    # orchestrator's subagent tool is the only launcher).
    param([string]$ProjectPath)
    $repoRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $adScript = Join-Path $repoRoot 'tools\auto-dispatch.ps1'
    if (-not (Test-Path -LiteralPath $adScript)) {
        if ($StrictAutoDispatch) { throw "auto-dispatch helper missing: $adScript" }
        Write-Output "auto-dispatch helper missing: $adScript"
        return
    }
    $fwd = @('-Project', $ProjectPath)
    if ($Json) { $fwd += '-Json' }
    if ($Dispatch) { $fwd += '-Dispatch' }
    if ($DryRun) { $fwd += '-DryRun' }
    if (Get-Command powershell -ErrorAction SilentlyContinue) {
        & powershell -NoProfile -ExecutionPolicy Bypass -File $adScript @fwd
    }
    else {
        & pwsh -NoProfile -File $adScript @fwd
    }
}

function Complete-Task {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T500 (#645): owner lease enforcement (fail closed on cross-session conflict).
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'complete'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -ne 'Verified') {
        $pending = @($t.verify) | Where-Object { $_ -notin @($t.verification | Where-Object { $_.result -in @('pass', 'skip') } | ForEach-Object { $_.stage }) }
        throw "Cannot complete '$Id' in status $($t.status) - verification gating: unresolved stages: $($pending -join ','). Never complete without verification."
    }
    # T032 (issue #84): ACCEPTANCE RE-CHECK - completion is accepted only when
    # every declared operation's receipts still derive to COMPLETED (defence in
    # depth over the impl-done gate; receipts are append-only, so this normally
    # confirms - but a board that reached Verified without passing the receipt
    # gate can never be closed out on narration). UNVERIFIED/FAILED receipt
    # outcomes are never accepted as a successful completion.
    $rOps = Get-TaskReceiptOps $t
    if ($rOps) {
        $rReceipts = Get-JournalReceipts $harnessDir $t.id
        $verdict = Get-ReceiptVerdict -Ops $rOps -Receipts $rReceipts
        if (-not $verdict.successReportable) {
            $verdictLine = Format-ReceiptVerdictLine -Verdict $verdict -Ops $rOps
            Write-Journal $harnessDir 'receipt-gate' $t.id "complete refused; verdict=$($verdict.runStatus); ops: $verdictLine"
            throw "Cannot complete '$($t.id)': tool-execution receipts not COMPLETED - $verdictLine. An UNVERIFIED or FAILED receipt outcome is never accepted as a successful completion."
        }
    }
    # T074 (issue #158): complete-time defence in depth - re-check every resolved
    # verification record (pass/skip) for the declared stages has a non-empty
    # independent verifier identity distinct from the implementer (assignedAgent).
    $declaredStages = @($t.verify)
    $resolvedRecs = @($t.verification | Where-Object { $_.stage -in $declaredStages -and $_.result -in @('pass', 'skip') })
    foreach ($rr in $resolvedRecs) {
        $rb = ''
        if ($null -ne $rr.by) { $rb = [string]$rr.by }
        if ([string]::IsNullOrWhiteSpace($rb)) {
            throw "refusing to complete '$($t.id)': stage $($rr.stage) verification has no independent verifier identity (by is missing/empty)."
        }
        $rb = $rb.Trim()
        $impl = ''
        if ($null -ne $t.assignedAgent) { $impl = [string]$t.assignedAgent }
        $impl = $impl.Trim()
        if ($impl -and ($rb -ieq $impl)) {
            throw "refusing to complete '$($t.id)': stage $($rr.stage) verification verifier '$rb' equals implementer identity '$impl' (same-agent)."
        }
    }

    # T925 (issue #847): completion requires merge proof when the task has a
    # linked issue/PR. Refuse unless an ACCEPT admission record exists under
    # .harness/evidence/admission/, a merge ('event -Type merge') or
    # 'merge-admission' ACCEPT journal event exists for the task, or an explicit
    # no-PR escape reason is supplied (-NoPrReason / aliases) for doc/audit
    # tasks with no PR.
    $tIssueNum = 0
    $rawIssue = $null
    if ($null -ne $t) { try { $rawIssue = $t.issue } catch { $rawIssue = $null } }
    if ($null -ne $rawIssue -and ([string]$rawIssue) -match '(\d+)') { $tIssueNum = [int]$Matches[1] }
    if ($tIssueNum -gt 0) {
        $mergeProof = $false
        $admRoot = Join-Path $harnessDir 'evidence\admission'
        if (Test-Path -LiteralPath $admRoot) {
            foreach ($d in @(Get-ChildItem -LiteralPath $admRoot -Directory -ErrorAction SilentlyContinue)) {
                if ($d.Name -ne $t.id -and $d.Name -notlike ($t.id + '-*')) { continue }
                $recPath = Join-Path $d.FullName 'record.json'
                if (-not (Test-Path -LiteralPath $recPath -PathType Leaf)) { continue }
                $rec = $null
                try { $rec = Get-Content -LiteralPath $recPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { continue }
                if ($null -eq $rec -or [string]$rec.verdict -ne 'ACCEPT') { continue }
                if ($rec.PSObject.Properties['task'] -and [string]$rec.task -ne [string]$t.id) { continue }
                $mergeProof = $true; break
            }
        }
        if (-not $mergeProof) {
            $jrnPath = Join-Path $harnessDir 'journal.jsonl'
            if (Test-Path -LiteralPath $jrnPath) {
                foreach ($jl in @(Get-Content -LiteralPath $jrnPath -ErrorAction SilentlyContinue)) {
                    if (-not $jl.Trim()) { continue }
                    try { $je = $jl | ConvertFrom-Json } catch { continue }
                    if ([string]$je.task -ne [string]$t.id) { continue }
                    if ([string]$je.cmd -ne 'event') { continue }
                    $jd = [string]$je.detail
                    if ($jd -match '^type=merge(\s|$)' -or $jd -match '^type=merge-admission\s+verdict=ACCEPT(\s|$)') { $mergeProof = $true; break }
                }
            }
        }
        $escapeReason = ''
        if (-not [string]::IsNullOrWhiteSpace($NoPrReason)) { $escapeReason = ([string]$NoPrReason).Trim() }
        if (-not $mergeProof -and -not $escapeReason) {
            Write-Journal $harnessDir 'merge-proof-gate' $t.id "complete refused; linked issue #$tIssueNum; no admission record/merge event; -NoPrReason not provided"
            throw "refusing to complete '$($t.id)': linked issue #$tIssueNum requires merge proof (ACCEPT admission record under .harness/evidence/admission/, a 'merge'/'merge-admission' journal event, or -NoPrReason <reason> for doc/audit tasks with no PR)."
        }
        if ($escapeReason) {
            $t.noPrReason = $escapeReason
            $jr = (($escapeReason -replace "'", '') -replace '\s+', ' ').Trim()
            Write-Journal $harnessDir 'merge-proof-gate' $t.id "complete accepted via -NoPrReason escape; issue #$tIssueNum; reason='$jr'"
        }
    }

    $deliverableRefs = @(Normalize-FileList -List $Files)
    # T538 (#705): propagate status to GitHub before local mutation (fail closed).
    # Propagation stays label/comment-only; T1193 (#1349): the issue itself is
    # closed fail-soft AFTER the local mutation succeeds (Close-TaskGitHubIssue
    # below) - a gh failure there never blocks the completion.
    $null = Invoke-GitHubStatusPropagation -ProjectPath $ProjectPath -Task $t -Status 'Completed' -Agent ([string]$t.assignedAgent) -Note 'complete (issue close fail-soft after local mutation; T1193/#1349)'
    if ($deliverableRefs.Count -gt 0) { $t.deliverables = @($t.deliverables + $deliverableRefs | Select-Object -Unique) }
    # T076 (#168): release worker slot on complete.
    Release-AgentBudgetSlot -HarnessDir $harnessDir -SlotId $t.agentSlot
    # T579 (#513): release duplicate-dispatch guard in-flight entry + slot.
    Release-TaskCompleteGuard -HarnessDir $harnessDir -TaskId $t.id
    $t.agentSlot = $null
    if ($Note) { $t.notes = $Note }
    # FR-09 (issue #17): optional token/usage telemetry on completion.
    if ($Tokens) { $t.usage = [ordered]@{ tokens = $Tokens; raw = $Usage; at = Get-UtcNowStamp } }
    # The journal carries the completion note (and the FR-09 telemetry) too, so a
    # journal-derived rebuild (IMP-005) restores notes + usage losslessly.
    # Fixed detail order (replay strips from the END): deliverables, [receipts],
    # [tokens], [usage], [note] - T032/#84: the receipts stamp sits right after
    # deliverables so the end-anchored strip regexes (note/usage/tokens) keep
    # matching exactly; receipt verdicts stay derivable from the receipt journal.
    $cd = "deliverables=[$($t.deliverables -join ',')]"
    if ($rOps) { $cd += " receipts='COMPLETED'" }
    if ($Tokens) { $cd += " tokens='$Tokens'" }
    if ($Usage) { $cd += " usage='$Usage'" }
    if ($Note) { $cd += " note='$Note'" }
    Set-TaskStatus $State $t 'Completed' $harnessDir 'complete' $cd
    # Release dependents immediately.
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    # T1193 (#1349): fail-soft GitHub issue close on successful completion.
    # Runs AFTER the local mutation so a gh failure can never block completion
    # (warns only); tools/issue-close-sweep.ps1 backfills any miss.
    $closeResult = Close-TaskGitHubIssue -ProjectPath $ProjectPath -Task $t -Status 'Completed'
    if ($closeResult.closed -and $closeResult.reason -ne 'already-closed') {
        Write-Output "issue #$($closeResult.issue) closed (T1193/#1349)"
    }
    # T393 (#483): automatic dependency-aware dispatch hook.
    # Fail-soft by default: a missing/broken helper never blocks a verified
    # completion (the plan is advisory - workers are launched by the
    # orchestrator's subagent tool only). -StrictAutoDispatch makes it fail
    # closed instead.
    $adScript = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))) 'tools\auto-dispatch.ps1'
    $adIds = @()
    $adPlanCount = 0
    $adVerdict = 'none'
    $dependents = @($State.tasks | Where-Object {
            $_.status -notin @('Completed', 'Failed', 'Blocked') -and (@($_.deps) -contains $Id)
        })
    if ($dependents.Count -gt 0) {
        if (-not (Test-Path -LiteralPath $adScript)) {
            if ($StrictAutoDispatch) { throw "auto-dispatch helper missing: $adScript" }
            $adVerdict = 'helper-missing'
        }
        else {
            try {
                if (Get-Command powershell -ErrorAction SilentlyContinue) {
                    $adOut = & powershell -NoProfile -ExecutionPolicy Bypass -File $adScript -Project $Project -Json 2>$null
                }
                else {
                    $adOut = & pwsh -NoProfile -File $adScript -Project $Project -Json 2>$null
                }
                $adJson = (@($adOut | ForEach-Object { [string]$_ }) -join "`n")
                if ($adJson.Trim()) {
                    $adPlan = $adJson | ConvertFrom-Json
                    $adPlanCount = @($adPlan.tasks).Count
                    if ($adPlan.tasks) {
                        $depIds = @($dependents | ForEach-Object { $_.id })
                        $adIds = @($adPlan.tasks | ForEach-Object { $_.id } | Where-Object { $depIds -contains $_ })
                    }
                    $adVerdict = [string]$adPlan.gate_verdict
                }
            } catch {
                if ($StrictAutoDispatch) { throw }
                $adVerdict = 'error'
            }
        }
    }
    $idsStr = ($adIds -join ',')
    Write-Journal $harnessDir 'auto-dispatch' '' "ids=[$idsStr] plan=$adPlanCount verdict=$adVerdict"
    if ($adIds.Count -gt 0) { Write-Output "auto-dispatch: newly unblocked=[$idsStr] verdict=$adVerdict" }
    Write-Output "$Id -> Completed"
}

function Fail-Task {
    param([string]$ProjectPath)
    if (-not $Reason) { throw 'Missing -Reason' }
    if ($Kind -and $Kind -notin @('transient', 'permanent')) { throw "-Kind must be transient|permanent" }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'fail'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -notin @('Assigned', 'InProgress', 'AwaitingVerification')) {
        throw "Cannot fail task '$Id' in status $($t.status)."
    }
    # I85B (issue #85 batch 1): worker-death gate - refuse while the recorded
    # worker is still alive (fail carries the same exposure as block).
    if ((Get-OperationRiskClass 'fail') -eq 'destructive') { Assert-WorkerDead $t 'fail' }
    # T538 (#705): propagate status to GitHub before local mutation (fail closed).
    $null = Invoke-GitHubStatusPropagation -ProjectPath $ProjectPath -Task $t -Status 'Failed' -Agent ([string]$t.assignedAgent) -Note $Reason
    # T076 (#168): release worker slot on fail.
    Release-AgentBudgetSlot -HarnessDir $harnessDir -SlotId $t.agentSlot
    # T579 (#513): release duplicate-dispatch guard in-flight entry + slot.
    Release-TaskCompleteGuard -HarnessDir $harnessDir -TaskId $t.id
    $t.agentSlot = $null
    $t.attempts = [int]$t.attempts + 1
    $t.claimedAt = $null
    $t.workerPid = $null
    $t.workerPidStart = $null
    $t.failedAt = Get-UtcNowStamp
    $t.failureReason = $Reason
    $t.lastFailureKind = if ($Kind) { $Kind } else { $null }
    if ($Note) { $t.rootCause = $Note }
    $t.status = 'Failed'
    # P008 (issue #5): journal-first ordering (see Sync-Statuses).
    Write-Journal $harnessDir 'fail' $Id "reason='$Reason' rootCause='$Note' kind='$Kind' attempts=$($t.attempts)"
    Write-State $State $harnessDir
    Write-Output "$Id -> Failed (attempts=$($t.attempts)/$($t.maxAttempts))"
}

function Get-DeliverableFingerprint {
    # T237 (issue #324 item D): stable identity of the deliverable a verification
    # verdict was issued against. Components: the I85E integration identity
    # (branch + HEAD commit) plus the impl-done handoff file list - the engine's
    # durable notion of "the thing that was verified". SHA-256 hex keeps the
    # value journal-safe (no quotes/spaces to escape). Pass -Task to read the
    # identity from the task's current handoff, or the explicit parts.
    param($Task, [string]$Branch, [string]$Commit, [string]$Files)
    if ($PSBoundParameters.ContainsKey('Task') -and $null -ne $Task) {
        $handoff = $Task['handoff']
        if ($null -ne $handoff) {
            $Branch = [string]$handoff['branch']
            $Commit = [string]$handoff['commit']
            $Files = [string]$handoff['files']
        }
    }
    $canonical = "$Branch|$Commit|$Files"
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($canonical)) } finally { $sha.Dispose() }
    return ([System.BitConverter]::ToString($digest)).Replace('-', '')
}

function Reopen-Task {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'reopen'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -ne 'Failed') { throw "Only Failed tasks can be reopened (status: $($t.status))." }
    if ([int]$t.attempts -ge [int]$t.maxAttempts) {
        # T538 (#705): propagate escalated-block status to GitHub before local mutation (fail closed).
        $null = Invoke-GitHubStatusPropagation -ProjectPath $ProjectPath -Task $t -Status 'Blocked' -Agent ([string]$t.assignedAgent) -Note "reopen-escalated attempts=$($t.attempts)/$($t.maxAttempts)"
        $t.status = 'Blocked'
        $t.blockReason = "Escalation: attempt limit reached ($($t.attempts)/$($t.maxAttempts)). Orchestrator must re-strategize (split task, change approach) or escalate to the user."
        # P008 (issue #5): journal-first ordering (see Sync-Statuses).
        Write-Journal $harnessDir 'reopen-escalated' $Id $t.blockReason
        Write-State $State $harnessDir
        throw $t.blockReason
    }
    # T538 (#705): propagate reopen->Ready to GitHub before local mutation (fail closed).
    $null = Invoke-GitHubStatusPropagation -ProjectPath $ProjectPath -Task $t -Status 'Ready' -Agent ([string]$t.assignedAgent) -Note 'reopen'
    $detail = "reopened (attempts=$($t.attempts)/$($t.maxAttempts))"
    $keptStageList = @()
    $resetStageList = @()
    if ($KeepStages) {
        # T237 (issue #324 item D): carry forward pass/skip verdicts for stages
        # unaffected by the failure. Fail-closed rules:
        #   - a stage with a FAILED record is never carried (re-verification required);
        #   - only DECLARED stages are carried (an undeclared verdict can never gate);
        #   - each carried record is stamped carried/deliverable=<fingerprint> and is
        #     invalidated by a later impl-done that hands off a CHANGED deliverable.
        $declared = @($t.verify | ForEach-Object { [int]$_ })
        $failedStages = @($t.verification | Where-Object { $_['result'] -eq 'fail' } | ForEach-Object { [int]$_['stage'] })
        $deliverable = Get-DeliverableFingerprint -Task $t
        # A journal-rebuilt board does not reconstruct the handoff: when it is
        # absent but the prior carried records agree on one deliverable identity,
        # reuse it (the next impl-done still compares against it - never looser).
        if ($null -eq $t['handoff']) {
            $priorFps = @($t.verification | Where-Object { $_['carried'] -and $_['deliverable'] } | ForEach-Object { [string]$_['deliverable'] } | Sort-Object -Unique)
            if ($priorFps.Count -eq 1) { $deliverable = $priorFps[0] }
        }
        $carriedAt = Get-UtcNowStamp
        $kept = @()
        foreach ($rec in @($t.verification)) {
            $stage = [int]$rec['stage']
            if ($stage -notin $declared) { continue }
            if ($rec['result'] -notin @('pass', 'skip')) { continue }
            if ($stage -in $failedStages) { continue }
            $kept += ,[ordered]@{
                stage       = $stage
                result      = $rec['result']
                note        = $rec['note']
                evidence    = $rec['evidence']
                by          = $rec['by']
                usage       = $rec['usage']
                at          = $rec['at']
                carried     = $true
                carriedAt   = $carriedAt
                deliverable = $deliverable
            }
        }
        $keptStageList = @($kept | ForEach-Object { [int]$_['stage'] } | Sort-Object)
        $resetStageList = @($declared | Where-Object { $_ -notin $keptStageList } | Sort-Object -Unique)
        $t.verification = $kept
        $detail += " keepStages=[$($keptStageList -join ',')] resetStages=[$($resetStageList -join ',')] deliverable='$deliverable'"
    }
    else {
        $t.verification = @()   # fresh verification pass required after rework
    }
    if ($Note) { $t.notes = $Note }
    # Journal carries the reopen note too, so a journal-derived rebuild
    # (IMP-005) restores task notes losslessly. Fixed detail order: note LAST.
    $notePart = if ($Note) { " note='$Note'" } else { '' }
    Set-TaskStatus $State $t 'Ready' $harnessDir 'reopen' "$detail$notePart"
    $kindHint = if ($t.lastFailureKind) { "; previous failure kind: $($t.lastFailureKind)" } else { '' }
    if ($KeepStages) {
        Write-Output "$Id -> Ready (attempt $($t.attempts + 1) of $($t.maxAttempts); kept verification stages [$($keptStageList -join ',')]; pending re-verification [$($resetStageList -join ',')]$kindHint)"
    }
    else {
        Write-Output "$Id -> Ready (attempt $($t.attempts + 1) of $($t.maxAttempts); previous verification records cleared$kindHint)"
    }
}

function Reassign-Task {
    # T456 (issue #574): deterministic recovery when a task was claimed under the
    # wrong -Agent identity. Without this verb the task deadlocks between two
    # fail-closed guards: claim requires Ready (no re-claim), verify refuses the
    # current assignedAgent (T074 same-agent), and reopen requires Failed.
    # Allowed only on InProgress/AwaitingVerification. Updates assignedAgent
    # ONLY: status, verification records and attempts are never touched.
    # Journal-first like every other state mutation, so a journal-derived
    # rebuild reconstructs the reassigned identity.
    param([string]$ProjectPath)
    if (-not $Id) { throw 'Missing -Id' }
    if ([string]::IsNullOrWhiteSpace($Agent)) { throw 'Missing -Agent' }
    $newAgent = $Agent.Trim()
    if ($newAgent -match "['`r`n]") { throw "reassign refused for '$Id': -Agent contains unsupported quote/control characters." }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'reassign'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -notin @('InProgress', 'AwaitingVerification')) {
        throw "Cannot reassign task '$Id' in status $($t.status); must be InProgress or AwaitingVerification."
    }
    $oldAgent = ''
    if ($null -ne $t.assignedAgent) { $oldAgent = [string]$t.assignedAgent }
    $t.assignedAgent = $newAgent
    $t.updatedAt = Get-UtcNowStamp
    $oldEsc = $oldAgent -replace "'", "''"
    $newEsc = $newAgent -replace "'", "''"
    $detail = "old='$oldEsc' new='$newEsc'"
    if ($Note) { $detail += " note='$Note'" }
    # P008 (issue #5): journal-first ordering (see Sync-Statuses).
    Write-Journal $harnessDir 'reassign' $Id $detail
    Write-State $State $harnessDir
    $notePart = if ($Note) { " (note: $Note)" } else { '' }
    Write-Output "$Id reassigned: '$oldAgent' -> '$newAgent' (status $($t.status); verification records and attempts preserved)$notePart"
}

function Block-Task {
    param([string]$ProjectPath)
    if (-not $Reason) { throw 'Missing -Reason' }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'block'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -in @('Completed')) { throw "Cannot block completed task '$Id'." }
    # I85B (issue #85 batch 1): worker-death gate - refuse while the recorded
    # worker is still alive (a "safely blocked" task must not keep writing).
    if ((Get-OperationRiskClass 'block') -eq 'destructive') { Assert-WorkerDead $t 'block' }
    # T538 (#705): propagate status to GitHub before local mutation (fail closed).
    $null = Invoke-GitHubStatusPropagation -ProjectPath $ProjectPath -Task $t -Status 'Blocked' -Agent ([string]$t.assignedAgent) -Note $Reason
    # T076 (#168): release worker slot on block.
    Release-AgentBudgetSlot -HarnessDir $harnessDir -SlotId $t.agentSlot
    # T579 (#513): release duplicate-dispatch guard in-flight entry + slot.
    Release-TaskCompleteGuard -HarnessDir $harnessDir -TaskId $t.id
    $t.agentSlot = $null
    $t.blockReason = $Reason
    Set-TaskStatus $State $t 'Blocked' $harnessDir 'block' "reason='$Reason'"
    Write-Output "$Id -> Blocked ($Reason)"
}

function Unblock-Task {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'unblock'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -ne 'Blocked') { throw "Only Blocked tasks can be unblocked (status: $($t.status))." }
    # Issue #12 (P007): unblock must not bypass bounded recovery - an escalated
    # task (attempts >= maxAttempts) stays Blocked; refuse BEFORE any mutation.
    if ([int]$t.attempts -ge [int]$t.maxAttempts) {
        throw "Cannot unblock task '$Id': attempt limit reached ($($t.attempts)/$($t.maxAttempts)). Split into a new task or escalate to the owner."
    }
    # T538 (#705): propagate status to GitHub before local mutation (fail closed).
    $null = Invoke-GitHubStatusPropagation -ProjectPath $ProjectPath -Task $t -Status 'Ready' -Agent ([string]$t.assignedAgent) -Note $(if ($Note) { $Note } else { 'unblock' })
    $t.blockReason = $null
    Set-TaskStatus $State $t 'Ready' $harnessDir 'unblock' $(if ($Note) { "note='$Note'" } else { '' })
    Write-Output "$Id -> Ready"
}

function Pause-Task {
    # D11 fix: mark a task as a deliberate hold so reap never requeues it,
    # WITHOUT changing its status (a paused worker keeps its Assigned/InProgress).
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'pause'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if ($t.status -eq 'Completed') { throw "Cannot pause completed task '$Id'." }
    if ($t.paused) { Write-Output "$Id already paused."; return }
    $t.paused = $true
    $t.updatedAt = Get-UtcNowStamp
    # P008 (issue #5): journal-first ordering (see Sync-Statuses).
    Write-Journal $harnessDir 'pause' $Id $(if ($Reason) { "reason='$Reason'" } else { 'deliberate hold' })
    Write-State $State $harnessDir
    Write-Output "$Id -> paused (reap-proof)"
}

function Resume-Task {
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'resume'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    if (-not $t.paused) { Write-Output "$Id not paused."; return }
    $t.paused = $false
    $t.updatedAt = Get-UtcNowStamp
    # P008 (issue #5): journal-first ordering (see Sync-Statuses).
    Write-Journal $harnessDir 'resume' $Id $(if ($Note) { "note='$Note'" } else { 'hold released' })
    Write-State $State $harnessDir
    Write-Output "$Id -> resumed"
}

function Retitle-Task {
    # T308 (issue #341): retitle a registered task (and optionally its
    # description) after `add`, without hand-editing tasks.json. Journal-first
    # like every other state mutation: the 'retitle' event carries the old/new
    # title (and old/new description when -Desc is supplied) BEFORE the state
    # write, so a journal-derived rebuild reconstructs the retitled board.
    # Only title/description/updatedAt change; every other field is preserved.
    # No-op (identical values) writes nothing - neither journal nor state.
    param([string]$ProjectPath, [bool]$HasDesc)
    if (-not $Title) { throw 'Missing -Title' }
    Assert-NotOneOffProject -ProjectPath $ProjectPath
    Assert-BoardIsolation -ProjectPath $ProjectPath
    if (-not $Title.Trim()) { throw 'Title must not be empty' }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'retitle'
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    $oldTitle = [string]$t.title
    $oldDesc = [string]$t.description
    $newDesc = $null
    if ($HasDesc) { $newDesc = $Desc }
    if ($oldTitle -eq $Title -and (-not $HasDesc -or $oldDesc -eq $newDesc)) {
        Write-Output "$Id unchanged: title$(if ($HasDesc) { ' and description' }) already match; no journal or state write."
        return
    }
    $t.title = $Title
    # Journal values are single-quote escaped ('' for ') so the replay regex
    # parses them unambiguously even when a title/description contains quotes.
    $detail = "oldTitle='$($oldTitle -replace "'", "''")' newTitle='$($Title -replace "'", "''")'"
    if ($HasDesc) {
        $t.description = $newDesc
        $detail += " oldDesc='$($oldDesc -replace "'", "''")' newDesc='$($newDesc -replace "'", "''")'"
    }
    $t.updatedAt = Get-UtcNowStamp
    Write-Journal $harnessDir 'retitle' $Id $detail
    Write-State $State $harnessDir
    $descNote = if ($HasDesc) { ' (description updated)' } else { '' }
    Write-Output "$Id retitled: '$oldTitle' -> '$Title'$descNote"
}

function Link-Issue {
    # T239 (issue #331): cross-link an already-registered task to a GitHub issue.
    # Journal-first like every other state mutation. Fails closed on duplicate
    # mapping against other open/ready (non-terminal) tasks.
    param([string]$ProjectPath)
    if (-not $Id) { throw 'Missing -Id' }
    if ($Issue -le 0) { throw "Missing or invalid -Issue (positive integer required): $Issue" }
    $issueNum = [int]$Issue
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'link-issue'
    # T361 (issue #442): task-scope isolation guard (issue target included).
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id -IssueTarget $(if ($IssueRepo) { "$IssueRepo#$issueNum" } else { "#$issueNum" })
    $State = Read-State $harnessDir
    $t = Find-Task $State $Id
    $old = $null
    # T1286 (#1286): normalize through the array-safe helper. A non-scalar issue
    # field (JSON array -> System.Object[]) fails closed with a field-level
    # diagnostic instead of the bare [int] conversion crash (#1286).
    if ($null -ne $t.issue) { $cur = ConvertTo-SafeIssueNumber $t.issue 'issue' $Id; if ($cur -gt 0) { $old = $cur } }
    if ($old -eq $issueNum) {
        Write-Output "$Id unchanged: issue already #$issueNum; no journal or state write."
        return
    }
    # T1286 (#1286): dup-mapping scan skips non-scalar issue fields instead of
    # bare-casting them (#1286's conversion error); schema/rebuild upstream
    # rejects corrupt snapshots fail-closed.
    $dup = @()
    foreach ($o in @($State.tasks)) {
        if (-not $o -or $o.id -eq $Id -or $null -eq $o.issue) { continue }
        if ($o.status -in @('Completed', 'Failed')) { continue }
        try { if ((ConvertTo-SafeIssueNumber $o.issue 'issue' ([string]$o.id)) -eq $issueNum) { $dup += $o } } catch { continue }
    }
    if ($dup.Count -gt 0) {
        $dupIds = ($dup | ForEach-Object { [string]$_.id }) -join ','
        throw "Issue #$issueNum is already linked to open task(s): $dupIds (duplicate mapping refused)"
    }
    $t.issue = $issueNum
    $t.updatedAt = Get-UtcNowStamp
    $detail = "issue=#$issueNum"
    if ($null -ne $old) { $detail += " old=#$old" }
    Write-Journal $harnessDir 'link-issue' $Id $detail
    Write-State $State $harnessDir
    $oldText = if ($null -ne $old) { " (was #$old)" } else { '' }
    Write-Output "$Id linked to issue #$issueNum$oldText"
}

function Get-NumericTokens {
    # Extract normalized numeric tokens from arbitrary text (CSV cell values).
    param([string]$Text)
    if (-not $Text) { return @() }
    $tokens = @()
    foreach ($m in [regex]::Matches($Text, '(?<![A-Za-z])[-+]?\d[\d,]*(?:\.\d+)?%?(?![A-Za-z])')) {
        $raw = $m.Value
        $norm = $raw.Replace(',', '').TrimEnd('%')
        if ($norm -match '^[-+]?\d+(\.\d+)?$') { $tokens += $norm }
    }
    return @($tokens | Select-Object -Unique)
}

function Get-NumericClaims {
    # Extract claim-like numeric tokens from markdown prose. Skips small plain integers
    # (1-99) which are usually list markers / stage numbers, but keeps comma-grouped,
    # decimal, percentage, and >=100 integers.
    param([string]$Text)
    if (-not $Text) { return @() }
    $found = @()
    foreach ($m in [regex]::Matches($Text, '(?<![A-Za-z#/])[-+]?\d[\d,]*(?:\.\d+)?%?(?![A-Za-z])')) {
        $raw = $m.Value
        $norm = $raw.Replace(',', '').TrimEnd('%')
        if ($norm -notmatch '^[-+]?\d+(\.\d+)?$') { continue }
        $isDecimal = $norm.Contains('.')
        $isPercent = $raw.EndsWith('%')
        $hasComma = $raw.Contains(',')
        $intVal = [int64]0
        $isInt = [int64]::TryParse($norm, [ref]$intVal)
        if (-not $isDecimal -and -not $isPercent -and -not $hasComma -and $isInt -and [Math]::Abs($intVal) -lt 100) { continue }
        $found += [ordered]@{ raw = $raw; normalized = $norm }
    }
    $seen = @{}
    $out = @()
    foreach ($f in $found) {
        $k = "$($f.raw)|$($f.normalized)"
        if ($seen.ContainsKey($k)) { continue }
        $seen[$k] = $true
        $out += $f
    }
    return @($out)
}

function Invoke-ClaimsCheck {
    # I85F (issue #327 / T235): validate numeric claims in evidence markdown against
    # CSV values. Renders a claims-check report (json + md) under the task evidence dir.
    # Optional command: run before verification to catch hand-typed number drift.
    # Exits non-zero when unsupported numeric claims are found, 0 when clean.
    param([string]$ProjectPath)
    if (-not $Id) { throw 'claims-check requires -Id.' }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T361 (issue #442): task-scope isolation guard.
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    $evidDir = Get-TaskEvidenceDir -HarnessDir $harnessDir -Id $Id
    if ($Evidence) {
        $evidDir = if ([System.IO.Path]::IsPathRooted($Evidence)) { $Evidence } else { Join-Path (Split-Path $harnessDir -Parent) $Evidence }
    }
    if (-not (Test-Path -LiteralPath $evidDir -PathType Container)) {
        throw "claims-check: evidence dir not found for '$Id': $evidDir"
    }

    $csvNumbers = @{}
    $csvFiles = @(Get-ChildItem -LiteralPath $evidDir -Recurse -File -Filter '*.csv' -ErrorAction SilentlyContinue)
    foreach ($cf in $csvFiles) {
        $rows = @()
        try { $rows = @(Import-Csv -LiteralPath $cf.FullName -ErrorAction Stop) } catch { $rows = @() }
        foreach ($row in $rows) {
            foreach ($prop in $row.PSObject.Properties) {
                foreach ($tok in (Get-NumericTokens -Text ([string]$prop.Value))) { $csvNumbers[$tok] = $true }
            }
        }
    }

    $mdFiles = @(Get-ChildItem -LiteralPath $evidDir -Recurse -File -Filter '*.md' -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike 'claims-check*' })
    $claims = @()
    foreach ($mf in $mdFiles) {
        $lineNo = 0
        foreach ($line in @(Get-Content -LiteralPath $mf.FullName -ErrorAction SilentlyContinue)) {
            $lineNo++
            foreach ($found in (Get-NumericClaims -Text $line)) {
                $supported = $csvNumbers.ContainsKey($found.normalized)
                $claims += [ordered]@{
                    file       = $mf.Name
                    line       = $lineNo
                    raw        = $found.raw
                    normalized = $found.normalized
                    supported  = $supported
                }
            }
        }
    }

    $unsupported = @($claims | Where-Object { -not $_.supported })
    $status = if ($unsupported.Count -eq 0) { 'PASS' } else { 'FAIL' }
    $report = [ordered]@{
        task             = $Id
        status           = $status
        evidenceDir      = $evidDir
        csvFiles         = @($csvFiles | ForEach-Object { $_.Name })
        csvNumberCount   = $csvNumbers.Count
        mdFiles          = @($mdFiles | ForEach-Object { $_.Name })
        totalClaims      = $claims.Count
        supportedCount   = @($claims | Where-Object { $_.supported }).Count
        unsupportedCount = $unsupported.Count
        unsupported      = $unsupported
        at               = Get-UtcNowStamp
    }
    $jsonPath = Join-Path $evidDir 'claims-check.json'
    $mdPath = Join-Path $evidDir 'claims-check.md'
    $report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $jsonPath -Encoding UTF8
    $mdLines = @(
        "# Claims check - $Id",
        "",
        "- Status: **$status**",
        "- Evidence: $evidDir",
        "- CSV files: $($csvFiles.Count) ($((@($csvFiles | ForEach-Object { $_.Name }) -join ', ')))",
        "- CSV numeric tokens: $($csvNumbers.Count)",
        "- Markdown files scanned: $($mdFiles.Count) ($((@($mdFiles | ForEach-Object { $_.Name }) -join ', ')))",
        "- Numeric claims found: $($claims.Count)",
        "- Supported: $($report.supportedCount)",
        "- Unsupported: $($unsupported.Count)",
        ""
    )
    if ($unsupported.Count -gt 0) {
        $mdLines += @("## Unsupported claims", "", "| File | Line | Raw | Normalized |", "|---|---:|---:|---:|")
        foreach ($u in $unsupported) { $mdLines += "| $($u.file) | $($u.line) | $($u.raw) | $($u.normalized) |" }
        $mdLines += @("", "These numbers appear in evidence markdown but not in any CSV cell/token. Render the summary from CSVs or correct the claim.")
    } else {
        $mdLines += "All numeric claims in markdown are supported by CSV values."
    }
    ($mdLines -join "`n") | Set-Content -LiteralPath $mdPath -Encoding UTF8

    Write-Output "claims-check ${Id}: $status (claims=$($claims.Count) unsupported=$($unsupported.Count) csvNumbers=$($csvNumbers.Count))"
    Write-Output "  report: $mdPath"
    if ($unsupported.Count -gt 0) {
        foreach ($u in ($unsupported | Select-Object -First 20)) {
            Write-Output "  UNSUPPORTED: $($u.file):$($u.line) $($u.raw) (normalized=$($u.normalized))"
        }
        throw "claims-check FAILED for '$Id': $($unsupported.Count) unsupported numeric claim(s) (see $mdPath)"
    }
}

function Get-EngineVersionFromFile {
    param([string]$EngineDir)
    $p = Join-Path $EngineDir 'harness.ps1'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    $m = Select-String -LiteralPath $p -Pattern "EngineVersion\s*=\s*'([^']+)'" | Select-Object -First 1
    if ($m) { return $m.Matches[0].Groups[1].Value }
    return $null
}

function Get-EngineUpdateFileSet {
    # C003: the engine file set `update` replaces - deliberately narrower than
    # bootstrap (never agents/, never opencode.json, never project .harness).
    param([string]$EngineDir)
    $files = @()
    foreach ($rel in @('harness.ps1', 'harness-tests.ps1', 'README.md')) {
        if (Test-Path -LiteralPath (Join-Path $EngineDir $rel)) { $files += $rel }
    }
    $tplPath = Join-Path $EngineDir 'templates'
    if (Test-Path -LiteralPath $tplPath) {
        # Anchor the prefix math at the RESOLVED engine dir: -Source may arrive in 8.3
        # short form (CI runner TEMP is C:\Users\RUNNER~1\...) while Get-ChildItem
        # returns .FullName in long form - computing the prefix from the raw input
        # misaligns the Substring (2026-12-14 CI failure: phantom rel 'ss\templates\tpl.md').
        $engineResolved = (Get-Item -LiteralPath $EngineDir).FullName
        $prefix = $engineResolved.Length + 1   # keep the 'templates\...' part of the relative path
        Get-ChildItem -LiteralPath $tplPath -Recurse -File | ForEach-Object {
            $fn = $_.FullName
            if (-not $fn.StartsWith($engineResolved, [StringComparison]::OrdinalIgnoreCase)) {
                throw "Get-EngineUpdateFileSet: path form mismatch ('$fn' vs '$engineResolved') - refusing to guess a relative path"
            }
            $files += $fn.Substring($prefix)
        }
    }
    return @($files)
}

function Invoke-EngineUpdate {
    # Q-5 / T070: `harness.ps1 update` is an alias of `factory.ps1 update` for
    # factory-core. Delegate to the canonical module-lifecycle implementation so
    # safe-boundary + staging/hash/atomic/rollback logic lives in one place.
    param([string]$ProjectPath)
    if (-not $Source) { throw 'update requires -Source <repo checkout or its orchestration\harness dir>' }
    $tgtEngine = $TargetDir
    if (-not $tgtEngine) { $tgtEngine = $PSScriptRoot }
    $regPath = $Registry
    if (-not $regPath) { $regPath = Join-Path (Split-Path -Parent $tgtEngine) 'state\projects.json' }

    $factoryTool = $null
    $candidates = @(
        (Join-Path $PSScriptRoot '..\..\factory-tools\tools\factory.ps1'),
        (Join-Path $PSScriptRoot '..\..\tools\factory.ps1'),
        (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'tools\factory.ps1')
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { $factoryTool = (Get-Item -LiteralPath $c).FullName; break }
    }
    if (-not $factoryTool) {
        throw "factory.ps1 not found; cannot forward harness update (looked for: $($candidates -join '; '))"
    }

    $globalRoot = Split-Path -Parent (Split-Path -Parent $tgtEngine)
    $modulesReg = Join-Path (Join-Path $globalRoot 'orchestration\state') 'modules.json'
    $fargs = @('update', '-Module', 'factory-core', '-Scope', 'global', '-From', $Source, '-TargetDir', $tgtEngine, '-Project', $ProjectPath, '-ProjectRegistry', $regPath, '-GlobalRoot', $globalRoot, '-ModulesRegistry', $modulesReg)
    if ($Check) { $fargs += '-Check' }

    $hostExe = (Get-Process -Id $PID).Path
    $prevEAP = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $hostExe -NoProfile -ExecutionPolicy Bypass -File $factoryTool @fargs 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEAP
    }
    foreach ($o in $output) { Write-Output $o.ToString() }
    if ($code -ne 0) { throw "factory update failed (exit $code)" }
}

function Write-Event {
    # FR-09 (issue #17): journal-only event for dispatch/merge/notes - records an
    # external fact without mutating board state (no Write-State call).
    # I85E (issue #85 batch 4, 4.4): `-Type merge` with `-Id` ALSO stamps the
    # task's checkpoint manifest merge record (journal-first: the event is
    # journalled first; the manifest is a derived, ADDITIVE linkage - a merge for
    # a task without a manifest stays journal-only; board state is still never
    # mutated here).
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T361 (issue #442): task-scope isolation guard (journal-only, but a
    # canonical task id still must not be recorded from a project-local copy).
    Assert-TaskScope -ProjectPath $ProjectPath -TaskId $Id
    if (-not $Type) { $Type = 'note' }
    Write-Journal $harnessDir 'event' $Id "type=$Type detail=$Detail"
    $linked = $false
    $collectNote = $null
    if ($Type -eq 'merge' -and $Id) {
        $evAt = Get-UtcNowStamp
        $linked = Update-CheckpointManifest -HarnessDir $harnessDir -Id $Id -Mutator {
            param($m, $at, $detail)
            $prev = $m.merge
            $m.merge = [ordered]@{
                at              = $at
                detail          = $detail
                ref             = $(if ($prev -and $prev.ref) { [string]$prev.ref } else { $null })
                admissionRecord = $(if ($prev -and $prev.admissionRecord) { [string]$prev.admissionRecord } else { $null })
            }
        } -MutatorArgs @($evAt, $Detail)
        # I85F (issue #326 / T234): auto-collect task evidence on merge lifecycle.
        try {
            $projectRoot = (Get-Item -LiteralPath $harnessDir).Parent.FullName
            $collectNote = Collect-TaskEvidenceToMainCheckout -ProjectRoot $projectRoot -HarnessDir $harnessDir -Id $Id
        } catch { $collectNote = "evidence-collect warning: $($_.Exception.Message)" }
    }
    $note = if ($linked) { '; checkpoint manifest merge record stamped' } else { '' }
    if ($collectNote) { $note += "; $collectNote" }
    Write-Output "event journalled: type=$Type task=$Id$note"
}

function Show-Stats {
    # FR-09 (issue #17): read-only telemetry aggregate. Reads state as-is (no
    # Sync-Statuses - stats never mutates) and the journal window.
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    if (-not (Test-Path (Join-Path $harnessDir 'tasks.json'))) { throw 'No board state found; run init first.' }
    $State = Read-State $harnessDir
    $tasks = @($State.tasks)
    Write-Output "Engine: v$($script:EngineVersion) (state schema v$($script:HarnessVersion))"
    Write-Output "Tasks: $($tasks.Count)"
    foreach ($s in @('Pending', 'Ready', 'Assigned', 'InProgress', 'AwaitingVerification', 'Verified', 'Completed', 'Failed', 'Blocked')) {
        $c = @($tasks | Where-Object { $_.status -eq $s }).Count
        if ($c -gt 0) { Write-Output ("  {0}: {1}" -f $s, $c) }
    }
    $att = @{}
    foreach ($t in $tasks) { $k = [int]$t.attempts; if (-not $att.ContainsKey($k)) { $att[$k] = 0 }; $att[$k] = $att[$k] + 1 }
    if ($att.Count) { Write-Output ("Attempts histogram: " + (($att.Keys | Sort-Object | ForEach-Object { "$_=>$($att[$_])" }) -join ', ')) }
    $tokTotal = 0; $tokCount = 0
    foreach ($t in $tasks) {
        if ($t.usage -and $t.usage.tokens) {
            $digits = ($t.usage.tokens -replace '\D', '')
            $v = 0
            if ($digits -and [int]::TryParse($digits, [ref]$v)) { $tokTotal += $v; $tokCount++ }
        }
    }
    if ($tokCount -gt 0) { Write-Output "Tokens recorded: $tokTotal across $tokCount task(s)" }
    else { Write-Output 'Tokens recorded: none' }
    $jrnPath = Get-JournalPath $harnessDir
    if (Test-Path $jrnPath) {
        $lines = @(Get-Content $jrnPath | Where-Object { $_ })
        if ($lines.Count -gt 0) {
            $first = ($lines[0] | ConvertFrom-Json)
            $last = ($lines[-1] | ConvertFrom-Json)
            $completes = @($lines | Where-Object { $_ -like '*"cmd":"complete"*' }).Count
            $localOnlyBypasses = @($lines | Where-Object { $_ -like '*"cmd":"local-only-bypass"*' }).Count
            Write-Output "Journal: $($lines.Count) events ($($first.at) .. $($last.at)); complete events: $completes"
            Write-Output "Local-only bypasses (-LocalOnlyClaim): $localOnlyBypasses"
        }
        else { Write-Output 'Journal: empty' }
    }
}

function Get-IssueCommentTransitions {
    # T239 (issue #331): read-only derivation of GitHub issue comment bodies
    # from journal transitions. NO network calls, NO gh, NO state writes.
    # Emits one object per transition for tasks linked to a GitHub issue.
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    if (-not (Test-Path (Join-Path $harnessDir 'tasks.json'))) { throw 'No board state found; run init first.' }

    # Board read is strictly read-only (corrupt state -> throw).
    $State = Read-State $harnessDir -ReadOnly
    $taskById = @{}
    foreach ($t in @($State.tasks)) { $taskById[[string]$t.id] = $t }

    $sinceAt = $null
    if ($Since) {
        $sinceParsed = [datetimeoffset]::MinValue
        if (-not [datetimeoffset]::TryParse($Since, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$sinceParsed)) {
            throw "Invalid -Since timestamp (expected ISO8601): $Since"
        }
        $sinceAt = $sinceParsed
    }

    $jrnPath = Get-JournalPath $harnessDir
    $events = @()
    if (Test-Path $jrnPath) {
        $lines = @(Get-Content $jrnPath -Encoding UTF8)
        foreach ($line in $lines) {
            if (-not $line.Trim()) { continue }
            $e = $null
            try { $e = ($line | ConvertFrom-Json) } catch { throw "Journal is corrupted/unreadable: $($_.Exception.Message)" }
            if ($null -eq $e) { continue }
            $events += $e
        }
    }

    $out = @()
    foreach ($e in $events) {
        $cmd = [string]$e.cmd
        $taskId = [string]$e.task
        $detail = [string]$e.detail
        $at = [string]$e.at

        $isVerifyFail = $false
        $isComplete = $false
        $isAdd = $false
        if ($cmd -eq 'add') { $isAdd = $true }
        elseif ($cmd -eq 'verify-fail') { $isVerifyFail = $true }
        elseif ($cmd -eq 'verify') {
            # Spec: include verify ... result=fail (in addition to verify-fail cmd events).
            if ($detail -match '(?:^|\s)result=fail(?:\s|$)') { $isVerifyFail = $true } else { continue }
        }
        elseif ($cmd -eq 'complete') { $isComplete = $true }
        else { continue }

        if ($Id -and $taskId -ne $Id) { continue }

        $task = $null
        if ($taskById.ContainsKey($taskId)) { $task = $taskById[$taskId] }
        $issueNum = $null
        # T1286 (#1286): array-safe normalization for the timeline's issue filter.
        # A non-scalar issue field is skipped (report-only path) instead of
        # bare-casting to #1286's conversion error; mutation paths fail closed.
        if ($task -and $null -ne $task.issue) {
            try {
                $issueNum = ConvertTo-SafeIssueNumber $task.issue 'issue' ([string]$task.id)
                if ($issueNum -le 0) { $issueNum = $null }
            } catch { $issueNum = $null }
        }
        if (-not $issueNum) { continue }

        if ($null -ne $sinceAt) {
            $eventAt = [datetimeoffset]::MinValue
            $okAt = [datetimeoffset]::TryParse($at, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$eventAt)
            if (-not $okAt) { throw "Journal event has invalid timestamp for task '$taskId': $at" }
            if ($eventAt -lt $sinceAt) { continue }
        }

        $title = ''
        if ($task -and $null -ne $task.title) { $title = [string]$task.title }
        $status = ''
        if ($task -and $null -ne $task.status) { $status = [string]$task.status }

        $eventName = ''
        $statusLine = ''
        $extraLines = @()
        if ($isAdd) {
            $eventName = 'add'
            $statusLine = 'Pending (registered)'
            $extraLines += "- Status: $statusLine"
        }
        elseif ($isVerifyFail) {
            $eventName = 'verify-fail'
            $m = [regex]::Match($detail, "^stage=(\d+) result=(pass|fail|skip) note='(.*?)' evidence='(.*?)' by='(.*?)'(?: tokens='(.*?)')?(?: kind='(transient|permanent|pre-existing|flake|contention-suspect|)?')?")
            $vKind = ''
            if ($m.Success) { $vKind = $m.Groups[7].Value }
            # T566 (issue #735): a classified non-regression verify-fail did NOT fail
            # the task - the comment must not claim 'Failed (verification)'.
            if ($vKind -in $script:FailureClassKinds) {
                $statusLine = "Verification stage failed (classified non-regression, kind=$vKind); task NOT failed, stage unresolved (never auto-passed)"
            }
            else { $statusLine = 'Failed (verification)' }
            $extraLines += "- Status: $statusLine"
            if ($m.Success) {
                $stage = $m.Groups[1].Value; $result = $m.Groups[2].Value; $note = $m.Groups[3].Value; $evidence = $m.Groups[4].Value; $by = $m.Groups[5].Value; $kind = $m.Groups[7].Value
                $extraLines += "- Verification: stage=$stage result=$result"
                if ($kind) { $extraLines += "- FailureKind: $kind" }
                if ($by) { $extraLines += "- By: $by" }
                if ($note) { $extraLines += "- Note: $note" }
                if ($evidence) { $extraLines += "- Evidence: $evidence" }
            }
        }
        elseif ($isComplete) {
            $eventName = 'complete'
            $statusLine = 'Completed'
            $extraLines += "- Status: $statusLine"
            $mDeliv = [regex]::Match($detail, 'deliverables=\[(.*?)\]')
            if ($mDeliv.Success -and $mDeliv.Groups[1].Value) { $extraLines += "- Deliverables: $($mDeliv.Groups[1].Value)" }
            $mNote = [regex]::Match($detail, "note='(.*)'$")
            if ($mNote.Success -and $mNote.Groups[1].Value) { $extraLines += "- Note: $($mNote.Groups[1].Value)" }
        }

        $marker = "<!-- harness:issue-comment task=$taskId event=$eventName at=$at issue=$issueNum -->"
        $bodyLines = @()
        $bodyLines += $marker
        $bodyLines += "## harness: $taskId $eventName (issue #$issueNum)"
        $bodyLines += ''
        $bodyLines += "- Task: $taskId - $title"
        $bodyLines += "- Issue: #$issueNum"
        $bodyLines += "- Event: $eventName"
        $bodyLines += "- At: $at"
        foreach ($l in $extraLines) { $bodyLines += $l }
        $bodyLines += "- Detail: $detail"
        $body = ($bodyLines -join "`n")

        $out += [pscustomobject]@{
            issue  = $issueNum
            task   = $taskId
            title  = $title
            event  = $eventName
            at     = $at
            status = $statusLine
            detail = $detail
            body   = $body
        }
    }
    return @($out)
}

function Show-IssueComments {
    # T239 (issue #331): read-only verb. Renders derived issue comments.
    # Exit 0 with empty output (or empty JSON array) when none found.
    # Exit 2 on corrupt/unreadable state or invalid args.
    param([string]$ProjectPath)
    $rows = $null
    try {
        $rows = @(Get-IssueCommentTransitions -ProjectPath $ProjectPath)
    }
    catch {
        [Console]::Error.WriteLine("issue-comments: $($_.Exception.Message)")
        exit 2
    }
    if ($Json) {
        if ($rows.Count -eq 0) { Write-Output '[]'; return }
        $rows | ConvertTo-Json -Depth 6
        return
    }
    if ($rows.Count -eq 0) { return }
    foreach ($r in $rows) {
        Write-Output $r.body
        Write-Output ''
        Write-Output '---'
    }
}

function ConvertTo-DigestText {
    # T241: stable text for digest fields. ConvertFrom-Json turns ISO-8601 date
    # strings into [datetime] on read, and [string] on that would emit a locale
    # format - always re-emit ISO-8601 UTC so the digest is locale-independent
    # and directly comparable with the journal.
    param($Value)
    if ($null -eq $Value) { return $null }
    if ($Value -is [datetime]) {
        $d = $Value
        if ($d.Kind -eq [System.DateTimeKind]::Unspecified) { $d = [datetime]::SpecifyKind($d, [System.DateTimeKind]::Utc) }
        return $d.ToUniversalTime().ToString('o')
    }
    return [string]$Value
}

function Get-DigestRecord {
    # T241 (issue #333): authoritative status digest derived from ONE board read.
    # Pure formatter - the caller reads the state and nothing is written here.
    # The record feeds both the human line and the -Json form, and `report`
    # renders the very same line into PROJECT_STATE.md (no hand-typed counts).
    # 'Claimed' is the operator-facing bucket for the engine's Assigned status
    # (claim: Ready -> Assigned). Every bucket is always present (zero included)
    # so a digest can never be silently truncated.
    param($State, [string]$Timestamp)
    if (-not $Timestamp) { $Timestamp = (Get-UtcNowStamp -Format 'yyyy-MM-dd HH:mm:ss') + 'Z' }
    $tasks = @($State.tasks)
    $statusMap = [ordered]@{
        Pending              = 'Pending'
        Ready                = 'Ready'
        Claimed              = 'Assigned'
        InProgress           = 'InProgress'
        AwaitingVerification = 'AwaitingVerification'
        Verified             = 'Verified'
        Failed               = 'Failed'
        Blocked              = 'Blocked'
        Completed            = 'Completed'
    }
    $counts = [ordered]@{}
    foreach ($k in $statusMap.Keys) { $counts[$k] = 0 }
    foreach ($t in $tasks) {
        $s = [string]$t['status']
        foreach ($k in $statusMap.Keys) {
            if ($statusMap[$k] -eq $s) { $counts[$k] = $counts[$k] + 1; break }
        }
    }
    $active = @()
    foreach ($t in $tasks) {
        # Claimed/active = every unfinished owned state (same set the checkpoint
        # verb treats as active); claimed-by fields are emitted only when present.
        if ([string]$t['status'] -notin @('Assigned', 'InProgress', 'AwaitingVerification', 'Verified')) { continue }
        $workerPid = $null
        $n = 0
        if ($null -ne $t['workerPid'] -and [int]::TryParse([string]$t['workerPid'], [ref]$n) -and $n -gt 0) { $workerPid = $n }
        $session = $null
        foreach ($sk in @('sessionID', 'sessionId', 'session')) {
            if ($t[$sk]) { $session = [string]$t[$sk]; break }
        }
        $active += [ordered]@{
            id            = [string]$t['id']
            status        = [string]$t['status']
            assignedAgent = if ($t['assignedAgent']) { [string]$t['assignedAgent'] } else { $null }
            workerPid     = $workerPid
            agentSlot     = if ($t['agentSlot']) { [string]$t['agentSlot'] } else { $null }
            session       = ConvertTo-DigestText $session
            claimedAt     = ConvertTo-DigestText $t['claimedAt']
        }
    }
    return [ordered]@{
        timestamp = $Timestamp
        total     = $tasks.Count
        counts    = $counts
        active    = $active
    }
}

function Format-DigestLine {
    # T241: the one compact digest line, shared verbatim by `digest` and `report`.
    param($Digest)
    $slugs = @{
        Pending = 'pending'; Ready = 'ready'; Claimed = 'claimed'
        InProgress = 'in-progress'; AwaitingVerification = 'awaiting-verification'
        Verified = 'verified'; Failed = 'failed'; Blocked = 'blocked'; Completed = 'completed'
    }
    $parts = @()
    foreach ($k in $Digest.counts.Keys) { $parts += "$($slugs[$k])=$($Digest.counts[$k])" }
    $line = "digest: total=$($Digest.total) " + ($parts -join ' ')
    $owners = @()
    foreach ($a in @($Digest.active)) {
        $o = "$($a.id) $($a.status) agent=$(if ($a.assignedAgent) { $a.assignedAgent } else { '-' })"
        $o += " pid=$(if ($null -ne $a.workerPid) { $a.workerPid } else { '-' })"
        $o += " slot=$(if ($a.agentSlot) { $a.agentSlot } else { '-' })"
        if ($a.session) { $o += " session=$($a.session)" }
        $o += " claimedAt=$(if ($a.claimedAt) { $a.claimedAt } else { '-' })"
        $owners += $o
    }
    $line += ' | claimed-by: ' + $(if ($owners.Count) { $owners -join '; ' } else { 'none' })
    $line += " | at $($Digest.timestamp)"
    return $line
}

function Show-Digest {
    # T241 (issue #333): read-only one-call status digest. STRICTLY read-only
    # like issue-map: Read-State -ReadOnly, so a corrupt/schema-invalid
    # tasks.json is a clear error (exit 2) - never repaired, no journal replay,
    # no backup write, no journal/state write of any kind. -Json emits the same
    # record as structured JSON.
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    if (-not (Test-Path (Get-StatePath $harnessDir))) {
        [Console]::Error.WriteLine('digest: no board state found; run init first.')
        exit 2
    }
    try { $State = Read-State $harnessDir -ReadOnly }
    catch {
        [Console]::Error.WriteLine("digest: $($_.Exception.Message)")
        exit 2
    }
    $record = Get-DigestRecord $State
    if ($Json) { $record | ConvertTo-Json -Depth 10; return }
    Write-Output (Format-DigestLine $record)
}

function Show-IssueMap {
    # Issue #66 (D-013): read-only validator for the GitHub issue -> board task-ID
    # mapping. F008 (issue #90): BOARD-MATCH-DRIVEN - the enforced core is exact
    # membership in the board's ids, not a hardcoded 'T\d+:' grammar (the engine's
    # add accepts any -Id string and auto-generates T###, so board membership IS
    # the id grammar). Checks OPEN issues (all issues with -All) against the board:
    #   IM-1 title carries a '<board-id>:' prefix - the candidate token is the
    #        exact text before the first ':' (empty/absent token = no prefix);
    #   IM-2 the candidate is an EXACT, case-sensitive member of the board task
    #        ids (issue-number/task-ID confusion is called out explicitly);
    #   IM-3 the body references the ID as a whole token;
    #   IM-4 no two CHECKED issues map to the same ID (uniqueness).
    # Read-only like stats: no journal, no state writes - the board read uses
    # Read-State -ReadOnly, so a corrupt/schema-invalid tasks.json is a clear
    # error, never repaired (PR #71 review, issue #66). Exits 0 = all pass,
    # 1 = any failure, 2 = unreadable/malformed issues input or unreadable
    # board state.
    param([string]$ProjectPath)
    if (-not $Issues) { throw 'Missing -Issues' }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    if (-not (Test-Path (Join-Path $harnessDir 'tasks.json'))) { throw 'No board state found; run init first.' }

    # ---- Load + validate the issues input (fail fast; exit 2 on any defect).
    # Edition note: PS 7.6's ConvertFrom-Json unwraps a single-element JSON array
    # to its element (PSCustomObject), while PS 5.1 keeps Object[]. The raw text's
    # leading '[' disambiguates the array form, so @() re-wrapping is safe on both.
    # NAMING note: the local list is $issueList, NOT $issues - PowerShell variables
    # are case-insensitive, so a local $issues would shadow the script param $Issues.
    $issueList = @()
    try {
        if (-not (Test-Path -LiteralPath $Issues)) { throw "issues file not found: $Issues" }
        $raw = Get-Content -LiteralPath $Issues -Raw -Encoding UTF8
        $head = ([string]$raw).TrimStart([char]0xFEFF).TrimStart()
        if ($head.StartsWith('[')) {
            $parsed = $raw | ConvertFrom-Json
            if ($null -eq $parsed) { $issueList = @() }   # '[]' can parse to $null
            else { $issueList = @($parsed) }
        }
        elseif ($head.StartsWith('{')) {
            $obj = $raw | ConvertFrom-Json
            if ($obj -isnot [System.Management.Automation.PSCustomObject] -or -not $obj.PSObject.Properties['issues']) {
                throw "expected an object with an '.issues' array: $Issues"
            }
            $issueList = @($obj.issues)
        }
        else { throw "expected a JSON array of issues (or an object with an '.issues' array): $Issues" }
    }
    catch {
        [Console]::Error.WriteLine("issue-map: $($_.Exception.Message)")
        exit 2
    }

    $entries = @()
    $idx = 0
    foreach ($it in $issueList) {
        $idx++
        if ($it -isnot [System.Management.Automation.PSCustomObject]) {
            [Console]::Error.WriteLine("issue-map: issue entry #$idx is not a JSON object: $Issues")
            exit 2
        }
        $num = 0
        if (-not [int]::TryParse([string]$it.number, [ref]$num)) {
            [Console]::Error.WriteLine("issue-map: issue entry #$idx has no integer 'number': $Issues")
            exit 2
        }
        $stateUp = ([string]$it.state).ToUpperInvariant()
        if ($stateUp -notin @('OPEN', 'CLOSED')) {
            [Console]::Error.WriteLine("issue-map: issue entry #$idx has state '$($it.state)' (expected OPEN or CLOSED): $Issues")
            exit 2
        }
        $entries += [pscustomobject]@{ Number = $num; State = $stateUp; Title = [string]$it.title; Body = [string]$it.body }
    }

    # ---- Checks (OPEN by default; -All includes CLOSED in checks AND uniqueness).
    # Board read is STRICTLY read-only (PR #71 review): -ReadOnly turns a
    # corrupt/schema-invalid tasks.json into a clear error (exit 2) instead of
    # the journal-derived repair that would write a backup + rebuilt snapshot.
    try { $State = Read-State $harnessDir -ReadOnly }
    catch {
        [Console]::Error.WriteLine("issue-map: $($_.Exception.Message)")
        exit 2
    }
    $boardIds = @($State.tasks | ForEach-Object { [string]$_.id })
    $results = @()
    foreach ($e in $entries) {
        if (-not ($All -or $e.State -eq 'OPEN')) { continue }
        $fails = @()
        $taskId = $null
        # F008 (issue #90): derive the candidate prefix token as the EXACT text
        # before the first ':' (no trim, no grammar), then require case-sensitive
        # exact membership in the board ids. Fail closed on everything else:
        # empty/absent token, near-miss, wrong case, unknown id.
        $colonIdx = $e.Title.IndexOf(':')
        $candidate = if ($colonIdx -ge 0) { $e.Title.Substring(0, $colonIdx) } else { '' }
        if (-not $candidate) {
            $fails += 'missing task-ID prefix'
        }
        elseif ($boardIds -ccontains $candidate) {
            $taskId = $candidate
            if (-not [regex]::IsMatch($e.Body, "\b$([regex]::Escape($taskId))\b")) {
                $fails += 'body does not reference the task ID'
            }
        }
        else {
            $reason = "unknown task ID $candidate"
            # Issue-number/task-ID confusion hint (kept from the T### era and
            # generalized to any candidate): trailing digits == issue number.
            $idNum = 0
            if ($candidate -match '(\d+)$' -and [int]::TryParse($Matches[1], [ref]$idNum) -and $idNum -eq $e.Number) {
                $reason += ' (possible issue-number/task-ID confusion)'
            }
            $fails += $reason
        }
        $results += [pscustomobject]@{ Number = $e.Number; Id = $taskId; Fails = $fails }
    }
    $idCounts = @{}
    foreach ($r in $results) {
        if ($r.Id) { if (-not $idCounts.ContainsKey($r.Id)) { $idCounts[$r.Id] = 0 }; $idCounts[$r.Id] = $idCounts[$r.Id] + 1 }
    }
    foreach ($r in $results) {
        if ($r.Id -and $idCounts[$r.Id] -gt 1) { $r.Fails += 'duplicate task-ID mapping' }
    }

    $failed = 0
    foreach ($r in $results) {
        $idText = if ($r.Id) { $r.Id } else { '-' }
        if ($r.Fails.Count) {
            $failed++
            Write-Output ("[FAIL] #{0} {1} - {2}" -f $r.Number, $idText, ($r.Fails -join '; '))
        }
        else { Write-Output ("[PASS] #{0} {1} - ok" -f $r.Number, $idText) }
    }
    Write-Output "issue-map: $($results.Count) checked, $failed failed"
    if ($failed -gt 0) { exit 1 }
}

function Write-Checkpoint {
    # FR-07 (issue #15): durable continuation snapshot for compaction/interruption
    # recovery. Board-derived + git-state; the board stays the source of truth -
    # CHECKPOINT.md is a reconstruction aid, never the authority.
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir
    $projectRoot = (Get-Item $ProjectPath).FullName

    $active = @($State.tasks | Where-Object { $_.status -in @('Assigned', 'InProgress', 'AwaitingVerification', 'Verified') })
    $queued = @($State.tasks | Where-Object { $_.status -in @('Ready', 'Pending') })
    $blocked = @($State.tasks | Where-Object { $_.status -in @('Blocked', 'Failed') })

    # Dispatchable now (Ready, dep-satisfied by promotion above, no file conflicts, slots left).
    $inFlight = @(Get-InFlightTasks $State)
    $slots = [Math]::Max(0, [int]$State.maxParallel - $inFlight.Count)
    # T1107 (#1083) / D-249: bound local dispatchable tasks by the local cap too.
    $checkpointLocalActive = Get-AgentBudgetLocalActiveCount -HarnessDir $harnessDir
    $checkpointLocalMax = Get-AgentBudgetLocalMax -HarnessDir $harnessDir
    $checkpointLocalSlots = [Math]::Max(0, $checkpointLocalMax - $checkpointLocalActive)
    $dispatchable = @()
    $dispatchableLocal = 0
    foreach ($t in @($queued | Where-Object { $_.status -eq 'Ready' })) {
        if ($dispatchable.Count -ge $slots) { break }
        $tIsLocal = ((Get-TaskDispatchLocality -Task $t).locality -eq 'local')
        if ($tIsLocal -and $dispatchableLocal -ge $checkpointLocalSlots) { continue }
        if ((Test-FileConflict $State $t).Count -gt 0) { continue }
        $dispatchable += $t
        if ($tIsLocal) { $dispatchableLocal++ }
    }

    # Git state (best effort; never fatal).
    $gitInfo = 'not a git repository / git unavailable'
    try {
        $branch = (git -C $projectRoot rev-parse --abbrev-ref HEAD 2>$null)
        $head = (git -C $projectRoot rev-parse --short HEAD 2>$null)
        if ($branch -and $head) {
            $dirty = @(git -C $projectRoot status --porcelain 2>$null).Count
            $gitInfo = "branch=$branch head=$head dirtyFiles=$dirty"
        }
    }
    catch { $gitInfo = 'git probe failed (non-fatal)' }

    $now = Get-UtcNowStamp
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine("<!-- engine-rendered by harness.ps1 checkpoint; reconstruction aid, NOT the source of truth (the board is) -->")
    [void]$sb.AppendLine("# Harness checkpoint - $(Split-Path $projectRoot -Leaf)")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("_Generated: $($now)_$(if ($Objective) { "  |  Objective: $Objective" })")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Active work (ownership + state)")
    [void]$sb.AppendLine("")
    if ($active.Count) { foreach ($t in $active) { [void]$sb.AppendLine("- **$($t.id)** $($t.title) - $($t.status)$(if ($t.assignedAgent) { " (agent: $($t.assignedAgent))" })$(if ($t.paused) { " [PAUSED hold]" })") } }
    else { [void]$sb.AppendLine("- (none)") }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Outstanding verification")
    [void]$sb.AppendLine("")
    $pendingVerify = @($active | Where-Object { $_.status -in @('AwaitingVerification', 'Verified') -and @($_.verify | Where-Object { $_ -notin @($_.verification | Where-Object { $_.result -in @('pass', 'skip') } | ForEach-Object { $_.stage }) }).Count -gt 0 })
    if ($pendingVerify.Count) { foreach ($t in $pendingVerify) { [void]$sb.AppendLine("- **$($t.id)**: unresolved stages $((@($t.verify) | Where-Object { $_ -notin @($t.verification | Where-Object { $_.result -in @('pass', 'skip') } | ForEach-Object { $_.stage }) }) -join ',')") } }
    else { [void]$sb.AppendLine("- (none)") }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Blockers / failures")
    [void]$sb.AppendLine("")
    if ($blocked.Count) { foreach ($t in $blocked) { [void]$sb.AppendLine("- **$($t.id)** $($t.status)$(if ($t.blockReason) { ": $($t.blockReason)" })") } }
    else { [void]$sb.AppendLine("- (none)") }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Next actions (dispatchable now)")
    [void]$sb.AppendLine("")
    if ($dispatchable.Count) { foreach ($t in $dispatchable) { [void]$sb.AppendLine("- **$($t.id)** $($t.title) (agent: $($t.agent), priority $($t.priority))") } }
    else { [void]$sb.AppendLine("- (none - slots full, conflicts, or deps unmet)") }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Git state")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("- $gitInfo")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Resume procedure")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("1. Board is the source of truth: `harness.ps1 list` (never trust this file or any generated summary alone).")
    [void]$sb.AppendLine("2. `harness.ps1 reap` to reconcile stale claims (paused holds are protected).")
    [void]$sb.AppendLine("3. Validate the git state above against reality (`git status`, `git worktree list`); investigate divergences before continuing.")
    [void]$sb.AppendLine("4. Continue with the dispatchable tasks above, in priority order.")

    $final = Join-Path $harnessDir 'CHECKPOINT.md'
    $tmp = "$final.tmp-$PID"
    Set-Content -Path $tmp -Value $sb.ToString() -Encoding utf8
    Move-Item -Path $tmp -Destination $final -Force
    Write-Journal $harnessDir 'checkpoint' '' "rendered CHECKPOINT.md (active=$($active.Count) blocked=$($blocked.Count) dispatchable=$($dispatchable.Count))"
    Write-Output "Checkpoint rendered: .harness\CHECKPOINT.md"
}

# ---------------------------------------------------------------- recovery

function Reap-StaleTasks {
    # Reconcile Assigned/InProgress claims with actual worker liveness.
    #   - worker pid recorded + alive            -> held (worker active; never touched)
    #   - worker pid recorded + dead             -> conclusively abandoned -> requeued
    #   - no pid + age >= ThresholdMinutes       -> treated as abandoned -> requeued
    #   - no pid + age <  ThresholdMinutes       -> held (slow-but-possible)
    # Requeue = Ready with claim released; attempts, verification history and
    # deliverables are preserved. Completed tasks are never touched; a task is
    # never marked completed here. Every decision is journalled. Idempotent.
    param([string]$ProjectPath)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    # T1192/D4 (issue #1208) + T1376 (#1376): identity gate + session presence
    # registration; reap runs atomically under state.lock (no whole-board lease).
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'reap'
    # T361 (issue #442): board-wide mutation - refuse a project-local board
    # carrying canonical harness task ids.
    Assert-TaskScopeBoard -ProjectPath $ProjectPath
    $State = Read-State $harnessDir
    $now = Get-UtcNowDateTime   # T1158: tz-immune Kind=Utc now (was host-tz-dependent Get-Date)
    $reaped = @(); $held = 0; $changed = $false
    $reapCandidates = @()
    foreach ($t in @($State.tasks)) {
        if ($t.status -notin @('Assigned', 'InProgress')) { continue }
        if ($t.paused) {
            # D11 fix: deliberate holds (paused workers) are never requeued.
            $held++
            Write-Journal $harnessDir 'reap-hold' $t.id 'paused marker set - deliberately held (not stale)'
            continue
        }
        $ref = if ($t.claimedAt) { $t.claimedAt } else { $t.updatedAt }
        $ageMin = 0.0
        if ($ref) {
            # T1158: Kind-independent UTC parse. The old [datetime] cast mislabels
            # 'Z'-suffixed ISO strings as Local on PS5.1, and ToUniversalTime() then
            # shifted the value by the (possibly corrupt) host offset - a fresh
            # claim read as ancient on a tz-skewed host. DateTimeOffset.Parse with
            # RoundtripKind resolves 'Z'/'+00:00' stamps to true UTC on every
            # edition; garbage still throws (fail closed, as the old cast did).
            if ($ref -is [DateTime]) {
                $refUtc = if ($ref.Kind -eq [DateTimeKind]::Utc) { $ref } else { $ref.ToUniversalTime() }
            } else {
                $refUtc = [DateTimeOffset]::Parse([string]$ref, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).UtcDateTime
            }
            $ageMin = ($now - $refUtc).TotalMinutes
        }
        $pid0 = [int]$t.workerPid
        if ($pid0 -gt 0) {
            $proc = Get-Process -Id $pid0 -ErrorAction SilentlyContinue
            if ($proc) {
                # Pid alive: confirm identity (pid + start time) before trusting it.
                $identityVerified = $false
                $identityUnknown = $false
                if ($t.workerPidStart) {
                    try {
                        # T1158: Kind-independent UTC parse (the [datetime] cast
                        # mislabels 'Z' strings as Local on PS5.1, and the
                        # ToUniversalTime() normalisation then shifts by the host
                        # offset - identity checks fail on a tz-skewed host).
                        if ($t.workerPidStart -is [DateTime]) {
                            $recStart = if ($t.workerPidStart.Kind -eq [DateTimeKind]::Utc) { $t.workerPidStart } else { $t.workerPidStart.ToUniversalTime() }
                        } else {
                            $recStart = [DateTimeOffset]::Parse([string]$t.workerPidStart, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).UtcDateTime
                        }
                        $identityVerified = ([Math]::Abs(($proc.StartTime.ToUniversalTime() - $recStart).TotalSeconds) -lt 2)
                    }
                    catch { $identityUnknown = $true }
                }
                if ($identityVerified) {
                    $held++
                    Write-Journal $harnessDir 'reap-hold' $t.id "worker pid $pid0 alive, identity verified (age $([int]$ageMin)m) - task active"
                    continue
                }
                if ($identityUnknown) {
                    # Recorded start time unparseable (tampered/corrupt state): identity
                    # unknown -> fail safe by holding, never requeue on a guess.
                    $held++
                    Write-Journal $harnessDir 'reap-hold' $t.id "recorded start time unparseable for pid $pid0 - identity unknown, held (fail-safe)"
                    continue
                }
                if (-not $t.workerPidStart) {
                    # Legacy record (no start time): identity cannot be confirmed
                    # while the pid is alive -> fail safe by holding.
                    $held++
                    Write-Journal $harnessDir 'reap-hold' $t.id "pid $pid0 alive but no recorded start time - identity unconfirmable, held (fail-safe)"
                    continue
                }
                $why = "worker pid $pid0 now belongs to a different process (start-time mismatch) - original owner abandoned (pid reuse)"
            }
            else {
                $why = "worker pid $pid0 no longer running (age $([int]$ageMin)m) - ownership conclusively abandoned"
            }
        }
        else {
            if ($ageMin -lt $ThresholdMinutes) {
                $held++
                Write-Journal $harnessDir 'reap-hold' $t.id "no worker pid; age $([int]$ageMin)m < threshold ${ThresholdMinutes}m - held"
                continue
            }
            $why = "no worker pid recorded; age $([int]$ageMin)m >= threshold ${ThresholdMinutes}m - treated as abandoned"
        }
        $reapCandidates += ,@{ task = $t; why = $why }
    }

    # T538 (#705): propagate GH claim-clear/status for all reap candidates BEFORE any
    # local mutation/journal. Fail closed on issue-backed tasks.
    foreach ($cand in @($reapCandidates)) {
        $t = $cand.task
        $why = [string]$cand.why
        if ($script:LocalOnlyClaim) {
            Write-Warning "T538/#705: -LocalOnlyClaim bypass active for reap '$($t.id)' - GitHub propagation SKIPPED."
            Write-LocalOnlyBypassEvent -HarnessDir $harnessDir -Site 'reap' -TaskId ([string]$t.id)
        }
        else {
            $isBacked = Test-IsTaskIssueBacked -ProjectPath $ProjectPath -Task $t
            if ($isBacked) {
                $null = Clear-GitHubIssueClaim -ProjectPath $ProjectPath -Task $t -Agent ([string]$t.assignedAgent) -Reason "reap: $why"
                $null = Set-GitHubIssueStatus -ProjectPath $ProjectPath -Task $t -Status 'Ready' -Agent '' -Note "reap: $why"
            }
        }
    }

    foreach ($cand in @($reapCandidates)) {
        $t = $cand.task
        $why = [string]$cand.why
        # T076 (#168): release worker slot on reap.
        Release-AgentBudgetSlot -HarnessDir $harnessDir -SlotId $t.agentSlot
        # T579 (#513): release duplicate-dispatch guard in-flight entry + slot.
        Release-TaskCompleteGuard -HarnessDir $harnessDir -TaskId $t.id
        $t.agentSlot = $null
        $t.status = 'Ready'
        $t.claimedAt = $null
        $t.workerPid = $null
        $t.workerPidStart = $null
        $t.assignedAgent = $null
        $t.reapedAt = $now.ToString('o')   # T1158: $now is Kind=Utc; 'Z' stamp without host-tz conversion
        $changed = $true
        $reaped += $t.id
        Write-Journal $harnessDir 'reap' $t.id "requeued to Ready: $why"
    }
    if ($changed) { $State.updatedAt = $now.ToString('o'); Write-State $State $harnessDir }   # T1158: Kind=Utc now
    # T076 (#168): reap expired budget leases too.
    $br = Invoke-AgentBudget -Arguments @('-Reap','-StatePath',(Get-AgentBudgetStatePath -HarnessDir $harnessDir))
    if ($reaped.Count) { Write-Output "Reaped (requeued to Ready): $($reaped -join ', ')" } else { Write-Output 'No stale tasks to reap.' }
    Write-Output "Held (active or too young): $held"
}

# ---------------------------------------------------------------- reporting

# Bounded report rendering / archive rotation (T313, issue #355).
# report is the long-term-memory writer: TASKS.md, DELIVERABLES.md and
# PROJECT_STATE.md grow with the board, so an unbounded dump becomes a huge
# context carrier (audit T312: TASKS.md ~140k tokens, DELIVERABLES.md ~55k).
# Each file is rendered as a bounded recent window (newest entries up to a byte
# budget; the header is always kept). Entries that fall out of the window are
# moved VERBATIM into .harness/archive/<FILE>-<nnn>.md - append-only chunks that
# are never rewritten. Rotation is idempotent: a block is archived at most once,
# keyed by its SHA-256 in .harness/archive/index.json, so re-running report with
# nothing new appends nothing and journals nothing. Every rotation journals an
# 'archive' event (file, entries, bytes, archive path) that journal replay
# recognises as journal-only metadata. Nothing is deleted: chunks are exact
# concatenations of the moved blocks and the live file keeps everything not
# moved plus a pointer to the archive.

$script:ReportFileCaps = @{
    TASKS         = 24576   # ~6k tokens
    DELIVERABLES  = 24576   # ~6k tokens
    PROJECT_STATE = 12288   # ~3k tokens (audit T312 D-2 target: <= 12 KB)
}
$script:ArchiveChunkCapBytes = 1048576
$script:ReportPointerReserve = 512
$script:ReportStampPattern = '_Generated: \d{4}-\d{2}-\d{2} \d{2}:\d{2} UTC_'
# T241: the digest line's own timestamp suffix is equally volatile - normalized
# alongside the _Generated stamp so a repeat report stays a true no-op.
$script:DigestStampPattern = ' \| at \d{4}-\d{2}-\d{2} \d{2}:\d{2}(:\d{2})?Z?'

function Get-TextSha256 {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $digest = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)) }
    finally { $sha.Dispose() }
    return (($digest | ForEach-Object { $_.ToString('X2') }) -join '')
}

function Get-TextByteCount {
    param([string]$Text)
    if ($null -eq $Text) { return 0 }
    return [System.Text.Encoding]::UTF8.GetByteCount($Text)
}

function Get-ArchiveDir { param([string]$HarnessDir) return (Join-Path $HarnessDir 'archive') }

function Get-ArchiveIndexPath { param([string]$HarnessDir) return (Join-Path (Get-ArchiveDir $HarnessDir) 'index.json') }

function Read-ArchiveIndex {
    # Dedupe index of already-archived block hashes per rendered file. It is
    # only a cache: a missing/damaged index costs at most a content re-check
    # (Invoke-ArchiveRotation also scans the chunks), never a board change.
    param([string]$HarnessDir)
    $idx = @{}
    $p = Get-ArchiveIndexPath $HarnessDir
    if (Test-Path -LiteralPath $p) {
        try {
            $obj = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($prop in $obj.PSObject.Properties) { $idx[$prop.Name] = @($prop.Value) }
        }
        catch { $idx = @{} }
    }
    return $idx
}

function Write-ArchiveIndex {
    param([string]$HarnessDir, [hashtable]$Index)
    $obj = [ordered]@{}
    foreach ($k in ($Index.Keys | Sort-Object)) { $obj[$k] = @($Index[$k] | Where-Object { $_ }) }
    Set-Content -LiteralPath (Get-ArchiveIndexPath $HarnessDir) -Value ($obj | ConvertTo-Json -Depth 5) -Encoding utf8
}

function Get-ArchiveChunkFiles {
    param([string]$HarnessDir, [string]$BaseName)
    return @(Get-ChildItem -LiteralPath (Get-ArchiveDir $HarnessDir) -Filter "$BaseName-*.md" -File -ErrorAction SilentlyContinue | Sort-Object Name)
}

function Get-ArchiveChunkPath {
    # Latest chunk for a rendered file; rolls to the next number at the chunk cap.
    param([string]$HarnessDir, [string]$BaseName)
    $chunks = @(Get-ArchiveChunkFiles $HarnessDir $BaseName)
    if (-not $chunks.Count) { return (Join-Path (Get-ArchiveDir $HarnessDir) "$BaseName-001.md") }
    $last = $chunks[-1]
    if ($last.Length -ge $script:ArchiveChunkCapBytes) {
        $n = [int]([regex]::Match($last.BaseName, '(\d+)$').Groups[1].Value) + 1
        return (Join-Path (Get-ArchiveDir $HarnessDir) ('{0}-{1:D3}.md' -f $BaseName, $n))
    }
    return $last.FullName
}

function Read-ArchiveText {
    # Concatenated archive content for a rendered file (index-loss healing).
    param([string]$HarnessDir, [string]$BaseName)
    $text = ''
    foreach ($f in @(Get-ArchiveChunkFiles $HarnessDir $BaseName)) {
        $text += (Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8)
    }
    return $text
}

function Invoke-ArchiveRotation {
    # Appends blocks that left the live window to the archive (oldest first).
    # Idempotent: a block whose hash is indexed - or whose exact text already
    # exists in the archive - is skipped, so a repeat report appends nothing.
    # Updates $Index in place; returns $true when the index gained hashes.
    param([string]$HarnessDir, [string]$BaseName, [string[]]$Blocks, [hashtable]$Index)
    if (-not $Blocks.Count) { return $false }
    $known = @{}
    foreach ($h in @($Index[$BaseName])) { if ($h) { $known[[string]$h] = $true } }
    $archiveText = $null
    $chunkPath = $null
    $moved = 0
    $movedBytes = 0
    $newHashes = @()
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    foreach ($b in $Blocks) {
        $h = Get-TextSha256 $b
        if ($known.ContainsKey($h)) { continue }
        if ($null -eq $archiveText) { $archiveText = Read-ArchiveText $HarnessDir $BaseName }
        if ($archiveText.Contains($b)) { $known[$h] = $true; $newHashes += $h; continue }   # index lost/desynced: content already preserved
        if (-not $chunkPath) {
            $dir = Get-ArchiveDir $HarnessDir
            if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            $chunkPath = Get-ArchiveChunkPath -HarnessDir $HarnessDir -BaseName $BaseName
        }
        [System.IO.File]::AppendAllText($chunkPath, $b, $utf8)
        $known[$h] = $true
        $newHashes += $h
        $moved++
        $movedBytes += (Get-TextByteCount $b)
    }
    if ($newHashes.Count) {
        $Index[$BaseName] = @(@($Index[$BaseName] | Where-Object { $_ }) + $newHashes)
    }
    if ($moved) {
        Write-Journal $HarnessDir 'archive' '' ("file=$BaseName entries=$moved bytes=$movedBytes archive='{0}'" -f $chunkPath)
    }
    return ($newHashes.Count -gt 0)
}

function Get-ArchivePointer {
    # One-line pointer to the archive, rendered in the live file at the cut.
    param([string]$HarnessDir, [string]$BaseName, [hashtable]$Index, [string]$Label = 'entries')
    $entries = @($Index[$BaseName] | Where-Object { $_ })
    if (-not $entries.Count) { return $null }
    $bytes = 0
    foreach ($c in @(Get-ArchiveChunkFiles $HarnessDir $BaseName)) { $bytes += $c.Length }
    return "> Older $Label archived under .harness/archive/ ($BaseName-*.md; $($entries.Count) entries, $bytes bytes)."
}

function Select-ReportWindow {
    # Newest contiguous suffix of $Entries that fits the file's byte budget.
    # Returns KeepFrom (index of the first kept entry).
    param([string]$BaseName, [int]$PinnedBytes, [string[]]$Entries)
    $budget = [int]$script:ReportFileCaps[$BaseName] - $PinnedBytes - $script:ReportPointerReserve
    $keepFrom = $Entries.Count
    $used = 0
    for ($i = $Entries.Count - 1; $i -ge 0; $i--) {
        $n = Get-TextByteCount $Entries[$i]
        if (($used + $n) -gt $budget) { break }
        $used += $n
        $keepFrom = $i
    }
    return [pscustomobject]@{ KeepFrom = $keepFrom; Used = $used }
}

function Write-RenderedMemoryFile {
    # Writes only when the content changed. The _Generated stamp and the digest
    # line's timestamp are volatile, so content identical modulo them leaves the
    # file untouched - a repeat report is a true no-op with the same live bytes.
    param([string]$Path, [string]$Content)
    if (Test-Path -LiteralPath $Path) {
        $old = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ($null -eq $old) { $old = '' }
        $a = [regex]::Replace([regex]::Replace($old, $script:ReportStampPattern, '_Generated: <stamp>_'), $script:DigestStampPattern, ' | at <stamp>')
        $b = [regex]::Replace([regex]::Replace($Content, $script:ReportStampPattern, '_Generated: <stamp>_'), $script:DigestStampPattern, ' | at <stamp>')
        if ($a -eq $b) { return $false }
    }
    Set-Content -LiteralPath $Path -Value $Content -Encoding utf8
    return $true
}

function Invoke-T511BoundedReport {
    param([string]$ProjectPath, [int]$KeepCompleted, [int]$KeepMilestones)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $hDir = Join-Path $ProjectPath '.harness'
    $boardPath = Join-Path $hDir 'tasks.json'
    if (-not (Test-Path -LiteralPath $boardPath -PathType Leaf)) { return }
    $board = [System.IO.File]::ReadAllText($boardPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $allTasks = @($board.tasks)
    $done = @($allTasks | Where-Object { $_.status -eq 'Completed' })
    $activeIds = @($allTasks | Where-Object { $_.status -ne 'Completed' } | ForEach-Object { [string]$_.id })
    $doneIds = @($done | ForEach-Object { [string]$_.id })
    $keepDone = @()
    if ($KeepCompleted -gt 0 -and $doneIds.Count -gt 0) {
        $start = [Math]::Max(0, $doneIds.Count - $KeepCompleted)
        for ($j = $start; $j -lt $doneIds.Count; $j++) { $keepDone += $doneIds[$j] }
    }
    $keepIds = @($activeIds + $keepDone)
    $pointer = '> Full history: harness.ps1 list/next/report (canonical .harness/tasks.json); older entries archived under .harness/archive/.'

    $tasksPath = Join-Path $hDir 'TASKS.md'
    if (Test-Path -LiteralPath $tasksPath -PathType Leaf) {
        $raw = ([System.IO.File]::ReadAllText($tasksPath, [System.Text.Encoding]::UTF8) -replace "`r`n", "`n")
        $lines = @($raw -split "`n")
        $out = New-Object System.Text.StringBuilder
        $inSection = $false
        $sectionKeep = $true
        foreach ($line in $lines) {
            if ($line -match '^> Full history: harness\.ps1 list/next/report' -or $line -match '^> Bounded view: ') { continue }
            if ($line -match '^_Generated: ') {
                [void]$out.AppendLine($pointer)
                [void]$out.AppendLine("> Bounded view: all active plus last $KeepCompleted of $($doneIds.Count) completed.")
                [void]$out.AppendLine('')
            }
            if ($line -match '^\| ([A-Za-z0-9][A-Za-z0-9._-]*) \|') {
                $rid = $Matches[1]
                if ($keepIds -contains $rid) { [void]$out.AppendLine($line) }
                continue
            }
            if ($line -match '^## ([A-Za-z0-9][A-Za-z0-9._-]*) - ') {
                $sid = $Matches[1]
                $sectionKeep = ($keepIds -contains $sid)
                $inSection = $true
            }
            if (-not $inSection -or $sectionKeep) { [void]$out.AppendLine($line) }
        }
        $newText = $out.ToString()
        if (-not $newText.Contains('harness.ps1 list/next/report')) {
            $newText = ("$pointer`n" + $newText)
        }
        if (($newText -replace "`r`n", "`n") -ne $raw) {
            [System.IO.File]::WriteAllText($tasksPath, $newText, $utf8NoBom)
        }
    }

    $delivPath = Join-Path $hDir 'DELIVERABLES.md'
    if (Test-Path -LiteralPath $delivPath -PathType Leaf) {
        $raw = ([System.IO.File]::ReadAllText($delivPath, [System.Text.Encoding]::UTF8) -replace "`r`n", "`n")
        $lines = @($raw -split "`n")
        $out = New-Object System.Text.StringBuilder
        $blockKeep = $true
        foreach ($line in $lines) {
            if ($line -match '^> Full history: harness\.ps1 list/next/report' -or $line -match '^> Bounded view: ') { continue }
            if ($line -match '^_Generated: ') {
                [void]$out.AppendLine($pointer)
                [void]$out.AppendLine("> Bounded view: last $KeepCompleted of $($doneIds.Count) verified deliverables.")
                [void]$out.AppendLine('')
            }
            if ($line -match '^## ([A-Za-z0-9][A-Za-z0-9._-]*) - ') {
                $blockKeep = ($keepDone -contains $Matches[1])
            }
            elseif ($line -match '^## Outstanding work') { $blockKeep = $true }
            if ($blockKeep) { [void]$out.AppendLine($line) }
        }
        if (-not $out.ToString().Contains('harness.ps1 list/next/report')) {
            $newText = ("$pointer`n" + $out.ToString())
        }
        else { $newText = $out.ToString() }
        if (($newText -replace "`r`n", "`n") -ne $raw) {
            [System.IO.File]::WriteAllText($delivPath, $newText, $utf8NoBom)
        }
    }

    $statePath = Join-Path $hDir 'PROJECT_STATE.md'
    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
        $raw = ([System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8) -replace "`r`n", "`n")
        $lines = @($raw -split "`n")
        $out = New-Object System.Text.StringBuilder
        $inMilestones = $false
        $milestones = @()
        $milestoneIdx = @()
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $line = $lines[$i]
            if ($line -match '^## Completed milestones') { $inMilestones = $true }
            elseif ($inMilestones -and $line -match '^## ') { $inMilestones = $false }
            if ($inMilestones -and $line -match '^- \*\*([A-Za-z0-9][A-Za-z0-9._-]*)\*\*') {
                $milestones += $line
                $milestoneIdx += $i
            }
        }
        # T580 (#764): the omission pointer is derived from the same kept window as
        # $keepStart (omitted = milestone universe - kept live milestone lines).
        # Universe = max(board completed, live lines + omitted already recorded by
        # a previous bounded pass), so live-file/board count drift cannot over- or
        # under-report and a repeat standalone pass stays byte-stable.
        $keptCount = if ($KeepMilestones -ge 0) { [Math]::Min($milestones.Count, $KeepMilestones) } else { $milestones.Count }
        $keepStart = $milestones.Count - $keptCount
        $prevOmitted = 0; $prevTotal = 0
        foreach ($ml in $lines) {
            $pm = [regex]::Match($ml, '^> (\d+) older completed milestones omitted \(of (\d+)\)')
            if ($pm.Success) { $prevOmitted = [int]$pm.Groups[1].Value; $prevTotal = [int]$pm.Groups[2].Value; break }
        }
        $milestoneUniverse = [Math]::Max($doneIds.Count, [Math]::Max($milestones.Count + $prevOmitted, $prevTotal))
        $dropped = if ($KeepMilestones -ge 0) { [Math]::Max(0, $milestoneUniverse - $keptCount) } else { 0 }
        $ptrLine = "> $dropped older completed milestones omitted (of $milestoneUniverse); full history: harness.ps1 list/next/report; older milestones in .harness/archive/milestones-<year>.md and .harness/archive/PROJECT_STATE-*.md."
        $inMilestones = $false
        $droppedBlocks = @()
        $skipPointerBlank = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $line = $lines[$i]
            if ($line -match '^## Completed milestones') {
                $inMilestones = $true
                [void]$out.AppendLine($line)
                if ($dropped -gt 0) {
                    [void]$out.AppendLine($ptrLine)
                    [void]$out.AppendLine('')
                }
                continue
            }
            if ($line -match '^> \d+ older completed milestones omitted') { $skipPointerBlank = $true; continue }
            # T580 (#764): drop the blank line that followed a stripped pointer so a
            # repeat standalone pass re-inserts the identical block (byte-stable).
            if ($skipPointerBlank) {
                $skipPointerBlank = $false
                if ($line -eq '') { continue }
            }
            if ($inMilestones -and $line -match '^## ') { $inMilestones = $false }
            if ($inMilestones -and $milestoneIdx -contains $i) {
                $mi = [Array]::IndexOf($milestoneIdx, $i)
                if ($mi -lt $keepStart) {
                    $droppedBlocks += ($line + [Environment]::NewLine)
                    continue
                }
            }
            # T580 (#764): the split sentinel after the final newline must not be
            # re-appended as a blank line (trailing newlines otherwise grow per pass).
            if ($i -eq ($lines.Count - 1) -and $line -eq '') { continue }
            [void]$out.AppendLine($line)
        }
        if ($droppedBlocks.Count -gt 0) {
            $archiveIndexPS = Read-ArchiveIndex $hDir
            $psChanged = Invoke-ArchiveRotation -HarnessDir $hDir -BaseName 'PROJECT_STATE' -Blocks $droppedBlocks -Index $archiveIndexPS
            if ($psChanged) { Write-ArchiveIndex $hDir $archiveIndexPS }
        }
        if (-not $raw.Contains('harness.ps1 list/next/report')) {
            $newText = ("$pointer`n" + $out.ToString())
        }
        else { $newText = $out.ToString() }
        if (($newText -replace "`r`n", "`n") -ne $raw) {
            [System.IO.File]::WriteAllText($statePath, $newText, $utf8NoBom)
        }
    }
}


function Update-Report {
    param([string]$ProjectPath, [int]$KeepCompleted = 20, [int]$KeepMilestones = 20)
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $projectRoot = (Get-Item $ProjectPath).FullName
    $State = Read-State $harnessDir
    Sync-Statuses -State $State -HarnessDir $harnessDir | Out-Null
    $State = Read-State $harnessDir
    $tasks = @($State.tasks | ForEach-Object { [pscustomobject]@{ k = [string]$_.id; t = $_ } } | Sort-Object k | ForEach-Object { $_.t })
    $now = (Get-UtcNowStamp -Format 'yyyy-MM-dd HH:mm') + ' UTC'
    # T241 (issue #333): PROJECT_STATE renders the SAME script-derived digest line
    # as the `digest` verb - counts and claimed-by ownership are never hand-typed.
    $digestLine = Format-DigestLine (Get-DigestRecord -State $State -Timestamp $now)
    $leaf = Split-Path $projectRoot -Leaf
    $done = @($tasks | Where-Object { $_.status -eq 'Completed' })
    $notDone = @($tasks | Where-Object { $_.status -ne 'Completed' })
    $archiveIndex = Read-ArchiveIndex $harnessDir
    $indexChanged = $false

    # ---- TASKS.md (engine-rendered): one entry per task = board row + detail
    # section, so the whole rendered board (not just the sections) is preserved
    # in the archive when the window moves.
    $tasksPre = [System.Text.StringBuilder]::new()
    [void]$tasksPre.AppendLine("<!-- engine-rendered by harness.ps1 report; do not edit by hand -->")
    [void]$tasksPre.AppendLine("# Tasks - $leaf")
    [void]$tasksPre.AppendLine("")
    [void]$tasksPre.AppendLine("_Generated: ${now}_")
    [void]$tasksPre.AppendLine("")
    [void]$tasksPre.AppendLine("| ID | Status | Agent | Prio | Attempts | Deps | Title |")
    [void]$tasksPre.AppendLine("|----|--------|-------|------|----------|------|-------|")
    $taskRows = @()
    $taskSections = @()
    $taskBlocks = @()
    foreach ($t in $tasks) {
        $row = "| $($t.id) | $($t.status) | $($t.agent) | $($t.priority) | $($t.attempts)/$($t.maxAttempts) | $(@($t.deps) -join ', ') | $($t.title) |"
        $sec = [System.Text.StringBuilder]::new()
        [void]$sec.AppendLine("## $($t.id) - $($t.title)")
        [void]$sec.AppendLine("- **Status:** $($t.status)  |  **Agent:** $($t.agent)  |  **Priority:** $($t.priority)  |  **Attempts:** $($t.attempts)/$($t.maxAttempts)")
        if ($t.description) { [void]$sec.AppendLine("- **Description:** $($t.description)") }
        if ($t.outcome) { [void]$sec.AppendLine("- **Expected outcome:** $($t.outcome)") }
        if ($t.accept) { [void]$sec.AppendLine("- **Acceptance criteria:** $($t.accept)") }
        if (@($t.files).Count) { [void]$sec.AppendLine("- **Files:** $(@($t.files) -join ', ')") }
        if (@($t.verification).Count) {
            [void]$sec.AppendLine("- **Verification:**")
            foreach ($v in @($t.verification)) {
                [void]$sec.AppendLine("  - stage $($v.stage): **$($v.result)**$(if ($v.note) { " - $($v.note)" })$(if ($v.evidence) { " [evidence: $($v.evidence)]" })")
            }
        }
        if ($t.blockReason) { [void]$sec.AppendLine("- **Block reason:** $($t.blockReason)") }
        if ($t.failureReason) { [void]$sec.AppendLine("- **Failure:** $($t.failureReason)$(if ($t.rootCause) { " - root cause: $($t.rootCause)" })") }
        [void]$sec.AppendLine("")
        $taskRows += $row
        $taskSections += $sec.ToString()
        $taskBlocks += ($row + [Environment]::NewLine + $sec.ToString())
    }
    $winTasks = Select-ReportWindow -BaseName 'TASKS' -PinnedBytes (Get-TextByteCount $tasksPre.ToString()) -Entries $taskBlocks
    $olderTasks = @()
    for ($i = 0; $i -lt $winTasks.KeepFrom; $i++) { $olderTasks += $taskBlocks[$i] }
    if (Invoke-ArchiveRotation -HarnessDir $harnessDir -BaseName 'TASKS' -Blocks $olderTasks -Index $archiveIndex) { $indexChanged = $true }
    $tasksPtr = Get-ArchivePointer -HarnessDir $harnessDir -BaseName 'TASKS' -Index $archiveIndex
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append($tasksPre.ToString())
    if ($tasksPtr) { [void]$sb.AppendLine($tasksPtr); [void]$sb.AppendLine("") }
    for ($i = $winTasks.KeepFrom; $i -lt $taskRows.Count; $i++) { [void]$sb.AppendLine($taskRows[$i]) }
    [void]$sb.AppendLine("")
    for ($i = $winTasks.KeepFrom; $i -lt $taskSections.Count; $i++) { [void]$sb.Append($taskSections[$i]) }
    Write-RenderedMemoryFile -Path (Join-Path $projectRoot '.harness\TASKS.md') -Content $sb.ToString()

    # ---- PROJECT_STATE.md (PROJECT.md brief + engine status): the milestone
    # history rotates; the brief and current-status sections stay.
    $brief = ''
    $briefPath = Join-Path $projectRoot '.harness\PROJECT.md'
    if (Test-Path $briefPath) { $brief = (Get-Content $briefPath -Raw -Encoding UTF8).Trim() }
    $active = @($tasks | Where-Object { $_.status -in @('Assigned', 'InProgress', 'AwaitingVerification') })
    $blockers = @($tasks | Where-Object { $_.status -in @('Blocked', 'Failed') })
    $statePre = [System.Text.StringBuilder]::new()
    [void]$statePre.AppendLine("<!-- engine-rendered sections by harness.ps1 report; project brief from .harness/PROJECT.md -->")
    [void]$statePre.AppendLine("# Project State - $leaf")
    [void]$statePre.AppendLine("")
    if ($brief) { [void]$statePre.AppendLine($brief); [void]$statePre.AppendLine("") }
    [void]$statePre.AppendLine("## Status snapshot")
    [void]$statePre.AppendLine("")
    [void]$statePre.AppendLine("_Generated: ${now}_")
    [void]$statePre.AppendLine("")
    [void]$statePre.AppendLine($digestLine)
    [void]$statePre.AppendLine("Local-only bypasses (-LocalOnlyClaim): $(Get-LocalOnlyBypassCount -HarnessDir $harnessDir)")
    [void]$statePre.AppendLine("")
    [void]$statePre.AppendLine("## Active work")
    [void]$statePre.AppendLine("")
    if ($active.Count) { foreach ($t in $active) { [void]$statePre.AppendLine("- **$($t.id)** $($t.title) - $($t.status) ($($t.agent))" ) } }
    else { [void]$statePre.AppendLine("- (none)") }
    [void]$statePre.AppendLine("")
    [void]$statePre.AppendLine("## Blockers / failures")
    [void]$statePre.AppendLine("")
    if ($blockers.Count) { foreach ($t in $blockers) { [void]$statePre.AppendLine("- **$($t.id)** $($t.title) - $($t.status): $(if ($t.blockReason) { $t.blockReason } else { $t.failureReason })" ) } }
    else { [void]$statePre.AppendLine("- (none)") }
    [void]$statePre.AppendLine("")
    [void]$statePre.AppendLine("## Completed milestones")
    [void]$statePre.AppendLine("")
    $milestoneEntries = @()
    foreach ($t in $done) {
        $line = "- **$($t.id)** $($t.title)"
        if (@($t.deliverables).Count) { $line += " - deliverables: $(@($t.deliverables) -join ', ')" }
        $milestoneEntries += ($line + [Environment]::NewLine)
    }
    $winState = Select-ReportWindow -BaseName 'PROJECT_STATE' -PinnedBytes (Get-TextByteCount $statePre.ToString()) -Entries $milestoneEntries
    # T557 (#739): compose byte-cap window with count-cap (last K milestones).
    # The stricter (larger keepFrom) wins; overflow is archived (never dropped).
    $stateKeepFrom = $winState.KeepFrom
    if ($KeepMilestones -ge 0 -and $milestoneEntries.Count -gt $KeepMilestones) {
        $countKeepFrom = $milestoneEntries.Count - $KeepMilestones
        if ($countKeepFrom -gt $stateKeepFrom) { $stateKeepFrom = $countKeepFrom }
    }
    $olderState = @()
    for ($i = 0; $i -lt $stateKeepFrom; $i++) { $olderState += $milestoneEntries[$i] }
    if (Invoke-ArchiveRotation -HarnessDir $harnessDir -BaseName 'PROJECT_STATE' -Blocks $olderState -Index $archiveIndex) { $indexChanged = $true }
    $statePtr = Get-ArchivePointer -HarnessDir $harnessDir -BaseName 'PROJECT_STATE' -Index $archiveIndex -Label 'milestones'
    $sb2 = [System.Text.StringBuilder]::new()
    [void]$sb2.Append($statePre.ToString())
    if ($statePtr) { [void]$sb2.AppendLine($statePtr); [void]$sb2.AppendLine("") }
    for ($i = $stateKeepFrom; $i -lt $milestoneEntries.Count; $i++) { [void]$sb2.Append($milestoneEntries[$i]) }
    if (-not $done.Count) { [void]$sb2.AppendLine("- (none yet)") }
    Write-RenderedMemoryFile -Path (Join-Path $projectRoot '.harness\PROJECT_STATE.md') -Content $sb2.ToString()

    # ---- DELIVERABLES.md (engine-rendered): verified deliverable entries rotate;
    # the outstanding-work list stays (it is current state, not history).
    $delivPre = [System.Text.StringBuilder]::new()
    [void]$delivPre.AppendLine("<!-- engine-rendered by harness.ps1 report; do not edit by hand -->")
    [void]$delivPre.AppendLine("# Deliverables - $leaf")
    [void]$delivPre.AppendLine("")
    [void]$delivPre.AppendLine("_Generated: ${now}_")
    [void]$delivPre.AppendLine("")
    $delivEntries = @()
    foreach ($t in $done) {
        $eb = [System.Text.StringBuilder]::new()
        [void]$eb.AppendLine("## $($t.id) - $($t.title)  [Verified]")
        [void]$eb.AppendLine("- **What/why:** $($t.description)")
        [void]$eb.AppendLine("- **Files:** $(@($t.files) -join ', ')")
        [void]$eb.AppendLine("- **Verification:** $(@($t.verification | ForEach-Object { "stage $($_.stage)=$($_.result)" }) -join ', ')")
        $ev = @($t.verification | Where-Object { $_.evidence } | ForEach-Object { $_.evidence }) -join ', '
        if (-not $ev) { $ev = '(inline results in TASKS.md)' }
        [void]$eb.AppendLine("- **Evidence:** $ev")
        [void]$eb.AppendLine("")
        $delivEntries += $eb.ToString()
    }
    $delivPost = [System.Text.StringBuilder]::new()
    [void]$delivPost.AppendLine("## Outstanding work")
    [void]$delivPost.AppendLine("")
    if ($notDone.Count) { foreach ($t in $notDone) { [void]$delivPost.AppendLine("- **$($t.id)** $($t.title) - $($t.status)") } }
    else { [void]$delivPost.AppendLine("- (none)") }
    $pinnedDeliv = (Get-TextByteCount $delivPre.ToString()) + (Get-TextByteCount $delivPost.ToString())
    $winDeliv = Select-ReportWindow -BaseName 'DELIVERABLES' -PinnedBytes $pinnedDeliv -Entries $delivEntries
    # T557 (#739): compose byte-cap window with count-cap (last N completed).
    $delivKeepFrom = $winDeliv.KeepFrom
    if ($KeepCompleted -ge 0 -and $delivEntries.Count -gt $KeepCompleted) {
        $countKeepFrom = $delivEntries.Count - $KeepCompleted
        if ($countKeepFrom -gt $delivKeepFrom) { $delivKeepFrom = $countKeepFrom }
    }
    $olderDeliv = @()
    for ($i = 0; $i -lt $delivKeepFrom; $i++) { $olderDeliv += $delivEntries[$i] }
    if (Invoke-ArchiveRotation -HarnessDir $harnessDir -BaseName 'DELIVERABLES' -Blocks $olderDeliv -Index $archiveIndex) { $indexChanged = $true }
    $delivPtr = Get-ArchivePointer -HarnessDir $harnessDir -BaseName 'DELIVERABLES' -Index $archiveIndex -Label 'deliverables'
    $sb3 = [System.Text.StringBuilder]::new()
    [void]$sb3.Append($delivPre.ToString())
    if ($delivPtr) { [void]$sb3.AppendLine($delivPtr); [void]$sb3.AppendLine("") }
    for ($i = $delivKeepFrom; $i -lt $delivEntries.Count; $i++) { [void]$sb3.Append($delivEntries[$i]) }
    [void]$sb3.Append($delivPost.ToString())
    Write-RenderedMemoryFile -Path (Join-Path $projectRoot '.harness\DELIVERABLES.md') -Content $sb3.ToString()

    if ($indexChanged) { Write-ArchiveIndex $harnessDir $archiveIndex }
    Write-Journal $harnessDir 'report' '' 'rendered TASKS.md, PROJECT_STATE.md, DELIVERABLES.md'
    # T557 (#739): bounded rendering (active + last N completed; last K milestones)
    # now lives in the canonical engine's report path.
    Invoke-T511BoundedReport -ProjectPath $projectRoot -KeepCompleted $KeepCompleted -KeepMilestones $KeepMilestones
    Write-Output "Report rendered: .harness\TASKS.md, PROJECT_STATE.md, DELIVERABLES.md"
}

# ---------------------------------------------------------------- T317 (issue #373): read-only SQLite state index

# ---------------------------------------------------------------- T317/#373 + T325/#389: SQLite state mirror
# Phase 1 (T317): state-index/migrate build a SQLite projection from the legacy
# files. Phase 2 (T325/#389): once .harness\state.db exists, EVERY harness
# mutation dual-writes it through state_index.py under a SHA-256 hash guard.
# tasks.json + journal.jsonl remain AUTHORITATIVE for every reader: the mirror is
# synced after each legacy write, re-validated against the legacy files, and any
# divergence fails the command closed (exit non-zero, no partial mirror write).
$script:PythonCommand = $null
$script:PythonCommandResolved = $false
function Get-PythonCommand {
    if ($script:PythonCommandResolved) { return $script:PythonCommand }
    $script:PythonCommandResolved = $true
    foreach ($cand in @('python', 'python3', 'py')) {
        if (Get-Command $cand -ErrorAction SilentlyContinue) { $script:PythonCommand = $cand; break }
    }
    return $script:PythonCommand
}

function Get-StateDbPath { param([string]$HarnessDir) return (Join-Path $HarnessDir 'state.db') }

function Test-StateMirrorActive {
    # Dual-write is opt-in per board: it runs only when .harness\state.db exists.
    # If it exists but python is gone the mirror cannot be maintained - fail closed
    # rather than silently let it go stale (the legacy files stay authoritative).
    param([string]$HarnessDir)
    if (-not (Test-Path -LiteralPath (Get-StateDbPath $HarnessDir))) { return $false }
    if (-not (Get-PythonCommand)) {
        throw "state.db exists but python is unavailable: the SQLite dual-write mirror cannot be maintained. Install Python 3, or archive/remove .harness\state.db (tasks.json + journal.jsonl stay authoritative; rebuild later with: harness.ps1 migrate -Force)."
    }
    return $true
}

function Get-LegacyFileHashes {
    param([string]$HarnessDir)
    $t = Join-Path $HarnessDir 'tasks.json'
    $j = Join-Path $HarnessDir 'journal.jsonl'
    return [pscustomobject]@{
        Tasks   = $(if (Test-Path -LiteralPath $t) { (Get-FileHash -LiteralPath $t -Algorithm SHA256).Hash.ToLowerInvariant() } else { $null })
        Journal = $(if (Test-Path -LiteralPath $j) { (Get-FileHash -LiteralPath $j -Algorithm SHA256).Hash.ToLowerInvariant() } else { $null })
    }
}

function Invoke-StateIndexScript {
    # Runs state_index.py for this board and returns { Exit; Out; Err }. stderr is
    # redirected through a file so PS 5.1 native-command error records can never
    # pollute the success stream (file redirection is byte-transparent).
    param([string]$HarnessDir, [string[]]$ScriptArgs)
    $python = Get-PythonCommand
    if (-not $python) { throw 'python not found on PATH (required for the SQLite state mirror)' }
    $scriptPath = Get-StateIndexScriptPath
    if (-not (Test-Path -LiteralPath $scriptPath)) { throw "state_index.py not found: $scriptPath" }
    $projectPath = Split-Path -Parent (Resolve-Path -LiteralPath $HarnessDir).Path
    $errFile = Join-Path ([System.IO.Path]::GetTempPath()) ("harness-state-$PID-" + [Guid]::NewGuid().ToString('N').Substring(0, 8) + '.err')
    try {
        $allArgs = @($scriptPath, '--project', $projectPath, '--engine-version', $script:EngineVersion) + $ScriptArgs
        # PS 5.1 turns native stderr into error records; under the caller's
        # 'Stop' preference they would become terminating before $LASTEXITCODE
        # is read. Keep the redirection non-terminating: the exit code and the
        # captured stderr carry the real outcome.
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $out = & $python @allArgs 2>$errFile }
        finally { $ErrorActionPreference = $prevEap }
        $exit = [int]$LASTEXITCODE
        $err = if (Test-Path -LiteralPath $errFile) { Get-Content -LiteralPath $errFile -Raw } else { '' }
        return [pscustomobject]@{ Exit = $exit; Out = ($out | Out-String); Err = $(if ($null -eq $err) { '' } else { $err }) }
    }
    finally {
        Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
    }
}

function Assert-StateMirrorGuard {
    # Pre-command fail-closed guard: the mirror must still match the legacy files
    # BEFORE any mutation happens, so a refused command writes nothing at all.
    param([string]$HarnessDir)
    if (-not (Test-StateMirrorActive -HarnessDir $HarnessDir)) { return }
    if (-not (Test-Path -LiteralPath (Join-Path $HarnessDir 'tasks.json'))) { return }
    $res = Invoke-StateIndexScript -HarnessDir $HarnessDir -ScriptArgs @('--mode', 'guard')
    if ($res.Exit -eq 0) { return }
    if ($res.Exit -eq 2) { return }   # unreadable legacy: the engine's own fail-closed/repair path owns it
    throw "State mirror guard refused (exit $($res.Exit)): $($res.Err.Trim()) Nothing was written. Recover with: harness.ps1 migrate -Force (legacy files are authoritative), or repair .harness\state.db."
}

function Sync-StateMirror {
    # Dual-writes the legacy write that just happened into .harness\state.db.
    # -ExpectTasks/-ExpectJournal are the SHA-256 of the files BEFORE that legacy
    # write: the mirror refuses (exit 3) when its stored hashes differ, i.e. the
    # legacy files changed behind the mirror. -Rebase discards mirror content and
    # reimports the authoritative legacy state (used after a journal rebuild).
    param([string]$HarnessDir, [string]$ExpectTasks, [string]$ExpectJournal, [switch]$Rebase, [switch]$Evidence)
    if (-not (Test-StateMirrorActive -HarnessDir $HarnessDir)) { return }
    if (-not (Test-Path -LiteralPath (Join-Path $HarnessDir 'tasks.json'))) { return }
    $a = @('--mode', 'sync')
    if ($Rebase) { $a += '--rebase' }
    else {
        if ($ExpectTasks) { $a += @('--expect-tasks-sha256', $ExpectTasks) }
        if ($ExpectJournal) { $a += @('--expect-journal-sha256', $ExpectJournal) }
    }
    if ($Evidence) { $a += '--evidence' }
    $res = Invoke-StateIndexScript -HarnessDir $HarnessDir -ScriptArgs $a
    if ($res.Exit -ne 0) {
        throw "State mirror sync failed (exit $($res.Exit)): $($res.Err.Trim()) The legacy write is authoritative and stays; .harness\state.db was left unchanged (no partial mirror). Recover with: harness.ps1 migrate -Force."
    }
}

function Get-StateIndexScriptPath {
    return (Join-Path $PSScriptRoot 'state_index.py')
}

function Invoke-StateIndex {
    param(
        [string]$ProjectPath,
        [switch]$Check,
        [switch]$Force,
        [switch]$Keep,
        [switch]$Json,
        [switch]$Mirror,
        [switch]$VerifyMirror
    )
    $harnessDir = Resolve-HarnessDir $ProjectPath
    $pyArgs = @()
    if ($VerifyMirror) { $pyArgs += @('--mode', 'guard') }
    elseif ($Check) { $pyArgs += @('--mode', 'check') }
    else { $pyArgs += @('--mode', 'build') }
    if ($Mirror -and -not $VerifyMirror) { $pyArgs += @('--output', (Join-Path $harnessDir 'state.db')) }
    if ($Force) { $pyArgs += '--force' }
    if ($Keep) { $pyArgs += '--keep' }
    if ($Json) { $pyArgs += '--json' }
    $res = Invoke-StateIndexScript -HarnessDir $harnessDir -ScriptArgs $pyArgs
    if ($res.Out) { Write-Output $res.Out.TrimEnd() }
    if ($res.Err) { [Console]::Error.Write($res.Err) }
    if ($res.Exit -ne 0) {
        $global:LASTEXITCODE = $res.Exit
        exit $res.Exit
    }
}

function Compress-Board {
    # T458 (issue #586; ported from PR #298): archive older Completed task
    # records out of tasks.json into .harness\tasks-archive.json, leaving a
    # dependency-safe stub (id + status Completed + title + attempts/priority/
    # maxAttempts, empty schema arrays) so Pending/Ready tasks depending on them
    # still promote and the rendered report keeps one row per task. Non-Completed
    # records are never touched. Journal-derived recovery recognises the
    # 'compact' event but does NOT re-apply it (full records come back from
    # replay), so compaction is a size optimisation, never data loss.
    param([string]$ProjectPath, [int]$KeepRecent = 20)
    if ($KeepRecent -lt 0) { throw '-Keep must be >= 0 (number of recent Completed records to keep)' }
    $harnessDir = Resolve-HarnessDir $ProjectPath
    Assert-HarnessOwnerForMutation -HarnessDir $harnessDir -Operation 'compact'
    # T361 (issue #442): board-wide mutation - refuse a project-local board
    # carrying canonical harness task ids.
    Assert-TaskScopeBoard -ProjectPath $ProjectPath
    $State = Read-State $harnessDir
    $done = @($State.tasks | Where-Object { $_.status -eq 'Completed' -and -not $_.archived })
    if ($done.Count -le $KeepRecent) {
        Write-Output "Nothing to compact: $($done.Count) completed task(s) on the board, keeping $KeepRecent."
        return
    }
    # T1231 (#1360): rank victims by COMPLETION TIME, not board (id) order - the
    # help/README promise "N most recent" kept. A Completed task's `updatedAt` is
    # its completion stamp (Set-TaskStatus writes it on the 'complete' transition).
    # Missing/unparseable stamps sort oldest-first so they archive before dated
    # records; Sort-Object is stable, so equal/absent stamps keep deterministic
    # board order as the tie-break. Victims stay oldest-completed first in the
    # archive; the $KeepRecent most-recent-completed stay full on the board.
    $ranked = @($done | Sort-Object -Property @{
        Expression = {
            $at = [DateTimeOffset]::MinValue
            if ($_.updatedAt -and [DateTimeOffset]::TryParse([string]$_.updatedAt,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$at)) { return $at }
            [DateTimeOffset]::MinValue
        }
    })
    $victims = @($ranked[0..($ranked.Count - $KeepRecent - 1)])
    $victimIds = @{}
    foreach ($v in $victims) { $victimIds[[string]$v.id] = $true }

    # Merge into the archive by id (idempotent: a re-run never duplicates records).
    $archivePath = Join-Path $harnessDir 'tasks-archive.json'
    $archive = @()
    if (Test-Path $archivePath) {
        try { $archive = @(Get-Content $archivePath -Raw -Encoding UTF8 | ConvertFrom-Json) }
        catch { throw "tasks-archive.json is unreadable; refusing to compact ($($_.Exception.Message)). Restore or remove it first." }
    }
    $known = @{}
    foreach ($a in $archive) { $known[[string]$a.id] = $true }
    foreach ($v in $victims) {
        if (-not $known.ContainsKey([string]$v.id)) { $archive += $v; $known[[string]$v.id] = $true }
    }
    # Archive first, then the board: a crash in between leaves the archive a
    # superset, and the next compact run is idempotent. Atomic rename (temp+Move).
    # T1231 (#1360): try/catch cleanup mirrors Write-State - a failed write never
    # leaves the .tmp-<pid> orphan behind; stale orphans are GC'd by
    # Remove-OrphanTmpState (extended to tasks-archive.json.tmp-* in T1231).
    $tmp = "$archivePath.tmp-$PID"
    try {
        Set-Content -Path $tmp -Value (ConvertTo-Json -InputObject @($archive) -Depth 25) -Encoding utf8 -ErrorAction Stop
        Move-Item -Path $tmp -Destination $archivePath -Force -ErrorAction Stop
    }
    catch {
        Remove-Item -Path $tmp -Force -ErrorAction SilentlyContinue
        throw "tasks-archive.json atomic write failed: $($_.Exception.Message)"
    }

    foreach ($t in $State.tasks) {
        if (-not $victimIds.ContainsKey([string]$t.id)) { continue }
        # Schema-valid stub: required fields stay present (deps/files/verify/
        # verification/deliverables as empty arrays) so the board validates and
        # dependent tasks still see status Completed. Full record is archived.
        $stub = [ordered]@{
            id = $t.id; status = 'Completed'; title = $t.title
            attempts = $t.attempts; priority = $t.priority; maxAttempts = $t.maxAttempts
            deps = @(); files = @(); verify = @(); verification = @(); deliverables = @()
            archived = $true
        }
        if ($t.updatedAt) { $stub['updatedAt'] = $t.updatedAt }
        foreach ($k in @($t.Keys)) { $t.Remove($k) }
        foreach ($k in $stub.Keys) { $t[$k] = $stub[$k] }
    }
    # P008 (issue #5): journal-first ordering (see Sync-Statuses).
    Write-Journal $harnessDir 'compact' '' "archived $($victims.Count) completed task record(s) to tasks-archive.json (kept $KeepRecent recent)"
    Write-State $State $harnessDir
    Write-Output "Compacted: archived $($victims.Count) completed task(s) to tasks-archive.json; the board keeps $KeepRecent recent completed record(s) plus stubs."
}

# ---------------------------------------------------------------- dispatcher

# T980 (issue #945): fail closed BEFORE the lock dir is touched or any board
# mutation runs when -Project resolves to a linked git worktree (its .harness
# is a stale mirror that would silently split board state). Read-only verbs and
# `owner -Action status` stay allowed; -AllowLinkedWorktree is the explicit escape.
if (Test-HarnessBoardMutatingCommand -CommandName $Command -OwnerAction $Action -CheckMode:$Check -VerifyMirrorMode:$VerifyMirror) {
    Assert-LinkedWorktreeWriteAllowed -ProjectPath $Project -Operation $Command
}

# D1 fix: serialise ALL writers through the single-writer lock (every command can
# mutate state, including list/next/report via Sync-Statuses). Read of the lock
# target dir happens first; init creates .harness if absent.
$harnessDirLock = Resolve-HarnessDir $Project
New-Item -ItemType Directory -Force -Path $harnessDirLock | Out-Null
Enter-HarnessLock -HarnessDir $harnessDirLock
Remove-OrphanTmpState -HarnessDir $harnessDirLock
$unknownCommand = $false
try {
    # T325/#389: fail closed BEFORE any mutation when the SQLite mirror diverged
    if ($Command -notin @('migrate', 'state-index', 'update')) {
        Assert-StateMirrorGuard -HarnessDir $harnessDirLock
    }
    # T458 (#586): -Keep is the compact count; fail closed when passed to another verb
    # (migrate/state-index preserve the temp db via -KeepTemp).
    if ($Command -ne 'compact' -and $PSBoundParameters.ContainsKey('Keep')) {
        throw "-Keep is only valid for 'compact' (recent Completed records to keep). migrate/state-index use -KeepTemp to keep the temp db."
    }
    switch ($Command) {
        'init'       { Init-Harness -ProjectPath $Project -MaxParallel $MaxParallel }
        'owner'      { Invoke-OwnerCommand -ProjectPath $Project }
        'add'        { Add-Task -ProjectPath $Project }
        'sync'       {
            # T1192/D4 (issue #1208): owner-lease guard - 'sync' mutates board
            # state (Pending -> Ready promotions are journalled; -SyncIssues also
            # creates/links tracker issues). Guard at the dispatcher so the read
            # paths that call the sync helpers directly stay untouched.
            Assert-HarnessOwnerForMutation -HarnessDir $harnessDirLock -Operation 'sync'
            if ($SyncIssues) { Sync-Issues -ProjectPath $Project }
            else { Sync-Only -ProjectPath $Project; Write-Output 'Statuses synced.' }
        }
        'sync-from-github' {
            # T1192/D4 (issue #1208): identity guard for the EXPLICIT board
            # reconciliation verb. T1376 (#1376): board-GLOBAL verb - presence
            # registration plus the cooperative cross-session lock (mutually
            # exclusive; a second live session fails closed BOARD-GLOBAL-BUSY).
            Assert-HarnessOwnerForMutation -HarnessDir $harnessDirLock -Operation 'sync-from-github'
            $globalLock = Enter-BoardGlobalLock -HarnessDir $harnessDirLock -Operation 'sync-from-github' -SessionID $script:CallerSessionID
            try { Sync-FromGitHub -ProjectPath $Project } finally { Release-BoardGlobalLock -Stream $globalLock }
        }
        # T595 (#799): discard the Sync-FromGitHub return value - its @{changes;divergences}
        # hashtable otherwise leaks into the success stream and corrupts `-Json` output
        # (and claim/next/file output) whenever HARNESS_GH_AUTHORITATIVE=1 / -SyncFromGitHub.
        'list'       { if (Get-HarnessGhAuthoritative) { [void](Sync-FromGitHub -ProjectPath $Project -Quiet) }; List-Tasks -ProjectPath $Project }
        'next'       { if (Get-HarnessGhAuthoritative) { [void](Sync-FromGitHub -ProjectPath $Project -Quiet) }; Get-NextTasks -ProjectPath $Project -Locality $Locality -RequestedModel $RequestedModel -RequestedProvider $RequestedProvider }
        'claim'      { if (Get-HarnessGhAuthoritative) { [void](Sync-FromGitHub -ProjectPath $Project -Quiet) }; Claim-Task -ProjectPath $Project }
        'start'      { Start-Task -ProjectPath $Project }
        'impl-done'  { Complete-Impl -ProjectPath $Project }
        'doc-fix'    { Doc-Fix-Task -ProjectPath $Project }
        'verify'     { Record-Verify -ProjectPath $Project }
        'verify-batch' { Record-VerifyBatch -ProjectPath $Project }
        'claims-check' { Invoke-ClaimsCheck -ProjectPath $Project }
        'complete'   { Complete-Task -ProjectPath $Project }
        'auto-dispatch' { Invoke-AutoDispatch -ProjectPath $Project }
        'fail'       { Fail-Task -ProjectPath $Project }
        'reopen'     { Reopen-Task -ProjectPath $Project }
        'reassign'   { Reassign-Task -ProjectPath $Project }
        'block'      { Block-Task -ProjectPath $Project }
        'unblock'    { Unblock-Task -ProjectPath $Project }
        'pause'      { Pause-Task -ProjectPath $Project }
        'resume'     { Resume-Task -ProjectPath $Project }
        'retitle'    { Retitle-Task -ProjectPath $Project -HasDesc $PSBoundParameters.ContainsKey('Desc') }
        'link-issue' { Link-Issue -ProjectPath $Project }
        'issue-comments' { Show-IssueComments -ProjectPath $Project }
        'global-pause' { 
            $gpPath = Get-GlobalPauseStatePath
            Enter-GlobalPauseLock -Path $gpPath
            try {
                $st = Read-GlobalPauseState -Path $gpPath
                if ($st.paused) {
                    Write-Output "Already globally paused (since $($st.raw.pausedAt)). Idempotent: no state change."
                    return
                }
                $obj = [ordered]@{ paused = $true; pausedAt = Get-UtcNowStamp }
                Write-GlobalPauseStateAtomic -Path $gpPath -Obj $obj
                Write-Output "Global pause ENABLED: $gpPath"
            } finally { Release-GlobalPauseLock }
        }
        'global-play' { 
            $gpPath = Get-GlobalPauseStatePath
            $saPath = Get-StopAllStatePath
            Enter-GlobalPauseLock -Path $gpPath
            try {
                $st = Read-GlobalPauseState -Path $gpPath
                if (-not $st.paused) {
                    Write-Output "Factory is not globally paused. No changes made."
                    return
                }
                $obj = [ordered]@{ paused = $false; clearedAt = Get-UtcNowStamp }
                Write-GlobalPauseStateAtomic -Path $gpPath -Obj $obj
                Write-Output "Global pause CLEARED."
            } finally { Release-GlobalPauseLock }
            $sa = Read-StopAllState -Path $saPath
            if ($sa.active) {
                Write-Output "NOTE: STOP-ALL is still ACTIVE at $saPath (reason='$($sa.reason)', setAt='$($sa.set_at)'); dispatch remains blocked until clear-stop-all / tools/global-pause.ps1 -ClearStopAll."
            }
        }
        'global-status' { 
            $gpPath = Get-GlobalPauseStatePath
            $saPath = Get-StopAllStatePath
            Enter-GlobalPauseLock -Path $gpPath
            try {
                $st = Read-GlobalPauseState -Path $gpPath
                $sa = Read-StopAllState -Path $saPath
                Write-Output ("paused=$($st.paused) path=$gpPath")
                Write-Output ("stop_all=$($sa.active) stop_all_fail_closed=$($sa.fail_closed) stop_all_path=$saPath stop_all_reason='$($sa.reason)' stop_all_set_at='$($sa.set_at)'")
            } finally { Release-GlobalPauseLock }
        }
        'stop-all' {
            Invoke-StopAll -ProjectPath $Project -ReasonText $Reason -OpenCodeBin $OpenCodeBin -Force:$Force -DryRun:$DryRun
        }
        'clear-stop-all' {
            Invoke-ClearStopAll -ProjectPath $Project -ReasonText $Reason
        }
        'checkpoint' { Write-Checkpoint -ProjectPath $Project }
        'event'      { Write-Event -ProjectPath $Project }
        'receipt'    { Record-Receipt -ProjectPath $Project }
        'merge-admission' {
            # T1376 (#1376): board-GLOBAL verb - presence registration plus the
            # cooperative cross-session lock (mutually exclusive).
            Assert-HarnessOwnerForMutation -HarnessDir $harnessDirLock -Operation 'merge-admission'
            $globalLock = Enter-BoardGlobalLock -HarnessDir $harnessDirLock -Operation 'merge-admission' -SessionID $script:CallerSessionID
            try { Invoke-MergeAdmission -ProjectPath $Project } finally { Release-BoardGlobalLock -Stream $globalLock }
        }
        'restore'    { Restore-TaskChanges -ProjectPath $Project }
        'stats'      { Show-Stats -ProjectPath $Project }
        'state-index' { Invoke-StateIndex -ProjectPath $Project -Force:$Force -Keep:$KeepTemp -Json:$Json }
        'migrate'    {
            if ($VerifyMirror) {
                Invoke-StateIndex -ProjectPath $Project -VerifyMirror -Json:$Json
            }
            elseif ($Check) {
                Invoke-StateIndex -ProjectPath $Project -Check -Mirror -Force:$Force -Keep:$KeepTemp -Json:$Json
            }
            else {
                Invoke-StateIndex -ProjectPath $Project -Mirror -Force:$Force -Keep:$KeepTemp -Json:$Json
            }
        }
        'digest'     { Show-Digest -ProjectPath $Project }
        'issue-map' { Show-IssueMap -ProjectPath $Project }
        'update'     { Invoke-EngineUpdate -ProjectPath $Project }
        'reap'       { Reap-StaleTasks -ProjectPath $Project }
        'report'     { Update-Report -ProjectPath $Project -KeepCompleted $KeepCompleted -KeepMilestones $KeepMilestones }
        'compact'    { Compress-Board -ProjectPath $Project -KeepRecent $Keep }
        default {
            $unknownCommand = $true
            @"
harness.ps1 - task board engine for the OpenCode execution harness (engine v$($script:EngineVersion), state schema v$($script:HarnessVersion))

  init      -Project <path> [-MaxParallel N (default 20)] [-Force]
            [-IssueRepo <owner/repo>] [-IssueVisibility public|private|internal]
            [-HealthUrl <url>] [-HealthTtlSec N] [-HealthFailOpen]  create .harness state;
            T449/#558: records issue tracker in .harness/PROJECT.md (issue-first enforcement)
  owner     -Project <path> [-Action status|acquire|heartbeat|release|takeover]
            -SessionID <id> [-OwnerHost <host>] [-OwnerTtlMinutes 3 (idle TTL)] [-Reason <why>]
            T1376/#1376: owner.json is a multi-session PRESENCE registry (per-session
            heartbeat + idle TTL = liveness only, NOT exclusion). Sessions work
            concurrently on non-conflicting tasks; real conflicts are enforced per
            task (in-flight ownership + file overlap) and per board-global verb
            (merge-admission/merge-readiness/sync-from-github cooperative lock).
            Legacy single-owner owner.json files remain readable. D-248: a live
            entry is never stolen/taken over; only stale/dead entries expire.
            HealthUrl opts into health-aware dispatch admission (opt-in; default unchanged)
            [-Register] [-Registry <path>]  C002: add this project to the central engine
            registry (default <engine>/../state/projects.json) for update discovery
  add       -Project <path> -Title .. [-Desc ..] [-Outcome ..] [-Accept ..]
            [-Agent implementer] [-Deps T001,T002] [-Priority 1] [-Files a,b]
            [-Verify 1,2,3,4,5,6] [-Id T00x] [-Paused] [-Issue <int>|-IssueNumber <int>] [-IssueRepo <owner/repo>]
            [-AutoIssue] [-NoIssueCheck] [-ConfirmNewIssue -Reason <why>] [-LinkExistingIssue <n>]
                                                         register a task (T449/#558: issue-first enforcement -
                                                         when tracker configured, requires -AutoIssue or -Issue/-IssueNumber;
                                                         -AutoIssue files a 'Tnnn: <title>' issue and records the number;
                                                         T1138/#1148: -AutoIssue searches repo issues first and FAILS CLOSED on
                                                         candidates unless -ConfirmNewIssue -Reason <why> (override, reason
                                                         recorded) or -LinkExistingIssue <n> (bind canonical issue, no create);
                                                         -NoIssueCheck = explicit legacy override when no tracker configured)
            [-ReceiptOps op1,op2:verify~art1|art2]      T032/#84: expected tool operations - the
            receipt-gate contract (see receipt verb; <name>[:verify][~artifact(|artifact)...])
  list      -Project <path> [-Status <s>] [-Json]       show task board
  next      -Project <path> [-Count N] [-Json]          dispatchable tasks now (engine-pin gate)
  claim     -Project <path> -Id .. -Agent .. [-WorkerPid N] [-Force -Reason <why>]
            Ready -> Assigned (conflict-checked; engine-pin gate; -WorkerPid records worker process;
            -Force requires -Reason - destructive/bypass class, reason journalled; I85B)
  start     -Project <path> -Id ..                      Assigned -> InProgress
  impl-done -Project <path> -Id .. -Files .. -Tests .. [-Commands ..] [-Failures ..]
            [-Assumptions ..] [-VerifyNeeds ..] [-Ref <branch>]
            [-AcceptanceChecklist AC1=<artifact>;AC2=<artifact>]
            [-FailureVerdict <inline JSON|verdict.json file>]  InProgress -> AwaitingVerification
             T565/#731: acceptance-criteria-to-artifact checklist - binds every
              acceptance criterion of the task's 'accept' field (split on ';',
              indexed AC1..ACn) to the artifact/evidence proving it. When the
              task declares criteria, a supplied checklist must cover ALL of
              them (keys exactly AC1..ACn, each once) - an unmapped criterion
              is REFUSED (fail closed) and the diagnostic names the missing
              key(s); malformed entries (no '=', empty key/artifact, duplicate
              key, unknown key, quote/control characters, '..' traversal) are
              refused. Recorded on the handoff + checkpoint manifest
              (acceptChecklist). When no checklist is supplied and the task
              declares criteria, impl-done still proceeds but records the
              explicit 'unmapped' marker so the gap stays auditable.
             T566/#735: FAILURE-CLASSIFICATION ENFORCEMENT - when -Failures
              carries a classification claim (pre-existing / out-of-scope /
              flake / contention wording), a machine-readable clean-base
              control verdict from the project's classify_failure tool is
              MANDATORY via -FailureVerdict (inline verdict JSON or a path to
              the verdict JSON file; verdict field must be pre-existing |
              inconclusive-contention | inconclusive-error | both-pass | mixed
              | base-regression-or-flake | <task>-caused, evidence field
              non-empty). A classification WITHOUT the verdict is REFUSED
              (fail closed, journalled as 'failure-class-gate'); a valid
              verdict is recorded on the handoff + checkpoint manifest
              (failureVerdict) and journalled with the handoff. Default
              behavior (no classification, no verdict) unchanged; a verdict
              never auto-passes anything.
  doc-fix  -Project <path> -Id .. -Files <prose-only paths> -Reason <text> [-Commands ..]
            [-Failures ..] [-Assumptions ..] [-VerifyNeeds ..] [-Ref <branch>]
            T242/#334: orchestrator direct prose edit on an allowlisted prose-only
            path (allowlist: .harness/**/*.md, docs/**/*.md; denylist: code,
            scripts, manifests, agents/, .github/, config/, board state files).
            Records a 'doc-fix' journal event (claim/verifier-independence note)
            and marks the task AwaitingVerification for an INDEPENDENT verifier;
            no implementer dispatch, no self-verification; verification gating intact.
            (FR-10: structured handoff required - files changed + what was run;
            I85E: records the integration identity - -Ref branch (resolved repo-wide,
            hard error when unresolvable) or a best-effort repo probe - on the handoff,
            journalled with it, and writes the checkpoint manifest
            .harness\evidence\checkpoints\<id>\manifest.json;
             T032/#84: RECEIPT GATE - when the task declared -ReceiptOps at add, a
             success handoff requires COMPLETED receipts (invoke+result, +verify for
             :verify ops) for EVERY declared op, derived from the receipt journal;
             missing/error/ambiguous receipts are refused (UNVERIFIED is never
             completed); narration is never evidence)
  verify    -Project <path> -Id .. -Stage 1..6 -Result pass|fail|skip [-Note ..] [-Evidence ..]
            [-Kind transient|permanent|pre-existing|flake|contention-suspect] -By <verifier> (required)
             T566/#735: the classification kinds (pre-existing | flake |
              contention-suspect) mark a verification failure as NOT caused by
              the task: -Evidence is MANDATORY (the documented clean-base
              control verdict; a classification without evidence is refused,
              fail closed), the stage verdict is recorded AS A FAIL (never
              auto-passed) with the kind recorded distinctly, the task is NOT
              failed and attempts are NOT burned (non-regression). Default
              kinds (transient | permanent | none) unchanged: fail = real
              regression -> task Failed, attempt burned.
  verify-batch -Project <path> -Manifest <file|inline JSON> [-Id ..]
                                                        T238/#330: record a batch of stage verdicts for
                                                        ONE task in ONE journalled call (one journal
                                                        event + one state write) so a crash can never
                                                        leave a half-recorded batch. Manifest:
                                                        {"id":"T001","by":"<verifier>","stages":[
                                                         {"stage":1,"result":"pass","note":"..",
                                                          "evidence":"..","kind":".."}]}
                                                        -Id is optional and must match the manifest id.
                                                        Re-running an identical manifest is a no-op
                                                        ("already applied", no journal/state write).
                                                        Gates identical to verify (declared stages,
                                                        skip note, verifier independence); malformed
                                                        manifests and unknown task/stage refuse with
                                                        no writes.
  complete  -Project <path> -Id .. [-Note ..] [-Tokens ..] [-Usage ..] [-StrictAutoDispatch]
                                                       Verified -> Completed (gated; optional token telemetry, FR-09;
                                                        T032/#84: receipt-verified tasks re-checked at
                                                        acceptance - UNVERIFIED/FAILED receipts are
                                                        never completed; T393/#483: after the transition it
                                                        syncs statuses, computes the auto-dispatch plan for
                                                        newly-unblocked dependents and journals an
                                                        'auto-dispatch' event; fail-soft unless
                                                        -StrictAutoDispatch)
  auto-dispatch -Project <path> [-Json] [-Dispatch] [-DryRun]
                                                       T393/#483: deterministic dispatch plan for Ready,
                                                        conflict-free tasks (maxParallel/agent-budget/pause/
                                                        pin/health aware; model hint from worker-model-select
                                                        -Depth 1; fast dispatch gate verdict). -Dispatch emits
                                                        self-contained subagent directives (agent, model,
                                                        brief) for the orchestrator to launch - this engine
                                                        never spawns workers. -DryRun = plan only.
  fail      -Project <path> -Id .. -Reason .. [-Note <root cause>] [-Kind transient|permanent]
            (worker-death gate: refused while the recorded worker pid is alive - I85B)
  reopen    -Project <path> -Id .. [-Note ..] [-KeepStages]
                                                       Failed -> Ready (escalates at attempt limit);
                                                       -KeepStages carries forward pass/skip verdicts for
                                                       unaffected stages (a changed deliverable invalidates
                                                       them at the next impl-done; failed stages always reset)
  reassign  -Project <path> -Id .. -Agent <identity> [-Note ..]
                                                       T456/#574: wrong-identity recovery for an
                                                       InProgress/AwaitingVerification task - updates
                                                       assignedAgent ONLY (journal-first; verification
                                                       records and attempts are never cleared/incremented)
  block     -Project <path> -Id .. -Reason ..           -> Blocked (worker-death gate: refused while the recorded worker pid is alive - I85B)
  unblock   -Project <path> -Id .. [-Note ..]           Blocked -> Ready
  pause     -Project <path> -Id .. [-Reason ..]         deliberate hold: reap-proof, status unchanged
  resume    -Project <path> -Id .. [-Note ..]           release a pause
  retitle   -Project <path> -Id .. -Title .. [-Desc ..]
                                                        T308/#341: update a task's title (and optionally
                                                        its description) after add; journal-first with
                                                        old/new values recorded, every other field
                                                        preserved; identical values are a no-op
                                                        (no journal or state write)
  link-issue -Project <path> -Id .. -Issue <int> [-IssueRepo <owner/repo>]
                                                        T239/#331: cross-link an existing task to a
                                                        GitHub issue (journal-first; duplicate
                                                        open-task mapping refused)
  checkpoint -Project <path> [-Objective ..]            render .harness/CHECKPOINT.md (resume aid; board stays source of truth)
  event     -Project <path> [-Id ..] -Type dispatch|merge|note -Detail ..
                                                       journal-only event (no state mutation); FR-09;
                                                       I85E: -Type merge with -Id stamps the task's
                                                       checkpoint manifest merge record (additive)
  receipt   -Project <path> -Id .. [-Op <name> -Kind invoke|result|verify
            [-Status ok|error|ambiguous] [-Detail ..] [-Evidence <path>] [-Expect <substr>] [-By ..]]
                                                        T032/#84: tool-execution receipts - the journal IS the
                                                        authoritative receipt store (append-only, lock-serialised).
                                                        Records ONE piece of runtime evidence per call:
                                                        invoke (dispatch), result (what the tool actually
                                                        returned), verify (the resulting state was
                                                        independently checked) - three DISTINCT records, never
                                                        narration. -Detail is REQUIRED (payload: args/returned
                                                        head/observed state); -Evidence must be a real artifact
                                                        and -Expect a marker that artifact must contain (both
                                                        checked mechanically; fail closed). Without -Op:
                                                        read-only ledger + verdict (COMPLETED/FAILED/UNVERIFIED
                                                        per declared op).
  merge-admission -Project <path> -Id .. -Ref .. [-Files a,b | -Base .. -Head ..]
                                                        I85C: REQUIRED pre-merge admission gate - derives
                                                        the changed-file set from the diff, checks overlap
                                                        vs in-flight claims + interface flags + coverage
                                                        evidence; persists .harness\evidence\admission\
                                                        <id>-<ref>\record.json; REJECT exits non-zero;
                                                        ACCEPT links the record to the task's checkpoint
                                                        manifest (I85E) when one exists. T564/#727 repair
                                                        path: a post-Verified task with a LOST impl-done
                                                        handoff is admitted ONLY with a mandatory
                                                        -RepairReason + surviving verification records
                                                        (recorded + journalled); unverified work is never
                                                        repairable and repair never overrides other
                                                        reject reasons
  restore   -Project <path> -Id .. [-Check] [-Force -Reason <why>]
                                                        I85E: task-scoped restore of the task's OWNED
                                                        changes from its checkpoint manifest (branch +
                                                        commit + changed files, recorded at impl-done):
                                                        re-applies exactly those files, NEVER touches
                                                        unrelated work; board state never mutated;
                                                        -Check = side-effect-free dry run; refuses on
                                                        owned files with uncommitted/untracked work
                                                        unless -Force -Reason (journalled); fail-closed
                                                        on missing/corrupt manifest or identity
  stats     -Project <path>                             read-only telemetry: status counts, attempts, tokens, journal window
  state-index -Project <path> [-Force] [-Json] [-KeepTemp]  T317/#373: build .harness/state.index.db (read-only SQLite index) from legacy files
  migrate     -Project <path> [-Check] [-KeepTemp] [-Force] [-Json]
                                                       T317/#373: -Check = dry run (writes only state.db.tmp-<pid>); otherwise builds index
  issue-comments -Project <path> [-Id <task>] [-Since <ISO8601>] [-Json]
                                                        T239/#331: read-only, deterministic issue
                                                        comment bodies derived from journal transitions
                                                        (add / verify-fail / complete); no gh/network;
                                                        exit 0 empty when none, exit 2 on corrupt state
  digest    -Project <path> [-Json]                     T241/#333: one compact authoritative status line - every status count
            (claimed = Assigned) + claimed-by (agent/pid/slot/session/claimedAt) per active task + total + timestamp;
            strictly read-only (corrupt board = exit 2, never repaired); `report` renders the same line into PROJECT_STATE.md
  issue-map -Project <path> -Issues <issues.json> [-All]  issue #66 (D-013) + F008 (#90): validate GitHub issue
            title/body task-ID mapping against the board (title prefix token before ':' must exactly match a
            board id; read-only; OPEN issues only unless -All)
  update    -Project <path> -Source <repo|harness dir> [-TargetDir ..] [-Registry ..] [-Check]
                                                        C003: engine update at a safe boundary (staging +
                                                        atomic swap + *.prev rollback; -Check = report only)
  reap      -Project <path> [-ThresholdMinutes 120]     reconcile stale claims (pid-liveness checks; skips paused; idempotent)
  report    -Project <path>                             render TASKS/PROJECT_STATE/DELIVERABLES
  compact   -Project <path> [-Keep N]                   T458/#586: archive older Completed records to
                                                       .harness\tasks-archive.json; the board keeps
                                                       the N most-recently-COMPLETED ones (default 20,
                                                       ranked by completion time - T1231/#1360) plus
                                                       dependency-safe stubs. Journal recovery restores
                                                       full records.
  sync      -Project <path> [-SyncIssues] [-IssueRepo <owner/repo>]
                                                         promote Pending -> Ready where deps Completed (implicit in list/next/add);
                                                         -SyncIssues (T449/#558): reconcile board <-> tracker (create missing
                                                         issues, report closed/open status mismatches)
  global-pause/global-play/global-status -Project <path>  global pause state (paused, path) + stop-all visibility
  stop-all  -Project <path> [-Reason <why>] [-Force] [-DryRun] [-OpenCodeBin <path>]
                                                         T1081/#1057: set the durable stop-all sentinel
                                                         (reason/setAt recorded in state + journal), enumerate active
                                                         child sessions and cooperatively interrupt each via the
                                                         OpenCode session API (opencode CLI). Fail closed (sentinel
                                                         stays ACTIVE, remaining sessions reported) when the API is
                                                         unreachable or an interrupt fails. Never kills the inference
                                                         backend or any process; dispatch/claim/start are blocked.
  clear-stop-all -Project <path> [-Reason <why>]
                                                         clear the stop-all sentinel only after reconciliation
                                                         (refuses a corrupt marker, fail closed)

All commands serialised through an exclusive state lock (.harness/state.lock, 10s wait).
Verification stages: 1 implementation, 2 static, 3 tests, 4 build, 5 runtime, 6 independent review.

Task-scope isolation (T361/#442): a project-local harness copy (a project with a
.factory layer or a .harness/canonical-source pointer) must never work on harness/
factory tasks. Every state/journal mutation verb (add, claim, start, impl-done,
doc-fix, verify, verify-batch, complete, fail, reopen, reassign, block, unblock, pause,
resume, retitle, link-issue, receipt, merge-admission, restore, claims-check) and
the board-wide sync/reap/compact refuse Tnnn ids that exist on the canonical harness board
and Blueblade11/oc-factory-whip issue targets. -CanonicalSource <path|owner/repo>
designates an additional canonical source to compare against; it never downgrades
.harness/canonical-source, and an empty/unreadable designated board fails closed.
Ordinary projects are never compared and keep their own T001 numbering.

Linked-worktree board guard (T980/#945): board-mutating verbs (init, add, sync,
sync-from-github, claim, start, impl-done, doc-fix, verify, verify-batch, complete,
auto-dispatch, fail, reopen, reassign, block, unblock, pause, resume, retitle,
link-issue, checkpoint, event, receipt, merge-admission, restore, reap, state-index,
migrate, and owner actions other than status) refuse fail-closed when -Project
resolves to a linked git worktree (.git is a gitdir: file pointer, so .harness
there is a stale mirror that would split board state). Run against the primary
checkout instead, or pass -AllowLinkedWorktree to deliberately write the
linked-worktree mirror. Read-only verbs (list, next, report, stats, digest,
issue-map, issue-comments, claims-check, help, owner -Action status,
migrate -Check/-VerifyMirror) stay allowed.
"@ | Write-Output
        }
    }
}
finally { Release-HarnessLock }
if ($unknownCommand) { exit 1 }











