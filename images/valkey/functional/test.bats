#!/usr/bin/env bats
# Functional test for Valkey with its JSON and search modules (ADR-010, story
# L.2a). Run by scripts/smoke-test.sh, through functional/test.sh and
# scripts/bats.sh, after smoke/deploy.sh, in the same namespace.
#
# Proves the image does its job: Red Hat's Valkey that already answers the
# JSON and search commands, as Reloader Enterprise's gateway uses them. Each
# run starts its own pod from TEST_IMAGE with the image's default command
# (scripts/functional-lib.sh, valkey_pod), under restricted pod security with
# no route to the internet, so the smoke test's mutation (TEST_IMAGE replaced
# by one that does nothing) makes every case fail.
#   - MODULE LIST names json at 10100 (1.1.0) and search at 66304 (1.3.0);
#   - JSON.SET stores a document, JSON.GET reads paths of it back,
#     JSON.ARRAPPEND changes it, and JSON.GET sees the change;
#   - FT.CREATE indexes hashes under a prefix, FT.SEARCH returns them in score
#     order, and not a hash outside the prefix;
#   - FT.CREATE indexes JSON documents, FT.SEARCH returns them in timestamp
#     order, and JSON.GET reads one back (the gateway's use; the search
#     module needs the JSON module loaded first for it).
# Control: the same image started without its default command (no
# --loadmodule) does not know JSON.SET or FT.CREATE, so the commands above
# come from our modules, not from the server.
# Every pod, index and key carries a suffix unique to this run, so the test
# can run again in the same namespace (scripts/smoke-test.sh does, T.2).

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  RUN=$(date +%s)$RANDOM
  export RUN POD=valkey-$RUN CONTROL=valkey-plain-$RUN
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  valkey_pod "$NS" "$POD" "valkey-$RUN" "$IMAGE"
}

teardown_file() {
  # Wait until they are gone: the smoke test's mutation step replaces the
  # image in every pod still in the namespace.
  kubectl -n "$NS" delete pod -l "stakater.com/functional=valkey-$RUN" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
}

@test "MODULE LIST names json at 1.1.0 (10100) and search at 1.3.0 (66304)" {
  run valkey_cli "$NS" "$POD" MODULE LIST
  assert_success
  # One "name <module> ver <number> ..." block per module; read the version
  # that follows each name.
  json=$(printf '%s\n' "$output" | grep -A 2 -x json | sed -n 3p)
  search=$(printf '%s\n' "$output" | grep -A 2 -x search | sed -n 3p)
  if [ "$json" != 10100 ] || [ "$search" != 66304 ]; then
    echo "json: '$json' (want 10100), search: '$search' (want 66304)"
    echo "$output"
    return 1
  fi
}

@test "JSON.SET stores a document, JSON.GET reads it, JSON.ARRAPPEND changes it" {
  run valkey_cli "$NS" "$POD" JSON.SET "doc:$RUN" '$' '{"a":[1,2],"name":"stakater"}'
  assert_success
  assert_output OK
  run valkey_cli "$NS" "$POD" JSON.GET "doc:$RUN" '$.a'
  assert_output '[[1,2]]'
  run valkey_cli "$NS" "$POD" JSON.GET "doc:$RUN" '$.name'
  assert_output '["stakater"]'
  run valkey_cli "$NS" "$POD" JSON.ARRAPPEND "doc:$RUN" '$.a' 3
  assert_output 3
  run valkey_cli "$NS" "$POD" JSON.GET "doc:$RUN" '$.a'
  assert_output '[[1,2,3]]'
}

@test "FT.SEARCH over hashes returns them in score order, and not a hash outside the prefix" {
  run valkey_cli "$NS" "$POD" FT.CREATE "items-$RUN" ON HASH PREFIX 1 "item:$RUN:" SCHEMA name TAG score NUMERIC SORTABLE
  assert_output OK
  valkey_cli "$NS" "$POD" HSET "item:$RUN:a" name a score 5 >/dev/null
  valkey_cli "$NS" "$POD" HSET "item:$RUN:b" name b score 9 >/dev/null
  valkey_cli "$NS" "$POD" HSET "item:$RUN:c" name c score 1 >/dev/null
  valkey_cli "$NS" "$POD" HSET "other:$RUN:d" name d score 7 >/dev/null
  run valkey_cli "$NS" "$POD" FT.SEARCH "items-$RUN" '@score:[0 +inf]' SORTBY score DESC
  assert_success
  assert_line --index 0 3
  # The keys, in the order returned: b (9), a (5), c (1); never d.
  keys=$(printf '%s\n' "$output" | grep -E "^(item|other):$RUN:" | tr '\n' ' ')
  [ "$keys" = "item:$RUN:b item:$RUN:a item:$RUN:c " ] || {
    echo "keys returned, in order: $keys"
    echo "$output"
    return 1
  }
}

@test "FT.SEARCH over JSON documents returns them in timestamp order, and JSON.GET reads one back" {
  run valkey_cli "$NS" "$POD" FT.CREATE "docs-$RUN" ON JSON PREFIX 1 "jdoc:$RUN:" SCHEMA '$.name' AS name TAG '$.ts' AS ts NUMERIC SORTABLE
  assert_output OK
  valkey_cli "$NS" "$POD" JSON.SET "jdoc:$RUN:a" '$' '{"name":"a","ts":20}' >/dev/null
  valkey_cli "$NS" "$POD" JSON.SET "jdoc:$RUN:b" '$' '{"name":"b","ts":30}' >/dev/null
  valkey_cli "$NS" "$POD" JSON.SET "jdoc:$RUN:c" '$' '{"name":"c","ts":10}' >/dev/null
  run valkey_cli "$NS" "$POD" FT.SEARCH "docs-$RUN" '@ts:[0 +inf]' SORTBY ts ASC
  assert_success
  assert_line --index 0 3
  keys=$(printf '%s\n' "$output" | grep -E "^jdoc:$RUN:" | tr '\n' ' ')
  [ "$keys" = "jdoc:$RUN:c jdoc:$RUN:a jdoc:$RUN:b " ] || {
    echo "keys returned, in order: $keys (want c a b)"
    echo "$output"
    return 1
  }
  run valkey_cli "$NS" "$POD" JSON.GET "jdoc:$RUN:a" '$.name'
  assert_output '["a"]'
}

@test "control: the same image without its default command (no modules) knows neither JSON.SET nor FT.CREATE" {
  valkey_pod "$NS" "$CONTROL" "valkey-$RUN" "$IMAGE" --save ""
  run valkey_cli "$NS" "$CONTROL" JSON.SET "doc:$RUN" '$' '{"a":1}'
  assert_output --partial "unknown command"
  run valkey_cli "$NS" "$CONTROL" FT.CREATE "items-$RUN" ON HASH PREFIX 1 "item:$RUN:" SCHEMA name TAG
  assert_output --partial "unknown command"
}
