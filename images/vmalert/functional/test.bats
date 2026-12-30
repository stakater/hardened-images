#!/usr/bin/env bats
# Functional test for VictoriaMetrics vmalert (ADR-010). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has this image up next to a VictoriaMetrics cluster
# (upstream's vmstorage, vminsert and vmselect, or ours in
# stacks/victoriametrics-cluster), each behind a Service of its name. vmalert
# evaluates two rules every 5s against vmselect:
#   FunctionalInputHigh:       max by (run) (functional_alert_input) > 100
#   FunctionalInputImpossible: max by (run) (functional_alert_input) > 1e12
#
# Proves its main job, from a client pod in the namespace: once samples of
# 500 for this run are written through vminsert, FunctionalInputHigh fires
# for this run, with that value. Controls: no alert exists for the run before
# its samples are written, and FunctionalInputImpossible, evaluated over the
# same samples in the same group, is healthy and never fires.
# The samples carry a run id of their own, so an earlier run's alert never
# passes for this one.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  # A run id of its own: the smoke test runs this file twice on the same
  # cluster, and the samples of the first run are still there.
  export RUN="r$RANDOM$RANDOM"
  export A=$((RANDOM + 1000)) B=$((RANDOM + 1000)) C=$((RANDOM + 1000))
  # Samples are written three minutes in the past, on a whole minute, and
  # queried at that time with nocache=1, so the answer depends neither on
  # -search.latencyOffset nor on vmselect's cache.
  TS=$(((($(date +%s) - 180) / 60) * 60))
  export TS
  export T0
  T0=$(date +%s)
  # The cluster's services (images/vmstorage/smoke/deploy.sh).
  export INSERT=http://vminsert:8480 SELECT=http://vmselect:8481 STORAGE=http://vmstorage:8482
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" vm-client "${TEST_RUN_AS_USER:-}"
}

teardown_file() {
  kubectl -n "$NS" delete pod vm-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# curl_ <curl arguments>: one request from the client pod (writes are POSTs,
# which kubectl's proxy cannot make). kubectl exec has no deadline of its
# own: bounded stops it after 30 seconds, and curl gives up after 10.
curl_() { bounded 30 kubectl -n "$NS" exec vm-client -- curl -s -m 10 "$@"; }
http() { curl_ -o /dev/null -w '%{http_code}' "$@" || echo " no answer"; }
# query_at <time> <PromQL> [tenant]: an instant query through vmselect, as
# "<labels> <value>" lines, labels sorted. Fails unless the API says success.
query_at() {
  local out
  out=$(curl_ -G "$SELECT/select/${3:-0}/prometheus/api/v1/query" --data-urlencode "query=$2" \
    --data-urlencode "time=$1" --data-urlencode nocache=1) || return 1
  jq -e '.status == "success"' >/dev/null 2>&1 <<<"$out" || {
    echo "$out"
    return 1
  }
  jq -r '.data.result[] | "\(.metric | del(.__name__) | to_entries | sort_by(.key) | map("\(.key)=\(.value)") | join(",")) \(.value[1])"' <<<"$out"
}
# query <PromQL> [tenant]: the same, at the time the samples were written.
query() { query_at "$TS" "$1" "${2:-0}"; }
# flush: make what vmstorage received searchable now.
flush() { curl_ -o /dev/null "$STORAGE/internal/force_flush"; }
# reads <PromQL> <expected output>: for eventually; flushes, then compares.
reads() {
  flush >/dev/null 2>&1 || true
  [ "$(query "$1" 2>/dev/null)" = "$2" ]
}
ALERT=http://vmalert:8880

# alerts_of <rule>: this run's alerts of the rule, as "<state> <value>" lines.
alerts_of() {
  local out
  out=$(curl_ "$ALERT/api/v1/alerts") || return 1
  jq -e '.status == "success"' >/dev/null 2>&1 <<<"$out" || {
    echo "$out"
    return 1
  }
  jq -r --arg rule "$1" --arg run "$RUN" '.data.alerts[] | select(.name == $rule and .labels.run == $run) | "\(.state) \(.value)"' <<<"$out"
}
fires() { [ "$(alerts_of FunctionalInputHigh 2>/dev/null)" = "firing 500" ]; }

@test "control: no alert exists for this run before its samples are written" {
  run alerts_of FunctionalInputHigh
  assert_success
  assert_output ""
}

@test "samples above the rule's threshold are written through vminsert" {
  now=$(date +%s)
  run http --data-binary "functional_alert_input{run=\"$RUN\"} 500 $(((now - 60) * 1000))
functional_alert_input{run=\"$RUN\"} 500 $(((now - 30) * 1000))" "$INSERT/insert/0/prometheus/api/v1/import/prometheus"
  assert_output 204
  run flush
  assert_success
}

@test "vmalert evaluates the rule against vmselect and the alert fires, with the value written" {
  eventually "$TIMEOUT" fires || true
  run alerts_of FunctionalInputHigh
  assert_success
  assert_output "firing 500"
}

@test "control: the rule whose condition is false is evaluated, healthy, and does not fire" {
  run alerts_of FunctionalInputImpossible
  assert_success
  assert_output ""
  run curl_ "$ALERT/api/v1/rules"
  assert_success
  run jq -r '.data.groups[].rules[] | select(.name == "FunctionalInputImpossible") | "\(.health) \(.state)"' <<<"$output"
  assert_output --regexp '^ok (inactive|nomatch)$'
}
