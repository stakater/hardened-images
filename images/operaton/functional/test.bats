#!/usr/bin/env bats
# Functional test for Operaton (ADR-010), in bats (story T.2). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# the image is up as pod "smoke" (Operaton Run as ./operaton.sh starts it, on
# its default H2 database).
#
# Proves its main jobs through the REST API (/engine-rest), from a client pod
# in the same namespace (a multipart deployment and JSON posts, which
# kubectl's proxy cannot make):
#   - a BPMN process is deployed, started, waits at its user task, and the
#     completed task's variable decides, through an exclusive gateway, which
#     end event the instance finishes in (history);
#   - a DMN decision table is deployed and evaluated, a different rule for
#     each input.
# Controls: starting a process key that was never deployed is refused (404),
# and the instance does not finish before its task is completed.
# Each run deploys again (a new version) and uses its own business key, so a
# second run on the same pod passes too. bats runs the cases in this order;
# each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export CLIENT=operaton-client
  export RUN="functional-$(date +%s)-$RANDOM"
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}"
  BASE="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):8080/engine-rest"
  export BASE
  export STATE="$BATS_FILE_TMPDIR"
}

teardown_file() {
  kubectl -n "$NS" delete pod "$CLIENT" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# curl in the client pod; stdin is passed on (a file to upload).
curl_() { kubectl -n "$NS" exec -i "$CLIENT" -c client -- curl -s -m 30 "$@"; }
# A JSON request: <method> <path> [body]. Prints the body, then the status on
# its own last line.
api() {
  local body=${3:-}
  if [ -n "$body" ]; then
    curl_ -X "$1" -H 'Content-Type: application/json' -d "$body" -w '\n%{http_code}' "$BASE$2" </dev/null
  else
    curl_ -X "$1" -w '\n%{http_code}' "$BASE$2" </dev/null
  fi
}
status() { tail -n 1 <<<"$1"; }
json() { sed '$d' <<<"$1"; }
# deploy <file name>: the file on stdin, as one deployment.
deploy() {
  curl_ -w '\n%{http_code}' -F "deployment-name=$RUN" -F 'deploy-changed-only=false' \
    -F "data=@-;filename=$1" "$BASE/deployment/create"
}

bpmn() {
  cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<definitions xmlns="http://www.omg.org/spec/BPMN/20100524/MODEL" xmlns:operaton="http://operaton.org/schema/1.0/bpmn"
             xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" id="functional" targetNamespace="http://stakater.com/functional">
  <process id="functional-approval" name="Functional approval" isExecutable="true" operaton:historyTimeToLive="P1D">
    <startEvent id="start" />
    <sequenceFlow id="toApprove" sourceRef="start" targetRef="approve" />
    <userTask id="approve" name="Approve the request" />
    <sequenceFlow id="toDecide" sourceRef="approve" targetRef="decide" />
    <exclusiveGateway id="decide" />
    <sequenceFlow id="toApproved" sourceRef="decide" targetRef="approved">
      <conditionExpression xsi:type="tFormalExpression">${approved}</conditionExpression>
    </sequenceFlow>
    <sequenceFlow id="toRejected" sourceRef="decide" targetRef="rejected">
      <conditionExpression xsi:type="tFormalExpression">${!approved}</conditionExpression>
    </sequenceFlow>
    <endEvent id="approved" />
    <endEvent id="rejected" />
  </process>
</definitions>
EOF
}

dmn() {
  cat <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<definitions xmlns="https://www.omg.org/spec/DMN/20191111/MODEL/" xmlns:operaton="http://operaton.org/schema/1.0/dmn"
             id="functional-decisions" name="Functional decisions" namespace="http://stakater.com/functional">
  <decision id="functional-size" name="Order size" operaton:historyTimeToLive="P1D">
    <decisionTable id="table" hitPolicy="UNIQUE">
      <input id="amountInput" label="Amount">
        <inputExpression id="amountExpression" typeRef="integer"><text>amount</text></inputExpression>
      </input>
      <output id="sizeOutput" name="size" typeRef="string" />
      <rule id="small">
        <inputEntry id="smallEntry"><text>&lt; 1000</text></inputEntry>
        <outputEntry id="smallOutput"><text>"small"</text></outputEntry>
      </rule>
      <rule id="large">
        <inputEntry id="largeEntry"><text>&gt;= 1000</text></inputEntry>
        <outputEntry id="largeOutput"><text>"large"</text></outputEntry>
      </rule>
    </decisionTable>
  </decision>
</definitions>
EOF
}

# start <approved true|false>: starts an instance, prints its id.
start() {
  local out
  out=$(api POST /process-definition/key/functional-approval/start "{\"businessKey\": \"$RUN-$1\"}")
  [ "$(status "$out")" = 200 ] || return 1
  json "$out" | jq -er .id
}

@test "control: a process key that was never deployed cannot be started (404)" {
  run status "$(api POST /process-definition/key/never-deployed-$RUN/start '{}')"
  assert_output 404
}

@test "a BPMN process is deployed" {
  out=$(bpmn | deploy functional.bpmn)
  assert_equal "$(status "$out")" 200
  run jq -r '.deployedProcessDefinitions | map(.key) | .[]' <<<"$(json "$out")"
  assert_output functional-approval
}

@test "an instance waits at its user task, and does not finish before the task is done" {
  id=$(start false)
  echo "$id" >"$STATE/rejected"
  out=$(api GET "/task?processInstanceId=$id")
  assert_equal "$(status "$out")" 200
  run jq -r 'map(.taskDefinitionKey) | .[]' <<<"$(json "$out")"
  assert_output approve
  run jq -r .state <<<"$(json "$(api GET "/history/process-instance/$id")")"
  assert_output ACTIVE
}

@test "completing the task with approved=false ends the instance in 'rejected'" {
  id=$(cat "$STATE/rejected")
  task=$(json "$(api GET "/task?processInstanceId=$id")" | jq -er '.[0].id')
  run status "$(api POST "/task/$task/complete" '{"variables": {"approved": {"value": false, "type": "Boolean"}}}')"
  assert_output 204
  run jq -r .state <<<"$(json "$(api GET "/history/process-instance/$id")")"
  assert_output COMPLETED
  run jq -r 'map(.activityId) | .[]' <<<"$(json "$(api GET "/history/activity-instance?processInstanceId=$id&activityType=noneEndEvent")")"
  assert_output rejected
}

@test "an instance approved at its task ends in 'approved'" {
  id=$(start true)
  task=$(json "$(api GET "/task?processInstanceId=$id")" | jq -er '.[0].id')
  run status "$(api POST "/task/$task/complete" '{"variables": {"approved": {"value": true, "type": "Boolean"}}}')"
  assert_output 204
  run jq -r .state <<<"$(json "$(api GET "/history/process-instance/$id")")"
  assert_output COMPLETED
  run jq -r 'map(.activityId) | .[]' <<<"$(json "$(api GET "/history/activity-instance?processInstanceId=$id&activityType=noneEndEvent")")"
  assert_output approved
}

@test "a DMN decision table is deployed and evaluated, one rule per input" {
  out=$(dmn | deploy functional.dmn)
  assert_equal "$(status "$out")" 200
  run jq -r '.deployedDecisionDefinitions | map(.key) | .[]' <<<"$(json "$out")"
  assert_output functional-size
  for pair in 50:small 5000:large; do
    out=$(api POST /decision-definition/key/functional-size/evaluate "{\"variables\": {\"amount\": {\"value\": ${pair%%:*}, \"type\": \"Integer\"}}}")
    assert_equal "$(status "$out")" 200
    assert_equal "$(json "$out" | jq -r '.[0].size.value')" "${pair##*:}"
  done
}
