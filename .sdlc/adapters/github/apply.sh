#!/bin/sh
# GitHub adapter. Usage: sh apply.sh plan|apply --yes|check
# Env: SDLC_REPO=owner/repo (default: origin), SDLC_PROFILE (default: profiles.yml), SDLC_REQUIRED_CHECKS="harness",
#      SDLC_BREAK_GLASS_TEAM_ID (digits), SDLC_AGENT_ACCOUNTS="bot1 bot2" or SDLC_NO_AGENTS=1, GITHUB_TOKEN (apply/check), SDLC_API (https),
#      SDLC_ENVIRONMENTS="production" + SDLC_ENV_REVIEWERS="User:123 Team:456" (deploy approvals, ADR 0010) or SDLC_NO_DEPLOY=1.
# plan needs no token or network. apply needs Administration:write and is for a human admin, never an agent.
here=$(cd "$(dirname "$0")" && pwd); root=$(cd "$here/../../.." && pwd)
. "$here/lib.sh"
# profiles: installed layout (.sdlc/policy) or kit layout (core/policy)
if [ -f "$here/../../policy/profiles.yml" ]; then prof_default="$here/../../policy/profiles.yml"; else prof_default="$root/core/policy/profiles.yml"; fi
prof_file=${SDLC_PROFILES:-$prof_default}

profile=${SDLC_PROFILE:-$(awk '/^defaults:/{d=1} d&&/profile:/{print $2; exit}' "$prof_file")}
valid "$profile" '^[a-z0-9_-]+$' || die "invalid profile"
pval() { awk -v p="$profile" -v k="$1" '$1==p":"{b=1;next} b&&/^  [a-z]/{b=0} b&&$1==k":"{print $2; exit}' "$prof_file"; }
approvals=$(pval min_human_approvals); selfok=$(pval author_may_approve)
valid "$approvals" '^[0-9]+$' || die "unknown profile '$profile'"
lastpush=true
if [ "$selfok" = true ]; then approvals=0; lastpush=false; note="NOTE: profile $profile lets the author approve; GitHub cannot, so approvals=0 (delay is policy-only)."; fi

req=${SDLC_REQUIRED_CHECKS:-harness}
valid "$req" '^[A-Za-z0-9._/ -]+$' || die "SDLC_REQUIRED_CHECKS has invalid characters"
checks=""; for c in $req; do checks="$checks${checks:+,}{\"context\":\"$c\"}"; done
bypass=""
if [ -n "$SDLC_BREAK_GLASS_TEAM_ID" ]; then
  valid "$SDLC_BREAK_GLASS_TEAM_ID" '^[0-9]+$' || die "SDLC_BREAK_GLASS_TEAM_ID must be digits"
  bypass="{\"actor_id\":$SDLC_BREAK_GLASS_TEAM_ID,\"actor_type\":\"Team\",\"bypass_mode\":\"pull_request\"}"
fi
# all substituted values are validated above, newlines rejected (digits, [A-Za-z0-9._/ -], fixed JSON), so sed delimiter '#' and '&' cannot occur
render() { sed -e "s#__APPROVALS__#$approvals#" -e "s#__LASTPUSH__#$lastpush#" -e "s#__CHECKS__#$checks#" -e "s#__BYPASS__#$bypass#" "$here/ruleset.tpl.json"; }
# Capability probe (ADR 0013): stop with exit 3 before changing anything when the repository's plan cannot enforce rulesets at all
# (GitHub: free private repos get HTTP 403 'Upgrade to GitHub Pro or make this repository public'). Exit 3 = "cannot be enforced here", distinct from drift (1).
probe_plan() {
  perr=$(call GET "/repos/$repo/rulesets" 2>&1 >/dev/null); prc=$?
  if [ $prc -eq 3 ]; then printf '%s\n' "$perr" >&2; echo "FAIL server-side gates cannot be enforced on $repo with its current plan/visibility. Nothing was changed. Options: make the repository public, or move to a plan that supports rulesets (docs/09)." >&2; exit 3; fi
  # any other failure (bad token, 5xx, network): we cannot tell what exists, so never go on to POST a possible duplicate
  if [ $prc -ne 0 ]; then printf '%s\n' "$perr" >&2; echo "FAIL cannot read the rulesets of $repo (see above). Nothing was changed." >&2; exit 1; fi
  return 0
}
rid() { call GET "/repos/$repo/rulesets" | tr '{' '\n' | grep '"name":"sdlc-default-branch"' | sed -E 's/.*"id":([0-9]+).*/\1/' | head -1; }

# ---- deployment environments (ADR 0010): a human reviewer must approve before a job that targets the environment can deploy
envs=${SDLC_ENVIRONMENTS:-}; envrev=${SDLC_ENV_REVIEWERS:-}; reviewers_json=""; nrev=0
if [ -n "$envs" ]; then
  valid "$envs" '^[A-Za-z0-9._-]+( [A-Za-z0-9._-]+)*$' || die "SDLC_ENVIRONMENTS: names may only contain letters, digits, . _ - (space separated)"
  for e in $envs; do case "$e" in .|..|-*) die "invalid environment name '$e'" ;; esac; done
  [ -n "$envrev" ] || die "SDLC_ENV_REVIEWERS is required with SDLC_ENVIRONMENTS (e.g. 'User:123 Team:456'): an environment without human reviewers is not an approval gate"
fi
if [ -n "$envrev" ]; then
  valid "$envrev" '^(User|Team):[1-9][0-9]{0,14}( (User|Team):[1-9][0-9]{0,14})*$' || die "SDLC_ENV_REVIEWERS must look like 'User:123 Team:456' (positive ids, no leading zeros)"
  for r in $envrev; do nrev=$((nrev+1)); reviewers_json="$reviewers_json${reviewers_json:+,}{\"type\":\"${r%%:*}\",\"id\":${r##*:}}"; done
  [ $nrev -le 6 ] || die "GitHub allows at most 6 environment reviewers"
fi
selfrev=true; wait=0
if [ "$selfok" = true ]; then
  selfrev=false; ch=$(pval cooling_off_hours)
  if ! valid "$ch" '^[0-9]+$'; then [ -z "$envs" ] || die "profile $profile: cooling_off_hours must be a number to derive the environment wait_timer"; ch=0; fi
  wait=$((ch * 60)); [ $wait -le 43200 ] || wait=43200
  envnote="NOTE: profile $profile: reviewers may approve their own deployments (prevent_self_review=false); deployments wait $wait min first (the cooling-off delay, enforced natively by GitHub)."
fi
envbody() { sed -e "s#__WAIT__#$wait#" -e "s#__SELFREVIEW__#$selfrev#" -e "s#__REVIEWERS__#$reviewers_json#" "$here/environment.tpl.json"; }

case "$1" in
  plan)
    echo "# repo=$repo profile=$profile approvals=$approvals checks=$req"; [ -n "$note" ] && echo "# $note"
    echo "# would POST/PUT $api/repos/$repo/rulesets (needs Administration:write, run by a human admin)"; render
    for e in $envs; do
      echo; echo "# environment '$e': reviewers=$envrev prevent_self_review=$selfrev wait_timer=$wait min, deploy only from protected branches"; [ -n "$envnote" ] && echo "# $envnote"
      echo "# would PUT $api/repos/$repo/environments/$e (needs Administration:write, run by a human admin)"; envbody
    done
    [ -n "$envs" ] || echo "# no deployment environments configured (set SDLC_ENVIRONMENTS and SDLC_ENV_REVIEWERS to gate deploys on a human reviewer)"
    echo "# plan note: rulesets need a public repo or GitHub Pro/Team/Enterprise; environment reviewers and wait timers need a public repo or GitHub Enterprise. 'check' and 'apply' probe the live repo and exit 3 when it cannot enforce them (docs/09)." ;;
  apply)
    [ "$2" = "--yes" ] || die "refusing without --yes (run 'plan' first and review)"; need_token; probe_plan
    id=$(rid); body=$(render)
    if [ -n "$id" ]; then call PUT "/repos/$repo/rulesets/$id" "$body" >/dev/null && echo "updated ruleset $id" || die "could not update ruleset $id (nothing else was applied)"
    else call POST "/repos/$repo/rulesets" "$body" >/dev/null && echo "created ruleset" || die "could not create ruleset (nothing else was applied)"; fi
    for e in $envs; do
      call PUT "/repos/$repo/environments/$e" "$(envbody)" >/dev/null; erc=$?
      [ $erc -eq 0 ] && { echo "configured environment $e"; continue; }
      [ $erc -eq 3 ] && { echo "apply: environment $e: plan limit (the ruleset WAS applied). Environment reviewers need a public repo or GitHub Enterprise." >&2; exit 3; }
      die "could not configure environment $e (the ruleset WAS applied; re-run apply after fixing). If the API message above names the billing plan: environment reviewers on private repos need GitHub Enterprise."
    done ;;
  check)
    need_token; fail=0; ok() { echo "ok   $1"; }; bad() { echo "FAIL $1"; fail=1; }
    probe_plan
    id=$(rid); [ -n "$id" ] || { echo "FAIL ruleset sdlc-default-branch missing"; exit 1; }
    raw=$(call GET "/repos/$repo/rulesets/$id") || { echo "FAIL cannot read ruleset $id"; exit 1; }
    r=$(printf '%s' "$raw" | tr -d ' \n')
    has() { echo "$r" | grep -Eq "$1"; }
    pr=$(echo "$r" | sed 's/{"type":/\
{"type":/g' | grep '^{"type":"pull_request"')
    inpr() { echo "$pr" | grep -Eq "$1"; }
    has '"enforcement":"active"' && ok "enforcement active" || bad "enforcement active"
    has '"include":\["~DEFAULT_BRANCH"\],"exclude":\[\]' && ok "targets default branch, no excludes" || bad "targets default branch, no excludes"
    inpr "\"required_approving_review_count\":$approvals[,}]" && ok "approvals=$approvals" || bad "approvals=$approvals"
    inpr '"require_code_owner_review":true[,}]' && ok "code owner review" || bad "code owner review"
    inpr "\"require_last_push_approval\":$lastpush[,}]" && ok "last push approval=$lastpush" || bad "last push approval=$lastpush"
    inpr '"dismiss_stale_reviews_on_push":true[,}]' && ok "dismiss stale reviews" || bad "dismiss stale reviews"
    inpr '"required_review_thread_resolution":true[,}]' && ok "thread resolution" || bad "thread resolution"
    for t in deletion non_fast_forward required_linear_history required_status_checks; do has "\"type\":\"$t\"" && ok "rule $t" || bad "rule $t"; done
    has '"strict_required_status_checks_policy":true[,}]' && ok "strict status checks" || bad "strict status checks"
    for c in $req; do has "\"context\":\"$c\"" && ok "required check $c" || bad "required check $c"; done
    n=$(echo "$r" | grep -o '"actor_type"' | wc -l)
    if [ -n "$SDLC_BREAK_GLASS_TEAM_ID" ]; then
      [ "$n" -eq 1 ] && has "\"actor_id\":$SDLC_BREAK_GLASS_TEAM_ID[,}]" && has '"actor_type":"Team"' && has '"bypass_mode":"pull_request"' && ok "bypass = break-glass team (pull_request)" || bad "bypass is not exactly the break-glass team in pull_request mode"
    else has '"bypass_actors":\[\]' && ok "no bypass actors" || bad "bypass actors present or not visible (token may lack admin rights)"; fi
    if [ -z "$SDLC_AGENT_ACCOUNTS" ] && [ "$SDLC_NO_AGENTS" != 1 ]; then bad "set SDLC_AGENT_ACCOUNTS (or SDLC_NO_AGENTS=1): agent checks would be vacuous"; fi
    for u in $SDLC_AGENT_ACCOUNTS; do
      valid "$u" '^[A-Za-z0-9-]+$' || { bad "invalid agent account name"; continue; }
      p=$(call GET "/repos/$repo/collaborators/$u/permission" 2>/dev/null | tr -d ' \n')
      case "$p" in
        *'"permission":"admin"'*|*'"role_name":"admin"'*|*'"role_name":"maintain"'*) bad "agent $u has admin/maintain" ;;
        *'"permission":"'*) ok "agent $u not admin/maintain" ;;
        *) bad "agent $u: permission could not be verified" ;;
      esac
    done
    # deployment environments: reviewers are exactly the configured humans, none is an agent, self-review and delay follow the profile, only protected branches deploy
    if [ -z "$envs" ] && [ "$SDLC_NO_DEPLOY" != 1 ]; then bad "set SDLC_ENVIRONMENTS (or SDLC_NO_DEPLOY=1 if nothing is deployed): the deploy approval gate would be unchecked"; fi
    for e in $envs; do
      er=$(call GET "/repos/$repo/environments/$e" 2>/dev/null); erc=$?
      [ $erc -ne 3 ] || { bad "environment $e: PLAN LIMIT: environment reviewers need a public repo or GitHub Enterprise"; continue; }
      er=$(printf '%s' "$er" | tr -d ' \n'); [ -n "$er" ] || { bad "environment $e: cannot read it (missing, or no access)"; continue; }
      ehas() { echo "$er" | grep -Eq "$1"; }
      ehas '"type":"required_reviewers"' && ok "environment $e: required reviewers rule" || bad "environment $e: no required reviewers rule"
      rv=$(echo "$er" | sed 's/{"type":"User","reviewer":/\
@U /g; s/{"type":"Team","reviewer":/\
@T /g' | grep '^@[UT] '); actual=""; agent_rev=0; logins=""
      set -f; oldifs=$IFS; IFS=$nl # nosemgrep: bash.lang.security.ifs-tampering.ifs-tampering
      for line in $rv; do
        kind=${line%% *}; rid_=$(printf '%s' "$line" | grep -o '"id":[0-9]*' | head -1 | cut -d: -f2)
        [ -n "$rid_" ] || continue
        if [ "$kind" = "@U" ]; then
          actual="$actual User:$rid_"; login=$(printf '%s' "$line" | grep -o '"login":"[^"]*"' | head -1 | cut -d'"' -f4)
          valid "$login" '^[A-Za-z0-9-]+$' || { bad "environment $e: reviewer login not readable"; continue; }
          logins="$logins $(printf '%s' "$login" | tr 'A-Z' 'a-z')"
        else actual="$actual Team:$rid_"; fi
      done
      IFS=$oldifs; set +f # nosemgrep: bash.lang.security.ifs-tampering.ifs-tampering
      # compare AFTER IFS is restored (the account list is space separated); GitHub logins are case-insensitive
      for u in $SDLC_AGENT_ACCOUNTS; do
        ul=$(printf '%s' "$u" | tr 'A-Z' 'a-z')
        for lg in $logins; do [ "$lg" = "$ul" ] && { bad "environment $e: reviewer $lg is a configured agent account"; agent_rev=1; }; done
      done
      want=$(printf '%s\n' $envrev | sort | tr '\n' ' '); got=$(printf '%s\n' $actual | sort | tr '\n' ' ')
      [ -n "$got" ] && [ "$got" = "$want" ] && ok "environment $e: reviewers are exactly the configured ones ($want)" || bad "environment $e: reviewers differ (configured: $want / actual: ${got:-none visible})"
      [ $agent_rev -eq 0 ] && [ -n "$got" ] && ok "environment $e: no agent account is a reviewer (team membership is not checked)"
      ehas "\"prevent_self_review\":$selfrev[,}]" && ok "environment $e: prevent_self_review=$selfrev" || bad "environment $e: prevent_self_review is not $selfrev"
      aw=$(echo "$er" | grep -o '"wait_timer":[0-9]*' | head -1 | cut -d: -f2); aw=${aw:-0}
      [ "$aw" -ge "$wait" ] && ok "environment $e: wait_timer $aw min (>= $wait)" || bad "environment $e: wait_timer $aw min is below $wait"
      ehas '"deployment_branch_policy":\{"protected_branches":true,"custom_branch_policies":false\}' && ok "environment $e: only protected branches can deploy" || bad "environment $e: deployments are not limited to protected branches"
    done
    # GitHub uses the first of these that exists
    f=""; for c in .github/CODEOWNERS CODEOWNERS docs/CODEOWNERS; do [ -f "$c" ] && { f=$c; break; }; done
    if [ -n "$f" ]; then
      co=0; for u in $SDLC_AGENT_ACCOUNTS; do grep -Eqi "@$u([[:space:]]|$)" "$f" && { bad "agent $u in CODEOWNERS"; co=1; }; done
      [ $co -eq 0 ] && ok "CODEOWNERS present, no agents"
    else bad "CODEOWNERS missing"; fi
    exit $fail ;;
  *) die "usage: apply.sh plan|apply --yes|check" ;;
esac
