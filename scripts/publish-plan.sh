#!/usr/bin/env bash
# What a publish does with an image:
#   scripts/publish-plan.sh images/<name>
#
# Prints key=value lines (also valid for $GITHUB_OUTPUT):
#   version              upstream.version
#   staging_repository   where every build is published (GHCR)
#   staging_visibility   public | private (default private)
#   openshift            true | false: false when image.yaml has
#                        test.openshiftWaiver, which the daily re-test honours
#                        too (scripts/retest-openshift.sh)
#
# Nothing about Red Hat: no image is distributed or certified through Red Hat
# (ADR-002 rev 27, story DS.5).
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
# Staging (ADR-002 rev 5). "ubi", not "certified": an image here has passed
# our checks, and nothing is certified (ADR-002 rev 27).
STAGING=${STAGING_REGISTRY:-ghcr.io/stakater/ubi}

DIR=${1:?usage: publish-plan.sh images/<name>}
# A decision from a stale checkout is not CI's decision (story Q.1, gate 4).
# shellcheck source=scripts/freshness-lib.sh
. "$(dirname "$0")/freshness-lib.sh"
assert_fresh publish-plan.sh
DIR=${DIR%/}

JSON=$("$ENGINE" run --rm -i "$YQ_IMAGE" -o=json '.' <"$DIR/image.yaml") || {
  echo "publish-plan: could not read $DIR/image.yaml" >&2
  exit 1
}
get() { printf '%s' "$JSON" | jq -r "$1 // \"\""; }

version=$(get .upstream.version)

echo "version=$version"
echo "staging_repository=$STAGING/$(get .name)"
# Private unless image.yaml declares otherwise (ADR-002 rev 6).
visibility=$(get .staging.visibility)
echo "staging_visibility=${visibility:-private}"
# The publish runs the release on OpenShift unless the image is waived.
if [ -n "$(get .test.openshiftWaiver)" ]; then
  echo "openshift=false"
else
  echo "openshift=true"
fi
