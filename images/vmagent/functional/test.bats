#!/usr/bin/env bats
# Functional test for VictoriaMetrics vmagent (ADR-010). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has this image up next to a VictoriaMetrics cluster
# (upstream's vmstorage, vminsert and vmselect, or ours in
# stacks/victoriametrics-cluster), each behind a Service of its name. vmagent
# scrapes vmstorage's metrics every 5s (job functional-scrape) and writes to
# vminsert by Prometheus remote write.
#
# Proves its two main jobs, from a client pod in the namespace:
#   - samples pushed to its own import API reach the cluster by remote write
#     and are read back through vmselect with the value written;
#   - it scrapes its target, reports it up, and the scraped samples reach the
#     cluster: an "up" sample of the job newer than this run's start.
# Control: a series never written is not found, before and after.
# The pushed samples carry a run id of their own, and the scraped one must be
# newer than the run, so neither passes on what an earlier run left in the
# cluster (the smoke test runs this file again with the image replaced).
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
AGENT=http://vmagent:8429

@test "control: a series never written is not found" {
  run query "functional_vmagent_push{run=\"$RUN\"}"
  assert_success
  assert_output ""
}

@test "samples are pushed to vmagent's import API" {
  run http --data-binary "functional_vmagent_push{run=\"$RUN\"} $A ${TS}000" "$AGENT/api/v1/import/prometheus"
  assert_output 204
}

@test "vmagent writes them to the cluster: vmselect reads them back with the value pushed" {
  eventually "$TIMEOUT" reads "functional_vmagent_push{run=\"$RUN\"}" "run=$RUN $A" || true
  run query "functional_vmagent_push{run=\"$RUN\"}"
  assert_success
  assert_output "run=$RUN $A"
}

# scrape_up: vmagent reports the target of job functional-scrape up.
scrape_up() {
  curl_ "$AGENT/api/v1/targets" |
    jq -e '[.data.activeTargets[] | select(.labels.job == "functional-scrape") | .health] == ["up"]' >/dev/null
}
@test "vmagent scrapes its target and reports it up" {
  eventually "$TIMEOUT" scrape_up || true
  run curl_ "$AGENT/api/v1/targets"
  assert_success
  run jq -r '[.data.activeTargets[] | select(.labels.job == "functional-scrape") | "\(.scrapeUrl) \(.health)"] | join(",")' <<<"$output"
  assert_output "http://vmstorage:8482/metrics up"
}

# scraped_fresh: the cluster holds an "up" sample of the job scraped after
# this run started, and the newest says 1.
scraped_fresh() {
  local out
  flush >/dev/null 2>&1 || true
  out=$(query_at "$(date +%s)" "max(timestamp(up{job=\"functional-scrape\"})) >= $T0") && [ -n "$out" ] &&
    out=$(query_at "$(date +%s)" "max(up{job=\"functional-scrape\"})") && [ "$out" = " 1" ]
}
@test "what vmagent scraped reaches the cluster" {
  eventually "$TIMEOUT" scraped_fresh || true
  run query_at "$(date +%s)" "max(timestamp(up{job=\"functional-scrape\"})) >= $T0"
  assert_success
  assert_output --regexp '^ [0-9.e+]+$'
  run query_at "$(date +%s)" "max(up{job=\"functional-scrape\"})"
  assert_success
  assert_output " 1"
}

@test "control: the series never written is still not found" {
  run query "functional_never_written{run=\"$RUN\"}"
  assert_success
  assert_output ""
}
