#!/usr/bin/env bats
# Functional test for the patch operator (ADR-010), in bats (story T.2).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once smoke/deploy.sh has the operator up in the namespace, with the Patch
# CRD installed and the creation-time webhook off.
#
# Proves the operator does its job, which is to apply a declared patch to a
# target object and keep it applied, with values taken from other objects,
# acting as the ServiceAccount the Patch names:
#   - a Patch sets a field on its target ConfigMap, with a value read from a
#     source ConfigMap through the patch template;
#   - it enforces the patch: a change that undoes it is reverted;
#   - a change to the source flows into the target.
# Controls: before the Patch the target has neither field; a ConfigMap the
# Patch does not name is never touched.
#
# The operator patches as the Patch's ServiceAccount: it asks for a token
# (TokenRequest) and starts a controller of its own that watches the target
# and the source cluster-wide. So the ServiceAccount gets a Role in this
# namespace to read and patch ConfigMaps, and a ClusterRole to list and watch
# them, bound to this run's ServiceAccount (both named after the namespace;
# smoke/cleanup.sh removes them). Every other name carries a suffix unique to this run, so the test can
# run again in the same namespace (scripts/smoke-test.sh does, T.2).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN
  export SA=patcher-$RUN PATCH=patch-$RUN TARGET=target-$RUN SOURCE=source-$RUN OTHER=other-$RUN
  export WATCHER=patch-operator-watcher-$NS
  jq -n --arg ns "$NS" --arg sa "$SA" --arg watcher "$WATCHER" --arg target "$TARGET" --arg source "$SOURCE" --arg other "$OTHER" '{
    apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: $sa, namespace: $ns } },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role", metadata: { name: $sa, namespace: $ns },
      rules: [ { apiGroups: [""], resources: ["configmaps"], verbs: ["get", "list", "watch", "patch", "update"] } ] },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding", metadata: { name: $sa, namespace: $ns },
      roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: $sa },
      subjects: [ { kind: "ServiceAccount", name: $sa, namespace: $ns } ] },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRole", metadata: { name: $watcher },
      rules: [ { apiGroups: [""], resources: ["configmaps"], verbs: ["list", "watch"] } ] },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "ClusterRoleBinding", metadata: { name: $watcher },
      roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "ClusterRole", name: $watcher },
      subjects: [ { kind: "ServiceAccount", name: $sa, namespace: $ns } ] },
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: $target, namespace: $ns }, data: { kept: "as created" } },
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: $source, namespace: $ns }, data: { colour: "blue" } },
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: $other, namespace: $ns }, data: { kept: "as created" } }
  ] }' | kubectl apply -f - >/dev/null
}

teardown_file() {
  # A working operator removes its finalizer when the Patch is deleted; if it
  # did not, take it off, so the namespace can go.
  kubectl -n "$NS" delete patches.redhatcop.redhat.io "$PATCH" --ignore-not-found --timeout=30s >/dev/null 2>&1 ||
    kubectl -n "$NS" patch patches.redhatcop.redhat.io "$PATCH" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# field <ConfigMap> <key>: its value, or "" if it has none.
field() { kubectl -n "$NS" get configmap "$1" -o json | jq -r --arg k "$2" '.data[$k] // ""'; }
is() { [ "$(field "$1" "$2")" = "$3" ]; }
show() { # what the operator did, for a failure message
  kubectl -n "$NS" get configmap "$TARGET" "$OTHER" -o json 2>/dev/null | jq -r '.items[] | "  ConfigMap \(.metadata.name): \(.data)"' >&2 || true
  kubectl -n "$NS" get patches.redhatcop.redhat.io "$PATCH" -o json 2>/dev/null |
    jq -r '.status.conditions[]? | "  Patch \(.type)=\(.status): \(.message // .reason)"' >&2 || true
  kubectl -n "$NS" logs patch-operator --tail=15 >&2 || true
}

@test "control: before the Patch, the target has neither patched field" {
  run field "$TARGET" patched
  assert_output ""
  run field "$TARGET" colour
  assert_output ""
}

@test "a Patch set its field on the target, with a value read from the source" {
  jq -n --arg ns "$NS" --arg name "$PATCH" --arg sa "$SA" --arg target "$TARGET" --arg source "$SOURCE" '{
    apiVersion: "redhatcop.redhat.io/v1alpha1", kind: "Patch", metadata: { name: $name, namespace: $ns },
    spec: {
      serviceAccountRef: { name: $sa },
      patches: { colour: {
        targetObjectRef: { apiVersion: "v1", kind: "ConfigMap", name: $target, namespace: $ns },
        sourceObjectRefs: [ { apiVersion: "v1", kind: "ConfigMap", name: $source, namespace: $ns } ],
        patchType: "application/merge-patch+json",
        patchTemplate: "data:\n  patched: \"yes\"\n  colour: \"{{ (index . 1).data.colour }}\"\n"
      } }
    } }' | kubectl apply -f - >/dev/null

  eventually "$TIMEOUT" is "$TARGET" colour blue || {
    show
    fail "within ${TIMEOUT}s, expected ConfigMap $TARGET to have patched=yes and colour=blue"
  }
  run field "$TARGET" patched
  assert_output yes
  run field "$TARGET" kept
  assert_output "as created"
}

@test "it enforced the patch: a change that undid it was reverted" {
  kubectl -n "$NS" patch configmap "$TARGET" --type=merge -p '{"data":{"patched":"no"}}' >/dev/null
  eventually "$TIMEOUT" is "$TARGET" patched yes || {
    show
    fail "within ${TIMEOUT}s, expected the operator to set patched back to yes on $TARGET"
  }
}

@test "a change to the source flowed into the target" {
  kubectl -n "$NS" patch configmap "$SOURCE" --type=merge -p '{"data":{"colour":"green"}}' >/dev/null
  eventually "$TIMEOUT" is "$TARGET" colour green || {
    show
    fail "within ${TIMEOUT}s, expected colour=green on $TARGET, from $SOURCE"
  }
}

@test "control: the ConfigMap the Patch does not name was not touched" {
  run kubectl -n "$NS" get configmap "$OTHER" -o json
  assert_success
  run jq -c '.data' <<<"$output"
  assert_output '{"kept":"as created"}'
}
