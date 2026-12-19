#!/usr/bin/env bash
# Decide whether an image can be published, and where to:
#   scripts/publish-plan.sh images/<name>
#
# Prints key=value lines (also valid for $GITHUB_OUTPUT):
#   publishable  true | false   (to Red Hat; staging does not depend on it)
#   reason       why not, when false
#   staging_repository   where every build is staged (always printed)
#   staging_visibility   public | private (default private)
#   component_id, version, repository, registry_username   (Red Hat's, when publishable)
#
# An image whose redhat.componentId is still the placeholder is not publishable.
# That is a normal state while Partner Connect is pending, so it is reported,
# not treated as an error. A malformed ID is an error.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

# shellcheck source=scripts/lib.sh
. "$(dirname "$0")/lib.sh"
REGISTRY=${PUBLISH_REGISTRY:-quay.io/redhat-isv-containers}
# Staging (ADR-002 rev 5). "ubi", not "certified": an image here has passed
# our checks, not Red Hat's.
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

id=$(get .redhat.componentId)
version=$(get .upstream.version)

echo "version=$version"
echo "staging_repository=$STAGING/$(get .name)"
# Private unless image.yaml declares otherwise (ADR-002 rev 6).
visibility=$(get .staging.visibility)
echo "staging_visibility=${visibility:-private}"
# redhat.none: the image is deliberately not for Red Hat (check-image rule 13).
none=$(get .redhat.none)
case "$id" in
  "" | TODO*)
    echo "publishable=false"
    [ -z "$none" ] || {
      echo "reason=not for Red Hat: $none"
      exit 0
    }
    echo "reason=redhat.componentId is not set in $DIR/image.yaml (create the Partner Connect component first)"
    ;;
  *)
    [[ "$id" =~ ^[a-f0-9]{24}$ ]] || {
      echo "publish-plan: redhat.componentId '$id' is not a Partner Connect component ID (24 hex characters)" >&2
      exit 1
    }
    echo "publishable=true"
    echo "component_id=$id"
    echo "repository=$REGISTRY/$id"
    echo "registry_username=redhat-isv-containers+$id-robot"
    ;;
esac
