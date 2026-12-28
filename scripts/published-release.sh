#!/usr/bin/env bash
# The newest published release of an image's current upstream version:
#   scripts/published-release.sh images/<name>
# Prints <staging repository>:<tag>, or nothing when that version has no
# release yet. Fails when it cannot look (the registry did not answer): that is
# never "nothing published".
#
# Used by scripts/retest-image.sh (what to re-test) and
# scripts/retest-resolve.sh (whether a pull request can re-test an image or
# must build it, story DX.4).
#
# For tests/run.sh only: PUBLISHED_TAGS=<file> is read as the registry's tags.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

DIR=${1:?usage: published-release.sh images/<name>}
ROOT=$(cd "$(dirname "$0")/.." && pwd)

plan=$("$ROOT/scripts/publish-plan.sh" "$DIR")
repo=$(printf '%s\n' "$plan" | sed -n 's/^staging_repository=//p')
version=$(printf '%s\n' "$plan" | sed -n 's/^version=//p')
[ -n "$repo" ] && [ -n "$version" ] || {
  echo "published-release: publish-plan.sh gave no repository or version for $DIR" >&2
  exit 1
}
if [ -n "${PUBLISHED_TAGS:-}" ]; then
  tags=$(cat "$PUBLISHED_TAGS")
else
  tags=$("$ROOT/scripts/list-tags.sh" "$repo")
fi
tag=$(printf '%s\n' "$tags" | "$ROOT/scripts/latest-release.sh" "$version")
[ -z "$tag" ] || echo "$repo:$tag"
