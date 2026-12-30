#!/usr/bin/env bats
# Functional test for provider-aws-route53 (ADR-010, docs/planning/t1-proven-images.md),
# in bats (story T.2, SA-9844). Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once scripts/xpkg-smoke.sh has
# Crossplane install the package and its dependency, our provider-family-aws
# (story X.2).
#
# Proves the provider does its job, which is to manage Amazon Route 53 DNS
# from Kubernetes resources, without AWS, against Moto (MOTO_IMAGE in
# test-pins.env), an AWS API emulator, in this namespace. Nothing in this test
# reaches the internet; the provider's pod has no route there.
#
# Two Motos, because Moto 5.2.7 cannot check the signature of a request with
# no body: with its IAM authentication on, it refuses every Route 53 GET and
# DELETE (ListHostedZones, GetHostedZone, GetChange, ListResourceRecordSets,
# DeleteHostedZone) as SignatureDoesNotMatch, whatever the secret. It signs
# the request again with its query parameters, or with no query its headers,
# as the body (moto/core/responses.py, "querystring.update(headers)", and
# moto/iam/access_control.py, "data=self._body or self._data", at 5.2.7 and on
# master, read 2026-12-25; seen in this test's first CI run and again with
# the AWS CLI against Moto 5.2.7 locally, the same day). A POST, which has a
# body, is checked correctly (SA-10847). So:
#   - "moto" (moto.bash, the same file as provider-aws-ec2's), with its
#     authentication on, is the endpoint of the control's ProviderConfig. The
#     provider's first call for a new Zone is CreateHostedZone, a POST;
#   - "moto-open" (below), the same image with authentication off (Moto's
#     default), is the endpoint of the ProviderConfig the provider does its
#     job under.
# Each ProviderConfig sets endpoint.url for route53 and sts, makes no STS
# call and checks no metadata or region: the provider's own settings for
# another endpoint, as provider-aws-ec2's test does for EC2.
#   - given a Zone, the provider creates the public hosted zone: Moto has a
#     zone of the run's domain, with the ID the Zone reports and the comment
#     it was given, and it is Synced and Ready;
#   - given a Record of type A that references the Zone by name, the provider
#     resolves the reference and puts www.<the run's domain> in that zone,
#     with the TTL and the address it was given;
#   - when they are deleted, the provider deletes the record, then the zone,
#     in Moto.
# Controls: each Moto starts empty each run, and has no hosted zone before
# the Zone exists; and a Zone under a ProviderConfig whose secret is wrong
# never becomes Ready, the provider says Moto refused its CreateHostedZone,
# and no zone appears in either Moto. That the refusal is the secret's is
# checked first: the authenticating Moto refuses a wrong secret and accepts
# the right one (moto.bash, with STS), and does the same for a Route 53 POST
# (ChangeTagsForResource on a zone that does not exist: NoSuchHostedZone with
# the right secret, refused with the wrong one). What the authenticating Moto
# holds is read from Moto's own state (/moto-api/data.json, which needs no
# signature), as its Route 53 GETs cannot be used.
#
# Moto 5.2.7 serves every Route 53 call these two kinds make (read in Moto's
# moto/route53/responses.py at 5.2.7 and the Terraform resource the provider
# compiles in, internal/service/route53/zone.go at the fork commit go.mod
# pins, e5323c8b4a6e, 2026-12-25): CreateHostedZone, GetChange (Moto answers
# INSYNC at once), ChangeTagsForResource, GetHostedZone, ListTagsForResource,
# ChangeResourceRecordSets, ListResourceRecordSets and DeleteHostedZone. A
# Zone and a Record both take their external name from AWS
# (config/externalname.go at v2.10.0), so the run's names are in forProvider,
# and the Record is found in Moto by name and type.
#
# The ProviderConfig kinds come from the dependency, provider-family-aws: the
# test waits for its CRDs. The access key is one the authenticating Moto
# makes in each run. Each run uses its own names, and both Motos are replaced
# each run, so a second run on the same namespace passes. bats runs the cases
# in this order; each starts from what the last left.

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
  open_moto_start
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

# open_moto_start: Moto with its authentication off (its default), as the
# pod moto-open and the Service of that name, under restricted pod security
# like moto.bash's; replaced each run, so it starts empty. Exports
# OPEN_MOTO_URL.
open_moto_start() {
  local uid=${TEST_RUN_AS_USER:-}
  kubectl -n "$NS" delete pod moto-open --ignore-not-found --wait=true --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "the moto-open pod of an earlier run was not gone within $((TIMEOUT * 2))s" >&2
    return 1
  }
  jq -n --arg image "${MOTO_IMAGE:?}" --arg uid "$uid" --argjson port "$MOTO_PORT" '{ apiVersion: "v1", kind: "List", items: [
    { apiVersion: "v1", kind: "Pod",
      metadata: { name: "moto-open", labels: { "stakater.com/functional": "moto-open" } },
      spec: {
        automountServiceAccountToken: false, enableServiceLinks: false,
        securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
          + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
        containers: [ {
          name: "moto", image: $image, args: [ "-p", ($port | tostring) ],
          env: [ { name: "MOTO_PORT", value: ($port | tostring) }, { name: "HOME", value: "/tmp" } ],
          ports: [ { containerPort: $port } ],
          securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
          readinessProbe: { tcpSocket: { port: $port }, periodSeconds: 2 },
          volumeMounts: [ { name: "tmp", mountPath: "/tmp" } ]
        } ],
        volumes: [ { name: "tmp", emptyDir: {} } ]
      } },
    { apiVersion: "v1", kind: "Service", metadata: { name: "moto-open" },
      spec: { selector: { "stakater.com/functional": "moto-open" }, ports: [ { port: $port } ] } }
  ] }' | kubectl -n "$NS" apply -f - >/dev/null || return 1
  kubectl -n "$NS" wait --for=condition=Ready pod/moto-open --timeout="$((TIMEOUT * 2))s" >/dev/null 2>&1 || {
    echo "the Moto with authentication off did not start within $((TIMEOUT * 2))s" >&2
    kubectl -n "$NS" logs moto-open --tail=20 >&2 || true
    return 1
  }
  export OPEN_MOTO_URL="http://moto-open.${NS}.svc:${MOTO_PORT}"
  # Ready is its port open in the pod, not its Service answering yet: the
  # first control once found nothing at the Service (SA-11062). Wait until
  # it answers through the Service, as every case asks it.
  eventually "$((TIMEOUT * 2))" open_aws route53 list-hosted-zones >/dev/null 2>&1 || {
    echo "the Moto with authentication off did not answer through its Service within $((TIMEOUT * 2))s" >&2
    return 1
  }
}
# open_aws <aws CLI arguments...>: the AWS CLI against moto-open, from the
# client pod moto.bash starts, the same way moto_aws asks the other one.
open_aws() {
  kubectl -n "$NS" exec moto-client -- timeout 60 env \
    AWS_ACCESS_KEY_ID="${MOTO_KEY:?}" AWS_SECRET_ACCESS_KEY="${MOTO_SECRET:?}" \
    AWS_DEFAULT_REGION=us-east-1 AWS_MAX_ATTEMPTS=1 AWS_PAGER= \
    aws --endpoint-url "$OPEN_MOTO_URL" --cli-connect-timeout 5 --cli-read-timeout 30 \
    "$@" </dev/null
}
# auth_moto_zones: the name of every hosted zone the authenticating Moto has,
# without its trailing dot, one per line, from Moto's own state. Fails if
# Moto does not answer.
auth_moto_zones() {
  local out
  out=$(kubectl -n "$NS" exec moto-client -- timeout 30 curl -sf --max-time 20 "${MOTO_URL:?}/moto-api/data.json" </dev/null) || return 1
  jq -r '(.route53.FakeZone // [])[] | .name | sub("\\.$"; "")' <<<"$out"
}
# zones: "<ID> <name>" of every hosted zone moto-open has, one per line, the
# ID without its /hostedzone/ prefix and the name without its trailing dot.
# Fails if Moto does not answer.
zones() {
  local out
  out=$(open_aws route53 list-hosted-zones --output json) || return 1
  jq -r '.HostedZones[] | "\(.Id | sub("^/hostedzone/"; "")) \(.Name | sub("\\.$"; ""))"' <<<"$out"
}
# zone_id <domain>: the ID of moto-open's hosted zone of that domain, or nothing.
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
  out=$(open_aws route53 list-resource-record-sets --hosted-zone-id "$1" --output json) || return 1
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
# failed_conditions <resource>: "False <message>" of its Synced and
# LastAsyncOperation conditions that are False; fails if neither is.
failed_conditions() {
  local out
  out=$( { condition "$1" Synced; condition "$1" LastAsyncOperation; } | grep '^False ') || return 1
  printf '%s\n' "$out"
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

@test "control: both Motos answer, and neither has a hosted zone yet" {
  run zones
  assert_success
  assert_output ""
  run auth_moto_zones
  assert_success
  assert_output ""
}

@test "control: the authenticating Moto checks a Route 53 POST's secret: the right one passes, a wrong one is refused" {
  # On a zone that does not exist: past authentication, Route 53 says so.
  run moto_aws route53 change-tags-for-resource --resource-type hostedzone --resource-id ZNOSUCHZONE --add-tags Key=k,Value=v
  assert_failure
  assert_output --partial NoSuchHostedZone
  MOTO_AWS_SECRET=not-the-secret run moto_aws route53 change-tags-for-resource --resource-type hostedzone --resource-id ZNOSUCHZONE --add-tags Key=k,Value=v
  assert_failure
  refute_output --partial NoSuchHostedZone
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

  # Two ProviderConfigs with the same settings and the same access key; the
  # control's has a wrong secret, for the Moto that checks it (see the top).
  jq -n --arg ns "$NS" --arg open "$OPEN_MOTO_URL" --arg auth "$MOTO_URL" --arg good "$(moto_credentials "$MOTO_SECRET")" \
    --arg bad "$(moto_credentials not-the-secret)" '
    def pc($name; $url): { apiVersion: "aws.m.upbound.io/v1beta1", kind: "ProviderConfig",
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
      pc("functional"; $open), pc("wrong-credentials"; $auth)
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

  # The provider reports it, with Moto's refusal: a Zone is created
  # asynchronously (config/namespaced/route53/config.go, UseAsync), so the
  # refusal may show first as LastAsyncOperation False, then as Synced False.
  # A stand-in reports nothing.
  eventually "$((TIMEOUT * 2))" failed_conditions "$CONTROL" || {
    diagnose "$CONTROL"
    fail "the provider did not report the Zone under the wrong secret as failing within $((TIMEOUT * 2))s"
  }
  # Moto answers a refused Route 53 request in the query protocol's error
  # form, which a Route 53 client does not parse: the code may be missing,
  # the status 403 is not.
  run failed_conditions "$CONTROL"
  assert_output --regexp '^False .*(SignatureDoesNotMatch|InvalidClientTokenId|403)'
  assert_output --partial 'Hosted Zone'
  # And it stays so: never Ready while the provider keeps reconciling it.
  sleep 15
  run condition "$CONTROL" Ready
  refute_output --regexp '^True'
  run auth_moto_zones
  assert_success
  assert_output ""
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
  run open_aws route53 get-hosted-zone --id "$id" --query 'HostedZone.Config.Comment' --output text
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
