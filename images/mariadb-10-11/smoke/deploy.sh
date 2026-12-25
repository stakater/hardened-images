#!/usr/bin/env bash
# Deploy MariaDB for the smoke test (scripts/smoke-test.sh).
#
# MariaDB serves its own protocol, not HTTP, and initialises its data
# directory on first start, so the generic smoke pod cannot run it: this
# starts it as one pod under restricted pod security (the test's UID,
# read-only root filesystem, no capabilities, no route to the internet),
# through the image's own entrypoint, with emptyDirs for the data, the socket
# and /tmp (functional/mariadb.sh, mariadb_pod). Passes when the pod is
# Ready (upstream's healthcheck.sh), has not restarted, and answers a query
# as the line it was built as. What it does is the functional test's job.
# Everything it makes is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
POD=mariadb
HERE=$(cd "$(dirname "$0")" && pwd)
# A password for this throwaway server only; nothing outside the pod uses it.
PASSWORD=smoke-$RANDOM$RANDOM

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
# shellcheck source=images/mariadb-10-11/functional/mariadb.sh
. "$HERE/../functional/mariadb.sh"
LINE=$(mariadb_line)

mariadb_pod "$NS" "$POD" mariadb-smoke "$IMAGE" "$PASSWORD" || {
  echo "deploy: MariaDB did not start" >&2
  kubectl -n "$NS" describe pod "$POD" | tail -15 >&2 || true
  exit 1
}
restarts=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the pod restarted ($restarts)" >&2
  exit 1
}
got=$(mariadb_in "$NS" "$POD" "$PASSWORD" "select version()")
case "$got" in
  "$LINE".*-MariaDB*) ;;
  *)
    echo "deploy: MariaDB answers, but as '$got', not $LINE" >&2
    exit 1
    ;;
esac
echo "ok   - MariaDB $got started and answers (UID ${TEST_RUN_AS_USER:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
