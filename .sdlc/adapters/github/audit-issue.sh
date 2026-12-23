#!/bin/sh
# Open an audit issue from `data.sdlc.pr.audit` lines on stdin. Usage: ... | sh audit-issue.sh <pr-number>
# Needs GITHUB_TOKEN with issues:write. Label 'break-glass'.
here=$(cd "$(dirname "$0")" && pwd); . "$here/lib.sh"
pr=${1:?pr number}; valid "$pr" '^[0-9]+$' || die "pr must be a number"
body=$(sed 's/\\/\\\\/g; s/"/\\"/g' | awk '{printf "%s\\n",$0}')
[ -n "$body" ] || { echo "audit: nothing to record" >&2; exit 0; }
call POST "/repos/$repo/issues" "{\"title\":\"audit: PR #$pr bypass or outage merge\",\"body\":\"PR #$pr\\n\\n$body\\nFollow-up review due per policy.\",\"labels\":[\"break-glass\"]}" >/dev/null && echo "audit issue opened for PR #$pr"
