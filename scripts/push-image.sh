#!/usr/bin/env bash
# Push a locally built image by its digest, with no tag, and print the
# reference:
#   scripts/push-image.sh <local-ref> <repository>
# stdout: <repository>@sha256:<digest>   (everything else goes to stderr)
#
# No release tag exists until the image is signed and attested (ADR-002
# rule 3, rev 17): the tag is made afterwards, by promote-image.sh. The engine
# cannot push without a tag, so the image is saved and crane pushes the
# manifest by the digest it reads from the archive (OCI distribution allows a
# PUT by digest). The same image saved again gives the same digest, so a
# second push is a no-op.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

[ "$#" -eq 2 ] || {
  echo "usage: push-image.sh <local-ref> <repository> (no tag: the tag comes after signing)" >&2
  exit 1
}
REF=$1
REPO=$2

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
"$ENGINE" save -o "$dir/image.tar" "$REF" >&2
# crane's image runs as a non-root user; mktemp -d makes the directory 0700.
chmod a+rx "$dir"
chmod a+r "$dir/image.tar"
digest=$(CRANE_MOUNT="$dir:/work:ro" crane digest --tarball /work/image.tar)
[[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || {
  echo "push-image: could not read the digest of $REF (got '$digest')" >&2
  exit 1
}
CRANE_MOUNT="$dir:/work:ro" crane push /work/image.tar "$REPO@$digest" >&2
echo "$REPO@$digest"
