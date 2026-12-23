#!/bin/sh
# Claude Code PreToolUse audit hook: appends one JSON line per tool-call ATTEMPT to .sdlc/out/agent-audit.jsonl (local, git-ignored).
# Never blocks (always exit 0). Commands may contain secrets, so the summary is redacted and truncated to 160 chars.
# Evidence, not proof: the log is a local file; ship it to a central log for real audit. It records attempts, not whether the guard blocked them.
in=$(cat)
{
  umask 077
  top=$(git rev-parse --show-toplevel 2>/dev/null); [ -n "$top" ] || top=.
  dir="$top/.sdlc/out"
  for p in "$top/.sdlc" "$dir" "$dir/agent-audit.jsonl"; do [ -L "$p" ] && exit 0; done
  mkdir -p "$dir" || exit 0
  tool=$(printf '%s' "$in" | sed -nE 's/.*"tool_name" *: *"([A-Za-z0-9_:.-]*)".*/\1/p' | head -1)
  sid=$(printf '%s' "$in" | sed -nE 's/.*"session_id" *: *"([A-Za-z0-9_-]*)".*/\1/p' | head -1)
  # agent: subagent name (hook field agent_type; empty for the main session), for per-agent budget actuals (docs/14)
  agt=$(printf '%s' "$in" | grep -oE '(^|[^\\])"agent_type" *: *"[A-Za-z0-9_:.-]*"' | sed -E 's/.*: *"([^"]*)"/\1/' | sort -u)
  [ "$(printf '%s\n' "$agt" | grep -c .)" -le 1 ] || agt="?"   # several values: unknown, never a guess
  sum=$(printf '%s' "$in" | sed -nE 's/.*"command" *: *"(([^"\\]|\\.)*)".*/\1/p' | head -1)
  [ -n "$sum" ] || sum=$(printf '%s' "$in" | sed -nE 's/.*"file_path" *: *"(([^"\\]|\\.)*)".*/\1/p' | head -1)
  [ -n "$sum" ] || sum=$(printf '%s' "$in" | sed -nE 's/.*"notebook_path" *: *"(([^"\\]|\\.)*)".*/\1/p' | head -1)
  # unescape the JSON string, redact and truncate the PLAIN text, then escape from scratch: the output is valid JSON whatever the content.
  # Output is ASCII-only (anything else becomes '?') so truncation can never split a multibyte character.
  kw='([Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss]|[Pp][Ww][Dd]|[Kk][Ee][Yy]|[Aa][Uu][Tt][Hh]|[Cc][Rr][Ee][Dd])'
  sum=$(printf '%s' "$sum" | sed 's/\\"/"/g; s/\\\\/\\/g' | tr -d '\000-\037' | LC_ALL=C tr -c '\040-\176' '?' \
    | sed -E "s/AKIA[0-9A-Z]{16}/[REDACTED]/g; s/-----BEGIN[^-]{0,40}PRIVATE KEY-----/[REDACTED]/g; s/gh[pousr]_[A-Za-z0-9]{20,}/[REDACTED]/g; s/xox[baprs]-[A-Za-z0-9-]{10,}/[REDACTED]/g; s/([Bb]earer|[Bb]asic)[ ]+[^ ]+/\\1 [REDACTED]/g; s/([A-Za-z0-9_.-]*$kw[A-Za-z0-9_.-]*)(=|: ?)[^ ]+/\\1\\3[REDACTED]/g; s#(://[^/:@ ]+):[^@ /]+@#\\1:[REDACTED]@#g; s/(-u[ =]?)[^ :]+:[^ ]+/\\1[REDACTED]/g; s#[A-Za-z0-9+/=_-]{32,}#[REDACTED]#g" \
    | cut -c1-160 | sed 's/\\/\\\\/g; s/"/\\"/g')
  printf '{"ts":"%s","tool":"%s","session":"%s","agent":"%s","summary":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$tool" "$sid" "$agt" "$sum" >> "$dir/agent-audit.jsonl"
} 2>/dev/null
exit 0
