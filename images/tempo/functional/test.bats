#!/usr/bin/env bats
# Functional test for Tempo (ADR-010), in bats (story T.2). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has it up as pod "tempo" behind Service "tempo", with
# -target=all (every component in one process) and local storage.
#
# Proves Tempo does its jobs:
#   - it takes a span sent over OTLP/HTTP (/v1/traces), and returns the trace
#     by its ID (/api/v2/traces/<id>), with the span's name, service and
#     attribute;
#   - it takes a span sent over Zipkin (/api/v2/spans), and returns that
#     trace by its ID too;
#   - TraceQL search (/api/search) finds both traces by an attribute, and it
#     lists the attribute's values (/api/v2/search/tag/.../values);
#   - what it stored survives a clean restart, and survives being killed (its
#     write-ahead log is replayed).
# Controls: a trace ID never sent answers 404 and has no spans, and a search
# for an attribute value never sent finds no trace, so the traces found for
# the run are not just "every query returns something".
#
# Requests go from a client pod (UBI minimal, with curl): the pushes need a
# Content-Type header, which kubectl's API proxy does not send. Every trace
# ID is new and every span carries the run's number, so a second run in the
# same namespace sends and finds its own traces (scripts/smoke-test.sh runs
# the test twice), and a run on the do-nothing stand-in cannot pass on what
# an earlier run left. bats runs the cases in this order; each starts from
# what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=r$(date +%s)$RANDOM
  # A trace ID is 16 bytes and a span ID 8, in hex.
  OTLP_TRACE=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  ZIPKIN_TRACE=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  KILL_TRACE=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  NEVER_TRACE=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
  export RUN OTLP_TRACE ZIPKIN_TRACE KILL_TRACE NEVER_TRACE CLIENT=tempo-client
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

HOST=tempo
# client <curl argument...>: run curl in the client pod; JSON bodies on stdin.
client() {
  kubectl -n "$NS" exec -i "$CLIENT" -c client -- curl -s -m 10 "$@"
}
# otlp <trace id> <span name>: send one span over OTLP/HTTP (JSON), stamped
# now, with the attribute run=<the run>; prints the HTTP status.
otlp() {
  local now
  now=$(date +%s)
  jq -cn --arg trace "$1" --arg name "$2" --arg run "$RUN" --arg start "${now}000000000" --arg end "$((now + 1))000000000" '{
    resourceSpans: [ {
      resource: { attributes: [ { key: "service.name", value: { stringValue: "functional-test" } } ] },
      scopeSpans: [ { spans: [ {
        traceId: $trace, spanId: "0102030405060708", name: $name, kind: 2,
        startTimeUnixNano: $start, endTimeUnixNano: $end,
        attributes: [ { key: "run", value: { stringValue: $run } } ]
      } ] } ]
    } ] }' |
    client -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data-binary @- "http://$HOST:4318/v1/traces"
}
# zipkin <trace id> <span name>: send one span over Zipkin's v2 API, stamped
# now, with the tag run=<the run>; prints the HTTP status.
zipkin() {
  jq -cn --arg trace "$1" --arg name "$2" --arg run "$RUN" --argjson ts "$(date +%s)000000" '[ {
    traceId: $trace, id: "1112131415161718", name: $name, timestamp: $ts, duration: 1000,
    localEndpoint: { serviceName: "functional-zipkin" }, tags: { run: $run } } ]' |
    client -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' --data-binary @- "http://$HOST:9411/api/v2/spans"
}
# status <trace id>: the HTTP status of a read of the trace by its ID. The
# v1 API answers 404 for a trace it does not have; v2 answers 200 with an
# empty trace (seen on v3.1.2, 2026-12-20), which spans() checks.
status() {
  client -o /dev/null -w '%{http_code}' "http://$HOST:3200/api/traces/$1"
}
# spans <trace id>: "<service>/<span name>/<run attribute>" for each span of
# the trace, read by its ID.
spans() {
  client -f "http://$HOST:3200/api/v2/traces/$1" | jq -r '.trace.resourceSpans[]? |
    (.resource.attributes[] | select(.key == "service.name") | .value.stringValue) as $svc |
    .scopeSpans[].spans[] | "\($svc)/\(.name)/\(.attributes[]? | select(.key == "run") | .value.stringValue)"'
}
spans_are() { [ "$(spans "$1" 2>/dev/null)" = "$2" ]; }
# found <TraceQL>: the IDs of the traces a search over the last hour finds,
# sorted, on one line.
found() {
  local now
  now=$(date +%s)
  client -f -G "http://$HOST:3200/api/search" --data-urlencode "q=$1" \
    --data-urlencode "start=$((now - 3600))" --data-urlencode "end=$((now + 60))" |
    jq -r '[.traces[].traceID] | sort | join(" ")'
}
found_are() { [ "$(found "$1" 2>/dev/null)" = "$2" ]; }
# Tempo may drop a trace ID's leading zeros in search results.
trim() { echo "${1#"${1%%[!0]*}"}"; }
# restart <extra arguments for kubectl delete>: remove the pod and make it
# again from its own definition; its data directory is a volume that outlives
# it (smoke/deploy.sh).
restart() {
  restart_pod "$NS" tempo $((TIMEOUT * 3)) "$1" || {
    kubectl -n "$NS" logs tempo -c tempo --tail=15 >&2 || true
    return 1
  }
}

@test "control: a trace ID never sent answers 404, and a search for a value never sent finds nothing" {
  run client -f "http://$HOST:3200/ready"
  assert_success
  run status "$NEVER_TRACE"
  assert_output 404
  run spans "$NEVER_TRACE"
  assert_success
  assert_output ""
  run found "{ span.run = \"never-$RUN\" }"
  assert_success
  assert_output ""
}

@test "it takes a span over OTLP/HTTP and returns the trace by its ID" {
  run otlp "$OTLP_TRACE" "checkout"
  assert_output 200
  eventually "$TIMEOUT" spans_are "$OTLP_TRACE" "functional-test/checkout/$RUN" ||
    fail "trace $OTLP_TRACE was not returned as sent: $(spans "$OTLP_TRACE" 2>&1 | tr '\n' '|')"
}

@test "it takes a span over Zipkin and returns the trace by its ID" {
  run zipkin "$ZIPKIN_TRACE" "lookup"
  assert_output 202
  eventually "$TIMEOUT" spans_are "$ZIPKIN_TRACE" "functional-zipkin/lookup/$RUN" ||
    fail "trace $ZIPKIN_TRACE was not returned as sent: $(spans "$ZIPKIN_TRACE" 2>&1 | tr '\n' '|')"
}

@test "TraceQL search finds both traces by their attribute, and lists its values" {
  want=$(printf '%s\n' "$(trim "$OTLP_TRACE")" "$(trim "$ZIPKIN_TRACE")" | sort | tr '\n' ' ' | sed 's/ $//')
  # Search sees a trace once Tempo has held it for a while (some 30 seconds,
  # seen on a build of v3.1.2, 2026-12-20).
  eventually $((TIMEOUT * 2)) found_are "{ span.run = \"$RUN\" }" "$want" ||
    fail "{ span.run = \"$RUN\" } found: '$(found "{ span.run = \"$RUN\" }")', want '$want'"
  run found "{ span.run = \"$RUN\" && name = \"checkout\" }"
  assert_success
  assert_output "$(trim "$OTLP_TRACE")"
  run client -f "http://$HOST:3200/api/v2/search/tag/span.run/values"
  assert_success
  run jq -r --arg run "$RUN" '[.tagValues[].value] | index($run) != null' <<<"$output"
  assert_output true
}

# Persistence (ADR-010 layer 3): what it stored survives a restart, and
# survives being killed.
@test "what it stored before a clean stop is still there after it starts again" {
  restart "" || fail "Tempo did not come back after being stopped"
  eventually "$TIMEOUT" spans_are "$OTLP_TRACE" "functional-test/checkout/$RUN" ||
    fail "after a restart, trace $OTLP_TRACE returned: $(spans "$OTLP_TRACE" 2>&1 | tr '\n' '|')"
  eventually "$TIMEOUT" spans_are "$ZIPKIN_TRACE" "functional-zipkin/lookup/$RUN" ||
    fail "after a restart, trace $ZIPKIN_TRACE returned: $(spans "$ZIPKIN_TRACE" 2>&1 | tr '\n' '|')"
}

@test "what it stored survives being killed: it replays its write-ahead log" {
  run otlp "$KILL_TRACE" "before-the-kill"
  assert_output 200
  eventually "$TIMEOUT" spans_are "$KILL_TRACE" "functional-test/before-the-kill/$RUN" ||
    fail "the span sent before the kill was not stored"
  restart "--grace-period=0 --force" || fail "Tempo did not come back after being killed"
  eventually "$TIMEOUT" spans_are "$KILL_TRACE" "functional-test/before-the-kill/$RUN" ||
    fail "after being killed, trace $KILL_TRACE returned: $(spans "$KILL_TRACE" 2>&1 | tr '\n' '|')"
  run status "$NEVER_TRACE"
  assert_output 404
}
