#!/bin/sh
# Gate: static analysis. Baseline: pipe-to-shell and eval in tracked scripts/workflows/hooks. Enhanced: semgrep.
# (sast.sh itself, kit or installed copy, is excluded: it contains the patterns.)
pat='(curl|wget)[^|]*\|[ ]*(sudo )?(ba)?sh|(ba)?sh[ ]+<\([ ]*(curl|wget)|(^|;|&&|\|\|)[ ]*eval '
hits=$(git grep -nE "$pat" -- '*.sh' '*.yml' '*.yaml' 'core/hooks/*' '.claude/hooks/*' ':!core/gates/sast.sh' ':!.sdlc/gates/sast.sh' 2>&1); rc=$?
[ $rc -gt 1 ] && { echo "scan error: $hits"; exit 1; }
[ $rc -eq 0 ] && { echo "risky pattern (pipe-to-shell or eval):"; echo "$hits" | head -5; exit 1; }
command -v semgrep >/dev/null 2>&1 || { echo "baseline ok; semgrep missing"; exit 3; }
# SDLC_SEMGREP_ARGS picks the rules (default '--config auto'; CI uses '--config p/default --metrics=off': 'auto' needs metrics on)
sargs=${SDLC_SEMGREP_ARGS:---config auto}
printf '%s' "$sargs" | grep -Eq '^[A-Za-z0-9 ._/=:-]+$' || { echo "SDLC_SEMGREP_ARGS has invalid characters"; exit 1; }
# shellcheck disable=SC2086
smo=$(semgrep $sargs --error --quiet . 2>&1) || { echo "semgrep findings"; echo "$smo" | head -120; exit 1; }
echo "baseline + semgrep ok"
