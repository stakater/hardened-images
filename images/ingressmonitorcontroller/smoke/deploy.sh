#!/usr/bin/env bash
# Deploy IngressMonitorController for the smoke test (scripts/smoke-test.sh).
#
# The operator needs its CRD, RBAC and its configuration Secret to start. The
# CRD and the rules come from the pinned upstream source (TEST_SOURCE):
#   - config/crd/bases: the EndpointMonitor CRD;
#   - config/rbac/role.yaml: what the operator may do, given here as a Role in
#     the test namespace (WATCH_NAMESPACE scopes its cache to it), so nothing
#     but the CRD is cluster-scoped;
#   - config/rbac/secret_viewer_role.yaml: it reads its configuration Secret.
# The Secret imc-config holds config.yaml with no provider: every provider is
# a hosted service on the internet (SA-11197), and the pod has no route there.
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

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
[ -d "$SRC/config/crd/bases" ] && [ -f "$SRC/config/rbac/role.yaml" ] && [ -f "$SRC/config/rbac/secret_viewer_role.yaml" ] || {
  echo "deploy: no CRD or RBAC under $SRC/config (was the image built here, so that its source is in .ctx/?)" >&2
  exit 1
}

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

# The CRD (removed by cleanup.sh if this run made it).
kubectl apply --server-side -f "$SRC/config/crd/bases" >/dev/null
kubectl wait --for=condition=Established crd/endpointmonitors.endpointmonitor.stakater.com --timeout="${TIMEOUT}s" >/dev/null

# Upstream's rules, as Roles in the test namespace, bound to the operator's
# ServiceAccount.
for pair in role.yaml:imc-manager secret_viewer_role.yaml:imc-secret-viewer; do
  kubectl create -f "$SRC/config/rbac/${pair%%:*}" --dry-run=client -o json |
    jq --arg ns "$NS" --arg name "${pair#*:}" '[.kind = "Role" | .metadata = { name: $name, namespace: $ns },
      { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding", metadata: { name: $name, namespace: $ns },
        roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: $name },
        subjects: [ { kind: "ServiceAccount", name: "imc", namespace: $ns } ] }][]'
done | jq -s --arg ns "$NS" '{ apiVersion: "v1", kind: "List", items: ([
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "imc", namespace: $ns } },
  { apiVersion: "v1", kind: "Secret", metadata: { name: "imc-config", namespace: $ns },
    stringData: { "config.yaml": "providers: []\nenableMonitorDeletion: true\n" } }
] + .) }' | kubectl -n "$NS" apply -f - >/dev/null

# Upstream's defaults: health on :8081, no metrics server, no leader election.
jq -n --arg image "$IMAGE" --arg ns "$NS" --argjson pod "$pod_security" --argjson sc "$container_security" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "imc", labels: { "app.kubernetes.io/name": "ingressmonitorcontroller", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", serviceAccountName: "imc", securityContext: $pod,
    initContainers: $init,
    containers: [ {
      name: "manager", image: $image, imagePullPolicy: "IfNotPresent",
      args: [ "--metrics-bind-address=0", "--health-probe-bind-address=:8081" ],
      env: [
        { name: "WATCH_NAMESPACE", value: $ns },
        { name: "OPERATOR_NAMESPACE", value: $ns },
        { name: "CONFIG_SECRET_NAME", value: "imc-config" }
      ],
      ports: [ { containerPort: 8081 } ],
      securityContext: $sc,
      readinessProbe: { httpGet: { path: "/readyz", port: 8081 }, periodSeconds: 3, failureThreshold: 60 },
      livenessProbe: { httpGet: { path: "/healthz", port: 8081 }, periodSeconds: 10, failureThreshold: 6 }
    } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null

deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod imc -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod imc -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: the operator exited before becoming ready (phase $phase)" >&2
    kubectl -n "$NS" logs imc --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: the operator did not become ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs imc --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
restarts=$(kubectl -n "$NS" get pod imc -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the operator restarted ($restarts)" >&2
  exit 1
}
echo "ok   - the operator is ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"
