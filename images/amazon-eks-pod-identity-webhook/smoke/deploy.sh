#!/usr/bin/env bash
# Deploy the Amazon EKS Pod Identity Webhook for the smoke test
# (scripts/smoke-test.sh), as upstream's deploy/ manifests do, with two
# changes for a test that owns only its namespace:
#
#   1. The serving certificate is made here with openssl (a test CA and a
#      certificate for pod-identity-webhook.<namespace>.svc), not by
#      cert-manager, and the webhook reads it from files (--in-cluster=false;
#      the in-cluster mode would have the cluster sign a
#      CertificateSigningRequest). The CA goes in ConfigMap webhook-ca, for the
#      MutatingWebhookConfiguration functional/test.bats registers.
#   2. It listens on 8443, not 443: it runs as an arbitrary UID with no
#      capabilities.
#
# RBAC as upstream's deploy/auth.yaml without the CSR and Secret rules, which
# only the in-cluster mode uses: the webhook watches service accounts in every
# namespace, so a ClusterRole and its binding, named after the namespace and
# labelled with the run; smoke/cleanup.sh deletes them.
# Restricted pod security, an arbitrary UID, read-only root filesystem, no
# capabilities, no route to the internet.
#
# Passes when the webhook answers /healthz over TLS and runs TEST_IMAGE.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
RUN_ID=${TEST_RUN_ID:?TEST_RUN_ID must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

for tool in openssl kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

svc=pod-identity-webhook.$NS.svc
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=pod identity webhook test CA" \
  -keyout "$work/ca.key" -out "$work/ca.crt" 2>/dev/null
printf 'subjectAltName=DNS:%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' "$svc" >"$work/tls.ext"
# The name is in the SAN only: a CN holds at most 64 characters, and the
# namespace's name alone can be longer (first CI run, 2026-12-13).
openssl req -newkey rsa:2048 -nodes -subj "/CN=pod-identity-webhook" -keyout "$work/tls.key" -out "$work/tls.csr" 2>/dev/null
openssl x509 -req -in "$work/tls.csr" -CA "$work/ca.crt" -CAkey "$work/ca.key" -CAcreateserial -days 2 \
  -extfile "$work/tls.ext" -out "$work/tls.crt" 2>/dev/null
kubectl -n "$NS" create secret tls pod-identity-webhook-cert --cert="$work/tls.crt" --key="$work/tls.key" \
  --dry-run=client -o yaml | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" create configmap webhook-ca --from-file=ca.crt="$work/ca.crt" \
  --dry-run=client -o yaml | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - test CA, and a serving certificate for $svc"

jq -n --arg ns "$NS" --arg run "$RUN_ID" '
  { "stakater.com/smoke-run": $run, "stakater.com/test-owner": "hardened-images" } as $labels
  | { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "pod-identity-webhook", namespace: $ns } },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole",
      metadata: { name: ("pod-identity-webhook-" + $ns), labels: $labels },
      rules: [ { apiGroups: [""], resources: ["serviceaccounts"], verbs: ["get", "watch", "list"] } ] },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding",
      metadata: { name: ("pod-identity-webhook-" + $ns), labels: $labels },
      roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: ("pod-identity-webhook-" + $ns) },
      subjects: [ { kind: "ServiceAccount", name: "pod-identity-webhook", namespace: $ns } ] }
  ] }' | kubectl apply -f - >/dev/null

jq -n --arg ns "$NS" --arg image "$IMAGE" --arg uid "$uid" --argjson init "$init_list" '
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: "pod-identity-webhook" },
      spec: { replicas: 1, selector: { matchLabels: { app: "pod-identity-webhook" } },
        template: { metadata: { labels: { app: "pod-identity-webhook", "stakater.com/no-internet": "true" } },
          spec: { serviceAccountName: "pod-identity-webhook", terminationGracePeriodSeconds: 5,
            securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
              + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
            initContainers: $init,
            containers: [ {
              name: "pod-identity-webhook", image: $image, imagePullPolicy: "IfNotPresent",
              args: [ "--in-cluster=false", "--port=8443", ("--namespace=" + $ns),
                "--service-name=pod-identity-webhook", "--annotation-prefix=eks.amazonaws.com",
                "--token-audience=sts.amazonaws.com", "--logtostderr" ],
              ports: [ { name: "https", containerPort: 8443 } ],
              securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
              readinessProbe: { httpGet: { scheme: "HTTPS", path: "/healthz", port: 8443 }, periodSeconds: 2, failureThreshold: 60 },
              volumeMounts: [ { name: "cert", mountPath: "/etc/webhook/certs", readOnly: true } ] } ],
            volumes: [ { name: "cert", secret: { secretName: "pod-identity-webhook-cert" } } ] } } } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "pod-identity-webhook" },
      spec: { selector: { app: "pod-identity-webhook" }, ports: [ { name: "https", port: 443, targetPort: "https" } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null

if ! kubectl -n "$NS" rollout status deployment/pod-identity-webhook --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1; then
  echo "deploy: the webhook did not become ready within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" describe pods -l app=pod-identity-webhook | tail -20 >&2 || true
  kubectl -n "$NS" logs deployment/pod-identity-webhook --all-containers --tail=15 >&2 || true
  exit 1
fi
image=$(kubectl -n "$NS" get deployment pod-identity-webhook -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$image" = "$IMAGE" ] || {
  echo "deploy: the webhook runs $image, not the image under test ($IMAGE)" >&2
  exit 1
}
echo "ok   - the webhook answers /healthz over TLS (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
