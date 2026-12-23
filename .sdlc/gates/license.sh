#!/bin/sh
# Gate: license. A LICENSE file must exist, unless the project explicitly opted out (license=none in .sdlc/config, set by installer --license none).
for f in LICENSE LICENSE.md LICENSE.txt COPYING; do [ -f "$f" ] && { echo "$f present"; exit 0; }; done
[ -f .sdlc/config ] && grep -q '^license=none$' .sdlc/config && { echo "license gate disabled in .sdlc/config (reviewed opt-out)"; exit 0; }
echo "no LICENSE file (add one, or opt out with installer --license none)"; exit 1
