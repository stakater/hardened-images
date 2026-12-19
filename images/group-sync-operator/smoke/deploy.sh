#!/usr/bin/env bash
# Deploy the group sync operator for the smoke test (scripts/smoke-test.sh).
#
# The operator needs its CRD, OpenShift's Group CRD and RBAC to start. All
# three come from the pinned upstream source (TEST_SOURCE):
#   - config/crd/bases: the GroupSync CRD;
#   - config/testing/user.openshift.io_groups.yaml: the Group CRD
#     (user.openshift.io/v1) upstream uses for its own tests, because kind has
#     no OpenShift API. On OpenShift the API server serves Group itself;
#   - config/rbac/role.yaml: what the operator may do.
# Then one pod under restricted pod security, with no route to the internet.
# Upstream's chart adds kube-rbac-proxy in front of the metrics; that sidecar
# is not part of this image (issue #134), so metrics are off here.
# Passes when the operator's pod is Ready and has not restarted.
# smoke/cleanup.sh removes what this creates outside the namespace.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
groups_crd="$SRC/config/testing/user.openshift.io_groups.yaml"
[ -d "$SRC/config/crd/bases" ] && [ -f "$groups_crd" ] && [ -f "$SRC/config/rbac/role.yaml" ] || {
  echo "deploy: no CRDs or RBAC under $SRC/config (was the image built here, so that its source is in .ctx/?)" >&2
  exit 1
}

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

# CRDs (left in place, as the other operator tests do), a ClusterRole and
# binding named after the namespace (removed by cleanup.sh), and one pod.
# OpenShift serves Group itself (openshift-apiserver), so its CRD is installed
# only where nothing serves it yet (kind); a CRD there would shadow nothing
# and be left behind.
crds=(-f "$SRC/config/crd/bases") established=(crd/groupsyncs.redhatcop.redhat.io)
if ! kubectl api-resources --api-group=user.openshift.io -o name 2>/dev/null | grep -qx groups.user.openshift.io; then
  crds+=(-f "$groups_crd") established+=(crd/groups.user.openshift.io)
fi
kubectl apply --server-side "${crds[@]}" >/dev/null
kubectl wait --for=condition=Established "${established[@]}" --timeout="${TIMEOUT}s" >/dev/null
kubectl create -f "$SRC/config/rbac/role.yaml" --dry-run=client -o json |
  jq --arg name "group-sync-operator-$NS" '.metadata.name = $name' | kubectl apply -f - >/dev/null
jq -n --arg ns "$NS" --arg name "group-sync-operator-$NS" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "group-sync-operator", namespace: $ns } },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $name },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $name },
    subjects: [ { kind: "ServiceAccount", name: "group-sync-operator", namespace: $ns } ] }
] }' | kubectl apply -f - >/dev/null

# --metrics-addr=0: no metrics server. Upstream serves them over TLS for its
# kube-rbac-proxy sidecar, which is not part of this image.
jq -n --arg image "$IMAGE" --argjson pod "$pod_security" --argjson sc "$container_security" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "group-sync-operator", labels: { "app.kubernetes.io/name": "group-sync-operator", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", serviceAccountName: "group-sync-operator", securityContext: $pod,
    initContainers: $init,
    containers: [ {
      name: "manager", image: $image, imagePullPolicy: "IfNotPresent",
      args: [ "--metrics-addr=0", "--health-probe-bind-address=:8081" ],
      ports: [ { containerPort: 8081 } ],
      securityContext: $sc,
      readinessProbe: { httpGet: { path: "/readyz", port: 8081 }, periodSeconds: 3, failureThreshold: 60 },
      livenessProbe: { httpGet: { path: "/healthz", port: 8081 }, periodSeconds: 10, failureThreshold: 6 }
    } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null

deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod group-sync-operator -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod group-sync-operator -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: the operator exited before becoming ready (phase $phase)" >&2
    kubectl -n "$NS" logs group-sync-operator --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: the operator did not become ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs group-sync-operator --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
restarts=$(kubectl -n "$NS" get pod group-sync-operator -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the operator restarted ($restarts)" >&2
  exit 1
}
echo "ok   - the operator is ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"
