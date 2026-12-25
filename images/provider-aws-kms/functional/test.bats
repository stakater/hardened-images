#!/usr/bin/env bats
# Functional test for provider-aws-kms (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once scripts/xpkg-smoke.sh has
# Crossplane install the package and its dependency, our provider-family-aws
# (story X.2).
#
# Proves the provider does its job, which is to manage AWS KMS keys from
# Kubernetes resources, without AWS: Moto (MOTO_IMAGE in test-pins.env), an AWS
# API emulator, runs in this namespace with its IAM authentication on
# (moto.bash, a copy of provider-aws-ec2's), and a ProviderConfig points the
# provider at it (endpoint.url for kms and sts, no STS call, no metadata or
# region check: the provider's own settings for another endpoint, as
# provider-aws-ec2's test does for EC2). Nothing in this test reaches the
# internet; the provider's pod has no route there.
#   - given a Key, the provider creates it: Moto has a key with the ID the Key
#     reports and the run's description, Enabled, and it is Synced and Ready;
#   - given an Alias that references the Key by name, the provider resolves
#     the reference and makes alias/<the run's name> point at that key;
#   - when they are deleted, the provider deletes the alias, and schedules the
#     key's deletion: KMS never deletes a key at once, so Moto has it with
#     KeyState PendingDeletion.
# Controls: Moto starts empty each run (moto.bash), and has no key before the
# Key exists; and a Key under a ProviderConfig whose secret is wrong never
# becomes Ready, the provider says Moto refused it, and no key appears. Moto's
# refusal is checked first (moto.bash): a Moto that accepted any secret fails
# the test, so the control cannot pass for the wrong reason.
#
# The ProviderConfig kinds come from the dependency, provider-family-aws: the
# test waits for its CRDs. The access key is one Moto makes in each run. Each
# run uses its own names, and Moto is replaced each run, so a second run on
# the same namespace passes. bats runs the cases in this order; each starts
# from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  local run
  run="$(date +%s)-$RANDOM"
  export KEY_DESCRIPTION="made-by-provider-$run"
  export ALIAS_NAME="made-by-provider-$run"
  export REFUSED="wrong-credentials-$run"
  export KEY=keys.kms.aws.m.upbound.io/functional
  export ALIAS=aliases.kms.aws.m.upbound.io/functional
  export CONTROL=keys.kms.aws.m.upbound.io/wrong-credentials

  kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-aws-kms -o name 2>/dev/null | grep -q . || {
    echo "no provider-aws-kms pod in namespace $NS" >&2
    return 1
  }
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # shellcheck source=images/provider-aws-kms/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
  moto_start
}

teardown_file() {
  # The control's Key made nothing, and its credentials cannot delete
  # anything: its management policies leave Delete out, so it goes without a
  # call to the endpoint.
  kubectl -n "$NS" delete "$CONTROL" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  # shellcheck source=images/provider-aws-kms/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
  moto_stop
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # shellcheck source=images/provider-aws-kms/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
}

# key_ids: the ID of every key Moto has, one per line, asked with the right
# credentials. Fails if Moto does not answer.
key_ids() {
  moto_aws kms list-keys --query 'Keys[].KeyId' --output text | tr '\t' '\n' | sed '/^$/d'
}
# Moto answers, and has no key at all.
no_keys() {
  local k
  k=$(key_ids) || return 1
  [ -z "$k" ]
}
# key_state <key ID>: "<KeyState> <Description>" of that key in Moto.
key_state() {
  moto_aws kms describe-key --key-id "$1" --query 'KeyMetadata.[KeyState,Description]' --output text | tr '\t' ' '
}
# Moto has that key, pending deletion.
key_pending_deletion() {
  local s
  s=$(moto_aws kms describe-key --key-id "$1" --query 'KeyMetadata.KeyState' --output text) || return 1
  [ "$s" = PendingDeletion ]
}
# alias_target <alias name>: the key ID alias/<name> points at, or nothing.
alias_target() {
  moto_aws kms list-aliases --query "Aliases[?AliasName=='alias/$1'].TargetKeyId" --output text
}
# Moto answers, and has no alias of that name.
alias_absent() {
  local t
  t=$(alias_target "$1") || return 1
  [ -z "$t" ] || [ "$t" = None ]
}
# condition <resource> <type>: "<status> <message>" of one condition.
condition() {
  kubectl -n "$NS" get "$1" -o json |
    jq -r --arg t "$2" '.status.conditions[]? | select(.type == $t) | "\(.status) \(.message // .reason // "")"'
}
# show_resource <resource> <name>: what a resource that did not get where it
# should says, for the log: its conditions (or that it has none), its
# annotations, its events, and the provider's log. Each with a deadline.
show_resource() {
  echo "--- $1: status" >&2
  kubectl -n "$NS" get "$1" -o json --request-timeout=20s |
    jq -r '(.status.conditions // [] | if length == 0 then "  no conditions: the provider has not reconciled it" else .[] | "  \(.type)=\(.status) \(.reason // ""): \(.message // "")" end),
           (.metadata.annotations // {} | to_entries[] | "  annotation \(.key)=\(.value)")' >&2 || true
  echo "--- $1: events" >&2
  kubectl -n "$NS" get events --request-timeout=20s --field-selector "involvedObject.name=$2" -o json |
    jq -r '.items[] | "  \(.type) \(.reason): \(.message)"' >&2 || true
  echo "--- the provider's log" >&2
  kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-aws-kms --tail=60 --request-timeout=20s >&2 || true
}
# wait_ready <resource> <name>: Synced, then Ready, or fail with what it says.
wait_ready() {
  local c
  for c in Synced Ready; do
    kubectl -n "$NS" wait "$1" --for="condition=$c" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
      show_resource "$1" "$2"
      fail "$1 did not become $c within $((TIMEOUT * 2))s"
    }
  done
}

@test "control: Moto answers, and has no key yet" {
  run key_ids
  assert_success
  assert_output ""
}

@test "control: a Key under a ProviderConfig with a wrong secret never becomes Ready; Moto refused it; no key appears" {
  # A provider with many resource kinds has its CRDs created a while after
  # Crossplane reports it healthy, and the ProviderConfig kinds come with its
  # dependency, provider-family-aws. Wait for the ones this test uses.
  deadline=$(($(date +%s) + TIMEOUT * 3))
  for crd in keys.kms.aws.m.upbound.io aliases.kms.aws.m.upbound.io providerconfigs.aws.m.upbound.io; do
    until kubectl wait "crd/$crd" --for=condition=Established --timeout=10s >/dev/null 2>&1; do
      [ "$(date +%s)" -lt "$deadline" ] ||
        fail "the kind $crd was not available within $((TIMEOUT * 3))s (providerconfigs.aws.m.upbound.io comes with the dependency provider-family-aws)"
      sleep 3
    done
  done

  # Two ProviderConfigs for the same endpoint, the same settings and the same
  # access key; only the secret differs.
  jq -n --arg ns "$NS" --arg url "$MOTO_URL" --arg good "$(moto_credentials "$MOTO_SECRET")" \
    --arg bad "$(moto_credentials not-the-secret)" '
    def pc($name): { apiVersion: "aws.m.upbound.io/v1beta1", kind: "ProviderConfig",
      metadata: { name: $name, namespace: $ns },
      spec: {
        credentials: { source: "Secret", secretRef: { name: ("functional-" + $name), namespace: $ns, key: "credentials" } },
        endpoint: { url: { type: "Static", static: $url }, services: [ "kms", "sts" ], hostnameImmutable: true },
        skip_credentials_validation: true,
        skip_requesting_account_id: true,
        skip_metadata_api_check: true,
        skip_region_validation: true } };
    { apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "Secret", metadata: { name: "functional-functional", namespace: $ns },
        stringData: { credentials: $good } },
      { apiVersion: "v1", kind: "Secret", metadata: { name: "functional-wrong-credentials", namespace: $ns },
        stringData: { credentials: $bad } },
      pc("functional"), pc("wrong-credentials")
    ] }' | kubectl apply -f - >/dev/null

  jq -n --arg ns "$NS" --arg name "$REFUSED" '
    { apiVersion: "kms.aws.m.upbound.io/v1beta1", kind: "Key",
      metadata: { name: "wrong-credentials", namespace: $ns },
      spec: {
        # No Delete: deleting it removes only the resource (crossplane-runtime
        # skips the external call), as its credentials could delete nothing.
        managementPolicies: [ "Observe", "Create", "Update", "LateInitialize" ],
        providerConfigRef: { name: "wrong-credentials", kind: "ProviderConfig" },
        forProvider: { region: "us-east-1", description: $name, deletionWindowInDays: 7 } } }' |
    kubectl apply -f - >/dev/null

  # The provider reports it: Synced False, with Moto's refusal. A stand-in
  # reports nothing.
  kubectl -n "$NS" wait "$CONTROL" --for=condition=Synced=false --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    show_resource "$CONTROL" wrong-credentials
    fail "the provider did not report the Key under the wrong secret as failing within $((TIMEOUT * 2))s"
  }
  # Moto's refusal of a signature made with a wrong secret: ⚠️ the exact code
  # KMS gets from Moto is not seen yet (EC2's was AuthFailure); these are the
  # ones Moto's IAM access control raises.
  run condition "$CONTROL" Synced
  assert_output --regexp '^False .*(SignatureDoesNotMatch|InvalidClientTokenId|UnrecognizedClient|AccessDenied|403|signature)'
  # And it stays so: never Ready while the provider keeps reconciling it.
  sleep 15
  run condition "$CONTROL" Ready
  refute_output --regexp '^True'
  run no_keys
  assert_success
}

@test "the provider created the Key: Moto has it, Enabled, with the ID the Key reports and the run's description; Synced and Ready" {
  jq -n --arg ns "$NS" --arg d "$KEY_DESCRIPTION" '
    { apiVersion: "kms.aws.m.upbound.io/v1beta1", kind: "Key",
      metadata: { name: "functional", namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: { region: "us-east-1", description: $d, deletionWindowInDays: 7 } } }' |
    kubectl apply -f - >/dev/null
  wait_ready "$KEY" functional

  id=$(kubectl -n "$NS" get "$KEY" -o jsonpath='{.status.atProvider.keyId}')
  [ -n "$id" ] || fail "the Key reports no key ID (status.atProvider.keyId is empty)"
  run key_ids
  assert_success
  assert_output "$id"
  run key_state "$id"
  assert_success
  assert_output "Enabled $KEY_DESCRIPTION"
}

@test "the provider created the Alias to that Key, from a reference to the Key by name" {
  # The alias's name is its external name: alias/<external name>.
  jq -n --arg ns "$NS" --arg name "$ALIAS_NAME" '
    { apiVersion: "kms.aws.m.upbound.io/v1beta1", kind: "Alias",
      metadata: { name: "functional", namespace: $ns,
                  annotations: { "crossplane.io/external-name": $name } },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: { region: "us-east-1", targetKeyIdRef: { name: "functional" } } } }' |
    kubectl apply -f - >/dev/null
  wait_ready "$ALIAS" functional

  id=$(kubectl -n "$NS" get "$KEY" -o jsonpath='{.status.atProvider.keyId}')
  run alias_target "$ALIAS_NAME"
  assert_success
  assert_output "$id"
}

@test "deleting the Alias and the Key deleted the alias in Moto and scheduled the key's deletion (PendingDeletion)" {
  id=$(kubectl -n "$NS" get "$KEY" -o jsonpath='{.status.atProvider.keyId}')
  [ -n "$id" ] || fail "the Key reports no key ID to check its deletion by"
  kubectl -n "$NS" delete "$ALIAS" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" alias_absent "$ALIAS_NAME" ||
    fail "Moto still has alias/$ALIAS_NAME (or does not answer) ${TIMEOUT}s after its Alias was deleted"
  run key_state "$id"
  assert_output "Enabled $KEY_DESCRIPTION"

  kubectl -n "$NS" delete "$KEY" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" key_pending_deletion "$id" ||
    fail "Moto's key $id is not PendingDeletion (or Moto does not answer) ${TIMEOUT}s after its Key was deleted"
}
