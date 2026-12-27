#!/usr/bin/env bats
# Functional test for Thanos (ADR-010), in bats (story T.2, SA-9844). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has started, in the test namespace: our own SeaweedFS (S3,
# the bucket "thanos"), the pod "prometheus" (our Prometheus, with a block of
# the known series thanos_functional_known{case="block"} = 42 from 5h to 3h
# ago, and thanos sidecar from the image under test), and the pod "thanos"
# (thanos store and thanos query from the image under test).
#
# Proves Thanos does its main jobs, with nothing outside the namespace:
#   - the sidecar uploads Prometheus's block to the S3 bucket (thanos tools
#     bucket ls, from the image, lists every block Prometheus has);
#   - thanos query knows both endpoints, the sidecar and the store, by type;
#   - thanos store reads the uploaded block from the bucket: query, limited
#     to the store alone (storeMatch[] on its address), returns the known
#     series and its value;
#   - the sidecar serves what Prometheus scrapes now: query, limited to the
#     sidecar alone, returns up{job="prometheus"} = 1;
#   - through both endpoints, query merges the two copies of the known series
#     into one.
# Controls: a series that does not exist comes back empty, through every
# endpoint; and the store has no live data (up, limited to the store, is
# empty), so the store answer above came from the bucket, not the sidecar.
# Everything only reads, so a second run on the same namespace passes
# (scripts/smoke-test.sh runs it twice). bats runs the cases in this order.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  # The middle of the known block (5h to 3h before deploy): a second run
  # minutes later still falls inside it.
  export AT=$(($(date +%s) - 4 * 3600))
  export STORE='{__address__="127.0.0.1:10901"}'
  export SIDECAR='{__address__="sidecar:10901"}'
  for p in prometheus thanos; do
    kubectl -n "$NS" wait --for=condition=Ready "pod/$p" --timeout="${TIMEOUT}s" >/dev/null 2>&1 || {
      echo "the pod $p is not Ready in namespace $NS (smoke/deploy.sh starts it)" >&2
      return 1
    }
  done
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# in_container <pod> <container> <bash script>: kubectl exec has no deadline
# of its own (SA-10582): bounded gives it one.
in_container() {
  bounded 30 kubectl -n "$NS" exec "$1" -c "$2" -- /bin/bash -c "$3" </dev/null
}
# query <promql> [<storeMatch>] [<time>]: thanos query's HTTP API, from inside
# its container (curl from the image's UBI base). Prints the JSON answer.
query() {
  local args="--data-urlencode 'query=$1' --data-urlencode 'time=${3:-$(date +%s)}'"
  [ -z "${2:-}" ] || args="$args --data-urlencode 'storeMatch[]=$2'"
  in_container thanos query "curl -fsS -G http://127.0.0.1:10904/api/v1/query $args"
}
# values <json>: each series' value, one per line, after checking the answer
# succeeded with no warning that an endpoint failed.
values() {
  jq -e '.status == "success"' <<<"$1" >/dev/null || return 1
  jq -r '.data.result[].value[1]' <<<"$1"
}
# blocks_uploaded: every block in Prometheus's data directory is in the bucket.
blocks_uploaded() {
  local local_blocks bucket
  local_blocks=$(in_container prometheus prometheus "ls /prometheus" | grep -E '^[0-9A-HJKMNP-TV-Z]{26}$' | sort) || return 1
  [ -n "$local_blocks" ] || return 1
  # shellcheck disable=SC2016 # expanded inside the container, not here
  bucket=$(in_container thanos store 'thanos tools bucket ls --objstore.config="$OBJSTORE" 2>/dev/null' | grep -oE '[0-9A-HJKMNP-TV-Z]{26}' | sort -u) || return 1
  [ -z "$(comm -23 <(echo "$local_blocks") <(echo "$bucket"))" ]
}
store_answers_known() {
  local out
  out=$(query 'thanos_functional_known{case="block"}' "$STORE" "$AT") || return 1
  [ "$(values "$out")" = "42" ]
}
sidecar_answers_up() {
  local out
  out=$(query 'up{job="prometheus"}' "$SIDECAR") || return 1
  [ "$(values "$out")" = "1" ]
}

@test "the sidecar uploads Prometheus's block to the S3 bucket" {
  run eventually "$TIMEOUT" blocks_uploaded
  assert_success
}

@test "thanos query knows the sidecar and the store as its endpoints" {
  run in_container thanos query "curl -fsS http://127.0.0.1:10904/api/v1/stores"
  assert_success
  run jq -r '[.data.sidecar[]?.name] + [.data.store[]?.name] | join(" ")' <<<"$output"
  assert_success
  assert_output --partial "sidecar:10901"
  assert_output --partial "127.0.0.1:10901"
}

@test "thanos store reads the uploaded block: the known series through the store alone" {
  run eventually "$TIMEOUT" store_answers_known
  assert_success
}

@test "thanos sidecar serves what Prometheus scrapes now: up through the sidecar alone" {
  run eventually "$TIMEOUT" sidecar_answers_up
  assert_success
}

@test "through both endpoints, query merges the two copies of the known series into one" {
  run query 'thanos_functional_known{case="block"}' "" "$AT"
  assert_success
  run values "$output"
  assert_success
  assert_output "42"
}

@test "control: a series that does not exist is empty, through each endpoint and both" {
  for m in "" "$STORE" "$SIDECAR"; do
    run query 'thanos_functional_no_such_series' "$m" "$AT"
    assert_success
    run jq -e '.status == "success" and (.data.result | length) == 0' <<<"$output"
    assert_success
  done
}

@test "control: the store has no live data, so its answer came from the bucket" {
  run query 'up{job="prometheus"}' "$STORE"
  assert_success
  run jq -e '.status == "success" and (.data.result | length) == 0' <<<"$output"
  assert_success
}
