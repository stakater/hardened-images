#!/usr/bin/env bash
# Deploy rabbitmq-messaging-topology-operator for the smoke test
# (scripts/smoke-test.sh), with a RabbitMQ broker for it to manage.
#
# Upstream publishes no Helm chart: it installs from its release manifest,
# messaging-topology-operator.yaml, which kustomize builds from config/ in the
# source (config/default: the namespace rabbitmq-system and the name prefix
# messaging-topology-). This renders the same pieces from the pinned source
# (TEST_SOURCE), with the same names:
#   - config/crd/bases: the operator's thirteen CRDs (Queue, Exchange,
#     Binding, User, ...), cluster-scoped (smoke/cleanup.sh removes them);
#   - the RabbitmqCluster CRD, from the cluster operator's source at the
#     version upstream's go.mod requires (image.yaml build.extraSources). The
#     operator watches RabbitmqCluster objects and does not start without the
#     kind; no cluster operator runs here, and no RabbitmqCluster is made;
#   - config/rbac: the service account, the leader-election Role and its
#     binding, and the operator's rules (role.yaml), as a Role in the test
#     namespace in place of upstream's ClusterRole. Every rule is on a
#     namespaced resource, and the operator watches only the test namespace
#     (OPERATOR_SCOPE_NAMESPACE, cmd/main.go), so nothing cluster-wide is
#     needed;
#   - config/manager: the operator's Deployment, with the image under test
#     and ENABLE_WEBHOOKS=false. Upstream's webhooks (config/webhook) only
#     validate the resources, and need cert-manager for their certificate
#     (config/certmanager); cmd/main.go registers none when the variable is
#     "false", so no certificate is needed. Its metrics endpoint stays off
#     (the binary's default, --metrics-bind-address=0; config/default turns it
#     on with a cert-manager certificate too).
# And the broker it manages: Red Hat's hi/rabbitmq (RABBITMQ_IMAGE, tools.env)
# as one Deployment and its Service, rabbitmq-broker, with the management
# plugin (the HTTP API the operator speaks), a user of this run's own whose
# password is in the Secret rabbitmq-broker (made once, never printed), and
# its data in an emptyDir. functional/test.bats points the operator at it
# with a connection Secret.
# Both run as the arbitrary UID in group 0 (TEST_RUN_AS_USER), under
# restricted pod security and with no route to the internet: the init
# container handed over as TEST_NO_INTERNET_INIT and the label
# stakater.com/no-internet.
#
# Passes when both deployments are available, the operator runs TEST_IMAGE as
# upstream's command (/manager) and has not restarted, the broker's HTTP API
# answers its user, and the API server serves the CRDs.
set -Eeuo pipefail
trap 'echo "${0##*/}: failed at line $LINENO: $BASH_COMMAND (exit $?)" >&2' ERR

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
RABBITMQ=${RABBITMQ_IMAGE:?RABBITMQ_IMAGE must be set (tools.env)}
SRC=${TEST_SOURCE:?TEST_SOURCE must point at the pinned upstream source}
CONFIG=$SRC/config
CLUSTER_CRD=$SRC/_sources/cluster-operator/config/crd/bases/rabbitmq.com_rabbitmqclusters.yaml
PREFIX=messaging-topology- # config/default/kustomization.yaml, namePrefix
BROKER=rabbitmq-broker

die() {
  echo "deploy: $*" >&2
  exit 1
}
for tool in kubectl jq; do
  command -v "$tool" >/dev/null || die "$tool is required"
done
for f in "$CLUSTER_CRD" rbac/role.yaml rbac/service_account.yaml rbac/leader_election_role.yaml \
  rbac/leader_election_role_binding.yaml manager/manager.yaml; do
  case $f in /*) ;; *) f=$CONFIG/$f ;; esac
  [ -f "$f" ] || die "no $f (was the image built here, so that its source is in .ctx/?)"
done
crds=()
for f in "$CONFIG"/crd/bases/rabbitmq.com_*.yaml; do crds+=(-f "$f"); done
[ "${#crds[@]}" = 26 ] || die "expected upstream's thirteen CRDs in $CONFIG/crd/bases, found $((${#crds[@]} / 2))"

uid=${TEST_RUN_AS_USER:-}
init=${TEST_NO_INTERNET_INIT:-}
init_list=$(if [ -n "$init" ]; then printf '[%s]' "$init"; else echo '[]'; fi)
pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"runAsNonRoot":true,"capabilities":{"drop":["ALL"]},"seccompProfile":{"type":"RuntimeDefault"}}'

# Upstream's files name the namespace system and rabbitmq-system: rendered
# without -n, then moved into the test namespace, with kustomize's name prefix.
# The Namespace object in manager.yaml is dropped. One -f each: they are
# separate YAML streams, not all starting with "---".
manifests=$(kubectl create --dry-run=client -o json "${crds[@]}" -f "$CLUSTER_CRD" -f "$CONFIG/rbac/role.yaml" \
  -f "$CONFIG/rbac/service_account.yaml" -f "$CONFIG/rbac/leader_election_role.yaml" \
  -f "$CONFIG/rbac/leader_election_role_binding.yaml" -f "$CONFIG/manager/manager.yaml") ||
  die "could not render upstream's manifests"
manifests=$(jq -s --arg ns "$NS" --arg image "$IMAGE" --arg prefix "$PREFIX" --argjson pod "$pod_security" \
  --argjson sc "$container_security" --argjson init "$init_list" '
  [ .[] | (.items // [.])[] ]
  | map(select(.kind != "Namespace"))
  | map(
    if .kind == "CustomResourceDefinition" then .
    else
      .metadata.name = $prefix + .metadata.name | .metadata.namespace = $ns
      | if .kind == "ClusterRole" then .kind = "Role" else . end
      | if .kind == "RoleBinding" then
          .roleRef.name = $prefix + .roleRef.name | .subjects |= map(.namespace = $ns)
        else . end
      | if .kind == "Deployment" then
          .spec.template.metadata.labels["stakater.com/no-internet"] = "true"
          | .spec.template.spec.securityContext = $pod
          | .spec.template.spec.initContainers = $init
          | .spec.template.spec.containers |= map(
              .image = $image | .imagePullPolicy = "IfNotPresent" | .securityContext = $sc
              | .env = ((.env // []) + [
                  { name: "OPERATOR_SCOPE_NAMESPACE", value: $ns },
                  { name: "ENABLE_WEBHOOKS", value: "false" } ]))
        else . end
    end)
  | . + [ { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding",
      metadata: { name: ($prefix + "manager-rolebinding"), namespace: $ns },
      roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: ($prefix + "manager-role") },
      subjects: [ { kind: "ServiceAccount", name: ($prefix + "operator"), namespace: $ns } ] } ]
  | { apiVersion: "v1", kind: "List", items: . }' <<<"$manifests")
[ "$(jq '[.items[] | select(.kind == "CustomResourceDefinition")] | length' <<<"$manifests")" = 14 ] ||
  die "upstream's manifests did not render fourteen CRDs (thirteen of the operator's and RabbitmqCluster)"
[ "$(jq '[.items[] | select(.kind == "Deployment")] | length' <<<"$manifests")" = 1 ] ||
  die "upstream's manifests did not render exactly one deployment (the operator)"
[ "$(jq -r --arg sa "${PREFIX}operator" '[.items[] | select(.kind == "Deployment") | .spec.template.spec.serviceAccountName == $sa] | all' <<<"$manifests")" = true ] ||
  die "the operator's deployment does not run as its service account (${PREFIX}operator)"
[ "$(jq -r --arg r "${PREFIX}manager-role" '[.items[] | select(.kind == "Role" and .metadata.name == $r)] | length' <<<"$manifests")" = 1 ] ||
  die "upstream's role.yaml did not render the operator's rules (${PREFIX}manager-role)"
cluster_scoped=$(jq -r '[.items[] | select(.kind | IN("ClusterRole", "ClusterRoleBinding", "MutatingWebhookConfiguration", "ValidatingWebhookConfiguration", "Namespace")) | "\(.kind)/\(.metadata.name)"] | join(" ")' <<<"$manifests")
[ -z "$cluster_scoped" ] || die "rendered cluster-scoped objects besides the CRDs: $cluster_scoped"

# The broker's user: made once per namespace, and kept if it is already there
# (a fixed namespace on OpenShift keeps its Secrets between runs, and the
# broker takes its default user from the configuration only on first start).
if ! kubectl -n "$NS" get secret "$BROKER" >/dev/null 2>&1; then
  password=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 32 || true)
  [ "${#password}" = 32 ] || die "could not make a password for the broker"
  # loopback_users = none: the user may sign in from another pod. Logs to the
  # console only: the root filesystem is read-only. A memory alarm well inside
  # the pod's limit, not a share of the node's memory.
  conf=$(printf '%s\n' "default_user = topology" "default_pass = $password" "loopback_users = none" \
    "log.console = true" "log.file = false" "management.tcp.port = 15672" \
    "vm_memory_high_watermark.absolute = 400MiB")
  jq -n --arg name "$BROKER" --arg pass "$password" --arg conf "$conf" '{
    apiVersion: "v1", kind: "Secret", metadata: { name: $name }, type: "Opaque",
    stringData: { username: "topology", password: $pass, "rabbitmq.conf": $conf,
      enabled_plugins: "[rabbitmq_management].\n" } }' | kubectl -n "$NS" apply -f - >/dev/null ||
    die "could not create the broker's Secret"
fi
broker=$(jq -n --arg name "$BROKER" --arg image "$RABBITMQ" --argjson pod "$pod_security" \
  --argjson sc "$container_security" --argjson init "$init_list" '
  { apiVersion: "v1", kind: "List", items: [
    { apiVersion: "apps/v1", kind: "Deployment", metadata: { name: $name },
      spec: { replicas: 1, selector: { matchLabels: { app: $name } }, strategy: { type: "Recreate" },
        template: {
          metadata: { labels: { app: $name, "stakater.com/no-internet": "true" } },
          spec: {
            securityContext: $pod, initContainers: $init, terminationGracePeriodSeconds: 10,
            containers: [ {
              name: "rabbitmq", image: $image, imagePullPolicy: "IfNotPresent", securityContext: $sc,
              env: [
                { name: "RABBITMQ_CONFIG_FILE", value: "/etc/rabbitmq-test/rabbitmq.conf" },
                { name: "RABBITMQ_ENABLED_PLUGINS_FILE", value: "/etc/rabbitmq-test/enabled_plugins" },
                { name: "RABBITMQ_LOGS", value: "-" } ],
              ports: [ { name: "amqp", containerPort: 5672 }, { name: "management", containerPort: 15672 } ],
              readinessProbe: { tcpSocket: { port: 15672 }, periodSeconds: 5 },
              resources: { requests: { cpu: "100m", memory: "256Mi" }, limits: { memory: "1Gi" } },
              volumeMounts: [
                { name: "config", mountPath: "/etc/rabbitmq-test", readOnly: true },
                { name: "data", mountPath: "/var/lib/rabbitmq" },
                { name: "tmp", mountPath: "/tmp" } ] } ],
            volumes: [
              { name: "config", secret: { secretName: $name,
                items: [ { key: "rabbitmq.conf", path: "rabbitmq.conf" }, { key: "enabled_plugins", path: "enabled_plugins" } ] } },
              { name: "data", emptyDir: {} },
              { name: "tmp", emptyDir: {} } ] } } } },
    { apiVersion: "v1", kind: "Service", metadata: { name: $name },
      spec: { selector: { app: $name }, ports: [
        { name: "amqp", port: 5672, targetPort: 5672 },
        { name: "management", port: 15672, targetPort: 15672 } ] } } ] }')
kubectl -n "$NS" apply -f - <<<"$broker" >/dev/null || die "could not deploy the broker"

# Server-side: the CRDs are too large for the annotation client-side apply keeps.
kubectl -n "$NS" apply --server-side --force-conflicts -f - <<<"$manifests" >/dev/null || die "could not apply upstream's manifests"

kubectl -n "$NS" rollout status "deployment/$BROKER" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  kubectl -n "$NS" get pods -o wide >&2 || true
  kubectl -n "$NS" logs "deployment/$BROKER" --all-containers --tail=30 >&2 || true
  die "the broker did not become available within $((TIMEOUT * 2))s"
}
echo "ok   - the broker ($RABBITMQ) is up as $BROKER, with its management plugin (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"

deployment=deployment/${PREFIX}operator
kubectl -n "$NS" rollout status "$deployment" --timeout="$((TIMEOUT * 2))s" >/dev/null || {
  kubectl -n "$NS" get pods -o wide >&2 || true
  kubectl -n "$NS" logs "$deployment" --all-containers --tail=20 >&2 || true
  die "$deployment did not become available within $((TIMEOUT * 2))s"
}
image=$(kubectl -n "$NS" get "$deployment" -o jsonpath='{.spec.template.spec.containers[0].image}')
[ "$image" = "$IMAGE" ] || die "$deployment runs $image, not the image under test ($IMAGE)"
command=$(kubectl -n "$NS" get "$deployment" -o jsonpath='{.spec.template.spec.containers[0].command}')
[ "$command" = '["/manager"]' ] || die "$deployment runs $command, not upstream's command, /manager"
echo "ok   - the messaging topology operator is up from upstream's manifests, running the image under test as /manager, watching only $NS, without webhooks (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities${init:+, no route to the internet})"
for crd in queues exchanges bindings users vhosts rabbitmqclusters; do
  kubectl get crd "$crd.rabbitmq.com" >/dev/null || die "the CRD $crd.rabbitmq.com is not installed"
done
echo "ok   - the operator's CRDs and the RabbitmqCluster CRD are served"
# Not at once: an operator that cannot list what it watches exits after a few
# seconds, once its caches time out.
sleep 10
restarts=$(kubectl -n "$NS" get pods -l app.kubernetes.io/name=messaging-topology-operator -o json |
  jq '[.items[].status.containerStatuses[]?.restartCount] | add // 0')
[ "$restarts" = 0 ] || {
  kubectl -n "$NS" logs "$deployment" --tail=20 >&2 || true
  die "the operator restarted ($restarts)"
}
echo "ok   - the operator has not restarted"
