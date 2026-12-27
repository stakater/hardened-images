#!/usr/bin/env bats
# Functional test for VictoriaMetrics, single node (ADR-010). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# the image is up as pod "smoke" (port 8428, /victoria-metrics-data on an
# empty volume).
#
# Proves its main jobs from a client pod in the same namespace (writes are
# POSTs, which kubectl's proxy cannot make): samples written through two
# import APIs (Prometheus text and JSON lines) are read back through the
# Prometheus querying API, by PromQL, with the value written; PromQL
# computes over them; the series API lists them; a bad query is refused.
# Control: a series that was never written is not found, before and after
# the writes. Each run labels its samples with a run id of its own, so a
# second run on the same pod (smoke-test.sh runs it twice) passes too.
# Samples are written two minutes in the past, and queried at that time,
# after /internal/force_flush, so the result does not depend on
# -search.latencyOffset or on when the buffers are flushed.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export RUN="r$RANDOM$RANDOM"
  export A=$((RANDOM + 1000)) B=$((RANDOM + 1000))
  TS=$(($(date +%s) - 120))
  export TS
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" vm-client "${TEST_RUN_AS_USER:-}"
  BASE="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):8428"
  export BASE
}

teardown_file() {
  kubectl -n "$NS" delete pod vm-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

curl_() { kubectl -n "$NS" exec vm-client -- curl -s -m 10 "$@"; }
http() { curl_ -o /dev/null -w '%{http_code}' "$@" || echo "no answer"; }
# query <PromQL>: the instant query's result, as "<labels> <value>" lines,
# at the time the samples were written. Fails unless the API says success.
query() {
  local out
  out=$(curl_ -G "$BASE/api/v1/query" --data-urlencode "query=$1" --data-urlencode "time=$TS") || return 1
  jq -e '.status == "success"' >/dev/null <<<"$out" || { echo "$out"; return 1; }
  jq -r '.data.result[] | "\(.metric | del(.__name__) | to_entries | map("\(.key)=\(.value)") | join(",")) \(.value[1])"' <<<"$out"
}

@test "control: a series never written is not found" {
  run query "functional_never_written{run=\"$RUN\"}"
  assert_success
  assert_output ""
}

@test "samples are written through the Prometheus text import API" {
  run http --data-binary "functional_test_value{run=\"$RUN\",path=\"prometheus\"} $A ${TS}000" \
    "$BASE/api/v1/import/prometheus"
  assert_output 204
}

@test "samples are written through the JSON lines import API" {
  run http --data-binary "{\"metric\":{\"__name__\":\"functional_test_value\",\"run\":\"$RUN\",\"path\":\"json\"},\"values\":[$B],\"timestamps\":[${TS}000]}" \
    "$BASE/api/v1/import"
  assert_output 204
  run http -X POST "$BASE/internal/force_flush"
  assert_output 200
}

@test "PromQL reads each sample back with the value written" {
  run query "functional_test_value{run=\"$RUN\",path=\"prometheus\"}"
  assert_success
  assert_output "path=prometheus,run=$RUN $A"
  run query "functional_test_value{run=\"$RUN\",path=\"json\"}"
  assert_success
  assert_output "path=json,run=$RUN $B"
}

@test "PromQL computes over the samples" {
  run query "sum(functional_test_value{run=\"$RUN\"})"
  assert_success
  assert_output " $((A + B))"
  run query "count(functional_test_value{run=\"$RUN\"})"
  assert_success
  assert_output " 2"
}

@test "the series API lists both series, and only them" {
  run curl_ -G "$BASE/api/v1/series" --data-urlencode "match[]={run=\"$RUN\"}" \
    --data-urlencode "start=$((TS - 60))" --data-urlencode "end=$((TS + 60))"
  assert_success
  run jq -r '[.data[] | .path] | sort | join(",")' <<<"$output"
  assert_output "json,prometheus"
}

@test "control: the series never written is still not found" {
  run query "functional_never_written{run=\"$RUN\"}"
  assert_success
  assert_output ""
}

@test "a query that does not parse is refused" {
  run http -G "$BASE/api/v1/query" --data-urlencode "query=sum(("
  assert_output --regexp '^4[0-9][0-9]$'
}
