#!/usr/bin/env bats
# Functional test for OpenBao (ADR-010, docs/planning/f1-functional-tests.md),
# in bats (story T.2, SA-9844). Same scenarios as the bash version.
# Run by scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# once the pod is up, in the same namespace.
#
# Proves OpenBao does its job as a secrets store:
#   - a secret that is written can be read back, with the same value;
#   - a request with a wrong token is refused, so it is not open to anyone;
#   - it serves the web UI built into this image (SA-9947): /ui/ is the UI's
#     page, and a script that page loads is served as JavaScript. Control: an
#     API path still answers as the API (JSON), not with the UI's page.
# Control: the secret does not exist before it is written. Its path is unique
# to this run, so the test can run again on the same server
# (scripts/smoke-test.sh does, T.2, SA-9845).
#
# It talks to the server with the image's own bao command, inside the pod, and
# over HTTP from a client pod (UBI minimal, which has curl) in the namespace.
# The root token is the fixed one the smoke test starts the server with; it
# exists only in this throwaway pod.
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  export VALUE=smoke-value-$$
  SECRET=secret/smoke-$(date +%s)$RANDOM
  export SECRET
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" openbao-client "${TEST_RUN_AS_USER:-}"
  BASE="http://$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}'):8200"
  export BASE
}

teardown_file() {
  bao smoke-root kv metadata delete "$SECRET" >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod openbao-client --wait=false >/dev/null 2>&1 || true
}

setup() {
  # kubectl exec says which container it picked on stderr; compare stdout only.
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
}

bao() { # bao <token> <arguments...>: run the image's bao against the server in the pod
  local token=$1
  shift
  kubectl -n "$NS" exec "$POD" -- env BAO_ADDR=http://127.0.0.1:8200 BAO_TOKEN="$token" /usr/bin/bao "$@"
}

curl_() { kubectl -n "$NS" exec openbao-client -- curl -s -m 10 "$@"; }
# head_of <url>: the HTTP status and the content type, as "<status> <type>"
head_of() { curl_ -o /dev/null -w '%{http_code} %{content_type}' "$1" || echo "no answer"; }

@test "control: OpenBao answers, and the secret does not exist yet" {
  run bao smoke-root kv get -field=answer "$SECRET"
  assert_failure
  run bao smoke-root secrets list
  assert_success
}

@test "a secret written to OpenBao is read back with the same value" {
  run bao smoke-root kv put "$SECRET" answer="$VALUE"
  assert_success
  run --separate-stderr bao smoke-root kv get -field=answer "$SECRET"
  assert_success
  assert_output "$VALUE"
}

@test "a request with a wrong token is refused" {
  run --separate-stderr bao not-the-token kv get -field=answer "$SECRET"
  assert_failure
  refute_output --partial "$VALUE"
}

@test "control: an API path answers as the API, not with the UI's page" {
  run head_of "$BASE/v1/sys/health"
  assert_output --regexp '^200 application/json'
  run curl_ "$BASE/v1/sys/health"
  assert_output --partial '"initialized":true'
  refute_output --partial '<html'
}

@test "the web UI is served: its page, and a script the page loads" {
  run head_of "$BASE/ui/"
  assert_output --regexp '^200 text/html'
  run curl_ "$BASE/ui/"
  assert_success
  assert_output --partial '<html'
  # Without the tag "ui", OpenBao answers /ui/ with a stub page (also 200 HTML).
  refute_output --partial 'UI is not available in this binary'
  asset=$(printf '%s' "$output" | grep -o '/ui/assets/[A-Za-z0-9_.-]*\.js' | head -n1)
  [ -n "$asset" ] || fail "the UI's page loads no script from /ui/assets/: the UI was not built in"
  run head_of "$BASE$asset"
  assert_output --regexp '^200 (text|application)/javascript'
}
