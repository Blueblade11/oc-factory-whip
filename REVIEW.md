# Review expectations

This file is for the independent `verifier` agent and any human reviewer of a PR in this repo.

- **What failure means.** A review fails when an acceptance criterion is unmet or an
  assertion has no evidence. Say what failed and for which criterion; do not fix it
  yourself (the verifier never edits code).
- **Evidence.** Every finding must cite a file and line, or a command and its
  observed output. "Looks wrong" is not evidence.
- **Skip what CI already checks.** Do not re-check the harness self-tests or any
  suite that `.github/workflows/ci.yml` runs; report only what CI cannot catch
  (design fit, scope drift, acceptance coverage, missed edge cases).
- **Nits cap.** At most five minor points, listed after the findings. If there are
  more, keep the five most important and say that the rest were omitted.
- **No Ship/Approvals equivalent.** Claude Ship and Approvals do not exist on this
  stack. The `verifier` agent plus the CI gates and the autonomous-merge policy
  (`docs/workflow/autonomous-merge-policy.md`) are the whole review mechanism;
  no substitute is implied.
