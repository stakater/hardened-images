#!/usr/bin/env bash
# Deploy kube-rbac-proxy for the smoke test (scripts/smoke-test.sh).
#
# kube-rbac-proxy serves HTTPS only, in front of an upstream, so the generic
# pod cannot probe it. This runs it the way SCO's operators do: a sidecar in
# the upstream's pod. The upstream is our pushgateway (PUSHGATEWAY_IMAGE in
# tools.env), listening on 127.0.0.1 only, so nothing outside the pod reaches
# it except through the proxy. The proxy listens on 8443 with a self-signed
# certificate it makes at start, as upstream's examples do, and runs as the
# service account smoke/rbac.yaml lets create TokenReviews and
# SubjectAccessReviews. A Deployment (Recreate) and a Service, so the mutation
# check can replace the proxy and clients reach it by name.
# Restricted pod security, an arbitrary UID, read-only root filesystem, no
# capabilities, no route to the internet. Everything is in the namespace, so
# there is no cleanup.sh.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
UPSTREAM=${PUSHGATEWAY_IMAGE:?PUSHGATEWAY_IMAGE must be set (test-pins.env)}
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

jq -n --arg image "$IMAGE" --arg upstream "$UPSTREAM" --arg uid "$uid" --argjson init "$init_list" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } as $sc
  | { apiVersion: "v1", kind: "List", items: [
  { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: "kube-rbac-proxy" },
    spec: {
      replicas: 1, strategy: { type: "Recreate" },
      selector: { matchLabels: { "app.kubernetes.io/name": "kube-rbac-proxy" } },
      template: {
        metadata: { labels: { "app.kubernetes.io/name": "kube-rbac-proxy", "stakater.com/no-internet": "true" } },
        spec: {
          serviceAccountName: "kube-rbac-proxy", terminationGracePeriodSeconds: 5,
          securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
          initContainers: $init,
          containers: [
            { name: "kube-rbac-proxy", image: $image, imagePullPolicy: "IfNotPresent",
              args: [ "--secure-listen-address=0.0.0.0:8443", "--upstream=http://127.0.0.1:9091/",
                      "--proxy-endpoints-port=8444" ],
              ports: [ { name: "https", containerPort: 8443 } ],
              securityContext: $sc,
              readinessProbe: { httpGet: { scheme: "HTTPS", path: "/healthz", port: 8444 }, periodSeconds: 2, failureThreshold: 60 } },
            { name: "upstream", image: $upstream, imagePullPolicy: "IfNotPresent",
              args: [ "--web.listen-address=127.0.0.1:9091" ],
              securityContext: $sc }
          ]
        }
      }
    } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "kube-rbac-proxy" },
    spec: { selector: { "app.kubernetes.io/name": "kube-rbac-proxy" },
            ports: [ { name: "https", port: 8443, targetPort: "https" } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null

if ! kubectl -n "$NS" rollout status deployment/kube-rbac-proxy --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: kube-rbac-proxy did not become ready within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" describe pods -l app.kubernetes.io/name=kube-rbac-proxy | tail -20 >&2 || true
  kubectl -n "$NS" logs deployment/kube-rbac-proxy --all-containers --tail=15 >&2 || true
  exit 1
fi
echo "ok   - kube-rbac-proxy is Ready in front of its upstream (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
