#!/usr/bin/env bash
# Deploy memcached for the smoke test (scripts/smoke-test.sh).
#
# memcached serves its own protocol, not HTTP, so the generic smoke pod
# cannot ask it anything: this runs the image as one pod under restricted pod
# security (an arbitrary UID in group 0, read-only root filesystem, no
# capabilities, no route to the internet) with no arguments: the image's own
# command, memcached. Passes when the pod is Ready (port 11211 accepts a
# connection) and has not restarted, and memcached answers the version
# command with the version the image says it is. What memcached does is the
# functional test's job. Everything it makes is in the namespace, so there
# is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
POD=memcached
HERE=$(cd "$(dirname "$0")" && pwd)

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
# functional/memcached.bash is a helper, not a shellcheck input (as redis.bash).
# shellcheck source=/dev/null
. "$HERE/../functional/memcached.bash"

version=$(sed -n 's/^  version: *"\{0,1\}\([^" ]*\)"\{0,1\}.*/\1/p' "$HERE/../image.yaml" | head -n 1)
[ -n "$version" ] || {
  echo "deploy: could not read upstream.version from image.yaml" >&2
  exit 1
}

memcached_pod "$NS" "$POD" memcached-smoke "$IMAGE" || {
  echo "deploy: memcached did not start with its default command" >&2
  kubectl -n "$NS" describe pod "$POD" | tail -15 >&2 || true
  exit 1
}
restarts=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the pod restarted ($restarts)" >&2
  exit 1
}
# Asked from inside its own pod, over its own port.
answer=$(memcached_text "$NS" "$POD" memcached 127.0.0.1 'version\r\n')
[ "$answer" = "VERSION $version" ] || {
  echo "deploy: the version command answered '$answer', not 'VERSION $version'" >&2
  exit 1
}
echo "ok   - memcached $version started with its default command and answers the version command (UID ${TEST_RUN_AS_USER:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
