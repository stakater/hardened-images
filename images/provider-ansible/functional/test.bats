#!/usr/bin/env bats
# Functional test for provider-ansible (ADR-010, story Y.1).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once scripts/xpkg-smoke.sh has Crossplane install the package, with no
# route to the internet.
#
# Proves the provider does its job, which is to run Ansible for an AnsibleRun,
# and that the collection it ships works without the network: the playbook
# uses kubernetes.core (k8s and k8s_info), which needs the Python libraries
# kubernetes, requests-oauthlib and jsonpatch. Upstream's v0.8.0 image ships
# the collection but not those libraries, so this playbook fails there.
#   - given an AnsibleRun whose playbook makes a ConfigMap with
#     kubernetes.core.k8s and reads it back with kubernetes.core.k8s_info,
#     the ConfigMap exists with its data and the AnsibleRun is Synced and Ready;
#   - when the AnsibleRun is deleted, the provider lets it go (it releases
#     its finalizer). It does not run the playbook with state absent: v0.8.0's
#     Observe sets every AnsibleRun's deletion policy to Orphan
#     (internal/controller/ansibleRun/ansibleRun.go), so Crossplane never calls
#     its Delete (SA-10873). The test removes the ConfigMap itself.
# Control: the ConfigMap does not exist before the AnsibleRun does.
# The AnsibleRun and its ProviderConfig are cluster-scoped: named after the
# namespace, and deleted at the end (the OpenShift cluster outlives the run).
#
# The lease namespace. v0.8.0 starts its AnsibleRun controller only once it
# holds a Lease in the namespace upbound-system, hard-coded (internal/
# controller/ansibleRun/ansibleRun.go, acquireLease; fixed on upstream's main
# by c701f039, 2026-04-29, not released). Where Crossplane runs elsewhere and
# that namespace is missing, the provider waits for ever and reconciles
# nothing (seen in this test's first run, 2026-12-25). So this test, outside
# its own namespace for that reason only: makes upbound-system if the cluster
# has none (marked as this run's, and deleted at the end), and lets the
# provider's service account hold leases there (a Role and RoleBinding,
# deleted at the end).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export RUN="pa-$NS" CM=made-by-ansible
  export OBJECT="ansibleruns.ansible.crossplane.io/$RUN"
  export LEASE_NS=upbound-system
  local sa
  sa=$(kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-ansible \
    -o jsonpath='{.items[0].spec.serviceAccountName}' 2>/dev/null || true)
  [ -n "$sa" ] || { echo "no provider-ansible pod in namespace $NS" >&2; return 1; }
  export SA=$sa
  if ! kubectl get namespace "$LEASE_NS" >/dev/null 2>&1; then
    kubectl create namespace "$LEASE_NS" >/dev/null
    kubectl annotate namespace "$LEASE_NS" "stakater.com/made-by-test=$NS" >/dev/null
  fi
  jq -n --arg lns "$LEASE_NS" --arg ns "$NS" --arg sa "$sa" --arg run "$RUN" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role", metadata: { name: $run, namespace: $lns },
      rules: [ { apiGroups: ["coordination.k8s.io"], resources: ["leases"], verbs: ["get", "create", "update", "delete"] } ] },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding", metadata: { name: $run, namespace: $lns },
      roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: $run },
      subjects: [ { kind: "ServiceAccount", name: $sa, namespace: $ns } ] } ] }' | kubectl apply -f - >/dev/null
}

teardown_file() {
  kubectl delete ansibleruns.ansible.crossplane.io "$RUN" --ignore-not-found --timeout="${TIMEOUT}s" >/dev/null 2>&1 ||
    kubectl patch ansibleruns.ansible.crossplane.io "$RUN" --type=merge -p '{"metadata":{"finalizers":[]}}' >/dev/null 2>&1 || true
  kubectl delete providerconfigs.ansible.crossplane.io "$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "$CM" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$LEASE_NS" delete rolebinding,role "$RUN" --ignore-not-found >/dev/null 2>&1 || true
  if [ "$(kubectl get namespace "$LEASE_NS" -o jsonpath='{.metadata.annotations.stakater\.com/made-by-test}' 2>/dev/null)" = "$NS" ]; then
    kubectl delete namespace "$LEASE_NS" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || true
  fi
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

gone() { ! kubectl -n "$NS" get configmap "$CM" >/dev/null 2>&1; }

@test "control: the ConfigMap does not exist yet" {
  run kubectl -n "$NS" get configmap "$CM"
  assert_failure
}

@test "an AnsibleRun's playbook made the ConfigMap with kubernetes.core.k8s and read it back with k8s_info; Synced and Ready" {
  sa=$SA

  playbook=$(cat <<PLAY
- hosts: localhost
  gather_facts: false
  tasks:
    - name: the ConfigMap, present or absent as the AnsibleRun is
      kubernetes.core.k8s:
        state: "{{ ansible_provider_meta['$RUN'].state }}"
        definition:
          apiVersion: v1
          kind: ConfigMap
          metadata: { name: $CM, namespace: $NS }
          data: { made: by-kubernetes.core }
    - name: read it back
      kubernetes.core.k8s_info: { kind: ConfigMap, namespace: $NS, name: $CM }
      register: got
      when: ansible_provider_meta['$RUN'].state == 'present'
    - ansible.builtin.assert:
        that: [ "got.resources | length == 1", "got.resources[0].data.made == 'by-kubernetes.core'" ]
      when: ansible_provider_meta['$RUN'].state == 'present'
PLAY
)
  jq -n --arg ns "$NS" --arg sa "$sa" --arg run "$RUN" --arg play "$playbook" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "Role",
      metadata: { name: "functional-configmaps", namespace: $ns },
      rules: [ { apiGroups: [""], resources: ["configmaps"], verbs: ["*"] } ] },
    { apiVersion: "rbac.authorization.k8s.io/v1", kind: "RoleBinding",
      metadata: { name: "functional-configmaps", namespace: $ns },
      roleRef: { apiGroup: "rbac.authorization.k8s.io", kind: "Role", name: "functional-configmaps" },
      subjects: [ { kind: "ServiceAccount", name: $sa, namespace: $ns } ] },
    { apiVersion: "ansible.crossplane.io/v1alpha1", kind: "ProviderConfig",
      metadata: { name: $run }, spec: {} },
    { apiVersion: "ansible.crossplane.io/v1alpha1", kind: "AnsibleRun",
      metadata: { name: $run, annotations: { "ansible.crossplane.io/runPolicy": "ObserveAndDelete" } },
      spec: { forProvider: { playbookInline: $play }, providerConfigRef: { name: $run } } }
  ] }' | kubectl apply -f - >/dev/null

  for condition in Synced Ready; do
    run kubectl wait "$OBJECT" --for="condition=$condition" --timeout="$((TIMEOUT * 2))s"
    if [ "$status" -ne 0 ]; then
      echo "the AnsibleRun did not become $condition within $((TIMEOUT * 2))s" >&2
      kubectl get "$OBJECT" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
      kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-ansible --tail=30 >&2 || true
    fi
    assert_success
  done
  run kubectl -n "$NS" get configmap "$CM" -o jsonpath='{.data.made}'
  assert_output by-kubernetes.core
}

@test "deleting the AnsibleRun: the provider lets it go" {
  kubectl delete "$OBJECT" --wait=false >/dev/null
  run kubectl wait "$OBJECT" --for=delete --timeout="$((TIMEOUT * 2))s"
  assert_success
  kubectl -n "$NS" delete configmap "$CM" --ignore-not-found >/dev/null
  eventually "$TIMEOUT" gone || fail "the ConfigMap could not be removed"
}
