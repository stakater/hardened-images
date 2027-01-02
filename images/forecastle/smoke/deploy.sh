#!/usr/bin/env bash
# Deploy Forecastle for the smoke test (scripts/smoke-test.sh).
#
# Forecastle reads its configuration from /etc/forecastle/config.yaml, and
# that must name the namespaces it watches, so it cannot run as the generic
# pod. This runs it as upstream's chart does (a Deployment, a ConfigMap
# mounted at /etc/forecastle, a service account, a Service on port 80 to its
# port 3000), but watching the test's own namespace only, with a Role that may
# read Ingresses there instead of the chart's cluster-wide one. Under
# restricted pod security: an arbitrary UID in group 0, a read-only root
# filesystem, no capabilities, no route to the internet. It refreshes what it
# lists every 3 seconds (--cache-interval; 20 by default) so the functional
# test need not wait long.
# Passes when the pod is Ready (Forecastle's /readyz: it has listed the
# namespace once) and has not restarted. Everything it makes is in the
# namespace, so there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done

# The configuration: this namespace only, and a title the functional test
# reads back from /api/config.
config=$(printf 'namespaceSelector:\n  matchNames:\n    - %s\ntitle: Forecastle smoke test\n' "$NS")

jq -n --arg ns "$NS" --arg config "$config" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "ConfigMap", metadata: { name: "forecastle", namespace: $ns },
    data: { "config.yaml": $config } },
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "forecastle", namespace: $ns } },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role", metadata: { name: "forecastle", namespace: $ns },
    rules: [ { apiGroups: ["networking.k8s.io"], resources: ["ingresses"], verbs: ["get", "list"] } ] },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding", metadata: { name: "forecastle", namespace: $ns },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: "forecastle" },
    subjects: [ { kind: "ServiceAccount", name: "forecastle", namespace: $ns } ] },
  { apiVersion: "v1", kind: "Service", metadata: { name: "forecastle", namespace: $ns },
    spec: { selector: { "app.kubernetes.io/name": "forecastle" },
            ports: [ { name: "http", port: 80, targetPort: 3000, protocol: "TCP" } ] } }
] }' | kubectl apply -f - >/dev/null

jq -n --arg ns "$NS" --arg image "$IMAGE" --arg uid "$uid" --argjson init "$init_list" '{
  apiVersion: "apps/v1", kind: "Deployment",
  metadata: { name: "forecastle", namespace: $ns, labels: { "app.kubernetes.io/name": "forecastle" } },
  spec: {
    replicas: 1,
    selector: { matchLabels: { "app.kubernetes.io/name": "forecastle" } },
    template: {
      metadata: { labels: { "app.kubernetes.io/name": "forecastle", "stakater.com/no-internet": "true" } },
      spec: {
        serviceAccountName: "forecastle", terminationGracePeriodSeconds: 10,
        securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
        initContainers: $init,
        containers: [ {
          name: "forecastle", image: $image, imagePullPolicy: "IfNotPresent",
          args: [ "--cache-interval=3s" ],
          env: [ { name: "KUBERNETES_NAMESPACE", valueFrom: { fieldRef: { fieldPath: "metadata.namespace" } } } ],
          ports: [ { name: "http", containerPort: 3000 } ],
          volumeMounts: [ { name: "config", mountPath: "/etc/forecastle", readOnly: true } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: { httpGet: { path: "/readyz", port: 3000 }, periodSeconds: 2, failureThreshold: 60 },
          livenessProbe: { httpGet: { path: "/healthz", port: 3000 }, periodSeconds: 10, failureThreshold: 6 }
        } ],
        volumes: [ { name: "config", configMap: { name: "forecastle" } } ]
      }
    }
  } }' | kubectl apply -f - >/dev/null

if ! kubectl -n "$NS" rollout status deployment/forecastle --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: Forecastle did not become ready within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" get pods -l app.kubernetes.io/name=forecastle -o wide >&2 || true
  kubectl -n "$NS" describe pods -l app.kubernetes.io/name=forecastle | tail -25 >&2 || true
  kubectl -n "$NS" logs deployment/forecastle --all-containers --tail=30 >&2 || true
  exit 1
fi
restarts=$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=forecastle -o json |
  jq '[.items[] | select(.metadata.deletionTimestamp == null) | .status.containerStatuses[]?.restartCount] | add // 0')
[ "$restarts" = "0" ] || {
  echo "deploy: Forecastle restarted ($restarts)" >&2
  kubectl -n "$NS" logs deployment/forecastle --previous --tail=30 >&2 || true
  exit 1
}
echo "ok   - Forecastle is Ready, watching namespace $NS only (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
