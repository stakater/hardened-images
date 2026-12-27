#!/usr/bin/env bash
# Deploy HAProxy for the smoke test (scripts/smoke-test.sh).
#
# HAProxy needs a configuration and the image ships none, as upstream's does
# not, so the generic smoke pod cannot run it: this runs the image as one pod
# under restricted pod security (an arbitrary UID in group 0, read-only root
# filesystem, no capabilities, no route to the internet) with its own
# entrypoint and command, and a minimal haproxy.cfg mounted where upstream's
# image reads it (/usr/local/etc/haproxy), as a chart mounts it. Passes when
# the pod is Ready (its monitor page answers), has not restarted, and the
# haproxy in it says the version the image says it is. What HAProxy does is
# the functional test's job. Everything it makes is in the namespace, so
# there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
POD=haproxy
HERE=$(cd "$(dirname "$0")" && pwd)

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
# functional/haproxy.bash is a helper, not a shellcheck input (as memcached.bash).
# shellcheck source=/dev/null
. "$HERE/../functional/haproxy.bash"

version=$(sed -n 's/^  version: *"\{0,1\}v\{0,1\}\([^" ]*\)"\{0,1\}.*/\1/p' "$HERE/../image.yaml" | head -n 1)
[ -n "$version" ] || {
  echo "deploy: could not read upstream.version from image.yaml" >&2
  exit 1
}

cfg=$(mktemp -d)
trap 'rm -rf "$cfg"' EXIT
printf '%s\n' \
  'defaults' \
  '  mode http' \
  '  timeout connect 2s' \
  '  timeout client 10s' \
  '  timeout server 10s' \
  '' \
  'frontend health' \
  '  bind *:8404' \
  '  monitor-uri /healthz' >"$cfg/haproxy.cfg"
haproxy_config "$NS" haproxy-smoke haproxy-smoke "haproxy.cfg=$cfg/haproxy.cfg"

haproxy_pod "$NS" "$POD" haproxy-smoke "$IMAGE" haproxy-smoke || {
  echo "deploy: HAProxy did not start with its default entrypoint and command" >&2
  kubectl -n "$NS" describe pod "$POD" | tail -15 >&2 || true
  exit 1
}
restarts=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the pod restarted ($restarts)" >&2
  exit 1
}
answer=$(kubectl -n "$NS" exec "$POD" -c haproxy -- haproxy -v | head -n 1)
case "$answer" in
  "HAProxy version $version "*) ;;
  *)
    echo "deploy: haproxy -v said '$answer', not version $version" >&2
    exit 1
    ;;
esac
echo "ok   - HAProxy $version started with its default entrypoint and command and serves its monitor page (UID ${TEST_RUN_AS_USER:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
