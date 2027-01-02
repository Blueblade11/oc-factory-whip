---
name: verify-work
description: Judge completed work with execution evidence: run declared verification stages and review the diff. A FAIL must cite reproducible evidence (command, output, exit code, or concrete artifact line); no purely theoretical blocks; gate/invariant/security/G1-G8 failures stay blocking; no review round cap.
---

# verify-work

A FAIL verdict must cite reproducible evidence: the command run, its output/exit code, or a concrete artifact line. No purely theoretical blocks. Gate, invariant, security, and G1-G8 failures stay blocking regardless of severity routing. There is no review-round cap.