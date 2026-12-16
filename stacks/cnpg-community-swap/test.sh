#!/usr/bin/env bash
# An existing CloudNativePG cluster leaves the community's PostgreSQL 16 for
# ours, on the same data (scripts/stack-test.sh). Story D.2, the owner's
# route for SCO: docs/planning/d2-factory-postgres-operand.md.
#
# test.bats runs once per Debian release the community's 16 is found on: 11,
# where its plain "16" tag stopped, and 13, its newest. Their C library and ICU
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
for debian in old new; do
  var=COMMUNITY_POSTGRESQL_$(tr '[:lower:]' '[:upper:]' <<<"$debian")_DEBIAN_IMAGE
  echo "--- from the community's PostgreSQL 16 on its ${debian}est Debian: ${!var:?}"
  DEBIAN=$debian COMMUNITY=${!var} TEST_REPORT_DIR="$ROOT/.ctx/test-reports/stack-cnpg-community-swap-$debian" \
    "$ROOT/scripts/bats.sh" "$HERE/test.bats" || rc=1
done
exit "$rc"
