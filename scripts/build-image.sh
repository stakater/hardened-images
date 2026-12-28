#!/usr/bin/env bash
# Build one image the way CI does (ADR-003):
#   scripts/build-image.sh images/<name>
#
# pinned source -> Hermeto prefetch -> (a signed source archive's checks) ->
# build with the network off.
# Prints the local image reference on stdout; everything else goes to stderr.
# CTX overrides the build context directory (default .ctx/<name>).
# RELEASE sets the image's release label (default 0: not a published build).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
PLATFORM=linux/amd64 # ADR-002 rule 8

DIR=${1:?usage: build-image.sh images/<name>}
DIR=${DIR%/}
NAME=$(basename "$DIR")
ROOT=$(cd "$(dirname "$0")/.." && pwd)
CTX=${CTX:-$ROOT/.ctx/$NAME}
REF="localhost/stakater/$NAME:build"

"$ROOT/scripts/check-image.sh" "$DIR" >&2

rm -rf "$CTX" "$CTX-source-dist"
mkdir -p "$CTX"
"$ROOT/scripts/fetch-source.sh" "$DIR" "$CTX/src"
# The source carries the declared licence and nothing in 'never' (story Q.1,
# gate 6); its report goes with the evidence.
"$ROOT/scripts/check-source-licence.sh" "$DIR" "$CTX/src" "$CTX/evidence" >&2
"$ROOT/scripts/prefetch.sh" "$DIR" "$CTX"
# A Python image (ADR-003 decision 19): each shipped package's licence, from
# its own prefetched sdist; the report goes with the evidence.
[ ! -e "$DIR/pip" ] || "$ROOT/scripts/check-pip-licence.sh" "$DIR" "$CTX/hermeto-output/deps/pip" "$CTX/evidence" >&2
# An upstream's signed source archive (ADR-003 decision 20, story L.4): checked
# against the pinned commit and each bundled dependency against its origin,
# then the licence gate scans it too, deps/ included. The build unpacks the
# prefetched archive itself; the unpacked copy (beside the build context, not
# in it) is only for the checks.
ARCHIVE=""
if [ -n "$("$ENGINE" run --rm -i "$YQ_IMAGE" '.upstream.sourceDist.file // ""' <"$DIR/image.yaml")" ]; then
  "$ROOT/scripts/check-source-dist.sh" "$DIR" "$CTX/src" "$CTX/hermeto-output/deps/generic" "$CTX-source-dist" "$CTX/evidence" >&2
  ARCHIVE="$CTX-source-dist/archive"
  "$ROOT/scripts/check-source-licence.sh" "$DIR" "$ARCHIVE" "$CTX/evidence/source-dist" >&2
fi
# The compiled-in sources list (ADR-008 rev 4 and rev 6), when there are any:
# the Containerfile copies sources.spdx.json to /usr/share/<name>/.
"$ROOT/scripts/sources-sbom.sh" "$DIR" "$CTX/sources.spdx.json" "$CTX/src" "$ARCHIVE" >&2
cp "$DIR/Containerfile" "$CTX/Containerfile"
# The signing keys of build tools fetched as release tarballs (ADR-003
# decision 16, check-image rule 29): the build checks each signature offline.
[ ! -d "$DIR/keys" ] || cp -R "$DIR/keys" "$CTX/keys"

# What built it, when, and on what base (ADR-009). The commit is this
# repository's; "-dirty" marks a build from uncommitted changes.
VCS_REF=$(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)
if [ "$VCS_REF" != "unknown" ] && [ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ]; then
  VCS_REF="$VCS_REF-dirty"
fi
BUILD_DATE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
BASE_DIGEST=$(sed -n 's/^ARG BASE_TAG=.*@\(sha256:[a-f0-9]*\)$/\1/p' "$DIR/Containerfile")

"$ENGINE" build --network=none --platform "$PLATFORM" --build-arg "RELEASE=${RELEASE:-0}" \
  --build-arg "VCS_REF=$VCS_REF" --build-arg "BUILD_DATE=$BUILD_DATE" --build-arg "BASE_DIGEST=$BASE_DIGEST" -f "$CTX/Containerfile" -t "$REF" "$CTX" >&2
echo "$REF"
