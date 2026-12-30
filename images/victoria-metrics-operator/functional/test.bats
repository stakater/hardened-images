#!/usr/bin/env bats
# Functional test for the VictoriaMetrics operator (ADR-010), as SA-10934 asks:
# given a VMSingle, the operator makes the workload and it becomes Ready; data
# written to it can be queried back; and, the controls, an invalid VMSingle is
# refused or never becomes operational. Run by scripts/smoke-test.sh, through
# functional/test.sh and scripts/bats.sh, once smoke/deploy.sh has the operator
# up in the namespace, watching it only, under restricted pod security.
#
# The server is the factory's own VictoriaMetrics, pinned in test-pins.env
# (VICTORIA_METRICS_IMAGE), set as the VMSingle's image. Its pods carry the
# no-internet label and init container, and restricted pod security (the
# arbitrary UID in group 0 where the cluster does not assign one). The data is
# checked in the server, over the Service the operator made, from a client pod
# (writes are POSTs); every kubectl exec has a deadline (bounded).
#
# Names carry the run's time: the smoke test runs this file again in the same
# namespace, and with the operator replaced by a stand-in nothing an earlier
# run made may look operational. bats runs the cases in this order; each
# starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export VM=${VICTORIA_METRICS_IMAGE:?VICTORIA_METRICS_IMAGE must be set (test-pins.env)}
  export RUN_AS_USER=${TEST_RUN_AS_USER:-}
  export INIT=${TEST_NO_INTERNET_INIT:-}
  run_id=$(date +%s)
  export VMS=vm-$run_id BAD=bad-$run_id CLIENT=vmop-client
  export A=$((RANDOM + 1000)) TS=$(($(date +%s) - 120))
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" "$CLIENT" "$RUN_AS_USER"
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

# vmsingle <name> [extraArgs JSON]: the VMSingle, on the pinned server.
vmsingle() {
  local name=${VM%%@*} extra=${2:-} init='[]'
  [ -n "$extra" ] || extra='{}'
  [ -z "$INIT" ] || init="[$INIT]"
  jq -n --arg n "$1" --arg repo "${name%:*}" --arg tag "${name##*:}@${VM#*@}" --arg uid "$RUN_AS_USER" \
    --argjson init "$init" --argjson extra "$extra" '{
    apiVersion: "operator.victoriametrics.com/v1beta1", kind: "VMSingle", metadata: { name: $n },
    spec: ({
      image: { repository: $repo, tag: $tag, pullPolicy: "IfNotPresent" },
      retentionPeriod: "1",
      resources: { requests: { cpu: "50m", memory: "128Mi" }, limits: { memory: "512Mi" } },
      podMetadata: { labels: { "stakater.com/no-internet": "true" } },
      initContainers: $init,
      securityContext: ({ runAsNonRoot: true, seccompProfile: { type: "RuntimeDefault" },
          allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber), runAsGroup: 0, fsGroup: 0 } end))
    } + (if $extra == {} then {} else { extraArgs: $extra } end)) }'
}
status() { kubectl -n "$NS" get vmsingle "$1" -o jsonpath='{.status.updateStatus}' 2>/dev/null; }
is_status() { [ "$(status "$1")" = "$2" ]; }
deployment_ready() {
  [ "$(kubectl -n "$NS" get deployment "vmsingle-$1" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" = 1 ]
}
no_deployment() { ! kubectl -n "$NS" get deployment "vmsingle-$1" >/dev/null 2>&1; }
gone() { ! kubectl -n "$NS" get vmsingle "$1" >/dev/null 2>&1; }
args() { kubectl -n "$NS" get deployment "vmsingle-$VMS" -o json | jq -r '.spec.template.spec.containers[] | select(.name == "vmsingle") | .args[]'; }
has_arg() { args | grep -qx -- "$1"; }
base() {
  local port
  port=$(kubectl -n "$NS" get service "vmsingle-$VMS" -o jsonpath='{.spec.ports[?(@.name=="http")].port}') || return 1
  echo "http://vmsingle-$VMS.$NS.svc:$port"
}
curl_() { bounded 30 kubectl -n "$NS" exec "$CLIENT" -- curl -s -m 10 "$@"; }
http() { curl_ -o /dev/null -w '%{http_code}' "$@" || echo "no answer"; }
# query <PromQL>: the instant query's result at the time the sample was
# written, as "<labels> <value>" lines. Fails unless the API says success.
query() {
  local out
  out=$(curl_ -G "$(base)/api/v1/query" --data-urlencode "query=$1" --data-urlencode "time=$TS") || return 1
  jq -e '.status == "success"' >/dev/null <<<"$out" || { echo "$out"; return 1; }
  jq -r '.data.result[] | "\(.metric | del(.__name__) | to_entries | map("\(.key)=\(.value)") | join(",")) \(.value[1])"' <<<"$out"
}
healthy() { [ "$(http "$(base)/health")" = 200 ]; }
apply_malformed() {
  vmsingle "malformed-$VMS" | jq '.spec.retentionPeriod = "one month"' | kubectl -n "$NS" apply -f - 2>&1
}
reads_back() { [ "$(query "functional_operator_value{run=\"$VMS\"}")" = "run=$VMS $A" ]; }

@test "control: the API server refuses a VMSingle whose retentionPeriod does not parse" {
  run apply_malformed
  assert_failure
  assert_output --partial "retentionPeriod"
}

@test "control: no VictoriaMetrics workload before the VMSingle" {
  run no_deployment "$VMS"
  assert_success
}

@test "a VMSingle becomes operational, its Deployment runs the pinned VictoriaMetrics, and its pod is Ready" {
  vmsingle "$VMS" | kubectl -n "$NS" apply -f -
  eventually $((TIMEOUT * 3)) is_status "$VMS" operational
  run kubectl -n "$NS" get deployment "vmsingle-$VMS" -o jsonpath='{.spec.template.spec.containers[?(@.name=="vmsingle")].image}'
  assert_output "$VM"
  eventually "$TIMEOUT" deployment_ready "$VMS"
  run kubectl -n "$NS" get pods -l "app.kubernetes.io/instance=$VMS" -o jsonpath='{.items[0].metadata.labels.stakater\.com/no-internet}'
  assert_output true
}

@test "samples written through the VMSingle's Service are read back by PromQL with the value written" {
  eventually "$TIMEOUT" healthy
  run http --data-binary "functional_operator_value{run=\"$VMS\"} $A ${TS}000" "$(base)/api/v1/import/prometheus"
  assert_output 204
  run http -X POST "$(base)/internal/force_flush"
  assert_output 200
  eventually 30 reads_back
  run query "functional_operator_value{run=\"$VMS\"}"
  assert_success
  assert_output "run=$VMS $A"
  # Control: a series never written is not found.
  run query "functional_operator_never_written{run=\"$VMS\"}"
  assert_success
  assert_output ""
}

@test "the operator carries a change to the VMSingle into its Deployment" {
  run has_arg "-retentionPeriod=1"
  assert_success
  kubectl -n "$NS" patch vmsingle "$VMS" --type=merge -p '{"spec":{"retentionPeriod":"2d"}}'
  eventually $((TIMEOUT * 2)) has_arg "-retentionPeriod=2d"
  eventually $((TIMEOUT * 3)) is_status "$VMS" operational
}

@test "the operator makes a deleted Deployment again" {
  kubectl -n "$NS" delete deployment "vmsingle-$VMS" --wait=true --timeout=60s
  eventually $((TIMEOUT * 2)) deployment_ready "$VMS"
  run has_arg "-retentionPeriod=2d"
  assert_success
}

@test "control: a paused VMSingle is left alone" {
  kubectl -n "$NS" patch vmsingle "$VMS" --type=merge -p '{"spec":{"paused":true}}'
  eventually "$TIMEOUT" is_status "$VMS" paused
  kubectl -n "$NS" patch vmsingle "$VMS" --type=merge -p '{"spec":{"retentionPeriod":"3d"}}'
  sleep 20
  run has_arg "-retentionPeriod=3d"
  assert_failure
  run has_arg "-retentionPeriod=2d"
  assert_success
}

@test "control: a VMSingle whose server cannot start never becomes operational" {
  # VictoriaMetrics refuses a flag it does not know and exits; the operator
  # waits for the rollout, and reports the VMSingle failed. A stand-in
  # reports nothing.
  vmsingle "$BAD" '{"functional.noSuchFlag":"1"}' | kubectl -n "$NS" apply -f -
  eventually $((TIMEOUT * 4)) is_status "$BAD" failed
  run deployment_ready "$BAD"
  assert_failure
  run is_status "$BAD" operational
  assert_failure
}

@test "deleting the VMSingles removes them and their Deployments" {
  # The operator may still be waiting for the failed VMSingle's rollout
  # (VM_APPREADYTIMEOUT, 80s by default) before it handles the deletion.
  kubectl -n "$NS" delete vmsingle "$VMS" "$BAD" --ignore-not-found --wait=false
  eventually $((TIMEOUT * 2)) gone "$VMS"
  eventually $((TIMEOUT * 2)) gone "$BAD"
  eventually "$TIMEOUT" no_deployment "$VMS"
  eventually "$TIMEOUT" no_deployment "$BAD"
}
