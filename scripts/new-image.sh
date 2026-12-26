#!/usr/bin/env bash
# Scaffold a new certified UBI rebuild (kind: container):
#   scripts/new-image.sh <name> <github-owner/repo> <tag | commit> [go|rust|python]
# <name> must be a lowercase slug (letters, digits, hyphens). The language
# (default go) picks scripts/templates/<language>/: its Containerfile, and its
# build.yaml, the build: block of image.yaml (ADR-003 decision 13 for rust,
# decision 19 for python; build.yaml may hold __NAME__).
# Resolves the tag to its commit (ADR-003) so image.yaml is pinned from day one.
# Given a full commit instead (an upstream with no release, ADR-002 rev 16 and
# 25), it clones upstream and names the commit by its snapshot name,
# v<base>_git<UTC date>.<hash> (scripts/snapshot-version.sh). UPSTREAM_GIT_URL
# overrides where upstream is read from (the tests use a local repository).
# It writes only images/<name>/: an admission edits no shared file, so two
# made from the same commit merge in either order (story DX.6, tests/run.sh
# "admissions").
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
NAME=${1:?name}; REPO=${2:?owner/repo}; VERSION=${3:?tag or commit}; LANG_=${4:-go}
URL=${UPSTREAM_GIT_URL:-https://github.com/${REPO}}
TEMPLATES="$(dirname "$0")/templates/${LANG_}"
[[ "$LANG_" =~ ^[a-z]+$ ]] && [ -f "$TEMPLATES/Containerfile" ] && [ -f "$TEMPLATES/build.yaml" ] ||
  { echo "no template for language '$LANG_' (scripts/templates/<language>/Containerfile and build.yaml)"; exit 1; }
[[ "$NAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || { echo "name '$NAME' must be a lowercase slug: letters, digits and hyphens"; exit 1; }
DIR="images/${NAME}"
[ -e "$DIR" ] && { echo "$DIR exists"; exit 1; }

RENOVATE="datasource=github-tags depName=${REPO}"
if [[ "$VERSION" =~ ^[0-9a-f]{40}$ ]]; then
  # An untagged commit: its snapshot name, from a full clone (history and tags).
  COMMIT=$VERSION
  CLONE=$(mktemp -d)
  trap 'rm -rf "$CLONE"' EXIT
  git clone -q --filter=blob:none --no-checkout "$URL" "$CLONE" || { echo "could not clone ${URL}"; exit 1; }
  VERSION=$("$(dirname "$0")/snapshot-version.sh" "$CLONE" "$COMMIT") || { echo "commit ${COMMIT} not found in ${REPO}"; exit 1; }
  # Renovate cannot derive a snapshot name, and leaves it alone (renovate.json).
  RENOVATE="datasource=git-refs depName=https://github.com/${REPO}"
else
  # Annotated tags: prefer the dereferenced commit (^{}); lightweight tags: the tag itself
  COMMIT=$(git ls-remote "$URL" "refs/tags/${VERSION}^{}" | cut -f1)
  [ -n "$COMMIT" ] || COMMIT=$(git ls-remote "$URL" "refs/tags/${VERSION}" | cut -f1)
  [ -n "$COMMIT" ] || { echo "tag ${VERSION} not found in ${REPO}"; exit 1; }
fi

mkdir -p "$DIR"

cat > "$DIR/image.yaml" <<EOF
kind: container
name: ${NAME}
displayName: Stakater build of ${NAME}
summary: TODO one-line summary
description: >-
  TODO description. Rebuilt by Stakater from upstream source on Red Hat UBI.
tags: []   # TODO catalog search terms, lowercase slugs (ADR-009)
upstream:
  repo: https://github.com/${REPO}
  # renovate: ${RENOVATE}
  version: ${VERSION}
  commit: ${COMMIT}
  # TODO upstream's published image of this version, with {version} for the
  # number in its tag (scripts/check-parity.sh compares ours with it), or noImage: <why none>
  image: TODO
  license: TODO   # ADR-002 rule 1: docs/licences.yaml; ask-first needs the owner's sign-off in docs/licences/images/${NAME}.yaml (rule 37)
$(sed -e "s#__NAME__#${NAME}#g" "$TEMPLATES/build.yaml")
test:
  command: []   # TODO arguments that make the image start and exit 0, e.g. ["--help"]
smoke:
  port: 0        # TODO the port the image serves HTTP on
  path: /healthz # TODO a path that answers 2xx when the image is healthy
redhat:
  componentId: "TODO-PARTNER-CONNECT-COMPONENT-ID"
# TODO the Helm charts that deploy this image (rule 36, story T.3): name,
# chart (oci:// or https:// with repoChart) + version + digest, or source:
# <path in the upstream source> + version; image: { repository, tag } values
# paths; helmTest. Or chartsWaiver: { reason, until } at most 30 days ahead.
charts: []
# Staged to ghcr.io/stakater/ubi/${NAME}, private. Never public: customers get
# it from the distribution channel (ADR-002 rev 23).
consumers: []
EOF

# The Containerfile comes from a template, not from another image.
TEMPLATE="$TEMPLATES/Containerfile"
sed -e "s#__NAME__#${NAME}#g" -e "s#__REPO__#${REPO}#g" \
    -e "s#__VERSION__#${VERSION}#g" -e "s#__COMMIT__#${COMMIT}#g" \
  "$TEMPLATE" > "$DIR/Containerfile"
echo "Scaffolded $DIR (${VERSION} @ ${COMMIT})."
echo "Now fill in every TODO in $DIR/image.yaml and $DIR/Containerfile:"
echo "  licence, tags, test.command, smoke (port and path), the toolchain tag (GO_TAG or RUST_TAG, as upstream builds), main package or binary and build flags, labels, /licenses files, build.prefetch."
echo "An ask-first licence (docs/licences.yaml): the owner's sign-off goes in docs/licences/images/${NAME}.yaml, from scripts/templates/licence.yaml (rule 37, story DX.6)."
echo "A test-fixture pin only this image's tests use goes in $DIR/test-pins.env (the format of tools.env), never in tools.env (story DX.6)."
[ "$LANG_" != python ] || echo "A Python application: set build.python (upstreamLock or requires), then write pip/ with scripts/pip-lock.sh $DIR (ADR-003 decision 19)."
echo "Then run: make verify"
