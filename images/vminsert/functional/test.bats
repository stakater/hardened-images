#!/usr/bin/env bats
# Functional test for VictoriaMetrics vminsert, the cluster's ingestion node
# (ADR-010). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has a cluster up in the namespace:
# this image as vminsert, next to vmstorage and vmselect (upstream's, or ours
# in stacks/victoriametrics-cluster), each behind a Service of its name.
#
# Proves its main job, from a client pod in the namespace: samples written
# through this image by three of its protocols (Prometheus text import, JSON
# lines import, InfluxDB line protocol) reach vmstorage and are read back
# through vmselect, by PromQL, with the values written; PromQL computes over
# them. Controls: a series never written is not found, before and after the
# writes, and what was written for tenant 0 is not seen by tenant 1.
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

@test "control: a series never written is not found" {
  run query "functional_never_written{run=\"$RUN\"}"
  assert_success
  assert_output ""
}

@test "samples are written through the Prometheus text import API" {
  run http --data-binary "functional_insert_value{run=\"$RUN\",path=\"prometheus\"} $A ${TS}000" \
    "$INSERT/insert/0/prometheus/api/v1/import/prometheus"
  assert_output 204
}

@test "samples are written through the JSON lines import API" {
  run http --data-binary "{\"metric\":{\"__name__\":\"functional_insert_value\",\"run\":\"$RUN\",\"path\":\"json\"},\"values\":[$B],\"timestamps\":[${TS}000]}" \
    "$INSERT/insert/0/prometheus/api/v1/import"
  assert_output 204
}

@test "samples are written through the InfluxDB line protocol" {
  run http --data-binary "functional_influx,run=$RUN value=$C ${TS}000000000" "$INSERT/insert/0/influx/write"
  assert_output 204
}

@test "vmselect reads each sample back with the value written" {
  eventually "$TIMEOUT" reads "functional_insert_value{run=\"$RUN\",path=\"prometheus\"}" "path=prometheus,run=$RUN $A" || true
  run query "functional_insert_value{run=\"$RUN\",path=\"prometheus\"}"
  assert_success
  assert_output "path=prometheus,run=$RUN $A"
  eventually "$TIMEOUT" reads "functional_insert_value{run=\"$RUN\",path=\"json\"}" "path=json,run=$RUN $B" || true
  run query "functional_insert_value{run=\"$RUN\",path=\"json\"}"
  assert_success
  assert_output "path=json,run=$RUN $B"
  eventually "$TIMEOUT" reads "functional_influx_value{run=\"$RUN\"}" "run=$RUN $C" || true
  run query "functional_influx_value{run=\"$RUN\"}"
  assert_success
  assert_output "run=$RUN $C"
}

@test "PromQL computes over the samples" {
  run query "sum(functional_insert_value{run=\"$RUN\"})"
  assert_success
  assert_output " $((A + B))"
  run query "count(functional_insert_value{run=\"$RUN\"})"
  assert_success
  assert_output " 2"
}

@test "control: tenant 1 does not see what was written for tenant 0" {
  run query "functional_insert_value{run=\"$RUN\"}" 1
  assert_success
  assert_output ""
}

@test "control: the series never written is still not found" {
  run query "functional_never_written{run=\"$RUN\"}"
  assert_success
  assert_output ""
}
