#!/usr/bin/env bash
# Deploy the RBAC permissions operator for the smoke test (scripts/smoke-test.sh).
#
# The operator needs its CRD and RBAC to start. Both come from the pinned
# upstream source (TEST_SOURCE):
#   - deploy/crds: the SubjectPermission CRD;
#   - deploy/cluster_role.yaml: what the operator may do. Upstream grants it
#     everything (it binds any ClusterRole a SubjectPermission names, which
#     Kubernetes allows only to a holder of that role's rights), and so does
#     this test, as the product does.
# Then one pod under restricted pod security, with no route to the internet,
# with the environment upstream's deploy/operator.yaml gives it: its
# namespace and its pod's name (it takes a leader lock owned by its pod).
# Passes when the operator's pod is Ready and has not restarted.
# smoke/cleanup.sh removes what this creates outside the namespace.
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
[ -d "$SRC/deploy/crds" ] && [ -f "$SRC/deploy/cluster_role.yaml" ] || {
  echo "deploy: no CRD or RBAC under $SRC/deploy (was the image built here, so that its source is in .ctx/?)" >&2
  exit 1
}

pod_security=$(jq -cn --arg uid "$uid" '{ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
  + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)')
container_security='{"allowPrivilegeEscalation":false,"readOnlyRootFilesystem":true,"capabilities":{"drop":["ALL"]}}'

# The CRD (removed by cleanup.sh if this run made it), a ClusterRole and
# binding named after the namespace (removed by cleanup.sh), and one pod.
#
# A cluster may have the CRD already (issue #757: the OpenShift test
# cluster's, put there by its cluster management, annotated do-not-delete).
# That one is never installed over, changed or deleted (ADR-007 rev 6, rule
# 2; smoke/crd-groups.txt marks the group "unserved" so that this script
# decides). It is used as it is only if all three hold, else the run fails
# and says which:
#   - its schema is the pinned source's (descriptions aside), so the test
#     exercises the operator against the API it was built for;
#   - no SubjectPermission exists outside this namespace: the operator
#     watches every namespace (upstream's main.go does not read
#     WATCH_NAMESPACE), so it would act on them and change the cluster;
#   - no other rbac-permissions-operator holds its leader lock anywhere: it
#     would do this test's work too, and the do-nothing control could not
#     tell the two apart.
CRD=subjectpermissions.managed.openshift.io
die() {
  echo "deploy: $*" >&2
  exit 1
}
# What makes two CRDs the same API: names, scope, and each version's schema,
# without descriptions (a string-valued description only: a property named
# description stays).
SHAPE='{ group: .spec.group, names: (.spec.names | { kind, listKind, plural, singular }), scope: .spec.scope,
  versions: ([.spec.versions[] | { name, served, storage, subresources,
    schema: (.schema | walk(if type == "object" and (.description | type) == "string" then del(.description) else . end)) }] | sort_by(.name)) }'
theirs=$(kubectl get crd "$CRD" --ignore-not-found -o json) || die "could not ask the cluster whether it has $CRD"
if [ -z "$theirs" ]; then
  kubectl apply --server-side -f "$SRC/deploy/crds" >/dev/null
  kubectl wait --for=condition=Established "crd/$CRD" --timeout="${TIMEOUT}s" >/dev/null
else
  [ "$(jq -r '.metadata.deletionTimestamp // empty' <<<"$theirs")" = "" ] ||
    die "the cluster's $CRD is being deleted: a test never installs over a CRD that is going away (a finalizer holds it; a person must clear it)"
  ours=$(kubectl create --dry-run=client -o json -f "$SRC/deploy/crds/managed.openshift.io_subjectpermissions.yaml") ||
    die "could not read the pinned source's CRD"
  [ "$(jq -cS "$SHAPE" <<<"$theirs")" = "$(jq -cS "$SHAPE" <<<"$ours")" ] ||
    die "the cluster already has $CRD (controller-gen $(jq -r '.metadata.annotations["controller-gen.kubebuilder.io/version"] // "unknown"' <<<"$theirs")), and its schema is not the pinned source's (controller-gen $(jq -r '.metadata.annotations["controller-gen.kubebuilder.io/version"] // "unknown"' <<<"$ours")): the test would not exercise the API this build serves, and it never changes a CRD it did not make (ADR-007 rev 6, rule 2)"
  others=$(kubectl get "$CRD" -A -o json | jq -r --arg ns "$NS" '[.items[] | select(.metadata.namespace != $ns) | "\(.metadata.namespace)/\(.metadata.name)"] | join(" ")') ||
    die "could not list the SubjectPermissions on the cluster"
  [ -z "$others" ] ||
    die "the cluster has SubjectPermissions of its own ($others): the operator under test watches every namespace and would act on them, changing the cluster (ADR-007 rev 6, rule 1)"
  locks=$({
    kubectl get configmaps -A --field-selector metadata.name=rbac-permissions-operator-lock -o json
    kubectl get leases.coordination.k8s.io -A --field-selector metadata.name=bd14765d.openshift.io -o json
  } | jq -rs --arg ns "$NS" '[.[].items[] | select(.metadata.namespace != $ns) | "\(.kind) \(.metadata.namespace)/\(.metadata.name)"] | join(", ")') ||
    die "could not look for another rbac-permissions-operator's leader lock"
  [ -z "$locks" ] ||
    die "another rbac-permissions-operator runs on this cluster (its leader lock: $locks): it would do this test's work too, so the test could not show that the image under test does it"
  echo "ok   - the cluster has $CRD already, with the pinned source's schema, no SubjectPermission of its own and no other operator for it: used as it is, not installed, changed or deleted"
fi
kubectl create -f "$SRC/deploy/cluster_role.yaml" --dry-run=client -o json |
  jq --arg name "rbac-permissions-operator-$NS" '.metadata.name = $name' | kubectl apply -f - >/dev/null
jq -n --arg ns "$NS" --arg name "rbac-permissions-operator-$NS" '{ apiVersion: "v1", kind: "List", items: [
  { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: "rbac-permissions-operator", namespace: $ns } },
  { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $name },
    roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $name },
    subjects: [ { kind: "ServiceAccount", name: "rbac-permissions-operator", namespace: $ns } ] }
] }' | kubectl apply -f - >/dev/null

# --metrics-bind-address=0: no controller-runtime metrics server. The
# operator's own metrics (port 8181) start regardless; the ServiceMonitor it
# then tries to create needs Prometheus Operator's CRD, and its absence is
# only logged.
jq -n --arg image "$IMAGE" --argjson pod "$pod_security" --argjson sc "$container_security" --argjson init "$init_list" '{
  apiVersion: "v1", kind: "Pod",
  metadata: { name: "rbac-permissions-operator", labels: { "app.kubernetes.io/name": "rbac-permissions-operator", "stakater.com/no-internet": "true" } },
  spec: {
    restartPolicy: "Never", serviceAccountName: "rbac-permissions-operator", securityContext: $pod,
    initContainers: $init,
    containers: [ {
      name: "manager", image: $image, imagePullPolicy: "IfNotPresent",
      args: [ "--metrics-bind-address=0", "--health-probe-bind-address=:8081" ],
      env: [
        { name: "WATCH_NAMESPACE", value: "" },
        { name: "OPERATOR_NAME", value: "rbac-permissions-operator" },
        { name: "POD_NAME", valueFrom: { fieldRef: { fieldPath: "metadata.name" } } },
        { name: "OPERATOR_NAMESPACE", valueFrom: { fieldRef: { fieldPath: "metadata.namespace" } } }
      ],
      ports: [ { containerPort: 8081 } ],
      securityContext: $sc,
      readinessProbe: { httpGet: { path: "/readyz", port: 8081 }, periodSeconds: 3, failureThreshold: 60 },
      livenessProbe: { httpGet: { path: "/healthz", port: 8081 }, periodSeconds: 10, failureThreshold: 6 }
    } ]
  } }' | kubectl -n "$NS" apply -f - >/dev/null

deadline=$(($(date +%s) + TIMEOUT * 2))
while :; do
  ready=$(kubectl -n "$NS" get pod rbac-permissions-operator -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
  phase=$(kubectl -n "$NS" get pod rbac-permissions-operator -o jsonpath='{.status.phase}' 2>/dev/null || true)
  [ "$ready" = "True" ] && break
  case "$phase" in Failed | Succeeded)
    echo "deploy: the operator exited before becoming ready (phase $phase)" >&2
    kubectl -n "$NS" logs rbac-permissions-operator --tail=20 >&2 || true
    exit 1
    ;;
  esac
  if [ "$(date +%s)" -ge "$deadline" ]; then
    echo "deploy: the operator did not become ready within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs rbac-permissions-operator --tail=20 >&2 || true
    exit 1
  fi
  sleep 3
done
restarts=$(kubectl -n "$NS" get pod rbac-permissions-operator -o jsonpath='{.status.containerStatuses[0].restartCount}')
[ "$restarts" = "0" ] || {
  echo "deploy: the operator restarted ($restarts)" >&2
  exit 1
}
echo "ok   - the operator is ready (UID ${uid:-assigned by the cluster}, read-only root filesystem, no capabilities, no route to the internet), no restarts"
