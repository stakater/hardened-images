#!/usr/bin/env bats
# Functional test for Grafana (ADR-010). Run by scripts/smoke-test.sh once the
# pod is up (image.yaml smoke: Grafana with its admin password set for this
# throwaway pod), from a client pod in the same namespace.
#
# Proves Grafana's main jobs:
#   - it serves its web UI, built into this image: the page, and a script the
#     page loads; control: an API path answers as the API (JSON);
#   - its HTTP API works for the admin, and refuses a wrong password;
#   - a data source can be created and queried: the TestData data source, a
#     backend plugin compiled into Grafana, returns the frames it was asked
#     for, so the plugin runs;
#   - a dashboard can be created and read back with the same title and panel.
# Control: the data source and the dashboard do not exist before the test
# makes them. Their names carry the run's number, so the test can run again
# on the same Grafana (scripts/smoke-test.sh runs it twice).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  RUN=$(date +%s)$RANDOM
  export RUN
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" grafana-client "${TEST_RUN_AS_USER:-}"
  BASE="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):3000"
  export BASE
}

teardown_file() {
  kubectl -n "$NS" delete pod grafana-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
}

# The admin password the smoke test starts Grafana with (image.yaml smoke.env).
ADMIN=admin:smoke-admin
# req <user:password> <method> <path> [JSON body]: the response body, then a
# line with the HTTP status
req() {
  local auth=$1 method=$2 path=$3 body=${4:-}
  kubectl -n "$NS" exec grafana-client -- curl -s -m 15 -u "$auth" -X "$method" \
    -H 'Content-Type: application/json' ${body:+--data "$body"} -w '\n%{http_code}' "$BASE$path"
}
status() { tail -n1 <<<"$1"; }
body() { sed '$d' <<<"$1"; }

@test "it serves its web UI: the page, and a script the page loads" {
  run kubectl -n "$NS" exec grafana-client -- curl -s -m 15 "$BASE/login"
  assert_success
  assert_output --partial '<html'
  asset=$(printf '%s' "$output" | grep -o 'public/build/[A-Za-z0-9_./-]*\.js' | head -n1)
  [ -n "$asset" ] || fail "the login page loads no script from public/build/: the web UI was not built in"
  run kubectl -n "$NS" exec grafana-client -- curl -s -m 15 -o /dev/null -w '%{http_code} %{content_type}' "$BASE/$asset"
  assert_output --regexp '^200 (text|application)/javascript'
}

@test "control: an API path answers as the API, not with the UI's page" {
  run kubectl -n "$NS" exec grafana-client -- curl -s -m 15 "$BASE/api/health"
  assert_output --partial '"database": "ok"'
  refute_output --partial '<html'
}

@test "the admin API answers the admin, and refuses a wrong password" {
  out=$(req "$ADMIN" GET /api/org)
  assert_equal "$(status "$out")" 200
  run jq -r .name <<<"$(body "$out")"
  assert_output "Main Org."
  out=$(req admin:not-the-password GET /api/org)
  assert_equal "$(status "$out")" 401
}

@test "a data source is created and queried: TestData returns the frame asked for" {
  out=$(req "$ADMIN" GET "/api/datasources/name/testdata-$RUN")
  assert_equal "$(status "$out")" 404
  out=$(req "$ADMIN" POST /api/datasources "{\"name\":\"testdata-$RUN\",\"type\":\"grafana-testdata-datasource\",\"access\":\"proxy\"}")
  assert_equal "$(status "$out")" 200
  uid=$(jq -r '.datasource.uid' <<<"$(body "$out")")
  [ -n "$uid" ] && [ "$uid" != null ] || fail "no uid for the new data source: $(body "$out")"
  q="{\"from\":\"now-1h\",\"to\":\"now\",\"queries\":[{\"refId\":\"A\",\"datasource\":{\"uid\":\"$uid\"},\"scenarioId\":\"csv_content\",\"csvContent\":\"name,value\\nsmoke-$RUN,42\"}]}"
  out=$(req "$ADMIN" POST /api/ds/query "$q")
  assert_equal "$(status "$out")" 200
  run jq -c '.results.A.frames[0].data.values' <<<"$(body "$out")"
  assert_output "[[\"smoke-$RUN\"],[42]]"
}

@test "a dashboard is created and read back with its title and panel" {
  out=$(req "$ADMIN" GET "/api/dashboards/uid/smoke-$RUN")
  assert_equal "$(status "$out")" 404
  d="{\"dashboard\":{\"uid\":\"smoke-$RUN\",\"title\":\"Smoke $RUN\",\"panels\":[{\"id\":1,\"type\":\"stat\",\"title\":\"Answer\"}]},\"overwrite\":false}"
  out=$(req "$ADMIN" POST /api/dashboards/db "$d")
  assert_equal "$(status "$out")" 200
  out=$(req "$ADMIN" GET "/api/dashboards/uid/smoke-$RUN")
  assert_equal "$(status "$out")" 200
  run jq -r '"\(.dashboard.title)|\(.dashboard.panels[0].title)"' <<<"$(body "$out")"
  assert_output "Smoke $RUN|Answer"
}
