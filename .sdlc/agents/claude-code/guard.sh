#!/bin/sh
# Claude Code PreToolUse guard (matcher: Bash and Edit|Write|NotebookEdit). Reads the tool-call JSON on stdin.
# exit 2 = block (stderr shown to the agent); JSON on stdout with permissionDecision "ask" = prompt a human; exit 0 = no opinion.
# Heuristic parsing, NOT a security boundary: server-side rules are the real gate (docs/04-tooling.md). Known gaps: docs/11-agent-adapters.md.
# Covers: protected paths (file tools and shell text; .claude/worktrees/<name>/ is treated as an ordinary working tree), force/protected
# pushes, hook skipping, merge/approve and ruleset changes, and partial ref-move rules (update-ref, symbolic-ref writes, remote set-head,
# branch/tag moves or shadow names, fetch/pull refspecs into refs/remotes or protected branches, aliases, git worktree writes on .claude),
# remote redirection (remote add/set-url, git config/-c on remote.*, url.*, include*), global git config files, PowerShell/cmd writers,
# find -fprint/-fls, and any case/path/.exe form of git and write verbs.
in=$(cat)
block() { echo "guard: $1" >&2; exit 2; }
ask() { printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"%s"}}\n' "$1"; exit 0; }
top=$(git rev-parse --show-toplevel 2>/dev/null)
# json_str KEY: value of a JSON string field, escape-aware (\" and \\ inside the value)
json_str() { printf '%s' "$in" | sed -nE "s/.*\"$1\" *: *\"(([^\"\\\\]|\\\\.)*)\".*/\\1/p" | head -1; }
# jesc VALUE: true if VALUE (still JSON-escaped) holds a \u escape; escaped backslashes (\\, e.g. C:\\Users) are not escapes
jesc() { printf '%s' "$1" | sed 's#\\\\#/#g' | grep -q '\\[uU]'; }

# ============ file tools (Edit, Write, NotebookEdit): path protection
fp=$(json_str file_path)
[ -n "$fp" ] || fp=$(json_str notebook_path)
if [ -n "$fp" ]; then
  jesc "$fp" && block "escaped characters in a path are not allowed"
  p=$(printf '%s' "$fp" | sed 's#\\\\#/#g; s#\\"#"#g' | tr 'A-Z' 'a-z' | tr -s '/')
  case "$p" in "~"*) block "paths starting with ~ are not allowed; use a normalized path" ;; esac
  case "/$p/" in *"/../"*|*"/./"*) block "path with . or .. segments is not allowed; use a normalized path" ;; esac
  # .claude/worktrees/<name>/... is an ordinary working tree (protected names below still match inside it);
  # the directory itself and a bare worktree root are not editable (cleanup is a human step)
  q="/$p/"
  case "$q" in */.claude/worktrees/*)
    r=${q##*/.claude/worktrees/}; r=${r%/}
    case "$r" in ''|*/*) ;; *) block "worktree directory ($fp): only files inside a worktree may be edited" ;; esac
    [ -n "$r" ] || block "the .claude/worktrees directory is not editable" ;;
  esac
  case "/$p/" in
    */.sdlc/*|*/.claude/settings.json/|*/.claude/settings.local.json/|*/.claude/hooks/*|*/.git/*|*/.gitmodules/|*/.mcp.json/|*/.gitconfig/|*/gitconfig/|*/git/config/) block "protected path ($fp): ask a human to change kit, guard, settings or git config" ;;
    */codeowners/|*/.github/*|*/agents.md/|*/claude.md/|*/.claude/skills/*|*/.claude/agents/*|*/.cursor/*) ask "Sensitive path: $fp. A human must approve." ;;
  esac
  # project-specific extra paths that need a human (one prefix per line, lowercase, e.g. core/policy/); the file lives in protected .sdlc/
  if [ -n "$top" ] && [ -f "$top/.sdlc/guard-ask-paths" ]; then
    while IFS= read -r pre; do
      case "$pre" in ''|'#'*) continue ;; esac
      case "/$p/" in *"/$pre"*) ask "Sensitive path (project rule): $fp. A human must approve." ;; esac
    done < "$top/.sdlc/guard-ask-paths"
  fi
  exit 0
fi

# ============ Bash: command text
case "$in" in *'"command"'*) ;; *) exit 0 ;; esac
raw=$(json_str command)
if [ -z "$raw" ]; then
  printf '%s' "$in" | grep -Eq '"command" *: *""' && exit 0
  block "could not parse the command; refusing (fail closed)"
fi
# JSON \u escapes, and a literal \uXXXX
jesc "$raw" && block "escaped characters in a command are not allowed"
printf '%s' "$raw" | grep -Eq '\\[uU][0-9a-fA-F]{4}' && block "escaped characters in a command are not allowed"
# unescape JSON: escaped backslashes become placeholders first, so only a real JSON \n splits lines (a literal backslash-n
# in the command must not fake a new line). An odd backslash before a newline is a bash line continuation and joins the lines
# (pairs are literal backslashes). Each line becomes its own ' ; ' segment, heredoc bodies included (they are always checked).
case "$raw" in *@@GBS*) block "reserved placeholder text in command" ;; esac
n=$(printf '%s' "$raw" | sed 's/\\\\/@@GBS@@/g; s/@@GBS@@@@GBS@@/@@GBS2@@/g; s/@@GBS@@\\n//g; s/\\"/"/g; s/\\n/ ; /g; s/\\t/ /g; s/@@GBS2@@/\\\\/g; s/@@GBS@@/\\/g')
sq="'"
# $'...' with a backslash escape can spell any word (\u67, \x67, \147 = g); refuse it outright
printf '%s' "$n" | grep -Eq "\\\$${sq}[^${sq}]*\\\\" && block "\$'...' escapes are not allowed in commands"
def=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
cur=$(git symbolic-ref --quiet --short HEAD 2>/dev/null)
# names compare case-insensitively (case-insensitive file systems and ref stores)
is_prot() { x=$(printf '%s' "$1" | tr 'A-Z' 'a-z'); for b in main master $def; do [ "$x" = "$(printf '%s' "$b" | tr 'A-Z' 'a-z')" ] && return 0; done; return 1; }
# strip_msg: replace commit-message payloads with MSG so their words are not read as flags, targets or paths.
# Quote-aware, and only inside a simple command whose first two words are exactly git commit or git tag (global
# options before the verb, e.g. --namespace/--work-tree, could swallow words and make the payload the real verb) and has no push.
# A payload is a quoted word right after an unquoted -m, -<flags>m (e.g. -am) or --message word (or attached: -m"x",
# --message="x"), followed by a space, a separator or the end. The flag stays (-fm is still a force flag). Kept as is:
# a payload starting with - (it may be a flag, e.g. --author -m '--no-verify'), and a double-quoted payload with $ or `.
# Nothing is stripped if the input has a backslash, a heredoc (<<, its body quotes are literal) or a # comment.
strip_msg() { awk -v q="'" '
  function flagw(w) { return w == "--message" || w ~ /^-[A-Za-z]*m$/ }
  function endw() { if (cur == "") return; nw++; prev = cur
    if (nw == 1 && (cur == "git" || cur ~ /\/git$/)) isgit = 1
    if (nw == 2 && isgit && (cur == "commit" || cur == "tag")) sub_ok = 1
    if (cur == "push") haspush = 1
    cur = "" }
  function reset() { cur = ""; prev = ""; nw = 0; isgit = 0; sub_ok = 0; haspush = 0 }
  { s = $0; L = length(s); if (index(s, "\\") || index(s, "<<")) { print s; next }
    out = ""; st = ""; i = 1; reset()
    while (i <= L) {
      c = substr(s, i, 1)
      if (st != "") { if (c == st) st = ""; cur = cur c; out = out c; i++; continue }
      if (c == " ") { endw(); out = out c; i++; continue }
      if (index(";&|()<>", c)) { reset(); out = out c; i++; continue }
      if (c == "#" && cur == "") { print s; next }
      if (c == q || c == "\"") {
        ctx = isgit && sub_ok && !haspush
        if (ctx && ((cur == "" && flagw(prev)) || cur ~ /^-[A-Za-z]*m$/ || cur == "--message=")) {
          j = index(substr(s, i + 1), c)
          if (j) { body = substr(s, i + 1, j - 1); nx = substr(s, i + j + 1, 1)
            if ((nx == "" || index(" ;&|)", nx)) && body !~ /^ *-/ && !(c == "\"" && body ~ /[$`]/)) { cur = cur "MSG"; out = out "MSG"; i = i + j + 1; continue } }
        }
        st = c
      }
      cur = cur c; out = out c; i++
    }
    print out }'; }
ns=$(printf '%s' "$n" | strip_msg)
tmp=$(mktemp) || block "mktemp failed"; trap 'rm -f "$tmp"' EXIT
printf '%s\n' "$ns" | awk '{ gsub(/&&|\|\||[;|&]/, "\n"); print }' > "$tmp"

# is_shadow NAME: a ref name that must not be created or moved by an agent (protected branch, HEAD, origin/*, refs/*);
# git resolves tags before heads before remotes, so such a branch or tag would shadow the refs spawn.sh and the guard read
is_shadow() { t=$(printf '%s' "$1" | tr 'A-Z' 'a-z'); t=${t#refs/heads/}; is_prot "$t" && return 0; case "$t" in head|@|origin/*|refs/*) return 0 ;; esac; return 1; }
set -f
cdseen=0
while IFS= read -r seg; do
  # (-m payloads were already replaced) ( { ` $( start a word and ) } end one, so (git, $(git and `git are seen;
  # then quotes go, and any case/path/.exe form of git (\git, GIT.EXE, "/usr/bin/git", C:\Git\cmd\git.exe) becomes git, backslashes go
  # (git update\-ref), and exact git verb words are lowercased (git Push; git itself rejects them, but help.autocorrect can run them)
  segn=$(printf '%s' "$seg" | sed -E 's#([({`])# \1 #g; s#([)}])# \1 #g')
  words=$(printf '%s' "$segn" | tr -d "\"'\`" | sed -E 's#(^|[[:space:]])([^[:space:]]*[/\\])?[gG][iI][tT](\.[eE][xX][eE])?([[:space:]]|$)#\1git\4#g' | tr -d '\\' | awk '{for(i=1;i<=NF;i++){l=tolower($i); if(l~/^(push|commit|branch|tag|checkout|switch|worktree|fetch|pull|update-ref|symbolic-ref|remote|config|set-head)$/)$i=l} print}')" "
  # --no-verify skips hooks for git and most tools that call it; blocked in any command (git may be hidden behind $g or an alias)
  for w in $words; do case "$w" in --no-verify) block "skipping hooks is not allowed" ;; esac; done
  case " $words" in *" cd "*|*" pushd "*) cdseen=1 ;; esac
  case " $words" in *" git "*) ;; *) continue ;; esac
  hasv() { case " $words" in *" $1 "*) return 0 ;; esac; return 1; }
  for w in $words; do case "$w" in --no-v*) block "skipping hooks is not allowed" ;; esac; done
  # ctx: the hook's current branch may not be the repo git acts on (-C, --git-dir, --work-tree, GIT_DIR=, or after cd/pushd)
  ctx=0
  case " $words" in *" -C"*|*" --git-dir"*|*" --work-tree"*|*" GIT_DIR="*|*" GIT_WORK_TREE="*) ctx=1 ;; esac
  [ "$cdseen" = 1 ] && ctx=1
  # aliases can hide any git verb
  for w in $words; do case "$(printf '%s' "$w" | tr 'A-Z' 'a-z')" in alias.*|-calias.*|--config-env=alias.*) block "git aliases cannot be set from the shell" ;; esac; done
  # remote redirection poisons refs/remotes/* and push targets: remote add|rename|remove|set-url|set-branches, git config / -c / --config-env
  # on remote.*, url.*, include*, branch.*, push.default, help.autocorrect. Lowercased: config keys are case-insensitive, so -C reads as -c.
  wl=$(printf '%s' "$words" | tr 'A-Z' 'a-z')
  pw=""; rs=0
  for w in $wl; do
    case "$pw" in -c|--config-env) w2=$w ;; *) w2="" ;; esac
    case "$w" in -c?*) w2=${w#-c} ;; --config-env=*) w2=${w#--config-env=} ;; esac
    case "$w2" in remote.*|url.*|include.*|includeif.*|push.default*|branch.*.remote*|branch.*.pushremote*|branch.*.merge*|help.autocorrect*) block "git -c/--config-env on remote, url, include, push or autocorrect settings is not allowed; ask a human" ;; esac
    [ "$rs" = 1 ] && case "$w" in add|rename|remove|rm|set-url|set-branches) block "remote add/rename/remove/set-url/set-branches redirects remotes; a human does it" ;; esac
    [ "$w" = remote ] && rs=1
    pw=$w
  done
  case " $wl" in *" config "*)
    ca=${wl#* config }; fw=""; rd=0; wr=0
    sk=0
    for w in $ca; do
      [ $sk = 1 ] && { sk=0; continue; }   # value of a value-taking option is not a verb or key
      case "$w" in
        --comment=*) wr=1 ;;   # git accepts a comment only on writes
        --comment) wr=1; sk=1 ;;
        -f|--file|--blob|--default|--type|-t|--value) sk=1 ;;
        --get|--get-all|--get-regexp|--get-urlmatch|-l|--list) rd=1 ;;
        --add|--replace-all|--unset|--unset-all|--rename-section|--remove-section|--) wr=1 ;;
        -e|--edit) block "git config --edit is not allowed; ask a human" ;;
        -*) ;;
        *) [ -n "$fw" ] || fw=$w ;;
      esac
    done
    case "$fw" in get|list) rd=1 ;; set|unset|rename-section|remove-section) wr=1 ;; edit) block "git config edit is not allowed; ask a human" ;; esac
    if [ $rd = 0 ] || [ $wr = 1 ]; then
      for w in $ca; do
        case "$w" in remote|remote.*|url|url.*|include|include.*|includeif|includeif.*|branch|branch.*|push.default|help.autocorrect) block "git config on remote, url, include, branch, push.default or help.autocorrect keys is not allowed; ask a human (read with --get)" ;; esac
      done
    fi ;;
  esac
  # ref moves: update-ref in any form, remote set-head
  hasv update-ref && block "update-ref moves refs directly; ask a human"
  hasv set-head && block "remote set-head changes origin/HEAD; a human runs it"
  if hasv symbolic-ref; then
    pos=0; skip=0
    for w in ${words#* symbolic-ref }; do
      if [ $skip = 1 ]; then skip=0; continue; fi
      case "$w" in
        -q|--quiet|--short|--no-short|--recurse|--no-recurse) ;;
        *'>'*|*'<'*) case "$w" in *'>'|*'<') skip=1 ;; esac ;;
        -*) block "symbolic-ref flag $w can write a ref; only reading is allowed" ;;
        *) pos=$((pos+1)) ;;
      esac
    done
    [ "$pos" = 1 ] || block "symbolic-ref is allowed only to read one ref"
  fi
  if hasv branch && ! hasv push; then
    bad=0; allt=0; rd=0; skip=0; np=0; p1=""; allp=""
    for w in ${words#* branch }; do
      if [ $skip = 1 ]; then skip=0; continue; fi
      case "$w" in
        --forc*) bad=1 ;;
        --mov*|--cop*|--del*) bad=1; allt=1 ;;
        --contains|--no-contains|--merged|--no-merged|--points-at|--sort|--format|--abbrev) rd=1; skip=1 ;;
        --contains*|--no-contains*|--merged*|--no-merged*|--points-at*|--sort*|--format*|--abbrev*|--list|--all|--remotes|--verbose|--show-current|--set-upstream-to*|--unset-upstream|--edit-description|--ignore-case|--column|--no-column|--no-abbrev|--color*|--no-color) rd=1 ;;
        --*) ;;
        -*) case "$w" in *[mMcCdD]*) bad=1; allt=1 ;; esac
            case "$w" in *f*) bad=1 ;; esac
            case "$w" in *[lavri]*) rd=1 ;; esac
            case "$w" in -u) rd=1; skip=1 ;; esac ;;
        *) np=$((np+1)); [ $np = 1 ] && p1=$w; allp="$allp $w" ;;
      esac
    done
    if [ $bad = 1 ] || [ $rd = 0 ]; then
      chk=$p1; [ $allt = 1 ] && chk=$allp
      for t in $chk; do is_shadow "$t" && block "branch '$t' is protected or shadows a protected ref; do not create or move it"; done
    fi
  fi
  if hasv tag && ! hasv push; then
    rd=0; skip=0; p1=""
    for w in ${words#* tag }; do
      if [ $skip = 1 ]; then skip=0; continue; fi
      case "$w" in
        --message|--file|--local-user|--cleanup) skip=1 ;;
        -l|--list|-d|--delete|-v|--verify|--contains*|--no-contains*|--merged*|--no-merged*|--points-at*|-n*) rd=1 ;;
        --*) ;;
        -[A-Za-z]*) a=${w#-}; case "$a" in *[mFu]*) [ -n "${a#*[mFu]}" ] || skip=1 ;; esac ;; # first m/F/u takes the next word only if last in the cluster
        -*) ;;
        *) [ -n "$p1" ] || p1=$w ;;
      esac
    done
    if [ $rd = 0 ] && [ -n "$p1" ] && is_shadow "$p1"; then block "tag '$p1' would shadow a protected ref"; fi
  fi
  for v in checkout switch worktree; do
    hasv $v || continue
    pw=""
    for w in ${words#* $v }; do
      case "$pw" in -b|-B|-c|-C|--orphan|--create|--force-create) is_shadow "$w" && block "branch '$w' is protected or shadows a protected ref" ;; esac
      case "$w" in --*) ;; -[bBcC]?*) is_shadow "${w#-?}" && block "branch '${w#-?}' is protected or shadows a protected ref" ;; esac
      case "$w" in -*) ;; *) [ "$ctx" = 1 ] && [ "$v" != worktree ] && is_prot "${w#refs/heads/}" && block "no checkout of '$w' when the repo may differ from the hook's (-C, cd)" ;; esac
      pw=$w
    done
  done
  # worktree writes naming .claude are a human step (list and other reads are fine)
  case " $words" in *" worktree "*)
    case "${words#* worktree }" in
      remove\ *|move\ *|prune\ *|lock\ *|unlock\ *|repair\ *|remove|move|prune|lock|unlock|repair)
        block "git worktree remove/move/prune/lock/unlock/repair is a human step" ;;
      add\ *|add)
        printf '%s' "$seg" | grep -qi '\.claude' && block "git worktree add on .claude is a human step" ;;
    esac ;;
  esac
  if hasv fetch || hasv pull; then
    case " $words" in *" fetch "*) fa=${words#* fetch } ;; *) fa=${words#* pull } ;; esac
    for w in $fa; do
      case "$w" in
        --refmap=?*|--refmap) block "--refmap can write remote-tracking refs" ;;
        -*) continue ;;
      esac
      case "$w" in *:*)
        d=${w#*:}; dl=$(printf '%s' "$d" | tr 'A-Z' 'a-z')
        case "$dl" in refs/remotes/*) block "fetch/pull must not write refs/remotes/*" ;; esac
        case "$dl" in refs/tags/*) is_shadow "${dl#refs/tags/}" && block "fetch/pull must not write a tag named like a protected ref" ;; esac
        case "$d" in *HEAD|*'*'*|*'?'*|*'['*) block "fetch/pull refspec destination '$d' is not allowed" ;; esac
        is_prot "${d#refs/heads/}" && block "fetch/pull must not write protected branch '$d'" ;;
      esac
    done
  fi
  case " $words" in *" commit "*) for w in $words; do case "$w" in --*) ;; -*n*) block "short flag n on commit skips hooks" ;; esac; done ;; esac
  case " $words" in *" push "*)
    is_prot "$cur" && block "current branch '$cur' is protected; push from a feature branch"
    case "$segn" in *'`'*) block "dynamic push targets (backticks) are not allowed" ;; esac
    after=${words#* push }
    npos=0
    for w in $after; do
      case "$w" in -*) ;; *) npos=$((npos+1)) ;; esac
      case "$w" in *:*) d=${w#*:}; case "$d" in refs/remotes/*|HEAD|@) block "no pushes to '$d'" ;; esac ;; esac
      [ "$ctx" = 1 ] && case "$w" in HEAD|@|HEAD:*|@:*) block "push HEAD/@ is ambiguous when git runs in another repo (-C, cd); name the branch" ;; esac
      case "$w" in
        --mi*|--de*|--al*|--pr*|-d) block "$w pushes can rewrite or delete protected branches" ;;
        --forc*|+*) block "no force pushes or + refspecs" ;;
        --*) ;;
        -*f*) block "no force pushes (short flag containing f)" ;;
        *'$'*|*'('*|*'*'*|*'?'*|*'['*|*'{'*|*'\'*) block "dynamic or pattern push targets are not allowed" ;;
      esac
      t=${w##*:}; t=${t#refs/heads/}
      is_prot "$t" && block "no pushes to '$t'; use a branch + PR"
    done
    [ "$ctx" = 1 ] && [ "$npos" -lt 2 ] && block "bare push when git runs in another repo (-C, cd): name remote and branch" ;;
  esac
done < "$tmp"
set +f

has() { printf '%s' "$n" | grep -Eqi -- "$1"; }
has 'core\.hookspath|GIT_CONFIG' && block "do not change git hook configuration (core.hooksPath / GIT_CONFIG*)"
has 'gh +pr +merge|gh +pr +review[^|;&]*( --a| -[A-Za-z]*a)|pulls/[0-9]+/(merge|reviews)' && block "agents cannot merge or approve"
has 'gh +api[^|;&]*graphql[^|;&]*(mergePullRequest|addPullRequestReview|enablePullRequestAutoMerge|approve)' && block "agents cannot merge or approve (GraphQL)"
if has '(gh +api|curl|wget)[^|;&]*(rulesets|/protection|/environments)' && has '(-X|--request|--method)[ =]*(PUT|PATCH|POST|DELETE)| -[fFdT]| --(data|field|raw-field|input|json|upload-file)'; then block "agents cannot change rulesets, branch protection or deployment environments"; fi
has '(pwsh|powershell)(\.exe)?[^|;&]*[[:space:]]["'\'']?(-|/){1,2}(e|ec|en[a-z]*)["'\'']?[[:space:]:]+["'\'']?([A-Za-z0-9+/]{16,}={0,2}|[$`])' && block "encoded PowerShell commands are not allowed"
has '(pwsh|powershell)(\.exe)?[^|;&]*(–|—|―)' && block "pwsh/powershell with a Unicode dash (en, em, horizontal bar) is not allowed: it can hide -EncodedCommand"
has 'apply\.sh[^|;&]* apply' && block "agents cannot apply platform rulesets; a human admin runs apply"

# writes to protected paths from the shell: block-level (.sdlc, .claude, .git, mcp config) and ask-level (CODEOWNERS, .github, AGENTS.md, CLAUDE.md, .cursor)
# redirects to /dev/null, fd duplication (2>&1) and commit-message payloads are not writes
# .claude/worktrees/<name> is an ordinary working tree: replace that prefix with WT so a worktree path is not read as .claude.
# Whole command left unstripped when paths are ambiguous: a . or .. segment, cd/pushd/popd to a variable, substitution, ~ or -,
# or tools that print or resolve paths. Only a path inside the worktree (a child character after the slash) is stripped; a bare root stays .claude and is protected.
nos1="(^|[^A-Za-z0-9_.-])\\.\\.?([^A-Za-z0-9_.-]|\$)"   # any non-name char bounds a . or .. segment (incl. < > \` redirects)
nos2="(^|[[:space:];&|(])(cd|pushd|popd)([[:space:]]+[\"$sq]?[\$\`~-]|[[:space:]]*(\$|[;&|]))"
nos4='[{}*?[]'
nos3='dirname|realpath|readlink|PWD|--show-toplevel|--git-common-dir|--git-dir|GIT_DIR|GIT_WORK_TREE'
wtsed="s#(^|[^A-Za-z0-9_.-])\\.[cC][lL][aA][uU][dD][eE][/\\\\]+[wW][oO][rR][kK][tT][rR][eE][eE][sS][/\\\\]+[A-Za-z0-9_][A-Za-z0-9._-]*[/\\\\]+([^/\\\\\"$sq[:space:];&|)])#\\1WT/\\2#g"
nz=$ns
if ! printf '%s' "$ns" | grep -Eq -e "$nos1" -e "$nos2" -e "$nos3" -e "$nos4"; then
  i=0
  while [ $i -lt 10 ]; do
    nz2=$(printf '%s' "$nz" | sed -E "$wtsed")
    [ "$nz2" = "$nz" ] && break
    nz=$nz2; i=$((i+1))
  done
fi
nn=$(printf '%s' "$nz" | sed 's#[0-9]*>> */dev/null##g; s#[0-9]*> */dev/null##g; s/[0-9]*>&[0-9-]//g')
nnhas() { printf '%s' "$nn" | grep -Eq -- "$1"; }
nnhasi() { printf '%s' "$nn" | grep -Eqi -- "$1"; }
wverb='(^|[[:space:];|&(/\\"'\''`])(rm|mv|cp|ln|chmod|chown|truncate|dd|install|rsync|patch|tee|perl|python3?|ruby|node|php|touch|mkdir|vim?|nano|emacs|sponge|unlink|ed|unzip|tar|gunzip|gzip|xcopy|robocopy)(\.exe)?([[:space:];|&)"'\''`]|$)|sed[^|;&]* -[A-Za-z]*i|awk[^|;&]* -i|find[^|;&]*[[:space:]]["'\'']?-(delete|fprint|fls)|git(\.exe)?([[:space:]][^|;&]*)?[[:space:]"'\''](checkout|restore|apply|am|reset|clean|rm|mv|stash|switch|merge|pull|rebase|cherry-pick|revert|read-tree|worktree[[:space:]]+(add|remove|move|prune|lock|unlock|repair)|sparse-checkout)([[:space:]"'\''-]|$)|(curl|wget)[^|;&]* (-[A-Za-z]*[oO]|--output)'
# PowerShell/cmd writers (mklink, cmdlets, .NET file calls) always count; short aliases only when pwsh/powershell/cmd is named
pscmd='(^|[^A-Za-z0-9_-])(set-content|add-content|out-file|new-item|copy-item|move-item|remove-item|rename-item|clear-content|tee-object|invoke-webrequest|export-[a-z]+|expand-archive|set-item|-outfile|mklink|fsutil|\[(system\.)?io\.(file|directory)\])([^A-Za-z0-9_-]|$)'
pshost='(^|[^A-Za-z0-9_-])(pwsh|powershell|cmd)(\.exe)?([^A-Za-z0-9_-]|$)'
psal='(^|[[:space:];|&({`'\''"\\])(sc|ac|ni|iwr|ri|rni|mi|cpi|clc|del|erase|rd|ren|move|copy|md)(\.exe)?([[:space:];|&)}`'\''"]|$)'
# any write verb, matched case-insensitively
wr() { nnhasi "$wverb" || nnhasi "$pscmd" || { nnhasi "$pshost" && nnhasi "$psal"; }; }
prot='\.(sdlc|claude|git)([^A-Za-z0-9_-]|$)|\.gitmodules|\.mcp\.json|gitconfig|[/\\]git[/\\]config'
sens='CODEOWNERS|\.github[/\\]|AGENTS\.md|CLAUDE\.md|\.cursor'
if nnhasi "(^|[^A-Za-z0-9_.-])\\.(sdlc|claude|git)([^A-Za-z0-9_-]|\$)|\\.gitmodules|\\.mcp\\.json|gitconfig|[/\\\\]git[/\\\\]config"; then
  if wr || nnhasi ">[>|]?[[:space:]]*[^[:space:]|;&]*($prot)" || { nnhasi "(cd|pushd)[[:space:]]+[^[:space:];&|]*\\.(sdlc|claude|git)([^A-Za-z0-9_-]|\$)" && nnhas '>'; }; then
    block "possible write to a protected path (.sdlc, .claude, .git, mcp config) from the shell; ask a human"
  fi
fi
if nnhasi "$sens"; then
  if wr || nnhasi ">[>|]?[[:space:]]*[^[:space:]|;&]*($sens)"; then
    ask "Shell command may modify a sensitive file (CODEOWNERS, .github, AGENTS.md, CLAUDE.md, .cursor). A human must approve."
  fi
fi
exit 0
