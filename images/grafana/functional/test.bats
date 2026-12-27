#!/usr/bin/env bats
# Functional test for Grafana (ADR-010), in bats (story T.2). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, once
# the smoke pod is up: Grafana with its admin password set for this throwaway
# pod, and, provisioned from files (image.yaml smoke.files), a Prometheus data
# source at http://prometheus:9090, one at http://nowhere:9090 (a Service that
# does not exist), and a dashboard.
#
# Proves Grafana's main jobs:
#   - it answers /api/health with its database up and the pinned version;
#   - it serves its web UI, built into this image: the page, and a script the
#     page loads; control: an API path answers as the API (JSON);
#   - its HTTP API answers the admin, and refuses a wrong password and no
#     password;
#   - the provisioned dashboard is served, as provisioned, and found by
#     search; control: a dashboard that was not provisioned is not found;
#   - the provisioned Prometheus data source passes its health check and
#     answers a PromQL query, against our own Prometheus (PROMETHEUS_IMAGE,
#     tools.env) that this test starts in the namespace behind Service
#     "prometheus"; control: the data source pointing nowhere fails its
#     health check and its query.
# The test changes nothing in Grafana, so it can run again on the same pod
# (scripts/smoke-test.sh runs it twice), and it fails on the do-nothing
# stand-in, which answers nothing.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  export CLIENT=grafana-client PROM=prometheus
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}" ||
    { echo "the client pod did not become Ready" >&2; return 1; }
  BASE="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):3000"
  export BASE
  start_prometheus || return 1
}

teardown_file() {
  kubectl -n "$NS" delete pod "$CLIENT" "$PROM" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  kubectl -n "$NS" delete service,configmap "$PROM" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
}

# Our own Prometheus, scraping itself, behind Service "prometheus": what the
# provisioned data source points at. One left by an earlier run is replaced.
start_prometheus() {
  kubectl -n "$NS" delete pod "$PROM" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || return 1
  kubectl -n "$NS" apply -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: ConfigMap
metadata:
  name: $PROM
data:
  prometheus.yml: |
    global:
      scrape_interval: 5s
    scrape_configs:
      - job_name: prometheus
        static_configs:
          - targets: ["localhost:9090"]
---
apiVersion: v1
kind: Service
metadata:
  name: $PROM
spec:
  selector: { app.kubernetes.io/name: grafana-functional-prometheus }
  ports:
    - port: 9090
      targetPort: 9090
YAML
  jq -n --arg name "$PROM" --arg image "${PROMETHEUS_IMAGE:?PROMETHEUS_IMAGE must be set (tools.env)}" \
    --arg uid "${TEST_RUN_AS_USER:-}" '{
    apiVersion: "v1", kind: "Pod",
    metadata: { name: $name, labels: { "app.kubernetes.io/name": "grafana-functional-prometheus" } },
    spec: {
      restartPolicy: "Never", automountServiceAccountToken: false,
      securityContext: ({ runAsNonRoot: true, runAsGroup: 0, seccompProfile: { type: "RuntimeDefault" } }
        + (if $uid == "" then {} else { runAsUser: ($uid | tonumber) } end)),
      containers: [ {
        name: "prometheus", image: $image, imagePullPolicy: "IfNotPresent",
        args: [ "--config.file=/etc/prometheus/prometheus.yml", "--storage.tsdb.path=/prometheus" ],
        ports: [ { containerPort: 9090 } ],
        securityContext: { allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: { drop: ["ALL"] } },
        readinessProbe: { httpGet: { path: "/-/ready", port: 9090 }, periodSeconds: 3, failureThreshold: 60 },
        volumeMounts: [ { name: "config", mountPath: "/etc/prometheus", readOnly: true }, { name: "data", mountPath: "/prometheus" } ]
      } ],
      volumes: [ { name: "config", configMap: { name: $name } }, { name: "data", emptyDir: {} } ]
    } }' | kubectl -n "$NS" apply -f - >/dev/null || return 1
  kubectl -n "$NS" wait --for=condition=Ready "pod/$PROM" --timeout=120s >/dev/null || {
    echo "our Prometheus did not become Ready: $(kubectl -n "$NS" logs "$PROM" --tail=10 2>&1)" >&2
    return 1
  }
}

# The admin password the smoke test starts Grafana with (image.yaml smoke.env).
ADMIN=admin:smoke-admin
# req <user:password or ""> <method> <path> [JSON body]: the response body,
# then a line with the HTTP status
req() {
  local auth=$1 method=$2 path=$3 body=${4:-}
  kubectl -n "$NS" exec "$CLIENT" -- curl -s -m 20 ${auth:+-u "$auth"} -X "$method" \
    -H 'Content-Type: application/json' ${body:+--data "$body"} -w '\n%{http_code}' "$BASE$path"
}
status() { tail -n1 <<<"$1"; }
body() { sed '$d' <<<"$1"; }

@test "it answers /api/health: its database is up, and it is the pinned version" {
  out=$(req "" GET /api/health)
  assert_equal "$(status "$out")" 200
  run jq -r '"\(.database)|\(.version)"' <<<"$(body "$out")"
  assert_output "ok|13.1.13"
}

@test "it serves its web UI: the page, and a script the page loads" {
  run kubectl -n "$NS" exec "$CLIENT" -- curl -s -m 20 "$BASE/login"
  assert_success
  assert_output --partial '<html'
  asset=$(printf '%s' "$output" | grep -o 'public/build/[A-Za-z0-9_./-]*\.js' | head -n1)
  [ -n "$asset" ] || fail "the login page loads no script from public/build/: the web UI was not built in"
  run kubectl -n "$NS" exec "$CLIENT" -- curl -s -m 20 -o /dev/null -w '%{http_code} %{content_type}' "$BASE/$asset"
  assert_output --regexp '^200 (text|application)/javascript'
}

@test "control: an API path answers as the API, not with the UI's page" {
  out=$(req "" GET /api/health)
  run body "$out"
  refute_output --partial '<html'
}

@test "the API answers the admin, and refuses a wrong password and no password" {
  out=$(req "$ADMIN" GET /api/org)
  assert_equal "$(status "$out")" 200
  run jq -r .name <<<"$(body "$out")"
  assert_output "Main Org."
  out=$(req admin:not-the-password GET /api/org)
  assert_equal "$(status "$out")" 401
  out=$(req "" GET /api/org)
  assert_equal "$(status "$out")" 401
}

@test "the provisioned dashboard is served as provisioned, and found by search" {
  out=$(req "$ADMIN" GET /api/dashboards/uid/smoke-provisioned)
  assert_equal "$(status "$out")" 200
  run jq -r '"\(.dashboard.title)|\(.dashboard.panels[0].title)|\(.meta.provisioned)|\(.meta.folderTitle)"' <<<"$(body "$out")"
  assert_output "Smoke provisioned|Prometheus up|true|Smoke"
  out=$(req "$ADMIN" GET '/api/search?query=Smoke%20provisioned&type=dash-db')
  assert_equal "$(status "$out")" 200
  run jq -r '[.[] | .uid] | join(",")' <<<"$(body "$out")"
  assert_output smoke-provisioned
}

@test "control: a dashboard that was not provisioned is not found" {
  out=$(req "$ADMIN" GET /api/dashboards/uid/never-provisioned)
  assert_equal "$(status "$out")" 404
}

@test "the provisioned Prometheus data source is there, as provisioned" {
  out=$(req "$ADMIN" GET /api/datasources/uid/smoke-prometheus)
  assert_equal "$(status "$out")" 200
  run jq -r '"\(.type)|\(.url)|\(.readOnly)"' <<<"$(body "$out")"
  assert_output "prometheus|http://prometheus:9090|true"
}

@test "the Prometheus data source passes its health check against our Prometheus" {
  out=$(req "$ADMIN" GET /api/datasources/uid/smoke-prometheus/health)
  assert_equal "$(status "$out")" 200
  run jq -r .status <<<"$(body "$out")"
  assert_output OK
}

@test "the Prometheus data source answers a PromQL query" {
  q='{"from":"now-5m","to":"now","queries":[{"refId":"A","datasource":{"type":"prometheus","uid":"smoke-prometheus"},"expr":"vector(42)","instant":true,"range":false}]}'
  out=$(req "$ADMIN" POST /api/ds/query "$q")
  assert_equal "$(status "$out")" 200
  run jq -r '.results.A.frames[0].data.values[1][0]' <<<"$(body "$out")"
  assert_output 42
}

@test "control: the data source pointing nowhere fails its health check and its query" {
  out=$(req "$ADMIN" GET /api/datasources/uid/smoke-nowhere/health)
  [ "$(status "$out")" != 200 ] || fail "the health check of a data source pointing nowhere answered 200: $(body "$out")"
  run jq -r .status <<<"$(body "$out")"
  assert_output ERROR
  q='{"from":"now-5m","to":"now","queries":[{"refId":"A","datasource":{"type":"prometheus","uid":"smoke-nowhere"},"expr":"vector(42)","instant":true,"range":false}]}'
  out=$(req "$ADMIN" POST /api/ds/query "$q")
  run jq -r '.results.A.error // "none"' <<<"$(body "$out")"
  refute_output none
}
