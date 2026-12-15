#!/usr/bin/env bash
# CloudNativePG on our own PostgreSQL, end to end (scripts/stack-test.sh).
# Story D.2 (SA-10360): docs/planning/d2-factory-postgres-operand.md.
#
# The same harness and cases as stacks/cnpg-redhat-postgres (D.1), with our
# postgresql-16, -17 and -18 as the operand instead of Red Hat's, and
# PG_OPERAND=factory, which turns on the cases only they can pass: pgvector,
# pgaudit, and the in-place major upgrades 16 -> 18, 16 -> 17 and 17 -> 18
# (the known-gap case is a skip here). One minor per major is built from a
# checkout, so the minor-update case is a skip too.
#
# CloudNativePG reads the major from the image's tag, which must start with
# it; stack-test.sh tags our builds ":build". So each is tagged again on the
# kind node as localhost/stakater/postgresql:<version> before the cases run.
set -euo pipefail

ROOT=${TEST_ROOT:?}
# shellcheck source=scripts/lib.sh
. "$ROOT/scripts/lib.sh"

version() { "$ENGINE" run --rm -i "$YQ_IMAGE" '.upstream.version' <"$ROOT/images/postgresql-$1/image.yaml"; }
for major in 16 17 18; do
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
  echo "ok   - PostgreSQL $major: $built as $ref"
  export "PG_REF_$major=$ref"
done

# tools.env's names for the operand images; set here, they win (lib.sh).
export POSTGRESQL_OLDER_MAJOR_IMAGE=$PG_REF_17 POSTGRESQL_OLDER_MAJOR_PREVIOUS_IMAGE=$PG_REF_17
export POSTGRESQL_OLDEST_MAJOR_IMAGE=$PG_REF_16
export POSTGRESQL_IMAGE=$PG_REF_18 POSTGRESQL_PREVIOUS_IMAGE=$PG_REF_18
export PG_OPERAND=factory STACK_REPORT_NAME=stack-cnpg-factory-postgres STACK_NAMESPACE=${STACK_NAMESPACE:-stack-cnpg-factory}
exec "$ROOT/stacks/cnpg-redhat-postgres/test.sh"
