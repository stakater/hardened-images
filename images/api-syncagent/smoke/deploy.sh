#!/usr/bin/env bash
# Deploy the kcp API sync agent for the smoke test (scripts/smoke-test.sh).
#
# The agent cannot run alone: it publishes APIs of the cluster it runs in (the
# "service cluster") into a kcp workspace, so it needs a kcp, an APIExport
# there to fill, a kubeconfig for it, and its own CRD (PublishedResource) and
# RBAC on the service cluster. This brings up, in the test namespace:
#   1. kcp, our own build (KCP_IMAGE in tools.env), as one pod under
#      restricted pod security with an emptyDir for its data, and a Service
#      "kcp" in front of it. A test fixture.
#   2. in kcp: a workspace "provider" holding the APIExport "syncagent-smoke"
#      and its APIExportEndpointSlice, which the agent is to serve.
#   3. the agent under test: the PublishedResource CRD from the pinned
#      upstream source (TEST_SOURCE), a ClusterRole and binding named after
#      the namespace (the agent watches CRDs and its resources cluster-wide),
#      kcp's admin kubeconfig pointed at the provider workspace as a Secret,
#      and one pod under restricted pod security, with no route to the
#      internet.
# Passes when kcp answers /readyz, the agent's pod is Ready and has not
# restarted, and the agent has taken the APIExport (its name annotation).
# smoke/cleanup.sh removes what this creates outside the namespace.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
KCP=${KCP_IMAGE:?KCP_IMAGE must be set (tools.env)}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
CRD="$SRC/deploy/crd/kcp.io/syncagent.kcp.io_publishedresources.yaml"
EXPORT=syncagent-smoke

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
[ -f "$CRD" ] || {
  echo "deploy: no PublishedResource CRD at $CRD (was the image built here, so that its source is in .ctx/?)" >&2
  exit 1
}

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), fsGroup: 0 } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

wait_ready() { # <pod> <seconds>: until Ready; fails at once if it exits
  local pod=$1 deadline=$(($(date +%s) + $2)) ready phase
  while :; do
    ready=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    phase=$(kubectl -n "$NS" get pod "$pod" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [ "$ready" = "True" ] && return 0
    case "$phase" in Failed | Succeeded)
      echo "deploy: $pod exited before becoming ready (phase $phase)" >&2
      kubectl -n "$NS" logs "$pod" --tail=20 >&2 || true
      return 1
      ;;
    esac
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "deploy: $pod did not become ready within $2s" >&2
      kubectl -n "$NS" logs "$pod" --tail=20 >&2 || true
      return 1
    fi
    sleep 3
  done
}

# 1. kcp (a fixture). Its shard URL is the Service's name, so the
# APIExportEndpointSlice kcp writes points the agent at an address it can
# reach. Its self-signed serving certificate names "localhost", which the
# agent's kubeconfig asks for (tls-server-name).
jq -n --arg image "$KCP" --arg ns "$NS" --argjson pod "$pod_security" --argjson sc "$container_security" '{
  apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "Service", metadata: { name: "kcp" },
    spec: { selector: { "stakater.com/fixture": "kcp" }, publishNotReadyAddresses: true,
            ports: [ { port: 6443, targetPort: 6443 } ] } },
  { apiVersion: "v1", kind: "Pod", metadata: { name: "kcp", labels: { "stakater.com/fixture": "kcp" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false, securityContext: $pod,
      containers: [ {
        name: "kcp", image: $image, imagePullPolicy: "IfNotPresent",
        args: [ "start", "--root-directory=/data", ("--shard-base-url=https://kcp." + $ns + ".svc:6443") ],
        ports: [ { containerPort: 6443 } ],
        securityContext: $sc,
        readinessProbe: { httpGet: { path: "/readyz", port: 6443, scheme: "HTTPS" }, periodSeconds: 3, timeoutSeconds: 5, failureThreshold: 100 },
        volumeMounts: [ { name: "data", mountPath: "/data" } ]
      } ],
      volumes: [ { name: "data", emptyDir: {} } ]
    } }
] }' | kubectl -n "$NS" apply -f - >/dev/null
wait_ready kcp $((TIMEOUT * 2))
echo "ok   - kcp answers /readyz (fixture: $KCP)"

# 2. The APIExport in kcp, through a port-forward, with the admin kubeconfig
# kcp writes into its data directory.
WORK=$(mktemp -d)
PF_PID=""
finish() {
  [ -z "$PF_PID" ] || kill "$PF_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap finish EXIT
kubectl -n "$NS" exec kcp -- cat /data/admin.kubeconfig >"$WORK/admin.kubeconfig"
kubectl -n "$NS" port-forward pod/kcp :6443 >"$WORK/pf.log" 2>&1 &
PF_PID=$!
PORT=""
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
  PORT=$(sed -n 's/^Forwarding from 127\.0\.0\.1:\([0-9]*\) .*/\1/p' "$WORK/pf.log" | head -n 1)
  [ -z "$PORT" ] || break
  sleep 1
done
[ -n "$PORT" ] || {
  echo "deploy: could not forward a port to kcp" >&2
  cat "$WORK/pf.log" >&2
  exit 1
}
kcp() { # kcp <workspace path> <kubectl arguments...>
  local cluster=$1
  shift
  kubectl --kubeconfig "$WORK/admin.kubeconfig" --server "https://127.0.0.1:$PORT/clusters/$cluster" \
    --tls-server-name localhost "$@"
}
retry() { # <seconds> <command...>
  local deadline=$(($(date +%s) + $1))
  shift
  until "$@"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 2
  done
}

kcp root apply -f - >/dev/null <<'YAML'
apiVersion: tenancy.kcp.io/v1alpha1
kind: Workspace
metadata:
  name: provider
spec:
  type:
    name: universal
    path: root
YAML
provider_ready() { [ "$(kcp root get workspace provider -o jsonpath='{.status.phase}' 2>/dev/null)" = Ready ]; }
retry "$TIMEOUT" provider_ready || {
  echo "deploy: kcp workspace provider did not become Ready" >&2
  exit 1
}
# Empty: the agent fills it. The endpoint slice is made explicitly, as
# upstream's own e2e tests do, so this does not depend on kcp's version.
export_objects() {
  kcp root:provider apply -f - >/dev/null <<YAML
apiVersion: apis.kcp.io/v1alpha1
kind: APIExport
metadata:
  name: $EXPORT
spec: {}
---
apiVersion: apis.kcp.io/v1alpha1
kind: APIExportEndpointSlice
metadata:
  name: $EXPORT
spec:
  export:
    path: root:provider
    name: $EXPORT
YAML
}
retry "$TIMEOUT" export_objects || {
  echo "deploy: could not create the APIExport $EXPORT in kcp workspace root:provider" >&2
  exit 1
}
echo "ok   - kcp workspace root:provider holds the empty APIExport $EXPORT and its endpoint slice"

# The agent's kubeconfig for kcp: kcp's admin credentials, pointed at the
# provider workspace through the Service.
kubectl config view --kubeconfig "$WORK/admin.kubeconfig" --raw --minify --flatten -o json |
  jq --arg server "https://kcp.$NS.svc:6443/clusters/root:provider" '
    .clusters[0].cluster.server = $server | .clusters[0].cluster["tls-server-name"] = "localhost"' >"$WORK/agent.kubeconfig"
kubectl -n "$NS" create secret generic kcp-kubeconfig --from-file=kubeconfig="$WORK/agent.kubeconfig" \
  --dry-run=client -o yaml | kubectl -n "$NS" apply -f - >/dev/null

# 3. The agent under test. Its CRD (left for cleanup.sh), and RBAC as
# upstream's Helm chart grants it, plus the API group the functional test
# publishes (test CRDs, made by functional/test.bats).
kubectl apply --server-side -f "$CRD" >/dev/null
# Not "kubectl wait": it fails at once on a CRD whose status has no conditions yet.
crd_established() {
  [ "$(kubectl get crd publishedresources.syncagent.kcp.io -o jsonpath='{.status.conditions[?(@.type=="Established")].status}' 2>/dev/null)" = True ]
}
retry 60 crd_established || {
  echo "deploy: the PublishedResource CRD was not established" >&2
  exit 1
}
jq -n --arg ns "$NS" --arg name "api-syncagent-$NS" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "api-syncagent", namespace: $ns } },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole", metadata: { name: $name },
    rules: [
      { apiGroups: [""], resources: ["secrets"], verbs: ["get", "list", "watch", "create", "update"] },
      { apiGroups: [""], resources: ["namespaces"], verbs: ["get", "list", "watch", "create"] },
      { apiGroups: [""], resources: ["events"], verbs: ["create", "patch"] },
      { apiGroups: ["apiextensions.k8s.io"], resources: ["customresourcedefinitions"], verbs: ["get", "list", "watch"] },
      { apiGroups: ["syncagent.kcp.io"], resources: ["publishedresources"], verbs: ["get", "list", "watch"] },
      { apiGroups: ["syncagent.kcp.io"], resources: ["publishedresources/status"], verbs: ["create", "get", "update", "patch"] },
      { apiGroups: ["api-syncagent.smoke.stakater.com"], resources: ["*"], verbs: ["*"] }
    ] },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $name },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $name },
    subjects: [ { kind: "ServiceAccount", name: "api-syncagent", namespace: $ns } ] }
] }' | kubectl apply -f - >/dev/null

jq -n --arg image "$IMAGE" --arg ns "$NS" --arg export "$EXPORT" --argjson pod "$pod_security" \
  --argjson sc "$container_security" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "api-syncagent", labels: { "app.kubernetes.io/name": "api-syncagent", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", serviceAccountName: "api-syncagent", securityContext: $pod,
    initContainers: $init,
    containers: [ {
      name: "agent", image: $image, imagePullPolicy: "IfNotPresent",
      args: [ ("--namespace=" + $ns), "--agent-name=smoke", ("--apiexportendpointslice-ref=" + $export),
              "--kcp-kubeconfig=/etc/kcp/kubeconfig", "--metrics-address=:8085" ],
      ports: [ { containerPort: 8085 } ],
      securityContext: $sc,
      readinessProbe: { httpGet: { path: "/metrics", port: 8085 }, periodSeconds: 3, failureThreshold: 60 },
      volumeMounts: [ { name: "kcp-kubeconfig", mountPath: "/etc/kcp", readOnly: true } ]
    } ],
    volumes: [ { name: "kcp-kubeconfig", secret: { secretName: "kcp-kubeconfig" } } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null
wait_ready api-syncagent $((TIMEOUT * 2))

# The agent registers no health checks (its /readyz and /healthz answer 404,
# seen 2026-12-09), so the probe asks its metrics endpoint, which it serves
# once its manager runs. Ready says little: it must also have reached kcp and
# taken its APIExport.
agent_owns_export() {
  [ "$(kcp root:provider get apiexports.v1alpha1.apis.kcp.io "$EXPORT" -o json 2>/dev/null |
    jq -r '.metadata.annotations["syncagent.kcp.io/agent-name"] // ""')" = smoke ]
}
retry "$TIMEOUT" agent_owns_export || {
  echo "deploy: the agent did not take the APIExport $EXPORT in kcp (no syncagent.kcp.io/agent-name annotation)" >&2
  kubectl -n "$NS" logs api-syncagent --tail=20 >&2 || true
  exit 1
}
restarts=$(kubectl -n "$NS" get pod api-syncagent -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the agent restarted ($restarts)" >&2
  exit 1
}
echo "ok   - the agent is ready and has taken the APIExport $EXPORT in kcp (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"
