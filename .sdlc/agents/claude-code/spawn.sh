#!/bin/sh
# Claude Code PreToolUse hook (matcher: Agent|Task): team spawn rules from roles.yml (ADR 0011, docs/13).
# A team role may start only the roles it consults (plus read-only Explore/Plan); the orchestrator may start any team role
# (plus Explore/Plan), never a general-purpose or fork agent. Main session and non-team agents: no opinion.
# exit 2 = block (stderr shown to the agent); exit 0 = allow. Needed because frontmatter `tools: Agent(...)` limits do not
# apply to subagents. Heuristic, NOT a security boundary; it relies on the hook field agent_type (docs/13 Limits).
in=$(cat)
block() { echo "spawn: $1" >&2; exit 2; }
# key KEY: values of a JSON string field; a key inside a string has an escaped quote before it and is skipped
key() { printf '%s' "$in" | grep -oE "(^|[^\\\\])\"$1\"[[:space:]]*:[[:space:]]*\"[^\"\\\\]*\"" | sed -E "s/.*\"$1\"[[:space:]]*:[[:space:]]*\"([^\"]*)\"/\\1/" | sort -u; }
caller=$(key agent_type)
[ -n "$caller" ] || exit 0                                     # main session (or a field we cannot read: docs/13 Limits)
[ "$(printf '%s\n' "$caller" | wc -l)" -eq 1 ] || block "ambiguous agent_type"
# Rules come from the installed, guard-protected .sdlc/team/, else (kit repo) the version committed on the default branch
# (origin/HEAD target under refs/remotes/origin/, else refs/heads/main|master), by full ref, one commit id for both files,
# with replace objects off. Never the working tree. Kit repo limit: local full refs are still trusted; the guard blocks
# the common ref moves only partially (docs/11).
top=$(git rev-parse --show-toplevel 2>/dev/null)
tmp=$(mktemp -d) || block "mktemp failed"; trap 'rm -rf "$tmp"' EXIT
if [ -f "$top/.sdlc/team/roles.yml" ]; then
  cp "$top/.sdlc/team/roles.yml" "$tmp/roles.yml"; [ -f "$top/.sdlc/team/specialists.yml" ] && cp "$top/.sdlc/team/specialists.yml" "$tmp/specialists.yml"
else
  ref=$(git symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null)
  case "$ref" in refs/remotes/origin/?*) ;; *) ref= ;; esac
  oid=
  for r in $ref refs/heads/main refs/heads/master; do oid=$(git --no-replace-objects rev-parse --verify --quiet "$r^{commit}" 2>/dev/null) && break; done
  [ -n "$oid" ] && git --no-replace-objects cat-file blob "$oid:core/team/roles.yml" > "$tmp/roles.yml" 2>/dev/null && git --no-replace-objects cat-file blob "$oid:core/team/specialists.yml" > "$tmp/specialists.yml" 2>/dev/null
fi
[ -s "$tmp/roles.yml" ] || exit 0                               # no team installed
ids() { [ -f "$1" ] && sed -n 's/^  - id: *\([a-z0-9-]*\).*/\1/p' "$1"; }
specs=$(ids "$tmp/specialists.yml")
team=" $(echo $(ids "$tmp/roles.yml") $specs) "
case "$team" in *" $caller "*) ;; *) exit 0 ;; esac            # not a team agent: no opinion
target=$(key subagent_type)
[ "$(printf '%s\n' "$target" | grep -c .)" -le 1 ] || block "ambiguous subagent_type"
[ -n "$target" ] || target=general-purpose                    # the Agent tool's default
if [ "$caller" = orchestrator ]; then
  allowed=$(echo $team)
else
  allowed=$(awk -v r="$caller" '/^  - id:/{id=$3} id==r && /consults:/{sub(/.*\[/,""); sub(/\].*/,""); gsub(/,/," "); print; exit}' "$tmp/roles.yml")
  case " $allowed " in *" specialist "*) allowed="$(printf '%s\n' $allowed | grep -vx specialist) $specs" ;; esac
fi
for a in $allowed Explore Plan; do [ "$target" = "$a" ] && exit 0; done
block "$caller may start only: $(echo $allowed) Explore Plan (not '$target'). Reply STATUS: needs-input $target and let the orchestrator route it."
