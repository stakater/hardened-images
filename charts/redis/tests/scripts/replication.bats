#!/usr/bin/env bats
# Script unit tests of chart/files/replication.sh (plan C.3 step 3, Checks 3):
# the init container that writes a pod's replication settings, from its name,
# into the in-memory file redis.conf includes. Ordinal 0 is the master; every
# other ordinal follows it as the replication user.

setup() {
  bats_require_minimum_version 1.5.0
  bats_load_library bats-support
  bats_load_library bats-assert
  S="$BATS_TEST_DIRNAME/../../chart/files/replication.sh"
  D=$BATS_TEST_TMPDIR
  mkdir -p "$D/users" "$D/acl"
  export OUT_FILE="$D/acl/replication.conf" USERS_DIR="$D/users" \
    MASTER_HOST=r-0.r-headless.ns.svc.cluster.local MASTER_PORT=6379 AUTH_ENABLED=true
  printf 'repl-secret-3\n' >"$D/users/replication"
}

@test "ordinal 0 is the master: no replicaof, and no password written" {
  POD_NAME=r-0 run sh "$S"
  assert_success
  run grep -cE '^(replicaof|masteruser|masterauth)' "$OUT_FILE"
  assert_output 0
}

@test "any other ordinal follows the master by its stable name, as the replication user" {
  POD_NAME=r-2 run sh "$S"
  assert_success
  run cat "$OUT_FILE"
  assert_line 'replicaof r-0.r-headless.ns.svc.cluster.local 6379'
  assert_line 'masteruser replication'
  assert_line 'masterauth repl-secret-3'
}

@test "the password is never printed, and the file is readable by its owner only" {
  POD_NAME=r-1 run sh "$S"
  assert_success
  refute_output --partial repl-secret-3
  run ls -l "$OUT_FILE"
  assert_output --regexp '^-rw-------'
}

@test "with authentication off, a replica follows with no user" {
  rm "$D/users/replication"
  AUTH_ENABLED=false POD_NAME=r-1 run sh "$S"
  assert_success
  run grep -cE '^(masteruser|masterauth)' "$OUT_FILE"
  assert_output 0
  run grep -c '^replicaof ' "$OUT_FILE"
  assert_output 1
}

@test "a replica with no replication password fails, naming the key" {
  rm "$D/users/replication"
  POD_NAME=r-1 run sh "$S"
  assert_failure
  assert_output --partial "no key replication"
  [ ! -e "$OUT_FILE" ]
}

@test "a password with white space fails, and is not printed" {
  printf 'two words' >"$D/users/replication"
  POD_NAME=r-1 run sh "$S"
  assert_failure
  refute_output --partial 'two words'
}

@test "a pod name with no ordinal fails" {
  POD_NAME=redis run sh "$S"
  assert_failure
  assert_output --partial ordinal
}
