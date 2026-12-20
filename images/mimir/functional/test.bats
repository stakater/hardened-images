#!/usr/bin/env bats
# Functional test for Mimir (ADR-010), in bats (story T.2). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# smoke/deploy.sh has it up as pod "mimir" behind Service "mimir", with
# -target=all (every component in one process) and filesystem storage.
#
# Proves Mimir does its jobs:
#   - it takes samples written with OTLP (/otlp/v1/metrics) and answers PromQL
#     over them (/prometheus/api/v1/query): the values, a sum and a count;
#   - it takes Prometheus remote write (/api/v1/push) from a real Prometheus
#     (our own, PROMETHEUS_IMAGE in tools.env), which scrapes Mimir and
#     writes what it scraped to it;
#   - it lists the label values it has indexed;
#   - what it stored survives a clean restart, and survives being killed (its
#     write-ahead log is replayed).
# Control: a query for a series never written returns nothing, so the
# samples found for the run are not just "every query returns something".
#
# Requests go from a client pod (UBI minimal, with curl): a write needs a
# Content-Type header, which kubectl's API proxy does not send. Every series
# carries the run's number, so a second run in the same namespace writes and
# finds its own samples (scripts/smoke-test.sh runs the test twice), and a run
# on the do-nothing stand-in cannot pass on what an earlier run left.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=r$(date +%s)$RANDOM
  # The time the run's samples are stamped with, and queried at: a query at
  # that time finds them however long the test takes.
  AT=$(date +%s)
  export RUN AT CLIENT=mimir-client PROM=mimir-prometheus
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}"
}

teardown_file() {
  kubectl -n "$NS" delete pod "$CLIENT" "$PROM" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "$PROM" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

URL=http://mimir:8080
# otlp <metric> <time, seconds> <shard=value>...: write one gauge sample per
# shard, labelled with the run, stamped at that time; prints the HTTP status.
otlp() {
  local metric=$1 at=$2
  shift 2
  jq -cn --arg metric "$metric" --arg t "${at}000000000" --arg run "$RUN" '{resourceMetrics: [{
      resource: {attributes: [{key: "service.name", value: {stringValue: "functional"}}]},
      scopeMetrics: [{metrics: [{name: $metric, gauge: {dataPoints: [$ARGS.positional[] | split("=") |
        {asDouble: (.[1] | tonumber), timeUnixNano: $t, attributes: [
          {key: "run", value: {stringValue: $run}}, {key: "shard", value: {stringValue: .[0]}}]}]}}]}]}]}' --args "$@" |
    kubectl -n "$NS" exec -i "$CLIENT" -c client -- curl -s -m 10 -o /dev/null -w '%{http_code}' \
      -H 'Content-Type: application/json' --data-binary @- "$URL/otlp/v1/metrics"
}
# get <path> [curl -G argument...]: GET a Mimir API path from the client pod.
get() {
  local path=$1
  shift
  kubectl -n "$NS" exec "$CLIENT" -c client -- curl -sf -m 10 -G "$URL$path" "$@"
}
# value <PromQL> [time]: the values of an instant query (at the run's time,
# or the time given), one per line, ordered by shard.
value() {
  get /prometheus/api/v1/query --data-urlencode "query=$1" --data-urlencode "time=${2:-$AT}" |
    jq -r '.data.result | sort_by(.metric.shard) | .[].value[1]'
}
run_values_are() { [ "$(value "factory_functional_samples{run=\"$RUN\"}" | tr '\n' '|')" = "$1" ]; }
# restart <extra arguments for kubectl delete>: remove the pod and make it
# again from its own definition; its data directory is a volume that outlives
# it (smoke/deploy.sh).
restart() {
  restart_pod "$NS" mimir $((TIMEOUT * 3)) "$1" || {
    kubectl -n "$NS" logs mimir -c mimir --tail=15 >&2 || true
    return 1
  }
}

@test "control: a query for a series never written returns nothing" {
  run get /ready
  assert_success
  run value "factory_functional_samples{run=\"never-$RUN\"}"
  assert_success
  assert_output ""
  run value "factory_functional_samples{run=\"$RUN\"}"
  assert_success
  assert_output ""
}

@test "it takes samples written with OTLP and answers a PromQL query for them" {
  run otlp factory_functional_samples "$AT" a=40 b=2
  assert_output 200
  eventually "$TIMEOUT" run_values_are "40|2|" ||
    fail "the query factory_functional_samples{run=\"$RUN\"} did not return 40 and 2: $(value "factory_functional_samples{run=\"$RUN\"}" | tr '\n' '|')"
}

@test "PromQL: a sum and a count over what it stored" {
  run value "sum(factory_functional_samples{run=\"$RUN\"})"
  assert_success
  assert_output 42
  run value "count(factory_functional_samples{run=\"$RUN\"})"
  assert_success
  assert_output 2
}

@test "it takes Prometheus remote write: what our Prometheus scraped is queryable in Mimir" {
  # Prometheus scrapes Mimir's own metrics and writes them to Mimir, every
  # series labelled with the run (an external label).
  kubectl -n "$NS" delete pod "$PROM" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: ConfigMap
metadata:
  name: $PROM
data:
  prometheus.yml: |
    global:
      scrape_interval: 5s
      external_labels:
        run: $RUN
    scrape_configs:
      - job_name: mimir
        static_configs:
          - targets: ["mimir:8080"]
    remote_write:
      - url: $URL/api/v1/push
        queue_config:
          batch_send_deadline: 2s
YAML
  jq -n --arg name "$PROM" --arg image "${PROMETHEUS_IMAGE:?PROMETHEUS_IMAGE must be set (tools.env)}" \
    --arg uid "${TEST_RUN_AS_USER:-}" '{
    apiVersion: "v1", kind: "Pod", metadata: { name: $name },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      containers: [ {
        name: "prometheus", image: $image, imagePullPolicy: "IfNotPresent",
        args: [ "--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus" ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { httpGet: { path: "/-/ready", port: 9090 }, periodSeconds: 3, failureThreshold: 60 },
        volumeMounts: [ { name: "config", mountPath: "/etc/prometheus", readOnly: true }, { name: "data", mountPath: "/prometheus" } ]
      } ],
      volumes: [ { name: "config", configMap: { name: $name } }, { name: "data", emptyDir: {} } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null
  kubectl -n "$NS" wait --for=condition=Ready "pod/$PROM" --timeout=120s >/dev/null ||
    fail "our Prometheus did not become Ready: $(kubectl -n "$NS" logs "$PROM" -c prometheus --tail=10 2>&1)"
  up_is_1() { [ "$(value "up{job=\"mimir\",run=\"$RUN\"}" "$(date +%s)")" = 1 ]; }
  eventually "$TIMEOUT" up_is_1 ||
    fail "Mimir has no up{job=\"mimir\",run=\"$RUN\"} = 1 from Prometheus's remote write; Prometheus said: $(kubectl -n "$NS" logs "$PROM" -c prometheus --tail=10 2>&1)"
  kubectl -n "$NS" delete pod "$PROM" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

@test "it lists the label values it indexed" {
  run get /prometheus/api/v1/label/run/values --data-urlencode "start=$((AT - 3600))"
  assert_success
  run jq -r --arg run "$RUN" '.data | index($run) != null' <<<"$output"
  assert_output true
}

# Persistence (ADR-010 layer 3): what it stored survives a restart, and
# survives being killed.
@test "what it stored before a clean stop is still there after it starts again" {
  restart "" || fail "Mimir did not come back after being stopped"
  eventually "$TIMEOUT" run_values_are "40|2|" ||
    fail "after a restart, factory_functional_samples{run=\"$RUN\"} returned: $(value "factory_functional_samples{run=\"$RUN\"}" | tr '\n' '|')"
}

@test "what it stored survives being killed: it replays its write-ahead log" {
  run otlp factory_functional_samples "$AT" c=7
  assert_output 200
  eventually "$TIMEOUT" run_values_are "40|2|7|" ||
    fail "the sample written before the kill was not stored"
  restart "--grace-period=0 --force" || fail "Mimir did not come back after being killed"
  eventually "$TIMEOUT" run_values_are "40|2|7|" ||
    fail "after being killed, factory_functional_samples{run=\"$RUN\"} returned: $(value "factory_functional_samples{run=\"$RUN\"}" | tr '\n' '|')"
}
