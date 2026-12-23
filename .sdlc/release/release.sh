#!/bin/sh
# Human-run release: builds a signed, verifiable bundle for an existing SIGNED tag. Native tools only: git, ssh-keygen (OpenSSH), sh.
# Usage (project root): sh release.sh --tag vX.Y.Z --key PRIVATE_KEY --identity EMAIL [--signers FILE] [--out DIR]
#                                      [--accept-unscanned] [--no-remote-check]
# Key custody is the human-only control: never give an agent a signing key. Output goes to .sdlc/out/release/<tag>/ (refuses to overwrite).
# The bundle is built in <out>.partial and renamed only when complete and self-verified.
die() { echo "release: $*" >&2; exit 1; }
nl='
'
valid() { case "$1" in *"$nl"*) return 1 ;; esac; printf '%s' "$1" | grep -Eq "$2"; }
need() { [ $# -ge 2 ] || die "missing value for $1"; }
tag=""; key=""; identity=""; signers=""; out=""; unscanned_ok=0; remote_check=1
while [ $# -gt 0 ]; do
  case "$1" in
    --tag) need "$@"; tag=$2; shift 2 ;;
    --key) need "$@"; key=$2; shift 2 ;;
    --identity) need "$@"; identity=$2; shift 2 ;;
    --signers) need "$@"; signers=$2; shift 2 ;;
    --out) need "$@"; out=$2; shift 2 ;;
    --accept-unscanned) unscanned_ok=1; shift ;;
    --no-remote-check) remote_check=0; shift ;;
    *) die "unknown option $1" ;;
  esac
done
valid "$tag" '^v?[0-9]+\.[0-9]+\.[0-9]+([-+][A-Za-z0-9.-]+)?$' || die "--tag must look like v1.2.3"
valid "$identity" '^[A-Za-z0-9._%+@-]+$' || die "--identity must be the signer principal (e.g. an email) in allowed_signers"
[ -n "$key" ] && [ -f "$key" ] || die "--key must be your SSH private key file"
[ -z "$out" ] || valid "$out" '^[A-Za-z0-9._/][A-Za-z0-9._/ -]*$' || die "--out must not start with '-' and may only contain letters, digits, space and ._/-"
command -v ssh-keygen >/dev/null 2>&1 || die "ssh-keygen (OpenSSH) is required"
git rev-parse --git-dir >/dev/null 2>&1 || die "run from the project root (a git repository)"

if [ -d .sdlc/gates ]; then gates=.sdlc/gates; else gates=core/gates; fi
[ -f "$gates/run.sh" ] || die "gates not found ($gates/run.sh)"
[ -n "$signers" ] || { [ -f .sdlc/release/allowed_signers ] && signers=.sdlc/release/allowed_signers; }
[ -n "$signers" ] && [ -f "$signers" ] || die "no allowed_signers file (pass --signers or create .sdlc/release/allowed_signers)"
if [ -f .sdlc/policy/profiles.yml ]; then prof=.sdlc/policy/profiles.yml; elif [ -f core/policy/profiles.yml ]; then prof=core/policy/profiles.yml; else prof=""; fi

hash() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | cut -d' ' -f1; else die "sha256sum or shasum required"; fi; }

# ---- 1. neither the releaser nor the tag signer may be a configured agent account
[ -n "$prof" ] || die "profiles.yml not found; cannot check that the releaser is not an agent"
agline=$(sed -n 's/^  agent_accounts:[[:space:]]*//p' "$prof" | sed 's/[[:space:]]*#.*$//' | head -1)
case "$agline" in
  "[]"|"["*"]") ;;
  *) die "agent_accounts in $prof is not a one-line list; cannot verify the releaser is human" ;;
esac
is_agent() { set -f; for a in $(printf '%s' "$agline" | tr -d '[]' | tr ',' ' ' | tr -d '\042\047'); do a=${a#@}; if [ "$a" = "$1" ]; then set +f; return 0; fi; done; set +f; return 1; }
is_agent "$identity" && die "identity '$identity' is a configured agent account; releases are human-only"

# ---- 2. clean tree, tag is an annotated SIGNED tag on HEAD
[ -z "$(git status --porcelain --untracked-files=no)" ] || die "working tree has uncommitted changes"
[ "$(git cat-file -t "refs/tags/$tag" 2>/dev/null)" = tag ] || die "tag $tag must exist and be annotated/signed (git tag -s $tag)"
commit=$(git rev-parse "$tag^{commit}")
[ "$(git rev-parse HEAD)" = "$commit" ] || die "HEAD is not the tagged commit; check out $tag first"
# verification pins the real ssh-keygen: a user-configured gpg.ssh.program must not be able to answer "good" for us
tagout=$(git -c gpg.format=ssh -c gpg.ssh.program=ssh-keygen -c "gpg.ssh.allowedSignersFile=$signers" tag -v "$tag" 2>&1) || die "tag signature is not valid for an allowed signer: $tagout"
# git prints its own status line first; the tag message follows and is attacker-influenced text, so only the first matching line counts
tagsigner=$(printf '%s\n' "$tagout" | sed -n 's/^Good "git" signature for \([^ ]*\) with.*/\1/p' | head -1)
valid "$tagsigner" '^[A-Za-z0-9._%+@-]+$' || die "could not determine the tag signer"
is_agent "$tagsigner" && die "the tag is signed by '$tagsigner', a configured agent account; releases are human-only"

# ---- 3. commit must be reachable from the default branch (fetch first: this uses the LOCAL remote-tracking ref)
if [ $remote_check -eq 1 ]; then
  def=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##'); [ -n "$def" ] || def=main
  git rev-parse --verify --quiet "refs/remotes/origin/$def" >/dev/null || die "no origin/$def to check against (fetch first, or --no-remote-check, which is recorded)"
  git merge-base --is-ancestor "$commit" "refs/remotes/origin/$def" || die "commit is not on origin/$def (run git fetch first); release only reviewed, merged commits"
fi

# ---- 4. gates: strict by default; unscanned releases are explicit and recorded
unscanned=false; strict=true
if ! SDLC_STRICT=1 sh "$gates/run.sh" >/dev/null 2>&1; then
  [ $unscanned_ok -eq 1 ] || die "strict gates failed (missing scanners count as failures). Install the scanners, or --accept-unscanned to record an unscanned release"
  sh "$gates/run.sh" >/dev/null 2>&1 || die "gates fail even without strict mode; fix them first"
  unscanned=true; strict=false
fi
attest=$(tail -1 .sdlc/out/attestation 2>/dev/null | sed 's/\\/\\\\/g; s/"/\\"/g')

# ---- 5. build the bundle in <out>.partial (never overwrite; renamed only when complete and self-verified)
name=$(basename "$(git rev-parse --show-toplevel)" | tr -c 'A-Za-z0-9._\n-' '_')
[ -n "$name" ] || name=project
ver=${tag#v}
[ -n "$out" ] || out=.sdlc/out/release/$tag
[ ! -e "$out" ] || die "$out already exists; refusing to overwrite (choose another --out)"
wd="$out.partial"
[ ! -e "$wd" ] || die "$wd exists from an earlier failed run; inspect and remove it, then retry"
mkdir -p "$wd" || die "cannot create $wd"
art="$name-$ver.tar.gz"
git archive --format=tar --prefix="$name-$ver/" "$commit" | gzip -n -9 > "$wd/$art" || die "git archive failed (partial output left in $wd)"
if command -v syft >/dev/null 2>&1; then
  # scan the ARCHIVED content, not the working tree, so the SBOM describes exactly what is released
  sd=$(mktemp -d) || die "mktemp failed"
  gzip -dc "$wd/$art" | tar -xf - -C "$sd" || die "cannot unpack the artifact for SBOM generation (partial output left in $wd)"
  syft "dir:$sd/$name-$ver" -q -o "cyclonedx-json=$wd/sbom.cdx.json" >/dev/null 2>&1 && sbom=sbom.cdx.json && sbomkind=cyclonedx || die "syft failed (partial output left in $wd)"
  rm -r "$sd"
else
  sbom=inventory.txt; sbomkind=baseline-inventory
  { echo "# baseline inventory (git blob ids of tracked files at $commit); NOT a dependency SBOM. Install syft for CycloneDX."; git ls-tree -r "$commit"; } > "$wd/$sbom"
fi
arthash=$(hash "$wd/$art")
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
gitv=$(git --version | tr -c 'A-Za-z0-9. \n' '_')
sshv=$(ssh -V 2>&1 | head -1 | tr -c 'A-Za-z0-9._, \n' '_')
rc=true; [ $remote_check -eq 1 ] || rc=false
cat > "$wd/provenance.json" <<EOF
{
  "_type": "https://in-toto.io/Statement/v1",
  "subject": [
    {
      "name": "$art",
      "digest": { "sha256": "$arthash" }
    }
  ],
  "predicateType": "urn:sdlc-kit:release:v1",
  "predicate": {
    "note": "self-attested by the releasing human; not a SLSA-verified build",
    "tag": "$tag",
    "commit": "$commit",
    "releasedBy": "$identity",
    "tagSigner": "$tagsigner",
    "builtAt": "$now",
    "gatesStrict": $strict,
    "unscanned": $unscanned,
    "remoteCheck": $rc,
    "gatesAttestation": "$attest",
    "sbomFile": "$sbom",
    "sbomKind": "$sbomkind",
    "tooling": "$gitv; $sshv"
  }
}
EOF
{ for f in "$art" "$sbom" provenance.json; do printf '%s  %s\n' "$(hash "$wd/$f")" "$f"; done; } > "$wd/SHA256SUMS"

# ---- 6. sign the checksum list, self-verify against the trusted signers, then publish the directory atomically
ssh-keygen -Y sign -f "$key" -n sdlc-release "$wd/SHA256SUMS" >/dev/null 2>&1 || die "signing failed (wrong key or passphrase?); partial output left in $wd"
ssh-keygen -Y verify -f "$signers" -I "$identity" -n sdlc-release -s "$wd/SHA256SUMS.sig" < "$wd/SHA256SUMS" >/dev/null 2>&1 \
  || die "signature does not verify for '$identity' against $signers (is your public key in allowed_signers under that identity?); partial output left in $wd"
mv "$wd" "$out" || die "cannot move $wd to $out"
echo "release: bundle written to $out"
echo "  artifact:  $art ($arthash)"
echo "  signer:    $identity   tag signer: $tagsigner"
echo "  gates:     strict=$strict unscanned=$unscanned   sbom: $sbomkind"
echo "verify with: sh $(dirname "$0")/verify.sh $out --signers $signers"
