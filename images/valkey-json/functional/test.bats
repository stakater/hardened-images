#!/usr/bin/env bats
# Functional test for Valkey's JSON module (ADR-010, story L.2). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, after
# smoke/deploy.sh, in the same namespace.
#
# Proves the image does its job, which is to give Red Hat's Valkey
# (VALKEY_IMAGE in tools.env) the JSON commands. Each run starts its own pod
# (scripts/functional-lib.sh, valkey_pod): this image as the init container
# that copies libjson.so in, Valkey loading it, under restricted pod security
# with no route to the internet.
#   - MODULE LIST names json at 10100 (version 1.1.0);
#   - JSON.SET stores a document, JSON.GET reads a path of it back,
#     JSON.ARRAPPEND changes it, and JSON.GET sees the change.
# Control: a plain Valkey, without the module, does not know JSON.SET.
# Every pod and key carries a suffix unique to this run, so the test can run
# again in the same namespace (scripts/smoke-test.sh does, T.2).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  RUN=$(date +%s)$RANDOM
  export RUN POD=json-$RUN CONTROL=json-plain-$RUN
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  valkey_pod "$NS" "$POD" "valkey-json-$RUN" libjson.so "$IMAGE"
}

teardown_file() {
  # Wait until they are gone: the smoke test's mutation step replaces the
  # image in every pod still in the namespace.
  kubectl -n "$NS" delete pod -l "stakater.com/functional=valkey-json-$RUN" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

@test "MODULE LIST names json at version 1.1.0 (10100)" {
  run valkey_cli "$NS" "$POD" MODULE LIST
  assert_success
  assert_line --index 1 json
  assert_line --index 3 10100
}

@test "JSON.SET stores a document and JSON.GET reads a path of it back" {
  run valkey_cli "$NS" "$POD" JSON.SET "doc:$RUN" '$' '{"a":[1,2],"name":"stakater"}'
  assert_success
  assert_output OK
  run valkey_cli "$NS" "$POD" JSON.GET "doc:$RUN" '$.a'
  assert_output '[[1,2]]'
  run valkey_cli "$NS" "$POD" JSON.GET "doc:$RUN" '$.name'
  assert_output '["stakater"]'
}

@test "JSON.ARRAPPEND changes the document, and JSON.GET sees the change" {
  valkey_cli "$NS" "$POD" JSON.SET "arr:$RUN" '$' '{"a":[1,2]}' >/dev/null
  run valkey_cli "$NS" "$POD" JSON.ARRAPPEND "arr:$RUN" '$.a' 3
  assert_output 3
  run valkey_cli "$NS" "$POD" JSON.GET "arr:$RUN" '$.a'
  assert_output '[[1,2,3]]'
}

@test "control: a plain Valkey, without the module, does not know JSON.SET" {
  valkey_pod "$NS" "$CONTROL" "valkey-json-$RUN" ""
  run valkey_cli "$NS" "$CONTROL" JSON.SET "doc:$RUN" '$' '{"a":1}'
  assert_output --partial "unknown command"
}
