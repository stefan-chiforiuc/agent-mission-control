#!/bin/sh
# Gate: SBOM. Needs syft; writes .sdlc/out/sbom.cdx.json (CycloneDX).
command -v syft >/dev/null 2>&1 || { echo "syft missing"; exit 3; }
mkdir -p .sdlc/out && syft dir:. -q -o cyclonedx-json=.sdlc/out/sbom.cdx.json && echo "sbom written" || { echo "syft failed"; exit 1; }
