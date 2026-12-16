#!/usr/bin/env bash
# An existing server leaves a Debian PostgreSQL image for ours of the same
# major, on the same data (scripts/stack-test.sh). Story D.2, the owner's route
# for SCO and MTO: docs/planning/d2-factory-postgres-operand.md.
#
# test.bats runs a CloudNativePG cluster of the community's 16 and 18 (what SCO
# runs), each from Debian 11, where the plain "16" and "18" tags stopped, and
# from 13, its newest. official.bats runs Docker's official 18 (what MTO
# runs), without CloudNativePG. Their C library and ICU
# are older and newer than UBI 9's, so the swap goes both ways.
set -euo pipefail

CNPG=${TEST_IMAGE_CLOUDNATIVE_PG:?}
ROOT=${TEST_ROOT:?}
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"
export NS=${STACK_NAMESPACE:-stack-cnpg-swap} TIMEOUT=${TEST_TIMEOUT:-90}

# CloudNativePG reads the major from the tag; stack-test.sh tags builds ":build".
version() { "$ENGINE" run --rm -i "$YQ_IMAGE" '.upstream.version' <"$ROOT/images/postgresql-$1/image.yaml"; }
for major in 16 18; do
  var=TEST_IMAGE_POSTGRESQL_$major
  built=${!var:?}
  ref=localhost/stakater/postgresql:$(version "$major")
  for node in $(kubectl get nodes -o name | sed 's#^node/##'); do
    stored=$("$ENGINE" exec "$node" ctr -n k8s.io images ls -q | grep -E "(^|/)${built#localhost/}$" | head -n 1)
    [ -n "$stored" ] || {
      echo "FAIL - $built is not loaded on node $node" >&2
      exit 1
    }
    "$ENGINE" exec "$node" ctr -n k8s.io images tag --force "$stored" "$ref" >/dev/null
  done
  export "OURS_$major=$ref"
done

kubectl create namespace "$NS" >/dev/null
kubectl label namespace "$NS" pod-security.kubernetes.io/enforce=restricted >/dev/null
TEST_NAMESPACE=$NS TEST_IMAGE=$CNPG TEST_SOURCE=${TEST_SOURCE_CLOUDNATIVE_PG:?} TEST_RUN_AS_USER=1000680000 \
  "$ROOT/images/cloudnative-pg/smoke/deploy.sh"

rc=0
swap() { # <major> <old|new> <the community's image>
  local ours=OURS_$1 next=""
  [ "$1" = 18 ] || next=$OURS_18
  echo "--- from the community's PostgreSQL $1 on its $2est Debian: $3"
  MAJOR=$1 DEBIAN=$2 COMMUNITY=$3 OURS=${!ours} NEXT=$next TEST_REPORT_DIR="$ROOT/.ctx/test-reports/stack-cnpg-community-swap-$1-$2" \
    "$ROOT/scripts/bats.sh" "$HERE/test.bats" || rc=1
}
swap 16 old "${COMMUNITY_POSTGRESQL_OLD_DEBIAN_IMAGE:?}"
swap 16 new "${COMMUNITY_POSTGRESQL_NEW_DEBIAN_IMAGE:?}"
swap 18 old "${COMMUNITY_POSTGRESQL_NEWEST_MAJOR_OLD_DEBIAN_IMAGE:?}"
swap 18 new "${COMMUNITY_POSTGRESQL_NEWEST_MAJOR_NEW_DEBIAN_IMAGE:?}"
echo "--- from Docker's official PostgreSQL 18: ${DOCKER_POSTGRESQL_IMAGE:?}"
OURS=$OURS_18 TEST_REPORT_DIR="$ROOT/.ctx/test-reports/stack-cnpg-community-swap-official" \
  "$ROOT/scripts/bats.sh" "$HERE/official.bats" || rc=1
exit "$rc"
