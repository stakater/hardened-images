#!/usr/bin/env bats
# Functional test for Valkey's search module (ADR-010, story L.2). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh, after
# smoke/deploy.sh, in the same namespace.
#
# Proves the image does its job, which is to give Red Hat's Valkey
# (VALKEY_IMAGE in tools.env) the search commands. Each run starts its own pod
# (scripts/functional-lib.sh, valkey_pod): this image as the init container
# that copies libsearch.so in, Valkey loading it, under restricted pod
# security with no route to the internet.
#   - MODULE LIST names search at 66304 (version 1.3.0);
#   - FT.CREATE makes an index over hashes with a prefix, three HSETs are
#     indexed, and FT.SEARCH returns them in score order;
#   - a hash outside the prefix is not returned.
# Control: a plain Valkey, without the module, does not know FT.CREATE.
# Every pod, index and key carries a suffix unique to this run, so the test
# can run again in the same namespace (scripts/smoke-test.sh does, T.2).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  RUN=$(date +%s)$RANDOM
  export RUN POD=search-$RUN CONTROL=search-plain-$RUN
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  valkey_pod "$NS" "$POD" "valkey-search-$RUN" libsearch.so "$IMAGE"
}

teardown_file() {
  # Wait until they are gone: the smoke test's mutation step replaces the
  # image in every pod still in the namespace.
  kubectl -n "$NS" delete pod -l "stakater.com/functional=valkey-search-$RUN" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

@test "MODULE LIST names search at version 1.3.0 (66304)" {
  run valkey_cli "$NS" "$POD" MODULE LIST
  assert_success
  assert_line --index 1 search
  assert_line --index 3 66304
}

@test "FT.SEARCH returns the indexed hashes in score order, and not a hash outside the prefix" {
  run valkey_cli "$NS" "$POD" FT.CREATE "idx-$RUN" ON HASH PREFIX 1 "item:$RUN:" SCHEMA name TAG score NUMERIC SORTABLE
  assert_output OK
  valkey_cli "$NS" "$POD" HSET "item:$RUN:a" name a score 5 >/dev/null
  valkey_cli "$NS" "$POD" HSET "item:$RUN:b" name b score 9 >/dev/null
  valkey_cli "$NS" "$POD" HSET "item:$RUN:c" name c score 1 >/dev/null
  valkey_cli "$NS" "$POD" HSET "other:$RUN:d" name d score 7 >/dev/null
  run valkey_cli "$NS" "$POD" FT.SEARCH "idx-$RUN" '@score:[0 +inf]' SORTBY score DESC
  assert_success
  assert_line --index 0 3
  # The keys, in the order returned: b (9), a (5), c (1).
  keys=$(printf '%s\n' "$output" | grep -E "^(item|other):$RUN:" | tr '\n' ' ')
  [ "$keys" = "item:$RUN:b item:$RUN:a item:$RUN:c " ] || {
    echo "keys returned, in order: $keys"
    echo "$output"
    return 1
  }
}

@test "control: a plain Valkey, without the module, does not know FT.CREATE" {
  valkey_pod "$NS" "$CONTROL" "valkey-search-$RUN" ""
  run valkey_cli "$NS" "$CONTROL" FT.CREATE "idx-$RUN" ON HASH PREFIX 1 "item:$RUN:" SCHEMA name TAG
  assert_output --partial "unknown command"
}
