#!/usr/bin/env bash
# Promote an image from one registry to another, by digest:
#   scripts/copy-image.sh <source@sha256:digest> <repository> [<tag>]
# stdout: <repository>@sha256:<digest>   (everything else goes to stderr)
#
# Copies the manifest and layers as they are, so the image that was staged and
# tested is byte for byte the image that is certified (ADR-002 rev 5). Fails
# unless the destination ends up with exactly the source digest. With no tag
# the copy is by digest only: the tag comes after signing (ADR-002 rule 3,
# rev 17), from promote-image.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

SRC=${1:?usage: copy-image.sh <source@sha256:digest> <repository> [<tag>]}
REPO=${2:?usage: copy-image.sh <source@sha256:digest> <repository> [<tag>]}
TAG=${3:-}

[[ "$SRC" =~ @(sha256:[a-f0-9]{64})$ ]] || {
  echo "copy-image: the source must be a digest reference (name@sha256:...), got '$SRC'" >&2
  exit 1
}
want=${BASH_REMATCH[1]}
DST="$REPO@$want"
[ -z "$TAG" ] || DST="$REPO:$TAG"

crane copy "$SRC" "$DST" >&2 || {
  echo "copy-image: could not copy $SRC to $DST" >&2
  exit 1
}
# GHCR can answer a read of a tag it has just written with 404
# MANIFEST_UNKNOWN for a moment (publish run 52250133188, SA-11004): that
# answer, and only that one, is read again, a bounded number of times. Any
# other error fails at once; the digest comparison below still decides.
err=$(mktemp)
trap 'rm -f "$err"' EXIT
attempt=1
until got=$(crane digest "$DST" 2>"$err"); do
  cat "$err" >&2
  if ! grep -q MANIFEST_UNKNOWN "$err" || [ "$attempt" -ge 5 ]; then
    echo "copy-image: copied, but could not read the digest of $DST" >&2
    exit 1
  fi
  echo "copy-image: the registry does not serve $DST yet (read $attempt of 5); reading again" >&2
  sleep $((attempt * ${COPY_READBACK_SECONDS:-3}))
  attempt=$((attempt + 1))
done
[ "$got" = "$want" ] || {
  echo "copy-image: digest changed in transit: source $want, destination $got" >&2
  exit 1
}
echo "$REPO@$got"
