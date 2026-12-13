#!/usr/bin/env bats
# Functional test for the RBAC permissions operator (ADR-010), in bats (story
# T.2). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has the operator up in the namespace,
# with the SubjectPermission CRD installed.
#
# Proves the operator does its job, which is to give a subject (here a Group)
# a ClusterRole in every namespace a SubjectPermission selects by regular
# expression, as a RoleBinding, and in namespaces made later as well:
#   - given a SubjectPermission that binds the built-in ClusterRole "view" to
#     a Group in the namespaces matching <prefix>-sel- but not -deny$, it
#     creates RoleBinding view-<group> in each selected namespace, binding
#     that role to that Group;
#   - a selected namespace created afterwards gets the RoleBinding too.
# Controls: no namespace has the RoleBinding before the SubjectPermission; a
# namespace the allow expression matches but the deny expression excludes,
# a namespace it does not match, and the test's own namespace get none.
#
# The namespaces are cluster-scoped and named <test namespace>-r<run>-<case>,
# unique to this run, so the test can run again in the same namespace
# (scripts/smoke-test.sh does, T.2). teardown_file deletes them, and
# smoke/cleanup.sh catches any a failed run left.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$RANDOM
  export RUN
  export PREFIX=$NS-r$RUN GROUP=rbac-functional-$RUN SP=grant-$RUN
  export BINDING=view-rbac-functional-$RUN
  local ns
  for ns in sel-a sel-b sel-deny other; do
    kubectl create namespace "$PREFIX-$ns" >/dev/null
  done
}

teardown_file() {
  # A working operator removes its finalizer when the SubjectPermission is
  # deleted; if it did not, take it off, so the namespace can go.
  kubectl -n "$NS" delete subjectpermissions.managed.openshift.io "$SP" --ignore-not-found --timeout=30s >/dev/null 2>&1 ||
    kubectl -n "$NS" patch subjectpermissions.managed.openshift.io "$SP" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  local ns
  for ns in sel-a sel-b sel-deny other sel-late; do
    kubectl delete namespace "$PREFIX-$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  done
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# granted <namespace>: the RoleBinding is there, and binds ClusterRole view to
# Group $GROUP, and nothing else.
granted() {
  kubectl -n "$1" get rolebinding "$BINDING" -o json 2>/dev/null | jq -e --arg g "$GROUP" '
    .roleRef == { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: "view" }
    and ([.subjects[] | { kind, name }] == [{ kind: "Group", name: $g }])' >/dev/null
}
# none <namespace>: no RoleBinding of this run's Group there.
none() {
  [ "$(kubectl -n "$1" get rolebindings -o json | jq --arg g "$GROUP" '[.items[] | select(any(.subjects[]?; .name == $g))] | length')" = 0 ]
}
both() { granted "$PREFIX-sel-a" && granted "$PREFIX-sel-b"; }
show() { # what the operator did, for a failure message
  kubectl -n "$NS" get subjectpermissions.managed.openshift.io "$SP" -o json 2>/dev/null |
    jq -r '.status.conditions[]? | "  SubjectPermission \(.type)=\(.status): \(.message // "")"' >&2 || true
  kubectl -n "$NS" logs rbac-permissions-operator --tail=15 >&2 || true
}

@test "control: before the SubjectPermission, no namespace grants the Group anything" {
  local ns
  for ns in sel-a sel-b sel-deny other; do
    run none "$PREFIX-$ns"
    assert_success
  done
}

@test "a SubjectPermission bound ClusterRole view to the Group in each selected namespace" {
  jq -n --arg ns "$NS" --arg name "$SP" --arg group "$GROUP" --arg allow "^$PREFIX-sel-" '{
    apiVersion: "managed.openshift.io/v1alpha1", kind: "SubjectPermission", metadata: { name: $name, namespace: $ns },
    spec: {
      subjectKind: "Group", subjectName: $group,
      permissions: [ { clusterRoleName: "view", namespacesAllowedRegex: $allow, namespacesDeniedRegex: "-deny$" } ]
    } }' | kubectl apply -f - >/dev/null

  eventually "$TIMEOUT" both || {
    show
    fail "within ${TIMEOUT}s, expected RoleBinding $BINDING (ClusterRole view, Group $GROUP) in $PREFIX-sel-a and $PREFIX-sel-b"
  }
}

@test "control: the denied namespace, the unselected one and the test's own got none" {
  local ns
  for ns in "$PREFIX-sel-deny" "$PREFIX-other" "$NS"; do
    run none "$ns"
    assert_success
  done
}

@test "a selected namespace created afterwards got the RoleBinding too" {
  kubectl create namespace "$PREFIX-sel-late" >/dev/null
  eventually "$TIMEOUT" granted "$PREFIX-sel-late" || {
    show
    fail "within ${TIMEOUT}s, expected RoleBinding $BINDING in the new namespace $PREFIX-sel-late"
  }
  run none "$PREFIX-other"
  assert_success
}
