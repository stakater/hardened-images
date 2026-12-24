#!/usr/bin/env bats
# Functional test for rabbitmq-cluster-operator (ADR-010), as SA-10601 asks: a
# RabbitmqCluster becomes Ready, and a message published to a queue on it is
# consumed; and, the control, a RabbitmqCluster with a broken spec is not
# Ready, and the operator says why. Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once smoke/deploy.sh has the
# operator up in the namespace, watching only it, under restricted pod
# security.
#
# The broker is Red Hat's hi/rabbitmq, pinned in test-pins.env (RABBITMQ_IMAGE),
# named as each RabbitmqCluster's image: it stands in until the factory's own
# RabbitMQ exists (story L.4, SA-10501). Everything is checked against the
# broker the operator made, not only the resource's status: the node answers
# its own ping; the default user the operator generated signs in to the
# broker's HTTP API over the cluster's Service, declares a queue, publishes a
# message to it and consumes it, after which the queue is empty; a wrong
# password is refused. Deleting the RabbitmqCluster removes its pods.
#
# Names carry the run's time: the smoke test runs this file again in the same
# namespace, where the last run's objects may still be going away; and with
# the operator replaced by a stand-in, nothing an earlier run made may look
# Ready. bats runs the cases in this order; each starts from what the last
# left. Every kubectl exec is bounded (scripts/functional-lib.sh).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export RABBITMQ=${RABBITMQ_IMAGE:?RABBITMQ_IMAGE must be set (test-pins.env)}
  export RUN_AS_USER=${TEST_RUN_AS_USER:-}
  run_id=$(date +%s)
  export RMQ=rmq-$run_id BAD=rmq-bad-$run_id CLIENT=rmq-client-$run_id QUEUE=functional-$run_id
  export MESSAGE="hello from run $run_id"
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# The operator puts a finalizer on every RabbitmqCluster, and only it takes it
# off: delete this run's while it still runs, so neither the namespace nor the
# CRD is held after the test (the smoke test replaces the operator next).
teardown_file() {
  kubectl -n "$NS" delete rabbitmqclusters.rabbitmq.com "$RMQ" "$BAD" --ignore-not-found --wait=true --timeout=60s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod "$CLIENT" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

pods() { kubectl -n "$NS" get pods -l "app.kubernetes.io/name=$RMQ" -o name 2>/dev/null | sed 's#^pod/##'; }
no_pods() { [ -z "$(pods)" ]; }
condition() { # <name> <type>: the RabbitmqCluster's condition of that type, as status/reason
  kubectl -n "$NS" get rabbitmqclusters.rabbitmq.com "$1" \
    -o jsonpath="{.status.conditions[?(@.type==\"$2\")].status}/{.status.conditions[?(@.type==\"$2\")].reason}" 2>/dev/null
}
ready() { # <name>: every replica Ready and the cluster's Service has endpoints, by the operator's own conditions
  [ "$(condition "$1" AllReplicasReady)" = True/AllPodsAreReady ] && [ "$(condition "$1" ClusterAvailable | cut -d/ -f1)" = True ]
}
reconcile_failed() { # <name> <reason>: the operator reports it could not reconcile the cluster, for that reason
  [ "$(condition "$1" ReconcileSuccess)" = "False/$2" ]
}
gone() { ! kubectl -n "$NS" get rabbitmqclusters.rabbitmq.com "$1" >/dev/null 2>&1; }

# The pod's user: on kind the test's UID (TEST_RUN_AS_USER), with the
# operator's fsGroup 0. On OpenShift (none given) restricted-v2 admits only
# the namespace's own range, not the operator's fixed 999 and fsGroup 0: the
# first UID and group of that range, from the namespace's annotations.
pod_security() {
  local uid=$RUN_AS_USER group=0 ns
  if [ -z "$uid" ]; then
    ns=$(kubectl get namespace "$NS" -o json) || return 1
    uid=$(jq -r '.metadata.annotations["openshift.io/sa.scc.uid-range"] // "" | split("/")[0]' <<<"$ns")
    group=$(jq -r '.metadata.annotations["openshift.io/sa.scc.supplemental-groups"] // "" | split("/")[0]' <<<"$ns")
    [ -n "$uid" ] && [ -n "$group" ] || {
      echo "no TEST_RUN_AS_USER, and the namespace has no OpenShift UID and group range" >&2
      return 1
    }
  fi
  jq -cn --arg uid "$uid" --arg group "$group" \
    '{ runAsNonRoot: true, runAsUser: ($uid | tonumber), fsGroup: ($group | tonumber), seccompProfile: { type: "RuntimeDefault" } }'
}

apply_cluster() { # <name> [<extra statefulSet spec override, JSON>]
  local security extra=${2:-}
  [ -n "$extra" ] || extra='{}'
  security=$(pod_security) || return 1
  # One node, no volume claim (storage 0: an emptyDir), small, and quick to
  # start and stop: no start-up delay, and not the week the operator gives a
  # pod to drain by default. The override puts the pods under the
  # no-internet policy and the pod user above. Logs to the console only
  # (log.console is the operator's own default): the root filesystem is
  # read-only, and Red Hat's image, unlike upstream's docker-library one,
  # brings no conf.d defaults that turn the log file off.
  jq -n --arg name "$1" --arg image "$RABBITMQ" --argjson sec "$security" --argjson extra "$extra" '{
    apiVersion: "rabbitmq.com/v1beta1", kind: "RabbitmqCluster", metadata: { name: $name },
    spec: {
      image: $image, replicas: 1, delayStartSeconds: 0, terminationGracePeriodSeconds: 10,
      persistence: { storage: "0" },
      rabbitmq: { additionalConfig: "log.file = false" },
      resources: { requests: { cpu: "100m", memory: "512Mi" }, limits: { memory: "1Gi" } },
      override: { statefulSet: { spec: ({
        template: {
          metadata: { labels: { "stakater.com/no-internet": "true" } },
          spec: { securityContext: $sec, containers: [ { name: "rabbitmq" } ] } } } + $extra) } }
    } }' | kubectl -n "$NS" apply -f -
}

# The broker's HTTP API (the management plugin the operator enables), over the
# cluster's Service, from a client pod with curl (UBI minimal, tools.env).
# The default user is in the Secret the operator made and names in the
# status; read here, never printed.
api() { # <user> <password> <method> <path> [<JSON body>]: prints the body (one line of JSON), then the HTTP status
  local body=()
  [ -z "${5:-}" ] || body=(--data "$5")
  bounded 30 kubectl -n "$NS" exec "$CLIENT" -- curl -sS --max-time 20 -u "$1:$2" -X "$3" \
    -H 'content-type: application/json' "${body[@]}" -w '\n%{http_code}' "http://$RMQ:15672$4"
}
api_status() { api "$@" | tail -n 1; } # the HTTP status alone
api_ok() { [ "$(api_status "$@")" = 200 ]; }
default_user() { # <key>: the operator's default user, username or password
  local secret
  secret=$(kubectl -n "$NS" get rabbitmqclusters.rabbitmq.com "$RMQ" -o jsonpath='{.status.defaultUser.secretReference.name}') || return 1
  [ -n "$secret" ] || return 1
  kubectl -n "$NS" get secret "$secret" -o jsonpath="{.data.$1}" | base64 -d
}

@test "control: no RabbitMQ pod before the RabbitmqCluster" {
  run pods
  assert_output ""
}

@test "a RabbitmqCluster becomes Ready on the pinned broker, and its node answers" {
  apply_cluster "$RMQ"
  eventually $((TIMEOUT * 4)) ready "$RMQ"
  run kubectl -n "$NS" get pod "$RMQ-server-0" -o jsonpath='{.spec.containers[?(@.name=="rabbitmq")].image}'
  assert_output "$RABBITMQ"
  run bounded 60 kubectl -n "$NS" exec "$RMQ-server-0" -c rabbitmq -- rabbitmq-diagnostics -q ping
  assert_success
  assert_output --partial "Ping succeeded"
}

@test "a message published to a queue is consumed, as the default user the operator made" {
  client_pod "$NS" "$CLIENT" "$RUN_AS_USER"
  user=$(default_user username)
  pass=$(default_user password)
  [ -n "$user" ]
  [ -n "$pass" ]
  eventually "$TIMEOUT" api_ok "$user" "$pass" GET /api/overview
  run api_status "$user" "$pass" PUT "/api/queues/%2F/$QUEUE" '{"durable":true}'
  assert_success
  assert_output --regexp '^20[14]$'
  run api "$user" "$pass" POST /api/exchanges/%2F/amq.default/publish \
    "$(jq -cn --arg q "$QUEUE" --arg m "$MESSAGE" '{properties: {}, routing_key: $q, payload: $m, payload_encoding: "string"}')"
  assert_success
  assert_output --partial '"routed":true'
  run api "$user" "$pass" POST "/api/queues/%2F/$QUEUE/get" '{"count":1,"ackmode":"ack_requeue_false","encoding":"auto"}'
  assert_success
  assert_output --partial "\"payload\":\"$MESSAGE\""
  # Consumed: it is not there to be taken again.
  run api "$user" "$pass" POST "/api/queues/%2F/$QUEUE/get" '{"count":1,"ackmode":"ack_requeue_false","encoding":"auto"}'
  assert_success
  assert_line --index 0 '[]'
}

@test "control: a wrong password is refused" {
  user=$(default_user username)
  [ -n "$user" ]
  run api_status "$user" not-the-password GET /api/overview
  assert_output 401
}

@test "control: a RabbitmqCluster with a broken spec is not Ready, and the operator says why" {
  # A StatefulSet selector that does not match the pods' labels: the operator
  # refuses to build it (ReconcileSuccess False, InvalidStatefulSetSelectorOverride).
  # A stand-in reports nothing.
  apply_cluster "$BAD" '{"selector":{"matchLabels":{"app.kubernetes.io/name":"not-this-cluster"}}}'
  eventually "$TIMEOUT" reconcile_failed "$BAD" InvalidStatefulSetSelectorOverride
  # And it stays so: no StatefulSet, never Ready, while the operator keeps
  # reconciling it.
  sleep 15
  run kubectl -n "$NS" get statefulset "$BAD-server"
  assert_failure
  run ready "$BAD"
  assert_failure
  kubectl -n "$NS" delete rabbitmqclusters.rabbitmq.com "$BAD" --wait=false
  eventually "$TIMEOUT" gone "$BAD"
}

@test "deleting the RabbitmqCluster removes its pods" {
  kubectl -n "$NS" delete pod "$CLIENT" --wait=false
  kubectl -n "$NS" delete rabbitmqclusters.rabbitmq.com "$RMQ" --wait=false
  eventually "$TIMEOUT" gone "$RMQ"
  eventually "$TIMEOUT" no_pods
}
