#!/usr/bin/env bash
# Deploy the VictoriaMetrics operator for the smoke test (scripts/smoke-test.sh).
#
# From upstream's own manifests in the pinned source, the ones its kustomize
# overlays are made of, with no network:
#   - config/crd/overlay/crd.yaml, the CRDs (group operator.victoriametrics.com);
#   - config/rbac/role.yaml, the operator's ClusterRole: its rules become a Role
#     in the test namespace (less the nonResourceURLs rule, which a Role cannot
#     hold), bound to a ServiceAccount of its own there;
#   - config/manager/manager.yaml, the operator's Deployment, with the image
#     under test, WATCH_NAMESPACE set to the test namespace (upstream's
#     namespaced mode: it then watches only that namespace, and needs no
#     cluster-wide access), and without --leader-elect (one replica). No
#     webhook: upstream's manager overlay has none.
# So the CRDs are the only cluster-scoped objects (smoke/cleanup.sh removes
# them). The operator runs under restricted pod security as the arbitrary UID
# in group 0 (TEST_RUN_AS_USER), with no route to the internet: the init
# container handed over as TEST_NO_INTERNET_INIT and the label
# stakater.com/no-internet.
#
# Passes when the operator's deployment is available (its readiness probe
# answers once its caches have synced, which needs every watch the Role must
# allow), runs TEST_IMAGE, has not restarted, and the API server serves the
# VMSingle CRD.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in kubectl jq; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
crds="$SRC/config/crd/overlay/crd.yaml"
role="$SRC/config/rbac/role.yaml"
manager="$SRC/config/manager/manager.yaml"
for f in "$crds" "$role" "$manager"; do
  [ -f "$f" ] || die "no $f in the pinned source (was the image built here, so that its source is in .ctx/?)"
done

# The CRDs first, so the operator finds them when it starts. Server-side:
# they are too large for the annotation client-side apply keeps.
kubectl apply --server-side --force-conflicts -f "$crds" >/dev/null || die "could not apply the CRDs"
kubectl wait --for=condition=Established crd/vmsingles.operator.victoriametrics.com --timeout="${TIMEOUT}s" >/dev/null ||
  die "the VMSingle CRD was not established within ${TIMEOUT}s"
echo "ok   - upstream's CRDs are installed and established"

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)')
container_security=$(jq -cn --arg uid "$uid" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] },
    seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')

clusterrole=$(kubectl create --dry-run=client -o json -f "$role") || die "could not read $role"
deployment=$(kubectl create --dry-run=client -o json -f "$manager" |
  jq -s '[ .[] | (.items // [.])[] | select(.kind == "Deployment") ]') || die "could not read $manager"
[ "$(jq 'length' <<<"$deployment")" = 1 ] || die "$manager does not hold exactly one Deployment"

jq -n --arg ns "$NS" --arg image "$IMAGE" --argjson cr "$clusterrole" --argjson dep "$deployment" \
  --argjson pod "$pod_security" --argjson sc "$container_security" --argjson init "$init_list" '
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "vm-operator", namespace: $ns } },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role", metadata: { name: "vm-operator", namespace: $ns },
      rules: [ $cr.rules[] | select(.nonResourceURLs == null) ] },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding", metadata: { name: "vm-operator", namespace: $ns },
      roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: "vm-operator" },
      subjects: [ { kind: "ServiceAccount", name: "vm-operator", namespace: $ns } ] },
    ($dep[0]
      | .metadata.name = "vm-operator" | .metadata.namespace = $ns
      | .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
      | .spec.template.spec.serviceAccountName = "vm-operator"
      | .spec.template.spec.securityContext = $pod
      | .spec.template.spec.initContainers = $init
      | .spec.template.spec.containers |= map(
          .image = $image | .imagePullPolicy = "IfNotPresent" | .securityContext = $sc
          | .args = ((.args // []) | map(select(. != "--leader-elect")))
          | .env = [ { name: "WATCH_NAMESPACE", value: $ns } ]))
  ] }' | kubectl -n "$NS" apply -f - >/dev/null || die "could not apply the operator's ServiceAccount, Role, RoleBinding and Deployment"

kubectl -n "$NS" rollout status deployment/vm-operator --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  kubectl -n "$NS" get pods -o wide >&2 || true
  kubectl -n "$NS" logs deployment/vm-operator --all-containers --tail=30 >&2 || true
  die "the operator did not become available within $((TIMEOUT * 2))s"
}
running=$(kubectl -n "$NS" get deployment vm-operator -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$running" = "$IMAGE" ] || die "the operator runs $running, not the image under test ($IMAGE)"
watch=$(kubectl -n "$NS" get deployment vm-operator -o json | jq -r '.spec.template.spec.containers[0].env[] | select(.name == "WATCH_NAMESPACE") | .value')
[ "$watch" = "$NS" ] || die "the operator watches '$watch', not the test namespace only"
echo "ok   - the operator is available, running the image under test, watching $NS only (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"
kubectl get --raw /apis/operator.victoriametrics.com/v1beta1 | jq -e '.resources[] | select(.name == "vmsingles")' >/dev/null ||
  die "the API server does not serve vmsingles.operator.victoriametrics.com"
echo "ok   - the VMSingle CRD is served"
# Not at once: an operator that cannot list what it watches exits after a
# few seconds, once its caches time out.
sleep 15
restarts=$(kubectl -n "$NS" get pods -l control-plane=vm-operator -o json |
  jq '[.items[].status.containerStatuses[]?.restartCount] | add // 0')
[ "$restarts" = 0 ] || {
  kubectl -n "$NS" logs deployment/vm-operator --tail=30 --previous >&2 || true
  die "the operator restarted ($restarts)"
}
echo "ok   - the operator has not restarted"
