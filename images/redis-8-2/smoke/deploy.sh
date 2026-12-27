#!/usr/bin/env bash
# Deploy Redis for the smoke test (scripts/smoke-test.sh).
#
# Redis serves its own protocol, not HTTP, so the generic smoke pod cannot
# ask it anything: this runs the image as one pod under restricted pod
# security (an arbitrary UID in group 0, read-only root filesystem, no
# capabilities, no route to the internet), with an emptyDir at /data (its
# working directory) and no arguments: the image's own command,
# redis-server. Passes when the pod is Ready (redis-cli PING answers) and has
# not restarted, PING answers PONG and INFO server names the version the
# image says it is. What Redis does is the functional test's job. Everything
# it makes is in the namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
POD=redis
HERE=$(cd "$(dirname "$0")" && pwd)

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
# functional/redis.bash is a helper, not a shellcheck input (as flux.bash).
# shellcheck source=/dev/null
. "$HERE/../functional/redis.bash"

version=$(sed -n 's/^  version: *"\{0,1\}\([^" ]*\)"\{0,1\}.*/\1/p' "$HERE/../image.yaml" | head -n 1)
[ -n "$version" ] || {
  echo "deploy: could not read upstream.version from image.yaml" >&2
  exit 1
}

redis_pod "$NS" "$POD" redis-smoke "$IMAGE" "" || {
  echo "deploy: Redis did not start with its default command" >&2
  kubectl -n "$NS" describe pod "$POD" | tail -15 >&2 || true
  exit 1
}
restarts=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the pod restarted ($restarts)" >&2
  exit 1
}
pong=$(redis_cli "$NS" "$POD" PING)
[ "$pong" = PONG ] || {
  echo "deploy: PING answered '$pong', not PONG" >&2
  exit 1
}
info=$(redis_cli "$NS" "$POD" INFO server | tr -d '\r')
printf '%s\n' "$info" | grep -qx "redis_version:$version" || {
  echo "deploy: INFO server does not say redis_version:$version" >&2
  printf '%s\n' "$info" | head -5 >&2
  exit 1
}
echo "ok   - Redis $version started with its default command and answers PING (UID ${TEST_RUN_AS_USER:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
