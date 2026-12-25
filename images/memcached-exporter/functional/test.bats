#!/usr/bin/env bats
# Functional test for the Prometheus memcached exporter (ADR-010). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# the image is up as pod "smoke", started with
# --memcached.address=memcached:11211 (image.yaml smoke.args).
#
# Starts a memcached in the namespace (Red Hat's hardened image,
# MEMCACHED_IMAGE in test-pins.env: a test fixture, never shipped) and proves the
# exporter's two jobs, from a client pod in the same namespace:
#   - /metrics reads the memcached it was given: up, its version, and
#     counters that move when a client stores and reads a key;
#   - /scrape?target=<address> reads the memcached it is asked to.
# Control: asked to scrape an address with no memcached behind it (a Service
# with no endpoints), it reports memcached_up 0.
# bats runs the cases in this order; each starts from what the last left.
# A second run in the same namespace finds the memcached already there, and
# only compares counters with what they were before its own requests.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export KEY="functional-$RANDOM$RANDOM"
  local memcached=${MEMCACHED_IMAGE:?MEMCACHED_IMAGE must be set (test-pins.env)}
  local uid=${TEST_RUN_AS_USER:-}
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # memcached, under the same restricted settings as the image under test,
  # and a Service with no pod behind it for the control.
  jq -n --arg image "$memcached" --arg uid "$uid" '{
    apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "Pod",
        metadata: { name: "memcached", labels: { app: "memcached" } },
        spec: {
          automountServiceAccountToken: false,
          securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
          containers: [ {
            name: "memcached", image: $image, args: [ "-m", "16" ],
            ports: [ { containerPort: 11211 } ],
            readinessProbe: { tcpSocket: { port: 11211 }, periodSeconds: 2 },
            securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
          } ]
        } },
      { apiVersion: "v1", kind: "Service", metadata: { name: "memcached" },
        spec: { selector: { app: "memcached" }, ports: [ { port: 11211, targetPort: 11211 } ] } },
      { apiVersion: "v1", kind: "Service", metadata: { name: "memcached-absent" },
        spec: { selector: { app: "no-such-memcached" }, ports: [ { port: 11211, targetPort: 11211 } ] } }
    ] }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready pod/memcached --timeout="${TEST_TIMEOUT:-90}s" >/dev/null
  client_pod "$NS" memcached-client "$uid"
  BASE="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):9150"
  export BASE
}

teardown_file() {
  kubectl -n "$NS" delete pod memcached-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# What the exporter answers, fetched from the client pod.
metrics() { kubectl -n "$NS" exec memcached-client -c client -- curl -sf -m 10 "$BASE$1"; }
# value <path> <series>: the value of one series, empty if it is not there.
value() { { metrics "$1" || true; } | awk -v s="$2" '$1 == s { print $2 }'; }
# memcached_cmd <text>: send memcached text-protocol lines, print the replies.
memcached_cmd() {
  # shellcheck disable=SC2016 # the script runs in the client pod's bash
  kubectl -n "$NS" exec memcached-client -c client -- bash -c '
    exec 3<>/dev/tcp/memcached/11211 || exit 1
    printf "%b" "$1" >&3
    while IFS= read -r -t 5 line <&3; do
      line=$(printf "%s" "$line" | tr -d "\r"); echo "$line"
      case "$line" in END | STORED | NOT_STORED | ERROR* | CLIENT_ERROR* | SERVER_ERROR*) break ;; esac
    done' _ "$1"
}

@test "control: an address with no memcached behind it is reported down" {
  run value "/scrape?target=memcached-absent:11211" memcached_up
  assert_output "0"
}

@test "/metrics reads the memcached it was given: up, and its version" {
  run value /metrics memcached_up
  assert_output "1"
  run metrics /metrics
  assert_output --regexp 'memcached_version\{version="1\.[0-9]+\.[0-9]+"\} 1'
}

@test "a key a client stores and reads moves the set, get and item counters" {
  local sets gets items
  sets=$(value /metrics 'memcached_commands_total{command="set",status="hit"}')
  gets=$(value /metrics 'memcached_commands_total{command="get",status="hit"}')
  items=$(value /metrics memcached_items_total)
  [ -n "$sets" ] && [ -n "$gets" ] && [ -n "$items" ] || fail "counters missing before the requests: set=$sets get=$gets items=$items"
  run memcached_cmd "set $KEY 0 0 5\r\nhello\r\n"
  assert_output "STORED"
  run memcached_cmd "get $KEY\r\n"
  assert_line "VALUE $KEY 0 5"
  assert_line "hello"
  run value /metrics 'memcached_commands_total{command="set",status="hit"}'
  awk -v a="$output" -v b="$sets" 'BEGIN { exit !(a > b) }' || fail "set hits did not move: $sets -> $output"
  run value /metrics 'memcached_commands_total{command="get",status="hit"}'
  awk -v a="$output" -v b="$gets" 'BEGIN { exit !(a > b) }' || fail "get hits did not move: $gets -> $output"
  run value /metrics memcached_items_total
  awk -v a="$output" -v b="$items" 'BEGIN { exit !(a > b) }' || fail "items_total did not move: $items -> $output"
}

@test "/scrape reads the memcached it is asked to" {
  run value "/scrape?target=memcached:11211" memcached_up
  assert_output "1"
  run value "/scrape?target=memcached:11211" memcached_current_items
  awk -v a="$output" 'BEGIN { exit !(a >= 1) }' || fail "no item counted through /scrape: '$output'"
}
