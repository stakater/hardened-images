#!/usr/bin/env bash
# Deploy the RBAC permissions operator for the smoke test (scripts/smoke-test.sh).
#
# The operator needs its CRD and RBAC to start. Both come from the pinned
# upstream source (TEST_SOURCE):
#   - deploy/crds: the SubjectPermission CRD;
#   - deploy/cluster_role.yaml: what the operator may do. Upstream grants it
#     everything (it binds any ClusterRole a SubjectPermission names, which
#     Kubernetes allows only to a holder of that role's rights), and so does
#     this test, as the product does.
# Then one pod under restricted pod security, with no route to the internet,
# with the environment upstream's deploy/operator.yaml gives it: its
# namespace and its pod's name (it takes a leader lock owned by its pod).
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
[ -d "$SRC/deploy/crds" ] && [ -f "$SRC/deploy/cluster_role.yaml" ] || {
  echo "deploy: no CRD or RBAC under $SRC/deploy (was the image built here, so that its source is in .ctx/?)" >&2
  exit 1
}

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

# The CRD (removed by cleanup.sh if this run made it), a ClusterRole and
# binding named after the namespace (removed by cleanup.sh), and one pod.
kubectl apply --server-side -f "$SRC/deploy/crds" >/dev/null
kubectl wait --for=condition=Established crd/subjectpermissions.managed.openshift.io --timeout="${TIMEOUT}s" >/dev/null
kubectl create -f "$SRC/deploy/cluster_role.yaml" --dry-run=client -o json |
  jq --arg name "rbac-permissions-operator-$NS" '.metadata.name = $name' | kubectl apply -f - >/dev/null
jq -n --arg ns "$NS" --arg name "rbac-permissions-operator-$NS" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "rbac-permissions-operator", namespace: $ns } },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $name },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $name },
    subjects: [ { kind: "ServiceAccount", name: "rbac-permissions-operator", namespace: $ns } ] }
] }' | kubectl apply -f - >/dev/null

# --metrics-bind-address=0: no controller-runtime metrics server. The
# operator's own metrics (port 8181) start regardless; the ServiceMonitor it
# then tries to create needs Prometheus Operator's CRD, and its absence is
# only logged.
jq -n --arg image "$IMAGE" --argjson pod "$pod_security" --argjson sc "$container_security" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "rbac-permissions-operator", labels: { "app.kubernetes.io/name": "rbac-permissions-operator", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", serviceAccountName: "rbac-permissions-operator", securityContext: $pod,
    initContainers: $init,
    containers: [ {
      name: "manager", image: $image, imagePullPolicy: "IfNotPresent",
      args: [ "--metrics-bind-address=0", "--health-probe-bind-address=:8081" ],
      env: [
        { name: "WATCH_NAMESPACE", value: "" },
        { name: "OPERATOR_NAME", value: "rbac-permissions-operator" },
        { name: "POD_NAME", valueFrom: { fieldRef: { fieldPath: "metadata.name" } } },
        { name: "OPERATOR_NAMESPACE", valueFrom: { fieldRef: { fieldPath: "metadata.namespace" } } }
      ],
      ports: [ { containerPort: 8081 } ],
      securityContext: $sc,
      readinessProbe: { httpGet: { path: "/readyz", port: 8081 }, periodSeconds: 3, failureThreshold: 60 },
      livenessProbe: { httpGet: { path: "/healthz", port: 8081 }, periodSeconds: 10, failureThreshold: 6 }
    } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null

deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod rbac-permissions-operator -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod rbac-permissions-operator -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: the operator exited before becoming ready (phase $phase)" >&2
    kubectl -n "$NS" logs rbac-permissions-operator --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: the operator did not become ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs rbac-permissions-operator --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
restarts=$(kubectl -n "$NS" get pod rbac-permissions-operator -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the operator restarted ($restarts)" >&2
  exit 1
}
echo "ok   - the operator is ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"
