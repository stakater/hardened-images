#!/usr/bin/env bash
# Deploy PostgreSQL for the smoke test (scripts/smoke-test.sh).
#
# PostgreSQL serves its own protocol, not HTTP, and needs initdb first, so the
# generic smoke pod cannot run it: this starts it as one pod under restricted
# pod security (the test's UID, read-only root filesystem, no capabilities, no
# route to the internet), initdb into an emptyDir and the server with pgaudit
# and pg_stat_statements preloaded (scripts/functional-lib.sh, postgres_pod).
# Passes when the pod is Ready, has not restarted, and answers a query with
# the major it was built as. What it does is the functional test's job.
# Everything it makes is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
POD=postgres
HERE=$(cd "$(dirname "$0")" && pwd)
MAJOR=$(basename "$(dirname "$HERE")")
MAJOR=${MAJOR#postgresql-}

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
# shellcheck source=scripts/functional-lib.sh
. "$HERE/../../../scripts/functional-lib.sh"

postgres_pod "$NS" "$POD" postgres-smoke "$IMAGE" || {
  echo "deploy: PostgreSQL did not start" >&2
  kubectl -n "$NS" describe pod "$POD" | tail -15 >&2 || true
  exit 1
}
restarts=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the pod restarted ($restarts)" >&2
  exit 1
}
got=$(psql_in "$NS" "$POD" "select current_setting('server_version_num')::int / 10000")
[ "$got" = "$MAJOR" ] || {
  echo "deploy: PostgreSQL answers, but as major '$got', not $MAJOR" >&2
  exit 1
}
echo "ok   - PostgreSQL $MAJOR started and answers (UID ${TEST_RUN_AS_USER:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
