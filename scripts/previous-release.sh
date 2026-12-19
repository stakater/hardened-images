#!/usr/bin/env bash
# The release an upgrade test starts from (T.2 step 2):
#   scripts/previous-release.sh images/<name>
#
# Prints the newest published release of the image, of any version, by digest
# (<staging repository>@sha256:...), or nothing when none is published yet.
# Fails if the registry cannot be read: "nothing published" is never guessed.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
DIR=${1:?usage: previous-release.sh images/<name>}

die() {
  echo "previous-release: $*" >&2
  exit 1
}

repo=$("$ROOT/scripts/publish-plan.sh" "$DIR" | sed -n 's/^staging_repository=//p')
[ -n "$repo" ] || die "no staging repository for $DIR"
tags=$("$ROOT/scripts/list-tags.sh" "$repo") || die "cannot list the tags of $repo"
tag=$(printf '%s\n' "$tags" | "$ROOT/scripts/latest-release.sh" --any)
[ -n "$tag" ] || exit 0
digest=$("$ENGINE" run --rm "$CRANE_IMAGE" digest "$repo:$tag" 2>/dev/null | tail -n 1) || die "cannot read the digest of $repo:$tag"
[[ "$digest" =~ ^sha256:[a-f0-9]{64}$ ]] || die "the digest of $repo:$tag is not a digest: $digest"
echo "$repo@$digest"
