#!/usr/bin/env bash
# Deploy for the sidecar's smoke test (scripts/smoke-test.sh). The sidecar
# runs only in PostgreSQL pods, put there by the Barman Cloud plugin, so this
# runs the plugin's own deploy (images/plugin-barman-cloud/smoke/deploy.sh:
# cert-manager, our CloudNativePG, an S3 store, the plugin, under restricted
# pod security with no route to the internet), with:
#   - the plugin: our published build, the newest digest on the approved list
#     (approved/images.yaml), or BARMAN_CLOUD_PLUGIN_IMAGE when set;
#   - the sidecar it puts into PostgreSQL pods: the image under test.
# Then the plugin's pod gets one more init container that runs the image under
# test (/manager --help, the sidecar's own binary): something in the namespace
# that runs it, so the smoke test's mutation check (T.2) has something to
# replace with the do-nothing stand-in; with the stand-in the plugin's pod
# cannot start and the functional test must fail.
# smoke/cleanup.sh removes what this creates outside the namespace.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
SIDECAR=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
PLUGIN=${BARMAN_CLOUD_PLUGIN_IMAGE:-$("$ROOT/scripts/approved.sh" newest plugin-barman-cloud)} || {
  echo "deploy: no approved plugin-barman-cloud digest (approved/images.yaml)" >&2
  exit 1
}

BARMAN_CLOUD_SIDECAR_IMAGE="$SIDECAR" TEST_IMAGE="$PLUGIN" "$ROOT/images/plugin-barman-cloud/smoke/deploy.sh" |
  sed 's/$/ (plugin: our build, fixture)/'

check=$(jq -cn --arg image "$SIDECAR" --arg uid "$uid" '{ name: "sidecar-image", image: $image,
  imagePullPolicy: "IfNotPresent", command: ["/manager", "--help"],
  securityContext: ({ allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] },
    seccompProfile: { type: "RuntimeDefault" } } + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)) }')
kubectl -n "$NS" patch deployment barman-cloud --type=json \
  -p "[{\"op\": \"add\", \"path\": \"/spec/template/spec/initContainers/-\", \"value\": $check}]" >/dev/null
kubectl -n "$NS" rollout status deployment barman-cloud --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  echo "deploy: the plugin did not become available again with the sidecar's init container" >&2
  kubectl -n "$NS" get pods -o wide >&2 || true
  exit 1
}
sidecar=$(kubectl -n "$NS" get deployment barman-cloud -o json |
  jq -r '.spec.template.spec.containers[0].env[] | select(.name == "SIDECAR_IMAGE") | .value')
[ "$sidecar" = "$SIDECAR" ] || {
  echo "deploy: the plugin would put '$sidecar' into PostgreSQL pods, not the image under test ($SIDECAR)" >&2
  exit 1
}
echo "ok   - the plugin ($PLUGIN) puts the image under test into PostgreSQL pods, and its pod runs the image's /manager"
