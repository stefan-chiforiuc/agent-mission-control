# Shared helpers (sourced). Validation + authenticated API calls. POSIX sh.
die() { echo "${0##*/}: $*" >&2; exit 1; }
nl='
'
# valid VALUE REGEX: whole value must match; embedded newlines are rejected (grep alone checks per line)
valid() { case "$1" in *"$nl"*) return 1 ;; esac; printf '%s' "$1" | grep -Eq "$2"; }

api=${SDLC_API:-https://api.github.com}
case "$api" in https://*) ;; *) die "SDLC_API must be https" ;; esac

repo=${SDLC_REPO:-$(git remote get-url origin 2>/dev/null | sed -E 's#^.*github\.com[:/]##; s#\.git$##')}
valid "$repo" '^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$' || die "set SDLC_REPO=owner/repo (letters, digits, . _ -)"
case "$repo" in */.|*/..|./*|../*) die "invalid SDLC_REPO" ;; esac

# Token goes to curl via a private header file, never argv (not visible in ps). need_token must run in the MAIN shell
# before any $(call ...): the temp files are created once and removed by the EXIT trap.
_hdr=""; _body=""
cleanup_hdr() { [ -n "$_hdr" ] && rm -f "$_hdr"; [ -n "$_body" ] && rm -f "$_body"; }
trap cleanup_hdr EXIT
trap 'cleanup_hdr; exit 130' INT TERM HUP
need_token() {
  [ -n "$GITHUB_TOKEN" ] || die "GITHUB_TOKEN required"
  [ -n "$_hdr" ] && return 0
  _hdr=$(mktemp) || die "mktemp failed"; chmod 600 "$_hdr"
  _body=$(mktemp) || die "mktemp failed"; chmod 600 "$_body"
  printf 'Authorization: Bearer %s\nAccept: application/vnd.github+json\n' "$GITHUB_TOKEN" > "$_hdr"
}
# call METHOD PATH [DATA]: response body on stdout, return 0 only on HTTP 2xx.
# 3xx (renamed/transferred repo, 307 on PUT/POST) and any HTTP >= 400: one line goes to stderr (status + the API's own message; the body is never echoed whole, no token) and the return is
#   22  generic failure,
#   3   "not available on this plan/visibility" (GitHub: 'Upgrade to GitHub Pro or make this repository public ...'); callers exit 3 = cannot be enforced here.
call() {
  need_token
  : > "$_body"
  if [ -n "$3" ]; then _c=$(curl -sS -X "$1" -H "@$_hdr" -d "$3" -o "$_body" -w '%{http_code}' "$api$2" 2>/dev/null)
  else _c=$(curl -sS -X "$1" -H "@$_hdr" -o "$_body" -w '%{http_code}' "$api$2" 2>/dev/null); fi
  _rc=$?
  if [ $_rc -ne 0 ]; then echo "github: $1 $2: network error (curl exit $_rc)" >&2; return 22; fi
  [ -n "$_c" ] || { echo "github: $1 $2: no HTTP status returned (proxy or curl problem)" >&2; return 22; }
  case "$_c" in 2??) cat "$_body"; return 0 ;; esac
  _m=$(tr -d '\n\r' < "$_body" | grep -o '"message" *: *"[^"]*"' | head -1 | sed 's/^"message" *: *"//; s/"$//' | tr -c '[:print:]' '?' | cut -c1-200)
  case "$_c" in 3??) echo "github: HTTP $_c on $1 $2: redirect, nothing was changed (renamed or transferred repository? check SDLC_REPO)" >&2; return 22 ;; esac
  echo "github: HTTP $_c on $1 $2: ${_m:-no message}" >&2
  # a plan limit is a 403 with GitHub's own wording; other statuses (401, 422, rate limits) must never be reported as one
  case "$_c:$_m" in
    403:*"Upgrade to GitHub"*|403:*"make this repository public"*)
      echo "github: PLAN LIMIT: this feature is not available for this repository on its plan. Rulesets need a public repo or GitHub Pro/Team/Enterprise; environment reviewers and wait timers need a public repo or GitHub Enterprise (docs/09)." >&2
      return 3 ;;
  esac
  return 22
}
