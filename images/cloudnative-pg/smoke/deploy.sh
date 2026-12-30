#!/usr/bin/env bash
# Deploy the CloudNativePG operator for the smoke test (scripts/smoke-test.sh).
#
# Uses upstream's own release manifest from the pinned source
# (releases/cnpg-<version>.yaml), which is what upstream tells people to
# install, with three changes:
#   - everything that names the namespace cnpg-system names the test namespace
#     instead, and the manifest's own Namespace object is left out;
#   - the operator runs the image under test, and is told so
#     (OPERATOR_IMAGE_NAME), because it also runs that image as the init
#     container of every PostgreSQL pod it creates;
#   - its pod runs under restricted pod security as an arbitrary UID in group
#     0, with no route to the internet;
#   - as another image's fixture (CNPG_AS_FIXTURE=1), its startup probe allows
#     24 x 5 s instead of upstream's 6 x 5 s: on a saturated runner it was
#     refused once, the kubelet restarted it, and the no-restart check below
#     failed the image under test, not this one (SA-10879). As the image under
#     test it keeps upstream's probe; the no-restart check is the same for both.
# Passes when the operator's deployment is available, has not restarted, and
# has written the CA of its webhooks into their configurations (it makes its
# own certificates). smoke/cleanup.sh removes what this creates outside the
# namespace.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)

for tool in kubectl jq; do
  command -v "$tool" >/dev/null || {
    echo "deploy: $tool is required" >&2
    exit 1
  }
done
# "|| true": without the source this pipeline fails, and under set -e the
# script would end here, before the message below.
version=$(sed -n 's/^[[:space:]]*Version = "\(.*\)"$/\1/p' "$SRC/pkg/versions/versions.go" 2>/dev/null | head -n 1) || true
manifest="$SRC/releases/cnpg-$version.yaml"
[ -n "$version" ] && [ -f "$manifest" ] || {
  echo "deploy: no release manifest for version '${version:-unknown}' under $SRC/releases (was the image built here, so that its source is in .ctx/?)" >&2
  exit 1
}

# The UID goes on the pod as well, so that the init container it is handed
# (TEST_NO_INTERNET_INIT) runs as it too.
pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end)')
container_security=$(jq -cn --arg uid "$uid" '
  { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] },
    seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')

fixture=$([ "${CNPG_AS_FIXTURE:-}" = 1 ] && echo true || echo false)
kubectl create --dry-run=client -o json -f "$manifest" |
  jq -s --arg ns "$NS" --arg image "$IMAGE" --argjson pod "$pod_security" --argjson sc "$container_security" \
    --argjson init "$init_list" --argjson fixture "$fixture" '
    [ .[] | (.items // [.])[] ]
    | map(select(.kind != "Namespace"))
    | walk(if . == "cnpg-system" then $ns else . end)
    | map(if .kind == "Deployment" then
        .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
        | .spec.template.spec.initContainers = $init
        | .spec.template.spec.securityContext = $pod
        | .spec.template.spec.containers |= map(
            .image = $image | .imagePullPolicy = "IfNotPresent" | .securityContext = $sc
            | .env |= map(if .name == "OPERATOR_IMAGE_NAME" then .value = $image else . end)
            | if $fixture and .startupProbe != null then .startupProbe.failureThreshold = 24 else . end)
      else . end)
    | { apiVersion: "v1", kind: "List", items: . }' |
  kubectl apply --server-side --force-conflicts -f - >/dev/null

deployment=cnpg-controller-manager
operand=$(kubectl -n "$NS" get deployment "$deployment" -o json |
  jq -r '.spec.template.spec.containers[0] | [.image, (.env[] | select(.name == "OPERATOR_IMAGE_NAME") | .value)] | unique | join(" ")')
[ "$operand" = "$IMAGE" ] || {
  echo "deploy: the operator would run '$operand', not only the image under test ($IMAGE)" >&2
  exit 1
}
kubectl -n "$NS" rollout status deployment "$deployment" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  echo "deploy: the operator did not become available within $((TIMEOUT * 2))s" >&2
  kubectl -n "$NS" get pods -o wide >&2 || true
  kubectl -n "$NS" logs "deployment/$deployment" --all-containers --tail=20 >&2 || true
  exit 1
}
restarts=$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=cloudnative-pg -o json |
  jq '[.items[].status.containerStatuses[]?.restartCount] | add // 0')
[ "$restarts" = "0" ] || {
  echo "deploy: the operator restarted ($restarts)" >&2
  exit 1
}
echo "ok   - the operator is available (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"

# The operator makes its webhooks' certificate itself and writes the CA into
# both webhook configurations. Until it has, no Cluster can be created.
deadline=$(($(date +%s) + TIMEOUT))
while :; do
  missing=0
  for kind in mutatingwebhookconfiguration validatingwebhookconfiguration; do
    name="cnpg-${kind%webhookconfiguration}-webhook-configuration"
    ca=$(kubectl get "$kind" "$name" -o jsonpath='{.webhooks[0].clientConfig.caBundle}' 2>/dev/null || true)
    [ -n "$ca" ] || missing=1
  done
  [ "$missing" = 0 ] && break
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: the operator did not write its CA into its webhook configurations within ${TIMEOUT}s" >&2
    kubectl -n "$NS" logs "deployment/$deployment" --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
echo "ok   - the operator made its own webhook certificate and registered it"

# On OpenShift the operator leaves the PostgreSQL pods' UID to the SCC
# (pkg/specs/pods.go, GetPodSecurityContext) and ignores postgresUID, so
# restricted-v2 gives them the first UID of the namespace's range. Red Hat's
# PostgreSQL image has no passwd entry for it and initdb refuses to run
# ("could not look up effective user ID 1000770000", SA-10153); its own
# entrypoint would add one, but the operator bypasses it and mounts / read-only.
# So the namespace's range becomes the image's user, 999, the UID the test
# already sets on kind. restricted-v2 still admits every pod; only pods made
# from now on get it, so the operator keeps the UID it was given.
if kubectl api-versions | grep -q '^security\.openshift\.io/'; then
  kubectl annotate namespace "$NS" --overwrite openshift.io/sa.scc.uid-range=999/1 >/dev/null
  echo "ok   - OpenShift: the namespace's UID range is 999/1, the user of Red Hat's PostgreSQL image, for the PostgreSQL pods"
fi
