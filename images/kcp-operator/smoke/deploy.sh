#!/usr/bin/env bash
# Deploy the kcp operator for the smoke test (scripts/smoke-test.sh).
#
# The operator needs its CRDs and RBAC to start, and to do anything it needs
# cert-manager (for kcp's certificates) and an etcd (for kcp's data). So this
# brings up, in the test namespace:
#   1. cert-manager, from upstream's chart, with its images pinned by digest
#      (CERT_MANAGER_*_IMAGE in tools.env). A test fixture.
#   2. one etcd member, Red Hat's hardened etcd (ETCD_IMAGE). A test fixture.
#   3. the operator under test: its CRDs and RBAC from the pinned upstream
#      source (TEST_SOURCE), and one pod under restricted pod security, with
#      no route to the internet.
# Passes when cert-manager is up, etcd answers /health, and the operator's pod
# is Ready and has not restarted. smoke/cleanup.sh removes what this creates
# outside the namespace.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

for tool in helm kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
[ -d "$SRC/config/crd/bases" ] && [ -d "$SRC/config/crd/deploy/bases" ] && [ -f "$SRC/config/rbac/role.yaml" ] || {
  echo "deploy: no CRDs or RBAC under $SRC/config (was the image built here, so that its source is in .ctx/?)" >&2
  exit 1
}

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

# 1. cert-manager (a fixture). Its chart already meets restricted pod security.
cm() { # <variable name>: repository and digest of a pinned image, as helm --set flags
  local ref=${!1:?$1 must be set (tools.env)}
  printf -- '--set=%s.repository=%s --set=%s.digest=%s' "$2" "${ref%%:*}" "$2" "${ref##*@}"
}
# shellcheck disable=SC2046 # each cm call is several flags on purpose
helm upgrade --install kcpop-cert-manager cert-manager --repo https://charts.jetstack.io --version v1.21.3 \
  --namespace "$NS" --set crds.enabled=true --set global.leaderElection.namespace="$NS" \
  $(cm CERT_MANAGER_CONTROLLER_IMAGE image) $(cm CERT_MANAGER_CAINJECTOR_IMAGE cainjector.image) \
  $(cm CERT_MANAGER_WEBHOOK_IMAGE webhook.image) $(cm CERT_MANAGER_STARTUPAPICHECK_IMAGE startupapicheck.image) \
  --wait --timeout "$((TIMEOUT * 4))s" >/dev/null
echo "ok   - cert-manager is up (fixture)"

# 2. etcd (a fixture): one member, data on an emptyDir.
jq -n --arg image "${ETCD_IMAGE:?ETCD_IMAGE must be set (tools.env)}" --arg ns "$NS" \
  --argjson pod "$pod_security" --argjson sc "$container_security" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Pod", metadata: { name: "etcd", labels: { "stakater.com/fixture": "etcd" } },
    spec: {
      automountServiceAccountToken: false, securityContext: $pod,
      containers: [ {
        name: "etcd", image: $image,
        args: [ "--name=etcd", "--data-dir=/var/lib/etcd/data",
                "--listen-client-urls=http://0.0.0.0:2379",
                ("--advertise-client-urls=http://etcd." + $ns + ".svc.cluster.local:2379"),
                "--listen-peer-urls=http://127.0.0.1:2380" ],
        ports: [ { containerPort: 2379 } ],
        securityContext: $sc,
        readinessProbe: { httpGet: { path: "/health", port: 2379 }, periodSeconds: 2 },
        volumeMounts: [ { name: "data", mountPath: "/var/lib/etcd" } ]
      } ],
      volumes: [ { name: "data", emptyDir: {} } ]
    } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "etcd" },
    spec: { selector: { "stakater.com/fixture": "etcd" }, ports: [ { port: 2379 } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/etcd --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
  echo "deploy: the etcd fixture did not become ready" >&2
  kubectl -n "$NS" logs etcd --tail=15 >&2 || true
  exit 1
}
echo "ok   - etcd answers /health (fixture: $ETCD_IMAGE)"

# 3. The operator under test: CRDs (left in place, as the other operator
# tests do), a ClusterRole and binding named after the namespace (removed by
# cleanup.sh), and one pod.
# Both sets, as upstream's own e2e run does: the operator also watches the
# "compiled" deploy.operator.kcp.io kinds and will not start without them.
kubectl apply --server-side -f "$SRC/config/crd/bases" -f "$SRC/config/crd/deploy/bases" >/dev/null
kubectl create -f "$SRC/config/rbac/role.yaml" --dry-run=client -o json |
  jq --arg name "kcp-operator-$NS" '.metadata.name = $name' | kubectl apply -f - >/dev/null
jq -n --arg ns "$NS" --arg name "kcp-operator-$NS" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "kcp-operator", namespace: $ns } },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $name },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $name },
    subjects: [ { kind: "ServiceAccount", name: "kcp-operator", namespace: $ns } ] }
] }' | kubectl apply -f - >/dev/null

jq -n --arg image "$IMAGE" --argjson pod "$pod_security" --argjson sc "$container_security" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "kcp-operator", labels: { "app.kubernetes.io/name": "kcp-operator", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", serviceAccountName: "kcp-operator", securityContext: $pod,
    initContainers: $init,
    containers: [ {
      name: "manager", image: $image, imagePullPolicy: "IfNotPresent",
      args: [ "--health-probe-bind-address=:8081" ],
      ports: [ { containerPort: 8081 } ],
      securityContext: $sc,
      readinessProbe: { httpGet: { path: "/readyz", port: 8081 }, periodSeconds: 3, failureThreshold: 60 },
      livenessProbe: { httpGet: { path: "/healthz", port: 8081 }, periodSeconds: 10, failureThreshold: 6 }
    } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null

deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod kcp-operator -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod kcp-operator -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: the operator exited before becoming ready (phase $phase)" >&2
    kubectl -n "$NS" logs kcp-operator --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: the operator did not become ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs kcp-operator --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
restarts=$(kubectl -n "$NS" get pod kcp-operator -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the operator restarted ($restarts)" >&2
  exit 1
}
echo "ok   - the operator is ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"
