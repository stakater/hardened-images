#!/usr/bin/env bash
# Deploy Traefik for the smoke test (scripts/smoke-test.sh), as the Kubernetes
# Gateway API controller of the test namespace (Jira SA-9901).
#
#   1. The Gateway API standard CRDs, v1.7.0 (the version Traefik v3.8
#      requires), from the release, checked against a pinned sha256: only for
#      what the cluster does not serve yet; a served one is never changed. On
#      OpenShift the Ingress Operator owns them and refuses any change, and
#      4.21 serves v1.2.1, without several Traefik needs: there the test stops
#      here and names them. Left installed afterwards, like every CRD a smoke
#      test installs (smoke/cleanup.sh).
#   2. A test CA and two certificates, made here with openssl: *.example.test
#      for the Gateway's HTTPS listener (Secret gateway-tls), and
#      backend.example.test for the TLS backend (Secret backend-tls). The CA is
#      ConfigMap test-ca (ca.crt), which BackendTLSPolicy and the client use.
#   3. Backends, Traefik's whoami (WHOAMI_IMAGE, test-pins.env): "whoami" serves
#      HTTP, gRPC (h2c) and a websocket echo on 8080; "whoami-tls" serves HTTPS
#      on 8443 with backend.example.test, behind two Services, whoami-tls and
#      whoami-tls-wrong.
#   4. Traefik, the image under test: a Deployment under restricted pod
#      security with no route to the internet, watching only this namespace
#      and only its own GatewayClass, traefik-<namespace>. RBAC as upstream's
#      docs/content/reference/dynamic-configuration/kubernetes-gateway-rbac.yml.
#   5. A client pod (UBI minimal, curl) with the CA mounted at /ca.
# The Gateway and the routes are the functional test's (functional/test.bats).
#
# Passes when Traefik answers /ping and every pod is ready.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
uid=${TEST_RUN_AS_USER:-}
WHOAMI=${WHOAMI_IMAGE:?WHOAMI_IMAGE must be set (test-pins.env)}
UBI=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
# The image starts only once the pod has no route to the internet
# (scripts/smoke-test.sh hands over the init container that waits for that).
init=${TEST_NO_INTERNET_INIT:-}

# Gateway API standard channel, pinned by checksum (checked 2026-12-04).
GATEWAY_API_URL=https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.7.0/standard-install.yaml
GATEWAY_API_SHA256=4e2602c4cbe1afbc394d86f4ac6522e1a5263b01133bba1e40a6d1a549e753a1

# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"

for tool in openssl curl jq kubectl; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Traefik v3.8's Gateway provider watches every one of these at
# gateway.networking.k8s.io/v1 and loads no configuration at all until each is
# served (pkg/provider/kubernetes/gateway/client.go; it requires the v1.7.0
# CRDs, docs/content/migrate/v3.md). None of them is optional.
needed=(gatewayclasses gateways httproutes grpcroutes referencegrants backendtlspolicies tlsroutes tcproutes listenersets)
missing=$(unserved gateway.networking.k8s.io/v1 "${needed[@]}") || {
  echo "deploy: could not read which Gateway API resources the cluster serves" >&2
  exit 1
}
missing_list=$(printf '%s' "$missing" | paste -sd' ' -)
if [ -z "$missing" ]; then
  echo "ok   - the cluster already serves every Gateway API resource Traefik needs at v1; no CRD installed or changed"
else
  sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
  curl -fsSL -o "$work/gateway-api.yaml" "$GATEWAY_API_URL" || {
    echo "deploy: could not download $GATEWAY_API_URL" >&2
    exit 1
  }
  got=$(sha256 "$work/gateway-api.yaml")
  [ "$got" = "$GATEWAY_API_SHA256" ] || {
    echo "deploy: $GATEWAY_API_URL has sha256 $got, not the pinned $GATEWAY_API_SHA256" >&2
    exit 1
  }
  # Only the CRDs of the missing resources: a served one is never touched.
  # Server-side, as the CRDs are too large for the last-applied annotation;
  # without --force-conflicts, so a CRD someone else manages is not taken over.
  awk -v want=" $missing_list " '
    function flush() { if (crd && index(want, " " name " ")) printf "---\n%s", doc; doc = ""; crd = 0; name = "" }
    /^---/ { flush(); next }
    { doc = doc $0 "\n" }
    /^kind: CustomResourceDefinition$/ { crd = 1 }
    /^  name: [a-z]+\.gateway\.networking\.k8s\.io$/ && name == "" { name = $2; sub(/\..*/, "", name) }
    END { flush() }' "$work/gateway-api.yaml" >"$work/crds.yaml"
  kubectl apply --server-side -f "$work/crds.yaml" >"$work/apply.log" 2>&1 || {
    echo "deploy: the cluster does not serve gateway.networking.k8s.io/v1 $missing_list, which Traefik v3.8's Gateway provider needs before it loads any configuration (Gateway API v1.7.0), and refused to install them. On OpenShift the Ingress Operator owns the Gateway API CRDs (4.21 serves v1.2.1): Traefik's Gateway API mode cannot run there until OpenShift serves v1.7.0." >&2
    cat "$work/apply.log" >&2
    exit 1
  }
  # shellcheck disable=SC2046,SC2086 # resource names: split on purpose, no spaces or globs
  kubectl wait --for=condition=Established --timeout=60s $(printf 'crd/%s.gateway.networking.k8s.io\n' $missing_list) >/dev/null
  echo "ok   - Gateway API v1.7.0 CRDs installed where the cluster served none (sha256 checked): $missing_list"
fi

# A test CA, and the two certificates it signs.
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=traefik smoke test CA" \
  -keyout "$work/ca.key" -out "$work/ca.crt" 2>/dev/null
cert() { # <name> <DNS name>
  printf 'subjectAltName=DNS:%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' "$2" >"$work/$1.ext"
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$2" -keyout "$work/$1.key" -out "$work/$1.csr" 2>/dev/null
  openssl x509 -req -in "$work/$1.csr" -CA "$work/ca.crt" -CAkey "$work/ca.key" -CAcreateserial -days 2 \
    -extfile "$work/$1.ext" -out "$work/$1.crt" 2>/dev/null
}
cert gateway '*.example.test'
cert backend backend.example.test
kubectl -n "$NS" create secret tls gateway-tls --cert="$work/gateway.crt" --key="$work/gateway.key" \
  --dry-run=client -o yaml | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" create secret tls backend-tls --cert="$work/backend.crt" --key="$work/backend.key" \
  --dry-run=client -o yaml | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" create configmap test-ca --from-file=ca.crt="$work/ca.crt" \
  --dry-run=client -o yaml | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - test CA, listener certificate (*.example.test) and backend certificate (backend.example.test)"

# Restricted pod security for every pod here.
pod_sc=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)')
ctr_sc='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

jq -n --arg ns "$NS" --arg whoami "$WHOAMI" --arg ubi "$UBI" --argjson psc "$pod_sc" --argjson csc "$ctr_sc" '
  def deployment($name; $args; $port; $extra):
    { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: $name },
      spec: { replicas: 1, selector: { matchLabels: { app: $name } },
        template: { metadata: { labels: { app: $name } },
          spec: ({ automountServiceAccountToken: false, securityContext: $psc,
            containers: [ ({ name: "whoami", image: $whoami, imagePullPolicy: "IfNotPresent", args: $args,
              ports: [ { containerPort: $port } ], securityContext: $csc,
              readinessProbe: { tcpSocket: { port: $port }, periodSeconds: 2 } } + $extra.container) ] } + $extra.pod) } } };
  def service($name; $app; $port; $target):
    { apiVersion: "v1", kind: "Service", metadata: { name: $name },
      spec: { selector: { app: $app }, ports: [ { name: "p", port: $port, targetPort: $target } ] } };
  { apiVersion: "v1", kind: "List", items: [
    deployment("whoami"; ["--port", "8080", "--name", "whoami-plain"]; 8080; { container: {}, pod: {} }),
    service("whoami"; "whoami"; 8080; 8080),
    deployment("whoami-tls"; ["--port", "8443", "--name", "whoami-tls", "--cert", "/certs/tls.crt", "--key", "/certs/tls.key"]; 8443;
      { container: { volumeMounts: [ { name: "certs", mountPath: "/certs", readOnly: true } ] },
        pod: { volumes: [ { name: "certs", secret: { secretName: "backend-tls" } } ] } }),
    service("whoami-tls"; "whoami-tls"; 443; 8443),
    service("whoami-tls-wrong"; "whoami-tls"; 443; 8443),
    { apiVersion: "v1", kind: "Pod", metadata: { name: "client" },
      spec: { restartPolicy: "Never", automountServiceAccountToken: false, securityContext: $psc,
        containers: [ { name: "client", image: $ubi, imagePullPolicy: "IfNotPresent", command: ["sleep", "infinity"],
          securityContext: $csc, volumeMounts: [ { name: "ca", mountPath: "/ca", readOnly: true } ] } ],
        volumes: [ { name: "ca", configMap: { name: "test-ca" } } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - backends (whoami, whoami-tls) and the client pod applied"

# Traefik: its own GatewayClass and the RBAC its Gateway provider needs, named
# after the namespace so that parallel runs do not share them.
jq -n --arg ns "$NS" '
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "traefik", namespace: $ns } },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole", metadata: { name: ("traefik-" + $ns) },
      rules: [
        { apiGroups: [""], resources: ["namespaces"], verbs: ["list", "watch"] },
        { apiGroups: [""], resources: ["pods"], verbs: ["get"] },
        { apiGroups: [""], resources: ["services", "secrets", "configmaps"], verbs: ["list", "watch"] },
        { apiGroups: ["discovery.k8s.io"], resources: ["endpointslices"], verbs: ["list", "watch"] },
        { apiGroups: ["certificates.k8s.io"], resources: ["clustertrustbundles"], verbs: ["list", "watch"] },
        { apiGroups: ["gateway.networking.k8s.io"],
          resources: ["gatewayclasses", "gateways", "httproutes", "grpcroutes", "tcproutes", "tlsroutes", "referencegrants", "backendtlspolicies", "listenersets"],
          verbs: ["list", "watch"] },
        { apiGroups: ["gateway.networking.k8s.io"],
          resources: ["gatewayclasses/status", "gateways/status", "httproutes/status", "grpcroutes/status", "tcproutes/status", "tlsroutes/status", "backendtlspolicies/status", "listenersets/status"],
          verbs: ["update"] } ] },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: ("traefik-" + $ns) },
      roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: ("traefik-" + $ns) },
      subjects: [ { kind: "ServiceAccount", name: "traefik", namespace: $ns } ] },
    { apiVersion: "gateway.networking.k8s.io/v1", kind: "GatewayClass", metadata: { name: ("traefik-" + $ns) },
      spec: { controllerName: "traefik.io/gateway-controller" } }
  ] }' | kubectl apply -f - >/dev/null

init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
jq -n --arg ns "$NS" --arg image "$IMAGE" --argjson psc "$pod_sc" --argjson csc "$ctr_sc" --argjson init "$init_list" '
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: "traefik" },
      spec: { replicas: 1, selector: { matchLabels: { app: "traefik" } },
        template: { metadata: { labels: { app: "traefik", "stakater.com/no-internet": "true" } },
          spec: { serviceAccountName: "traefik", securityContext: $psc, initContainers: $init,
            containers: [ {
              name: "traefik", image: $image, imagePullPolicy: "IfNotPresent",
              args: [
                "--entryPoints.web.address=:8000",
                "--entryPoints.websecure.address=:8443",
                "--entryPoints.traefik.address=:8080",
                "--api.dashboard=true", "--api.insecure=true", "--ping=true",
                "--providers.kubernetesgateway=true",
                ("--providers.kubernetesgateway.gatewayclass=traefik-" + $ns),
                ("--providers.kubernetesgateway.namespaces=" + $ns),
                "--global.checknewversion=false", "--global.sendanonymoususage=false",
                "--log.level=INFO" ],
              ports: [ { containerPort: 8000 }, { containerPort: 8443 }, { containerPort: 8080 } ],
              securityContext: $csc,
              readinessProbe: { httpGet: { path: "/ping", port: 8080 }, periodSeconds: 2, failureThreshold: 60 },
              volumeMounts: [ { name: "tmp", mountPath: "/tmp" } ] } ],
            volumes: [ { name: "tmp", emptyDir: {} } ] } } } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "traefik" },
      spec: { selector: { app: "traefik" }, ports: [
        { name: "web", port: 8000, targetPort: 8000 },
        { name: "websecure", port: 8443, targetPort: 8443 },
        { name: "traefik", port: 8080, targetPort: 8080 } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null
echo "ok   - Traefik deployed as the controller of GatewayClass traefik-$NS"

for d in whoami whoami-tls traefik; do
  kubectl -n "$NS" rollout status "deployment/$d" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
    echo "deploy: deployment $d did not become available within $((TIMEOUT * 2))s" >&2
    exit 1
  }
done
kubectl -n "$NS" wait --for=condition=Ready pod/client --timeout="${TIMEOUT}s" >/dev/null
image=$(kubectl -n "$NS" get deployment traefik -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$image" = "$IMAGE" ] || {
  echo "deploy: Traefik runs $image, not the image under test ($IMAGE)" >&2
  exit 1
}
echo "ok   - Traefik answers /ping (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet); backends and client ready"
