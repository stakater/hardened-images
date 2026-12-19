#!/usr/bin/env bash
# Scaffold a new certified UBI rebuild (kind: container):
#   scripts/new-image.sh <name> <github-owner/repo> <tag> [go|rust]
# <name> must be a lowercase slug (letters, digits, hyphens). The language
# (default go) picks scripts/templates/<language>/: its Containerfile, and its
# build.yaml, the build: block of image.yaml (ADR-003 decision 13 for rust).
# Resolves the tag to its commit (ADR-003) so image.yaml is pinned from day one.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR
NAME=${1:?name}; REPO=${2:?owner/repo}; VERSION=${3:?tag}; LANG_=${4:-go}
TEMPLATES="$(dirname "$0")/templates/${LANG_}"
[[ "$LANG_" =~ ^[a-z]+$ ]] && [ -f "$TEMPLATES/Containerfile" ] && [ -f "$TEMPLATES/build.yaml" ] ||
  { echo "no template for language '$LANG_' (scripts/templates/<language>/Containerfile and build.yaml)"; exit 1; }
[[ "$NAME" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || { echo "name '$NAME' must be a lowercase slug: letters, digits and hyphens"; exit 1; }
DIR="images/${NAME}"
[ -e "$DIR" ] && { echo "$DIR exists"; exit 1; }

# Annotated tags: prefer the dereferenced commit (^{}); lightweight tags: the tag itself
COMMIT=$(git ls-remote "https://github.com/${REPO}" "refs/tags/${VERSION}^{}" | cut -f1)
[ -n "$COMMIT" ] || COMMIT=$(git ls-remote "https://github.com/${REPO}" "refs/tags/${VERSION}" | cut -f1)
[ -n "$COMMIT" ] || { echo "tag ${VERSION} not found in ${REPO}"; exit 1; }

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
  # renovate: datasource=github-tags depName=${REPO}
  version: ${VERSION}
  commit: ${COMMIT}
  # TODO upstream's published image of this version, with {version} for the
  # number in its tag (scripts/check-parity.sh compares ours with it), or noImage: <why none>
  image: TODO
  license: TODO   # ADR-002 rule 1: Apache-2.0/MIT/BSD, else legal sign-off
$(cat "$TEMPLATES/build.yaml")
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
# Staged to ghcr.io/stakater/ubi/${NAME}, private by default. To make it public,
# add 'staging: {visibility: public}' in a reviewed PR (ADR-002 rev 6).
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
echo "Then run: make verify"
