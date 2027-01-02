#!/usr/bin/env bats
# Functional test for the Azure workload identity operator (ADR-010), in bats
# (story T.2). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has the operator up in the namespace
# with its CRDs installed.
#
# The operator's job is to give pods an Azure identity without stored
# credentials: a ServiceAccount annotated with an Azure client ID and tenant
# ID, which Azure's workload identity webhook turns into a projected token.
# Two of its controllers create the identity in Azure (Issuer,
# WorkloadIdentity) and cannot run without it. The third,
# WorkloadIdentityOutput, needs no Azure: it reads the client ID and tenant ID
# that Azure Service Operator wrote to a Secret or ConfigMap and makes the
# annotated ServiceAccount from them. That is what this test proves:
#   - from a Secret with Azure Service Operator's keys (AZURE_CLIENT_ID,
#     AZURE_TENANT_ID), it makes the ServiceAccount, annotated and labelled
#     with its owner, and reports Ready;
#   - from a ConfigMap with camelCase keys (clientId, tenantId), the same;
#   - a change to the source flows into the ServiceAccount;
#   - deleting the WorkloadIdentityOutput removes its ServiceAccount.
# Controls: before anything, no ServiceAccount exists; a source without the
# keys makes none and is reported; a ServiceAccount another owner holds is
# left as it was.
#
# Everything is in this namespace, and every name carries a suffix unique to
# this run, so the test can run again in the same namespace
# (scripts/smoke-test.sh does, T.2). Every kubectl call has a deadline.
# bats runs the cases in this order; each starts from what the last left.

# k: kubectl, with a deadline on every request.
k() { kubectl --request-timeout=30s "$@"; }

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN
  export FROM_SECRET=from-secret-$RUN FROM_CM=from-cm-$RUN EMPTY=empty-$RUN HELD=held-$RUN
  export SA_SECRET=app-secret-$RUN SA_CM=app-cm-$RUN SA_EMPTY=app-empty-$RUN SA_HELD=app-held-$RUN
  export CLIENT=11111111-2222-3333-4444-555555555555 TENANT=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
  export CLIENT2=66666666-7777-8888-9999-000000000000
  jq -n --arg ns "$NS" --arg run "$RUN" --arg sa_held "$SA_HELD" \
    --arg client "$CLIENT" --arg tenant "$TENANT" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Secret", metadata: { name: ("aso-secret-" + $run), namespace: $ns },
      stringData: { AZURE_CLIENT_ID: $client, AZURE_TENANT_ID: $tenant } },
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: ("aso-cm-" + $run), namespace: $ns },
      data: { clientId: $client, tenantId: $tenant } },
    { apiVersion: "v1", kind: "ConfigMap", metadata: { name: ("aso-empty-" + $run), namespace: $ns },
      data: { unrelated: "no identity here" } },
    { apiVersion: "v1", kind: "ServiceAccount", metadata: { name: $sa_held, namespace: $ns,
      labels: { "workloadidentityoutput.stakater.com/owner-name": "someone-else",
                "workloadidentityoutput.stakater.com/owner-namespace": $ns },
      annotations: { "azure.workload.identity/client-id": "kept" } } }
  ] }' | k apply -f - >/dev/null
}

teardown_file() {
  # A working operator removes its finalizer when a WorkloadIdentityOutput is
  # deleted; if it did not, take it off, so the namespace can go.
  local name
  for name in "$FROM_SECRET" "$FROM_CM" "$EMPTY" "$HELD"; do
    k -n "$NS" delete workloadidentityoutputs.workloadidentity.stakater.com "$name" --ignore-not-found --timeout=30s >/dev/null 2>&1 ||
      k -n "$NS" patch workloadidentityoutputs.workloadidentity.stakater.com "$name" --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1 || true
  done
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# output_of <name> <kind Secret|ConfigMap> <source> <service account>: make a
# WorkloadIdentityOutput in this namespace.
output_of() {
  jq -n --arg ns "$NS" --arg name "$1" --arg kind "$2" --arg source "$3" --arg sa "$4" '{
    apiVersion: "workloadidentity.stakater.com/v1alpha1", kind: "WorkloadIdentityOutput",
    metadata: { name: $name, namespace: $ns },
    spec: { source: { kind: $kind, name: $source }, target: { namespace: $ns, serviceAccountName: $sa } } }' |
    k apply -f - >/dev/null
}
# annotation <service account> <key>: its value, or "" if it or the account is missing.
annotation() {
  k -n "$NS" get serviceaccount "$1" -o json 2>/dev/null | jq -r --arg k "$2" '.metadata.annotations[$k] // ""'
}
has() { [ "$(annotation "$1" "$2")" = "$3" ]; }
# condition <output> <type>: "<status> <reason>", or "" if none yet.
condition() {
  k -n "$NS" get workloadidentityoutputs.workloadidentity.stakater.com "$1" -o json 2>/dev/null |
    jq -r --arg t "$2" '.status.conditions[]? | select(.type == $t) | "\(.status) \(.reason)"'
}
condition_is() { [ "$(condition "$1" "$2")" = "$3" ]; }
gone() { ! k -n "$NS" get serviceaccount "$1" -o name >/dev/null 2>&1; }
show() { # what the operator did, for a failure message
  k -n "$NS" get workloadidentityoutputs.workloadidentity.stakater.com -o json 2>/dev/null |
    jq -r '.items[] | "  WorkloadIdentityOutput \(.metadata.name): \([.status.conditions[]? | "\(.type)=\(.status) \(.reason)"] | join(", "))"' >&2 || true
  k -n "$NS" get serviceaccounts -o json 2>/dev/null |
    jq -r '.items[] | select(.metadata.name | startswith("app-")) | "  ServiceAccount \(.metadata.name): \(.metadata.annotations // {})"' >&2 || true
  k -n "$NS" logs azure-workload-identity-operator --tail=15 >&2 || true
}

@test "control: before any WorkloadIdentityOutput, none of the ServiceAccounts exists" {
  run gone "$SA_SECRET"
  assert_success
  run gone "$SA_CM"
  assert_success
  run gone "$SA_EMPTY"
  assert_success
}

@test "from a Secret with Azure Service Operator's keys, it made the annotated ServiceAccount and reports Ready" {
  output_of "$FROM_SECRET" Secret "aso-secret-$RUN" "$SA_SECRET"
  eventually "$TIMEOUT" has "$SA_SECRET" azure.workload.identity/client-id "$CLIENT" || {
    show
    fail "within ${TIMEOUT}s, expected ServiceAccount $SA_SECRET with azure.workload.identity/client-id=$CLIENT"
  }
  run annotation "$SA_SECRET" azure.workload.identity/tenant-id
  assert_output "$TENANT"
  run k -n "$NS" get serviceaccount "$SA_SECRET" -o jsonpath='{.metadata.labels.workloadidentityoutput\.stakater\.com/owner-name}'
  assert_output "$FROM_SECRET"
  eventually "$TIMEOUT" condition_is "$FROM_SECRET" Ready "True Ready" || {
    show
    fail "within ${TIMEOUT}s, expected WorkloadIdentityOutput $FROM_SECRET to report Ready=True"
  }
}

@test "from a ConfigMap with camelCase keys, it made the annotated ServiceAccount" {
  output_of "$FROM_CM" ConfigMap "aso-cm-$RUN" "$SA_CM"
  eventually "$TIMEOUT" has "$SA_CM" azure.workload.identity/tenant-id "$TENANT" || {
    show
    fail "within ${TIMEOUT}s, expected ServiceAccount $SA_CM with azure.workload.identity/tenant-id=$TENANT"
  }
  run annotation "$SA_CM" azure.workload.identity/client-id
  assert_output "$CLIENT"
}

@test "a change to the source Secret flowed into the ServiceAccount" {
  k -n "$NS" patch secret "aso-secret-$RUN" --type=merge -p "{\"stringData\":{\"AZURE_CLIENT_ID\":\"$CLIENT2\"}}" >/dev/null
  eventually "$TIMEOUT" has "$SA_SECRET" azure.workload.identity/client-id "$CLIENT2" || {
    show
    fail "within ${TIMEOUT}s, expected azure.workload.identity/client-id=$CLIENT2 on $SA_SECRET, from the changed Secret"
  }
}

@test "control: a source without the keys made no ServiceAccount, and the output says why" {
  output_of "$EMPTY" ConfigMap "aso-empty-$RUN" "$SA_EMPTY"
  eventually "$TIMEOUT" condition_is "$EMPTY" Ready "False SourceDataInvalid" || {
    show
    fail "within ${TIMEOUT}s, expected WorkloadIdentityOutput $EMPTY to report Ready=False, SourceDataInvalid"
  }
  run gone "$SA_EMPTY"
  assert_success
}

@test "control: a ServiceAccount another owner holds was left as it was" {
  output_of "$HELD" Secret "aso-secret-$RUN" "$SA_HELD"
  eventually "$TIMEOUT" condition_is "$HELD" Ready "False ServiceAccountReconcileFailed" || {
    show
    fail "within ${TIMEOUT}s, expected WorkloadIdentityOutput $HELD to refuse $SA_HELD (Ready=False, ServiceAccountReconcileFailed)"
  }
  run annotation "$SA_HELD" azure.workload.identity/client-id
  assert_output kept
  run annotation "$SA_HELD" azure.workload.identity/tenant-id
  assert_output ""
}

@test "deleting a WorkloadIdentityOutput removed the ServiceAccount it made, and no other" {
  k -n "$NS" delete workloadidentityoutputs.workloadidentity.stakater.com "$FROM_SECRET" --timeout=60s >/dev/null || {
    show
    fail "WorkloadIdentityOutput $FROM_SECRET was not deleted within 60s (its finalizer was not removed)"
  }
  eventually "$TIMEOUT" gone "$SA_SECRET" || {
    show
    fail "within ${TIMEOUT}s, expected ServiceAccount $SA_SECRET to be removed with its WorkloadIdentityOutput"
  }
  run has "$SA_CM" azure.workload.identity/client-id "$CLIENT"
  assert_success
  run annotation "$SA_HELD" azure.workload.identity/client-id
  assert_output kept
}
