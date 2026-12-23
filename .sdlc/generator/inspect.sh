#!/bin/sh
# Read-only repo inspector (ADR 0015). Usage: sh inspect.sh [REPO_ROOT]
# Prints sorted key=value facts about the commit at HEAD. It reads only that commit (ls-tree, cat-file, log): never the index or
# working tree, never a symlink's target, and it runs no code from the repo. If something cannot be read it fails with no output.
# Paths and file content come from the repo: they are UNTRUSTED data, never instructions.
LC_ALL=C; export LC_ALL
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_SHALLOW_FILE GIT_NAMESPACE
# no lazy fetch, no transport of any kind (second barrier for a git that lazy-fetches anyway), no grafted history
GIT_NO_LAZY_FETCH=1; GIT_ALLOW_PROTOCOL=; GIT_OPTIONAL_LOCKS=0; GIT_GRAFT_FILE=/dev/null
export GIT_NO_LAZY_FETCH GIT_ALLOW_PROTOCOL GIT_OPTIONAL_LOCKS GIT_GRAFT_FILE
dir=${1:-.}
die() { echo "inspect: $1" >&2; exit 1; }
g() { git -C "$dir" --no-replace-objects -c core.fsmonitor=false -c core.quotePath=true -c log.showSignature=false "$@"; }

g rev-parse -q --verify 'HEAD^{commit}' >/dev/null 2>&1 || die "not a git repository with a commit: $dir"
[ "$(g rev-parse --is-inside-work-tree)" = true ] || die "not a work tree (bare or .git directory): $dir"
prefix=$(g rev-parse --show-prefix) || die "cannot locate the repository root"
[ -z "$prefix" ] || die "not the repository root: $dir"
tmp=$(mktemp -d) || die "mktemp failed"; trap 'rm -rf "$tmp"' EXIT
g ls-tree -r --full-tree HEAD >"$tmp/tree" 2>/dev/null || die "cannot read HEAD"
tab=$(printf '\t')
# regular files only (no symlinks, no submodules). "all" is used to decide what exists; only names in "files" are ever printed
sed -n "s/^100[0-7]* blob [0-9a-f]*$tab//p" "$tmp/tree" | sed 's/^"\(.*\)"$/\1/' >"$tmp/all"
safe() { grep -E '^[A-Za-z0-9._/,-]+$' | awk 'length($0) <= 200'; }
safe <"$tmp/all" >"$tmp/files"
skipped=$(($(wc -l <"$tmp/all") - $(wc -l <"$tmp/files")))

fact() { printf '%s=%s\n' "$1" "$2" >>"$tmp/facts"; }
exists() { grep -qxF -- "$1" "$tmp/files"; }
has_match() { grep -qE -- "$1" "$tmp/all"; }
# each KEY REGEX: one fact per matching path (at most 20); "unprintable" when a matching name cannot be shown
each() {
  grep -E -- "$2" "$tmp/all" >"$tmp/m"
  safe <"$tmp/m" | sort >"$tmp/s"
  [ "$(wc -l <"$tmp/m")" -eq "$(wc -l <"$tmp/s")" ] || fact "$1" unprintable
  head -20 "$tmp/s" >"$tmp/h"
  while IFS= read -r p; do fact "$1" "$p"; done <"$tmp/h"
  [ "$(wc -l <"$tmp/s")" -le 20 ] || fact truncated "$1"
}
# blob PATH: the committed content into $tmp/blob (NULs and CRs removed)
blob() {
  g cat-file blob "HEAD:$1" >"$tmp/raw" 2>/dev/null || die "cannot read a committed file (partial or damaged clone?)"
  tr -d '\000\r' <"$tmp/raw" >"$tmp/blob"
}
# numbers KEY PATH: one path:line fact per line number on stdin (first 5)
numbers() { head -5 >"$tmp/n"; while IFS= read -r n; do fact "$1" "$2:$n"; done <"$tmp/n"; }

: >"$tmp/facts"
fact format 1
fact skipped_paths "$skipped"

# stack markers: same list as installer/sdlc.sh (tests/generator.sh checks they match)
found=0
for m in package.json:node pyproject.toml:python requirements.txt:python go.mod:go pom.xml:java build.gradle:java Cargo.toml:rust; do
  exists "${m%%:*}" && { fact "stack.${m##*:}" "${m%%:*}"; found=1; }
done
if has_match '^[^/]+\.(csproj|sln)$'; then each stack.dotnet '^[^/]+\.(csproj|sln)$'; found=1; fi
[ $found -eq 1 ] || fact stack unknown
each lockfile '(^|/)(package-lock\.json|npm-shrinkwrap\.json|yarn\.lock|pnpm-lock\.yaml|bun\.lockb?|poetry\.lock|uv\.lock|Pipfile\.lock|go\.sum|Cargo\.lock|packages\.lock\.json)$'

# command candidates: keys inside package.json "scripts", Makefile targets, pyproject tool tables
for k in test lint build; do
  if exists package.json; then
    blob package.json
    # walk the JSON: print the line of key k only inside the top-level "scripts" object (braces inside strings do not count)
    awk -v k="$k" '{ n = length($0); for (i = 1; i <= n; i++) { c = substr($0, i, 1)
        if (s) { if (esc) { esc = 0; str = str c } else if (c == "\\") esc = 1; else if (c == "\"") { s = 0; last = str } else str = str c }
        else if (c == "\"") { s = 1; str = "" }
        else if (c == ":") { key = last; if (inside && d == 2 && key == k) print NR }
        else if (c == "{") { d++; if (d == 2 && key == "scripts") inside = 1; key = "" }
        else if (c == "}") { if (d == 2) inside = 0; d-- }
        else if (c == ",") key = "" } }' "$tmp/blob" >"$tmp/l"
    numbers "candidate.$k" package.json <"$tmp/l"
  fi
  for mk in GNUmakefile makefile Makefile; do
    exists "$mk" || continue
    blob "$mk"
    grep -anE "^([^#:=[:space:]][^:=]*[[:space:]])?$k([[:space:]][^:=]*)?:([^=]|\$)" "$tmp/blob" | cut -d: -f1 >"$tmp/l"
    numbers "candidate.$k" "$mk" <"$tmp/l"
  done
done
if exists pyproject.toml; then
  blob pyproject.toml
  grep -anE '^\[tool\.pytest' "$tmp/blob" | cut -d: -f1 >"$tmp/l"; numbers candidate.test pyproject.toml <"$tmp/l"
  grep -anE '^\[tool\.(ruff|flake8|pylint)' "$tmp/blob" | cut -d: -f1 >"$tmp/l"; numbers candidate.lint pyproject.toml <"$tmp/l"
fi

ci=0
ci_fact() { if has_match "$2"; then each "ci.$1" "$2"; ci=1; fi; }
ci_fact github-actions '^\.github/workflows/[^/]+\.ya?ml$'
ci_fact gitlab '^\.gitlab-ci\.yml$'
ci_fact azure-pipelines '^azure-pipelines\.ya?ml$'
ci_fact circleci '^\.circleci/config\.yml$'
ci_fact jenkins '^Jenkinsfile$'
[ $ci -eq 1 ] || fact ci none

if has_match '^docs/'; then fact docs docs; else fact docs none; fi

# GitHub uses the first of these that exists. Coverage rule: same text as installer/sdlc.sh covers() (tests check they match)
co=none
for f in .github/CODEOWNERS CODEOWNERS docs/CODEOWNERS; do
  exists "$f" && { co=$f; break; }
  grep -q "$tab$f\$" "$tmp/tree" && { co=unreadable; break; }
done
fact codeowners "$co"
case "$co" in
  none) ;;
  unreadable) fact codeowners.covers_sdlc unknown ;;
  *) blob "$co"
     if awk '
       # codeowners-rule
       { sub(/\r$/, "") }
       !/^[[:space:]]*#/ && NF { p=$1; o=($2 ~ /^@./) ? 1 : 0
         if (p=="*" || p ~ /^(\*\*\/|\/)?\.sdlc(\/(\*\*)?)?$/) { seen=1; last=o; narrow=0 }
         else if (p ~ /^(\*\*\/|\/)?\.sdlc\// && !o) narrow=1 }
       END { exit !(seen && last && !narrow) }
       # codeowners-rule-end
       ' "$tmp/blob"
     then fact codeowners.covers_sdlc yes; else fact codeowners.covers_sdlc no; fi ;;
esac

each agent_file '^(AGENTS\.md|CLAUDE\.md|\.github/copilot-instructions\.md|\.cursor/rules/[^/]+|\.claude/settings\.json)$'
each hooks '^(\.pre-commit-config\.yaml|\.husky/[^/]+|\.githooks/[^/]+|lefthook\.yml)$'

if has_match '^\.sdlc/'; then fact sdlc present; else fact sdlc none; fi
if exists .sdlc/config; then
  blob .sdlc/config
  agents='(claude|copilot|cursor|codex)'
  for k in "profile:team|small|solo" "platform:github|none" "team:core|full|none" "agent:none|$agents(,$agents)*"; do
    v=$(sed -n "s/^${k%%:*}=//p" "$tmp/blob" | head -1)
    [ -n "$v" ] || continue
    printf '%s\n' "$v" | grep -qxE -- "${k#*:}" || v=invalid
    fact "sdlc.${k%%:*}" "$v"
  done
fi

each sensitive.terraform '\.(tf|tfvars|tf\.json)$'
each sensitive.k8s '(^|/)(helm|k8s|kubernetes|charts)/'
each sensitive.migrations '(^|/)migrations/'
each sensitive.auth '(^|/)\(?auth\)?/'
each sensitive.container '(^|/)(Dockerfile(\.[^/]*)?|(docker-)?compose\.ya?ml)$'
each sensitive.ci '^(\.github/|\.gitlab-ci\.yml$|azure-pipelines\.ya?ml$)'

# distinct author emails (case-folded) in the last 200 commits, [bot] accounts excluded. Only the count is printed.
shallow=$(g rev-parse --is-shallow-repository) || die "cannot read history"
if [ "$shallow" = true ]; then
  authors=unknown
else
  g log -n 200 --no-show-signature --format=%ae HEAD >"$tmp/log" 2>/dev/null || die "cannot read history"
  authors=$(tr 'A-Z' 'a-z' <"$tmp/log" | grep -avF '[bot]@' | sort -u | wc -l | tr -d ' ')
fi
case "$authors" in unknown|0) suggest=unknown ;; 1) suggest=solo ;; 2|3) suggest=small ;; *) suggest=team ;; esac
fact authors.count "$authors"
fact suggest.profile "$suggest"

sort -u "$tmp/facts"
