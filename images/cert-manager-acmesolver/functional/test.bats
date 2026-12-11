#!/usr/bin/env bats
# Functional test for the cert-manager ACME HTTP-01 solver (ADR-010), in bats
# (story T.2). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, once the image is up as pod "smoke", started the way
# cert-manager's controller starts it: with a domain, a token and a key
# (smoke.args in image.yaml).
#
# Proves the solver does its job, the HTTP-01 challenge (RFC 8555 §8.3), from
# a client pod in the same namespace (the solver answers by Host header, which
# kubectl's proxy cannot set):
#   - asked for its token under its domain, it answers 200 with the key, and
#     nothing else, with or without a port in the Host header (an ACME server
#     asks on port 80, through an ingress);
#   - controls: another token, another domain, and the token outside
#     /.well-known/acme-challenge/ each get 404, and never the key.
#
# Re-runnable in the same namespace: the client pod carries the run's number,
# and teardown_file removes it.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export POD=${TEST_POD:-smoke}
  # As smoke.args in image.yaml.
  export DOMAIN=acme.functional.test TOKEN=functional-test-token
  export KEY=functional-test-token.functional-test-thumbprint
  CLIENT="acmesolver-client-$(date +%s)$RANDOM"
  export CLIENT
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}"
  ip=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
  [ -n "$ip" ] || {
    echo "pod $POD has no address: the solver is not running" >&2
    return 1
  }
  export BASE="http://$ip:8089"
}

teardown_file() {
  kubectl -n "$NS" delete pod "$CLIENT" --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_load_library bats-support
  bats_load_library bats-assert
}

# ask <Host header> <path>: the status, a newline, then the body.
ask() {
  kubectl -n "$NS" exec "$CLIENT" -- curl -s -m 10 -H "Host: $1" -w '%{http_code}\n' -o /dev/null "$BASE$2" || echo "no answer"
  kubectl -n "$NS" exec "$CLIENT" -- curl -s -m 10 -H "Host: $1" "$BASE$2" || true
}

@test "asked for its token under its domain, the solver answers with the key" {
  run ask "$DOMAIN" "/.well-known/acme-challenge/$TOKEN"
  assert_line --index 0 200
  assert_line --index 1 "$KEY"
  assert_equal "${#lines[@]}" 2
}

@test "the same with a port in the Host header" {
  run ask "$DOMAIN:80" "/.well-known/acme-challenge/$TOKEN"
  assert_line --index 0 200
  assert_line --index 1 "$KEY"
}

@test "control: another token is refused (404), without the key" {
  run ask "$DOMAIN" "/.well-known/acme-challenge/another-token"
  assert_line --index 0 404
  refute_output --partial "$KEY"
}

@test "control: its token under another domain is refused (404), without the key" {
  run ask other.functional.test "/.well-known/acme-challenge/$TOKEN"
  assert_line --index 0 404
  refute_output --partial "$KEY"
}

@test "control: its token outside /.well-known/acme-challenge/ is refused (404), without the key" {
  run ask "$DOMAIN" "/$TOKEN"
  assert_line --index 0 404
  refute_output --partial "$KEY"
}
