#!/usr/bin/env bats
# Functional test for the Envoy rate limit service (ADR-010, Jira SA-10463).
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# after smoke/deploy.sh, in the same namespace: the service, the image under
# test, next to our Valkey, with the domain "functional" from the ConfigMap
# ratelimit-config (tenant: 3 a day; unlimited; shadow: 1 a day, shadow mode),
# and a client pod with curl. Valkey's password is smoke/deploy.sh's.
#
#   - it loaded the configuration it was given (its debug endpoint lists it);
#   - over HTTP (/json): a tenant's first three requests are OK, counting down,
#     and the fourth is OVER_LIMIT (HTTP 429). Controls: another tenant has a
#     count of its own and is OK; a descriptor or a domain it has no limit for
#     is OK; an unlimited one is OK;
#   - the counts are kept in Valkey, under the key the service names;
#   - shadow mode: over its limit, a request is counted but still OK;
#   - over gRPC, what Envoy calls (upstream's own client, from the image under
#     test): the same limit, the fourth request OVER_LIMIT;
#   - a request that is not a rate limit request is refused (400).
# Each run counts against values of its own, so the test passes again in the
# same namespace (scripts/smoke-test.sh runs it twice, T.2, SA-9845).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # smoke/deploy.sh started the client; start it again if it is gone.
  kubectl -n "$NS" wait --for=condition=Ready pod/client --timeout=5s >/dev/null 2>&1 ||
    client_pod "$NS" client "${TEST_RUN_AS_USER:-}"
  # The limits are per day: do not start in the last minute of one (UTC),
  # or the count would start again half-way.
  if [ "$(date -u +%H%M)" = 2359 ]; then sleep 61; fi
}

teardown_file() {
  kubectl -n "$NS" delete pod "grpc-$RUN" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

curl_() { kubectl -n "$NS" exec client -- curl -s -m 10 "$@"; }
# limit <domain> <key> <value>: one request to /json; prints the HTTP status
# and the overall code, then the reply
limit() {
  curl_ -w '\n%{http_code}' -X POST http://ratelimit:8080/json \
    -d "{\"domain\":\"$1\",\"descriptors\":[{\"entries\":[{\"key\":\"$2\",\"value\":\"$3\"}]}]}" |
    jq -Rrs 'split("\n") as $l | ($l[0] | fromjson? // {}) as $r
      | "\($l[-1]) \($r.overallCode // "none") \($r.statuses[0].limitRemaining // 0)\n\($l[0])"'
}

@test "it loaded the configuration it was given: three limits in the domain functional" {
  run curl_ http://ratelimit:6070/rlconfig
  assert_success
  assert_line --partial "functional.tenant: unit=DAY requests_per_unit=3"
  assert_line --partial "functional.shadow: unit=DAY requests_per_unit=1, shadow_mode: true"
  assert_line --partial "functional.unlimited:"
}

@test "a tenant's first three requests are OK and counted down; the fourth is OVER_LIMIT (429)" {
  run limit functional tenant "t-$RUN"
  assert_line --index 0 "200 OK 2"
  run limit functional tenant "t-$RUN"
  assert_line --index 0 "200 OK 1"
  run limit functional tenant "t-$RUN"
  assert_line --index 0 "200 OK 0"
  run limit functional tenant "t-$RUN"
  assert_line --index 0 "429 OVER_LIMIT 0"
  assert_output --partial '"requestsPerUnit":3'
}

@test "control: another tenant has a count of its own, and is OK" {
  run limit functional tenant "u-$RUN"
  assert_line --index 0 "200 OK 2"
}

@test "control: a descriptor or a domain with no limit, and an unlimited one, are OK" {
  run limit functional nolimit "t-$RUN"
  assert_line --index 0 "200 OK 0"
  refute_output --partial currentLimit
  run limit nosuchdomain tenant "t-$RUN"
  assert_line --index 0 "200 OK 0"
  refute_output --partial currentLimit
  for _ in 1 2 3 4; do
    run limit functional unlimited "t-$RUN"
    assert_line --index 0 --regexp '^200 OK [0-9]+$'
  done
}

@test "the counts are kept in Valkey: four for the limited tenant, one for the other" {
  run valkey_cli "$NS" valkey --no-auth-warning -a functional-test-only --scan --pattern "functional_tenant_t-${RUN}_*"
  assert_success
  assert_output --regexp "^functional_tenant_t-${RUN}_[0-9]+$"
  run valkey_cli "$NS" valkey --no-auth-warning -a functional-test-only GET "$output"
  assert_output 4
  run valkey_cli "$NS" valkey --no-auth-warning -a functional-test-only --scan --pattern "functional_tenant_u-${RUN}_*"
  assert_output --regexp "^functional_tenant_u-${RUN}_[0-9]+$"
}

@test "shadow mode: a request over its limit is counted, but still OK" {
  run limit functional shadow "s-$RUN"
  assert_line --index 0 "200 OK 0"
  run limit functional shadow "s-$RUN"
  assert_line --index 0 "200 OK 0"
  key=$(valkey_cli "$NS" valkey --no-auth-warning -a functional-test-only --scan --pattern "functional_shadow_s-${RUN}_*")
  run valkey_cli "$NS" valkey --no-auth-warning -a functional-test-only GET "$key"
  assert_output 2
}

@test "over gRPC, as Envoy asks: the same limit, the fourth request OVER_LIMIT" {
  jq -n --arg name "grpc-$RUN" --arg image "$IMAGE" --arg value "g-$RUN" --arg uid "${TEST_RUN_AS_USER:-}" '{
    apiVersion: "v1", kind: "Pod", metadata: { name: $name },
    spec: { restartPolicy: "Never", automountServiceAccountToken: false, terminationGracePeriodSeconds: 2,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0 } end)),
      containers: [ { name: "client", image: $image, imagePullPolicy: "IfNotPresent",
        command: [ "/bin/bash", "-c", ("set -e; for i in 1 2 3 4; do /bin/ratelimit_client -dial_string ratelimit:8081 -domain functional -descriptors tenant=" + $value + " | grep \"^response:\"; done") ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } } } ] } }' |
    kubectl -n "$NS" apply -f - >/dev/null
  run eventually "$TIMEOUT" bash -c "kubectl -n '$NS' get pod 'grpc-$RUN' -o jsonpath='{.status.phase}' | grep -Eqx 'Succeeded|Failed'"
  run kubectl -n "$NS" get pod "grpc-$RUN" -o jsonpath='{.status.phase}'
  assert_output Succeeded
  run kubectl -n "$NS" logs "grpc-$RUN"
  assert_line --index 0 --regexp '^response: overall_code:OK .*limit_remaining:2'
  assert_line --index 2 --regexp '^response: overall_code:OK '
  assert_line --index 3 --regexp '^response: overall_code:OVER_LIMIT '
}

@test "a request that is not a rate limit request is refused (400)" {
  run curl_ -o /dev/null -w '%{http_code}' -X POST http://ratelimit:8080/json -d 'not a request'
  assert_output 400
}
