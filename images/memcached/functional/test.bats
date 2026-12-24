#!/usr/bin/env bats
# Functional test for memcached (ADR-010, Jira SA-10469). Run by
# scripts/smoke-test.sh, through functional/test.sh and scripts/bats.sh,
# after smoke/deploy.sh, in the same namespace.
#
# Proves the image does memcached's main jobs. The servers are pods of this
# run, started from TEST_IMAGE (functional/memcached.bash, memcached_pod)
# under restricted pod security with no route to the internet; a client pod
# (UBI minimal, UBI_MINIMAL_IMAGE in tools.env) talks to them over the
# network with the text protocol, as an application would. The smoke test's
# mutation (TEST_IMAGE replaced by one that does nothing) leaves no server,
# so every case fails.
#   - set stores a value and get reads it back, with its flags, one key or
#     several at once;
#   - controls: a key that was never set misses; add refuses a key that
#     exists, and replace one that does not;
#   - incr and decr count; delete removes a key (and a second delete finds
#     nothing); a key with a time to live expires;
#   - it says the version the image says it is, and uses the memory limit
#     it is given (-m);
#   - extstore: given a file on a volume (-o ext_path), it starts with
#     external storage on, and serves from it; control: without ext_path it
#     has none.
# Not covered yet: TLS and SASL (SA-10718).
# Every pod and key carries a suffix unique to this run, so the test can run
# again in the same namespace (scripts/smoke-test.sh does, T.2).
# bats runs the cases in this order; each starts from what the last left.

setup_file() {
  export NS=${TEST_NAMESPACE:?TEST_NAMESPACE must be set}
  export IMAGE=${TEST_IMAGE:?TEST_IMAGE must be set}
  export TIMEOUT=${TEST_TIMEOUT:-90}
  RUN=$(date +%s)$RANDOM
  export RUN POD=memcached-$RUN EXT=memcached-ext-$RUN CLIENT=memcached-client
  # shellcheck source=images/memcached/functional/memcached.bash
  . "$BATS_TEST_DIRNAME/memcached.bash"
  # shellcheck source=scripts/functional-lib.sh
  . "$BATS_TEST_DIRNAME/../../../scripts/functional-lib.sh"
  client_pod "$NS" "$CLIENT" "${TEST_RUN_AS_USER:-}"
  memcached_pod "$NS" "$POD" "memcached-$RUN" "$IMAGE" memcached -m 64
  POD_IP=$(kubectl -n "$NS" get pod "$POD" -o jsonpath='{.status.podIP}')
  export POD_IP
}

teardown_file() {
  # Wait until they are gone: the smoke test's mutation step replaces the
  # image in every pod still in the namespace.
  kubectl -n "$NS" delete pod -l "stakater.com/functional=memcached-$RUN" --ignore-not-found --wait=true --timeout=90s >/dev/null 2>&1 || true
  kubectl -n "$NS" delete pod "$CLIENT" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  # shellcheck source=images/memcached/functional/memcached.bash
  . "$BATS_TEST_DIRNAME/memcached.bash"
}

# Commands to the server at <ip>, from the client pod.
mc_at() { memcached_text "$NS" "$CLIENT" client "$1" "$2"; }
mc() { mc_at "$POD_IP" "$1"; }

@test "set stores a value and get reads it back, with its flags, one key or several" {
  run mc "set greeting:$RUN 42 0 5\r\nhello\r\nset other:$RUN 7 0 5\r\nworld\r\n"
  assert_success
  assert_output "$(printf 'STORED\nSTORED')"
  run mc "get greeting:$RUN\r\n"
  assert_output "$(printf 'VALUE greeting:%s 42 5\nhello\nEND' "$RUN")"
  run mc "get greeting:$RUN other:$RUN\r\n"
  assert_output "$(printf 'VALUE greeting:%s 42 5\nhello\nVALUE other:%s 7 5\nworld\nEND' "$RUN" "$RUN")"
}

@test "control: a key that was never set misses" {
  run mc "get never-set:$RUN\r\n"
  assert_success
  assert_output END
  refute_output --partial VALUE
}

@test "control: add refuses a key that exists, replace one that does not" {
  run mc "add greeting:$RUN 0 0 3\r\nnew\r\nreplace never-set:$RUN 0 0 3\r\nnew\r\n"
  assert_output "$(printf 'NOT_STORED\nNOT_STORED')"
  run mc "get greeting:$RUN never-set:$RUN\r\n"
  assert_output "$(printf 'VALUE greeting:%s 42 5\nhello\nEND' "$RUN")"
}

@test "incr and decr count" {
  run mc "set counter:$RUN 0 0 1\r\n5\r\nincr counter:$RUN 3\r\ndecr counter:$RUN 2\r\n"
  assert_output "$(printf 'STORED\n8\n6')"
  run mc "get counter:$RUN\r\n"
  assert_line 6
}

@test "delete removes a key, and a second delete finds nothing" {
  run mc "delete other:$RUN\r\ndelete other:$RUN\r\nget other:$RUN\r\n"
  assert_output "$(printf 'DELETED\nNOT_FOUND\nEND')"
}

@test "a key with a time to live expires" {
  run mc "set short:$RUN 0 2 4\r\ngone\r\nget short:$RUN\r\n"
  assert_output "$(printf 'STORED\nVALUE short:%s 0 4\ngone\nEND' "$RUN")"
  sleep 4
  run mc "get short:$RUN\r\n"
  assert_output END
}

@test "it says the version the image says it is, and uses the memory limit it is given" {
  version=$(sed -n 's/^  version: *"\{0,1\}\([^" ]*\)"\{0,1\}.*/\1/p' "$BATS_TEST_DIRNAME/../image.yaml" | head -n 1)
  [ -n "$version" ] || fail "could not read upstream.version from image.yaml"
  run mc "version\r\n"
  assert_output "VERSION $version"
  run mc "stats settings\r\n"
  assert_line "STAT maxbytes 67108864"
  run mc "stats\r\n"
  assert_line "STAT version $version"
  assert_line --regexp '^STAT curr_items [1-9][0-9]*$'
}

@test "extstore: given a file on a volume, it starts with external storage and serves from it" {
  memcached_pod "$NS" "$EXT" "memcached-$RUN" "$IMAGE" memcached -m 64 -o ext_path=/data/extstore:64m ||
    fail "memcached with extstore did not start"
  ip=$(kubectl -n "$NS" get pod "$EXT" -o jsonpath='{.status.podIP}')
  run mc_at "$ip" "stats\r\n"
  assert_line --regexp '^STAT extstore_page_allocs [0-9]+$'
  run mc_at "$ip" "set stored:$RUN 0 0 6\r\nkept!!\r\nget stored:$RUN\r\n"
  assert_output "$(printf 'STORED\nVALUE stored:%s 0 6\nkept!!\nEND' "$RUN")"
  run kubectl -n "$NS" exec "$EXT" -c memcached -- test -f /data/extstore
  assert_success
}

@test "control: without ext_path it has no external storage" {
  run mc "stats\r\n"
  assert_line --regexp '^STAT curr_items '
  refute_output --partial extstore_
}
