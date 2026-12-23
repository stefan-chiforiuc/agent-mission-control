---
name: verify-tool
description: Verify a third-party tool, package or claim before adopting it - official docs, version, license, pinned checksum. Use before adding a dependency or CI tool.
---
1. Find the official docs/repo (not blogs). Note version, license, maintainer, last release.
2. Confirm the specific claim in the docs or by running it. Dependencies need a human's approval (AGENTS.md: ask first).
3. Pin version and publisher checksum/SHA; never run unverified binaries or pipe downloads to a shell.
4. Record source, version and verified/unverified status where the project documents tools.
