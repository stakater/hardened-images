#!/usr/bin/env bash
# Deploy Valkey with its modules for the smoke test (scripts/smoke-test.sh).
#
# Valkey serves its own protocol, not HTTP, so the generic smoke pod cannot
# ask it anything: this runs the image as one pod under restricted pod
# security (an arbitrary UID in group 0, read-only root filesystem, no
# capabilities, no route to the internet), with an emptyDir at /data (its
# working directory) and no arguments: the image's own default command, which
# loads both modules (story L.2a). Valkey exits if a module does not load, so
# the pod is Ready only once both loaded and the server answers PING
# (scripts/functional-lib.sh, valkey_pod). Passes when the pod is Ready and
# has not restarted, and MODULE LIST names json and search. What the modules
# do is the functional test's job. Everything it makes is in the namespace,
# so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
POD=valkey

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"

valkey_pod "$NS" "$POD" valkey-smoke "$IMAGE" || {
  echo "deploy: Valkey did not start with its default command (both modules loaded)" >&2
  kubectl -n "$NS" describe pod "$POD" | tail -15 >&2 || true
  exit 1
}
restarts=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the pod restarted ($restarts)" >&2
  exit 1
}
modules=$(valkey_cli "$NS" "$POD" MODULE LIST)
echo "MODULE LIST: $(printf '%s' "$modules" | tr '\n' ' ')"
for module in json search; do
  printf '%s\n' "$modules" | grep -qx "$module" || {
    echo "deploy: Valkey runs, but MODULE LIST does not name $module" >&2
    exit 1
  }
done
kubectl -n "$NS" logs "$POD" -c valkey | grep -i module || true
echo "ok   - Valkey started with its default command and loaded json and search (UID ${TEST_RUN_AS_USER:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
