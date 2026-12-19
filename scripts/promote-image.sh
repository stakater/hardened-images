#!/usr/bin/env bash
# Promote a staged digest to a release tag in another registry, once:
#   scripts/promote-image.sh <source@sha256:digest> <repository> <tag>
# stdout: <repository>@sha256:<digest>   (everything else goes to stderr)
#
# A release tag is never overwritten (ADR-002 rule 3), and a promotion can be
# resumed: the steps after the copy (signing, submission) depend on outside
# services, and a run that failed there must be able to finish its release.
#   the tag is free                    -> copy (copy-image.sh)
#   the tag holds the source's digest  -> this promotion already happened: carry on
#   the tag holds anything else        -> fail, and write nothing
# A registry that cannot be read is a failure, never "free" (list-tags.sh).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"

SRC=${1:?usage: promote-image.sh <source@sha256:digest> <repository> <tag>}
REPO=${2:?usage: promote-image.sh <source@sha256:digest> <repository> <tag>}
TAG=${3:?usage: promote-image.sh <source@sha256:digest> <repository> <tag>}

[[ "$SRC" =~ @(sha256:[a-f0-9]{64})$ ]] || {
  echo "promote-image: the source must be a digest reference (name@sha256:...), got '$SRC'" >&2
  exit 1
}
want=${BASH_REMATCH[1]}

tags=$("$(dirname "$0")/list-tags.sh" "$REPO")
if ! printf '%s\n' "$tags" | grep -qxF -- "$TAG"; then
  echo "promote-image: $REPO:$TAG is free" >&2
  exec "$(dirname "$0")/copy-image.sh" "$SRC" "$REPO" "$TAG"
fi

got=$(crane digest "$REPO:$TAG") || {
  echo "promote-image: $REPO:$TAG exists, but could not read the digest it holds. Refusing to write to it." >&2
  exit 1
}
[ "$got" = "$want" ] || {
  echo "promote-image: $REPO:$TAG already exists and holds '$got', not the staged $want. Refusing to overwrite a published release." >&2
  exit 1
}
echo "promote-image: $REPO:$TAG already holds $want. already promoted: resuming" >&2
echo "$REPO@$got"
