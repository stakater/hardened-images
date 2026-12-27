#!/usr/bin/env bats
# Functional test for provider-aws-ec2 (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once scripts/xpkg-smoke.sh has
# Crossplane install the package and its dependency, our provider-family-aws
# (story X.2).
#
# Proves the provider does its job, which is to manage EC2 networking from
# Kubernetes resources, without AWS: Moto (MOTO_IMAGE in test-pins.env), an AWS
# API emulator, runs in this namespace with its IAM authentication on
# (moto.bash), and a ProviderConfig points the provider at it (endpoint.url
# for ec2 and sts, no STS call, no metadata or region check: the provider's
# own settings for another endpoint, as provider-aws-s3's test does for S3).
# Nothing in this test reaches the internet; the provider's pod has no route
# there.
#   - given a VPC, the provider creates it: Moto has a VPC of that CIDR and
#     Name tag, with the ID the VPC resource reports, and it is Synced and Ready;
#   - given a SecurityGroup that references the VPC by name, the provider
#     resolves the reference and creates the group in that VPC;
#   - when they are deleted, the provider deletes both in Moto.
# Controls: Moto has no VPC of the run's tags before the VPC exists; and a VPC
# under a ProviderConfig whose secret is wrong never becomes Ready, the
# provider says Moto refused it (AuthFailure), and no VPC appears. Moto's
# refusal is checked first (moto.bash): a Moto that accepted any secret
# fails the test, so the control cannot pass for the wrong reason.
#
# The ProviderConfig kinds come from the dependency, provider-family-aws: the
# test waits for its CRDs. The access key is one Moto makes in each run. Each
# run uses its own tags, so a second run on the same namespace passes.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  local run
  run="$(date +%s)-$RANDOM"
  export VPC_NAME="made-by-provider-$run"
  export REFUSED="wrong-credentials-$run"
  export CIDR=10.42.0.0/16
  export VPC=vpcs.ec2.aws.m.upbound.io/functional
  export SG=securitygroups.ec2.aws.m.upbound.io/functional
  export CONTROL=vpcs.ec2.aws.m.upbound.io/wrong-credentials

  kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-aws-ec2 -o name 2>/dev/null | grep -q . || {
    echo "no provider-aws-ec2 pod in namespace $NS" >&2
    return 1
  }
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # shellcheck source=images/provider-aws-ec2/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
  moto_start
}

teardown_file() {
  # The control's VPC made nothing, and its credentials cannot delete
  # anything: its management policies leave Delete out, so it goes without a
  # call to the endpoint.
  kubectl -n "$NS" delete "$CONTROL" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  # shellcheck source=images/provider-aws-ec2/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
  moto_stop
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # shellcheck source=images/provider-aws-ec2/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
}

# vpcs_named <Name tag>: "<VPC ID> <CIDR>" of each VPC Moto has with that Name
# tag, one per line, asked with the right credentials. Fails if Moto does not
# answer.
vpcs_named() {
  moto_aws ec2 describe-vpcs --filters "Name=tag:Name,Values=$1" \
    --query 'Vpcs[].[VpcId,CidrBlock]' --output text | tr '\t' ' '
}
# Moto answers, and has no VPC with that Name tag.
vpc_absent() {
  local v
  v=$(vpcs_named "$1") || return 1
  [ -z "$v" ]
}
# Moto answers, and has no security group with that ID.
group_absent() {
  local out
  out=$(moto_aws ec2 describe-security-groups --group-ids "$1" --output json 2>&1) && return 1
  grep -q 'InvalidGroup.NotFound' <<<"$out"
}
# condition <resource> <type>: "<status> <message>" of one condition.
condition() {
  kubectl -n "$NS" get "$1" -o json |
    jq -r --arg t "$2" '.status.conditions[]? | select(.type == $t) | "\(.status) \(.message // .reason // "")"'
}
# wait_ready <resource>: Synced, then Ready, or fail with what it says.
wait_ready() {
  local c
  for c in Synced Ready; do
    kubectl -n "$NS" wait "$1" --for="condition=$c" --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
      kubectl -n "$NS" get "$1" -o json | jq -r '.status.conditions[]? | "  \(.type)=\(.status): \(.message // .reason)"' >&2 || true
      kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-aws-ec2 --tail=15 >&2 || true
      fail "$1 did not become $c within $((TIMEOUT * 2))s"
    }
  done
}

@test "control: Moto answers, and has no VPC named made-by-provider-<run> yet" {
  run vpcs_named "$VPC_NAME"
  assert_success
  assert_output ""
}

@test "control: a VPC under a ProviderConfig with a wrong secret never becomes Ready; Moto refused it; no VPC appears" {
  # A provider with many resource kinds has its CRDs created a while after
  # Crossplane reports it healthy, and the ProviderConfig kinds come with its
  # dependency, provider-family-aws. Wait for the ones this test uses.
  deadline=$(($(date +%s) + TIMEOUT * 3))
  for crd in vpcs.ec2.aws.m.upbound.io securitygroups.ec2.aws.m.upbound.io providerconfigs.aws.m.upbound.io; do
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
        endpoint: { url: { type: "Static", static: $url }, services: [ "ec2", "sts" ], hostnameImmutable: true },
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
    { apiVersion: "ec2.aws.m.upbound.io/v1beta1", kind: "VPC",
      metadata: { name: "wrong-credentials", namespace: $ns },
      spec: {
        # No Delete: deleting it removes only the resource (crossplane-runtime
        # skips the external call), as its credentials could delete nothing.
        managementPolicies: [ "Observe", "Create", "Update", "LateInitialize" ],
        providerConfigRef: { name: "wrong-credentials", kind: "ProviderConfig" },
        forProvider: { region: "us-east-1", cidrBlock: "10.43.0.0/16", tags: { Name: $name } } } }' |
    kubectl apply -f - >/dev/null

  # The provider reports it: Synced False, with Moto's refusal. A stand-in
  # reports nothing.
  kubectl -n "$NS" wait "$CONTROL" --for=condition=Synced=false --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-aws-ec2 --tail=15 >&2 || true
    fail "the provider did not report the VPC under the wrong secret as failing within $((TIMEOUT * 2))s"
  }
  run condition "$CONTROL" Synced
  assert_output --regexp '^False .*(AuthFailure|401|validate the provided access credentials)'
  # And it stays so: never Ready while the provider keeps reconciling it.
  sleep 15
  run condition "$CONTROL" Ready
  refute_output --regexp '^True'
  run vpc_absent "$REFUSED"
  assert_success
}

@test "the provider created the VPC: Moto has it, with the CIDR and the ID the VPC reports; Synced and Ready" {
  jq -n --arg ns "$NS" --arg name "$VPC_NAME" --arg cidr "$CIDR" '
    { apiVersion: "ec2.aws.m.upbound.io/v1beta1", kind: "VPC",
      metadata: { name: "functional", namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: { region: "us-east-1", cidrBlock: $cidr, tags: { Name: $name } } } }' |
    kubectl apply -f - >/dev/null
  wait_ready "$VPC"

  id=$(kubectl -n "$NS" get "$VPC" -o jsonpath='{.status.atProvider.id}')
  [[ "$id" == vpc-* ]] || fail "the VPC reports no VPC ID (status.atProvider.id: '$id')"
  run vpcs_named "$VPC_NAME"
  assert_success
  assert_output "$id $CIDR"
}

@test "the provider created the SecurityGroup in that VPC, from a reference to the VPC by name" {
  jq -n --arg ns "$NS" --arg name "$VPC_NAME" '
    { apiVersion: "ec2.aws.m.upbound.io/v1beta1", kind: "SecurityGroup",
      metadata: { name: "functional", namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: { region: "us-east-1", name: $name, description: "made by the functional test",
                       vpcIdRef: { name: "functional" } } } }' |
    kubectl apply -f - >/dev/null
  wait_ready "$SG"

  vpc=$(kubectl -n "$NS" get "$VPC" -o jsonpath='{.status.atProvider.id}')
  sg=$(kubectl -n "$NS" get "$SG" -o jsonpath='{.status.atProvider.id}')
  [[ "$sg" == sg-* ]] || fail "the SecurityGroup reports no group ID (status.atProvider.id: '$sg')"
  run moto_aws ec2 describe-security-groups --group-ids "$sg" --query 'SecurityGroups[].[GroupName,VpcId]' --output text
  assert_success
  assert_output "$(printf '%s\t%s' "$VPC_NAME" "$vpc")"
}

@test "deleting the SecurityGroup and the VPC deleted both in Moto" {
  sg=$(kubectl -n "$NS" get "$SG" -o jsonpath='{.status.atProvider.id}')
  [ -n "$sg" ] || fail "the SecurityGroup reports no group ID to check its deletion by"
  kubectl -n "$NS" delete "$SG" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" group_absent "$sg" ||
    fail "Moto still has the security group $sg (or does not answer) ${TIMEOUT}s after its SecurityGroup was deleted"
  kubectl -n "$NS" delete "$VPC" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" vpc_absent "$VPC_NAME" ||
    fail "Moto still has the VPC $VPC_NAME (or does not answer) ${TIMEOUT}s after its VPC was deleted"
}
