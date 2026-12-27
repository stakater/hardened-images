#!/usr/bin/env bash
# Deploy Envoy Gateway for the smoke test (scripts/smoke-test.sh), as the
# Gateway API controller of the test namespace only (Jira SA-10925).
#
# Everything comes from the pinned upstream source (TEST_SOURCE):
#   1. Envoy Gateway's own CRDs (gateway.envoyproxy.io), from
#      charts/gateway-helm/charts/crds/crds/generated. smoke/crd-groups.txt
#      declares the group, so a cluster that already has them is refused
#      (ADR-007 rev 6, rule 2); smoke/cleanup.sh removes them.
#   2. The Gateway API CRDs Envoy Gateway cannot start without (GatewayClass,
#      Gateway, HTTPRoute at v1, ReferenceGrant at v1beta1;
#      internal/provider/kubernetes/controller.go, watchResources: every other
#      kind it watches only where the cluster serves it), from the standard
#      channel the release pins (charts/gateway-crds-helm, Gateway API
#      v1.6.1), and only where the cluster serves no Gateway API at all. A
#      served one is never changed: on OpenShift the Ingress Operator owns
#      them and refuses any change.
#   3. Upstream's chart, charts/gateway-helm, with values.tmpl.yaml as its
#      values (the release renders it into values.yaml; its only two
#      placeholders, the image and its pull policy, are set here), and:
#        - the image under test as the controller and the certgen job;
#        - no CRDs from the chart (above), no topology injector webhook;
#        - watching only the test namespace, with a controller name of its
#          own, so it never touches another Gateway on the cluster;
#        - restricted pod security for every pod it makes and every Envoy pod
#          it starts (the Envoy container's UID is overridden: upstream fixes
#          65532, which OpenShift's restricted-v2 refuses), no route to the
#          internet, and a ClusterIP Service for each Gateway.
#   4. The echo backend (Gateway API's conformance echo server,
#      GATEWAY_ECHO_IMAGE, test-pins.env) and a client pod with curl.
# The GatewayClass, Gateway and HTTPRoute are the functional test's.
# Envoy Proxy itself is upstream's image, the default v1.10.1 compiles in
# (the factory cannot build Envoy yet: SA-10937).
#
# Passes when the controller is available, runs the image under test, and the
# backend and client are ready.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
ECHO=${GATEWAY_ECHO_IMAGE:?GATEWAY_ECHO_IMAGE must be set (test-pins.env)}
UBI=${UBI_MINIMAL_IMAGE:?UBI_MINIMAL_IMAGE must be set (tools.env)}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
CHART=$SRC/charts/gateway-helm
EG_CRDS=$CHART/charts/crds/crds/generated
GWAPI=$SRC/charts/gateway-crds-helm/templates/standard-gatewayapi-crds.yaml
# The Helm release, and the name of its cluster-scoped RBAC: one per namespace
# (a Helm release name is at most 53 characters).
REL=$(printf 'eg-%s' "$NS" | cut -c1-53 | sed 's/-*$//')

# shellcheck source=scripts/functional-lib.sh
. "$(dirname "$0")/../../../scripts/functional-lib.sh"

for tool in helm kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
[ -f "$CHART/Chart.yaml" ] && [ -f "$CHART/values.tmpl.yaml" ] && [ -d "$EG_CRDS" ] && [ -f "$GWAPI" ] || {
  echo "deploy: no chart, CRDs or Gateway API CRDs under $SRC/charts (was the image built here, so that its source is in .ctx/?)" >&2
  exit 1
}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# 1. Envoy Gateway's CRDs. Server-side: they are too large for the
# last-applied annotation.
kubectl apply --server-side -f "$EG_CRDS" >/dev/null
# shellcheck disable=SC2046 # one CRD name per word
kubectl wait --for=condition=Established --timeout="${TIMEOUT}s" \
  $(for f in "$EG_CRDS"/*.yaml; do f=${f##*/}; f=${f%.yaml}; echo "crd/${f#gateway.envoyproxy.io_}.gateway.envoyproxy.io"; done) >/dev/null
echo "ok   - Envoy Gateway's CRDs (gateway.envoyproxy.io) are established, from the pinned source"

# 2. The Gateway API CRDs it needs, where the cluster serves no Gateway API.
served_error() {
  echo "deploy: could not read which Gateway API resources the cluster serves" >&2
  exit 1
}
missing=$(unserved gateway.networking.k8s.io/v1 gatewayclasses gateways httproutes) || served_error
missing_b1=$(unserved gateway.networking.k8s.io/v1beta1 referencegrants) || served_error
want=$(printf '%s\n%s\n' "$missing" "$missing_b1" | sed '/^$/d' | paste -sd' ' -)
if [ -z "$want" ]; then
  echo "ok   - the cluster already serves GatewayClass, Gateway, HTTPRoute and ReferenceGrant; no Gateway API CRD installed or changed"
elif [ "$want" != "gatewayclasses gateways httproutes referencegrants" ]; then
  echo "deploy: the cluster serves some of the Gateway API but not $want, which Envoy Gateway needs; a test never changes a Gateway API CRD the cluster has (ADR-007 rev 6, rule 2)" >&2
  exit 1
else
  # Only those four CRDs of the standard channel; the chart's Helm wrapper
  # lines and its admission policy are left out.
  awk -v want=" $want " '
    function flush() { if (crd && index(want, " " name " ")) printf "---\n%s", doc; doc = ""; crd = 0; name = "" }
    /^---/ { flush(); next }
    /^\{\{/ { next }
    { doc = doc $0 "\n" }
    /^kind: CustomResourceDefinition$/ { crd = 1 }
    /^  name: [a-z]+\.gateway\.networking\.k8s\.io$/ && name == "" { name = $2; sub(/\..*/, "", name) }
    END { flush() }' "$GWAPI" >"$work/gwapi.yaml"
  [ "$(grep -c '^kind: CustomResourceDefinition$' "$work/gwapi.yaml")" = 4 ] || {
    echo "deploy: did not find the four Gateway API CRDs in $GWAPI" >&2
    exit 1
  }
  kubectl apply --server-side -f "$work/gwapi.yaml" >/dev/null
  # shellcheck disable=SC2046,SC2086 # resource names: split on purpose
  kubectl wait --for=condition=Established --timeout="${TIMEOUT}s" $(printf 'crd/%s.gateway.networking.k8s.io\n' $want) >/dev/null
  echo "ok   - Gateway API CRDs installed from the pinned source (standard channel, $(sed -n 's/^ *gateway.networking.k8s.io\/bundle-version: //p' "$work/gwapi.yaml" | sort -u | paste -sd' ' -)): $want"
fi

# 3. Envoy Gateway, from upstream's chart. On OpenShift (no UID given) the
# chart's fixed UID, GID and fsGroup 65532 are removed: restricted-v2 assigns
# them. Envoy's container UID cannot be removed (Envoy Gateway always sets
# one), so there it is the first of the namespace's range.
proxy_uid=$uid
if [ -z "$proxy_uid" ]; then
  range=$(kubectl get namespace "$NS" -o jsonpath='{.metadata.annotations.openshift\.io/sa\.scc\.uid-range}')
  proxy_uid=${range%%/*}
  [ -n "$proxy_uid" ] || {
    echo "deploy: no UID given and namespace $NS has no openshift.io/sa.scc.uid-range to take one from" >&2
    exit 1
  }
fi
pod_sc=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" }, fsGroup: null }
  + (if $uid == "" then { runAsUser: null, runAsGroup: null } else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
ctr_sc=$(jq -cn --arg uid "$uid" '{ allowPrivilegeEscalation: false, privileged: false, readOnlyRootFilesystem: true,
  runAsNonRoot: true, capabilities: { drop: ["ALL"] }, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then { runAsUser: null, runAsGroup: null } else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
provider=$(jq -cn --arg ns "$NS" '{ type: "Kubernetes", kubernetes: {
  watch: { type: "Namespaces", namespaces: [ $ns ] } } }')
envoy_proxy=$(jq -cn --argjson uid "$proxy_uid" '{ provider: { type: "Kubernetes", kubernetes: {
  envoyDeployment: {
    pod: { labels: { "stakater.com/no-internet": "true" },
      securityContext: { runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } } },
    container: { securityContext: { runAsUser: $uid, runAsGroup: 0 } } },
  envoyService: { type: "ClusterIP" } } } }')
helm upgrade --install "$REL" "$CHART" --namespace "$NS" -f "$CHART/values.tmpl.yaml" \
  --set-string "global.images.envoyGateway.image=$IMAGE" \
  --set-string global.images.envoyGateway.pullPolicy=IfNotPresent \
  --set crds.enabled=false --set topologyInjector.enabled=false \
  --set-string "config.envoyGateway.gateway.controllerName=gateway.envoyproxy.io/$NS" \
  --set-json "config.envoyGateway.provider=$provider" \
  --set-json "config.envoyGateway.envoyProxy=$envoy_proxy" \
  --set-json "deployment.pod.securityContext=$pod_sc" \
  --set-json "deployment.envoyGateway.securityContext=$ctr_sc" \
  --set-json 'deployment.pod.labels={"stakater.com/no-internet":"true"}' \
  --set-json "deployment.pod.initContainers=$init_list" \
  --set-json "certgen.job.pod.securityContext=$pod_sc" \
  --set-json "certgen.job.securityContext=$ctr_sc" \
  --set-json 'certgen.job.pod.labels={"stakater.com/no-internet":"true"}' \
  --wait --timeout "$((TIMEOUT * 3))s" >"$work/helm.log" 2>&1 || {
  echo "deploy: helm could not install Envoy Gateway's chart" >&2
  cat "$work/helm.log" >&2
  kubectl -n "$NS" get pods -o wide >&2 || true
  kubectl -n "$NS" logs deployment/envoy-gateway --all-containers --tail=30 >&2 || true
  exit 1
}
kubectl -n "$NS" wait --for=condition=Available deployment/envoy-gateway --timeout="${TIMEOUT}s" >/dev/null
running=$(kubectl -n "$NS" get deployment envoy-gateway -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$running" = "$IMAGE" ] || {
  echo "deploy: the controller runs $running, not the image under test ($IMAGE)" >&2
  exit 1
}
echo "ok   - Envoy Gateway is available from upstream's chart (release $REL), running the image under test, watching only $NS"

# 4. The echo backend and the client.
bpod_sc=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)')
bctr_sc='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'
jq -n --arg echo "$ECHO" --arg ubi "$UBI" --argjson psc "$bpod_sc" --argjson csc "$bctr_sc" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: "echo" },
    spec: { replicas: 1, selector: { matchLabels: { app: "echo" } },
      template: { metadata: { labels: { app: "echo", "stakater.com/no-internet": "true" } },
        spec: { automountServiceAccountToken: false, securityContext: $psc,
          containers: [ { name: "echo", image: $echo, imagePullPolicy: "IfNotPresent",
            env: [ { name: "POD_NAME", valueFrom: { fieldRef: { fieldPath: "metadata.name" } } },
                   { name: "NAMESPACE", valueFrom: { fieldRef: { fieldPath: "metadata.namespace" } } } ],
            ports: [ { containerPort: 3000 } ], securityContext: $csc,
            readinessProbe: { tcpSocket: { port: 3000 }, periodSeconds: 2 } } ] } } } },
  { apiVersion: "v1", kind: "Service", metadata: { name: "echo" },
    spec: { selector: { app: "echo" }, ports: [ { name: "http", port: 8080, targetPort: 3000 } ] } },
  { apiVersion: "v1", kind: "Pod", metadata: { name: "client", labels: { "stakater.com/no-internet": "true" } },
    spec: { restartPolicy: "Never", automountServiceAccountToken: false, securityContext: $psc,
      containers: [ { name: "client", image: $ubi, imagePullPolicy: "IfNotPresent", command: ["sleep", "infinity"],
        securityContext: $csc } ] } }
] }' | kubectl -n "$NS" apply -f - >/dev/null
kubectl -n "$NS" wait --for=condition=Available deployment/echo --timeout="${TIMEOUT}s" >/dev/null
kubectl -n "$NS" wait --for=condition=Ready pod/client --timeout="${TIMEOUT}s" >/dev/null
echo "ok   - echo backend and client pod ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet)"
