#!/usr/bin/env bats
# Functional test for rabbitmq-messaging-topology-operator (ADR-010), as
# SA-10602 asks: a Queue and an Exchange become Ready and exist in the broker,
# and deleting them removes them; and, the controls, a Queue for a
# RabbitmqCluster that does not exist is not Ready and is never declared, and
# a Queue the broker refuses (a wrong password) is not Ready, and the operator
# says why. Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once smoke/deploy.sh has the operator up in the namespace,
# watching only it, and a broker beside it (rabbitmq-broker).
#
# The broker is Red Hat's hi/rabbitmq, pinned in tools.env (RABBITMQ_IMAGE),
# until the factory's own RabbitMQ exists (story L.4, SA-10501). No
# RabbitmqCluster describes it (the cluster operator is not run here), so the
# operator reaches it through a connection Secret (rabbitmqClusterReference.
# connectionSecret: its HTTP API's uri, a username and a password), made here
# from the broker's own Secret without decoding it. What the operator did is
# checked in the broker, with its own rabbitmqctl, not only in the resource's
# status.
#
# Names carry the run's time: the smoke test runs this file again in the same
# namespace, where the last run's objects may still be going away; and with
# the operator replaced by a stand-in, nothing an earlier run made may look
# Ready. bats runs the cases in this order; each starts from what the last
# left. Every kubectl exec and kubectl logs is bounded
# (scripts/functional-lib.sh).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  run_id=$(date +%s)
  export BROKER=rabbitmq-broker OPERATOR=deployment/messaging-topology-operator
  export CONN=rmq-connection-$run_id WRONG=rmq-connection-wrong-$run_id
  export QUEUE=functional-queue-$run_id EXCHANGE=functional-exchange-$run_id
  export MISSING=functional-missing-$run_id REFUSED=functional-refused-$run_id
  export NO_CLUSTER=no-such-cluster-$run_id
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# The operator puts a finalizer on every Queue and Exchange it reaches, and
# only it takes it off: delete this run's while it still runs, so neither the
# namespace nor the CRDs are held after the test (the smoke test replaces the
# operator next). A stand-in adds no finalizer.
teardown_file() {
  kubectl -n "$NS" delete queues.rabbitmq.com "$QUEUE" "$MISSING" "$REFUSED" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete exchanges.rabbitmq.com "$EXCHANGE" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete secret "$CONN" "$WRONG" --ignore-not-found >/dev/null 2>&1 || true
}

# The broker's own view, with its own CLI: one line per object, its fields
# tab-separated, no header (-s).
broker() { bounded 30 kubectl -n "$NS" exec "deployment/$BROKER" -c rabbitmq -- rabbitmqctl -s "$@"; }
broker_has_queue() { broker list_queues name durable | grep -qxF "$1"$'\t'true; }
broker_has_exchange() { broker list_exchanges name type durable | grep -qxF "$1"$'\t'fanout$'\t'true; }
# "Lacks" only from an answer: a broker that does not answer lacks nothing.
broker_lacks() { # <list_queues|list_exchanges> <name>
  local out
  out=$(broker "$1" name) || return 1
  ! grep -qxF "$2" <<<"$out"
}
broker_lacks_queue() { broker_lacks list_queues "$1"; }
broker_lacks_exchange() { broker_lacks list_exchanges "$1"; }

ready() { # <kind> <name>: the operator's Ready condition, as status/reason
  kubectl -n "$NS" get "$1.rabbitmq.com" "$2" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}/{.status.conditions[?(@.type=="Ready")].reason}' 2>/dev/null
}
is_ready() { [ "$(ready "$1" "$2")" = True/SuccessfulCreateOrUpdate ]; }
refused() { # <kind> <name>: not Ready, and the message says the broker refused it (401 Unauthorized)
  [ "$(ready "$1" "$2")" = False/FailedCreateOrUpdate ] &&
    kubectl -n "$NS" get "$1.rabbitmq.com" "$2" -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' |
    grep -q '401'
}
gone() { ! kubectl -n "$NS" get "$1.rabbitmq.com" "$2" >/dev/null 2>&1; }
# The operator's log names the missing cluster it looked for.
looked_for_missing_cluster() {
  bounded 30 kubectl -n "$NS" logs "$OPERATOR" --tail=-1 | grep 'non existent cluster' | grep -qF "$NO_CLUSTER"
}

# A connection Secret for the broker, from the broker's own: its username and
# password, never decoded here, and the uri of its HTTP API on the Service.
# The label is the one the operator reads Secrets by (its cache is limited to
# it, cmd/main.go). With a third argument, that password instead.
connection_secret() { # <name> [<password>]
  kubectl -n "$NS" get secret "$BROKER" -o json | jq --arg name "$1" --arg pass "${2:-}" \
    --arg uri "http://$BROKER:15672" '{
      apiVersion: "v1", kind: "Secret", type: "Opaque",
      metadata: { name: $name, labels: { "rabbitmq.com/topology-operator": "true" } },
      data: { username: .data.username, uri: ($uri | @base64),
        password: (if $pass == "" then .data.password else ($pass | @base64) end) } }' |
    kubectl -n "$NS" apply -f -
}

apply_queue() { # <name> <rabbitmqClusterReference, JSON> [<deletionPolicy>]
  jq -n --arg name "$1" --argjson ref "$2" --arg policy "${3:-delete}" '{
    apiVersion: "rabbitmq.com/v1beta1", kind: "Queue", metadata: { name: $name },
    spec: { name: $name, durable: true, deletionPolicy: $policy, rabbitmqClusterReference: $ref } }' |
    kubectl -n "$NS" apply -f -
}

@test "control: the broker answers, and has no queue or exchange of this run yet" {
  run broker list_queues name
  assert_success
  run broker_lacks_queue "$QUEUE"
  assert_success
  run broker_lacks_exchange "$EXCHANGE"
  assert_success
}

@test "a Queue becomes Ready, and the broker has it, durable" {
  connection_secret "$CONN"
  apply_queue "$QUEUE" "$(jq -cn --arg s "$CONN" '{connectionSecret: {name: $s}}')"
  eventually "$TIMEOUT" is_ready queue "$QUEUE"
  eventually "$TIMEOUT" broker_has_queue "$QUEUE"
}

@test "an Exchange becomes Ready, and the broker has it, with its type" {
  jq -n --arg name "$EXCHANGE" --arg s "$CONN" '{
    apiVersion: "rabbitmq.com/v1beta1", kind: "Exchange", metadata: { name: $name },
    spec: { name: $name, type: "fanout", durable: true, rabbitmqClusterReference: { connectionSecret: { name: $s } } } }' |
    kubectl -n "$NS" apply -f -
  eventually "$TIMEOUT" is_ready exchange "$EXCHANGE"
  eventually "$TIMEOUT" broker_has_exchange "$EXCHANGE"
}

@test "control: a Queue for a RabbitmqCluster that does not exist is not Ready, and is never declared" {
  apply_queue "$MISSING" "$(jq -cn --arg c "$NO_CLUSTER" '{name: $c}')"
  # The operator looked for the cluster and did not find it (a stand-in
  # looks for nothing); it sets no condition, and retries.
  eventually "$TIMEOUT" looked_for_missing_cluster
  sleep 15
  run is_ready queue "$MISSING"
  assert_failure
  run broker_lacks_queue "$MISSING"
  assert_success
  kubectl -n "$NS" delete queues.rabbitmq.com "$MISSING" --wait=false
  eventually "$TIMEOUT" gone queue "$MISSING"
}

@test "control: a Queue the broker refuses (a wrong password) is not Ready, and the operator says why" {
  connection_secret "$WRONG" not-the-password
  # retain: deleting it below does not ask the broker, which would refuse that
  # too and leave the operator's finalizer on it.
  apply_queue "$REFUSED" "$(jq -cn --arg s "$WRONG" '{connectionSecret: {name: $s}}')" retain
  eventually "$TIMEOUT" refused queue "$REFUSED"
  run broker_lacks_queue "$REFUSED"
  assert_success
  kubectl -n "$NS" delete queues.rabbitmq.com "$REFUSED" --wait=false
  eventually "$TIMEOUT" gone queue "$REFUSED"
}

@test "deleting the Queue and the Exchange removes them from the broker" {
  kubectl -n "$NS" delete queues.rabbitmq.com "$QUEUE" --wait=false
  kubectl -n "$NS" delete exchanges.rabbitmq.com "$EXCHANGE" --wait=false
  eventually "$TIMEOUT" gone queue "$QUEUE"
  eventually "$TIMEOUT" gone exchange "$EXCHANGE"
  eventually "$TIMEOUT" broker_lacks_queue "$QUEUE"
  eventually "$TIMEOUT" broker_lacks_exchange "$EXCHANGE"
}
