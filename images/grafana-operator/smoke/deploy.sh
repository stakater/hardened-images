#!/usr/bin/env bash
# Deploy grafana-operator for the smoke test (scripts/smoke-test.sh).
#
# Renders upstream's own chart from the pinned source
# (deploy/helm/grafana-operator) with:
#   - the image under test;
#   - its CRDs (crds.immutable=false renders them from files/crds);
#   - the operator scoped to the test namespace: namespaceScope=true and
#     rbac.useClusterRole=false give a Role, not a ClusterRole, so the CRDs are
#     the only cluster-scoped objects (smoke/cleanup.sh removes them);
#   - RELATED_IMAGE_GRAFANA, Grafana pinned by digest (GRAFANA_IMAGE,
#     tools.env): the operator's air-gapped mode, in which it runs that image
#     for every Grafana it manages;
#   - on OpenShift, isOpenShift=true (the Route permissions upstream adds).
# The operator also runs as the arbitrary UID in group 0 (TEST_RUN_AS_USER)
# and with no route to the internet: the init container handed over as
# TEST_NO_INTERNET_INIT and the label stakater.com/no-internet. The chart has no
# value for an init container, so it is rendered, given those, and applied,
# not installed as a Helm release.
#
# Passes when the operator's deployment is available, runs TEST_IMAGE, and
# the API server serves the Grafana CRD.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
GRAFANA=${GRAFANA_IMAGE:?GRAFANA_IMAGE must be set (tools.env)}
CHART="${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}/deploy/helm/grafana-operator"

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in helm kubectl jq; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
[ -f "$CHART/Chart.yaml" ] || die "no chart at $CHART (was the image built here, so that its source is in .ctx/?)"

# The chart renders <registry>/<repository>:<tag>. A digest goes in the tag,
# after a tag (Kubernetes ignores the tag then): "x:1@sha256:...". A
# digest-only reference (how the published image is tested on OpenShift) has
# no tag, so the chart is given "latest" and the rendered reference is then
# set back to the image under test, exactly: this script checks that string,
# and the smoke test's mutation check swaps it for the stand-in (issue #500).
ref=$IMAGE digest=""
case "$ref" in *@*) digest=${ref#*@} ref=${ref%%@*} ;; esac
tag=""
case "${ref##*/}" in *:*) tag=${ref##*:} ref=${ref%:*} ;; esac
registry=${ref%%/*} repository=${ref#*/}
[ -n "$tag" ] || tag=latest
[ -z "$digest" ] || tag="$tag@$digest"
openshift=false
kubectl api-resources --api-group=route.openshift.io -o name 2>/dev/null | grep -q . && openshift=true

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
manifests=$(helm template grafana-operator "$CHART" --namespace "$NS" \
  --set crds.immutable=false --set namespaceScope=true --set rbac.useClusterRole=false \
  --set-string watchNamespaces="$NS" --set isOpenShift="$openshift" \
  --set-string image.registry="$registry" --set-string image.repository="$repository" \
  --set-string image.tag="$tag" --set image.pullPolicy=IfNotPresent \
  --set-json "env=[{\"name\":\"RELATED_IMAGE_GRAFANA\",\"value\":\"$GRAFANA\"}]" |
  kubectl create --dry-run=client -o json -f -) || die "could not render upstream's chart"
manifests=$(jq -s --arg uid "$uid" --arg init "$init" --arg rendered "$registry/$repository:$tag" --arg image "$IMAGE" '
  { apiVersion: "v1", kind: "List", items: . }
  | .items |= map(if .kind == "Deployment" then
    .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
    | .spec.template.spec.containers |= map(if .image == $rendered then .image = $image else . end)
    | .spec.template.spec.securityContext += ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end))
    | .spec.template.spec.initContainers = (if $init == "" then [] else [ $init | fromjson ] end)
  else . end)' <<<"$manifests")
# Server-side: the CRDs are too large for the annotation client-side apply keeps.
kubectl -n "$NS" apply --server-side --force-conflicts -f - <<<"$manifests" >/dev/null || die "could not apply upstream's chart"

deployment=$(kubectl -n "$NS" get deployments -o name | head -n1)
[ -n "$deployment" ] || die "the chart made no deployment"
kubectl -n "$NS" rollout status "$deployment" --timeout="$((TIMEOUT * 2))s" >/dev/null || die "$deployment did not become available"
image=$(kubectl -n "$NS" get "$deployment" -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$image" = "$IMAGE" ] || die "$deployment runs $image, not the image under test ($IMAGE)"
echo "ok   - grafana-operator is up from upstream's chart, running the image under test (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"
kubectl get crd grafanas.grafana.integreatly.org >/dev/null || die "the chart did not install the Grafana CRD"
echo "ok   - the Grafana CRDs are served"
