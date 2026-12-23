@AGENTS.md

## Claude Code specifics
- Skills in `.claude/skills/` (`pr-ready`, `verify-tool`); use the `gate-reviewer` agent before asking a human to review changes to gates, hooks, CI or agent config.
- Never edit `.sdlc/`, `.claude/settings*.json` or `.claude/hooks/`; ask a human (the guard hook blocks it).
- Scratch files go outside the repo.
- Front desk (when `.claude/agents/orchestrator.md` exists): answer questions and trivial one-step edits yourself; hand any other work to the `orchestrator` agent and relay its short result. Keep this session for discussion.
