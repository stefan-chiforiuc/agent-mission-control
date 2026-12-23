---
name: pr-ready
description: Get a change ready for human review - run gates and tests, write a Conventional Commit, fill the PR template. Use before opening or updating a pull request.
---
1. Run `sh .sdlc/gates/run.sh` and the project's tests. Fix real failures; never skip, weaken or delete a check to get green.
2. Commit with a Conventional Commit message and a `Co-Authored-By` trailer; keep the change small and focused.
3. Fill every section of the PR template honestly (what, how verified, risk). Say what you did not verify.
4. Tick "Agent-assisted". Do not request yourself as approver; a human approves and merges.
5. If a gate or hook blocks you, stop and tell the human why; do not look for a way around it.
