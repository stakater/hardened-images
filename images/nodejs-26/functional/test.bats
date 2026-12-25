#!/usr/bin/env bats
# Functional test for Node.js 26 (ADR-010, Jira SA-10606). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# after the smoke test, in the same namespace.
#
# Proves the image does a Node runtime's main jobs. The server is a pod of
# this run, started from TEST_IMAGE (functional/node.bash, node_pod) under
# restricted pod security with no route to the internet, running
# functional/server.js from a ConfigMap; a client pod (UBI minimal,
# UBI_MINIMAL_IMAGE in tools.env) asks it over the network, as a client of
# an application would. The smoke test's mutation (TEST_IMAGE replaced by
# one that does nothing) has no node, so the server never starts and every
# case but the controls fails.
#   - the server answers a page that uses OpenSSL, zlib, full ICU and
#     Temporal, and echoes a request body;
#   - node says the version the image says it is; npm says its own version;
#   - npm packs a local package and installs it offline, and node loads it;
#   - controls: the server answers 404 for a page it does not have; a script
#     that throws, and one with a syntax error, exit non-zero and say why.
# Every pod and ConfigMap carries a suffix unique to this run, so the test
# can run again in the same namespace (scripts/smoke-test.sh does, T.2).
# bats runs the cases in this order.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN POD=node-$RUN CM=node-app-$RUN CLIENT=node-client
  # shellcheck source=images/nodejs-26/functional/node.bash
  . "$BATS_TEST_DIRNAME/node.bash"
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  # The server, and two control scripts: one throws, one does not parse.
  kubectl -n "$NS" create configmap "$CM" \
    --from-file=server.js="$BATS_TEST_DIRNAME/server.js" \
    --from-literal=throws.js="throw new Error('thrown on purpose $RUN');" \
    --from-literal=syntax-error.js="const x = ;" >/dev/null
  kubectl -n "$NS" label configmap "$CM" "stakater.com/functional=node-$RUN" >/dev/null
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}"
  node_pod "$NS" "$POD" "node-$RUN" "$IMAGE" "$CM"
  POD_IP=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
  export POD_IP
}

teardown_file() {
  # Wait until they are gone: the smoke test's mutation step replaces the
  # image in every pod still in the namespace.
  kubectl -n "$NS" delete pod -l "stakater.com/functional=node-$RUN" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete configmap "$CM" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod "$CLIENT" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
}

# A request to the server, from the client pod: the body, then the status.
http() {
  kubectl -n "$NS" exec "$CLIENT" -c client -- \
    curl -sS --max-time 10 -w '\n%{http_code}' "$@"
}
# node or npm inside the server's pod, as a script run by the image would.
in_node() { kubectl -n "$NS" exec "$POD" -c node -- "$@"; }

@test "the server answers a page that uses OpenSSL, zlib, full ICU and Temporal" {
  run http "http://$POD_IP:8080/hello?name=stakater"
  assert_success
  assert_line --index 1 200
  body=${lines[0]}
  [ "$(jq -r .greeting <<<"$body")" = "hello stakater" ] || fail "greeting: $body"
  # sha256("stakater"), computed with OpenSSL by node.
  [ "$(jq -r .sha256 <<<"$body")" = "$(printf stakater | sha256sum | cut -d' ' -f1)" ] || fail "sha256: $body"
  [ "$(jq -r .gzip <<<"$body")" = true ] || fail "gzip: $body"
  [ "$(jq -r .month <<<"$body")" = Januar ] || fail "full ICU (German month name): $body"
  [ "$(jq -r .nextWeek <<<"$body")" = 2027-01-01 ] || fail "Temporal: $body"
  [[ "$(jq -r .openssl <<<"$body")" =~ ^3\. ]] || fail "OpenSSL 3: $body"
}

@test "the server reads a request body and answers it" {
  run http -X POST --data-binary "hello from $RUN" "http://$POD_IP:8080/echo"
  assert_success
  assert_line --index 1 200
  [ "$(jq -r .received <<<"${lines[0]}")" = "HELLO FROM $RUN" ] || fail "echo: ${lines[0]}"
}

@test "control: the server answers 404 for a page it does not have" {
  run http "http://$POD_IP:8080/no-such-page"
  assert_success
  assert_line --index 1 404
}

@test "node says the version the image says it is, and npm says its own" {
  version=$(sed -n 's/^  version: *"\{0,1\}\([^" ]*\)"\{0,1\}.*/\1/p' "$BATS_TEST_DIRNAME/../image.yaml" | head -n 1)
  [ -n "$version" ] || fail "could not read upstream.version from image.yaml"
  run in_node node --version
  assert_success
  assert_output "$version"
  run in_node node -p "require('/usr/local/lib/node_modules/npm/package.json').version"
  assert_success
  npm_version=$output
  [[ "$npm_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "npm's package.json version: $npm_version"
  run in_node npm --version
  assert_success
  assert_output "$npm_version"
}

@test "npm packs a local package and installs it offline, and node loads it" {
  # shellcheck disable=SC2016 # the script runs in the pod's bash
  run in_node bash -c '
    set -e
    w=/work/$1 && mkdir -p "$w/greeter" "$w/app"
    cd "$w/greeter"
    npm init -y >/dev/null
    printf "%s\n" "module.exports = (n) => \"greetings, \" + n;" >index.js
    npm pack --silent >/dev/null
    cd "$w/app"
    npm init -y >/dev/null
    npm install --offline --no-audit --no-fund "$w/greeter/greeter-1.0.0.tgz" >/dev/null
    node -p "require(\"greeter\")(\"npm\")"' _ "$RUN"
  assert_success
  assert_output "greetings, npm"
}

@test "control: a script that throws exits non-zero and says what it threw" {
  run in_node node /app/throws.js
  assert_failure
  assert_output --partial "Error: thrown on purpose $RUN"
}

@test "control: a script with a syntax error exits non-zero and says so" {
  run in_node node /app/syntax-error.js
  assert_failure
  assert_output --partial "SyntaxError"
}
