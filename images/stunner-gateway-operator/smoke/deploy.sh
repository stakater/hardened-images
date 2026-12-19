#!/usr/bin/env bash
# Deploy the STUNner gateway operator for the smoke test (scripts/smoke-test.sh).
#
# The operator needs its CRDs, the Gateway API CRDs it reads its configuration
# from, and RBAC. All three come from the pinned upstream source (TEST_SOURCE):
#   - config/crd/bases: STUNner's CRDs (GatewayConfig, Dataplane, UDPRoute, ...);
#   - config/gateway-api-v<version>/crd: the Gateway API CRDs upstream ships
#     with the release, pinned by that version; of them only GatewayClass and
#     Gateway, and only where the cluster does not serve them yet (below);
#   - config/rbac/role.yaml: what the operator may do.
# Then one pod under restricted pod security, with no route to the internet.
# Its dataplane pods reach it on its configuration discovery port (13478) at
# the address STUNNER_GATEWAY_OPERATOR_ADDRESS gives, here the pod's own.
# Upstream's chart (l7mp/stunner-helm) has no release for 2.x yet, so this
# writes the pod itself; without leader election, as one replica needs none.
# Passes when the operator's pod is Ready and has not restarted.
# smoke/cleanup.sh removes what this creates outside the namespace.
# stacks/stunner deploys our operator with this script too.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
NAME=stunner-gateway-operator

# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
shopt -s nullglob
gwapi=("$SRC"/config/gateway-api-v*/crd)
shopt -u nullglob
[ -d "$SRC/config/crd/bases" ] && [ "${#gwapi[@]}" = 1 ] && [ -f "$SRC/config/rbac/role.yaml" ] || {
  echo "deploy: no CRDs, Gateway API CRDs or RBAC under $SRC/config (was the image built here, so that its source is in .ctx/?)" >&2
  exit 1
}

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

# CRDs (left in place, as the other operator tests do), a ClusterRole and
# binding named after the namespace (removed by cleanup.sh), and one pod.
# Of the Gateway API, the operator needs only GatewayClass and Gateway at v1:
# it watches Gateway API TCPRoute and UDPRoute only where the cluster serves
# them (isServed, internal/controllers/route.go), and the test routes media
# with STUNner's own UDPRoute (stunner.l7mp.io). So upstream's Gateway API
# TCPRoute and UDPRoute CRDs are not installed, and a Gateway
# API CRD is installed only where the cluster does not serve it yet; a served
# one is never changed. On OpenShift the Ingress Operator owns them and
# refuses any change (OpenShift 4.21 serves GatewayClass and Gateway itself).
crds=(-f "$SRC/config/crd/bases") established=(crd/gatewayconfigs.stunner.l7mp.io crd/dataplanes.stunner.l7mp.io crd/udproutes.stunner.l7mp.io)
missing=$(unserved gateway.networking.k8s.io/v1 gatewayclasses gateways) || {
  echo "deploy: could not read which Gateway API resources the cluster serves" >&2
  exit 1
}
for r in $missing; do
  crds+=(-f "${gwapi[0]}/gateway.networking.k8s.io_$r.yaml") established+=("crd/$r.gateway.networking.k8s.io")
done
kubectl apply --server-side "${crds[@]}" >/dev/null
kubectl wait --for=condition=Established --timeout="${TIMEOUT}s" "${established[@]}" >/dev/null
gw="already served by the cluster, left as they are"
[ -z "$missing" ] || gw="installed from $(basename "$(dirname "${gwapi[0]}")") in the pinned source"
echo "ok   - STUNner's CRDs are established; Gateway API GatewayClass and Gateway $gw"
kubectl create -f "$SRC/config/rbac/role.yaml" --dry-run=client -o json |
  jq --arg name "$NAME-$NS" '.metadata.name = $name' | kubectl apply -f - >/dev/null
jq -n --arg ns "$NS" --arg sa "$NAME" --arg name "$NAME-$NS" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: $sa, namespace: $ns } },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $name },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $name },
    subjects: [ { kind: "ServiceAccount", name: $sa, namespace: $ns } ] }
] }' | kubectl apply -f - >/dev/null

jq -n --arg name "$NAME" --arg image "$IMAGE" --argjson pod "$pod_security" --argjson sc "$container_security" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: $name, labels: { "app.kubernetes.io/name": $name, "stakater.com/no-internet": "true" } },
  spec: {
    serviceAccountName: $name, securityContext: $pod,
    initContainers: $init,
    containers: [ {
      name: "manager", image: $image, imagePullPolicy: "IfNotPresent",
      args: [ "--health-probe-bind-address=:8081" ],
      env: [ { name: "STUNNER_GATEWAY_OPERATOR_ADDRESS", valueFrom: { fieldRef: { fieldPath: "status.podIP" } } } ],
      ports: [ { containerPort: 8081 }, { containerPort: 13478 } ],
      securityContext: $sc,
      readinessProbe: { httpGet: { path: "/readyz", port: 8081 }, periodSeconds: 3, failureThreshold: 60 },
      livenessProbe: { httpGet: { path: "/healthz", port: 8081 }, periodSeconds: 10, failureThreshold: 6 }
    } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null

deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: the operator exited before becoming ready (phase $phase)" >&2
    kubectl -n "$NS" logs "$NAME" --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: the operator did not become ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs "$NAME" --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
restarts=$(kubectl -n "$NS" get pod "$NAME" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the operator restarted ($restarts)" >&2
  exit 1
}
echo "ok   - the operator is ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"
