#!/bin/sh
# Run all gates from the project root. SDLC_STRICT=1 turns missing enhanced tools (exit 3) into failures.
# Writes .sdlc/out/attestation (evidence, self-reported; not proof). Exit 1 if any gate fails.
dir=$(cd "$(dirname "$0")" && pwd); strict=${SDLC_STRICT:-0}; fail=0; warn=0
for g in secrets sast deps license sbom; do
  out=$(sh "$dir/$g.sh" 2>&1); rc=$?
  case $rc in
    0) s=PASS ;;
    3) if [ "$strict" = 1 ]; then s=FAIL; fail=1; else s=WARN; warn=1; fi ;;
    *) s=FAIL; fail=1 ;;
  esac
  printf '%-5s %-8s %s\n' "$s" "$g" "$(echo "$out" | head -1)"
  [ "$s" = FAIL ] && echo "$out" | sed -n '2,120p' | sed 's/^/        /'
done
res=PASS; [ $fail -eq 1 ] && res=FAIL
mkdir -p .sdlc/out
echo "sdlc-gates: $res $(git rev-parse --short HEAD 2>/dev/null) strict=$strict warnings=$warn $(date -u +%Y-%m-%dT%H:%MZ)" | tee .sdlc/out/attestation
exit $fail
