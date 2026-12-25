#!/usr/bin/env bats
# Functional test for the Prometheus Redis exporter (ADR-010, Jira SA-10696).
# Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once the image is up as pod "smoke", started with
# --redis.addr=redis://redis:6379 and the ACL user exporter with its
# test-only password (image.yaml smoke.args and smoke.env).
#
# Starts, in the namespace, the factory's Redis 8.12 (REDIS_IMAGE,
# test-pins.env) and the factory's Valkey (VALKEY_IMAGE, tools.env): test
# fixtures, never shipped. Each has its default user off and the ACL users
# the factory's Redis chart plans (docs/planning/c3-redis-chart.md, R9):
# exporter, with read-only info commands only, and app, which writes keys.
# Proves the exporter's two jobs, from a client pod in the same namespace:
#   - /metrics reads the Redis it was given, as the exporter user: up, the
#     server's version, connected clients, and a key a client writes, counted
#     in db0 and in the SET command counter;
#   - /scrape?target=<address> reads the server it is asked to: the Valkey.
# Controls: asked to scrape as an ACL user whose password is not the
# exporter's (WRONGPASS), and an address with no server behind it (a Service
# with no endpoints), it reports redis_up 0.
# bats runs the cases in this order; each starts from what the last left.
# A second run in the same namespace finds the servers already there, and
# only compares counters with what they were before its own requests.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export KEY="functional-$RANDOM$RANDOM"
  local redis=${REDIS_IMAGE:?REDIS_IMAGE must be set (test-pins.env)}
  local valkey=${VALKEY_IMAGE:?VALKEY_IMAGE must be set (tools.env)}
  local uid=${TEST_RUN_AS_USER:-} tag
  # The version the Redis under REDIS_IMAGE reports: its tag without the
  # factory's release number (8.12.2-1 -> 8.12.2).
  tag=${redis%@*}
  tag=${tag##*:}
  export REDIS_VERSION=${tag%-*}
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # Test-only passwords, for these fixtures; the exporter's is the one
  # image.yaml gives the smoke pod. Nothing outside this namespace uses them.
  export APP_PASS=test-only-app
  local acl=(--user default off
    --user exporter on '>test-only-exporter' '~*' '&*' -@all +@read +@connection +info
    '+config|get' '+client|list' '+client|info' +slowlog +latency +memory '+cluster|info' +select '+module|list'
    --user app on ">$APP_PASS" '~*' '&*' +@all -@dangerous)
  local acl_json
  acl_json=$(printf '%s\n' "${acl[@]}" | jq -R . | jq -cs .)
  # Redis, under the same restricted settings as the image under test, with
  # no route to the internet, nothing written to disk, and a Service the
  # exporter reaches it by; and a Service with no pod behind it for the
  # control.
  jq -n --arg image "$redis" --arg uid "$uid" --argjson acl "$acl_json" \
    --argjson init "$(if [ -n "${TEST_NO_INTERNET_INIT:-}" ]; then printf '[%s]' "$TEST_NO_INTERNET_INIT"; else echo '[]'; fi)" '{
    apiVersion: "v1", kind: "List", items: [
      { apiVersion: "v1", kind: "Pod",
        metadata: { name: "redis", labels: { app: "redis", "stakater.com/no-internet": "true" } },
        spec: {
          automountServiceAccountToken: false, terminationGracePeriodSeconds: 2,
          securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
            + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
          volumes: [ { name: "data", emptyDir: {} } ],
          initContainers: $init,
          containers: [ {
            name: "redis", image: $image, imagePullPolicy: "IfNotPresent",
            args: ([ "redis-server", "--save", "", "--appendonly", "no" ] + $acl),
            ports: [ { containerPort: 6379 } ],
            volumeMounts: [ { name: "data", mountPath: "/data" } ],
            readinessProbe: { tcpSocket: { port: 6379 }, periodSeconds: 2 },
            securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
          } ]
        } },
      { apiVersion: "v1", kind: "Service", metadata: { name: "redis" },
        spec: { selector: { app: "redis" }, ports: [ { port: 6379, targetPort: 6379 } ] } },
      { apiVersion: "v1", kind: "Service", metadata: { name: "redis-absent" },
        spec: { selector: { app: "no-such-redis" }, ports: [ { port: 6379, targetPort: 6379 } ] } }
    ] }' | kubectl -n "$NS" apply -f - >/dev/null
  # The Valkey: the image's own entrypoint, valkey-server, with the same
  # users in place of its default arguments.
  valkey_pod "$NS" valkey redis-exporter-valkey "$valkey" --save "" --appendonly no "${acl[@]}" || return 1
  kubectl -n "$NS" wait --for=condition=Ready pod/redis --timeout="${TEST_TIMEOUT:-90}s" >/dev/null || {
    kubectl -n "$NS" logs redis --all-containers --tail=20 >&2 || true
    return 1
  }
  client_pod "$NS" redis-exporter-client "$uid"
  BASE="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):9121"
  VALKEY="redis://$(kubectl -n "$NS" get pod valkey -o jsonpath='{.status.podIP}'):6379"
  export BASE VALKEY
}

teardown_file() {
  kubectl -n "$NS" delete pod redis-exporter-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# What the exporter answers, fetched from the client pod.
metrics() { kubectl -n "$NS" exec redis-exporter-client -c client -- curl -sf -m 15 "$BASE$1"; }
# value <path> <series>: the value of one series, empty if it is not there.
value() { { metrics "$1" || true; } | awk -v s="$2" '$1 == s { print $2 }'; }
# app <command...>: one command on the Redis, as the app user.
app() { kubectl -n "$NS" exec redis -c redis -- redis-cli --user app --pass "$APP_PASS" --no-auth-warning "$@"; }

@test "control: an ACL user whose password is not the exporter's is reported down" {
  run value "/scrape?target=redis://app@redis:6379" redis_up
  assert_output "0"
}

@test "control: an address with no Redis behind it is reported down" {
  run value "/scrape?target=redis://redis-absent:6379" redis_up
  assert_output "0"
}

@test "/metrics reads the Redis it was given, as the exporter user: up, its version, clients" {
  run value /metrics redis_up
  assert_output "1"
  run metrics /metrics
  assert_output --partial "redis_version=\"$REDIS_VERSION\""
  run value /metrics redis_connected_clients
  awk -v a="$output" 'BEGIN { exit !(a >= 1) }' || fail "no connected client counted: '$output'"
}

@test "a key a client writes is counted in db0 and moves the SET counter" {
  local sets
  sets=$(value /metrics 'redis_commands_total{cmd="set"}')
  run app SET "$KEY" hello
  assert_output "OK"
  run app GET "$KEY"
  assert_output "hello"
  run value /metrics 'redis_db_keys{db="db0"}'
  awk -v a="$output" 'BEGIN { exit !(a >= 1) }' || fail "the key is not counted in db0: '$output'"
  run value /metrics 'redis_commands_total{cmd="set"}'
  awk -v a="$output" -v b="${sets:-0}" 'BEGIN { exit !(a > b) }' || fail "SET counter did not move: '${sets}' -> '$output'"
}

@test "/scrape reads the server it is asked to: Valkey, as the same user" {
  run value "/scrape?target=$VALKEY" redis_up
  assert_output "1"
  run metrics "/scrape?target=$VALKEY"
  assert_output --regexp 'redis_instance_info\{[^}]*valkey_version="[0-9]+\.[0-9]+\.[0-9]+"'
}
