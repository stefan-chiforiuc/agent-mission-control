#!/bin/sh
# Verify a release bundle. Trust anchor: an allowed_signers file YOU control (never one shipped inside the bundle).
# Usage: sh verify.sh BUNDLE_DIR --signers FILE [--profiles FILE | --no-agent-check] [--tag vX.Y.Z]
#                     [--allow-unscanned] [--allow-no-remote-check]
# Exit 0 only if everything checks out. Needs ssh-keygen and git.
die() { echo "verify: $*" >&2; exit 1; }
nl='
'
valid() { case "$1" in *"$nl"*) return 1 ;; esac; printf '%s' "$1" | grep -Eq "$2"; }
need() { [ $# -ge 2 ] || die "missing value for $1"; }
bundle=""; signers=""; profiles=""; agentcheck=1; tagwant=""; unscanned_ok=0; noremote_ok=0
while [ $# -gt 0 ]; do
  case "$1" in
    --signers) need "$@"; signers=$2; shift 2 ;;
    --profiles) need "$@"; profiles=$2; shift 2 ;;
    --no-agent-check) agentcheck=0; shift ;;
    --tag) need "$@"; tagwant=$2; shift 2 ;;
    --allow-unscanned) unscanned_ok=1; shift ;;
    --allow-no-remote-check) noremote_ok=1; shift ;;
    -*) die "unknown option $1" ;;
    *) [ -z "$bundle" ] || die "one bundle directory only"; bundle=$1; shift ;;
  esac
done
[ -d "$bundle" ] || die "bundle directory required"
[ -f "$signers" ] || die "--signers FILE (your trusted allowed_signers) required"
command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen (OpenSSH) is required"
hash() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | cut -d' ' -f1; else die "sha256sum or shasum required"; fi; }
fail=0; ok() { echo "ok   $1"; }; bad() { echo "FAIL $1"; fail=1; }
warn() { echo "warn $1"; }
for f in SHA256SUMS SHA256SUMS.sig provenance.json; do [ -f "$bundle/$f" ] && [ ! -L "$bundle/$f" ] || { bad "missing or symlinked $f"; echo "verify: FAILED"; exit 1; }; done

# ---- signature over SHA256SUMS by an allowed signer
signer=""
set -f
for p in $(sed 's/[[:space:]]*#.*$//' "$signers" | awk 'NF { print $1 }' | tr ',' ' '); do
  valid "$p" '^[A-Za-z0-9._%+@-]+$' || continue
  if ssh-keygen -Y verify -f "$signers" -I "$p" -n sdlc-release -s "$bundle/SHA256SUMS.sig" < "$bundle/SHA256SUMS" >/dev/null 2>&1; then signer=$p; break; fi
done
set +f
[ -n "$signer" ] && ok "signature valid, signer: $signer" || bad "no allowed signer produced a valid signature over SHA256SUMS"

# ---- signer must not be a configured agent account
if [ $agentcheck -eq 1 ] && [ -n "$signer" ]; then
  [ -n "$profiles" ] || { [ -f .sdlc/policy/profiles.yml ] && profiles=.sdlc/policy/profiles.yml; }
  if [ -z "$profiles" ] || [ ! -f "$profiles" ]; then bad "profiles.yml not found (pass --profiles, or --no-agent-check)"
  else
    agline=$(sed -n 's/^  agent_accounts:[[:space:]]*//p' "$profiles" | sed 's/[[:space:]]*#.*$//' | head -1); isagent=0
    case "$agline" in
      "[]") ;;
      "["*"]") set -f; for a in $(printf '%s' "$agline" | tr -d '[]' | tr ',' ' ' | tr -d '\042\047'); do a=${a#@}; [ "$a" = "$signer" ] && isagent=1; done; set +f ;;
      *) bad "agent_accounts is not a one-line list; cannot verify the signer is human"; isagent=0 ;;
    esac
    [ $isagent -eq 0 ] && ok "signer is not a configured agent account" || bad "signer '$signer' is a configured agent account"
  fi
fi

# ---- every listed file matches its hash; required files are listed
listed=""; mism=0
while read -r h f || [ -n "$h" ]; do
  valid "$h" '^[0-9a-f]{64}$' && valid "$f" '^[A-Za-z0-9._-]+$' || { bad "malformed line in SHA256SUMS"; mism=1; continue; }
  [ -f "$bundle/$f" ] && [ ! -L "$bundle/$f" ] || { bad "listed file missing or symlink: $f"; mism=1; continue; }
  [ "$(hash "$bundle/$f")" = "$h" ] || { bad "hash mismatch: $f"; mism=1; }
  listed="$listed $f"
done < "$bundle/SHA256SUMS"
[ $mism -eq 0 ] && ok "all listed files match SHA256SUMS"
case " $listed " in *" provenance.json "*) ;; *) bad "provenance.json is not covered by SHA256SUMS" ;; esac

# ---- provenance: parse the fixed one-key-per-line layout strictly
P="$bundle/provenance.json"
art=$(sed -n 's/^      "name": "\([A-Za-z0-9._-]*\)",$/\1/p' "$P" | head -1)
sub=$(sed -n 's/^      "digest": { "sha256": "\([0-9a-f]\{64\}\)" }$/\1/p' "$P" | head -1)
commit=$(sed -n 's/^    "commit": "\([0-9a-f]\{40\}\)",$/\1/p' "$P" | head -1)
tag=$(sed -n 's/^    "tag": "\([^"]*\)",$/\1/p' "$P" | head -1)
by=$(sed -n 's/^    "releasedBy": "\([^"]*\)",$/\1/p' "$P" | head -1)
[ -n "$art" ] && [ -n "$sub" ] && [ -n "$commit" ] && [ -n "$tag" ] && ok "provenance fields parsed (tag $tag, commit $commit)" || bad "provenance.json is malformed"
case " $listed " in *" $art "*) ;; *) bad "artifact $art is not covered by SHA256SUMS" ;; esac
[ -f "$bundle/$art" ] && [ "$(hash "$bundle/$art")" = "$sub" ] && ok "provenance subject digest matches the artifact" || bad "provenance subject digest does not match the artifact"
[ -z "$tagwant" ] || { [ "$tagwant" = "$tag" ] && ok "tag is $tagwant" || bad "bundle is for $tag, expected $tagwant"; }
sbomf=$(sed -n 's/^    "sbomFile": "\([A-Za-z0-9._-]*\)",$/\1/p' "$P" | head -1)
case " $listed " in *" $sbomf "*) [ -n "$sbomf" ] && ok "SBOM/inventory $sbomf is covered by SHA256SUMS" ;; *) bad "SBOM/inventory named in provenance ('$sbomf') is not covered by SHA256SUMS" ;; esac
[ "$by" = "$signer" ] && ok "releasedBy matches the signer" || bad "provenance releasedBy ('$by') is not the signer ('$signer')"
# git archive writes the commit id into the tar header; compare it with the provenance commit.
# This is a consistency check, NOT proof that the content equals that commit (any allowed signer controls both): rebuild from the tag to prove content.
if command -v git >/dev/null 2>&1; then
  if [ -f "$bundle/$art" ]; then
    tc=$(gzip -dc "$bundle/$art" 2>/dev/null | git get-tar-commit-id 2>/dev/null)
    [ "$tc" = "$commit" ] && ok "artifact's embedded commit id matches the provenance commit (header check, not a content proof)" || bad "artifact commit ($tc) does not match provenance commit ($commit)"
  fi
else bad "git is required to check the artifact's embedded commit id"; fi
# gates and remote check
if grep -q '^    "unscanned": true,$' "$P"; then
  [ $unscanned_ok -eq 1 ] && warn "release was made unscanned (--allow-unscanned given)" || bad "release is marked unscanned (strict gates did not pass); use --allow-unscanned to accept"
elif grep -q '^    "gatesStrict": true,$' "$P"; then ok "strict gates passed at release time"
else bad "provenance does not show strict gates"; fi
if grep -q '^    "remoteCheck": false,$' "$P"; then
  [ $noremote_ok -eq 1 ] && warn "commit was not checked against the default branch (--allow-no-remote-check given)" || bad "commit was not checked against the default branch; use --allow-no-remote-check to accept"
else ok "commit was verified to be on the default branch"; fi
[ $fail -eq 0 ] && { echo "verify: OK"; exit 0; } || { echo "verify: FAILED"; exit 1; }
