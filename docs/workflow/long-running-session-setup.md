# Set up this repo for long-running unattended sessions (OpenCode + harness)

I want to hand you a big task in an unattended session, leave it running, and trust the PR
that comes back. We're done when the gaps I agree to fix are committed on a new branch,
you've shown me the checks working, and I have a list of what's left for me to do.

This list was written for Claude Code. Translate it to my stack: OpenCode backed by the
Basalt-Ada router, the project-execution harness (`orchestration/harness/harness.ps1`),
dispatch-time model selection, worktree isolation, and GitHub issues for tracking.
OpenCode changes fast, so check each mechanism below against the installed version
(`opencode --version`) and the OpenCode docs. If the docs disagree with this list, go with
the docs and tell me.

Mechanism map — what replaces what:

| Claude Code | Here |
| --- | --- |
| `CLAUDE.md` | `AGENTS.md` (repo + `~/.config/opencode/AGENTS.md`) |
| `.claude/settings.json` | repo `opencode.json` → `permission` (global: `~/.config/opencode/opencode.json`) |
| `.claude/skills/` | `.opencode/skill/<name>/SKILL.md` (confirm the folder name against the installed version; or the existing `verify-work` flow) |
| hooks (incl. Stop hook) | none — enforcement comes from the harness verify gate + CI |
| `scripts/check.sh` | `scripts/check.ps1` (or wherever the repo's script layout puts it) |
| cloud session / claude.ai | unattended local run |
| Claude reviewer / Claude Ship | the `verifier` agent + `REVIEW.md` |

## What a good setup looks like

1. **Instructions.** `AGENTS.md` only has what you can't see from the code, plus the
   command to run the tests. No folder tours, no all caps, every rule says why. A rule
   that can't be broken becomes a `permission` deny or a CI check. Global instructions
   live in `~/.config/opencode/AGENTS.md`; repo ones in the repo `AGENTS.md` (additional
   files can be pulled in via the `instructions` config key). Where the two disagree, say
   so — the global file is mine.
2. **Permission posture.** OpenCode has no classifier / "auto mode", so the
   classify-then-allow goal becomes plain allow/ask/deny per tool and per pattern in the
   project `opencode.json`: `edit`, `bash`, `read`, `webfetch`, `external_directory`
   (verify the exact keys for my version). Old blanket allows should shrink to what I
   actually need. "Trusted repos and hosts" has no direct equivalent — the closest are
   `webfetch`/MCP/`external_directory` permissions; keep the defaults as the base and
   only narrow. Project rules live in the committed `opencode.json`; my machine-wide trust
   settings stay in my own global config, which is not read from the repo.
3. **Deny rules** in the project `opencode.json` for what can't be undone: a `read` rule
   for every ignored file that carries a secret (`.env*`, `*.pem`, `*.key`,
   `**/api-key.txt`, `**/secrets/**`), and `bash` rules for commands that throw away
   uncommitted work (`rm -rf`, `git reset --hard`, `git clean -f*`), merge
   (`gh pr merge`), publish/deploy, or delete data. Edit-deny protects `opencode.json`,
   the check script and the acceptance tests. Keys in my home folder get a `read` deny in
   my own global config — give me the snippet, I'll apply it. Bash rules only match the
   text of a command; say so where it matters.
4. **Sandbox.** Skip on native Windows — this machine is native Windows and the original
   list says skip there too. In its place, harden what the sandbox was protecting: the
   read-deny list above for credentials, tests get their own env file with fake values
   first.
5. **Unattended run environment.** There is no cloud tier here and no session-level
   network allowlist, so the equivalent work is: a setup that finishes in under five
   minutes, test values as environment variables, and real keys only injected by the
   launcher as environment variables — never committed, smallest scope possible. Because
   subagents and worktrees inherit the project config but a session started in another
   directory doesn't, the repo's rules must be committed, not kept in user settings.
6. **Checks.** Acceptance tests for the first task that I review before any code changes,
   a verify skill for really running the project — confirm the skill folder name against
   the installed OpenCode version first, and extend the existing `verify-work` skill
   rather than duplicating it — and a single check script (PowerShell, default
   `scripts/check.ps1`, or wherever this repo's script layout says it belongs) that works
   from a fresh clone, starts its own services, stays fast, and exits non-zero if
   anything fails. CI runs the same script.
7. **Stop gate.** OpenCode has no Stop-hook veto, and we are not building one. The hard
   gate is the harness: `harness.ps1 verify` records stages 1–6 and `complete` is refused
   unless every declared stage is resolved, and CI runs the same check script. Make the
   check script the one thing both the verify process and CI call, and show me it failing
   before anyone relies on it.
8. **CI.** It runs the check script on every PR, plus whatever is too slow for the verify
   step. `CODEOWNERS` lists every file that decides what passes, and the risky paths. The
   default branch requires a PR, the CI job by name, a code-owner review (unless I work
   alone), resolved conversations and an up-to-date branch, also for admins. Deploy keys
   live in a GitHub environment only the default branch can use. Merge authority follows
   `docs/workflow/autonomous-merge-policy.md` as is (gates G1–G8, PR merge API only, no
   direct push) — link it, don't restate or reinterpret it.
9. **Review.** The `verifier` agent on PRs (independent, never fixes), and a short
   `REVIEW.md` that says what failure means here, asks for a file and line as evidence,
   skips what CI already checks, and caps nits at five. Claude Ship / Approvals have no
   equivalent here — say that instead of inventing a substitute.
10. **Sessions outside the repo.** Repo config (deny rules) does not follow a session
    started anywhere else — subagent briefs and stray sessions won't have it. So the task
    briefs say what done means and what's off limits, and CI has to catch the rest.

## How to work

**Look first.** Check my OpenCode version, the `AGENTS.md` files, the permission blocks
(project and global), skills, `.harness` state, how tests and CI run, `CODEOWNERS`, and
the rules on my default branch (use `gh`, read-only). Some files can have secrets in
them, and I don't want those in this transcript. So leave
`~/.local/share/opencode/opencode.db`, my `.env` files and `api-key.txt` closed, and for
the global config use PowerShell (`ConvertFrom-Json`) to list the keys and count the
rules. Give me one short table with what I have, what's missing and what doesn't apply
for each of the ten points, and tell me which three gaps are the riskiest and why.

**Ask what you can't find,** one question at a time, using the structured question prompt
(options, recommended first, free-form always available): what can't be undone here,
which paths are risky, who reviews, if a merge or a comment can start a deploy, and which
task I want to hand over first and what done means for it. Then propose what to fix and
what to skip. A small setup I understand is better than a complete one.

**Fix it on a new branch,** the riskiest first, after checking that I have no uncommitted
changes. For each change, tell me in two sentences what it protects me from, show me the
diff, and commit it once I say yes. Add the deny rules last, in one edit, because they
apply right away and block your own edits. Leave pushing, GitHub settings and my own
global settings to me, and give me the snippet or the steps instead. Paths that need my
review under G7 (`.github/**`, `agents/**`, bootstrap/backup/restore/doctor, the config
template) stay mine. If something gets blocked, tell me what to do instead of working
around it.

**Show me that it works** in a fresh clone in a temp folder, so none of my ignored files
are in there. Run the check script as is (expect exit 0), then with a test you broke on
purpose (expect non-zero with the failing output), and — in this repo — show
`harness.ps1 verify` refusing `complete` while a stage is unresolved. Only use fake
secrets, and nothing that really publishes, pushes or deploys. If the repo can't run on
this machine, give me a prompt to test it in CI instead.

**End with what I need next:** the commands I should run myself (the diff review, the
`gh` branch-protection and environment commands, any permission checks), what to set in
GitHub, a first-task prompt for a new session, the accepted fix list converted into
harness tasks and GitHub issues, and what you couldn't check.
