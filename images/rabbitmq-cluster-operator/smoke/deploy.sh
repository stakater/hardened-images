#!/usr/bin/env bash
# Deploy rabbitmq-cluster-operator for the smoke test (scripts/smoke-test.sh).
#
# Upstream publishes no Helm chart: it installs from its release manifest,
# cluster-operator.yml, which kustomize builds from config/ in the source.
# This renders the same pieces from the pinned source (TEST_SOURCE):
#   - config/crd/bases: the RabbitmqCluster CRD, the one cluster-scoped
#     object (smoke/cleanup.sh removes it);
#   - config/rbac: the service account, the leader-election Role and its
#     binding, and the operator's rules (role.yaml), as a Role in the test
#     namespace in place of upstream's ClusterRole. Every rule is on a
#     namespaced resource, and the operator watches only the test namespace
#     (OPERATOR_SCOPE_NAMESPACE, cmd/main.go), so nothing cluster-wide is
#     needed;
#   - config/manager: the operator's Deployment, with the image under test,
#     ENABLE_WEBHOOKS=false (upstream's webhook needs cert-manager for its
#     certificate; without it the operator defaults nothing, so a
#     RabbitmqCluster names its image, as the functional test's do), and
#     DEFAULT_RABBITMQ_IMAGE set to the pinned broker (RABBITMQ_IMAGE,
#     tools.env) all the same.
# The operator also runs as the arbitrary UID in group 0 (TEST_RUN_AS_USER),
# under restricted pod security and with no route to the internet: the init
# container handed over as TEST_NO_INTERNET_INIT and the label
# stakater.com/no-internet.
#
# Passes when the operator's deployment is available, runs TEST_IMAGE as
# upstream's command (/manager), has not restarted, and the API server serves
# the RabbitmqCluster CRD.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
RABBITMQ=${RABBITMQ_IMAGE:?RABBITMQ_IMAGE must be set (test-pins.env)}
CONFIG="${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}/config"

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in kubectl jq; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
CRD=$CONFIG/crd/bases/rabbitmq.com_rabbitmqclusters.yaml
for f in "$CRD" rbac/role.yaml rbac/service_account.yaml rbac/leader_election_role.yaml \
  rbac/leader_election_role_binding.yaml manager/manager.yaml; do
  case $f in /*) ;; *) f=$CONFIG/$f ;; esac
  [ -f "$f" ] || die "no $f (was the image built here, so that its source is in .ctx/?)"
done

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"runAsNonRoot":true,"capabilities":{"drop":["ALL"]},"seccompProfile":{"type":"RuntimeDefault"}}'

# Upstream's files name the namespace rabbitmq-system: rendered without -n,
# then moved into the test namespace here. One -f each: they are separate
# YAML streams, not all starting with "---".
manifests=$(kubectl create --dry-run=client -o json -f "$CRD" -f "$CONFIG/rbac/role.yaml" \
  -f "$CONFIG/rbac/service_account.yaml" -f "$CONFIG/rbac/leader_election_role.yaml" \
  -f "$CONFIG/rbac/leader_election_role_binding.yaml" -f "$CONFIG/manager/manager.yaml") ||
  die "could not render upstream's manifests"
manifests=$(jq -s --arg ns "$NS" --arg image "$IMAGE" --arg rabbitmq "$RABBITMQ" --argjson pod "$pod_security" \
  --argjson sc "$container_security" --argjson init "$init_list" '
  [ .[] | (.items // [.])[] ]
  | map(
    if .kind == "CustomResourceDefinition" then .
    elif .kind == "ClusterRole" then
      .kind = "Role" | .metadata.namespace = $ns
    else .metadata.namespace = $ns end
    | if .kind == "RoleBinding" then .subjects |= map(.namespace = $ns) else . end
    | if .kind == "Deployment" then
        .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
        | .spec.template.spec.securityContext = $pod
        | .spec.template.spec.initContainers = $init
        | .spec.template.spec.containers |= map(
            .image = $image | .imagePullPolicy = "IfNotPresent" | .securityContext = $sc
            | .env = ((.env // []) + [
                { name: "OPERATOR_SCOPE_NAMESPACE", value: $ns },
                { name: "ENABLE_WEBHOOKS", value: "false" },
                { name: "DEFAULT_RABBITMQ_IMAGE", value: $rabbitmq } ]))
      else . end)
  | . + [ { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding",
      metadata: { name: "rabbitmq-cluster-operator-rolebinding", namespace: $ns },
      roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: "rabbitmq-cluster-operator-role" },
      subjects: [ { kind: "ServiceAccount", name: "rabbitmq-cluster-operator", namespace: $ns } ] } ]
  | { apiVersion: "v1", kind: "List", items: . }' <<<"$manifests")
[ "$(jq '[.items[] | select(.kind == "Deployment")] | length' <<<"$manifests")" = 1 ] ||
  die "upstream's manifests did not render exactly one deployment (the operator)"
[ "$(jq -r '[.items[] | select(.kind == "Role" and .metadata.name == "rabbitmq-cluster-operator-role")] | length' <<<"$manifests")" = 1 ] ||
  die "upstream's role.yaml did not render the operator's rules (rabbitmq-cluster-operator-role)"
cluster_scoped=$(jq -r '[.items[] | select(.kind | IN("ClusterRole", "ClusterRoleBinding", "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration", "Namespace")) | "\(.kind)/\(.metadata.name)"] | join(" ")' <<<"$manifests")
[ -z "$cluster_scoped" ] || die "rendered cluster-scoped objects besides the CRD: $cluster_scoped"
# Server-side: the CRD is too large for the annotation client-side apply keeps.
kubectl -n "$NS" apply --server-side --force-conflicts -f - <<<"$manifests" >/dev/null || die "could not apply upstream's manifests"

deployment=deployment/rabbitmq-cluster-operator
kubectl -n "$NS" rollout status "$deployment" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  kubectl -n "$NS" get pods -o wide >&2 || true
  kubectl -n "$NS" logs "$deployment" --all-containers --tail=20 >&2 || true
  die "$deployment did not become available within $((TIMEOUT * 2))s"
}
image=$(kubectl -n "$NS" get "$deployment" -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$image" = "$IMAGE" ] || die "$deployment runs $image, not the image under test ($IMAGE)"
command=$(kubectl -n "$NS" get "$deployment" -o jsonpath='{.spec.template.spec.containers[0].command}')
[ "$command" = '["/manager"]' ] || die "$deployment runs $command, not upstream's command, /manager"
echo "ok   - rabbitmq-cluster-operator is up from upstream's manifests, running the image under test as /manager, watching only $NS (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"
kubectl get crd rabbitmqclusters.rabbitmq.com >/dev/null || die "the RabbitmqCluster CRD is not installed"
echo "ok   - the RabbitmqCluster CRD is served"
# Not at once: an operator that cannot list what it watches exits after a few
# seconds, once its caches time out.
sleep 10
restarts=$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=rabbitmq-cluster-operator -o json |
  jq '[.items[].status.containerStatuses[]?.restartCount] | add // 0')
[ "$restarts" = 0 ] || die "the operator restarted ($restarts)"
echo "ok   - the operator has not restarted"
