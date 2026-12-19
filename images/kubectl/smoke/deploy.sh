#!/usr/bin/env bash
# Deploy kubectl for the smoke test (scripts/smoke-test.sh).
#
# kubectl serves nothing, so it cannot be probed over HTTP. This runs it the
# way SCO's jobs do, from bash, as a pod under restricted pod security (an
# arbitrary UID in group 0, read-only root filesystem, no capabilities, no
# route to the internet), with a service account that may read and patch
# ConfigMaps in the namespace. The pod waits; it is Ready only once kubectl,
# run from inside it, has listed ConfigMaps through the API server.
# Passes when the pod is Ready and has not restarted. Everything it makes is in
# the namespace, so there is no cleanup.sh.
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

# The service account the functional test's jobs use too: what SCO's jobs do
# with ose-cli today, in their own namespace (get, patch, wait, rollout, exec,
# label, annotate, delete completed pods, create, apply, scale),
# and reading OLM's types as the install-plan approver does. On OpenShift the
# runner is admin of the namespace, and RBAC lets it grant only what admin
# holds: OLM's types are read-only to admin, so read-only here.
jq -n --arg ns "$NS" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "kubectl", namespace: $ns } },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role", metadata: { name: "kubectl", namespace: $ns },
    rules: [
      { apiGroups: [""], resources: ["configmaps"], verbs: ["get", "list", "watch", "patch", "create"] },
      { apiGroups: [""], resources: ["pods"], verbs: ["get", "list", "watch", "delete"] },
      { apiGroups: [""], resources: ["pods/exec"], verbs: ["create", "get"] },
      { apiGroups: ["apps"], resources: ["deployments"], verbs: ["get", "list", "watch", "patch"] },
      { apiGroups: ["apps"], resources: ["deployments/scale"], verbs: ["get", "patch", "update"] },
      { apiGroups: ["apps"], resources: ["replicasets"], verbs: ["get", "list", "watch"] },
      { apiGroups: ["operators.coreos.com"], resources: ["installplans", "clusterserviceversions"], verbs: ["get", "list", "watch"] }
    ] },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding", metadata: { name: "kubectl", namespace: $ns },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: "kubectl" },
    subjects: [ { kind: "ServiceAccount", name: "kubectl", namespace: $ns } ] }
] }' | kubectl apply -f - >/dev/null

jq -n --arg image "$IMAGE" --arg uid "$uid" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "kubectl", labels: { "app.kubernetes.io/name": "kubectl", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", serviceAccountName: "kubectl", terminationGracePeriodSeconds: 5,
    securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
      + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)),
    initContainers: $init,
    containers: [ {
      name: "kubectl", image: $image, imagePullPolicy: "IfNotPresent",
      command: [ "/bin/bash", "-c", "trap \"exit 0\" TERM; while :; do sleep 1; done" ],
      securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
      readinessProbe: { exec: { command: [ "kubectl", "get", "configmaps", "-o", "name" ] },
                        periodSeconds: 3, timeoutSeconds: 10, failureThreshold: 60 }
    } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null

if ! kubectl -n "$NS" wait --for=condition=Ready pod/kubectl --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: kubectl's pod did not become ready within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" describe pod kubectl | tail -15 >&2 || true
  kubectl -n "$NS" logs kubectl --all-containers --tail=15 >&2 || true
  exit 1
fi
restarts=$(kubectl -n "$NS" get pod kubectl -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: kubectl's pod restarted ($restarts)" >&2
  exit 1
}
echo "ok   - kubectl reaches the API server from inside its pod (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
