#!/usr/bin/env bats
# Functional test for Loki (ADR-010), in bats (story T.2). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has it up as pod "loki" behind Service "loki", with
# -target=all (every component in one process) and filesystem storage.
#
# Proves Loki does its jobs:
#   - it takes log lines pushed to its HTTP API (/loki/api/v1/push), and
#     answers a LogQL query that selects them by label (query_range);
#   - LogQL works on them: a line filter returns only the matching line, and
#     a metric query counts them;
#   - it lists the label values it has indexed;
#   - what it stored survives a clean restart, and survives being killed (its
#     write-ahead log is replayed).
# Control: a selector for a label value never written returns no streams, so
# the lines found for the run are not just "every query returns something".
#
# Requests go from a client pod (UBI minimal, with curl): the push needs a
# Content-Type header, which kubectl's API proxy does not send. Every stream
# carries the run's number, so a second run in the same namespace pushes and
# finds its own lines (scripts/smoke-test.sh runs the test twice), and a run
# on the do-nothing stand-in cannot pass on what an earlier run left.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=r$(date +%s)$RANDOM
  export RUN CLIENT=loki-client
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}"
}

teardown_file() {
  kubectl -n "$NS" delete pod "$CLIENT" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

URL=http://loki:3100
# push <stream labels as JSON> <line>...: push the lines, one nanosecond apart,
# stamped now; prints the HTTP status.
push() {
  local labels=$1
  shift
  # Nanoseconds as a string: jq's numbers are doubles, too coarse for them.
  jq -cn --argjson labels "$labels" --arg s "$(date +%s)" '{streams: [{stream: $labels,
    values: [$ARGS.positional | to_entries[] | [$s + ("00000000" + (.key | tostring))[-9:], .value]]}]}' --args "$@" |
    kubectl -n "$NS" exec -i "$CLIENT" -- curl -s -m 10 -o /dev/null -w '%{http_code}' \
      -H 'Content-Type: application/json' --data-binary @- "$URL/loki/api/v1/push"
}
# get <path> [curl -G argument...]: GET a Loki API path from the client pod.
get() {
  local path=$1
  shift
  kubectl -n "$NS" exec "$CLIENT" -- curl -sf -m 10 -G "$URL$path" "$@"
}
# lines <LogQL>: the lines a range query over the last hour returns, oldest first.
lines() {
  get /loki/api/v1/query_range --data-urlencode "query=$1" \
    --data-urlencode "start=$(($(date +%s) - 3600))000000000" --data-urlencode direction=forward |
    jq -r '[.data.result[].values[]] | sort_by(.[0]) | .[][1]'
}
# streams <LogQL>: how many streams a range query over the last hour returns.
streams() {
  get /loki/api/v1/query_range --data-urlencode "query=$1" \
    --data-urlencode "start=$(($(date +%s) - 3600))000000000" | jq -r '.data.result | length'
}
run_lines_are() { [ "$(lines "{run=\"$RUN\"}" | tr '\n' '|')" = "$1" ]; }
# restart <extra arguments for kubectl delete>: remove the pod and make it
# again from its own definition; its data directory is a volume that outlives
# it (smoke/deploy.sh).
restart() {
  restart_pod "$NS" loki $((TIMEOUT * 3)) "$1" || {
    kubectl -n "$NS" logs loki --tail=15 >&2 || true
    return 1
  }
}

@test "control: a selector for a label value never written returns no streams" {
  run get /ready
  assert_success
  run streams "{run=\"never-$RUN\"}"
  assert_success
  assert_output 0
}

@test "it takes pushed log lines and answers a query for them by label" {
  run push "{\"job\":\"functional\",\"run\":\"$RUN\"}" "first line of $RUN" "needle in $RUN"
  assert_output 204
  eventually "$TIMEOUT" run_lines_are "first line of $RUN|needle in $RUN|" ||
    fail "the query {run=\"$RUN\"} did not return the two lines pushed: $(lines "{run=\"$RUN\"}" | tr '\n' '|')"
}

@test "LogQL: a line filter returns only the matching line" {
  run lines "{job=\"functional\",run=\"$RUN\"} |= \"needle\""
  assert_success
  assert_output "needle in $RUN"
}

@test "LogQL: a metric query counts the lines" {
  run get /loki/api/v1/query --data-urlencode "query=sum(count_over_time({run=\"$RUN\"}[1h]))"
  assert_success
  run jq -r '.data.result[0].value[1] // ""' <<<"$output"
  assert_output 2
}

@test "it lists the label values it indexed" {
  run get /loki/api/v1/label/run/values --data-urlencode "start=$(($(date +%s) - 3600))000000000"
  assert_success
  run jq -r --arg run "$RUN" '.data | index($run) != null' <<<"$output"
  assert_output true
}

# Persistence (ADR-010 layer 3): what it stored survives a restart, and
# survives being killed.
@test "what it stored before a clean stop is still there after it starts again" {
  restart "" || fail "Loki did not come back after being stopped"
  eventually "$TIMEOUT" run_lines_are "first line of $RUN|needle in $RUN|" ||
    fail "after a restart, {run=\"$RUN\"} returned: $(lines "{run=\"$RUN\"}" | tr '\n' '|')"
}

@test "what it stored survives being killed: it replays its write-ahead log" {
  run push "{\"job\":\"functional\",\"run\":\"$RUN\"}" "before the kill in $RUN"
  assert_output 204
  eventually "$TIMEOUT" run_lines_are "first line of $RUN|needle in $RUN|before the kill in $RUN|" ||
    fail "the line pushed before the kill was not stored"
  restart "--grace-period=0 --force" || fail "Loki did not come back after being killed"
  eventually "$TIMEOUT" run_lines_are "first line of $RUN|needle in $RUN|before the kill in $RUN|" ||
    fail "after being killed, {run=\"$RUN\"} returned: $(lines "{run=\"$RUN\"}" | tr '\n' '|')"
}
