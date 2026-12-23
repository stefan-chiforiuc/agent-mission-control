#!/bin/sh
# Gate: secrets. Baseline: key/token patterns in tracked files, working tree AND HEAD (history not scanned; use gitleaks).
# Enhanced: gitleaks (also scans history). Exit: 0 pass, 1 fail, 3 enhanced tool missing.
pat='AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----|ghp_[A-Za-z0-9]{36}|xox[baprs]-[A-Za-z0-9-]{10,}'
for tree in "" "$(git rev-parse -q --verify HEAD 2>/dev/null)"; do
  hits=$(git grep -IlE "$pat" $tree 2>&1); rc=$?
  [ $rc -gt 1 ] && { echo "scan error: $hits"; exit 1; }
  [ $rc -eq 0 ] && { echo "possible secret in: $(echo "$hits" | tr '\n' ' ')"; exit 1; }
done
command -v gitleaks >/dev/null 2>&1 || { echo "baseline ok; gitleaks missing"; exit 3; }
# 'gitleaks git' is the current command; 'detect' is deprecated but is all that releases before 8.19 have
if gitleaks git --help >/dev/null 2>&1; then glo=$(gitleaks git --redact --verbose --no-banner . 2>&1)
else glo=$(gitleaks detect --source . --redact --verbose --no-banner 2>&1); fi || { echo "gitleaks found issues"; echo "$glo" | head -80; exit 1; }
echo "baseline + gitleaks ok"
