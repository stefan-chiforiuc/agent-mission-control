#!/bin/sh
# Gate: dependencies. Baseline: CI actions must be pinned to a full commit SHA. Enhanced: osv-scanner.
bad=$(git ls-files '.github/workflows/*' | xargs grep -HnE '^[ -]*uses: *[^./][^ ]*@' 2>/dev/null | grep -vE '@[0-9a-f]{40}( |$)')
[ -n "$bad" ] && { echo "unpinned action(s):"; echo "$bad" | head -5; exit 1; }
command -v osv-scanner >/dev/null 2>&1 || { echo "baseline ok; osv-scanner missing"; exit 3; }
# osv-scanner exit codes (v2 docs): 0 clean, 1 findings, 127 error, 128 no packages found (a repo without manifests has nothing to scan)
osv-scanner scan --recursive . >/dev/null 2>&1; rc=$?
case $rc in
  0) echo "baseline + osv-scanner ok" ;;
  128) echo "baseline + osv-scanner ok (no package manifests found, nothing to scan)" ;;
  *) echo "osv-scanner findings or error (exit $rc)"; exit 1 ;;
esac
