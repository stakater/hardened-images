#!/usr/bin/env bash
# Deploy mariadb-operator for the smoke test (scripts/smoke-test.sh).
#
# Renders upstream's own charts from the pinned source: deploy/charts/
# mariadb-operator, with deploy/charts/mariadb-operator-crds as the dependency
# it names (crds.enabled; a file:// chart, so it is copied into the chart's
# charts/ directory first). With:
#   - the image under test, for the operator and as MARIADB_OPERATOR_IMAGE,
#     the image it runs in the pods it makes (agents, init, backups);
#   - the chart's namespaced mode, currentNamespaceOnly: the operator watches
#     the test namespace only, with a Role, and the chart leaves out its
#     webhook and cert-controller, so the CRDs are the only cluster-scoped
#     objects (smoke/cleanup.sh removes them);
#   - RELATED_IMAGE_MARIADB, the MariaDB server pinned by digest
#     (MARIADB_IMAGE, test-pins.env), which it runs for every MariaDB it manages.
# The operator also runs as the arbitrary UID in group 0 (TEST_RUN_AS_USER),
# under restricted pod security and with no route to the internet: the init
# container handed over as TEST_NO_INTERNET_INIT and the label
# stakater.com/no-internet. The chart has no value for either, so it is
# rendered, given those, and applied, not installed as a Helm release.
#
# Passes when the operator's deployment is available, runs TEST_IMAGE, has not
# restarted, and the API server serves the MariaDB CRD.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
MARIADB=${MARIADB_IMAGE:?MARIADB_IMAGE must be set (test-pins.env)}
CHARTS="${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}/deploy/charts"

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in helm kubectl jq; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
for c in mariadb-operator mariadb-operator-crds; do
  [ -f "$CHARTS/$c/Chart.yaml" ] || die "no chart at $CHARTS/$c (was the image built here, so that its source is in .ctx/?)"
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp -R "$CHARTS/mariadb-operator" "$work/"
mkdir -p "$work/mariadb-operator/charts"
cp -R "$CHARTS/mariadb-operator-crds" "$work/mariadb-operator/charts/"

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

manifests=$(helm template mariadb-operator "$work/mariadb-operator" --namespace "$NS" \
  --set crds.enabled=true --set currentNamespaceOnly=true |
  kubectl -n "$NS" create --dry-run=client -o json -f -) || die "could not render upstream's chart"
manifests=$(jq -s --arg image "$IMAGE" --arg mariadb "$MARIADB" --argjson pod "$pod_security" \
  --argjson sc "$container_security" --argjson init "$init_list" '
  { apiVersion: "v1", kind: "List", items: [ .[] | (.items // [.])[] ] }
  | .items |= map(
    if .kind == "Deployment" then
      .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
      | .spec.template.spec.securityContext = $pod
      | .spec.template.spec.initContainers = $init
      | .spec.template.spec.containers |= map(.image = $image | .imagePullPolicy = "IfNotPresent" | .securityContext = $sc)
    elif .kind == "ConfigMap" and .metadata.name == "mariadb-operator-env" then
      .data.MARIADB_OPERATOR_IMAGE = $image | .data.RELATED_IMAGE_MARIADB = $mariadb
    else . end)' <<<"$manifests")
[ "$(jq '[.items[] | select(.kind == "Deployment")] | length' <<<"$manifests")" = 1 ] ||
  die "the chart did not render exactly one deployment (the operator; currentNamespaceOnly leaves out the webhook and cert-controller)"
cluster_scoped=$(jq -r '[.items[] | select(.kind | IN("ClusterRole", "ClusterRoleBinding", "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration", "Namespace")) | "\(.kind)/\(.metadata.name)"] | join(" ")' <<<"$manifests")
[ -z "$cluster_scoped" ] || die "the chart rendered cluster-scoped objects besides its CRDs: $cluster_scoped"
# The chart's templates name no namespace: "-n" above gives them the test
# namespace (without it the client fills in "default").
# Server-side: the CRDs are too large for the annotation client-side apply keeps.
kubectl -n "$NS" apply --server-side --force-conflicts -f - <<<"$manifests" >/dev/null || die "could not apply upstream's chart"

deployment=deployment/mariadb-operator
kubectl -n "$NS" rollout status "$deployment" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  kubectl -n "$NS" get pods -o wide >&2 || true
  kubectl -n "$NS" logs "$deployment" --all-containers --tail=20 >&2 || true
  die "$deployment did not become available within $((TIMEOUT * 2))s"
}
image=$(kubectl -n "$NS" get "$deployment" -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$image" = "$IMAGE" ] || die "$deployment runs $image, not the image under test ($IMAGE)"
operand=$(kubectl -n "$NS" get configmap mariadb-operator-env -o jsonpath='{.data.MARIADB_OPERATOR_IMAGE}')
[ "$operand" = "$IMAGE" ] || die "the operator would run $operand in its pods, not the image under test ($IMAGE)"
echo "ok   - mariadb-operator is up from upstream's chart, running the image under test (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"
kubectl get crd mariadbs.k8s.mariadb.com >/dev/null || die "the chart did not install the MariaDB CRD"
echo "ok   - the MariaDB CRDs are served"
# Not at once: an operator that cannot list what it watches exits after a few
# seconds, once its caches time out.
sleep 10
restarts=$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=mariadb-operator -o json |
  jq '[.items[].status.containerStatuses[]?.restartCount] | add // 0')
[ "$restarts" = 0 ] || die "the operator restarted ($restarts)"
echo "ok   - the operator has not restarted"
