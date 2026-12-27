#!/usr/bin/env bats
# Functional test for provider-aws-iam (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once scripts/xpkg-smoke.sh has
# Crossplane install the package and its dependency, our provider-family-aws
# (story X.2).
#
# Proves the provider does its job, which is to manage AWS IAM from
# Kubernetes resources, without AWS: Moto (MOTO_IMAGE in test-pins.env), an AWS
# API emulator, runs in this namespace with its IAM authentication on
# (moto.bash, the same file as provider-aws-ec2's), and a ProviderConfig
# points the provider at it (endpoint.url for iam and sts, no STS call, no
# metadata or region check: the provider's own settings for another endpoint,
# as provider-aws-ec2's test does for EC2). Nothing in this test reaches the
# internet; the provider's pod has no route there.
#   - given a Role, the provider creates it: Moto has a role of that name,
#     with the ARN the Role reports and the trust policy it was given, and it
#     is Synced and Ready;
#   - given a RolePolicy that references the Role by name, the provider
#     resolves the reference and puts that inline policy on the role;
#   - when they are deleted, the provider deletes both in Moto.
# Controls: Moto has no role of the run's name before the Role exists; and a
# Role under a ProviderConfig whose secret is wrong never becomes Ready, the
# provider says Moto refused it (403: SignatureDoesNotMatch or
# InvalidClientTokenId), and no role appears. Moto's refusal is checked first
# (moto.bash): a Moto that accepted any secret fails the test, so the control
# cannot pass for the wrong reason.
#
# A Role and a RolePolicy, not a Policy: a Policy's external name is its ARN,
# which the provider builds from the account ID, and this ProviderConfig skips
# asking for one (config/externalname.go, iamPolicy, at v2.10.0). A Role's
# external name is its name, and a RolePolicy's is "<role>:<name>".
#
# The ProviderConfig kinds come from the dependency, provider-family-aws: the
# test waits for its CRDs. The access key is one Moto makes in each run. Each
# run uses its own names, so a second run on the same namespace passes.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  local run
  run="$(date +%s)-$RANDOM"
  # Each is both the resource's name and, as its external name, the name in IAM.
  export ROLE_NAME="made-by-provider-$run"
  export POLICY_NAME="list-buckets-$run"
  export REFUSED="wrong-credentials-$run"
  export ROLE="roles.iam.aws.m.upbound.io/$ROLE_NAME"
  export RP="rolepolicies.iam.aws.m.upbound.io/$POLICY_NAME"
  export CONTROL="roles.iam.aws.m.upbound.io/$REFUSED"
  export TRUSTED=ec2.amazonaws.com
  export ACTION=s3:ListAllMyBuckets

  kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-aws-iam -o name 2>/dev/null | grep -q . || {
    echo "no provider-aws-iam pod in namespace $NS" >&2
    return 1
  }
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # shellcheck source=images/provider-aws-iam/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
  moto_start
}

teardown_file() {
  # The control's Role made nothing, and its credentials cannot delete
  # anything: its management policies leave Delete out, so it goes without a
  # call to the endpoint. The others are gone already when the cases passed;
  # after a failure, the provider deletes what they made, against this run's
  # Moto.
  kubectl -n "$NS" delete "$CONTROL" "$RP" "$ROLE" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  # shellcheck source=images/provider-aws-iam/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
  moto_stop
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # shellcheck source=images/provider-aws-iam/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
}

# role_absent <name>: Moto answers, and has no role of that name.
role_absent() {
  local out
  out=$(moto_aws iam get-role --role-name "$1" --output json 2>&1) && return 1
  grep -q 'NoSuchEntity' <<<"$out"
}
# role_policy_absent <role> <policy>: Moto answers, and the role has no inline
# policy of that name (or the role itself is gone).
role_policy_absent() {
  local out
  out=$(moto_aws iam get-role-policy --role-name "$1" --policy-name "$2" --output json 2>&1) && return 1
  grep -q 'NoSuchEntity' <<<"$out"
}
# condition <resource> <type>: "<status> <message>" of one condition.
condition() {
  kubectl -n "$NS" get "$1" -o json |
    jq -r --arg t "$2" '.status.conditions[]? | select(.type == $t) | "\(.status) \(.message // .reason // "")"'
}
# diagnose <resource>: what the provider did with it, for a failure message:
# its conditions and events, the provider's log, and the provider's own
# metrics (reconciles and workers per controller, AWS API calls per service),
# read from the client pod. These tell a controller that never ran from a
# reconcile stuck in a call, and a call to Moto from one to somewhere else.
diagnose() {
  local name=${1#*/} ip
  echo "--- $1: conditions" >&2
  kubectl -n "$NS" get "$1" -o json --request-timeout=20s |
    jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
  echo "--- $1: events" >&2
  kubectl -n "$NS" get events --request-timeout=20s --field-selector "involvedObject.name=$name" >&2 || true
  echo "--- the provider's log" >&2
  kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-aws-iam --tail=60 --request-timeout=20s >&2 || true
  ip=$(kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-aws-iam -o jsonpath='{.items[0].status.podIP}' --request-timeout=20s 2>/dev/null) || ip=
  if [ -n "$ip" ]; then
    echo "--- the provider's metrics (http://$ip:8080/metrics): reconciles, workers, API calls" >&2
    kubectl -n "$NS" exec moto-client --request-timeout=40s -- timeout 20 curl -s --max-time 15 "http://$ip:8080/metrics" </dev/null 2>&1 |
      grep -E '^(controller_runtime_(reconcile_total|active_workers|reconcile_errors_total)\{[^}]*(role|rolepolic)|upjet_resource_external_api_calls_total|upjet_resource_(ttr|cli_ops)|crossplane_managed_resource_(exists|ready|synced))' >&2 || true
  fi
}
# wait_ready <resource>: Synced, then Ready, or fail with what it says.
wait_ready() {
  local c
  for c in Synced Ready; do
    kubectl -n "$NS" wait "$1" --for="condition=$c" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
      diagnose "$1"
      fail "$1 did not become $c within $((TIMEOUT * 2))s"
    }
  done
}

@test "control: Moto answers, and has no role named made-by-provider-<run> yet" {
  run role_absent "$ROLE_NAME"
  assert_success
}

@test "control: a Role under a ProviderConfig with a wrong secret never becomes Ready; Moto refused it; no role appears" {
  # A provider with many resource kinds has its CRDs created a while after
  # Crossplane reports it healthy, and the ProviderConfig kinds come with its
  # dependency, provider-family-aws. Wait for the ones this test uses.
  deadline=$(($(date +%s) + TIMEOUT * 3))
  for crd in roles.iam.aws.m.upbound.io rolepolicies.iam.aws.m.upbound.io providerconfigs.aws.m.upbound.io; do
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
        endpoint: { url: { type: "Static", static: $url }, services: [ "iam", "sts" ], hostnameImmutable: true },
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

  jq -n --arg ns "$NS" --arg name "$REFUSED" --arg trusted "$TRUSTED" '
    { apiVersion: "iam.aws.m.upbound.io/v1beta1", kind: "Role",
      metadata: { name: $name, namespace: $ns },
      spec: {
        # No Delete: deleting it removes only the resource (crossplane-runtime
        # skips the external call), as its credentials could delete nothing.
        managementPolicies: [ "Observe", "Create", "Update", "LateInitialize" ],
        providerConfigRef: { name: "wrong-credentials", kind: "ProviderConfig" },
        forProvider: { assumeRolePolicy: ({ Version: "2012-10-17", Statement: [ { Effect: "Allow",
          Principal: { Service: $trusted }, Action: "sts:AssumeRole" } ] } | tojson) } } }' |
    kubectl apply -f - >/dev/null

  # The provider reports it: Synced False, with Moto's refusal. A stand-in
  # reports nothing.
  kubectl -n "$NS" wait "$CONTROL" --for=condition=Synced=false --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    diagnose "$CONTROL"
    fail "the provider did not report the Role under the wrong secret as failing within $((TIMEOUT * 2))s"
  }
  run condition "$CONTROL" Synced
  assert_output --regexp '^False .*(SignatureDoesNotMatch|InvalidClientTokenId|403)'
  # And it stays so: never Ready while the provider keeps reconciling it.
  sleep 15
  run condition "$CONTROL" Ready
  refute_output --regexp '^True'
  run role_absent "$REFUSED"
  assert_success
}

@test "the provider created the Role: Moto has it, with the ARN the Role reports and its trust policy; Synced and Ready" {
  jq -n --arg ns "$NS" --arg name "$ROLE_NAME" --arg trusted "$TRUSTED" '
    { apiVersion: "iam.aws.m.upbound.io/v1beta1", kind: "Role",
      metadata: { name: $name, namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: {
          description: "made by the functional test",
          assumeRolePolicy: ({ Version: "2012-10-17", Statement: [ { Effect: "Allow",
            Principal: { Service: $trusted }, Action: "sts:AssumeRole" } ] } | tojson) } } }' |
    kubectl apply -f - >/dev/null
  wait_ready "$ROLE"

  arn=$(kubectl -n "$NS" get "$ROLE" -o jsonpath='{.status.atProvider.arn}')
  [[ "$arn" == arn:aws:iam::*:role/"$ROLE_NAME" ]] || fail "the Role reports no role ARN (status.atProvider.arn: '$arn')"
  # The AWS CLI decodes the policy document IAM returns; a string is parsed.
  run moto_aws iam get-role --role-name "$ROLE_NAME" --output json
  assert_success
  run jq -r '.Role | [.Arn, (.AssumeRolePolicyDocument | if type == "string" then fromjson else . end | .Statement[0].Principal.Service)] | join(" ")' <<<"$output"
  assert_output "$arn $TRUSTED"
}

@test "the provider put the RolePolicy on that role, from a reference to the Role by name" {
  jq -n --arg ns "$NS" --arg name "$POLICY_NAME" --arg role "$ROLE_NAME" --arg action "$ACTION" '
    { apiVersion: "iam.aws.m.upbound.io/v1beta1", kind: "RolePolicy",
      metadata: { name: $name, namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: {
          roleRef: { name: $role },
          policy: ({ Version: "2012-10-17", Statement: [ { Effect: "Allow", Action: $action, Resource: "*" } ] } | tojson) } } }' |
    kubectl apply -f - >/dev/null
  wait_ready "$RP"

  run moto_aws iam get-role-policy --role-name "$ROLE_NAME" --policy-name "$POLICY_NAME" --output json
  assert_success
  run jq -r '[.RoleName, .PolicyName, (.PolicyDocument | if type == "string" then fromjson else . end | .Statement[0].Action)] | join(" ")' <<<"$output"
  assert_output "$ROLE_NAME $POLICY_NAME $ACTION"
}

@test "deleting the RolePolicy and the Role deleted both in Moto" {
  kubectl -n "$NS" delete "$RP" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" role_policy_absent "$ROLE_NAME" "$POLICY_NAME" ||
    fail "Moto still has the inline policy $POLICY_NAME on $ROLE_NAME (or does not answer) ${TIMEOUT}s after its RolePolicy was deleted"
  kubectl -n "$NS" delete "$ROLE" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" role_absent "$ROLE_NAME" ||
    fail "Moto still has the role $ROLE_NAME (or does not answer) ${TIMEOUT}s after its Role was deleted"
}
