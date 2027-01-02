#!/usr/bin/env bash
# Deploy the Azure workload identity operator for the smoke test
# (scripts/smoke-test.sh).
#
# The operator needs its CRDs and RBAC to start. Both come from the pinned
# upstream source (TEST_SOURCE):
#   - config/crd/bases: the Issuer, WorkloadIdentity and WorkloadIdentityOutput
#     CRDs;
#   - config/rbac/role.yaml: what the operator may do (read Secrets and
#     ConfigMaps, manage ServiceAccounts and its own resources), without its
#     rules on OpenShift's cluster Authentication (config.openshift.io). Only
#     the Issuer controller uses them, to point the cluster's service account
#     issuer at Azure; this test makes no Issuer, and a test on the shared
#     OpenShift cluster must not be able to change its authentication.
# Then one pod under restricted pod security, with no route to the internet.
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
NAME=azure-workload-identity-operator

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
[ -d "$SRC/config/crd/bases" ] && [ -f "$SRC/config/rbac/role.yaml" ] || {
  echo "deploy: no CRDs or RBAC under $SRC/config (was the image built here, so that its source is in .ctx/?)" >&2
  exit 1
}
# Every kubectl call has a deadline of its own.
k() { kubectl --request-timeout=30s "$@"; }

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

# The CRDs (removed by cleanup.sh if this run made them), a ClusterRole and
# binding named after the namespace (removed by cleanup.sh), and one pod.
k apply --server-side -f "$SRC/config/crd/bases" >/dev/null
for crd in issuers workloadidentities workloadidentityoutputs; do
  k wait --for=condition=Established "crd/$crd.workloadidentity.stakater.com" --timeout="${TIMEOUT}s" >/dev/null
done
k create -f "$SRC/config/rbac/role.yaml" --dry-run=client -o json |
  jq --arg name "$NAME-$NS" '.metadata.name = $name
    | .rules |= map(select((.apiGroups // []) | index("config.openshift.io") | not))' |
  k apply -f - >/dev/null
jq -n --arg ns "$NS" --arg name "$NAME-$NS" --arg sa "$NAME" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: $sa, namespace: $ns } },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $name },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $name },
    subjects: [ { kind: "ServiceAccount", name: $sa, namespace: $ns } ] }
] }' | k apply -f - >/dev/null

# Upstream's defaults: no metrics server (--metrics-bind-address=0; upstream
# serves metrics only when its kustomize overlay asks), probes on :8081, no
# leader election.
jq -n --arg image "$IMAGE" --arg name "$NAME" --argjson pod "$pod_security" --argjson sc "$container_security" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: $name, labels: { "app.kubernetes.io/name": $name, "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", serviceAccountName: $name, securityContext: $pod,
    initContainers: $init,
    containers: [ {
      name: "manager", image: $image, imagePullPolicy: "IfNotPresent",
      args: [ "--metrics-bind-address=0", "--health-probe-bind-address=:8081" ],
      ports: [ { containerPort: 8081 } ],
      securityContext: $sc,
      readinessProbe: { httpGet: { path: "/readyz", port: 8081 }, periodSeconds: 3, failureThreshold: 60 },
      livenessProbe: { httpGet: { path: "/healthz", port: 8081 }, periodSeconds: 10, failureThreshold: 6 }
    } ]
  } }' | k -n "$NS" apply -f - >/dev/null

deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(k -n "$NS" get pod "$NAME" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(k -n "$NS" get pod "$NAME" -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: the operator exited before becoming ready (phase $phase)" >&2
    k -n "$NS" logs "$NAME" --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: the operator did not become ready within $((TIMEOUT * 2))s" >&2
    k -n "$NS" logs "$NAME" --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
restarts=$(k -n "$NS" get pod "$NAME" -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the operator restarted ($restarts)" >&2
  exit 1
}
echo "ok   - the operator is ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"
