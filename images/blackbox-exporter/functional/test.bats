#!/usr/bin/env bats
# Functional test for the Prometheus blackbox exporter (ADR-010). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# the image is up as pod "smoke", with its default configuration (upstream's
# blackbox.yml, at /etc/blackbox_exporter/config.yml).
#
# Proves the exporter's job, probing a target and reporting the result as
# metrics, from a client pod in the same namespace. Every target is inside the
# namespace: the exporter's own pod, on the port it serves and on one where
# nothing listens.
#   - an HTTP probe (module http_2xx) of a page that answers 200 succeeds, and
#     reports the status code;
#   - a TCP probe (module tcp_connect) of a listening port succeeds.
# Controls: an HTTP probe of a page that answers 400 (its own /probe, asked
# with no target), and a TCP probe of a port where nothing listens, report
# probe_success 0; a module the
# configuration does not have is refused.
# A second run in the same namespace starts the same way: nothing is stored.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" blackbox-client "${TEST_RUN_AS_USER:-}"
  IP=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
  [ -n "$IP" ]
  export IP BASE="http://$IP:9115"
}

teardown_file() {
  kubectl -n "$NS" delete pod blackbox-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# probe <module> <target> <series>: the value /probe reports for one series,
# empty if it is not there. Fetched from the client pod, with a scrape timeout
# of 10 seconds, so that a probe that hangs still answers (probe_success 0).
probe() {
  { kubectl -n "$NS" exec blackbox-client -c client -- \
      curl -s -m 20 -H "X-Prometheus-Scrape-Timeout-Seconds: 10" -G --data-urlencode "module=$1" --data-urlencode "target=$2" "$BASE/probe" || true; } |
    awk -v s="$3" '$1 == s { print $2 }'
}
# metric <series>: the value of one of the exporter's own metrics.
metric() {
  { kubectl -n "$NS" exec blackbox-client -c client -- curl -s -m 10 "$BASE/metrics" || true; } |
    awk -v s="$1" '$1 == s { print $2 }'
}

@test "control: an HTTP probe of a page that answers 400 fails" {
  # Its own /probe with no target answers 400. (An unknown path answers 200:
  # the exporter serves its landing page there.)
  run probe http_2xx "http://$IP:9115/probe" probe_success
  assert_output 0
  run probe http_2xx "http://$IP:9115/probe" probe_http_status_code
  assert_output 400
}

@test "control: a TCP probe of a port where nothing listens fails" {
  run probe tcp_connect "$IP:9" probe_success
  assert_output 0
}

@test "control: a module the configuration does not have is refused, and counted" {
  run kubectl -n "$NS" exec blackbox-client -c client -- \
    curl -s -m 20 -o /dev/null -w '%{http_code}' "$BASE/probe?module=no_such_module&target=$IP:9115"
  assert_output 400
  run metric blackbox_module_unknown_total
  assert_output --regexp '^[1-9][0-9]*$'
}

@test "an HTTP probe of a page that answers 200 succeeds and reports its status" {
  run probe http_2xx "http://$IP:9115/-/healthy" probe_success
  assert_output 1
  run probe http_2xx "http://$IP:9115/-/healthy" probe_http_status_code
  assert_output 200
}

@test "a TCP probe of a listening port succeeds" {
  run probe tcp_connect "$IP:9115" probe_success
  assert_output 1
}

@test "it loaded its default configuration" {
  run metric blackbox_exporter_config_last_reload_successful
  assert_output 1
}
