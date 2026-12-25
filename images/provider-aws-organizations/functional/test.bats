#!/usr/bin/env bats
# Functional test for provider-aws-organizations (ADR-010,
# docs/planning/t1-proven-images.md), in bats (story T.2, SA-9844). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# scripts/xpkg-smoke.sh has Crossplane install the package and its
# dependency, our provider-family-aws (story X.2).
#
# Proves the provider does its job, which is to manage AWS Organizations from
# Kubernetes resources, without AWS: Moto (MOTO_IMAGE in test-pins.env), an AWS
# API emulator, runs in this namespace with its IAM authentication on
# (moto.bash, a copy of provider-aws-ec2's), and a ProviderConfig points the
# provider at it (endpoint.url for organizations and sts, no STS call, no
# metadata or region check: the provider's own settings for another
# endpoint, as provider-aws-ec2's test does for EC2). Nothing in this test
# reaches the internet; the provider's pod has no route there.
#   - given an Organization, the provider creates it: Moto has an organization
#     with the ID and root the Organization reports, feature set ALL, and it
#     is Synced and Ready;
#   - given an OrganizationalUnit under that root, the provider creates it:
#     Moto has a unit of the run's name, with the ID it reports, under the
#     root; renaming the resource renames the unit;
#   - when they are deleted, the provider deletes the unit, then the
#     organization: Moto has neither.
# Every Organizations call these make is one Moto 5.2.7 serves (its
# moto/organizations/responses.py, and the Terraform resources at the commit
# the provider's go.mod pins, read 2026-12-24): CreateOrganization,
# DescribeOrganization, ListAccounts, ListRoots,
# ListAWSServiceAccessForOrganization, DeleteOrganization,
# CreateOrganizationalUnit, DescribeOrganizationalUnit, ListParents,
# ListAccountsForParent, ListTagsForResource, TagResource,
# UpdateOrganizationalUnit, DeleteOrganizationalUnit.
# Controls: Moto starts empty each run (moto.bash), and has no organization
# before the Organization exists; and an OrganizationalUnit under a
# ProviderConfig whose secret is wrong never becomes Ready, the provider says
# Moto refused it, and no unit appears under the root. Moto's refusal is
# checked first (moto.bash): a Moto that accepted any secret fails the test,
# so the control cannot pass for the wrong reason.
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
  export OU_NAME="made-by-provider-$run"
  export OU_RENAMED="renamed-by-provider-$run"
  export REFUSED="wrong-credentials-$run"
  export ORG=organizations.organizations.aws.m.upbound.io/functional
  export OU=organizationalunits.organizations.aws.m.upbound.io/functional
  export CONTROL=organizationalunits.organizations.aws.m.upbound.io/wrong-credentials

  kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-aws-organizations -o name --request-timeout=30s 2>/dev/null | grep -q . || {
    echo "no provider-aws-organizations pod in namespace $NS" >&2
    return 1
  }
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # shellcheck source=images/provider-aws-organizations/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
  moto_start
}

teardown_file() {
  # The control's unit made nothing, and its credentials cannot delete
  # anything: its management policies leave Delete out, so it goes without a
  # call to the endpoint.
  kubectl -n "$NS" delete "$CONTROL" --ignore-not-found --wait=false --request-timeout=30s >/dev/null 2>&1 || true
  # shellcheck source=images/provider-aws-organizations/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
  moto_stop
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # shellcheck source=images/provider-aws-organizations/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
}

# organization: "<Id> <FeatureSet> <MasterAccountId>" of Moto's organization,
# asked with the right credentials. Fails if there is none, or Moto does not
# answer.
organization() {
  moto_aws organizations describe-organization \
    --query 'Organization.[Id,FeatureSet,MasterAccountId]' --output text | tr '\t' ' '
}
# Moto answers, and has no organization: AWSOrganizationsNotInUseException,
# and nothing else.
no_organization() {
  local out
  if out=$(moto_aws organizations describe-organization 2>&1); then
    return 1
  fi
  grep -q AWSOrganizationsNotInUseException <<<"$out"
}
# root_id: the ID of the organization's root in Moto.
root_id() {
  moto_aws organizations list-roots --query 'Roots[0].Id' --output text
}
# units <parent ID>: "<Id> <Name>" of each unit under that parent in Moto, one
# per line. Fails if Moto does not answer.
units() {
  moto_aws organizations list-organizational-units-for-parent --parent-id "$1" \
    --query 'OrganizationalUnits[].[Id,Name]' --output text | tr '\t' ' ' | sed '/^$/d'
}
# Moto answers, and has no unit under that parent.
no_units() {
  local u
  u=$(units "$1") || return 1
  [ -z "$u" ]
}
# unit_named <parent ID> <ID> <name>: Moto has that unit under that parent,
# with that name.
unit_named() {
  local u
  u=$(units "$1") || return 1
  [ "$u" = "$2 $3" ]
}
# condition <resource> <type>: "<status> <message>" of one condition.
condition() {
  kubectl -n "$NS" get "$1" -o json --request-timeout=30s |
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
  kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-aws-organizations --tail=60 --request-timeout=20s >&2 || true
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

@test "control: Moto answers, and has no organization yet" {
  run no_organization
  assert_success
}

@test "the provider created the Organization: Moto has it, feature set ALL, with the ID and root it reports; Synced and Ready" {
  # A provider with many resource kinds has its CRDs created a while after
  # Crossplane reports it healthy, and the ProviderConfig kinds come with its
  # dependency, provider-family-aws. Wait for the ones this test uses.
  deadline=$(($(date +%s) + TIMEOUT * 3))
  for crd in organizations.organizations.aws.m.upbound.io organizationalunits.organizations.aws.m.upbound.io providerconfigs.aws.m.upbound.io; do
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
        endpoint: { url: { type: "Static", static: $url }, services: [ "organizations", "sts" ], hostnameImmutable: true },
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
    ] }' | kubectl apply --request-timeout=60s -f - >/dev/null

  jq -n --arg ns "$NS" '
    { apiVersion: "organizations.aws.m.upbound.io/v1beta1", kind: "Organization",
      metadata: { name: "functional", namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: { featureSet: "ALL" } } }' |
    kubectl apply --request-timeout=60s -f - >/dev/null
  wait_ready "$ORG" functional

  id=$(kubectl -n "$NS" get "$ORG" -o jsonpath='{.status.atProvider.id}' --request-timeout=30s)
  root=$(kubectl -n "$NS" get "$ORG" -o jsonpath='{.status.atProvider.roots[0].id}' --request-timeout=30s)
  master=$(kubectl -n "$NS" get "$ORG" -o jsonpath='{.status.atProvider.masterAccountId}' --request-timeout=30s)
  [ -n "$id" ] || fail "the Organization reports no ID (status.atProvider.id is empty)"
  [ -n "$root" ] || fail "the Organization reports no root (status.atProvider.roots is empty)"
  [ -n "$master" ] || fail "the Organization reports no management account (status.atProvider.masterAccountId is empty)"
  run organization
  assert_success
  assert_output "$id ALL $master"
  run root_id
  assert_success
  assert_output "$root"
}

@test "control: an OrganizationalUnit under a ProviderConfig with a wrong secret never becomes Ready; Moto refused it; no unit appears" {
  root=$(kubectl -n "$NS" get "$ORG" -o jsonpath='{.status.atProvider.roots[0].id}' --request-timeout=30s)
  [ -n "$root" ] || fail "the Organization reports no root to put the unit under"
  jq -n --arg ns "$NS" --arg name "$REFUSED" --arg root "$root" '
    { apiVersion: "organizations.aws.m.upbound.io/v1beta1", kind: "OrganizationalUnit",
      metadata: { name: "wrong-credentials", namespace: $ns },
      spec: {
        # No Delete: deleting it removes only the resource (crossplane-runtime
        # skips the external call), as its credentials could delete nothing.
        managementPolicies: [ "Observe", "Create", "Update", "LateInitialize" ],
        providerConfigRef: { name: "wrong-credentials", kind: "ProviderConfig" },
        forProvider: { name: $name, parentId: $root } } }' |
    kubectl apply --request-timeout=60s -f - >/dev/null

  # The provider reports it: Synced False, with Moto's refusal. A stand-in
  # reports nothing.
  kubectl -n "$NS" wait "$CONTROL" --for=condition=Synced=false --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    show_resource "$CONTROL" wrong-credentials
    fail "the provider did not report the OrganizationalUnit under the wrong secret as failing within $((TIMEOUT * 2))s"
  }
  # Moto's refusal of a signature made with a wrong secret: ⚠️ the exact code
  # Organizations gets from Moto is not seen yet (EC2's was AuthFailure);
  # these are the ones Moto's IAM access control raises.
  run condition "$CONTROL" Synced
  assert_output --regexp '^False .*(SignatureDoesNotMatch|InvalidClientTokenId|UnrecognizedClient|AccessDenied|403|signature)'
  # And it stays so: never Ready while the provider keeps reconciling it.
  sleep 15
  run condition "$CONTROL" Ready
  refute_output --regexp '^True'
  run no_units "$root"
  assert_success
}

@test "the provider created the OrganizationalUnit under the root: Moto has it, with the ID it reports and the run's name; Synced and Ready" {
  root=$(kubectl -n "$NS" get "$ORG" -o jsonpath='{.status.atProvider.roots[0].id}' --request-timeout=30s)
  [ -n "$root" ] || fail "the Organization reports no root to put the unit under"
  jq -n --arg ns "$NS" --arg name "$OU_NAME" --arg root "$root" '
    { apiVersion: "organizations.aws.m.upbound.io/v1beta1", kind: "OrganizationalUnit",
      metadata: { name: "functional", namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: { name: $name, parentId: $root } } }' |
    kubectl apply --request-timeout=60s -f - >/dev/null
  wait_ready "$OU" functional

  id=$(kubectl -n "$NS" get "$OU" -o jsonpath='{.status.atProvider.id}' --request-timeout=30s)
  [ -n "$id" ] || fail "the OrganizationalUnit reports no ID (status.atProvider.id is empty)"
  run units "$root"
  assert_success
  assert_output "$id $OU_NAME"
  run kubectl -n "$NS" get "$OU" -o jsonpath='{.status.atProvider.parentId}' --request-timeout=30s
  assert_output "$root"
}

@test "renaming the OrganizationalUnit renamed the unit in Moto" {
  root=$(kubectl -n "$NS" get "$ORG" -o jsonpath='{.status.atProvider.roots[0].id}' --request-timeout=30s)
  id=$(kubectl -n "$NS" get "$OU" -o jsonpath='{.status.atProvider.id}' --request-timeout=30s)
  [ -n "$id" ] || fail "the OrganizationalUnit reports no ID to check its name by"
  kubectl -n "$NS" patch "$OU" --type=merge --request-timeout=60s \
    -p "$(jq -n --arg n "$OU_RENAMED" '{ spec: { forProvider: { name: $n } } }')" >/dev/null
  eventually "$((TIMEOUT * 2))" unit_named "$root" "$id" "$OU_RENAMED" || {
    show_resource "$OU" functional
    fail "Moto's unit $id is not named $OU_RENAMED (or Moto does not answer) $((TIMEOUT * 2))s after its OrganizationalUnit was renamed"
  }
}

@test "deleting the OrganizationalUnit and the Organization deleted both in Moto" {
  root=$(kubectl -n "$NS" get "$ORG" -o jsonpath='{.status.atProvider.roots[0].id}' --request-timeout=30s)
  [ -n "$root" ] || fail "the Organization reports no root to check the unit's deletion under"
  kubectl -n "$NS" delete "$OU" --timeout="$((TIMEOUT * 2))s" --request-timeout="$((TIMEOUT * 2 + 10))s" >/dev/null
  eventually "$TIMEOUT" no_units "$root" ||
    fail "Moto still has a unit under $root (or does not answer) ${TIMEOUT}s after its OrganizationalUnit was deleted"
  run organization
  assert_success

  kubectl -n "$NS" delete "$ORG" --timeout="$((TIMEOUT * 2))s" --request-timeout="$((TIMEOUT * 2 + 10))s" >/dev/null
  eventually "$TIMEOUT" no_organization ||
    fail "Moto still has an organization (or does not answer) ${TIMEOUT}s after the Organization was deleted"
}
