#!/usr/bin/env bats
# Functional test for vector (ADR-010, story L.1). Run by scripts/smoke-test.sh,
# through functional/test.sh and scripts/bats.sh, once smoke/deploy.sh has the
# S3 store and the Vector pod up, with this image as Vector.
#
# Proves Vector does what SCO uses it for: JSON audit events sent over HTTP go
# through a VRL remap and a filter and arrive in an S3 bucket, transformed;
# the events the filter drops never arrive; and Vector's own metrics are
# exposed for Prometheus.
# Control: nothing is under this run's prefix in the bucket before the events
# are sent. Every name carries this run's number, so the test passes again in
# the same namespace (scripts/smoke-test.sh runs it twice).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export NAME=vector-smoke
  RUN="run-$(date +%s)$RANDOM"
  export RUN
  export WAIT=${TEST_TIMEOUT:-90}
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# The objects under this run's prefix, concatenated: one JSON event per line.
delivered() { kubectl -n "$NS" exec "$NAME-s3" -- sh -c "find /data/audit -path '*/$RUN/*' -type f -exec cat {} +"; }
count() { delivered | grep -c . || true; }
send() { # <file of newline-delimited JSON>: POST to Vector's http_server source
  kubectl create --raw "/api/v1/namespaces/$NS/pods/$NAME:8080/proxy/" -f "$1"
}
metrics() { kubectl get --raw "/api/v1/namespaces/$NS/pods/$NAME:9598/proxy/metrics"; }
# Where the events are, for a failure message: the S3 sink's counters, the
# objects in the bucket, and what Vector logged.
sink_state() {
  echo "# the S3 sink's counters:"
  metrics | grep 'component_id="audit_s3"' | grep -E '^vector_(buffer_(events|received_events_total|sent_events_total)|component_(received|sent)_events_total|component_errors_total|component_discarded_events_total)' | sed 's/^/#   /'
  echo "# the objects in the bucket:"
  kubectl -n "$NS" exec "$NAME-s3" -- find /data/audit -type f | sed 's/^/#   /'
  echo "# Vector's log:"
  kubectl -n "$NS" logs "$NAME" --tail=60 | sed 's/^/#   /'
}

@test "control: the bucket holds nothing of this run before events are sent" {
  run count
  assert_success
  assert_output 0
}

@test "Vector accepts JSON audit events over HTTP" {
  {
    printf '{"run":"%s","id":1,"level":"info","user":"alice","verb":"create"}\n' "$RUN"
    printf '{"run":"%s","id":2,"level":"debug","user":"bob","verb":"get"}\n' "$RUN"
    printf '{"run":"%s","id":3,"level":"warn","user":"carol","verb":"delete"}\n' "$RUN"
    printf '{"run":"%s","id":4,"level":"debug","user":"dave","verb":"list"}\n' "$RUN"
    printf '{"run":"%s","id":5,"level":"info","user":"erin","verb":"update"}\n' "$RUN"
  } >"$BATS_FILE_TMPDIR/events.ndjson"
  # With acknowledgements on and the sink's memory buffer (smoke/deploy.sh),
  # the answer comes once the S3 store has the events.
  run send "$BATS_FILE_TMPDIR/events.ndjson"
  assert_success
}

@test "the kept events arrive in the S3 bucket, transformed by the remap" {
  local deadline=$(($(date +%s) + WAIT)) n=0
  while [ "$(date +%s)" -lt "$deadline" ]; do
    n=$(count)
    [ "$n" -ge 3 ] && break
    sleep 2
  done
  [ "$n" -ge 3 ] || sink_state
  run delivered
  assert_success
  # ids 1, 3 and 5, each with the field the remap adds and the user it upper-cased.
  run jq -sc 'sort_by(.id) | map([.id, .pipeline, .user])' <<<"$(delivered)"
  assert_output '[[1,"stakater-audit","ALICE"],[3,"stakater-audit","CAROL"],[5,"stakater-audit","ERIN"]]'
}

@test "control: the events the filter drops never arrive" {
  run jq -s '[.[] | select(.level == "debug")] | length' <<<"$(delivered)"
  assert_success
  assert_output 0
  run count
  assert_output 3
}

@test "Vector exposes its own metrics for Prometheus, counting what the S3 sink sent" {
  # Vector samples its own metrics every few seconds, so the counter can trail
  # the delivery just checked: wait for it, within the test's time limit
  # (SA-10328). The count is checked against the same lower bound as before.
  local deadline=$(($(date +%s) + WAIT)) sent=0
  while :; do
    run metrics
    assert_success
    sent=$(printf '%s\n' "$output" | awk '/^vector_component_sent_events_total\{/ && /component_id="audit_s3"/ { s += $NF } END { print s + 0 }')
    [ "$sent" -lt 3 ] && [ "$(date +%s)" -lt "$deadline" ] || break
    sleep 2
  done
  [ "$sent" -ge 3 ] || fail "vector_component_sent_events_total for audit_s3 is $sent, expected at least 3 within ${WAIT}s"
}
