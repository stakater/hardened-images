#!/usr/bin/env bash
# Functional test for the Kyverno cleanup controller (ADR-010). Run by
# scripts/smoke-test.sh once images/kyverno/smoke/deploy.sh has Kyverno up
# with this image as its cleanup controller; stacks/kyverno runs it against
# our five images.
#
# Proves the cleanup controller deletes resources, both ways it does:
#   - by schedule: a NamespacedDeletingPolicy (policies.kyverno.io/v1), run
#     every minute, deletes the ConfigMaps of this run labelled
#     stakater.com/fn-expired=yes;
#   - by time to live: a ConfigMap labelled cleanup.kyverno.io/ttl=1s is
#     deleted once its time is up (the TTL controller, every minute by
#     default);
#   - control: a ConfigMap of this run with neither label is still there
#     after both are gone.
# Kyverno's cleanup controller needs leave to delete what a policy names: a
# Role and RoleBinding in the namespace give its service account that, for
# ConfigMaps only, as upstream's own tests do. With the image replaced by
# one that does nothing, nothing is deleted and the test fails.
#
# Re-runnable in the same namespace: every name carries the run's number, and
# what it makes is deleted at the end.
set -euo pipefail

NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
TIMEOUT=${TEST_TIMEOUT:-90}
RUN=$(date +%s)$RANDOM
POLICY=fn-delete-$RUN
SA=${KYVERNO_CLEANUP_SERVICE_ACCOUNT:-kyverno-cleanup-controller}

fail() {
  echo "FAIL - $*" >&2
  exit 1
}
cleanup() {
  kubectl -n "$NS" delete namespaceddeletingpolicies.policies.kyverno.io "$POLICY" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "fn-expired-$RUN" "fn-ttl-$RUN" "fn-keep-$RUN" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete rolebinding,role "fn-cleanup-$RUN" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: fn-cleanup-$RUN
rules:
  - apiGroups: [""]
    resources: [configmaps]
    verbs: [get, list, watch, delete]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: fn-cleanup-$RUN
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: fn-cleanup-$RUN
subjects:
  - kind: ServiceAccount
    name: $SA
    namespace: $NS
---
apiVersion: policies.kyverno.io/v1
kind: NamespacedDeletingPolicy
metadata:
  name: $POLICY
spec:
  schedule: "*/1 * * * *"
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        resources: [configmaps]
  conditions:
    - name: expired-of-this-run
      expression: "has(object.metadata.labels) && object.metadata.labels[?'stakater.com/fn-run'].orValue('') == '$RUN' && object.metadata.labels[?'stakater.com/fn-expired'].orValue('') == 'yes'"
YAML

configmap() { # <name> <extra label line or nothing>
  kubectl -n "$NS" create -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: $1
  labels:
    stakater.com/fn-run: "$RUN"
    $2
data:
  k: v
YAML
}
configmap "fn-keep-$RUN" "" || fail "could not create a ConfigMap"
configmap "fn-expired-$RUN" 'stakater.com/fn-expired: "yes"' || fail "could not create a ConfigMap"
configmap "fn-ttl-$RUN" 'cleanup.kyverno.io/ttl: 1s' || fail "could not create a ConfigMap"

# The schedule fires each minute, the TTL controller looks each minute: give
# both two rounds, and at least TIMEOUT.
limit=$((TIMEOUT > 150 ? TIMEOUT : 150))
gone() { ! kubectl -n "$NS" get configmap "$1" >/dev/null 2>&1; }
deadline=$(($(date +%s) + limit))
until gone "fn-expired-$RUN" && gone "fn-ttl-$RUN"; do
  [ "$(date +%s)" -lt "$deadline" ] || {
    left=""
    gone "fn-expired-$RUN" || left="fn-expired-$RUN (the deleting policy's)"
    gone "fn-ttl-$RUN" || left="$left${left:+ and }fn-ttl-$RUN (the time to live's)"
    fail "after ${limit}s, $left still exists"
  }
  sleep 5
done
echo "ok   - the deleting policy deleted the ConfigMap it names, on its schedule"
echo "ok   - the ConfigMap whose time to live ran out was deleted"
kubectl -n "$NS" get configmap "fn-keep-$RUN" >/dev/null 2>&1 || fail "the ConfigMap with neither label was deleted too"
echo "ok   - control: the ConfigMap with neither label is still there"
