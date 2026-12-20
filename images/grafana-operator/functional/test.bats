#!/usr/bin/env bats
# Functional test for grafana-operator (ADR-010). smoke/deploy.sh has the
# operator running in the test namespace, watching it, with
# RELATED_IMAGE_GRAFANA set to Grafana pinned by digest (GRAFANA_IMAGE).
#
# Proves the operator's two main jobs:
#   - it runs a Grafana from a Grafana resource: a Deployment of the pinned
#     image, a Service, generated admin credentials, and a Grafana that answers;
#   - it keeps a folder and a dashboard, declared as resources, in that
#     Grafana: they appear through Grafana's own API, the dashboard in the
#     folder.
# Control: a dashboard whose instanceSelector matches no Grafana never
# appears, although the operator has reconciled the one beside it.
#
# Every name carries the run's number, so a second run on the same operator
# makes new objects (scripts/smoke-test.sh runs the test twice), and a run on
# the do-nothing stand-in cannot pass on what an earlier run left: no
# operator, no new Grafana. teardown_file deletes the run's objects.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN G="g-$RUN"
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" grafana-client "${TEST_RUN_AS_USER:-}"
}

teardown_file() {
  kubectl -n "$NS" delete grafanadashboards.grafana.integreatly.org,grafanafolders.grafana.integreatly.org \
    -l "smoke-run=$RUN" --wait=false >/dev/null 2>&1 || true
  # Wait for the run's Grafana to go, so the next run (the smoke test runs
  # this twice) does not start its own beside one still shutting down
  # (SA-10459).
  kubectl -n "$NS" delete grafanas.grafana.integreatly.org "$G" --wait=true --timeout=120s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod grafana-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

# api <path>: GET a path of the run's Grafana, as its admin, from the client pod
api() {
  local user pass
  user=$(kubectl -n "$NS" get secret "$G-admin-credentials" -o jsonpath='{.data.GF_SECURITY_ADMIN_USER}' | base64 -d)
  pass=$(kubectl -n "$NS" get secret "$G-admin-credentials" -o jsonpath='{.data.GF_SECURITY_ADMIN_PASSWORD}' | base64 -d)
  kubectl -n "$NS" exec grafana-client -- curl -sf -m 10 -u "$user:$pass" "http://$G-service:3000$1"
}
grafana_ready() {
  [ "$(kubectl -n "$NS" get grafanas.grafana.integreatly.org "$G" -o jsonpath='{.status.stage}/{.status.stageStatus}' 2>/dev/null)" = complete/success ]
}
# grafana_ready_nudged: grafana_ready, and while it is not, once every 30 s a
# changed annotation on the Grafana resource, which makes the operator look
# again. SA-10459: when Grafana is slow to start (SQLite lock retries), the
# operator's first calls fail and it backs off; Grafana came up, its pod was
# Ready, but the operator had not looked again before the test's deadline.
# The test still needs the operator's own "complete/success" and Grafana's
# API to answer; the nudge only stops a stale back-off from hiding it.
grafana_ready_nudged() {
  grafana_ready && return 0
  local now
  now=$(date +%s)
  if [ $((now - ${LAST_NUDGE:-0})) -ge 30 ]; then
    LAST_NUDGE=$now
    kubectl -n "$NS" annotate --overwrite grafanas.grafana.integreatly.org "$G" "smoke-nudge=$now" >/dev/null 2>&1 || true
  fi
  return 1
}
# titles <query>: the titles Grafana's search finds for a query
titles() { api "/api/search?query=$1" | jq -r '.[].title'; }
has_title() { titles "$1" | grep -qx "$2"; }

@test "the operator runs a Grafana from a Grafana resource: the pinned image, a Service, admin credentials, and it answers" {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: grafana.integreatly.org/v1beta1
kind: Grafana
metadata:
  name: $G
  labels:
    smoke-run: "$RUN"
spec:
  config:
    log:
      mode: console
    analytics:
      reporting_enabled: "false"
      check_for_updates: "false"
    # SQLite's write-ahead log: fewer "database is locked" retries while
    # Grafana migrates its database at start (SA-10459).
    database:
      wal: "true"
YAML
  eventually 300 grafana_ready_nudged ||
    fail "the Grafana resource did not become ready: $(kubectl -n "$NS" get grafanas.grafana.integreatly.org "$G" -o jsonpath='{.status}' 2>&1)"
  run kubectl -n "$NS" get deployment "$G-deployment" -o jsonpath='{.spec.template.spec.containers[0].image}'
  assert_success
  assert_output "${GRAFANA_IMAGE:?GRAFANA_IMAGE must be set (tools.env)}"
  run kubectl -n "$NS" get service "$G-service"
  assert_success
  run api /api/health
  assert_success
  assert_output --partial '"database": "ok"'
}

@test "a folder and a dashboard declared as resources appear in that Grafana, the dashboard in the folder" {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: grafana.integreatly.org/v1beta1
kind: GrafanaFolder
metadata:
  name: folder-$RUN
  labels:
    smoke-run: "$RUN"
spec:
  title: Smoke folder $RUN
  instanceSelector:
    matchLabels:
      smoke-run: "$RUN"
---
apiVersion: grafana.integreatly.org/v1beta1
kind: GrafanaDashboard
metadata:
  name: dashboard-$RUN
  labels:
    smoke-run: "$RUN"
spec:
  folderRef: folder-$RUN
  instanceSelector:
    matchLabels:
      smoke-run: "$RUN"
  json: |
    {"title": "Smoke dashboard $RUN", "uid": "smoke-$RUN", "panels": [], "schemaVersion": 39}
YAML
  eventually 180 has_title "Smoke%20dashboard%20$RUN" "Smoke dashboard $RUN" ||
    fail "the dashboard did not appear in Grafana. Its status: $(kubectl -n "$NS" get grafanadashboards.grafana.integreatly.org "dashboard-$RUN" -o jsonpath='{.status}' 2>&1)"
  run api "/api/dashboards/uid/smoke-$RUN"
  assert_success
  run jq -r '.meta.folderTitle' <<<"$output"
  assert_output "Smoke folder $RUN"
}

@test "control: a dashboard for no Grafana never appears, while the one beside it does" {
  kubectl -n "$NS" apply -f - >/dev/null <<YAML
apiVersion: grafana.integreatly.org/v1beta1
kind: GrafanaDashboard
metadata:
  name: control-$RUN
  labels:
    smoke-run: "$RUN"
spec:
  instanceSelector:
    matchLabels:
      smoke-run: "no-such-grafana"
  json: |
    {"title": "Control dashboard $RUN", "uid": "control-$RUN", "panels": []}
---
apiVersion: grafana.integreatly.org/v1beta1
kind: GrafanaDashboard
metadata:
  name: beside-$RUN
  labels:
    smoke-run: "$RUN"
spec:
  instanceSelector:
    matchLabels:
      smoke-run: "$RUN"
  json: |
    {"title": "Beside dashboard $RUN", "uid": "beside-$RUN", "panels": []}
YAML
  # The one beside it appears: the operator has reconciled this batch.
  eventually 180 has_title "Beside%20dashboard%20$RUN" "Beside dashboard $RUN" ||
    fail "the dashboard beside the control did not appear, so the control proves nothing"
  run titles "Control%20dashboard%20$RUN"
  assert_success
  refute_output --partial "Control dashboard $RUN"
}
