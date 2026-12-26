#!/usr/bin/env bats
# Functional test for provider-family-aws (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once scripts/xpkg-smoke.sh has
# Crossplane install the package.
#
# What this package does, read at v2.10.0 (internal/controller/*/providerconfig,
# and crossplane-runtime's pkg/reconciler/providerconfig at the commit its
# go.mod pins): for each ProviderConfig of its three kinds (aws.m.upbound.io
# ProviderConfig and ClusterProviderConfig, aws.upbound.io ProviderConfig) it
#   - puts the finalizer in-use.crossplane.io on it;
#   - counts the ProviderConfigUsages that name it, in status.users;
#   - tries to delete a usage that no resource controls (an orphan). Under
#     Crossplane 2.5.0 the provider's service account may not delete usages,
#     so the delete is refused and the provider records that as a Warning
#     event (UsageAccounting) on the ProviderConfig: seen in this PR's CI
#     run 51159401973, 2026-12-22 (SA-10341). Either outcome shows it acted;
#     a provider that does nothing gives neither;
#   - releases a usage whose owner is gone;
#   - while a usage remains, refuses to let the ProviderConfig go: it keeps
#     the finalizer and sets the condition Terminating, reason InUse.
# It never reads the credentials a ProviderConfig names: the other members of
# the family do, when a resource uses it. So a ProviderConfig whose secret is
# missing is accepted and handled like any other; that is checked below, as
# what the package does, not as an error it reports.
#
# The managed resource a member would make is played by a ConfigMap here: a
# usage is owned by it, as a member's usage is owned by its resource.
# Control: a ProviderConfig in use is not deleted until its user is gone.
# With the image replaced by one that does nothing (the smoke test's
# mutation check), no finalizer appears and every case fails.
#
# kubectl only, no kubectl exec. Cluster-scoped objects (ClusterProviderConfig,
# the cluster-scoped ProviderConfig) carry this run's number in their names,
# and teardown_file removes everything the run made. Nothing reaches AWS.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN
  export PC="providerconfigs.aws.m.upbound.io"
  export CPC="clusterproviderconfigs.aws.m.upbound.io"
  export LPC="providerconfigs.aws.upbound.io"
  export PCU="providerconfigusages.aws.m.upbound.io"
  export SECRET="fn-aws-creds-$RUN"
  export USED="fn-used-$RUN" SPARE="fn-spare-$RUN" NOSECRET="fn-no-secret-$RUN"
  export CLUSTER="fn-cluster-$RUN" LEGACY="fn-legacy-$RUN"
  export OWNER="fn-owner-$RUN" USAGE="fn-usage-$RUN" ORPHAN="fn-orphan-$RUN"

  kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-family-aws -o name 2>/dev/null | grep -q . || {
    echo "no provider-family-aws pod in namespace $NS" >&2
    return 1
  }
  # The provider's kinds must be served before anything is applied: Crossplane
  # installs the CRDs, and the API server takes a moment to serve them.
  local crd
  for crd in "$PC" "$CPC" "$LPC" "$PCU"; do
    kubectl wait "crd/$crd" --for=condition=Established --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
      echo "the CRD $crd is not established" >&2
      return 1
    }
  done
}

teardown_file() {
  # A usage carries Crossplane's usage finalizer, which only the package
  # releases; with the image replaced by one that does nothing, nobody would.
  # So take it off the usages this run made, then delete all of it. A
  # ProviderConfig's finalizer is the package's: give it the time to release
  # it, and take it off what is left after that.
  local u obj
  for u in "$USAGE" "$ORPHAN"; do
    kubectl -n "$NS" patch "$PCU" "$u" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  kubectl -n "$NS" delete "$PCU" "$USAGE" "$ORPHAN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "$OWNER" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete "$PC" "$USED" "$SPARE" "$NOSECRET" --ignore-not-found --timeout=30s >/dev/null 2>&1 || true
  kubectl delete "$CPC" "$CLUSTER" --ignore-not-found --timeout=30s >/dev/null 2>&1 || true
  kubectl delete "$LPC" "$LEGACY" --ignore-not-found --timeout=30s >/dev/null 2>&1 || true
  for obj in "$PC/$USED" "$PC/$SPARE" "$PC/$NOSECRET"; do
    kubectl -n "$NS" patch "$obj" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  for obj in "$CPC/$CLUSTER" "$LPC/$LEGACY"; do
    kubectl patch "$obj" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
  kubectl -n "$NS" delete secret "$SECRET" --ignore-not-found >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# has_finalizer <kubectl get arguments...>: the object carries in-use.crossplane.io.
has_finalizer() {
  kubectl get "$@" -o json 2>/dev/null | jq -e '(.metadata.finalizers // []) | index("in-use.crossplane.io")' >/dev/null
}
# users_are <n> <kubectl get arguments...>: status.users is <n> (absent is 0).
users_are() {
  local n=$1
  shift
  [ "$(kubectl get "$@" -o json 2>/dev/null | jq -r '.status.users // 0')" = "$n" ]
}
# in_use_blocked <kubectl get arguments...>: being deleted, and held with the
# condition Terminating, reason InUse.
in_use_blocked() {
  kubectl get "$@" -o json 2>/dev/null | jq -e '.metadata.deletionTimestamp != null
    and any(.status.conditions[]?; .type == "Terminating" and .reason == "InUse")' >/dev/null
}
gone() { kubectl get "$@" 2>&1 | grep -q NotFound; }
# usage <name> <ProviderConfig name> [owner uid]: a ProviderConfigUsage in this
# namespace that names the ProviderConfig, as a member's would: labelled with
# the ProviderConfig's name and kind, and, with an owner, controlled by the
# ConfigMap $OWNER and carrying Crossplane's usage finalizer.
usage() {
  jq -n --arg name "$1" --arg pc "$2" --arg uid "${3:-}" --arg owner "$OWNER" '
    { apiVersion: "aws.m.upbound.io/v1beta1", kind: "ProviderConfigUsage",
      metadata: ({ name: $name,
        labels: { "crossplane.io/provider-config": $pc, "crossplane.io/provider-config-kind": "ProviderConfig" } }
        + (if $uid == "" then {} else {
            finalizers: ["finalizer.providerconfigusage.crossplane.io"],
            ownerReferences: [ { apiVersion: "v1", kind: "ConfigMap", name: $owner, uid: $uid, controller: true } ] } end)),
      providerConfigRef: { name: $pc, kind: "ProviderConfig" },
      resourceRef: { apiVersion: "v1", kind: "ConfigMap", name: $owner } }' |
    kubectl -n "$NS" apply -f - >/dev/null
}

@test "the provider takes charge of each kind of ProviderConfig: it puts its finalizer on it" {
  jq -n --arg ns "$NS" --arg secret "$SECRET" --arg used "$USED" --arg spare "$SPARE" \
    --arg cluster "$CLUSTER" --arg legacy "$LEGACY" '
    def creds: { source: "Secret", secretRef: { namespace: $ns, name: $secret, key: "credentials" } };
    { apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "Secret", metadata: { name: $secret, namespace: $ns },
        stringData: { credentials: "[default]\naws_access_key_id = functional-test\naws_secret_access_key = functional-test-only\n" } },
      { apiVersion: "aws.m.upbound.io/v1beta1", kind: "ProviderConfig",
        metadata: { name: $used, namespace: $ns }, spec: { credentials: creds } },
      { apiVersion: "aws.m.upbound.io/v1beta1", kind: "ProviderConfig",
        metadata: { name: $spare, namespace: $ns }, spec: { credentials: creds } },
      { apiVersion: "aws.m.upbound.io/v1beta1", kind: "ClusterProviderConfig",
        metadata: { name: $cluster }, spec: { credentials: creds } },
      { apiVersion: "aws.upbound.io/v1beta1", kind: "ProviderConfig",
        metadata: { name: $legacy }, spec: { credentials: creds } }
    ] }' | kubectl apply -f - >/dev/null

  eventually "$TIMEOUT" has_finalizer -n "$NS" "$PC/$USED" ||
    fail "the namespaced ProviderConfig has no in-use.crossplane.io finalizer after ${TIMEOUT}s: the provider did not reconcile it"
  eventually "$TIMEOUT" has_finalizer "$CPC/$CLUSTER" ||
    fail "the ClusterProviderConfig has no in-use.crossplane.io finalizer after ${TIMEOUT}s"
  eventually "$TIMEOUT" has_finalizer "$LPC/$LEGACY" ||
    fail "the cluster-scoped aws.upbound.io ProviderConfig has no in-use.crossplane.io finalizer after ${TIMEOUT}s"
  users_are 0 -n "$NS" "$PC/$USED" || fail "a ProviderConfig nothing uses counts users"
}

@test "a ProviderConfig whose secret is missing is handled the same: this package never reads credentials" {
  run kubectl -n "$NS" get secret "fn-missing-$RUN"
  assert_failure
  assert_output --partial NotFound
  jq -n --arg ns "$NS" --arg name "$NOSECRET" --arg secret "fn-missing-$RUN" '
    { apiVersion: "aws.m.upbound.io/v1beta1", kind: "ProviderConfig",
      metadata: { name: $name, namespace: $ns },
      spec: { credentials: { source: "Secret", secretRef: { namespace: $ns, name: $secret, key: "credentials" } } } }' |
    kubectl apply -f - >/dev/null
  eventually "$TIMEOUT" has_finalizer -n "$NS" "$PC/$NOSECRET" ||
    fail "the ProviderConfig with a missing secret has no in-use.crossplane.io finalizer after ${TIMEOUT}s"
}

@test "it counts a ProviderConfig's users: one usage owned by a resource makes status.users 1" {
  kubectl -n "$NS" create configmap "$OWNER" --from-literal=role=stands-in-for-a-managed-resource >/dev/null
  uid=$(kubectl -n "$NS" get configmap "$OWNER" -o jsonpath='{.metadata.uid}')
  [ -n "$uid" ] || fail "could not read the owner ConfigMap's uid"
  usage "$USAGE" "$USED" "$uid"
  eventually "$TIMEOUT" users_are 1 -n "$NS" "$PC/$USED" || {
    kubectl -n "$NS" get "$PC/$USED" -o json | jq -c '.status' >&2 || true
    fail "status.users of the ProviderConfig in use is not 1 after ${TIMEOUT}s"
  }
  users_are 0 -n "$NS" "$PC/$SPARE" || fail "the ProviderConfig nobody uses counts a user"
}

# orphan_handled: the orphaned usage is gone, or the provider recorded on the
# ProviderConfig that it could not delete it.
orphan_handled() {
  gone -n "$NS" "$PCU/$ORPHAN" && return 0
  kubectl -n "$NS" get events --field-selector "involvedObject.name=$SPARE" -o json 2>/dev/null |
    jq -e --arg u "$ORPHAN" 'any(.items[]; .reason == "UsageAccounting"
      and (.message | contains("cannot delete ProviderConfigUsage") and contains($u)))' >/dev/null
}

@test "it acts on a usage that no resource controls (an orphan): deletes it, or says why it cannot" {
  usage "$ORPHAN" "$SPARE"
  eventually "$TIMEOUT" orphan_handled ||
    fail "after ${TIMEOUT}s the orphaned ProviderConfigUsage is still there and the provider recorded no attempt to delete it"
  # The provider stops at the refused delete and keeps the ProviderConfig;
  # remove the orphan here, so the next case starts from a ProviderConfig
  # nobody uses.
  kubectl -n "$NS" delete "$PCU" "$ORPHAN" --ignore-not-found --timeout=30s >/dev/null
}

@test "control: a ProviderConfig in use is not deleted; it is held, Terminating, reason InUse" {
  kubectl -n "$NS" delete "$PC/$USED" --wait=false >/dev/null
  eventually "$TIMEOUT" in_use_blocked -n "$NS" "$PC/$USED" || {
    kubectl -n "$NS" get "$PC/$USED" -o json | jq -c '{finalizers: .metadata.finalizers, status}' >&2 || true
    fail "the ProviderConfig in use did not report Terminating/InUse within ${TIMEOUT}s"
  }
  run has_finalizer -n "$NS" "$PC/$USED"
  assert_success
  # The one nobody uses goes at once.
  kubectl -n "$NS" delete "$PC/$SPARE" --wait=false >/dev/null
  eventually "$TIMEOUT" gone -n "$NS" "$PC/$SPARE" ||
    fail "the ProviderConfig nobody uses was not deleted within ${TIMEOUT}s"
}

@test "once its user is gone, the provider releases the usage and the ProviderConfig goes" {
  # The garbage collector marks the owned usage deleted; its finalizer is the
  # package's to remove, once it sees the owner is gone.
  kubectl -n "$NS" delete configmap "$OWNER" >/dev/null
  eventually "$TIMEOUT" gone -n "$NS" "$PCU/$USAGE" ||
    fail "the usage of a deleted owner is still there after ${TIMEOUT}s: the provider did not release it"
  eventually "$TIMEOUT" gone -n "$NS" "$PC/$USED" ||
    fail "the ProviderConfig is still there ${TIMEOUT}s after its last user went"
}
