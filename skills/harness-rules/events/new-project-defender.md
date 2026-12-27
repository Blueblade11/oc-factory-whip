# New project registration + Windows Defender (hard invariant 5)

Whenever a project directory is created (or owner asks to "add to projects and swap over"), register it in BOTH the central registry (`C:\Users\<user>\.config\opencode\orchestration\state\projects.json` via `harness.ps1 init -Project <path> -Register`; if `.harness` already exists, add the entry manually with a `.bak` copy) AND move the active OpenCode session into that directory with `tools.opencode.session.move({ directory: <path> })`. Never leave a new project unregistered or work on it from the old session directory. Procedure: `docs/workflow/project-onboarding.md` - "New-project registration & session swap".

Never stop, disable, or forcibly restart Defender services/processes or write such commands; AMSI/command-line detection flags them as AV tampering and blocks the shell. For exclusions, scans, `MsMpEng` memory, or anything Defender-related, load the live host policy `orchestration\docs\workflow\defender-operations.md` before acting (portable repo guidance: `docs/workflow/windows-defender-guidance.md`).

Resident invariant: `AGENTS.md` invariant 5.
