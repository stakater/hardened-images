#!/usr/bin/env bash
# Deploy trivy-operator for the smoke test (scripts/smoke-test.sh).
#
# Renders upstream's own chart from the pinned source (deploy/helm) with:
#   - the image under test, and the chart's CRDs (--include-crds);
#   - the operator watching the test namespace only (targetNamespaces), so
#     it audits what the functional test makes there and nothing else;
#   - the configuration audit on, in process, with the checks compiled into
#     the operator (trivy.useEmbeddedRegoPolicies, the chart's default for
#     clusters with no route to the internet; useBuiltinRegoPolicies stays
#     false, so it never tries to download the checks bundle);
#   - every scanner off that starts a scan job or needs the internet: the
#     vulnerability scanner and the SBOM (trivy's database), exposed
#     secrets, the infrastructure assessment (node-collector jobs) and the
#     compliance reports. So no pod here runs anything but the image under
#     test, and the trivy image the chart names (trivy.image) is never
#     pulled;
#   - the RBAC assessment off: it would audit the cluster's roles too.
# The chart's cluster-scoped objects are kept to its CRDs, its ClusterRole
# and its ClusterRoleBinding, renamed trivy-operator-smoke-<namespace> so
# that they cannot meet another install's (the chart names the ClusterRole
# trivy-operator whatever the release). Its three aggregate view
# ClusterRoles are dropped: nothing here needs them. smoke/cleanup.sh
# removes the rest.
# The operator also runs as the arbitrary UID in group 0 (TEST_RUN_AS_USER)
# and with no route to the internet: the init container handed over as
# TEST_NO_INTERNET_INIT and the label stakater.com/no-internet. The chart has
# no value for an init container, so it is rendered, given those, and
# applied, not installed as a Helm release.
#
# Passes when the operator's deployment is available, runs TEST_IMAGE, and
# the API server serves the ConfigAuditReport CRD.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
CHART="${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}/deploy/helm"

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
# and the smoke test's mutation check swaps it for the stand-in.
ref=$IMAGE digest=""
case "$ref" in *@*) digest=${ref#*@} ref=${ref%%@*} ;; esac
tag=""
case "${ref##*/}" in *:*) tag=${ref##*:} ref=${ref%:*} ;; esac
registry=${ref%%/*} repository=${ref#*/}
[ -n "$tag" ] || tag=latest
[ -z "$digest" ] || tag="$tag@$digest"

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
crname="trivy-operator-smoke-$NS"
manifests=$(helm template trivy-operator "$CHART" --namespace "$NS" --include-crds \
  --set-string targetNamespaces="$NS" \
  --set operator.vulnerabilityScannerEnabled=false --set operator.sbomGenerationEnabled=false \
  --set operator.exposedSecretScannerEnabled=false --set operator.infraAssessmentScannerEnabled=false \
  --set operator.clusterComplianceEnabled=false --set operator.rbacAssessmentScannerEnabled=false \
  --set operator.configAuditScannerEnabled=true --set-json 'compliance.specs=[]' \
  --set-string trivy.useBuiltinRegoPolicies=false --set-string trivy.useEmbeddedRegoPolicies=true \
  --set-string image.registry="$registry" --set-string image.repository="$repository" \
  --set-string image.tag="$tag" --set image.pullPolicy=IfNotPresent |
  kubectl create --dry-run=client -o json -f -) || die "could not render upstream's chart"
manifests=$(jq -s --arg uid "$uid" --arg init "$init" --arg rendered "$registry/$repository:$tag" \
  --arg image "$IMAGE" --arg cr "$crname" '
  { apiVersion: "v1", kind: "List", items: . }
  | .items |= map(select(.kind != "ClusterRole" or .metadata.name == "trivy-operator"))
  | .items |= map(
    if .kind == "ClusterRole" then .metadata.name = $cr
    elif .kind == "ClusterRoleBinding" then .metadata.name = $cr | .roleRef.name = $cr
    elif .kind == "Deployment" then
      .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
      | .spec.template.spec.containers |= map(if .image == $rendered then .image = $image else . end)
      | .spec.template.spec.securityContext += ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end))
      | .spec.template.spec.initContainers = (if $init == "" then [] else [ $init | fromjson ] end)
    else . end)' <<<"$manifests")
# Only what this test expects to make outside the namespace (crd-groups.txt).
other=$(jq -r --arg cr "$crname" '.items[] | select(.metadata.namespace == null)
  | select(.kind != "CustomResourceDefinition" and .metadata.name != $cr) | "\(.kind)/\(.metadata.name)"' <<<"$manifests")
[ -z "$other" ] || die "the chart would make cluster-scoped objects this test does not remove: $other"
# Server-side: the CRDs are too large for the annotation client-side apply keeps.
kubectl -n "$NS" apply --server-side --force-conflicts -f - <<<"$manifests" >/dev/null || die "could not apply upstream's chart"

deployment=$(kubectl -n "$NS" get deployments -o name | head -n1)
[ -n "$deployment" ] || die "the chart made no deployment"
kubectl -n "$NS" rollout status "$deployment" --timeout="$((TIMEOUT * 2))s" >/dev/null || die "$deployment did not become available"
image=$(kubectl -n "$NS" get "$deployment" -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$image" = "$IMAGE" ] || die "$deployment runs $image, not the image under test ($IMAGE)"
echo "ok   - trivy-operator is up from upstream's chart, running the image under test (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"
kubectl get crd configauditreports.aquasecurity.github.io >/dev/null || die "the chart did not install the ConfigAuditReport CRD"
echo "ok   - the ConfigAuditReport CRD is served"
