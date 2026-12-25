#!/usr/bin/env bats
# Functional test for provider-aws-route53 (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once scripts/xpkg-smoke.sh has
# Crossplane install the package and its dependency, our provider-family-aws
# (story X.2).
#
# Proves the provider does its job, which is to manage Amazon Route 53 DNS
# from Kubernetes resources, without AWS: Moto (MOTO_IMAGE in test-pins.env),
# an AWS API emulator, runs in this namespace with its IAM authentication on
# (moto.bash, the same file as provider-aws-ec2's), and a ProviderConfig
# points the provider at it (endpoint.url for route53 and sts, no STS call, no
# metadata or region check: the provider's own settings for another endpoint,
# as provider-aws-ec2's test does for EC2). Nothing in this test reaches the
# internet; the provider's pod has no route there.
#   - given a Zone, the provider creates the public hosted zone: Moto has a
#     zone of the run's domain, with the ID the Zone reports and the comment
#     it was given, and it is Synced and Ready;
#   - given a Record of type A that references the Zone by name, the provider
#     resolves the reference and puts www.<the run's domain> in that zone,
#     with the TTL and the address it was given;
#   - when they are deleted, the provider deletes the record, then the zone,
#     in Moto.
# Controls: Moto starts empty each run (moto.bash), and has no hosted zone
# before the Zone exists; and a Zone under a ProviderConfig whose secret is
# wrong never becomes Ready, the provider says Moto refused it (403:
# SignatureDoesNotMatch or InvalidClientTokenId), and no zone appears. Moto's
# refusal is checked first (moto.bash): a Moto that accepted any secret fails
# the test, so the control cannot pass for the wrong reason.
#
# Moto 5.2.7 serves every Route 53 call these two kinds make (read in Moto's
# moto/route53/responses.py at 5.2.7 and the Terraform resource the provider
# compiles in, internal/service/route53/zone.go at the fork commit go.mod
# pins, e5323c8b4a6e, 2026-12-25): CreateHostedZone, GetChange (Moto answers
# INSYNC at once), ChangeTagsForResource, GetHostedZone, ListTagsForResource,
# ChangeResourceRecordSets, ListResourceRecordSets and DeleteHostedZone; and
# Route 53 requests go through Moto's authentication like any other service's
# (BaseResponse.call_action). A Zone and a Record both take their external
# name from AWS (config/externalname.go at v2.10.0), so the run's names are
# in forProvider, and the Record is found in Moto by name and type.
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
  # Domains under example.com (RFC 2606): nothing real, and Moto resolves
  # nothing anyway.
  export DOMAIN="made-by-provider-$run.example.com"
  export REFUSED_DOMAIN="wrong-credentials-$run.example.com"
  export RECORD_NAME="www.$DOMAIN"
  # RFC 5737's documentation range.
  export ADDRESS=192.0.2.10
  export TTL=300
  export COMMENT="made by the functional test, run $run"
  export ZONE=zones.route53.aws.m.upbound.io/functional
  export RECORD=records.route53.aws.m.upbound.io/functional
  export CONTROL=zones.route53.aws.m.upbound.io/wrong-credentials

  kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-aws-route53 -o name 2>/dev/null | grep -q . || {
    echo "no provider-aws-route53 pod in namespace $NS" >&2
    return 1
  }
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # shellcheck source=images/provider-aws-route53/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
  moto_start
}

teardown_file() {
  # The control's Zone made nothing, and its credentials cannot delete
  # anything: its management policies leave Delete out, so it goes without a
  # call to the endpoint. The others are gone already when the cases passed;
  # after a failure, the provider deletes what they made, against this run's
  # Moto.
  kubectl -n "$NS" delete "$CONTROL" "$RECORD" "$ZONE" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  # shellcheck source=images/provider-aws-route53/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
  moto_stop
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # shellcheck source=images/provider-aws-route53/functional/moto.bash
  . "$BATS_TEST_DIRNAME/moto.bash"
}

# zones: "<ID> <name>" of every hosted zone Moto has, one per line, the ID
# without its /hostedzone/ prefix and the name without its trailing dot.
# Fails if Moto does not answer.
zones() {
  local out
  out=$(moto_aws route53 list-hosted-zones --output json) || return 1
  jq -r '.HostedZones[] | "\(.Id | sub("^/hostedzone/"; "")) \(.Name | sub("\\.$"; ""))"' <<<"$out"
}
# zone_id <domain>: the ID of Moto's hosted zone of that domain, or nothing.
zone_id() {
  local out
  out=$(zones) || return 1
  awk -v d="$1" '$2 == d { print $1 }' <<<"$out"
}
# Moto answers, and has no hosted zone of that domain.
zone_absent() {
  local id
  id=$(zone_id "$1") || return 1
  [ -z "$id" ]
}
# a_record <zone ID> <name>: "<TTL> <values, comma-separated>" of the A record
# of that name in that zone, or nothing.
a_record() {
  local out
  out=$(moto_aws route53 list-resource-record-sets --hosted-zone-id "$1" --output json) || return 1
  jq -r --arg n "$2" '.ResourceRecordSets[] | select(.Type == "A" and (.Name | sub("\\.$"; "")) == $n) |
    "\(.TTL) \([.ResourceRecords[].Value] | join(","))"' <<<"$out"
}
# Moto answers, and the zone has no A record of that name (or the zone itself
# is gone).
a_record_absent() {
  local out
  if ! out=$(a_record "$1" "$2" 2>&1); then
    grep -q 'NoSuchHostedZone' <<<"$out"
    return
  fi
  [ -z "$out" ]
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
  kubectl -n "$NS" logs -l pkg.crossplane.io/provider=provider-aws-route53 --tail=60 --request-timeout=20s >&2 || true
  ip=$(kubectl -n "$NS" get pods -l pkg.crossplane.io/provider=provider-aws-route53 -o jsonpath='{.items[0].status.podIP}' --request-timeout=20s 2>/dev/null) || ip=
  if [ -n "$ip" ]; then
    echo "--- the provider's metrics (http://$ip:8080/metrics): reconciles, workers, API calls" >&2
    kubectl -n "$NS" exec moto-client --request-timeout=40s -- timeout 20 curl -s --max-time 15 "http://$ip:8080/metrics" </dev/null 2>&1 |
      grep -E '^(controller_runtime_(reconcile_total|active_workers|reconcile_errors_total)\{[^}]*(zone|record)|upjet_resource_external_api_calls_total|upjet_resource_(ttr|cli_ops)|crossplane_managed_resource_(exists|ready|synced))' >&2 || true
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

@test "control: Moto answers, and has no hosted zone yet" {
  run zones
  assert_success
  assert_output ""
}

@test "control: a Zone under a ProviderConfig with a wrong secret never becomes Ready; Moto refused it; no zone appears" {
  # A provider with many resource kinds has its CRDs created a while after
  # Crossplane reports it healthy, and the ProviderConfig kinds come with its
  # dependency, provider-family-aws. Wait for the ones this test uses.
  deadline=$(($(date +%s) + TIMEOUT * 3))
  for crd in zones.route53.aws.m.upbound.io records.route53.aws.m.upbound.io providerconfigs.aws.m.upbound.io; do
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
        endpoint: { url: { type: "Static", static: $url }, services: [ "route53", "sts" ], hostnameImmutable: true },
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

  jq -n --arg ns "$NS" --arg domain "$REFUSED_DOMAIN" '
    { apiVersion: "route53.aws.m.upbound.io/v1beta1", kind: "Zone",
      metadata: { name: "wrong-credentials", namespace: $ns },
      spec: {
        # No Delete: deleting it removes only the resource (crossplane-runtime
        # skips the external call), as its credentials could delete nothing.
        managementPolicies: [ "Observe", "Create", "Update", "LateInitialize" ],
        providerConfigRef: { name: "wrong-credentials", kind: "ProviderConfig" },
        forProvider: { name: $domain } } }' |
    kubectl apply -f - >/dev/null

  # The provider reports it: Synced False, with Moto's refusal. A stand-in
  # reports nothing.
  kubectl -n "$NS" wait "$CONTROL" --for=condition=Synced=false --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    diagnose "$CONTROL"
    fail "the provider did not report the Zone under the wrong secret as failing within $((TIMEOUT * 2))s"
  }
  run condition "$CONTROL" Synced
  assert_output --regexp '^False .*(SignatureDoesNotMatch|InvalidClientTokenId|403)'
  # And it stays so: never Ready while the provider keeps reconciling it.
  sleep 15
  run condition "$CONTROL" Ready
  refute_output --regexp '^True'
  run zones
  assert_success
  assert_output ""
}

@test "the provider created the Zone: Moto has the hosted zone, with the ID the Zone reports and its comment; Synced and Ready" {
  jq -n --arg ns "$NS" --arg domain "$DOMAIN" --arg comment "$COMMENT" '
    { apiVersion: "route53.aws.m.upbound.io/v1beta1", kind: "Zone",
      metadata: { name: "functional", namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: { name: $domain, comment: $comment } } }' |
    kubectl apply -f - >/dev/null
  wait_ready "$ZONE"

  id=$(kubectl -n "$NS" get "$ZONE" -o jsonpath='{.status.atProvider.zoneId}')
  [ -n "$id" ] || fail "the Zone reports no zone ID (status.atProvider.zoneId is empty)"
  run zones
  assert_success
  assert_output "$id $DOMAIN"
  run moto_aws route53 get-hosted-zone --id "$id" --query 'HostedZone.Config.Comment' --output text
  assert_success
  assert_output "$COMMENT"
}

@test "the provider created the A Record in that zone, from a reference to the Zone by name" {
  jq -n --arg ns "$NS" --arg name "$RECORD_NAME" --arg address "$ADDRESS" --argjson ttl "$TTL" '
    { apiVersion: "route53.aws.m.upbound.io/v1beta1", kind: "Record",
      metadata: { name: "functional", namespace: $ns },
      spec: {
        providerConfigRef: { name: "functional", kind: "ProviderConfig" },
        forProvider: { zoneIdRef: { name: "functional" }, name: $name, type: "A", ttl: $ttl, records: [ $address ] } } }' |
    kubectl apply -f - >/dev/null
  wait_ready "$RECORD"

  id=$(kubectl -n "$NS" get "$ZONE" -o jsonpath='{.status.atProvider.zoneId}')
  run kubectl -n "$NS" get "$RECORD" -o jsonpath='{.spec.forProvider.zoneId}'
  assert_output "$id"
  run a_record "$id" "$RECORD_NAME"
  assert_success
  assert_output "$TTL $ADDRESS"
}

@test "deleting the Record and the Zone deleted the record, then the hosted zone, in Moto" {
  id=$(kubectl -n "$NS" get "$ZONE" -o jsonpath='{.status.atProvider.zoneId}')
  [ -n "$id" ] || fail "the Zone reports no zone ID to check its deletion by"
  kubectl -n "$NS" delete "$RECORD" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" a_record_absent "$id" "$RECORD_NAME" ||
    fail "Moto still has the A record $RECORD_NAME (or does not answer) ${TIMEOUT}s after its Record was deleted"
  run zone_id "$DOMAIN"
  assert_output "$id"

  kubectl -n "$NS" delete "$ZONE" --timeout="$((TIMEOUT * 2))s" >/dev/null
  eventually "$TIMEOUT" zone_absent "$DOMAIN" ||
    fail "Moto still has the hosted zone $DOMAIN (or does not answer) ${TIMEOUT}s after its Zone was deleted"
}
