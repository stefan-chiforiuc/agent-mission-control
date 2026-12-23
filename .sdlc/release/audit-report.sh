#!/bin/sh
# Audit report: how much of the history is agent-assisted, and what the local agent audit log shows.
# Usage (project root): sh audit-report.sh [--range REV..REV | --since YYYY-MM-DD] [--log FILE]
# Agent involvement is read from Co-Authored-By trailers (regex in SDLC_AGENT_TRAILERS) and the optional hook log. Evidence, not proof.
die() { echo "audit-report: $*" >&2; exit 1; }
nl='
'
valid() { case "$1" in *"$nl"*) return 1 ;; esac; printf '%s' "$1" | grep -Eq "$2"; }
need() { [ $# -ge 2 ] || die "missing value for $1"; }
range=HEAD; since=""; log=.sdlc/out/agent-audit.jsonl
while [ $# -gt 0 ]; do
  case "$1" in
    --range) need "$@"; range=$2; shift 2 ;;
    --since) need "$@"; since=$2; shift 2 ;;
    --log) need "$@"; log=$2; shift 2 ;;
    *) die "unknown option $1" ;;
  esac
done
valid "$range" '^[A-Za-z0-9@{][A-Za-z0-9._/~^@{}-]*(\.\.[A-Za-z0-9@{][A-Za-z0-9._/~^@{}-]*)?$' || die "invalid --range (must not start with '-')"
[ -z "$since" ] || valid "$since" '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' || die "--since must be YYYY-MM-DD"
pat=${SDLC_AGENT_TRAILERS:-Claude|Copilot|Codex|Cursor|Gemini|noreply@anthropic.com}
valid "$pat" '^[A-Za-z0-9@._|-]+$' || die "SDLC_AGENT_TRAILERS has invalid characters"
case "$pat" in '|'*|*'|') die "SDLC_AGENT_TRAILERS must not start or end with |" ;; *'||'*) die "SDLC_AGENT_TRAILERS must not contain an empty alternative (||)" ;; esac
git rev-parse --git-dir >/dev/null 2>&1 || die "run inside a git repository"
sinceopt=""; [ -z "$since" ] || sinceopt="--since=$since"

total=$(git rev-list --count --no-merges $sinceopt "$range" 2>/dev/null) || die "cannot read history for $range"
merges=$(git rev-list --count --merges $sinceopt "$range" 2>/dev/null)
agent=$(git rev-list --count --no-merges --extended-regexp --regexp-ignore-case --grep="Co-Authored-By:.*($pat)" $sinceopt "$range" 2>/dev/null)
agent=${agent:-0}; merges=${merges:-0}
echo "history ($range${since:+ since $since}):"
echo "  commits (non-merge):      $total"
echo "  agent-assisted (trailer): $agent"
echo "  human-only:               $((total - agent))"
echo "  merge commits:            $merges"
[ "$total" -gt 0 ] 2>/dev/null && echo "  agent-assisted share:     $((agent * 100 / total))%"
echo "note: trailers are self-reported by whoever commits; combine with review records (PRs, audit issues)."
echo
if [ -f "$log" ] && [ ! -L "$log" ]; then
  n=$(wc -l < "$log" | tr -d ' ')
  echo "agent audit log ($log): $n tool-call attempts"
  echo "  first: $(head -1 "$log" | sed -n 's/.*"ts":"\([^"]*\)".*/\1/p')   last: $(tail -1 "$log" | sed -n 's/.*"ts":"\([^"]*\)".*/\1/p')"
  echo "  sessions: $(sed -n 's/.*"session":"\([^"]*\)".*/\1/p' "$log" | sort -u | grep -c .)"
  echo "  by tool:"
  sed -n 's/.*"tool":"\([^"]*\)".*/\1/p' "$log" | sort | uniq -c | sort -rn | head -10 | awk '{ printf "    %-8s %s\n", $1, $2 }'
  # per agent (subagent name; "main" = main session or lines from before the agent field existed): budget actuals, docs/14
  echo "  by agent:"
  awk '{ a = "main"; if (match($0, /"agent":"[^"]*"/)) { a = substr($0, RSTART + 9, RLENGTH - 10); if (a == "") a = "main" } c[a]++ }
       END { for (k in c) printf "    %-8s %s\n", c[k], k }' "$log" | sort -rn
  echo "note: the log records attempts (not guard decisions) and is a local file; ship it centrally for real audit."
else
  echo "no local agent audit log ($log): hook not wired or no agent activity here."
fi
