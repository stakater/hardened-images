#!/usr/bin/env bats
# Functional test for HAProxy (ADR-010, Jira SA-10618). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# after smoke/deploy.sh, in the same namespace.
#
# Proves the image does HAProxy's main jobs. HAProxy is a pod of this run,
# started from TEST_IMAGE with its default entrypoint and command and a
# haproxy.cfg mounted where upstream's image reads it (functional/haproxy.bash,
# haproxy_pod), under restricted pod security with no route to the internet.
# Its backends are two HTTP servers in the namespace, a and b (Traefik's
# whoami, WHOAMI_IMAGE in test-pins.env), and a client pod (UBI minimal,
# UBI_MINIMAL_IMAGE) sends requests to it over the network, as an
# application would. The smoke test's mutation (TEST_IMAGE replaced by one
# that does nothing) leaves no proxy, so every case fails.
#   - HTTP: a request through HAProxy returns the backend's response, with
#     the X-Forwarded-For header HAProxy adds, and round robin spreads
#     requests over both backends;
#   - TCP: the same backends through a TCP frontend;
#   - its Prometheus exporter reports both servers up;
#   - controls: a backend whose server is down answers 503; a configuration
#     with an error fails HAProxy's check, and the one it runs passes it;
#   - health checks: once backend b is gone, every request goes to a (HTTP
#     and TCP), the exporter reports b down, and once a is gone as well, the
#     HTTP frontend answers 503.
# Every pod and ConfigMap carries a suffix unique to this run, so the test can
# run again in the same namespace (scripts/smoke-test.sh does, T.2).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN LABEL=haproxy-$RUN POD=haproxy-$RUN A=web-a-$RUN B=web-b-$RUN CLIENT=haproxy-client
  # shellcheck source=images/haproxy/functional/haproxy.bash
  . "$BATS_TEST_DIRNAME/haproxy.bash"
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}"
  backend_pod "$NS" "$A" "$LABEL" a
  backend_pod "$NS" "$B" "$LABEL" b
  A_IP=$(pod_ip "$NS" "$A")
  B_IP=$(pod_ip "$NS" "$B")
  export A_IP B_IP
  cfg=$(mktemp -d)
  # Health checks every second, one failure marks a server down: the
  # cases below wait for it at most TIMEOUT seconds.
  cat >"$cfg/haproxy.cfg" <<EOF
global
  log stdout format raw local0

defaults
  log global
  timeout connect 2s
  timeout client 10s
  timeout server 10s
  default-server check inter 1s fall 1 rise 1

frontend health
  mode http
  bind *:8404
  monitor-uri /healthz
  http-request use-service prometheus-exporter if { path /metrics }

frontend http_in
  mode http
  bind *:8080
  option forwardfor
  default_backend web

frontend gone_in
  mode http
  bind *:8081
  default_backend gone

frontend tcp_in
  mode tcp
  bind *:9000
  default_backend tcp

backend web
  mode http
  balance roundrobin
  option httpchk GET /health
  server a $A_IP:8080
  server b $B_IP:8080

# Nothing listens on port 9 of the proxy's own pod.
backend gone
  mode http
  server nothing 127.0.0.1:9

backend tcp
  mode tcp
  balance roundrobin
  server a $A_IP:8080
  server b $B_IP:8080
EOF
  # The control: a server line with no address.
  printf 'defaults\n  mode http\n  timeout connect 1s\n  timeout client 1s\n  timeout server 1s\n\nbackend broken\n  server nowhere\n' >"$cfg/broken.cfg"
  haproxy_config "$NS" "$POD" "$LABEL" "haproxy.cfg=$cfg/haproxy.cfg" "broken.cfg=$cfg/broken.cfg"
  rm -rf "$cfg"
  haproxy_pod "$NS" "$POD" "$LABEL" "$IMAGE" "$POD"
  HAPROXY_IP=$(pod_ip "$NS" "$POD")
  export HAPROXY_IP
}

teardown_file() {
  # Wait until they are gone: the smoke test's mutation step replaces the
  # image in every pod still in the namespace.
  kubectl -n "$NS" delete pod -l "stakater.com/functional=$LABEL" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap -l "stakater.com/functional=$LABEL" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod "$CLIENT" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  # Functions defined in setup_file do not reach the cases: source both again.
  # shellcheck source=images/haproxy/functional/haproxy.bash
  . "$BATS_TEST_DIRNAME/haproxy.bash"
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# get <port> [path]: an HTTP request to HAProxy from the client pod; prints
# the body, then the status code on a line of its own. whoami echoes the
# request it got with HTTP's CRLF line ends, so the carriage returns are
# dropped; a failed request still fails.
get() {
  local out
  out=$(kubectl -n "$NS" exec "$CLIENT" -c client -- \
    curl -s -m 10 -w '\n%{http_code}\n' "http://$HAPROXY_IP:$1${2:-/}") || return
  printf '%s\n' "$out" | tr -d '\r'
}

# names <port> <count>: the backend names that answered <count> requests,
# sorted and unique, one per line.
names() {
  local i
  for i in $(seq "$2"); do get "$1" | sed -n 's/^Name: //p'; done | sort -u
}

# only_a <port>: ten requests in a row, all answered by a.
only_a() { [ "$(names "$1" 10)" = a ]; }

# server_up <server>: the value of the exporter's haproxy_server_status for it in
# backend web, state UP: 1 when it is up.
server_up() {
  get 8404 /metrics | grep -E "^haproxy_server_status\{proxy=\"web\",server=\"$1\",state=\"UP\"\}" | awk '{ print $2 }'
}

@test "HTTP: a request through HAProxy returns the backend's response, with X-Forwarded-For" {
  run get 8080 /hello
  assert_success
  assert_line --regexp '^Name: (a|b)$'
  assert_line 'GET /hello HTTP/1.1'
  client_ip=$(pod_ip "$NS" "$CLIENT")
  assert_line "X-Forwarded-For: $client_ip"
  assert_equal "${lines[${#lines[@]}-1]}" 200
}

@test "HTTP: round robin sends requests to both backends" {
  run names 8080 6
  assert_success
  assert_output "$(printf 'a\nb')"
}

@test "TCP: a TCP frontend reaches both backends" {
  run names 9000 6
  assert_success
  assert_output "$(printf 'a\nb')"
}

@test "its Prometheus exporter reports both servers up" {
  run server_up a
  assert_output 1
  run server_up b
  assert_output 1
}

@test "control: a backend whose server is down answers 503" {
  run get 8081
  assert_success
  assert_equal "${lines[${#lines[@]}-1]}" 503
  refute_line --regexp '^Name: '
}

@test "control: a configuration with an error fails HAProxy's check; the one it runs passes" {
  run kubectl -n "$NS" exec "$POD" -c haproxy -- haproxy -c -f /usr/local/etc/haproxy/broken.cfg
  assert_failure
  assert_output --partial ALERT
  run kubectl -n "$NS" exec "$POD" -c haproxy -- haproxy -c -V -f /usr/local/etc/haproxy/haproxy.cfg
  assert_success
  assert_output --partial 'Configuration file is valid'
}

@test "health checks: once b is gone, every request goes to a, over HTTP and TCP" {
  kubectl -n "$NS" delete pod "$B" --wait=true --timeout=60s >/dev/null
  run eventually "$TIMEOUT" only_a 8080
  assert_success
  run only_a 9000
  assert_success
  run server_up b
  refute_output 1
  run server_up a
  assert_output 1
}

@test "health checks: once a is gone as well, the HTTP frontend answers 503" {
  kubectl -n "$NS" delete pod "$A" --wait=true --timeout=60s >/dev/null
  # shellcheck disable=SC2317 # called by eventually
  unavailable() { [ "$(get 8080 | tail -n 1)" = 503 ]; }
  run eventually "$TIMEOUT" unavailable
  assert_success
}
